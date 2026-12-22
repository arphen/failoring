// Two-level Algebraic Multigrid (coarse-grid aggregation / harmonic-hat) preconditioner for ClothSolver PCG.
//
// Designed to run identically on CPU and GPU (Apple M3):
//   1. Coarse seeds are chosen by a greedy maximal independent set of hop radius R on the 1-ring mesh + seam graph
//      (for Photo ~2,878 vertices at R = 2, this produces Nc ~ 200-250 coarse nodes, which fits inside ONE GPU workgroup).
//   2. Prolongation P has at most 4 scalar weights per fine vertex (partition of unity: sum_m w_{i,m} = 1):
//        - maxParents == 1: piecewise-constant aggregation (Voronoi on graph distance).
//        - maxParents >= 2: smooth harmonic hat functions (8 graph-Laplacian sweeps from seed indicators, top-K kept and
//          renormalized). Linear displacements (translations, stretches, smooth rotations/folds) lie accurately in range(P)
//          with no staircase boundary stretch.
//   3. Exact Galerkin coarse operator A_c = P^T (F A F) P is assembled via a precomputed gather list (zero atomics on GPU),
//      guaranteed SPD regardless of material anisotropy, seams, contactAL, or legacy FILT.
//   4. Preconditioner M^-1 r:
//        - mode 1 (Additive 2-level Schwarz): z = omega * D^-1 r + P A_c^-1 P^T r  (0 extra fine SpMVs per PCG iter!)
//        - mode 2 (Symmetric Multiplicative V-cycle): pre-smooth -> residual -> restrict -> coarse solve -> prolong -> post-smooth
//          (2 extra fine SpMVs per PCG iter, much stronger convergence on stiff/high-res cloth).
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <queue>
#include <unordered_map>
#include <utility>
#include <vector>

#include "failoring/cloth.hpp"

namespace fl {

void ClothSolver::buildAmg() {
    const int N = vertexCount();
    const int radius = std::max(1, p_.cgAmgRadius);
    const int maxP = std::max(1, std::min(4, p_.cgAmgParents));
    if (amg_.valid && amg_.radius == radius && amg_.maxParents == maxP && amg_.patternVersion == patternVersion_ &&
        amg_.modelVersion == modelVersion_)
        return;

    amg_ = AmgData{};
    amg_.radius = radius;
    amg_.maxParents = maxP;
    amg_.patternVersion = patternVersion_;
    amg_.modelVersion = modelVersion_;
    if (N == 0) { amg_.valid = true; return; }

    // 1. Build 1-ring adjacency graph (triangle edges + seam links) so coarse basis bridges seams cleanly.
    std::vector<std::vector<int>> adj(N);
    auto addEdge = [&](int a, int b) {
        if (a == b || a < 0 || b < 0 || a >= N || b >= N) return;
        adj[a].push_back(b);
        adj[b].push_back(a);
    };
    for (const auto& t : tris_) {
        addEdge(t[0], t[1]);
        addEdge(t[1], t[2]);
        addEdge(t[2], t[0]);
    }
    for (const SeamC& s : seamC_) {
        addEdge(s.a, s.b0);
        addEdge(s.a, s.b1);
    }
    for (int i = 0; i < N; ++i) {
        auto& nb = adj[i];
        std::sort(nb.begin(), nb.end());
        nb.erase(std::unique(nb.begin(), nb.end()), nb.end());
    }

    // 2. Greedy Maximal Independent Set at hop distance `radius` over free vertices.
    std::vector<int> seedOf(N, -1);  // coarse id if vertex is a seed, else -1
    std::vector<char> covered(N, 0);
    std::vector<int> seeds;
    std::vector<int> dist(N, -1);
    std::vector<int> touched;
    std::queue<int> q;
    for (int i = 0; i < N; ++i) {
        if (w_[i] == 0 || covered[i]) continue;
        const int cid = static_cast<int>(seeds.size());
        seeds.push_back(i);
        seedOf[i] = cid;
        covered[i] = 1;
        dist[i] = 0;
        touched.clear();
        touched.push_back(i);
        q.push(i);
        while (!q.empty()) {
            const int u = q.front();
            q.pop();
            if (dist[u] >= radius) continue;
            for (int v : adj[u]) {
                if (dist[v] < 0) {
                    dist[v] = dist[u] + 1;
                    covered[v] = 1;
                    touched.push_back(v);
                    q.push(v);
                }
            }
        }
        for (int u : touched) dist[u] = -1;
    }

    const int Nc = static_cast<int>(seeds.size());
    amg_.nc = Nc;
    amg_.pCol.assign(4 * N, -1);
    amg_.pW.assign(4 * N, Real(0));
    if (Nc == 0) { amg_.valid = true; return; }

    // 3. Build prolongation weights P (maxP <= 4 parents per fine vertex).
    if (maxP == 1) {
        // Multi-source BFS Voronoi aggregation from all seeds simultaneously.
        std::vector<int> owner(N, -1);
        std::queue<int> bq;
        for (int c = 0; c < Nc; ++c) {
            owner[seeds[c]] = c;
            bq.push(seeds[c]);
        }
        while (!bq.empty()) {
            const int u = bq.front();
            bq.pop();
            for (int v : adj[u]) {
                if (w_[v] == 0 || owner[v] >= 0) continue;
                owner[v] = owner[u];
                bq.push(v);
            }
        }
        for (int i = 0; i < N; ++i) {
            if (w_[i] == 0) continue;
            if (owner[i] < 0) owner[i] = 0;
            amg_.pCol[4 * i] = owner[i];
            amg_.pW[4 * i] = Real(1);
        }
    } else {
        // Smooth harmonic hat functions: sparse relaxation of seed indicator functions over the 1-ring graph.
        // Seeds stay fixed at 1.0 for their own coarse DOF; pinned vertices stay 0 (homogeneous Dirichlet);
        // free non-seed vertices average their neighbors' basis vectors, keeping top `maxP` entries.
        using Entry = std::pair<int, Real>;
        std::vector<std::vector<Entry>> cur(N), nxt(N);
        for (int c = 0; c < Nc; ++c) cur[seeds[c]].push_back({c, Real(1)});
        const int sweeps = 4 * radius + 4;
        std::vector<Entry> acc;
        for (int sw = 0; sw < sweeps; ++sw) {
            for (int i = 0; i < N; ++i) {
                if (w_[i] == 0) { nxt[i].clear(); continue; }
                if (seedOf[i] >= 0) { nxt[i] = {{seedOf[i], Real(1)}}; continue; }
                acc.clear();
                int deg = 0;
                for (int nb : adj[i]) {
                    if (w_[nb] == 0) continue;
                    ++deg;
                    for (const auto& e : cur[nb]) {
                        bool found = false;
                        for (auto& a : acc)
                            if (a.first == e.first) { a.second += e.second; found = true; break; }
                        if (!found) acc.push_back(e);
                    }
                }
                if (deg > 0 && !acc.empty()) {
                    const Real inv = Real(1) / deg;
                    for (auto& a : acc) a.second *= inv;
                    std::sort(acc.begin(), acc.end(), [](const Entry& a, const Entry& b) { return a.second > b.second; });
                    if (static_cast<int>(acc.size()) > maxP) acc.resize(maxP);
                }
                nxt[i] = acc;
            }
            cur.swap(nxt);
        }
        // Fallback for any disconnected free vertex that never received weight: attach to nearest seed 0.
        for (int i = 0; i < N; ++i) {
            if (w_[i] == 0) continue;
            auto& v = cur[i];
            Real sum = 0;
            for (const auto& e : v) sum += e.second;
            if (sum <= 1e-12) {
                amg_.pCol[4 * i] = 0;
                amg_.pW[4 * i] = Real(1);
                continue;
            }
            // Drop negligible tail weights (< 3% of sum) to keep Galerkin sparsity tight, then renormalize.
            int outK = 0;
            Real keptSum = 0;
            for (size_t k = 0; k < v.size() && outK < maxP; ++k) {
                if (k == 0 || v[k].second >= Real(0.03) * sum) {
                    amg_.pCol[4 * i + outK] = v[k].first;
                    amg_.pW[4 * i + outK] = v[k].second;
                    keptSum += v[k].second;
                    ++outK;
                }
            }
            for (int k = 0; k < outK; ++k) amg_.pW[4 * i + k] /= keptSum;
        }
    }

    // 4. Build CSR transpose R = P^T (zero-atomic restriction on GPU).
    std::vector<std::vector<std::pair<int, Real>>> rRows(Nc);
    for (int i = 0; i < N; ++i)
        for (int m = 0; m < 4; ++m) {
            const int c = amg_.pCol[4 * i + m];
            if (c < 0) break;
            rRows[c].push_back({i, amg_.pW[4 * i + m]});
        }
    amg_.rStart.assign(Nc + 1, 0);
    for (int c = 0; c < Nc; ++c) {
        amg_.rStart[c] = static_cast<int>(amg_.rFine.size());
        for (const auto& pr : rRows[c]) {
            amg_.rFine.push_back(pr.first);
            amg_.rW.push_back(pr.second);
        }
    }
    amg_.rStart[Nc] = static_cast<int>(amg_.rFine.size());

    // 5. Build coarse sparsity pattern and Galerkin gather list: (A_c)_{IJ} = sum w_{iI} w_{jJ} tildeA_{ij}.
    std::vector<std::vector<int>> cNb(Nc);
    for (int c = 0; c < Nc; ++c) cNb[c].push_back(c);
    for (int i = 0; i < N; ++i) {
        if (amg_.pCol[4 * i] < 0) continue;
        for (int k = K_.rowStart[i]; k < K_.rowStart[i + 1]; ++k) {
            const int j = K_.col[k];
            if (amg_.pCol[4 * j] < 0) continue;
            for (int mi = 0; mi < 4; ++mi) {
                const int I = amg_.pCol[4 * i + mi];
                if (I < 0) break;
                for (int mj = 0; mj < 4; ++mj) {
                    const int J = amg_.pCol[4 * j + mj];
                    if (J < 0) break;
                    cNb[I].push_back(J);
                }
            }
        }
    }
    amg_.cRowStart.assign(Nc + 1, 0);
    amg_.cDiag.assign(Nc, 0);
    for (int I = 0; I < Nc; ++I) {
        auto& nb = cNb[I];
        std::sort(nb.begin(), nb.end());
        nb.erase(std::unique(nb.begin(), nb.end()), nb.end());
        amg_.cRowStart[I] = static_cast<int>(amg_.cCol.size());
        for (int J : nb) {
            if (J == I) amg_.cDiag[I] = static_cast<int>(amg_.cCol.size());
            amg_.cCol.push_back(J);
        }
    }
    amg_.cRowStart[Nc] = static_cast<int>(amg_.cCol.size());
    amg_.cNnz = amg_.cRowStart[Nc];

    auto findCoarse = [&](int I, int J) -> int {
        auto b = amg_.cCol.begin() + amg_.cRowStart[I], e = amg_.cCol.begin() + amg_.cRowStart[I + 1];
        auto it = std::lower_bound(b, e, J);
        return (it != e && *it == J) ? static_cast<int>(it - amg_.cCol.begin()) : -1;
    };

    struct CItem { int cblk, fineK, i, j; Real w; };
    std::vector<CItem> items;
    items.reserve(static_cast<size_t>(K_.rowStart[N]) * maxP);
    for (int i = 0; i < N; ++i) {
        if (amg_.pCol[4 * i] < 0) continue;
        for (int k = K_.rowStart[i]; k < K_.rowStart[i + 1]; ++k) {
            const int j = K_.col[k];
            if (amg_.pCol[4 * j] < 0) continue;
            for (int mi = 0; mi < 4; ++mi) {
                const int I = amg_.pCol[4 * i + mi];
                if (I < 0) break;
                const Real wi = amg_.pW[4 * i + mi];
                for (int mj = 0; mj < 4; ++mj) {
                    const int J = amg_.pCol[4 * j + mj];
                    if (J < 0) break;
                    const Real w = wi * amg_.pW[4 * j + mj];
                    const int cb = findCoarse(I, J);
                    if (cb >= 0) items.push_back({cb, k, i, j, w});
                }
            }
        }
    }
    std::sort(items.begin(), items.end(), [](const CItem& a, const CItem& b) {
        return a.cblk != b.cblk ? a.cblk < b.cblk : a.fineK < b.fineK;
    });
    amg_.cBlkStart.assign(amg_.cNnz + 1, 0);
    for (const CItem& it : items) ++amg_.cBlkStart[it.cblk + 1];
    for (int c = 0; c < amg_.cNnz; ++c) amg_.cBlkStart[c + 1] += amg_.cBlkStart[c];
    amg_.cBlkFine.resize(items.size());
    amg_.cBlkRow.resize(items.size());
    amg_.cBlkCol.resize(items.size());
    amg_.cBlkW.resize(items.size());
    for (size_t q = 0; q < items.size(); ++q) {
        amg_.cBlkFine[q] = items[q].fineK;
        amg_.cBlkRow[q] = items[q].i;
        amg_.cBlkCol[q] = items[q].j;
        amg_.cBlkW[q] = items[q].w;
    }

    amg_.cVal.assign(amg_.cNnz, Mat3());
    amg_.cPinv.assign(Nc, Mat3());
    amg_.rc.assign(Nc, Vec3());
    amg_.ec.assign(Nc, Vec3());
    amg_.cr.assign(Nc, Vec3());
    amg_.cz.assign(Nc, Vec3());
    amg_.cp.assign(Nc, Vec3());
    amg_.cAp.assign(Nc, Vec3());
    amg_.tmp1.assign(N, Vec3());
    amg_.tmp2.assign(N, Vec3());

    // Optional symbolic analysis for exact CPU coarse Cholesky (when cgAmgCoarseIters <= 0).
    const int n3 = 3 * Nc;
    amg_.csRowStart.assign(n3 + 1, 0);
    for (int I = 0; I < Nc; ++I) {
        const int len = amg_.cRowStart[I + 1] - amg_.cRowStart[I];
        for (int a = 0; a < 3; ++a) amg_.csRowStart[3 * I + a + 1] = amg_.csRowStart[3 * I + a] + 3 * len;
    }
    amg_.csCol.assign(amg_.csRowStart[n3], 0);
    for (int I = 0; I < Nc; ++I)
        for (int a = 0; a < 3; ++a) {
            int pos = amg_.csRowStart[3 * I + a];
            for (int k = amg_.cRowStart[I]; k < amg_.cRowStart[I + 1]; ++k)
                for (int b = 0; b < 3; ++b) amg_.csCol[pos++] = 3 * amg_.cCol[k] + b;
        }
    std::vector<double> cxyz(n3);
    for (int I = 0; I < Nc; ++I) {
        const Vec3& p = x_[seeds[I]];
        cxyz[3 * I] = p.x; cxyz[3 * I + 1] = p.y; cxyz[3 * I + 2] = p.z;
    }
    const std::vector<int> corder = nestedDissectionOrder(Nc, amg_.cRowStart, amg_.cCol, cxyz);
    std::vector<int> perm;
    perm.reserve(n3);
    for (int v : corder)
        for (int a = 0; a < 3; ++a) perm.push_back(3 * v + a);
    amg_.cChol.analyze(n3, amg_.csRowStart, amg_.csCol, perm);
    amg_.csVal.assign(amg_.csCol.size(), 0.0);
    amg_.csRhs.assign(n3, 0.0);
    amg_.csSol.assign(n3, 0.0);
    amg_.cholAnalyzed = true;
    amg_.valid = true;
}

static inline Mat3 mulMat3(const Mat3& A, const Mat3& B) {
    Mat3 C;
    for (int r = 0; r < 3; ++r)
        for (int c = 0; c < 3; ++c)
            C.m[3 * r + c] = A.m[3 * r] * B.m[c] + A.m[3 * r + 1] * B.m[3 + c] + A.m[3 * r + 2] * B.m[6 + c];
    return C;
}

void ClothSolver::assembleAmgCoarse(Real h2inv) {
    buildAmg();
    const int Nc = amg_.nc;
    if (Nc == 0) return;

    const bool hasHold = !alOn_;
    for (int cb = 0; cb < amg_.cNnz; ++cb) {
        Mat3 acc;
        acc.setZero();
        for (int q = amg_.cBlkStart[cb]; q < amg_.cBlkStart[cb + 1]; ++q) {
            const int fk = amg_.cBlkFine[q];
            const int i = amg_.cBlkRow[q], j = amg_.cBlkCol[q];
            const Real wt = amg_.cBlkW[q];
            Mat3 B = K_.val[fk];
            if (i == j) B.addDiag(mass_[i] * h2inv);
            if (hasHold) {
                if (contactActive_[i]) B = mulMat3(filt_[i], B);
                if (contactActive_[j]) B = mulMat3(B, filt_[j]);
            }
            for (int e = 0; e < 9; ++e) acc.m[e] += wt * B.m[e];
        }
        amg_.cVal[cb] = acc;
    }

    // Small diagonal regularization on nearly-singular coarse nodes (e.g. a coarse node whose vertices are all normal-locked)
    for (int I = 0; I < Nc; ++I) {
        Mat3& D = amg_.cVal[amg_.cDiag[I]];
        const Real tr = (D.m[0] + D.m[4] + D.m[8]) / 3.0;
        const Real reg = std::max(Real(1e-12), Real(1e-8) * tr);
        D.addDiag(reg);
        amg_.cPinv[I] = D.inverse();
    }

    if (p_.cgAmgCoarseIters <= 0 && amg_.cholAnalyzed) {
        for (int I = 0; I < Nc; ++I)
            for (int k = amg_.cRowStart[I]; k < amg_.cRowStart[I + 1]; ++k) {
                const Mat3& B = amg_.cVal[k];
                for (int a = 0; a < 3; ++a) {
                    const int base = amg_.csRowStart[3 * I + a] + 3 * (k - amg_.cRowStart[I]);
                    for (int b = 0; b < 3; ++b) amg_.csVal[base + b] = B.m[3 * a + b];
                }
            }
        amg_.cChol.factor(amg_.csVal);
    }
}

int ClothSolver::solveAmgCoarse(const std::vector<Vec3>& rhs, std::vector<Vec3>& x) {
    const int Nc = amg_.nc;
    if (Nc == 0) return 0;
    if (p_.cgAmgCoarseIters <= 0 && amg_.cholAnalyzed) {
        for (int I = 0; I < Nc; ++I) {
            amg_.csRhs[3 * I] = rhs[I].x;
            amg_.csRhs[3 * I + 1] = rhs[I].y;
            amg_.csRhs[3 * I + 2] = rhs[I].z;
        }
        amg_.cChol.solve(amg_.csRhs, amg_.csSol);
        for (int I = 0; I < Nc; ++I) x[I] = Vec3(amg_.csSol[3 * I], amg_.csSol[3 * I + 1], amg_.csSol[3 * I + 2]);
        return 0;
    }
    // Block-Jacobi PCG on the small coarse matrix (matches GPU single-workgroup coarse CG).
    x.assign(Nc, Vec3(0, 0, 0));
    Real b2 = 0;
    for (int I = 0; I < Nc; ++I) {
        amg_.cr[I] = rhs[I];
        amg_.cz[I] = amg_.cPinv[I] * rhs[I];
        amg_.cp[I] = amg_.cz[I];
        b2 += dot(rhs[I], rhs[I]);
    }
    if (b2 < 1e-30) return 0;
    const Real tol2 = Real(1e-6) * b2;  // 1e-3 relative residual on coarse solve
    Real rz = 0;
    for (int I = 0; I < Nc; ++I) rz += dot(amg_.cr[I], amg_.cz[I]);
    int it = 0;
    const int cap = std::max(1, p_.cgAmgCoarseIters);
    for (; it < cap; ++it) {
        Real pAp = 0;
        for (int I = 0; I < Nc; ++I) {
            Vec3 s(0, 0, 0);
            for (int k = amg_.cRowStart[I]; k < amg_.cRowStart[I + 1]; ++k) s += amg_.cVal[k] * amg_.cp[amg_.cCol[k]];
            amg_.cAp[I] = s;
            pAp += dot(amg_.cp[I], s);
        }
        if (pAp <= 0) break;
        const Real al = rz / pAp;
        Real r2 = 0, rzNew = 0;
        for (int I = 0; I < Nc; ++I) {
            x[I] += amg_.cp[I] * al;
            amg_.cr[I] -= amg_.cAp[I] * al;
            r2 += dot(amg_.cr[I], amg_.cr[I]);
        }
        if (r2 <= tol2) { ++it; break; }
        for (int I = 0; I < Nc; ++I) {
            amg_.cz[I] = amg_.cPinv[I] * amg_.cr[I];
            rzNew += dot(amg_.cr[I], amg_.cz[I]);
        }
        if (std::abs(rz) <= Real(1e-30)) break;
        const Real beta = rzNew / rz;
        rz = rzNew;
        for (int I = 0; I < Nc; ++I) amg_.cp[I] = amg_.cz[I] + amg_.cp[I] * beta;
    }
    return it;
}

void ClothSolver::applyAmgPrecond(Real h2inv, const std::vector<Vec3>& r, std::vector<Vec3>& z) {
    const int N = vertexCount();
    const int Nc = amg_.nc;
    const Real om = p_.cgAmgOmega;
    auto restrictVec = [&](const std::vector<Vec3>& fine, std::vector<Vec3>& coarse) {
        for (int I = 0; I < Nc; ++I) {
            Vec3 s(0, 0, 0);
            for (int q = amg_.rStart[I]; q < amg_.rStart[I + 1]; ++q) s += fine[amg_.rFine[q]] * amg_.rW[q];
            coarse[I] = s;
        }
    };
    auto fineMatvec = [&](const std::vector<Vec3>& in, std::vector<Vec3>& out) {
        for (int i = 0; i < N; ++i) {
            Vec3 s = in[i] * (mass_[i] * h2inv);
            for (int k = K_.rowStart[i]; k < K_.rowStart[i + 1]; ++k) s += K_.val[k] * in[K_.col[k]];
            out[i] = filt_[i] * s;
        }
    };

    if (p_.cgAmgMode == 1) {
        // Additive two-level Schwarz: z = omega * D^-1 r + P A_c^-1 P^T r  (0 extra fine SpMVs!)
        restrictVec(r, amg_.rc);
        solveAmgCoarse(amg_.rc, amg_.ec);
        for (int i = 0; i < N; ++i) {
            if (w_[i] == 0) { z[i] = Vec3(0, 0, 0); continue; }
            Vec3 c(0, 0, 0);
            for (int m = 0; m < 4; ++m) {
                const int I = amg_.pCol[4 * i + m];
                if (I < 0) break;
                c += amg_.ec[I] * amg_.pW[4 * i + m];
            }
            z[i] = filt_[i] * (precond_[i] * r[i] * om + c);
        }
        return;
    }

    if (p_.cgAmgMode == 4) {
        // Mode 4: Symmetric Block-Gauss-Seidel (1 forward sweep pre, 1 backward sweep post) + Coarse Grid!
        // On GPU this maps to greedy-colored block-GS (typically 6-8 colors on 2-ring cloth) or damped Chebyshev.
        for (int i = 0; i < N; ++i) {
            if (w_[i] == 0) { z[i] = Vec3(0, 0, 0); continue; }
            Vec3 acc = r[i];
            for (int k = K_.rowStart[i]; k < K_.diag[i]; ++k) acc -= K_.val[k] * z[K_.col[k]];
            z[i] = filt_[i] * (precond_[i] * acc);
        }
        fineMatvec(z, amg_.tmp1);
        for (int i = 0; i < N; ++i) amg_.tmp1[i] = r[i] - amg_.tmp1[i];
        restrictVec(amg_.tmp1, amg_.rc);
        solveAmgCoarse(amg_.rc, amg_.ec);
        for (int i = 0; i < N; ++i) {
            if (w_[i] == 0) continue;
            Vec3 c(0, 0, 0);
            for (int m = 0; m < 4; ++m) {
                const int I = amg_.pCol[4 * i + m];
                if (I < 0) break;
                c += amg_.ec[I] * amg_.pW[4 * i + m];
            }
            z[i] += filt_[i] * c;
        }
        for (int i = N - 1; i >= 0; --i) {
            if (w_[i] == 0) continue;
            Vec3 acc = r[i];
            for (int k = K_.rowStart[i]; k < K_.rowStart[i + 1]; ++k)
                if (k != K_.diag[i]) acc -= K_.val[k] * z[K_.col[k]];
            z[i] = filt_[i] * (precond_[i] * acc);
        }
        return;
    }

    // Symmetric Multiplicative V-cycle (mode 2 = 1-sweep damped Jacobi, mode 3 = 2-sweep Chebyshev smoother,
    // mode 4 = symmetric block Gauss-Seidel on CPU; GPU treats mode >= 3 as 2-sweep Chebyshev).
    const int sweeps = (p_.cgAmgMode >= 3) ? 2 : 1;
    auto smoothStep = [&](const std::vector<Vec3>& rhsV, std::vector<Vec3>& xV, Real w, bool fromZero) {
        if (fromZero) {
            for (int i = 0; i < N; ++i) xV[i] = w_[i] == 0 ? Vec3(0, 0, 0) : filt_[i] * (precond_[i] * rhsV[i] * w);
            return;
        }
        fineMatvec(xV, amg_.tmp2);
        for (int i = 0; i < N; ++i)
            if (w_[i] != 0) xV[i] += filt_[i] * (precond_[i] * (rhsV[i] - amg_.tmp2[i]) * w);
    };
    if (sweeps == 1) {
        smoothStep(r, z, om, true);
    } else {
        // 2-step SPD Chebyshev polynomial smoother on (0, 4.0]: w1 = 0.28, w2 = 0.55 (reversed in post-smooth for symmetry)
        smoothStep(r, z, Real(0.28), true);
        smoothStep(r, z, Real(0.55), false);
    }
    // 2. Residual r1 = r - F A z, restrict rc = P^T r1
    fineMatvec(z, amg_.tmp1);
    for (int i = 0; i < N; ++i) amg_.tmp1[i] = r[i] - amg_.tmp1[i];
    restrictVec(amg_.tmp1, amg_.rc);
    // 3. Coarse solve: ec = A_c^-1 rc
    solveAmgCoarse(amg_.rc, amg_.ec);
    // 4. Prolong: z += F P ec
    for (int i = 0; i < N; ++i) {
        if (w_[i] == 0) continue;
        Vec3 c(0, 0, 0);
        for (int m = 0; m < 4; ++m) {
            const int I = amg_.pCol[4 * i + m];
            if (I < 0) break;
            c += amg_.ec[I] * amg_.pW[4 * i + m];
        }
        z[i] += filt_[i] * c;
    }
    // 5. Post-smooth (exact adjoint of pre-smooth -> M^-1 is strictly SPD!)
    if (sweeps == 1) {
        smoothStep(r, z, om, false);
    } else {
        smoothStep(r, z, Real(0.55), false);
        smoothStep(r, z, Real(0.28), false);
    }
}

}  // namespace fl
