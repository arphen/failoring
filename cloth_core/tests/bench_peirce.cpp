// Bending audit (docs/RESEARCH_RESULTS_SOLVER.md, change 5): the Peirce cantilever test in the regime garments live in.
//
// test_cantilever checks the bending model against beam theory with elements 10-20x finer than the bending length. A garment mesh
// (25-50 mm) is the same size as the bending length of a light fabric (poplin c = 22 mm), so the discrete bending model runs
// where the report says it is least trustworthy. This measures it:
//   a strip of fabric clamped at one end, overhang `l`, settles under its weight (the exact Newton solver, static); the chord from the
//   clamp edge to the tip makes the angle theta below the horizontal; the elastica gives the bending length c from theta and the chord,
//   and the rigidity is B = w c^3 (w = weight per area). The ratio B_measured / B_material is the model's bending stiffness at this
//   mesh size: 1 = the material number means what a textile lab means by it.
// Meshes: meshPolygon (the editor's: near-equilateral, irregular) and meshRect (a grid with one diagonal), elements h = 6 ... 50 mm.
// The overhang is 2 bending lengths (theta = 41.5 degrees in the continuum), so one run per (fabric, h). The reference is the large-deflection
// elastica (Peirce's closed form is a small-deflection approximation and reads 5% low on bending length here).
//
//   bench_peirce [fabric ids...]       default: cotton_poplin wool_suiting silk_charmeuse cotton_jersey denim_12oz
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <utility>
#include <string>
#include <vector>

#include "failoring/cloth.hpp"
#include "failoring/material.hpp"
#include "failoring/mesher.hpp"

using namespace fl;

namespace {

// Chord angle (rad) of a heavy inextensible cantilever of length r bending lengths (c = (B/w)^(1/3)): the large-deflection elastica,
// B theta'' = w * (moment of the weight beyond s), solved by damped fixed-point iteration. r = 2 gives 41.49 degrees (ASTM D1388's
// c = overhang / 2), 2.1 gives 45.0, 1.5 gives 22.2.
Real elasticaAngle(Real r) {
    const int n = 1200;
    const Real ds = r / (n - 1);
    std::vector<Real> th(n, 0.0), x(n), cum(n), nw(n);
    for (int it = 0; it < 500; ++it) {
        x[0] = 0;
        for (int i = 1; i < n; ++i) x[i] = x[i - 1] + 0.5 * (std::cos(th[i]) + std::cos(th[i - 1])) * ds;
        cum[0] = 0;
        for (int i = 1; i < n; ++i) cum[i] = cum[i - 1] + 0.5 * (x[i] + x[i - 1]) * ds;
        Real prev = 0;
        nw[0] = 0;
        for (int i = 0; i < n; ++i) {
            const Real M = (cum[n - 1] - cum[i]) - x[i] * (r - i * ds);   // c = 1
            if (i > 0) nw[i] = nw[i - 1] + 0.5 * (M + prev) * ds;
            prev = M;
        }
        for (int i = 0; i < n; ++i) th[i] = 0.5 * th[i] + 0.5 * nw[i];
    }
    Real X = 0, Y = 0;
    for (int i = 1; i < n; ++i) {
        X += 0.5 * (std::cos(th[i]) + std::cos(th[i - 1])) * ds;
        Y += 0.5 * (std::sin(th[i]) + std::sin(th[i - 1])) * ds;
    }
    return std::atan2(Y, X);
}

// The overhang in bending lengths that gives chord angle theta (the angle grows with it up to ~2.7): table + interpolation.
Real elasticaRatio(Real theta) {
    static std::vector<std::pair<Real, Real>> tab;   // (ratio, angle)
    if (tab.empty())
        for (Real r = 0.2; r <= 2.62; r += 0.02) tab.push_back({r, elasticaAngle(r)});
    if (theta <= tab.front().second) return tab.front().first;
    for (size_t k = 1; k < tab.size(); ++k)
        if (theta <= tab[k].second) {
            const Real t = (theta - tab[k - 1].second) / (tab[k].second - tab[k - 1].second);
            return tab[k - 1].first + t * (tab[k].first - tab[k - 1].first);
        }
    return tab.back().first;
}

struct Out { Real ratio, theta, drop; int verts; bool settled; };

Out run(const FabricMaterial& m, Real l, Real width, Real h, bool rect, Real grain) {
    // the clamp is two columns of pinned vertices (one would be a hinge, test_cantilever); the overhang is measured from the last one
    const Real Ltot = l + (rect ? 1.0 : 0.8) * h;
    PanelMesh mesh = rect ? meshRect(Ltot, width, h) : meshPolygon({{0, 0}, {Ltot, 0}, {Ltot, width}, {0, width}}, h);
    SolverParams sp;   // the core default: exact Newton, 4 substeps
    ClothSolver cs(sp);
    PanelPlacement pl;
    pl.ex = Vec3(1, 0, 0);
    pl.ey = Vec3(0, 0, 1);   // flat in the x-z plane, the length along +x
    cs.addPanel(mesh, m, pl, grain);
    // clamp: the first column of vertices (those at x ~ 0) is pinned. The clamp edge is x = 0 of the pinned vertices.
    Real xClamp = 0;
    for (int v = 0; v < cs.vertexCount(); ++v)
        if (mesh.verts[v].x < (rect ? 1.05 : 0.8) * h) { cs.pinVertex(v); xClamp = std::max(xClamp, mesh.verts[v].x); }
    int f = 0;
    bool settled = false;
    for (; f < 1500; ++f) {
        cs.step();
        if (f > (std::getenv("FL_PEIRCE_LONG") ? 1400 : 100) && cs.kineticEnergy() < 1e-12) { settled = true; break; }
    }
    // tip: vertices at the far end
    Real tx = 0, ty = 0;
    int n = 0;
    Real xmax = 0;
    for (int v = 0; v < cs.vertexCount(); ++v) xmax = std::max(xmax, mesh.verts[v].x);
    for (int v = 0; v < cs.vertexCount(); ++v)
        if (mesh.verts[v].x > xmax - 0.35 * h) { tx += cs.positions()[v].x; ty += cs.positions()[v].y; ++n; }
    tx /= n; ty /= n;
    const Real dx = tx - xClamp, drop = -ty;
    Out o{};
    o.verts = cs.vertexCount();
    o.settled = settled;
    o.drop = drop;
    o.theta = std::atan2(drop, dx);
    const Real ell = std::sqrt(dx * dx + drop * drop);   // the strip's chord (the strip is nearly inextensible)
    if (std::getenv("FL_PEIRCE_DEBUG")) std::fprintf(stderr, "  [h %.1f mm: theta %.1f deg, chord %.1f mm (overhang %.1f), clamp x %.1f, settled %d f=%d]\n", 1000 * h, o.theta * 57.2958, 1000 * ell, 1000 * l, 1000 * xClamp, settled, f);
    const Real c = ell / elasticaRatio(o.theta);   // the bending length that would give this angle at this chord
    const Real w = m.density * 9.81;
    const Real Bwarp = (grain == 0.0) ? m.bendWarp : m.bendWeft;
    o.ratio = (w * c * c * c) / Bwarp;
    return o;
}

}  // namespace

int main(int argc, char** argv) {
    auto mats = loadMaterialsFromFile(FL_MATERIALS_PATH);
    std::vector<std::string> ids;
    for (int i = 1; i < argc; ++i) ids.push_back(argv[i]);
    if (ids.empty()) ids = {"cotton_poplin", "wool_suiting", "silk_charmeuse", "cotton_jersey", "denim_12oz"};
    // n = overhang / element size: the discrete bending model only knows the mesh, not millimetres (the overhang is 2 bending
    // lengths, so n = 2 c / h). A garment mesh (h 25-50 mm) puts a poplin (c = 22 mm) at n = 1-2, a denim (c = 29 mm) at 1.2-2.4.
    const Real ns[] = {1.5, 2, 3, 4, 6, 8, 12, 16};
    if (std::getenv("FL_PEIRCE_FINE")) { /* the fine end only */ }
    std::printf("Peirce cantilever, B_measured / B_material (1 = the material's bending number is what the model bends with)\n");
    std::printf("columns: n = overhang / h = 1.5 2 3 4 6 8 12 16     left: polygon mesh (the editor's)   right: grid mesh\n");
    for (const std::string& id : ids) {
        const FabricMaterial* m = findMaterial(mats, id);
        if (!m) continue;
        FabricMaterial mm = *m;
        mm.tensileWarp = mm.tensileWeft = 4000;   // as a light woven; the strip must not stretch
        mm.damping = 3.0;
        if (std::getenv("FL_PEIRCE_STIFF")) { mm.tensileWarp = mm.tensileWeft = 5.0e4; mm.shear = 500; mm.compressionRatio = 1.0; }   // test_cantilever's material
        if (std::getenv("FL_PEIRCE_ISO")) mm.bendWeft = mm.bendWarp;
        const Real c0 = std::cbrt(mm.bendWarp / (mm.density * 9.81));
        const Real l = (std::getenv("FL_PEIRCE_R") ? std::atof(std::getenv("FL_PEIRCE_R")) : 2.0) * c0;
        std::printf("%-15s c %4.1f mm (overhang %3.0f mm) | ", id.c_str(), 1000 * c0, 1000 * l);
        for (int rect = 0; rect < 2; ++rect) {
            for (Real n : ns) {
                const Real h = l / n;
                const Real width = std::max(2.5 * h, l * (std::getenv("FL_PEIRCE_W") ? std::atof(std::getenv("FL_PEIRCE_W")) : 0.33));
                Out o = run(mm, l, width, h, rect != 0, 0.0);
                std::printf("%5.2f%s", o.ratio, o.settled ? " " : "*");
            }
            if (!rect) std::printf(" | ");
        }
        std::printf("\n");
        std::fflush(stdout);
    }
    return 0;
}
