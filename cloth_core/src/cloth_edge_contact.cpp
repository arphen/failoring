// Body contact between the vertices (SolverParams::edgeContact, N/m; implicit integrator).
//
// The body contact of the solver acts on vertices. A cloth edge is as long as an arm is thick at the coarser qualities, so
// an edge can pass through a limb with both ends outside, and a sleeve pulled by its seam ends up threaded through the arm.
// Here the middle of each edge is held out of the body as well, by a penalty
//     E = 1/2 k max(0, -(phi(m) + a))^2,   m = (x_i + x_j) / 2,
// phi the signed distance to the body and a the depth a straight edge of length l has anyway on a limb of radius R:
// a = l^2 / (8 R), R = edgeContactRadius. So cloth lying on the skin feels nothing (its vertices carry it, with their
// friction), and an edge on its way through the body is pushed back out.
#include <algorithm>
#include <cmath>

#include "failoring/cloth.hpp"
#include "failoring/parallel.hpp"

namespace fl {

void ClothSolver::edgeContactSetup() {
    ecEdges_.clear();
    std::vector<std::pair<int, int>> e;
    for (const auto& t : tris_)
        for (int k = 0; k < 3; ++k) e.push_back({std::min(t[k], t[(k + 1) % 3]), std::max(t[k], t[(k + 1) % 3])});
    std::sort(e.begin(), e.end());
    e.erase(std::unique(e.begin(), e.end()), e.end());
    for (const auto& p : e) {
        EdgeContact c;
        c.a = p.first;
        c.b = p.second;
        c.len = length(restUV_[c.a] - restUV_[c.b]);
        c.allow = c.len * c.len / (8 * std::max(p_.edgeContactRadius, Real(0.005))) + 0.001;
        ecEdges_.push_back(c);
    }
}

// Which edges can touch in this Newton iteration, from the vertex distances just evaluated (contactPhi_): the middle is at
// most half a length nearer to the body than either end.
void ClothSolver::edgeContactCandidates() {
    if (ecEdges_.empty()) edgeContactSetup();
    ecCand_.clear();
    for (size_t e = 0; e < ecEdges_.size(); ++e) {
        const EdgeContact& c = ecEdges_[e];
        if (w_[c.a] + w_[c.b] == 0) continue;
        if (std::max(contactPhi_[c.a], contactPhi_[c.b]) < 0.5 * c.len + 0.02) ecCand_.push_back(static_cast<int>(e));
    }
}

// Called with the Newton step in hand: keeps the edges that this step could bring into the body (a middle moves no further
// than the longest vertex step) and returns the energy at the point the assembly was done at, from the distances it found.
Real ClothSolver::edgeContactNarrow(Real maxStep) {
    Real E = 0;
    size_t n = 0;
    for (size_t q = 0; q < ecCand_.size(); ++q) {
        const Real d = ecE_[q];
        if (d > 0) E += 0.5 * p_.edgeContact * d * d;
        if (d > -(1.1 * maxStep + 1e-3)) ecCand_[n++] = ecCand_[q];
    }
    ecCand_.resize(n);
    return E;
}

Real ClothSolver::edgeContactEnergy() const {
    const int n = static_cast<int>(ecCand_.size());
    ecE_.assign(static_cast<size_t>(n), 0.0);
    ThreadPool::get().parallelFor(n, 64, [&](int b, int e) {
        for (int q = b; q < e; ++q) {
            const EdgeContact& c = ecEdges_[static_cast<size_t>(ecCand_[static_cast<size_t>(q)])];
            Vec3 nrm;
            const Real d = -(collider_->eval((x_[c.a] + x_[c.b]) * 0.5, nrm) + c.allow);
            if (d > 0) ecE_[static_cast<size_t>(q)] = 0.5 * p_.edgeContact * d * d;
        }
    });
    Real E = 0;
    for (Real v : ecE_) E += v;
    return E;
}

void ClothSolver::edgeContactAssemble() {
    const int n = static_cast<int>(ecCand_.size());
    ecN_.assign(static_cast<size_t>(n), Vec3());
    ecE_.assign(static_cast<size_t>(n), 0.0);
    ThreadPool::get().parallelFor(n, 64, [&](int b, int e) {
        for (int q = b; q < e; ++q) {
            const EdgeContact& c = ecEdges_[static_cast<size_t>(ecCand_[static_cast<size_t>(q)])];
            ecE_[static_cast<size_t>(q)] = -(collider_->eval((x_[c.a] + x_[c.b]) * 0.5, ecN_[static_cast<size_t>(q)]) + c.allow);
        }
    });
    for (int q = 0; q < n; ++q) {
        const Real d = ecE_[static_cast<size_t>(q)];
        if (!(d > 0)) continue;
        const EdgeContact& c = ecEdges_[static_cast<size_t>(ecCand_[static_cast<size_t>(q)])];
        const Vec3& nrm = ecN_[static_cast<size_t>(q)];
        const Vec3 g = nrm * (-0.5 * p_.edgeContact * d);  // dE/dx_i = dE/dx_j
        grad_[c.a] += g;
        grad_[c.b] += g;
        const Real h = 0.25 * p_.edgeContact;
        K_.val[K_.diag[c.a]].addOuter(nrm, nrm, h);
        K_.val[K_.diag[c.b]].addOuter(nrm, nrm, h);
        K_.val[K_.find(c.a, c.b)].addOuter(nrm, nrm, h);
        K_.val[K_.find(c.b, c.a)].addOuter(nrm, nrm, h);
    }
}

}  // namespace fl
