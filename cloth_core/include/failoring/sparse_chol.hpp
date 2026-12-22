#pragma once
// Small sparse Cholesky (A = L L^T) for symmetric positive definite systems with a fixed sparsity pattern: analyse once,
// refactor numerically whenever values change.
//
// Numeric factorisation: left-looking over dense panels (columns with nearly the same structure, "supernodes", merged
// where that costs few extra zeros and cut to at most kPanel columns), with a small SIMD matrix-multiply kernel, spread
// over the thread pool. A panel takes the updates of the panels it depends on in one fixed order, so the factor has the
// same bits for any number of threads.
// The original up-looking algorithm (T. Davis, CSparse) is kept as factorReference() for cross-checking.
#include <cstdint>
#include <vector>

namespace fl {

class SparseCholesky {
public:
    static constexpr int kPanel = 48;
    // Full symmetric pattern in CSR (both triangles), `perm` maps new index -> original index
    // (a fill-reducing ordering). Values are later supplied in the same CSR entry order.
    void analyze(int n, const std::vector<int>& rowStart, const std::vector<int>& col, const std::vector<int>& perm);
    // Numeric factorisation. Returns false if the matrix is not positive definite.
    bool factor(const std::vector<double>& valFull);
    // The same in single precision: about twice as fast, relative error around 1e-7 times the condition number. Good for
    // a Newton direction (the next iteration corrects it), not for a system that must be solved once and exactly.
    bool factorSingle(const std::vector<double>& valFull);
    bool factorReference(const std::vector<double>& valFull);  // simple up-looking version (slow)
    int supernodeCount() const { return nsuper_; }
    // Solve A x = b (original ordering).
    void solve(const std::vector<double>& b, std::vector<double>& x) const;
    long long nnzL() const { return Lp_.empty() ? 0 : static_cast<long long>(Lp_[n_]); }
    // Floating-point operations of one numeric factorisation: sum over columns of c^2 for column count c (approx.)
    double flops() const {
        double f = 0;
        for (int j = 0; j < n_; ++j) { const double c = Lp_[j + 1] - Lp_[j]; f += c * c; }
        return f;
    }
    int size() const { return n_; }

private:
    int ereach(int k, std::vector<int>& s) const;
    std::vector<int> rowPatStart_, rowPat_;  // cached nonzero pattern of every row of L (topological order)
    int n_ = 0;
    std::vector<int> perm_, iperm_;
    std::vector<int> Ap_, Ai_, slot_, parent_, Lp_, Li_;
    std::vector<double> Ax_, Lx_;            // Lx_: reference factor only
    mutable std::vector<int> mark_, stack_;
    mutable int stamp_ = 0;
    mutable std::vector<double> work_, y_;
    std::vector<int> next_;
    bool simplicial_ = false;                // the last factorisation was factorReference()

    // panels: columns [first, first + w), rows R[0..nr) with R[0..w) = the panel's own columns
    struct Panel {
        int first = 0, w = 0, nr = 0;
        int rows = 0;                        // offset into pRows_
        std::int64_t diag = 0, low = 0;      // offsets into the values: w x w diagonal block (column major), rows below it
                                             // packed in strips of kMR rows (strip after strip, row index fastest)
        int parent = -1;
        int upd0 = 0, upd1 = 0;              // its updates: range in upds_
        int tgt0 = 0, tgt1 = 0;              // the panels it updates: range in tgts_
        double flops = 0;
    };
    struct Update { int src, p0, p1; };      // rows [p0, p1) (counted from the row below the diagonal block) of `src`
    int nsuper_ = 0;
    std::vector<Panel> panels_;
    std::vector<int> pRows_, panelOf_;
    std::vector<Update> upds_;
    std::vector<int> tgts_;
    size_t valSize_ = 0;
    std::vector<double> pValD_;              // the factor, in the precision of the last factorisation
    std::vector<float> pValF_;
    bool single_ = false;
    mutable std::vector<float> yF_;
    template <class T> std::vector<T>& vals() { if constexpr (sizeof(T) == sizeof(float)) return pValF_; else return pValD_; }
    template <class T> const std::vector<T>& vals() const { if constexpr (sizeof(T) == sizeof(float)) return pValF_; else return pValD_; }
    std::vector<int> LCp_, LCi_, LCsrc_;     // lower-triangular CSC of A: column -> rows, index into Ax_

    // scheduling (which thread does what; never changes the numbers)
    int schedThreads_ = 0;
    std::vector<int> subtreeOf_;             // panel -> subtree task, -1 = scheduled on its own
    std::vector<std::vector<int>> subtrees_;
    void schedule(int threads);

    struct Scratch { std::vector<int> rel; std::vector<double> work, packB; };
    std::vector<Scratch> scratch_;
    template <class T> bool run(const std::vector<double>& val);
    template <class T> void loadPanel(int s, Scratch& w);
    template <class T> void applyUpdate(int s, const Update& u, Scratch& w);
    template <class T> bool finishPanel(int s, Scratch& w);
    template <class T> void substitute(T* y) const;
};

// Geometric nested-dissection ordering of a graph (block-level). `rowStart/col` is the adjacency
// (self entries allowed), `xyz` are vertex coordinates used to pick separators. Returns new->old.
std::vector<int> nestedDissectionOrder(int n, const std::vector<int>& rowStart, const std::vector<int>& col,
                                       const std::vector<double>& xyz);

}  // namespace fl
