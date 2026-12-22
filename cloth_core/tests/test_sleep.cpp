// Sleep rule (SolverParams::sleepStep; docs/RESEARCH_RESULTS_SOLVER.md, failure 1), friction memory and the contact velocity
// filter, on the test_garment tube dress lodged on an ellipsoid mannequin with the fast policy (10 substeps, one linearised
// solve, block-Jacobi CG 100, 3 % strain limit).
//   1. the filter and cloth-on-cloth friction bring the fast policy to rest where the old settings do not: the same run with
//      them off keeps moving at least 20 times as much (measured: 3.7 mm per frame and 113 mm excursion against 0.02 / 0.5);
//   2. with the sleep rule the cloth goes to sleep, and asleep it carries no velocity;
//   3. a body that moves wakes it, so does a pin and a changed setting (wake());
//   4. with sleepStep 0 nothing changes: the cloth never sleeps.
#include <cmath>
#include <cstdio>
#include <memory>
#include <vector>

#include "check.hpp"
#include "failoring/cloth.hpp"
#include "failoring/collider.hpp"
#include "failoring/material.hpp"
#include "failoring/mesher.hpp"

using namespace fl;

namespace {

struct Tube {
    std::shared_ptr<EllipsoidCollider> body;
    std::unique_ptr<ClothSolver> cs;
    int pf = 0, pb = 0;
};

Tube makeTube(const FabricMaterial& fab, bool rest, Real sleepStep) {
    Tube t;
    const Vec3 radii(0.17, 0.35, 0.11);
    t.body = std::make_shared<EllipsoidCollider>(Vec3(0, 0, 0), radii);
    const Real W = 0.40, H = 0.30, h = 0.02, y0 = 0.25;
    PanelMesh mesh = meshRect(W, H, h);
    SolverParams sp;
    sp.tensionStiffness = true;
    sp.hessianAuto = false;
    sp.bodyFrictionMode = 2;
    sp.substeps = 10;
    sp.newtonIterations = 1;
    sp.linearSolver = LinearSolver::ConjugateGradient;
    sp.cgBlockJacobi = true;
    sp.cgMaxIterations = 100;
    sp.strainLimit = 0.03;
    sp.seamRampFrames = 0;
    if (rest) {
        sp.contactVelocityFilter = true;
        sp.selfFriction = 0.5;
    }
    sp.sleepStep = sleepStep;
    sp.sleepGrip = 100;
    t.cs = std::make_unique<ClothSolver>(sp);
    t.cs->setCollider(t.body);
    PanelPlacement front, back;
    front.origin = Vec3(-W / 2, y0, 0.145); front.ex = Vec3(1, 0, 0);  front.ey = Vec3(0, 1, 0);
    back.origin  = Vec3(+W / 2, y0, -0.145); back.ex  = Vec3(-1, 0, 0); back.ey  = Vec3(0, 1, 0);
    t.pf = t.cs->addPanel(mesh, fab, front, kPi / 2, "front");
    t.pb = t.cs->addPanel(mesh, fab, back, kPi / 2, "back");
    t.cs->addSeam(t.pf, 1, t.pb, 3, true);
    t.cs->addSeam(t.pf, 3, t.pb, 1, true);
    const Real Rc = W / kPi;
    for (int p : {t.pf, t.pb})
        for (size_t i = 0; i < mesh.verts.size(); ++i) {
            const Real th = kPi * mesh.verts[i].x / W, y = y0 + mesh.verts[i].y;
            t.cs->setVertexPosition(t.cs->firstVertex(p) + static_cast<int>(i),
                                    (p == t.pf) ? Vec3(-Rc * std::cos(th), y, Rc * std::sin(th)) : Vec3(Rc * std::cos(th), y, -Rc * std::sin(th)));
        }
    return t;
}

// Steps `frames` frames; returns the mean vertex motion per frame (mm) over the last `window`.
double run(ClothSolver& cs, int frames, int window = 30) {
    std::vector<Vec3> prev = cs.positions();
    double acc = 0;
    for (int f = 0; f < frames; ++f) {
        cs.step();
        const auto& x = cs.positions();
        double s = 0;
        for (size_t i = 0; i < x.size(); ++i) s += length(x[i] - prev[i]);
        if (f >= frames - window) acc += 1000.0 * s / x.size() / window;
        prev = x;
    }
    return acc;
}

}  // namespace

int main() {
    auto mats = loadMaterialsFromFile(FL_MATERIALS_PATH);
    const FabricMaterial* fab = findMaterial(mats, "cotton_poplin");
    CHECK(fab != nullptr);
    if (!fab) FINISH();

    // 1. the old settings keep moving, the rest settings come to rest
    Tube oldT = makeTube(*fab, false, 0), newT = makeTube(*fab, true, 0);
    const double mOld = run(*oldT.cs, 150), mNew = run(*newT.cs, 150);
    std::printf("fast policy, tube dress, last 30 of 150 frames: old settings %.3f mm/frame, rest settings %.3f mm/frame\n", mOld, mNew);
    CHECK_MSG(mNew * 20 < mOld, "rest settings %.3f mm/frame vs old %.3f", mNew, mOld);
    CHECK_MSG(mNew < 0.2, "rest settings still move %.3f mm/frame", mNew);
    CHECK(!newT.cs->sleeping());   // sleepStep 0: never

    // 2. sleeping
    Tube t = makeTube(*fab, true, 0.002);
    run(*t.cs, 150);
    std::printf("with sleepStep 2 mm: asleep after 150 frames = %d\n", t.cs->sleeping() ? 1 : 0);
    CHECK(t.cs->sleeping());
    CHECK_MSG(t.cs->kineticEnergy() == 0, "asleep, kinetic energy %.2e", t.cs->kineticEnergy());
    const double mSleep = run(*t.cs, 60);
    std::printf("  asleep: %.4f mm/frame\n", mSleep);
    CHECK_MSG(mSleep < 0.1, "asleep and still moving %.3f mm/frame", mSleep);
    CHECK(t.cs->sleeping());

    // 3. wake-ups: a changed setting, a pin, a body that moves
    t.cs->wake();
    CHECK(!t.cs->sleeping());
    run(*t.cs, 60);
    CHECK_MSG(t.cs->sleeping(), "did not fall asleep again after wake()");
    t.cs->pinVertex(t.cs->firstVertex(t.pf) + 5);
    t.cs->step();
    CHECK_MSG(!t.cs->sleeping(), "a pin did not wake the cloth");
    run(*t.cs, 60);
    CHECK(t.cs->sleeping());
    std::vector<Vec3> motion(t.cs->vertexCount(), Vec3(0, 0.003, 0));   // the body rises 3 mm: more than sleepStep / 2
    t.cs->setColliderMotion(motion);
    t.cs->step();
    t.cs->setColliderMotion({});
    CHECK_MSG(!t.cs->sleeping(), "a moving body did not wake the cloth");
    run(*t.cs, 60);
    CHECK(t.cs->sleeping());
    std::vector<Vec3> breath(t.cs->vertexCount(), Vec3(0, 0.0005, 0));  // 0.5 mm: below sleepStep / 2, stays asleep
    t.cs->setColliderMotion(breath);
    t.cs->step();
    t.cs->setColliderMotion({});
    CHECK_MSG(t.cs->sleeping(), "a 0.5 mm body motion woke the cloth");

    // a drag (live drape's grab and holds) moves vertices by driveVertices: 5 mm wakes the cloth, a held vertex that stays put does not
    {
        const int v = t.cs->firstVertex(t.pf) + 7;
        const Vec3 at = t.cs->positions()[v];
        t.cs->driveVertices({v}, {at}, 1.0 / 60);   // a hold that does not move
        t.cs->step();
        CHECK_MSG(t.cs->sleeping(), "a stationary hold woke the cloth");
        t.cs->driveVertices({v}, {at + Vec3(0.005, 0, 0)}, 1.0 / 60);
        t.cs->step();
        CHECK_MSG(!t.cs->sleeping(), "a 5 mm drag did not wake the cloth");
    }

    FINISH();
}
