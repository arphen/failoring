// Rest-stability benchmark (docs/RESEARCH_RESULTS_SOLVER.md, change 1: "build the suite first").
//
// Failure 1 of the research brief: the fast solve never comes to rest. This measures it, so every solver change is a
// number. Not part of ctest (it prints, it does not judge): configure with -DFL_BENCH=ON, run build/bench_rest.
//
//   bench_rest [scene] [policy]       scene: tube | hang | all (default all)    policy: newton | fast | all (default all)
//
// Scenes (each runs a fixed number of frames, a few seconds at most):
//   tube  the test_garment tube dress lodged on an ellipsoid mannequin (pinch + friction + seams), 150 frames settle
//   hang  a 0.4 m cotton patch hanging from its two top corners (every load crosses the whole mesh), 150 frames settle
// Policies:
//   newton  the core default (Cholesky Newton, 4 substeps)
//   fast    the editor's FL_FAST policy: 10 substeps, one linearised solve, block-Jacobi CG capped at 100, 3 % strain limit
// Metrics over the last 30 frames (after settling):
//   step      mean vertex displacement per frame, mm        (0 = at rest)
//   excursion largest distance of any vertex from its own mean position, mm   (the "swing": 14 mm per 2 s in the brief)
//   KE        kinetic energy at the end, J
//   t_rest    first frame from which the mean step stays below 0.02 mm for 10 frames (-1: never within the run)
// Environment overrides, for experiments: FL_RB_FRAMES (total frames), FL_RB_CG, FL_RB_SUB, FL_RB_STRAIN, FL_RB_FRIC (body friction
// mode), FL_RB_TENSION (0/1), FL_RB_SELF (self collision 0/1), FL_RB_CVF (contact velocity filter 0/1), FL_RB_SELFMU (cloth-on-cloth friction), FL_RB_SLEEP (sleep step, m), FL_RB_GRIP (friction multiplier while asleep), FL_RB_TRACE=1 (a line every 10 frames).
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

#include "failoring/cloth.hpp"
#include "failoring/collider.hpp"
#include "failoring/material.hpp"
#include "failoring/mesher.hpp"

using namespace fl;

namespace {

double envNum(const char* k, double d) {
    const char* e = std::getenv(k);
    return e ? std::atof(e) : d;
}

void applyPolicy(SolverParams& sp, const std::string& policy) {
    sp.tensionStiffness = envNum("FL_RB_TENSION", 1) != 0;   // the app turns it on for garments (plan_loader.gd)
    sp.hessianAuto = false;
    sp.bodyFrictionMode = static_cast<int>(envNum("FL_RB_FRIC", 2));      // the app's default
    sp.selfCollision = envNum("FL_RB_SELF", 1) != 0;
    sp.contactVelocityFilter = envNum("FL_RB_CVF", 0) != 0;
    sp.selfFriction = envNum("FL_RB_SELFMU", 0);
    sp.sleepStep = envNum("FL_RB_SLEEP", 0);
    sp.sleepGrip = envNum("FL_RB_GRIP", 1);
    sp.stretchDamping = envNum("FL_RB_SDAMP", 0);
    sp.shearDamping = envNum("FL_RB_SHDAMP", sp.stretchDamping);
    sp.bendDamping = envNum("FL_RB_BDAMP", 0);
    sp.seamDamping = envNum("FL_RB_SEAMDAMP", sp.stretchDamping);
    sp.seamHuberDelta = envNum("FL_RB_HUBER", 0);
    sp.contactAL = envNum("FL_RB_AL", 0) != 0;
    sp.contactALElasticScale = envNum("FL_RB_ALEL", 0);
    sp.contactDamping = envNum("FL_RB_CDAMP", 0);
    sp.contactALOuter = static_cast<int>(envNum("FL_RB_ALOUTER", 1));
    if (policy == "fast") {
        sp.substeps = static_cast<int>(envNum("FL_RB_SUB", 10));
        sp.newtonIterations = static_cast<int>(envNum("FL_RB_NEWT", 1));
        sp.linearSolver = LinearSolver::ConjugateGradient;
        sp.cgBlockJacobi = true;
        sp.cgMaxIterations = static_cast<int>(envNum("FL_RB_CG", 100));
        sp.strainLimit = envNum("FL_RB_STRAIN", 0.03);
    } else {
        sp.substeps = 4;
    }
}

struct Metrics {
    double step = 0, excursion = 0, ke = 0, msPerFrame = 0;
    int tRest = -1, frames = 0;
    bool finite = true;
};

// Steps `frames` frames, then reads the metrics off the last `window` of them.
template <class Solver>
Metrics measure(Solver& cs, int frames, int window = 30) {
    Metrics m;
    const int N = cs.vertexCount();
    std::vector<Vec3> prev = cs.positions(), mean(N, Vec3(0, 0, 0));
    std::vector<std::vector<Vec3>> hist;
    std::vector<double> stepMm;
    const auto t0 = std::chrono::steady_clock::now();
    for (int f = 0; f < frames; ++f) {
        cs.step();
        const auto& x = cs.positions();
        double s = 0;
        for (int i = 0; i < N; ++i) {
            const Vec3 d = x[i] - prev[i];
            s += std::sqrt(d.x * d.x + d.y * d.y + d.z * d.z);
            if (!std::isfinite(x[i].x + x[i].y + x[i].z)) m.finite = false;
        }
        stepMm.push_back(1000.0 * s / N);
        if (std::getenv("FL_RB_TRACE") && f % 10 == 0) std::printf("    f%3d step %.4f mm  KE %.2e\n", f, 1000.0 * s / N, cs.kineticEnergy());
        if (f >= frames - window) hist.push_back(x);
        prev = x;
    }
    m.msPerFrame = 1000.0 * std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count() / frames;
    m.frames = frames;
    m.ke = cs.kineticEnergy();
    for (const auto& x : hist)
        for (int i = 0; i < N; ++i) mean[i] = mean[i] + x[i] * (1.0 / hist.size());
    for (const auto& x : hist)
        for (int i = 0; i < N; ++i) {
            const Vec3 d = x[i] - mean[i];
            m.excursion = std::max(m.excursion, 1000.0 * std::sqrt(d.x * d.x + d.y * d.y + d.z * d.z));
        }
    for (int f = frames - window; f < frames; ++f) m.step += stepMm[f] / window;
    for (int f = 0; f + 10 <= frames && m.tRest < 0; ++f) {
        bool ok = true;
        for (int k = 0; k < 10 && ok; ++k) ok = stepMm[f + k] < 0.02;
        if (ok) m.tRest = f;
    }
    return m;
}

Metrics runTube(const std::string& policy, int frames, const FabricMaterial& fab) {
    const Vec3 radii(0.17, 0.35, 0.11);
    auto body = std::make_shared<EllipsoidCollider>(Vec3(0, 0, 0), radii);
    const Real W = 0.40, H = 0.30, h = 0.02, y0 = 0.25;
    PanelMesh mesh = meshRect(W, H, h);
    SolverParams sp;
    applyPolicy(sp, policy);
    sp.seamRampFrames = 0;
    ClothSolver cs(sp);
    cs.setCollider(body);
    PanelPlacement front, back;
    front.origin = Vec3(-W / 2, y0, 0.145); front.ex = Vec3(1, 0, 0);  front.ey = Vec3(0, 1, 0);
    back.origin  = Vec3(+W / 2, y0, -0.145); back.ex  = Vec3(-1, 0, 0); back.ey  = Vec3(0, 1, 0);
    const int pf = cs.addPanel(mesh, fab, front, kPi / 2, "front");
    const int pb = cs.addPanel(mesh, fab, back, kPi / 2, "back");
    cs.addSeam(pf, 1, pb, 3, true);
    cs.addSeam(pf, 3, pb, 1, true);
    const Real Rc = W / kPi;
    for (int p : {pf, pb})
        for (size_t i = 0; i < mesh.verts.size(); ++i) {
            const Real th = kPi * mesh.verts[i].x / W, y = y0 + mesh.verts[i].y;
            cs.setVertexPosition(cs.firstVertex(p) + static_cast<int>(i),
                                 (p == pf) ? Vec3(-Rc * std::cos(th), y, Rc * std::sin(th)) : Vec3(Rc * std::cos(th), y, -Rc * std::sin(th)));
        }
    const Metrics m = measure(cs, frames);
    if (std::getenv("FL_RB_TOP")) {   // who carries the residual kinetic energy: speed, height and clearance of the fastest vertices
        std::vector<int> idx(cs.vertexCount());
        for (int i = 0; i < cs.vertexCount(); ++i) idx[i] = i;
        const auto& V = cs.velocities();
        std::sort(idx.begin(), idx.end(), [&](int a, int b) { return length2(V[a]) > length2(V[b]); });
        for (int k = 0; k < 6; ++k) {
            const int i = idx[k];
            Vec3 n;
            const Real phi = body->eval(cs.positions()[i], n);
            std::printf("    top%d v%-4d speed %.4f m/s  y %.3f  body dist %.2f mm  (panel %s)\n", k, i, length(V[i]), cs.positions()[i].y, 1000 * phi,
                        i < cs.firstVertex(pb) ? "front" : "back");
        }
    }
    return m;
}

Metrics runHang(const std::string& policy, int frames, const FabricMaterial& fab) {
    const Real W = 0.40, H = 0.40, h = 0.02;
    PanelMesh mesh = meshRect(W, H, h);
    SolverParams sp;
    applyPolicy(sp, policy);
    sp.selfCollision = false;
    sp.bodyFrictionMode = 0;
    ClothSolver cs(sp);
    PanelPlacement pl;
    pl.origin = Vec3(-W / 2, 0.0, 0.0); pl.ex = Vec3(1, 0, 0); pl.ey = Vec3(0, 1, 0);
    const int p = cs.addPanel(mesh, fab, pl, 0.0, "patch");
    const int first = cs.firstVertex(p);
    for (size_t i = 0; i < mesh.verts.size(); ++i)
        if (mesh.verts[i].y > H - 1e-6 && (mesh.verts[i].x < 1e-6 || mesh.verts[i].x > W - 1e-6)) cs.pinVertex(first + static_cast<int>(i));
    return measure(cs, frames);
}

}  // namespace

int main(int argc, char** argv) {
    const std::string scene = argc > 1 ? argv[1] : "all", pol = argc > 2 ? argv[2] : "all";
    auto mats = loadMaterialsFromFile(FL_MATERIALS_PATH);
    const FabricMaterial* fab = findMaterial(mats, "cotton_poplin");
    if (!fab) { std::printf("no cotton_poplin\n"); return 2; }
    const int frames = static_cast<int>(envNum("FL_RB_FRAMES", 150));
    std::printf("%-6s %-7s %9s %11s %10s %7s %9s\n", "scene", "policy", "step[mm]", "excursion[mm]", "KE[J]", "t_rest", "ms/frame");
    int bad = 0;
    for (const char* sc : {"tube", "hang"}) {
        if (scene != "all" && scene != sc) continue;
        for (const char* po : {"newton", "fast"}) {
            if (pol != "all" && pol != po) continue;
            const Metrics m = std::strcmp(sc, "tube") == 0 ? runTube(po, frames, *fab) : runHang(po, frames, *fab);
            std::printf("%-6s %-7s %9.4f %11.3f %10.2e %7d %9.1f%s\n", sc, po, m.step, m.excursion, m.ke, m.tRest, m.msPerFrame, m.finite ? "" : "  NOT FINITE");
            bad += !m.finite;
        }
    }
    return bad ? 1 : 0;
}
