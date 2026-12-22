#pragma once
#include <algorithm>
#include <cstdlib>
// The whole implicit substep on the GPU (Godot RenderingDevice compute; docs/GPU_SOLVER_NOTES.md, "The GPU substep").
//
// Runs the fast policy of fl::ClothSolver::stepImplicit for a whole frame in one submission: per substep the
// prediction, body contact, lagged friction, the Hessian and gradient (gathered, no float atomics), the filtered
// right-hand side, block-Jacobi CG for a fixed budget (stops on the CPU's tolerance through a GPU-side flag), the
// line search on the variational energy, strain limiting, the body push-out, self collision (spatial hash, Jacobi
// corrections) and the velocity update. The CPU uploads
// the state at the start of the frame and reads it back at the end; the model (constraints, pattern) and the body's
// distance grid are uploaded only when they change.
//
// Precision: float32. Positions are kept as the substep's start position XP plus the displacement U within the
// substep, so friction slip, inertia and the velocity come from U (precise to float rounding of U itself), not from
// differences of absolute positions near 1 m (6e-8 m resolution, above the friction's stick threshold).
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

#include <godot_cpp/variant/rid.hpp>

#include "failoring/cloth.hpp"
#include "failoring/sdf_grid.hpp"

namespace godot {
class RenderingDevice;
}

class GpuStep {
public:
    // What the cloth collides with this frame. Anything else (capsules, ellipsoids, cylinders) sets `unsupported`.
    // The body baked on the GPU instead of uploaded: the pose (vertices) and the mesh (triangles) of the body, whose distance grid the
    // stepper makes in the same submission as the solve (gpu_bake_kernels.inc). `stamp` changes with the pose, `mesh` with the triangles.
    struct BodyBake {
        const std::vector<fl::Vec3>* verts = nullptr;
        const std::vector<std::array<int, 3>>* tris = nullptr;
        fl::Real h = 0.007;       // fine sample spacing (SdfGridParams::h)
        fl::Real band = 0.006;    // the fine level is exact within this distance of the skin (SdfGridParams::band)
        int coarse = 6;           // coarse spacing = coarse * h (SdfGridParams::coarseRatio)
        unsigned long long stamp = 0, mesh = 0;
    };
    struct Scene {
        BodyBake bake;                                // set: the body is baked on the GPU and `grid` is ignored
        std::shared_ptr<const fl::SdfGrid> grid;      // the mesh body (may be null)
        std::vector<fl::Vec3> planes;                 // point, normal per plane
        std::vector<fl::Real> spheres;                // centre xyz, radius per sphere
        std::vector<fl::Real> boxes;                  // origin, three axes, half extents: 15 per box
        std::string unsupported;
    };
    ~GpuStep();
    // Creates the device and compiles the kernels on the first call (call it on the thread that steps). False when
    // there is no GPU device or a kernel does not compile; error() says why.
    bool ready();
    // One frame of the solver on the GPU. False (and nothing changed) when the GPU cannot run it: no device, the
    // solver uses something the GPU does not implement (reason()), or an upload failed (error()).
    bool stepFrame(fl::ClothSolver& s, const Scene& scene);
    // Which persistent kernels run (bit 0: CG up to pcgMax vertices, bit 1: line search, bit 2: strain passes); default all.
    void setPersistent(int bits) { persistentCg_ = (bits & 1) != 0; persistentLs_ = (bits & 2) != 0; persistentStrain_ = (bits & 4) != 0; fusePre_ = (bits & 8) != 0; fuseVi_ = (bits & 16) != 0; fusePost_ = (bits & 32) != 0; }
    const std::string& error() const { return error_; }
    const std::string& reason() const { return reason_; }   // last reason a frame stayed on the CPU
    std::string deviceName() const;
    double lastMs() const { return lastMs_; }               // wall time of the last GPU frame (uploads, GPU, read-back)
    double lastGpuMs() const { return lastGpuMs_; }         // of which submit to sync
    double lastUploadMs() const { return lastUploadMs_; }   // ... model, grid, parameters, state, uniform sets
    double lastRecordMs() const { return lastRecordMs_; }   // ... recording the compute list
    double lastReadMs() const { return lastReadMs_; }       // ... read-back and handing the state to the solver
    long long frames() const { return frames_; }
    double avgMs() const { int n = static_cast<int>(std::min<long long>(frames_, 64)); double a = 0; for (int i = 0; i < n; ++i) a += ring_[i]; return n ? a / n : 0.0; }   // mean wall time of the last 64 frames
    double minMs() const { int n = static_cast<int>(std::min<long long>(frames_, 64)); double m = 1e30; for (int i = 0; i < n; ++i) m = std::min(m, ring_[i]); return n ? m : 0.0; }
    int lastCgIterations() const { return lastCgIts_; }     // CG iterations summed over the substeps of the last frame
    int lastLsRejects() const { return lastLsRejects_; }    // substeps of the last frame whose line search failed
    int dispatchesPerFrame() const { return lastDispatches_; }
    // The baked body's distance and normal at points (colEval; for the tests): out holds 4 floats per point. force: bake again even
    // when the pose is the one already baked (timing). False when there is no GPU device.
    bool evalBody(const BodyBake& b, const std::vector<fl::Vec3>& pts, std::vector<float>& out, bool force = false);
    double lastBakeMs() const { return lastBakeMs_; }       // wall time of the last evalBody (bake and probe, with the sync)
    // The solver was replaced: upload its model on the next frame.
    void invalidate() { modelOf_ = nullptr; }

private:
    struct Buf { godot::RID rid; size_t bytes = 0; char type = 'f'; };
    struct Kernel {
        std::string name;
        std::vector<std::string> bufs;   // binding order
        godot::RID shader, pipeline, set;
        int setVersion = -1;
    };
    bool init();
    bool compile(Kernel& k, const std::string& body);
    void freeAll();
    bool buf(const std::string& name, size_t bytes, char type);   // (re)creates when too small
    bool upload(const std::string& name, const void* data, size_t bytes);
    bool uploadModel(fl::ClothSolver& s);
    bool uploadGrid(const fl::SdfGrid& g);
    // the body bake on the GPU
    bool initBake();
    bool prepareBake(const BodyBake& b, bool force, bool& dirty);   // sizes and uploads (CPU side); dirty: the grid must be baked this frame
    void recordBake(int64_t c);
    void gridParams(float* pf, int* pq) const;                       // the grid's entries of PF and PQ from the bake's dimensions
    bool bindSet(Kernel& k);
    void dispatch(int64_t cl, Kernel& k, int items, int a = 0, int b = 0, int c = 0);
    void dispatchOne(int64_t cl, Kernel& k, int items, int a = 0, int b = 0, int c = 0);
    void lineSearch(int64_t c, int N, int E, int gAll, int sub);
    void recordAmgVcycle(int64_t c, int N, int gN, int dstReg, int checkReg, int nit, int amgMode);
    bool fusePre_ = std::getenv("FL_NO_FUSE") == nullptr, fuseVi_ = fusePre_, fusePost_ = fusePre_;   // pre = predict + fricLag + contact, vertexInit = vertex + cgInit (+ Ap0 in cgAll), post = saveU + body + velocity
    bool cgRes_ = std::getenv("FL_CG_RES") != nullptr;   // diagnostics: print the residual the CG ends with (multi-dispatch CG only)
    bool knitAny_ = false;   // the model has knit-limited edges (SolverParams::cvfKnit)
    bool persistentCg_ = std::getenv("FL_NO_PCG") == nullptr;   // the CG loop in one workgroup (kernel cgAll) ...
    int pcgMax_ = std::getenv("FL_PCG_MAX") ? std::atoi(std::getenv("FL_PCG_MAX")) : 900;   // ... up to this many vertices (above it one core's memory traffic loses to the multi-core dispatches: 1078 vertices 15 ms against 13)
    bool persistentLs_ = std::getenv("FL_NO_PLS") == nullptr;   // the line search in one workgroup (lsAll)
    bool persistentStrain_ = std::getenv("FL_NO_PLS") == nullptr;   // the strain passes in one workgroup (strainAll)

    godot::RenderingDevice* rd_ = nullptr;
    bool tried_ = false;
    std::string error_, reason_;
    std::unordered_map<std::string, Buf> bufs_;
    int bufVersion_ = 0;   // bumps when any buffer is recreated (uniform sets are rebuilt)
    std::unordered_map<std::string, Kernel> k_;
    const fl::ClothSolver* modelOf_ = nullptr;
    int modelVersion_ = -1;
    fl::GpuModel model_;
    struct BakeDims {
        int nt = 0, nv = 0;
        fl::Vec3 fo, co;
        double h = 0, ch = 0;
        int bnx = 0, bny = 0, bnz = 0, cnx = 0, cny = 0, cnz = 0;
        int cells = 0, rowsTotal = 0, entryCap = 0;
        std::vector<int> jfaSteps;
    } bk_;
    std::unordered_map<std::string, Kernel> kb_;   // the bake kernels (bound only while baking)
    bool bakeReady_ = false, bkValid_ = false;
    unsigned long long bkStamp_ = 0, bkMesh_ = 0, bkTriMesh_ = ~0ull;
    double bkH_ = 0, bkBand_ = 0, lastBakeMs_ = 0;
    int bkCoarse_ = 0;
    std::shared_ptr<const fl::SdfGrid> gridHeld_;   // the uploaded grid (held, so its address is not reused)
    int groupsMax_ = 0;     // workgroups of the widest partial-sum kernel (PART holds 2 floats per group per region)
    int hashCap_ = 0;       // HITEM capacity (27 cells per triangle)
    double lastMs_ = 0, lastGpuMs_ = 0, lastUploadMs_ = 0, lastRecordMs_ = 0, lastReadMs_ = 0;
    long long frames_ = 0;
    double ring_[64] = {0};   // wall time of the last 64 frames
    int lastCgIts_ = 0, lastLsRejects_ = 0, lastDispatches_ = 0, dispatches_ = 0;
};
