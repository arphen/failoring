#include "failoring/sparse_chol.hpp"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <functional>
#include <numeric>
#if !defined(__wasm__)
#include <mutex>
#include <thread>
#endif

#include "failoring/parallel.hpp"

namespace fl {

namespace {

// ---- the matrix-multiply tile: out(kMR x NR) = sum_k a[k] b[k]^T ----
// GCC and clang vector extensions: SSE2 on x86, NEON (with fused multiply-add) on Apple silicon, SIMD128 in wasm.
constexpr int kMR = 8;    // rows per tile and per packed strip, both precisions
#if defined(__AVX__)
constexpr int kVB = 32;   // vector size in bytes
#else
constexpr int kVB = 16;
#endif
typedef double VecD __attribute__((vector_size(kVB)));
typedef float VecF __attribute__((vector_size(kVB)));
template <class T> struct Simd;
template <> struct Simd<double> { using V = VecD; static constexpr int NR = 4; };
template <> struct Simd<float> {
    using V = VecF;
#if defined(__aarch64__)
    static constexpr int NR = 8;  // 16 accumulators keep four FMA pipes busy
#else
    static constexpr int NR = 4;
#endif
};
constexpr int kMaxNR = 8;
template <class T> inline typename Simd<T>::V vload(const T* p) { typename Simd<T>::V v; std::memcpy(&v, p, kVB); return v; }
template <class T> inline void vstore(T* p, typename Simd<T>::V v) { std::memcpy(p, &v, kVB); }

template <class T>
inline void tile(int depth, const T* __restrict a, const T* __restrict b, T* __restrict out) {
    using V = typename Simd<T>::V;
    constexpr int NR = Simd<T>::NR, VL = kVB / static_cast<int>(sizeof(T)), NV = kMR / VL;
    V c[NR][NV];
    for (int j = 0; j < NR; ++j)
        for (int v = 0; v < NV; ++v) c[j][v] = V{};
    for (int k = 0; k < depth; ++k, a += kMR, b += NR) {
        V av[NV];
        for (int v = 0; v < NV; ++v) av[v] = vload<T>(a + v * VL);
        for (int j = 0; j < NR; ++j) {
            const V bj = b[j] - V{};
            for (int v = 0; v < NV; ++v) c[j][v] += av[v] * bj;
        }
    }
    for (int j = 0; j < NR; ++j)
        for (int v = 0; v < NV; ++v) vstore<T>(out + j * kMR + v * VL, c[j][v]);
}

inline int strips(int rows) { return (rows + kMR - 1) / kMR; }

}  // namespace

void SparseCholesky::analyze(int n, const std::vector<int>& rowStart, const std::vector<int>& col, const std::vector<int>& perm) {
    n_ = n;
    perm_ = perm;
    iperm_.assign(n, 0);
    for (int i = 0; i < n; ++i) iperm_[perm_[i]] = i;

    // permuted upper-triangular CSC pattern (entry (r,c) -> column iperm[c], row iperm[r], kept if row <= column)
    std::vector<int> cnt(n + 1, 0);
    for (int r = 0; r < n; ++r)
        for (int e = rowStart[r]; e < rowStart[r + 1]; ++e) {
            const int pr = iperm_[r], pc = iperm_[col[e]];
            if (pr <= pc) cnt[pc + 1]++;
        }
    Ap_.assign(n + 1, 0);
    for (int k = 0; k < n; ++k) Ap_[k + 1] = Ap_[k] + cnt[k + 1];
    Ai_.assign(Ap_[n], 0);
    slot_.assign(col.size(), -1);
    std::vector<int> fill(Ap_.begin(), Ap_.end() - 1);
    for (int r = 0; r < n; ++r)
        for (int e = rowStart[r]; e < rowStart[r + 1]; ++e) {
            const int pr = iperm_[r], pc = iperm_[col[e]];
            if (pr <= pc) {
                const int p = fill[pc]++;
                Ai_[p] = pr;
                slot_[e] = p;
            }
        }
    Ax_.assign(Ap_[n], 0.0);

    // elimination tree
    parent_.assign(n, -1);
    std::vector<int> ancestor(n, -1);
    for (int k = 0; k < n; ++k)
        for (int p = Ap_[k]; p < Ap_[k + 1]; ++p) {
            int i = Ai_[p];
            while (i != -1 && i < k) {
                const int inext = ancestor[i];
                ancestor[i] = k;
                if (inext == -1) parent_[i] = k;
                i = inext;
            }
        }

    // symbolic: column counts from the row patterns
    mark_.assign(n, 0);
    stamp_ = 0;
    std::vector<int> s(n), colCount(n, 0);
    rowPatStart_.assign(n + 1, 0);
    rowPat_.clear();
    stack_.reserve(n);
    for (int k = 0; k < n; ++k) {
        const int top = ereach(k, s);
        for (int t = top; t < n; ++t) {
            colCount[s[t]]++;
            rowPat_.push_back(s[t]);
        }
        colCount[k]++;
        rowPatStart_[k + 1] = static_cast<int>(rowPat_.size());
    }
    Lp_.assign(n + 1, 0);
    for (int k = 0; k < n; ++k) Lp_[k + 1] = Lp_[k] + colCount[k];
    Li_.assign(Lp_[n], 0);
    Lx_.clear();  // allocated by factorReference()
    {   // full pattern of L, rows ascending in every column (diagonal first)
        std::vector<int> pos(Lp_.begin(), Lp_.end() - 1);
        for (int k = 0; k < n; ++k) {
            for (int t = rowPatStart_[k]; t < rowPatStart_[k + 1]; ++t) Li_[pos[rowPat_[t]]++] = k;
            Li_[pos[k]++] = k;
        }
        // NOTE: rows of column i arrive in increasing k, but the diagonal of column i is inserted at step k=i,
        // before any row k>i, so it is first. Rows of earlier steps never precede it (rowPat has i<k only).
    }
    simplicial_ = false;
    // ---- panels ----
    // Fundamental supernodes (column j joins j-1 when its structure is exactly j-1's without the diagonal), then a child
    // merged into its parent when they are neighbours and the merge stores few extra zeros: wide panels run at the speed
    // of the matrix-multiply kernel, the slivers at the leaves of the tree do not.
    struct Node { int first, w, low; double zeros; };  // columns [first, first + w), `low` rows below them
    std::vector<Node> st;
    auto parentCol = [&](const Node& a) { return parent_[a.first + a.w - 1]; };
    for (int j = 0; j < n;) {
        int e = j + 1;
        while (e < n && parent_[e - 1] == e && colCount[e - 1] == colCount[e] + 1) ++e;
        Node nd{j, e - j, colCount[e - 1] - 1, 0};
        while (!st.empty()) {
            const Node& c = st.back();
            if (parentCol(c) < nd.first || parentCol(c) >= nd.first + nd.w) break;
            const int w = c.w + nd.w;
            // each of the child's columns gets the parent's whole structure
            const double extra = double(c.w) * (nd.w + nd.low - c.low);
            const double zeros = c.zeros + nd.zeros + extra;
            const double size = 0.5 * double(w) * (w + 1) + double(w) * nd.low;
            const double frac = zeros / size;
            const bool ok = w <= 12 ? frac < 0.5 : w <= 24 ? frac < 0.25 : w <= kPanel ? frac < 0.12 : frac < 0.04;
            if (!ok) break;
            nd = Node{c.first, w, nd.low, zeros};
            st.pop_back();
        }
        st.push_back(nd);
        j = e;
    }
    panels_.clear();
    pRows_.clear();
    panelOf_.assign(n, 0);
    std::int64_t off = 0;
    for (const Node& nd : st) {
        const int parts = (nd.w + kPanel - 1) / kPanel;
        const int last = nd.first + nd.w - 1;
        for (int q = 0; q < parts; ++q) {
            // cuts on whole vertices (3 columns)
            const int c0 = std::min(nd.w, (nd.w * q / parts + 2) / 3 * 3), c1 = q + 1 == parts ? nd.w : std::min(nd.w, (nd.w * (q + 1) / parts + 2) / 3 * 3);
            if (c1 <= c0) continue;
            Panel P;
            P.first = nd.first + c0;
            P.w = c1 - c0;
            P.rows = static_cast<int>(pRows_.size());
            for (int c = P.first; c < nd.first + nd.w; ++c) pRows_.push_back(c);
            for (int t = Lp_[last] + 1; t < Lp_[last + 1]; ++t) pRows_.push_back(Li_[t]);
            P.nr = static_cast<int>(pRows_.size()) - P.rows;
            P.diag = off;
            off += static_cast<std::int64_t>(P.nr) * P.w;  // working copy, column major; its top w x w block is the factor's
            P.low = off;
            off += static_cast<std::int64_t>(strips(P.nr - P.w)) * kMR * P.w;
            for (int c = P.first; c < P.first + P.w; ++c) panelOf_[c] = static_cast<int>(panels_.size());
            panels_.push_back(P);
        }
    }
    nsuper_ = static_cast<int>(panels_.size());
    valSize_ = static_cast<size_t>(off);
    std::vector<double>().swap(pValD_);  // sized by the first factorisation of that precision
    std::vector<float>().swap(pValF_);
    // who updates whom: panel d updates every panel that holds one of its rows below the diagonal block
    std::vector<std::vector<Update>> ul(nsuper_);
    tgts_.clear();
    for (int d = 0; d < nsuper_; ++d) {
        Panel& P = panels_[d];
        const int* R = &pRows_[P.rows] + P.w;
        const int m = P.nr - P.w;
        P.parent = m > 0 ? panelOf_[R[0]] : -1;
        P.tgt0 = static_cast<int>(tgts_.size());
        P.flops += double(P.w) * P.w * P.nr;
        for (int p0 = 0; p0 < m;) {
            const int t = panelOf_[R[p0]];
            int p1 = p0;
            while (p1 < m && panelOf_[R[p1]] == t) ++p1;
            ul[t].push_back({d, p0, p1});
            panels_[t].flops += 2.0 * P.w * (p1 - p0) * (m - p0) + 40.0 * (p1 - p0 + 4);
            tgts_.push_back(t);
            p0 = p1;
        }
        P.tgt1 = static_cast<int>(tgts_.size());
    }
    upds_.clear();
    for (int s2 = 0; s2 < nsuper_; ++s2) {
        panels_[s2].upd0 = static_cast<int>(upds_.size());
        upds_.insert(upds_.end(), ul[s2].begin(), ul[s2].end());
        panels_[s2].upd1 = static_cast<int>(upds_.size());
    }
    {   // lower CSC of A (entry (r,k) with r<=k in the upper CSC is lower entry (k,r) of column r)
        std::vector<int> cc(n + 1, 0);
        for (int k = 0; k < n; ++k)
            for (int p = Ap_[k]; p < Ap_[k + 1]; ++p) cc[Ai_[p] + 1]++;
        LCp_.assign(n + 1, 0);
        for (int j = 0; j < n; ++j) LCp_[j + 1] = LCp_[j] + cc[j + 1];
        LCi_.assign(LCp_[n], 0);
        LCsrc_.assign(LCp_[n], 0);
        std::vector<int> at(LCp_.begin(), LCp_.end() - 1);
        for (int k = 0; k < n; ++k)
            for (int p = Ap_[k]; p < Ap_[k + 1]; ++p) {
                const int q = at[Ai_[p]]++;
                LCi_[q] = k;
                LCsrc_[q] = p;
            }
    }
    schedThreads_ = 0;
    scratch_.clear();
    work_.assign(n, 0.0);
    y_.assign(n, 0.0);
    next_.assign(n, 0);
}

// Pattern of row k of L (columns i < k), in topological order, stored in s[top..n-1].
int SparseCholesky::ereach(int k, std::vector<int>& s) const {
    int top = n_;
    ++stamp_;
    mark_[k] = stamp_;
    std::vector<int>& stack = stack_;
    for (int p = Ap_[k]; p < Ap_[k + 1]; ++p) {
        int i = Ai_[p];
        if (i > k) continue;
        int len = 0;
        stack.clear();
        for (; mark_[i] != stamp_; i = parent_[i]) {
            stack.push_back(i);
            ++len;
            mark_[i] = stamp_;
        }
        while (len > 0) s[--top] = stack[--len];
    }
    return top;
}

// Splits the panel tree into subtrees that one thread factors on its own; the panels above them are scheduled one by one.
void SparseCholesky::schedule(int threads) {
    schedThreads_ = threads;
    scratch_.resize(static_cast<size_t>(threads));
    for (Scratch& w : scratch_) {
        w.rel.assign(static_cast<size_t>(n_), 0);
        w.packB.assign(static_cast<size_t>(kPanel) * kMaxNR, 0.0);
        w.work.assign(static_cast<size_t>(kPanel + kMaxNR) * kPanel, 0.0);
    }
    subtreeOf_.assign(static_cast<size_t>(nsuper_), -1);
    subtrees_.clear();
    if (threads <= 1) return;
    std::vector<double> sub(static_cast<size_t>(nsuper_), 0.0);
    double total = 0;
    for (int s = 0; s < nsuper_; ++s) {
        sub[s] += panels_[s].flops;
        total += panels_[s].flops;
        if (panels_[s].parent >= 0) sub[panels_[s].parent] += sub[s];
    }
    const double limit = std::max(total / (6.0 * threads), 2e4);
    // a panel is inside a subtree task when its own subtree is small; the task's root is the highest such panel.
    // Small neighbouring subtrees share a task.
    std::vector<int> rootOf(static_cast<size_t>(nsuper_), -1);
    for (int s = nsuper_ - 1; s >= 0; --s) {
        if (sub[s] > limit) continue;
        const int p = panels_[s].parent;
        rootOf[s] = p >= 0 && rootOf[p] >= 0 ? rootOf[p] : s;
    }
    // All panels of a subtree go to one task, wherever they stand in the order: with several separate garments the panels of
    // one can lie between those of another, and a subtree cut in two would be two tasks that read each other's unfinished
    // panels.
    double acc = 1e300;
    std::vector<int> taskOf(static_cast<size_t>(nsuper_), -1);  // by subtree root
    for (int s = 0; s < nsuper_; ++s) {
        const int r = rootOf[s];
        if (r < 0) continue;
        if (taskOf[r] < 0) {
            if (acc + sub[r] > limit) { subtrees_.emplace_back(); acc = 0; }
            acc += sub[r];
            taskOf[r] = static_cast<int>(subtrees_.size()) - 1;
        }
        subtreeOf_[s] = taskOf[r];
        subtrees_[static_cast<size_t>(taskOf[r])].push_back(s);
    }
}

template <class T>
void SparseCholesky::loadPanel(int s, Scratch& w) {
    const Panel& P = panels_[s];
    T* B = &vals<T>()[P.diag];
    std::fill(B, B + static_cast<std::int64_t>(P.nr) * P.w, T(0));
    const int* R = &pRows_[P.rows];
    for (int i = 0; i < P.nr; ++i) w.rel[R[i]] = i;
    for (int j = 0; j < P.w; ++j) {
        T* c = B + static_cast<std::int64_t>(j) * P.nr;
        for (int q = LCp_[P.first + j]; q < LCp_[P.first + j + 1]; ++q) c[w.rel[LCi_[q]]] += static_cast<T>(Ax_[LCsrc_[q]]);
    }
}

// Panel s -= (rows of `src` from p0 on) (rows [p0, p1) of `src`)^T. w.rel maps a row to its place in panel s.
template <class T>
void SparseCholesky::applyUpdate(int s, const Update& u, Scratch& w) {
    const Panel& P = panels_[s];
    const Panel& D = panels_[u.src];
    T* B = &vals<T>()[P.diag];
    const T* low = &vals<T>()[D.low];
    const int* R = &pRows_[D.rows] + D.w;
    const int m = D.nr - D.w, wd = D.w, ns = strips(m), sl = kMR * wd;
    const int* rel = w.rel.data();
    T* pb = reinterpret_cast<T*>(w.packB.data());
    constexpr int NR = Simd<T>::NR, VL = kVB / static_cast<int>(sizeof(T)), NV = kMR / VL;
    alignas(32) T t[kMR * NR];
    for (int jb = u.p0; jb < u.p1; jb += NR) {
        const int nb = std::min(NR, u.p1 - jb);
        T* col[NR];
        for (int jj = 0; jj < NR; ++jj) {
            const int j = jb + std::min(jj, nb - 1);
            col[jj] = B + static_cast<std::int64_t>(R[j] - P.first) * P.nr;
            const T* src = low + static_cast<std::int64_t>(j / kMR) * sl + j % kMR;
            for (int k = 0; k < wd; ++k) pb[k * NR + jj] = src[k * kMR];
        }
        for (int q = jb / kMR; q < ns; ++q) {
            const int i0 = q * kMR, i1 = std::min(m, i0 + kMR);
            tile(wd, low + static_cast<std::int64_t>(q) * sl, pb, t);
            if (i0 >= jb + NR - 1 && i1 == i0 + kMR && rel[R[i1 - 1]] - rel[R[i0]] == kMR - 1) {
                const int r0 = rel[R[i0]];
                for (int jj = 0; jj < nb; ++jj) {
                    T* c = col[jj] + r0;
                    const T* tj = t + jj * kMR;
                    for (int v = 0; v < NV; ++v) vstore<T>(c + v * VL, vload<T>(c + v * VL) - vload<T>(tj + v * VL));
                }
            } else {
                for (int jj = 0; jj < nb; ++jj)
                    for (int i = std::max(i0, jb + jj); i < i1; ++i) col[jj][rel[R[i]]] -= t[jj * kMR + i - i0];
            }
        }
    }
}

// Dense factorisation of a panel (all updates applied): its diagonal block, then the rows below it, one packed strip at a
// time (X L^T = B, in column blocks of the kernel's width), which leaves them packed for the kernel.
template <class T>
bool SparseCholesky::finishPanel(int s, Scratch& w) {
    const Panel& P = panels_[s];
    constexpr int NR = Simd<T>::NR;
    const int nr = P.nr, wp = P.w;
    T* B = &vals<T>()[P.diag];
    T inv[kPanel];
    for (int c = 0; c < wp; ++c) {
        T* cc = B + static_cast<std::int64_t>(c) * nr;
        const T d = cc[c];
        if (!(d > 0) || !std::isfinite(d)) return false;
        const T sq = std::sqrt(d);
        inv[c] = T(1) / sq;
        cc[c] = sq;
        for (int i = c + 1; i < wp; ++i) cc[i] *= inv[c];
        for (int j = c + 1; j < wp; ++j) {
            T* cj = B + static_cast<std::int64_t>(j) * nr;
            const T l = cc[j];
            for (int i = j; i < wp; ++i) cj[i] -= cc[i] * l;
        }
    }
    const int m = nr - wp, ns = strips(m);
    if (m == 0) return true;
    // rows c0 .. c0 + NR of the diagonal block, columns before c0, packed for the kernel
    T* pk = reinterpret_cast<T*>(w.work.data());
    {
        T* q = pk;
        for (int c0 = 0; c0 < wp; c0 += NR)
            for (int k = 0; k < c0; ++k)
                for (int j = 0; j < NR; ++j) *q++ = c0 + j < wp ? B[static_cast<std::int64_t>(k) * nr + c0 + j] : T(0);
    }
    T* low = &vals<T>()[P.low];
    alignas(32) T t[kMR * kMaxNR];
    for (int q = 0; q < ns; ++q) {
        T* S = low + static_cast<std::int64_t>(q) * kMR * wp;
        const int have = std::min(kMR, m - q * kMR);
        for (int c = 0; c < wp; ++c) {
            const T* src = B + static_cast<std::int64_t>(c) * nr + wp + q * kMR;
            T* dst = S + c * kMR;
            for (int i = 0; i < have; ++i) dst[i] = src[i];
            for (int i = have; i < kMR; ++i) dst[i] = 0;
        }
        const T* pb = pk;
        for (int c0 = 0; c0 < wp; c0 += NR) {
            const int ce = std::min(wp, c0 + NR);
            if (c0 > 0) {
                tile<T>(c0, S, pb, t);
                pb += static_cast<std::int64_t>(c0) * NR;
            }
            for (int c = c0; c < ce; ++c) {
                T* x = S + c * kMR;
                if (c0 > 0) for (int i = 0; i < kMR; ++i) x[i] -= t[(c - c0) * kMR + i];
                for (int k = c0; k < c; ++k) {
                    const T l = B[static_cast<std::int64_t>(k) * nr + c];
                    const T* xk = S + k * kMR;
                    for (int i = 0; i < kMR; ++i) x[i] -= xk[i] * l;
                }
                for (int i = 0; i < kMR; ++i) x[i] *= inv[c];
            }
        }
    }
    return true;
}

bool SparseCholesky::factor(const std::vector<double>& val) { return run<double>(val); }
bool SparseCholesky::factorSingle(const std::vector<double>& val) { return run<float>(val); }

template <class T>
bool SparseCholesky::run(const std::vector<double>& val) {
    simplicial_ = false;
    single_ = sizeof(T) == sizeof(float);
    if (vals<T>().size() != valSize_) vals<T>().assign(valSize_, T(0));
    for (size_t e = 0; e < slot_.size(); ++e)
        if (slot_[e] >= 0) Ax_[slot_[e]] = val[e];
    ThreadPool& pool = ThreadPool::get();
    if (schedThreads_ != pool.threads()) schedule(pool.threads());
    auto whole = [&](int s, Scratch& w) {
        loadPanel<T>(s, w);
        for (int u = panels_[s].upd0; u < panels_[s].upd1; ++u) applyUpdate<T>(s, upds_[u], w);
        return finishPanel<T>(s, w);
    };
#if !defined(__wasm__)
    if (schedThreads_ > 1) {
        // Tasks: a subtree, or "carry on with panel s": apply its updates in order for as long as their sources are
        // done, factor it after the last one. The order of the updates is fixed, so the numbers never depend on timing.
        std::mutex mx;
        std::vector<int> ready;                          // >= 0 panel, < 0 subtree -1-k
        std::vector<char> done(static_cast<size_t>(nsuper_), 0), busy(static_cast<size_t>(nsuper_), 0);
        std::vector<int> cursor(static_cast<size_t>(nsuper_), 0);
        std::atomic<int> avail{0}, remaining{nsuper_};
        std::atomic<bool> failed{false};
        for (int s = nsuper_ - 1; s >= 0; --s)
            if (subtreeOf_[s] < 0 && panels_[s].upd0 == panels_[s].upd1) { ready.push_back(s); busy[s] = 1; }
        for (int k = static_cast<int>(subtrees_.size()) - 1; k >= 0; --k) ready.push_back(-1 - k);
        avail = static_cast<int>(ready.size());
        // under the lock: panel d is finished, wake the panels that were waiting for it
        auto publish = [&](int d) {
            done[d] = 1;
            for (int q = panels_[d].tgt0; q < panels_[d].tgt1; ++q) {
                const int s = tgts_[q];
                if (subtreeOf_[s] >= 0 || busy[s]) continue;
                if (done[upds_[panels_[s].upd0 + cursor[s]].src]) { busy[s] = 1; ready.push_back(s); }
            }
        };
        pool.runOnAll([&](int id) {
            Scratch& w = scratch_[static_cast<size_t>(id)];
            int idle = 0;
            while (remaining.load(std::memory_order_acquire) > 0 && !failed.load(std::memory_order_relaxed)) {
                if (avail.load(std::memory_order_acquire) <= 0) {
                    if (++idle > 2000) std::this_thread::yield();
                    continue;
                }
                int task = 0;
                {
                    std::lock_guard<std::mutex> l(mx);
                    if (ready.empty()) continue;
                    // panels before subtrees, the lowest (deepest in the tree) first: they hold others up
                    size_t best = ready.size() - 1;
                    for (size_t i = 0; i < ready.size(); ++i)
                        if (ready[i] >= 0 && (ready[best] < 0 || ready[i] < ready[best])) best = i;
                    task = ready[best];
                    ready.erase(ready.begin() + static_cast<std::ptrdiff_t>(best));
                    avail.store(static_cast<int>(ready.size()), std::memory_order_release);
                }
                idle = 0;
                if (task < 0) {
                    const std::vector<int>& list = subtrees_[static_cast<size_t>(-1 - task)];
                    for (int s : list)
                        if (!whole(s, w)) { failed = true; return; }
                    std::lock_guard<std::mutex> l(mx);
                    for (int s : list) publish(s);
                    avail.store(static_cast<int>(ready.size()), std::memory_order_release);
                    remaining.fetch_sub(static_cast<int>(list.size()), std::memory_order_acq_rel);
                    continue;
                }
                const Panel& P = panels_[task];
                const int nu = P.upd1 - P.upd0;
                int at, stopAt;
                {
                    std::lock_guard<std::mutex> l(mx);
                    at = stopAt = cursor[task];
                    while (stopAt < nu && done[upds_[P.upd0 + stopAt].src]) ++stopAt;
                }
                if (at == 0) loadPanel<T>(task, w);
                else for (int i = 0; i < P.nr; ++i) w.rel[pRows_[P.rows + i]] = i;
                for (;;) {
                    for (; at < stopAt; ++at) applyUpdate<T>(task, upds_[P.upd0 + at], w);
                    if (at == nu) {
                        if (!finishPanel<T>(task, w)) { failed = true; return; }
                        std::lock_guard<std::mutex> l(mx);
                        publish(task);
                        avail.store(static_cast<int>(ready.size()), std::memory_order_release);
                        remaining.fetch_sub(1, std::memory_order_acq_rel);
                        break;
                    }
                    std::lock_guard<std::mutex> l(mx);
                    while (stopAt < nu && done[upds_[P.upd0 + stopAt].src]) ++stopAt;
                    if (stopAt == at) { cursor[task] = at; busy[task] = 0; break; }  // wait: publish() brings it back
                }
            }
        });
        return !failed;
    }
#endif
    for (int s = 0; s < nsuper_; ++s)
        if (!whole(s, scratch_[0])) return false;
    return true;
}

bool SparseCholesky::factorReference(const std::vector<double>& val) {
    for (size_t e = 0; e < slot_.size(); ++e)
        if (slot_[e] >= 0) Ax_[slot_[e]] = val[e];
    simplicial_ = true;
    Lx_.assign(Lp_[n_], 0.0);
    for (int k = 0; k < n_; ++k) next_[k] = Lp_[k];
    std::vector<double>& x = work_;
    std::fill(x.begin(), x.end(), 0.0);
    for (int k = 0; k < n_; ++k) {
        for (int p = Ap_[k]; p < Ap_[k + 1]; ++p) x[Ai_[p]] = Ax_[p];
        double d = x[k];
        x[k] = 0;
        for (int t = rowPatStart_[k]; t < rowPatStart_[k + 1]; ++t) {
            const int i = rowPat_[t];
            const double lki = x[i] / Lx_[Lp_[i]];
            x[i] = 0;
            for (int p = Lp_[i] + 1; p < next_[i]; ++p) x[Li_[p]] -= Lx_[p] * lki;
            d -= lki * lki;
            const int p = next_[i]++;
            Li_[p] = k;
            Lx_[p] = lki;
        }
        if (!(d > 0)) return false;
        const int p = next_[k]++;
        Li_[p] = k;
        Lx_[p] = std::sqrt(d);
    }
    return true;
}

template <class T>
void SparseCholesky::substitute(T* y) const {
    using V = typename Simd<T>::V;
    constexpr int VL = kVB / static_cast<int>(sizeof(T)), NV = kMR / VL;
    const T* val = vals<T>().data();
    for (const Panel& P : panels_) {  // L y = b
        const T* B = val + P.diag;
        const int* R = pRows_.data() + P.rows + P.w;
        T* yp = y + P.first;
        for (int c = 0; c < P.w; ++c) {
            const T* cc = B + static_cast<std::int64_t>(c) * P.nr;
            const T v = yp[c] /= cc[c];
            for (int i = c + 1; i < P.w; ++i) yp[i] -= cc[i] * v;
        }
        const int m = P.nr - P.w;
        const T* a = val + P.low;
        for (int i0 = 0; i0 < m; i0 += kMR) {
            V acc[NV];
            for (int v = 0; v < NV; ++v) acc[v] = V{};
            for (int c = 0; c < P.w; ++c, a += kMR) {
                const V yc = yp[c] - V{};
                for (int v = 0; v < NV; ++v) acc[v] += vload<T>(a + v * VL) * yc;
            }
            T t[kMR];
            for (int v = 0; v < NV; ++v) vstore<T>(t + v * VL, acc[v]);
            for (int i = i0; i < std::min(m, i0 + kMR); ++i) y[R[i]] -= t[i - i0];
        }
    }
    for (int s = nsuper_ - 1; s >= 0; --s) {  // L^T x = y
        const Panel& P = panels_[s];
        const T* B = val + P.diag;
        const int* R = pRows_.data() + P.rows + P.w;
        T* yp = y + P.first;
        const int m = P.nr - P.w;
        const T* a = val + P.low;
        for (int i0 = 0; i0 < m; i0 += kMR) {
            T g[kMR] = {0};
            for (int i = i0; i < std::min(m, i0 + kMR); ++i) g[i - i0] = y[R[i]];
            V gv[NV];
            for (int v = 0; v < NV; ++v) gv[v] = vload<T>(g + v * VL);
            for (int c = 0; c < P.w; ++c, a += kMR) {
                V acc = V{};
                for (int v = 0; v < NV; ++v) acc += vload<T>(a + v * VL) * gv[v];
                T h = 0;
                for (int l = 0; l < VL; ++l) h += acc[l];
                yp[c] -= h;
            }
        }
        for (int c = P.w - 1; c >= 0; --c) {
            const T* cc = B + static_cast<std::int64_t>(c) * P.nr;
            T v = yp[c];
            for (int i = c + 1; i < P.w; ++i) v -= cc[i] * yp[i];
            yp[c] = v / cc[c];
        }
    }
}

void SparseCholesky::solve(const std::vector<double>& b, std::vector<double>& x) const {
    x.resize(static_cast<size_t>(n_));
    if (single_ && !simplicial_) {
        yF_.resize(static_cast<size_t>(n_));
        // scaled to its largest entry: the right-hand sides of a nearly settled cloth would otherwise underflow
        double big = 0;
        for (int i = 0; i < n_; ++i) big = std::max(big, std::fabs(b[i]));
        if (!(big > 0)) { std::fill(x.begin(), x.end(), 0.0); return; }
        for (int i = 0; i < n_; ++i) yF_[i] = static_cast<float>(b[perm_[i]] / big);
        substitute<float>(yF_.data());
        for (int i = 0; i < n_; ++i) x[perm_[i]] = yF_[i] * big;
        return;
    }
    std::vector<double>& y = y_;
    for (int i = 0; i < n_; ++i) y[i] = b[perm_[i]];
    if (simplicial_) {
        for (int j = 0; j < n_; ++j) {
            y[j] /= Lx_[Lp_[j]];
            for (int p = Lp_[j] + 1; p < Lp_[j + 1]; ++p) y[Li_[p]] -= Lx_[p] * y[j];
        }
        for (int j = n_ - 1; j >= 0; --j) {
            for (int p = Lp_[j] + 1; p < Lp_[j + 1]; ++p) y[j] -= Lx_[p] * y[Li_[p]];
            y[j] /= Lx_[Lp_[j]];
        }
    } else substitute<double>(y.data());
    for (int i = 0; i < n_; ++i) x[perm_[i]] = y[i];
}

// ---------------------------------------------------------------------------
namespace {

struct NdCtx {
    const std::vector<int>& rs;
    const std::vector<int>& col;
    const std::vector<double>& xyz;
    std::vector<int> side;  // 0 = not in current set, 1 = left, 2 = right, 3 = separator
    std::vector<int> mate, seen;
    std::vector<int> order;
};

void ndRecurse(NdCtx& c, std::vector<int> verts) {
    if (verts.size() <= 24) {
        std::sort(verts.begin(), verts.end());
        for (int v : verts) c.order.push_back(v);
        return;
    }
    // Split at the median of a direction: the axes and the diagonals between them. The separator is a smallest set of
    // vertices touching every edge that crosses the cut (vertex cover of a bipartite graph, from a maximum matching);
    // the direction with the smallest separator wins.
    static const double dirs[9][3] = {{1, 0, 0}, {0, 1, 0}, {0, 0, 1}, {1, 1, 0}, {1, -1, 0}, {1, 0, 1}, {1, 0, -1}, {0, 1, 1}, {0, 1, -1}};
    const size_t mid = verts.size() / 2;
    std::vector<int> best, bestSep;
    std::vector<int> cand = verts;
    std::vector<int> L, stk;
    for (const auto& d : dirs) {
        auto key = [&](int v) { return d[0] * c.xyz[3 * v] + d[1] * c.xyz[3 * v + 1] + d[2] * c.xyz[3 * v + 2]; };
        std::sort(cand.begin(), cand.end(), [&](int p, int q) { const double a = key(p), b = key(q); return a < b || (a == b && p < q); });
        for (size_t i = 0; i < cand.size(); ++i) c.side[cand[i]] = i < mid ? 1 : 2;
        L.clear();
        for (size_t i = 0; i < mid; ++i) {
            const int v = cand[i];
            for (int e = c.rs[v]; e < c.rs[v + 1]; ++e)
                if (c.side[c.col[e]] == 2) { L.push_back(v); break; }
        }
        // maximum matching (augmenting paths), then Koenig: left vertices not reached + right vertices reached
        for (int v : cand) { c.mate[v] = -1; c.seen[v] = 0; }
        std::function<bool(int, int)> aug = [&](int v, int stamp) {
            for (int e = c.rs[v]; e < c.rs[v + 1]; ++e) {
                const int w = c.col[e];
                if (c.side[w] != 2 || c.seen[w] == stamp) continue;
                c.seen[w] = stamp;
                if (c.mate[w] < 0 || aug(c.mate[w], stamp)) { c.mate[w] = v; c.mate[v] = w; return true; }
            }
            return false;
        };
        int stamp = 0;
        for (int v : L) aug(v, ++stamp);
        ++stamp;
        stk.clear();
        for (int v : L) if (c.mate[v] < 0) { c.seen[v] = stamp; stk.push_back(v); }
        while (!stk.empty()) {
            const int v = stk.back();
            stk.pop_back();
            for (int e = c.rs[v]; e < c.rs[v + 1]; ++e) {
                const int w = c.col[e];
                if (c.side[w] != 2 || c.seen[w] == stamp) continue;
                c.seen[w] = stamp;
                const int u = c.mate[w];
                if (u >= 0 && c.seen[u] != stamp) { c.seen[u] = stamp; stk.push_back(u); }
            }
        }
        std::vector<int> sep;
        for (int v : L) if (c.seen[v] != stamp) sep.push_back(v);
        for (size_t i = mid; i < cand.size(); ++i) if (c.seen[cand[i]] == stamp) sep.push_back(cand[i]);
        if (best.empty() || sep.size() < bestSep.size()) { best = cand; bestSep.swap(sep); }
        for (int v : cand) c.side[v] = 0;
    }
    for (int v : bestSep) c.side[v] = 3;
    std::vector<int> left, right;
    std::vector<int>& sep = bestSep;
    for (size_t i = 0; i < best.size(); ++i)
        if (c.side[best[i]] != 3) (i < mid ? left : right).push_back(best[i]);
    // neighbours along the cut stay neighbours in the order: longer dense runs in the factor
    std::sort(sep.begin(), sep.end(), [&](int p, int q) {
        for (int a = 1; a >= -1; --a) { const int k = (a + 3) % 3; if (c.xyz[3 * p + k] != c.xyz[3 * q + k]) return c.xyz[3 * p + k] < c.xyz[3 * q + k]; }
        return p < q;
    });
    for (int v : verts) c.side[v] = 0;
    ndRecurse(c, std::move(left));
    ndRecurse(c, std::move(right));
    for (int v : sep) c.order.push_back(v);
}

}  // namespace

std::vector<int> nestedDissectionOrder(int n, const std::vector<int>& rowStart, const std::vector<int>& col, const std::vector<double>& xyz) {
    NdCtx c{rowStart, col, xyz, std::vector<int>(n, 0), std::vector<int>(n, -1), std::vector<int>(n, 0), {}};
    c.order.reserve(n);
    std::vector<int> all(n);
    std::iota(all.begin(), all.end(), 0);
    ndRecurse(c, std::move(all));
    return c.order;
}

}  // namespace fl
