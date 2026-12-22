#include "failoring_sim.h"
#include <mutex>
#include "gpu_cg.h"
#include "gpu_step.h"

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <queue>
#include <unordered_map>
#include <unordered_set>

#include <godot_cpp/classes/file_access.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/variant/utility_functions.hpp>

#include "failoring/mesh_sizing.hpp"
#include "failoring/mesher.hpp"

using namespace godot;

namespace {
inline fl::Vec3 toFl(const Vector3& v) { return fl::Vec3(v.x, v.y, v.z); }
inline Vector3 toGd(const fl::Vec3& v) { return Vector3(static_cast<real_t>(v.x), static_cast<real_t>(v.y), static_cast<real_t>(v.z)); }

std::vector<fl::Vec3> toFlArray(const PackedVector3Array& a) {
    std::vector<fl::Vec3> out(static_cast<size_t>(a.size()));
    const Vector3* p = a.ptr();
    for (size_t i = 0; i < out.size(); ++i) out[i] = toFl(p[i]);
    return out;
}

PackedVector3Array toGdArray(const std::vector<fl::Vec3>& v) {
    PackedVector3Array out;
    out.resize(static_cast<int64_t>(v.size()));
    Vector3* p = out.ptrw();
    for (size_t i = 0; i < v.size(); ++i) p[i] = toGd(v[i]);
    return out;
}

// Cloth-vertex displacement from the body's motion: each cloth vertex takes the displacement of the nearest body vertex
// of the previous pose (within 5 cm; cell hash of 3 cm), as the browser's surfaceMotion (app/src/worker.js).
std::vector<fl::Vec3> surfaceMotion(const std::vector<fl::Vec3>& prev, const std::vector<fl::Vec3>& next, const std::vector<fl::Vec3>& cloth) {
    const double cell = 0.03, maxD2 = 0.05 * 0.05;
    auto cellOf = [&](double v) { return static_cast<int64_t>(std::floor(v / cell)); };
    auto key = [](int64_t x, int64_t y, int64_t z) { return static_cast<int64_t>((x * 73856093LL) ^ (y * 19349663LL) ^ (z * 83492791LL)); };
    std::unordered_map<int64_t, std::vector<int>> grid;
    for (size_t i = 0; i < prev.size(); ++i)
        grid[key(cellOf(prev[i].x), cellOf(prev[i].y), cellOf(prev[i].z))].push_back(static_cast<int>(i));
    std::vector<fl::Vec3> out(cloth.size(), fl::Vec3(0, 0, 0));
    for (size_t v = 0; v < cloth.size(); ++v) {
        const fl::Vec3& x = cloth[v];
        const int64_t cx = cellOf(x.x), cy = cellOf(x.y), cz = cellOf(x.z);
        int best = -1;
        double bd = maxD2;
        for (int dx = -1; dx <= 1; ++dx)
            for (int dy = -1; dy <= 1; ++dy)
                for (int dz = -1; dz <= 1; ++dz) {
                    auto it = grid.find(key(cx + dx, cy + dy, cz + dz));
                    if (it == grid.end()) continue;
                    for (int i : it->second) {
                        const fl::Vec3 d = prev[static_cast<size_t>(i)] - x;
                        const double d2 = fl::dot(d, d);
                        if (d2 < bd) { bd = d2; best = i; }
                    }
                }
        if (best >= 0) out[v] = next[static_cast<size_t>(best)] - prev[static_cast<size_t>(best)];
    }
    return out;
}

// Edge length of a panel: a positive request is used as given (the browser passes its value directly); otherwise the
// estimator's recommendation, floored at 6 mm.
double panelEdgeLength(const fl::FabricMaterial& m, double requested) {
    return requested > 0 ? requested : std::max(fl::optimalResolution(m).isotropic(), 0.006);
}
}  // namespace

FailoringSim::FailoringSim() { resetSolver(); }

void FailoringSim::resetSolver() {
    // a fresh solver keeps the parameters of the previous one (set_param writes into the solver)
    if (solver_) params_ = solver_->params();
    solver_ = std::make_unique<fl::ClothSolver>(params_);
    solver_->setCollider(active_);
    attachGpu();
    if (gpuStep_) gpuStep_->invalidate();
    panelEdges_.clear();
    warnings_ = 0;
    panelUV_.clear();
    panelGrain_.clear();
    sewnEdges_.clear();
    dispEdges_.clear();
    dispEdgeInner_.clear();
    dispBorderEdges_.clear();
    dispEdgeDist_.clear();
    dispTris_.clear();
    dispVertexCount_ = -1;
}

void FailoringSim::begin() { resetSolver(); }

// The GPU conjugate gradient (gpu_cg.h) as the solver's linear solver (its device is created by set_param("gpu")). When
// it cannot run (no device, shader error) each solve returns -1 and the solver uses its CPU CG.
void FailoringSim::attachGpu() {
    if (!gpu_) { solver_->setExternalLinearSolver(nullptr); return; }
    std::shared_ptr<GpuCg> g = gpu_;
    solver_->setExternalLinearSolver([g](const fl::LinearSystemView& v, std::vector<fl::Vec3>& x) { return g->solve(v, x); });
}

bool FailoringSim::load_materials(const String& path) {
    Ref<FileAccess> f = FileAccess::open(path, FileAccess::READ);
    if (f.is_null()) {
        UtilityFunctions::push_error("FailoringSim: cannot open ", path);
        return false;
    }
    try {
        materials_ = fl::loadMaterialsFromString(f->get_as_text().utf8().get_data());
    } catch (const std::exception& e) {
        UtilityFunctions::push_error("FailoringSim: bad materials file: ", String(e.what()));
        return false;
    }
    return true;
}

PackedStringArray FailoringSim::get_material_ids() const {
    PackedStringArray out;
    for (const auto& m : materials_) out.push_back(String(m.id.c_str()));
    return out;
}

const fl::FabricMaterial* FailoringSim::material(const String& id) const { return fl::findMaterial(materials_, id.utf8().get_data()); }

Dictionary FailoringSim::get_material(const String& id) const {
    Dictionary d;
    const fl::FabricMaterial* m = material(id);
    if (!m) return d;
    d["id"] = String(m->id.c_str());
    d["name"] = String(m->name.c_str());
    d["category"] = String(m->category.c_str());
    d["density_g_m2"] = m->density * 1000.0;
    d["thickness_mm"] = m->thickness * 1000.0;
    d["tensile_warp_N_m"] = m->tensileWarp;
    d["tensile_weft_N_m"] = m->tensileWeft;
    d["shear_N_m_rad"] = m->shear;
    d["bending_warp_Nm"] = m->bendWarp;
    d["bending_weft_Nm"] = m->bendWeft;
    d["compression_ratio"] = m->compressionRatio;
    d["friction_static"] = m->frictionStatic;
    d["friction_kinetic"] = m->frictionKinetic;
    d["damping"] = m->damping;
    return d;
}

real_t FailoringSim::get_recommended_edge_length(const String& id) const {
    const fl::FabricMaterial* m = material(id);
    return m ? static_cast<real_t>(fl::optimalResolution(*m).isotropic()) : real_t(0.01);
}

int FailoringSim::addOutlinePanel(std::vector<fl::Vec2> poly, real_t edge_length, const String& material_id, Vector3 origin, Vector3 ex,
                                  Vector3 ey, real_t grain_angle, const String& name, const std::vector<std::vector<fl::Vec2>>& holes) {
    const fl::FabricMaterial* m = material(material_id);
    if (!m) {
        UtilityFunctions::push_error("FailoringSim: unknown material ", material_id);
        return -1;
    }
    if (poly.size() < 3) {
        UtilityFunctions::push_error("FailoringSim: panel '", name, "' needs an outline of at least 3 points");
        return -1;
    }
    // counter-clockwise outlines, as the browser's FL.normalizePiece: seam edge numbers refer to this order
    if (fl::polygonSignedArea(poly) < 0) std::reverse(poly.begin(), poly.end());
    try {
        fl::PanelMesh mesh = fl::meshPolygon(poly, holes, panelEdgeLength(*m, edge_length));
        if (!mesh.boundaryComplete) {
            warnings_ |= 1;
            UtilityFunctions::push_warning("FailoringSim: panel '", name, "' has features thinner than the edge length; use a smaller edge_length");
        }
        fl::PanelPlacement pl;
        pl.origin = toFl(origin); pl.ex = toFl(ex); pl.ey = toFl(ey);
        const int p = solver_->addPanel(mesh, *m, pl, grain_angle, name.utf8().get_data());
        panelEdges_.push_back(static_cast<int>(poly.size()));
        panelUV_.push_back(mesh.verts);
        panelGrain_.push_back(grain_angle);
        return p;
    } catch (const std::exception& e) {
        UtilityFunctions::push_error("FailoringSim: cannot add panel '", name, "': ", String(e.what()), " (begin() starts a new simulation)");
        return -1;
    }
}

int FailoringSim::add_rect_panel(real_t width, real_t height, real_t edge_length, const String& material_id, Vector3 origin, Vector3 ex,
                                 Vector3 ey, real_t grain_angle, const String& name) {
    if (!(width > 0 && height > 0)) {
        UtilityFunctions::push_error("FailoringSim: add_rect_panel: width and height must be positive");
        return -1;
    }
    // the same mesher as every browser panel; outline edges 0 bottom, 1 right, 2 top, 3 left
    std::vector<fl::Vec2> poly = {fl::Vec2(0, 0), fl::Vec2(width, 0), fl::Vec2(width, height), fl::Vec2(0, height)};
    return addOutlinePanel(std::move(poly), edge_length, material_id, origin, ex, ey, grain_angle, name);
}

int FailoringSim::add_polygon_panel(const PackedVector2Array& outline, real_t edge_length, const String& material_id, Vector3 origin,
                                    Vector3 ex, Vector3 ey, real_t grain_angle, const String& name) {
    std::vector<fl::Vec2> poly;
    for (int i = 0; i < outline.size(); ++i) poly.push_back(fl::Vec2(outline[i].x, outline[i].y));
    return addOutlinePanel(std::move(poly), edge_length, material_id, origin, ex, ey, grain_angle, name);
}

int FailoringSim::add_polygon_panel_with_holes(const PackedVector2Array& outline, const Array& holes, real_t edge_length,
                                               const String& material_id, Vector3 origin, Vector3 ex, Vector3 ey, real_t grain_angle,
                                               const String& name) {
    std::vector<fl::Vec2> poly;
    for (int i = 0; i < outline.size(); ++i) poly.push_back(fl::Vec2(outline[i].x, outline[i].y));
    std::vector<std::vector<fl::Vec2>> hs;
    for (int h = 0; h < holes.size(); ++h) {
        PackedVector2Array hp = holes[h];
        std::vector<fl::Vec2> hole;
        for (int i = 0; i < hp.size(); ++i) hole.push_back(fl::Vec2(hp[i].x, hp[i].y));
        hs.push_back(std::move(hole));
    }
    return addOutlinePanel(std::move(poly), edge_length, material_id, origin, ex, ey, grain_angle, name, hs);
}

bool FailoringSim::validPanel(int panel, const char* who) const {
    if (panel >= 0 && panel < static_cast<int>(panelEdges_.size())) return true;
    UtilityFunctions::push_error("FailoringSim: ", who, ": no panel ", panel);
    return false;
}

bool FailoringSim::add_seam(int a, int ea, int b, int eb, bool reverse) {
    if (!validPanel(a, "add_seam") || !validPanel(b, "add_seam")) return false;
    if (ea < 0 || ea >= panelEdges_[a] || eb < 0 || eb >= panelEdges_[b]) {
        UtilityFunctions::push_error("FailoringSim: add_seam: edge out of range");
        return false;
    }
    try {
        solver_->addSeam(a, ea, b, eb, reverse);
    } catch (const std::exception& e) {
        UtilityFunctions::push_error("FailoringSim: add_seam: ", String(e.what()), " (begin() starts a new simulation)");
        return false;
    }
    sewnEdges_.push_back({a, ea});
    sewnEdges_.push_back({b, eb});
    return true;
}

void FailoringSim::pin_vertex(int v, bool pinned) {
    if (v < 0 || v >= solver_->vertexCount()) return;
    solver_->pinVertex(v, pinned);
}
// ---- live edits (docs/LIVE_DRAPE_PLAN.md): the model is rebuilt in place, the cloth keeps moving
void FailoringSim::pin_vertices(const PackedInt32Array& verts, bool pinned) {
    const int n = solver_->vertexCount();
    for (int64_t k = 0; k < verts.size(); ++k)
        if (verts[k] >= 0 && verts[k] < n) solver_->pinVertex(verts[k], pinned);
}

void FailoringSim::drive_vertices(const PackedInt32Array& verts, const PackedVector3Array& targets, real_t dt) {
    if (verts.size() != targets.size()) {
        UtilityFunctions::push_error("FailoringSim: drive_vertices expects one target per vertex");
        return;
    }
    std::vector<int> vs;
    std::vector<fl::Vec3> ts;
    const int n = solver_->vertexCount();
    for (int64_t k = 0; k < verts.size(); ++k) {
        if (verts[k] < 0 || verts[k] >= n) continue;
        vs.push_back(verts[k]);
        ts.push_back(toFl(targets[k]));
    }
    solver_->driveVertices(vs, ts, solver_->params().dt);
}

bool FailoringSim::add_point_seam(int a, int b, real_t share) {
    try {
        solver_->addPointSeam(a, b, share);
        return true;
    } catch (const std::exception& e) {
        UtilityFunctions::push_error("FailoringSim: add_point_seam: ", String(e.what()));
        return false;
    }
}

int FailoringSim::remove_point_seam(int a, int b) {
    try {
        return solver_->removePointSeam(a, b);
    } catch (const std::exception& e) {
        UtilityFunctions::push_error("FailoringSim: remove_point_seam: ", String(e.what()));
        return 0;
    }
}

// New rest shape of a panel in pattern coordinates (the frame of get_panel_vertices_2d): the grain is applied as at
// add time. The mesh keeps its topology; a live simulation goes on from where it is.
bool FailoringSim::set_panel_rest_2d(int panel, const PackedVector2Array& uv) {
    if (!validPanel(panel, "set_panel_rest_2d")) return false;
    const int first = solver_->firstVertex(panel);
    const auto& old = panelUV_[static_cast<size_t>(panel)];
    if (uv.size() != static_cast<int64_t>(old.size())) {
        UtilityFunctions::push_error("FailoringSim: set_panel_rest_2d expects one point per panel vertex");
        return false;
    }
    std::vector<int> vs(old.size());
    std::vector<fl::Vec2> rest(old.size());
    const real_t grain = panelGrain_[static_cast<size_t>(panel)];
    for (size_t k = 0; k < old.size(); ++k) {
        vs[k] = first + static_cast<int>(k);
        rest[k] = fl::rotate(fl::Vec2(uv[k].x, uv[k].y), -grain);
    }
    try {
        solver_->setRestUVs(vs, rest);
    } catch (const std::exception& e) {
        UtilityFunctions::push_error("FailoringSim: set_panel_rest_2d: ", String(e.what()));
        return false;
    }
    return true;
}

void FailoringSim::set_vertex_position(int v, Vector3 p) {
    if (v < 0 || v >= solver_->vertexCount()) return;
    solver_->setVertexPosition(v, toFl(p));
}
void FailoringSim::set_positions(const PackedVector3Array& positions) {
    if (positions.size() != solver_->vertexCount()) {
        UtilityFunctions::push_error("FailoringSim: set_positions expects one position per cloth vertex");
        return;
    }
    const Vector3* p = positions.ptr();
    for (int i = 0; i < positions.size(); ++i) solver_->setVertexPosition(i, toFl(p[i]));
}

int FailoringSim::get_first_vertex(int panel) const { return validPanel(panel, "get_first_vertex") ? solver_->firstVertex(panel) : -1; }
int FailoringSim::get_panel_vertex_count(int panel) const { return validPanel(panel, "get_panel_vertex_count") ? solver_->vertexCountOfPanel(panel) : 0; }
int FailoringSim::get_first_triangle(int panel) const { return validPanel(panel, "get_first_triangle") ? solver_->firstTriangle(panel) : -1; }
int FailoringSim::get_panel_triangle_count(int panel) const { return validPanel(panel, "get_panel_triangle_count") ? solver_->triangleCountOfPanel(panel) : 0; }
int FailoringSim::get_panel_count() const { return solver_->panelCount(); }
int FailoringSim::get_warnings() const { return warnings_; }

PackedInt32Array FailoringSim::get_edge_chain(int panel, int edge) const {
    PackedInt32Array out;
    if (!validPanel(panel, "get_edge_chain") || edge < 0 || edge >= panelEdges_[panel]) return out;
    for (int v : solver_->edgeChain(panel, edge)) out.push_back(v);
    return out;
}

PackedVector2Array FailoringSim::get_panel_vertices_2d(int panel) const {
    PackedVector2Array out;
    if (!validPanel(panel, "get_panel_vertices_2d")) return out;
    for (const fl::Vec2& u : panelUV_[static_cast<size_t>(panel)]) out.push_back(Vector2(u.x, u.y));
    return out;
}

void FailoringSim::rebuildColliders() {
    std::vector<std::shared_ptr<fl::Collider>> parts = colliders_;
    if (body_.enabled && body_.grid && !body_.grid->empty()) parts.push_back(std::make_shared<fl::GridCollider>(body_.grid));
    for (const BoxProp& bp : props_) parts.push_back(bp.box);
    if (parts.empty()) active_.reset();
    else if (parts.size() == 1) active_ = parts[0];
    else {
        auto u = std::make_shared<fl::UnionCollider>();
        for (auto& c : parts) u->add(c);
        active_ = u;
    }
    solver_->setCollider(active_);
}

void FailoringSim::clear_colliders() { colliders_.clear(); rebuildColliders(); }
void FailoringSim::add_ellipsoid(Vector3 c, Vector3 r) { colliders_.push_back(std::make_shared<fl::EllipsoidCollider>(toFl(c), toFl(r))); rebuildColliders(); }
void FailoringSim::add_sphere(Vector3 c, real_t r) { colliders_.push_back(std::make_shared<fl::SphereCollider>(toFl(c), r)); rebuildColliders(); }
void FailoringSim::add_capsule(Vector3 a, Vector3 b, real_t r) { colliders_.push_back(std::make_shared<fl::CapsuleCollider>(toFl(a), toFl(b), r)); rebuildColliders(); }
void FailoringSim::add_cylinder(Vector3 c, real_t r, real_t hh) { colliders_.push_back(std::make_shared<fl::CylinderCollider>(toFl(c), r, hh)); rebuildColliders(); }
void FailoringSim::add_plane(Vector3 p, Vector3 n) { colliders_.push_back(std::make_shared<fl::PlaneCollider>(toFl(p), toFl(n))); rebuildColliders(); }

// ---- box props ---------------------------------------------------------------------------------------------------------
namespace {
BoxFrame frameOf(const Transform3D& xf) {
    BoxFrame f;
    f.origin = toFl(xf.origin);
    for (int i = 0; i < 3; ++i) f.axis[i] = toFl(xf.basis.get_column(i));
    return f;
}
BoxFrame frameOfBox(const OrientedBoxCollider& b) { return b.frame; }
}  // namespace

fl::Real OrientedBoxCollider::eval(const fl::Vec3& p, fl::Vec3& n) const {
    const fl::Vec3 d = p - frame.origin;
    const fl::Real l[3] = {dot(d, frame.axis[0]), dot(d, frame.axis[1]), dot(d, frame.axis[2])};
    const fl::Real h[3] = {half.x, half.y, half.z};
    fl::Real q[3], nl[3] = {0, 0, 0};
    bool outside = false;
    for (int i = 0; i < 3; ++i) {
        q[i] = std::fabs(l[i]) - h[i];
        if (q[i] > 0) {
            outside = true;
            nl[i] = l[i] >= 0 ? q[i] : -q[i];
        }
    }
    fl::Real dist;
    if (outside) {
        const fl::Real len = std::sqrt(nl[0] * nl[0] + nl[1] * nl[1] + nl[2] * nl[2]);
        dist = len;
        for (fl::Real& c : nl) c /= len;
    } else {
        int m = 0;
        for (int i = 1; i < 3; ++i)
            if (q[i] > q[m]) m = i;
        dist = q[m];
        nl[m] = l[m] >= 0 ? 1 : -1;
    }
    n = frame.axis[0] * nl[0] + frame.axis[1] * nl[1] + frame.axis[2] * nl[2];
    return dist;
}

// Rigid motion of the prop from its previous frame to the current one, applied to a point x on its surface.
fl::Vec3 FailoringSim::BoxProp::displacement(const fl::Vec3& x) const {
    const fl::Vec3 d = x - prev.origin;
    const fl::Real l0 = dot(d, prev.axis[0]), l1 = dot(d, prev.axis[1]), l2 = dot(d, prev.axis[2]);
    const fl::Vec3 xn = box->frame.origin + box->frame.axis[0] * l0 + box->frame.axis[1] * l1 + box->frame.axis[2] * l2;
    return xn - x;
}

int FailoringSim::add_box_prop(Transform3D transform, Vector3 half_extents) {
    BoxProp bp;
    bp.box = std::make_shared<OrientedBoxCollider>();
    bp.box->frame = frameOf(transform);
    bp.box->half = toFl(half_extents);
    bp.prev = frameOfBox(*bp.box);
    props_.push_back(std::move(bp));
    rebuildColliders();
    return static_cast<int>(props_.size()) - 1;
}

void FailoringSim::set_box_prop(int index, Transform3D transform) {
    if (index < 0 || index >= static_cast<int>(props_.size())) {
        UtilityFunctions::push_error("FailoringSim: set_box_prop: no prop ", index);
        return;
    }
    BoxProp& bp = props_[static_cast<size_t>(index)];
    bp.box->frame = frameOf(transform);  // the union holds the same collider object: no rebuild needed
    bp.moved = true;
    propsMoved_ = true;
}

void FailoringSim::clear_box_props() {
    props_.clear();
    propsMoved_ = false;
    bodyMotion_.clear();
    rebuildColliders();
}

int FailoringSim::get_box_prop_count() const { return static_cast<int>(props_.size()); }

// Surface motion for the next frame when props moved: a cloth vertex within 2 cm of a moved prop takes that prop's rigid
// motion; the others keep the body's motion (set_body_positions / set_body_motion).
std::vector<fl::Vec3> FailoringSim::propMotion() const {
    const std::vector<fl::Vec3> cloth = solver_->positions();
    std::vector<fl::Vec3> out(cloth.size(), fl::Vec3(0, 0, 0));
    const fl::Real band = 0.02;
    for (size_t v = 0; v < cloth.size(); ++v) {
        fl::Real best = band;
        const BoxProp* hit = nullptr;
        fl::Vec3 n;
        for (const BoxProp& bp : props_) {
            if (!bp.moved) continue;
            const fl::Real phi = bp.box->eval(cloth[v], n);
            if (phi < best) {
                best = phi;
                hit = &bp;
            }
        }
        if (hit) out[v] = hit->displacement(cloth[v]);
        else if (v < bodyMotion_.size()) out[v] = bodyMotion_[v];
    }
    return out;
}

void FailoringSim::endPropFrame() {
    for (BoxProp& bp : props_) {
        bp.prev = frameOfBox(*bp.box);
        bp.moved = false;
    }
    propsMoved_ = false;
}

bool FailoringSim::set_skin(const PackedVector3Array& bind, const PackedInt32Array& bone_index, const PackedFloat32Array& weight) {
    const int64_t n = bind.size();
    if (bone_index.size() != 4 * n || weight.size() != 4 * n) {
        UtilityFunctions::push_error("FailoringSim: set_skin: expects 4 influences per bind vertex");
        return false;
    }
    skinBind_.assign(static_cast<size_t>(n), Vector3());
    skinBone_.assign(static_cast<size_t>(4 * n), 0);
    skinWeight_.assign(static_cast<size_t>(4 * n), 0.0f);
    for (int64_t i = 0; i < n; ++i) skinBind_[static_cast<size_t>(i)] = bind[i];
    for (int64_t i = 0; i < 4 * n; ++i) {
        skinBone_[static_cast<size_t>(i)] = bone_index[i];
        skinWeight_[static_cast<size_t>(i)] = weight[i];
    }
    return true;
}

PackedByteArray FailoringSim::encode_half(const PackedFloat32Array& values) const {
    PackedByteArray out;
    out.resize(values.size() * 2);
    uint8_t* o = out.ptrw();
    const float* v = values.ptr();
    for (int64_t i = 0; i < values.size(); ++i) {
        const _Float16 h = static_cast<_Float16>(v[i]);
        uint16_t bits;
        std::memcpy(&bits, &h, sizeof bits);
        o[2 * i] = static_cast<uint8_t>(bits & 0xff);
        o[2 * i + 1] = static_cast<uint8_t>(bits >> 8);
    }
    return out;
}

PackedFloat32Array FailoringSim::decode_half(const PackedByteArray& bytes, int64_t offset, int64_t count) const {
    PackedFloat32Array out;
    if (offset < 0 || count < 0 || offset + 2 * count > bytes.size()) {
        UtilityFunctions::push_error("FailoringSim: decode_half: range outside the bytes");
        return out;
    }
    out.resize(count);
    float* o = out.ptrw();
    const uint8_t* b = bytes.ptr() + offset;
    for (int64_t i = 0; i < count; ++i) {
        const uint16_t bits = static_cast<uint16_t>(b[2 * i] | (b[2 * i + 1] << 8));
        _Float16 h;
        std::memcpy(&h, &bits, sizeof h);
        o[i] = static_cast<float>(h);
    }
    return out;
}

PackedVector3Array FailoringSim::skin(const PackedFloat32Array& bone_mats) const {
    PackedVector3Array out;
    if (bone_mats.size() % 12 != 0) {
        UtilityFunctions::push_error("FailoringSim: skin: bone_mats must hold 12 floats per bone");
        return out;
    }
    const int64_t bones = bone_mats.size() / 12;
    out.resize(static_cast<int64_t>(skinBind_.size()));
    Vector3* o = out.ptrw();
    const float* m = bone_mats.ptr();
    for (size_t i = 0; i < skinBind_.size(); ++i) {
        const Vector3 v = skinBind_[i];
        Vector3 acc(0, 0, 0);
        for (size_t j = 0; j < 4; ++j) {
            const float w = skinWeight_[4 * i + j];
            if (w == 0.0f) continue;
            const int k = skinBone_[4 * i + j];
            if (k < 0 || k >= bones) {
                UtilityFunctions::push_error("FailoringSim: skin: bone index out of range");
                return PackedVector3Array();
            }
            const float* a = m + 12 * k;
            acc += Vector3(a[0] * v.x + a[1] * v.y + a[2] * v.z + a[9], a[3] * v.x + a[4] * v.y + a[5] * v.z + a[10],
                           a[6] * v.x + a[7] * v.y + a[8] * v.z + a[11]) * w;
        }
        o[i] = acc;
    }
    return out;
}

real_t FailoringSim::set_body_mesh(const PackedVector3Array& vertices, const PackedInt32Array& triangles, real_t edge_length) {
    const int64_t nv = vertices.size(), nt = triangles.size() / 3;
    if (nv == 0 || nt == 0 || triangles.size() % 3 != 0) {
        UtilityFunctions::push_error("FailoringSim: set_body_mesh needs vertices and 3 indices per triangle");
        return -1;
    }
    const int32_t* ti = triangles.ptr();
    std::vector<std::array<int, 3>> tris(static_cast<size_t>(nt));
    for (int64_t i = 0; i < nt; ++i)
        for (int k = 0; k < 3; ++k) {
            const int32_t v = ti[3 * i + k];
            if (v < 0 || v >= nv) {
                UtilityFunctions::push_error("FailoringSim: set_body_mesh: triangle index out of range");
                return -1;
            }
            tris[static_cast<size_t>(i)][k] = v;
        }
    pending_.reset();  // a prefetched bake belongs to the old mesh
    body_.mesh = ++stampCounter_;
    fl::SdfGridParams p;
    if (edge_length > 0) p.h = edge_length;
    std::vector<fl::Vec3> verts = toFlArray(vertices);
    // The editor makes a new simulation for every pattern edit, on the same standing body: the last baked grid is kept and
    // taken again for exactly the same vertices, triangles and spacing (a grid is read-only once baked). 120-140 ms per edit.
    static std::mutex lastMutex;
    static std::shared_ptr<fl::SdfGrid> lastGrid;
    static std::vector<fl::Vec3> lastVerts;
    static std::vector<std::array<int, 3>> lastTris;
    static fl::Real lastH = 0;
    std::shared_ptr<fl::SdfGrid> grid;
    {
        std::lock_guard<std::mutex> lock(lastMutex);
        if (lastGrid && lastH == p.h && lastTris == tris && lastVerts.size() == verts.size()) {
            bool same = true;
            for (size_t i = 0; same && i < verts.size(); ++i)
                same = lastVerts[i].x == verts[i].x && lastVerts[i].y == verts[i].y && lastVerts[i].z == verts[i].z;
            if (same) grid = lastGrid;
        }
    }
    const bool reused = static_cast<bool>(grid);
    if (!reused) grid = std::make_shared<fl::SdfGrid>();
    if (!reused && !grid->bake(verts, tris, p)) {
        body_.grid.reset();
        body_.enabled = false;
        rebuildColliders();
        UtilityFunctions::push_error("FailoringSim: set_body_mesh: the mesh could not be baked");
        return -1;
    }
    if (!reused) {
        std::lock_guard<std::mutex> lock(lastMutex);
        lastGrid = grid;
        lastVerts = verts;
        lastTris = tris;
        lastH = p.h;
    }
    body_.grid = grid;
    body_.enabled = true;
    body_.verts = std::move(verts);
    body_.tris = std::move(tris);
    body_.h = p.h;
    body_.gridVerts.clear();
    body_.vertTri.assign(body_.verts.size(), {-1, -1});
    for (const auto& t : body_.tris)
        for (int k = 0; k < 3; ++k)
            if (body_.vertTri[static_cast<size_t>(t[k])][0] < 0) body_.vertTri[static_cast<size_t>(t[k])] = {t[(k + 1) % 3], t[(k + 2) % 3]};
    body_.stamp = ++stampCounter_;
    body_.gridStale = false;
    rebuildColliders();
    return static_cast<real_t>(grid->stats().msTotal);
}

// Bakes the body grid of the given vertices (the same call on the main thread or on a background thread).
static std::shared_ptr<fl::SdfGrid> bakeBody(const std::vector<fl::Vec3>& verts, const std::vector<std::array<int, 3>>& tris, fl::Real h) {
    fl::SdfGridParams p;
    p.h = h;
    auto grid = std::make_shared<fl::SdfGrid>();
    if (!grid->bake(verts, tris, p)) return nullptr;
    return grid;
}

real_t FailoringSim::set_body_positions(const PackedVector3Array& vertices) {
    if (!body_.grid) {
        UtilityFunctions::push_error("FailoringSim: set_body_positions before set_body_mesh");
        return -1;
    }
    if (vertices.size() != static_cast<int64_t>(body_.verts.size())) {
        UtilityFunctions::push_error("FailoringSim: set_body_positions: vertex count differs from set_body_mesh");
        return -1;
    }
    std::vector<fl::Vec3> next = toFlArray(vertices);
    if (gpuBakeActive()) {   // the GPU makes the grid in the next step's submission; here only the surface motion (no distance query)
        const std::vector<fl::Vec3> cloth = solver_->positions();
        solver_->setColliderMotion(surfaceMotion(body_.verts, next, cloth));
        if (!body_.gridStale) body_.gridVerts = body_.verts;   // the CPU grid is of this pose from here on
        body_.verts = std::move(next);
        body_.stamp = ++stampCounter_;
        body_.gridStale = true;
        return 0;
    }
    std::shared_ptr<fl::SdfGrid> grid;
    // the grid depends only on the body vertices: take the one prefetched for exactly these vertices, else bake now
    if (pending_) {
        std::unique_ptr<PendingBake> pend = std::move(pending_);
        bool same = pend->verts.size() == next.size();
        for (size_t i = 0; same && i < next.size(); ++i)
            same = pend->verts[i].x == next[i].x && pend->verts[i].y == next[i].y && pend->verts[i].z == next[i].z;
        if (same) grid = pend->grid.get();  // waits for the background bake
        else pend->grid.wait();                             // a different pose was prefetched: discard it
    }
    if (!grid) grid = bakeBody(next, body_.tris, body_.h);
    if (!grid) {
        UtilityFunctions::push_error("FailoringSim: set_body_positions: the body could not be baked");
        return -1;
    }
    const std::vector<fl::Vec3> cloth = solver_->positions();
    std::vector<fl::Vec3> motion = surfaceMotion(body_.verts, next, cloth);
    if (!props_.empty()) bodyMotion_ = motion;  // kept for the props' step (propMotion); without props nothing changes
    solver_->setColliderMotion(std::move(motion));
    body_.verts = std::move(next);
    body_.stamp = ++stampCounter_;
    body_.gridStale = false;
    body_.grid = grid;
    rebuildColliders();
    return static_cast<real_t>(grid->stats().msTotal);
}

bool FailoringSim::gpuBakeActive() const { return gpuBake_ && gpuStep_ && props_.empty() && body_.enabled && body_.grid && body_.mesh != 0; }

void FailoringSim::ensureCpuGrid() {
    std::lock_guard<std::mutex> lock(bodyMutex_);
    if (!body_.gridStale) return;
    body_.gridStale = false;
    if (auto grid = bakeBody(body_.verts, body_.tris, body_.h)) body_.grid = grid;
    rebuildColliders();
}

void FailoringSim::prefetch_body_positions(const PackedVector3Array& vertices) {
    if (gpuBakeActive()) return;   // the GPU bakes it
    if (!body_.grid || vertices.size() != static_cast<int64_t>(body_.verts.size())) return;
    auto pend = std::make_unique<PendingBake>();
    pend->verts = toFlArray(vertices);
    // the thread owns its copies of the vertices and triangles; the solver is not touched
    pend->grid = std::async(std::launch::async, [v = pend->verts, t = body_.tris, h = body_.h]() { return bakeBody(v, t, h); });
    pending_ = std::move(pend);
}

void FailoringSim::set_body_motion(const PackedVector3Array& displacement) {
    if (displacement.size() != 0 && displacement.size() != solver_->vertexCount()) {
        UtilityFunctions::push_error("FailoringSim: set_body_motion expects one displacement per cloth vertex (", solver_->vertexCount(),
                                     "), got ", displacement.size(), "; ignored");
        return;
    }
    std::vector<fl::Vec3> motion = toFlArray(displacement);
    if (!props_.empty()) bodyMotion_ = motion;
    solver_->setColliderMotion(std::move(motion));
}

void FailoringSim::set_body_enabled(bool on) {
    body_.enabled = on && body_.grid != nullptr;
    rebuildColliders();
}

void FailoringSim::clear_body() {
    pending_.reset();
    body_ = Body();
    rebuildColliders();
}

bool FailoringSim::has_body() const { return body_.grid != nullptr; }

Dictionary FailoringSim::get_body_stats() const {
    Dictionary d;
    if (!body_.grid) return d;
    const fl::SdfGridStats& st = body_.grid->stats();
    d["ms"] = st.msTotal;
    d["bricks"] = st.bricks;
    d["fine_samples"] = st.fineSamples;
    d["coarse_samples"] = st.coarseSamples;
    d["bytes"] = st.bytes;
    d["distance_evals"] = static_cast<int64_t>(st.distanceEvals);
    d["edge_length"] = body_.h;
    d["triangles"] = st.triangles;
    return d;
}

PackedFloat32Array FailoringSim::body_eval(const PackedVector3Array& points) {
    ensureCpuGrid();
    std::shared_ptr<fl::SdfGrid> grid;
    {
        std::lock_guard<std::mutex> lock(bodyMutex_);
        grid = body_.grid;
    }
    PackedFloat32Array out;
    out.resize(points.size() * 4);
    float* o = out.ptrw();
    const Vector3* p = points.ptr();
    const bool on = grid != nullptr;  // like the browser's fl_body_eval: evaluates whenever a grid exists, enabled or not
    const fl::GridCollider c(on ? grid : nullptr);
    for (int64_t i = 0; i < points.size(); ++i) {
        fl::Vec3 n(0, 1, 0);
        double d = 1e30;
        if (on) d = c.eval(toFl(p[i]), n);
        o[4 * i] = static_cast<float>(d);
        o[4 * i + 1] = static_cast<float>(n.x);
        o[4 * i + 2] = static_cast<float>(n.y);
        o[4 * i + 3] = static_cast<float>(n.z);
    }
    return out;
}

PackedFloat32Array FailoringSim::skin_pose(const PackedFloat32Array& rest, const PackedInt32Array& skin_idx, const PackedFloat32Array& skin_w,
                                           const PackedFloat64Array& bone_mats, int64_t nb) {
    PackedFloat32Array out;
    out.resize(rest.size());
    float* o = out.ptrw();
    for (int64_t i = 0; i < rest.size(); ++i) o[i] = 0.0f;
    nb = std::min<int64_t>(nb, std::min<int64_t>(rest.size() / 3, std::min<int64_t>(skin_idx.size(), skin_w.size()) / 4));
    const int64_t nbones = bone_mats.size() / 12;
    const float* r = rest.ptr();
    const int32_t* si = skin_idx.ptr();
    const float* sw = skin_w.ptr();
    const double* m = bone_mats.ptr();
    for (int64_t i = 0; i < nb; ++i) {
        const double x = r[3 * i], y = r[3 * i + 1], z = r[3 * i + 2];
        double ax = 0, ay = 0, az = 0;
        for (int jj = 0; jj < 4; ++jj) {
            const double ww = sw[4 * i + jj];
            if (ww == 0.0) continue;
            const int64_t b = si[4 * i + jj];
            if (b < 0 || b >= nbones) continue;
            const double* a = m + 12 * b;
            ax += ww * (a[0] * x + a[1] * y + a[2] * z + a[9]);
            ay += ww * (a[3] * x + a[4] * y + a[5] * z + a[10]);
            az += ww * (a[6] * x + a[7] * y + a[8] * z + a[11]);
        }
        o[3 * i] = static_cast<float>(ax);
        o[3 * i + 1] = static_cast<float>(ay);
        o[3 * i + 2] = static_cast<float>(az);
    }
    return out;
}

double FailoringSim::body_min_y(const PackedFloat32Array& all, const PackedInt32Array& part, int64_t part_a, int64_t part_b, int64_t nb) {
    double ymin = 1e9;
    nb = std::min<int64_t>(nb, std::min<int64_t>(all.size() / 3, part.size()));
    for (int64_t i = 0; i < nb; ++i)
        if (part[i] == part_a || part[i] == part_b) ymin = std::min<double>(ymin, all[3 * i + 1]);
    return ymin;
}

PackedFloat32Array FailoringSim::body_shift_y(const PackedFloat32Array& all, double dy) {
    PackedFloat32Array out;
    out.resize(all.size());
    float* o = out.ptrw();
    const float* a = all.ptr();
    for (int64_t i = 0; i < all.size(); ++i) o[i] = a[i];
    for (int64_t i = 0; i + 2 < out.size(); i += 3) o[i + 1] = static_cast<float>(static_cast<double>(a[i + 1]) - dy);
    return out;
}

PackedFloat32Array FailoringSim::body_exact(const PackedVector3Array& points) const {
    PackedFloat32Array out;
    out.resize(points.size());
    if (body_.tris.empty()) return out;
    for (int64_t q = 0; q < points.size(); ++q) {
        const fl::Vec3 p = toFl(points[q]);
        double best = 1e30;
        for (const auto& tr : body_.tris) {
            const fl::Vec3 a = body_.verts[static_cast<size_t>(tr[0])], b = body_.verts[static_cast<size_t>(tr[1])], c = body_.verts[static_cast<size_t>(tr[2])];
            const fl::Vec3 ab = b - a, ac = c - a, ap = p - a;   // Ericson 5.1.5
            const double d1 = fl::dot(ab, ap), d2 = fl::dot(ac, ap);
            fl::Vec3 cp;
            if (d1 <= 0 && d2 <= 0) cp = a;
            else {
                const fl::Vec3 bp = p - b;
                const double d3 = fl::dot(ab, bp), d4 = fl::dot(ac, bp);
                if (d3 >= 0 && d4 <= d3) cp = b;
                else {
                    const double vc = d1 * d4 - d3 * d2;
                    if (vc <= 0 && d1 >= 0 && d3 <= 0) cp = a + ab * (d1 / (d1 - d3));
                    else {
                        const fl::Vec3 cq = p - c;
                        const double d5 = fl::dot(ab, cq), d6 = fl::dot(ac, cq);
                        if (d6 >= 0 && d5 <= d6) cp = c;
                        else {
                            const double vb = d5 * d2 - d1 * d6;
                            if (vb <= 0 && d2 >= 0 && d6 <= 0) cp = a + ac * (d2 / (d2 - d6));
                            else {
                                const double va = d3 * d6 - d5 * d4;
                                if (va <= 0 && (d4 - d3) >= 0 && (d5 - d6) >= 0) cp = b + (c - b) * ((d4 - d3) / ((d4 - d3) + (d5 - d6)));
                                else {
                                    const double den = 1.0 / (va + vb + vc);
                                    cp = a + ab * (vb * den) + ac * (vc * den);
                                }
                            }
                        }
                    }
                }
            }
            const fl::Vec3 d = p - cp;
            best = std::min(best, fl::dot(d, d));
        }
        out.set(q, static_cast<float>(std::sqrt(best)));
    }
    return out;
}

PackedFloat32Array FailoringSim::gpu_body_eval(const PackedVector3Array& points, bool force) {
    PackedFloat32Array out;
    if (!gpuStep_ || !body_.grid || body_.mesh == 0) return out;
    GpuStep::BodyBake bb;
    bb.verts = &body_.verts; bb.tris = &body_.tris; bb.h = body_.h; bb.band = gpuBakeBand_; bb.coarse = gpuBakeCoarse_ > 0 ? gpuBakeCoarse_ : std::max(1, static_cast<int>(std::lround(0.021 / body_.h))); bb.stamp = body_.stamp; bb.mesh = body_.mesh;
    const std::vector<fl::Vec3> pts = toFlArray(points);
    std::vector<float> r;
    if (!gpuStep_->evalBody(bb, pts, r, force)) {
        UtilityFunctions::push_error("FailoringSim: gpu_body_eval: ", String(gpuStep_->error().c_str()));
        return out;
    }
    out.resize(static_cast<int64_t>(r.size()));
    if (!r.empty()) std::memcpy(out.ptrw(), r.data(), r.size() * sizeof(float));
    return out;
}

// Each level splits every display triangle into four at its edge midpoints. Level 1's midpoints are of cloth vertices,
// level 2's of level-1 display vertices; a midpoint is always numbered after both of its ends, so positions, colours and
// UVs can be filled in order (out[n + e] from out[a] and out[b]). Two levels make a 5 cm cloth triangle 16 display
// triangles of 1.25 cm: the chord of a flat 5 cm triangle across a 3.5 cm shin is ~9 mm deep (skin shows through it),
// of a 1.25 cm one ~0.6 mm, and get_display_positions pushes every display vertex out of the body.
void FailoringSim::setup_display() {
    const auto& tris = solver_->triangles();
    const int64_t n = solver_->vertexCount();
    dispEdges_.clear();
    dispEdgeInner_.clear();
    dispBorderEdges_.clear();
    dispEdgeDist_.clear();
    dispTris_.clear();
    auto edgeKey = [](int a, int b) -> int64_t { return a < b ? (int64_t(a) << 32) | b : (int64_t(b) << 32) | a; };
    std::unordered_set<int64_t> sewnSubEdges;
    for (const auto& se : sewnEdges_) {
        if (se[0] < 0 || se[0] >= solver_->panelCount()) continue;
        const auto& ch = solver_->edgeChain(se[0], se[1]);
        for (size_t k = 0; k + 1 < ch.size(); ++k) sewnSubEdges.insert(edgeKey(ch[k], ch[k + 1]));
    }
    std::unordered_map<int64_t, int> edgeOf;
    auto mid = [&](int a, int b) {  // the midpoint vertex n + e of the edge (a, b)
        const int64_t k = edgeKey(a, b);
        auto it = edgeOf.find(k);
        if (it != edgeOf.end()) {
            dispEdgeInner_[static_cast<size_t>(it->second)] = 1;   // asked for by a second triangle: not on the cloth's border
            return static_cast<int>(n) + it->second;
        }
        const int e = static_cast<int>(dispEdges_.size() / 2);
        edgeOf.emplace(k, e);
        dispEdges_.push_back(a);
        dispEdges_.push_back(b);
        dispEdgeInner_.push_back(0);
        const int mv = static_cast<int>(n) + e;
        if (sewnSubEdges.find(k) != sewnSubEdges.end()) {
            sewnSubEdges.insert(edgeKey(a, mv));
            sewnSubEdges.insert(edgeKey(mv, b));
        }
        return mv;
    };
    std::vector<int> cur;
    cur.reserve(tris.size() * 3);
    for (const auto& t : tris) cur.insert(cur.end(), {t[0], t[1], t[2]});
    const int levels = std::max(1, std::min(dispLevels_, 3));
    for (int lv = 0; lv < levels; ++lv) {
        std::vector<int> next;
        next.reserve(cur.size() * 4);
        for (size_t i = 0; i + 2 < cur.size(); i += 3) {
            const int a = cur[i], b = cur[i + 1], c = cur[i + 2];
            const int ab = mid(a, b), bc = mid(b, c), ca = mid(c, a);
            next.insert(next.end(), {a, ab, ca, ab, b, bc, ca, bc, c, ab, bc, ca});
        }
        cur.swap(next);
    }
    dispTris_.swap(cur);
    dispVertexCount_ = static_cast<int>(n);

    // Classify display boundary edges into sewn seam edges vs free garment borders (hems, cuffs, necklines, lapels, holes)
    // and compute exact pattern-space geodesic distance from seams and free borders for shader detail.
    const size_t ne = dispEdges_.size() / 2;
    const size_t nd = static_cast<size_t>(n) + ne;
    auto dirKey = [](int a, int b) -> uint64_t { return (static_cast<uint64_t>(static_cast<uint32_t>(a)) << 32) | static_cast<uint32_t>(b); };
    std::unordered_set<uint64_t> halfEdges;
    halfEdges.reserve(dispTris_.size());
    for (size_t t = 0; t + 2 < dispTris_.size(); t += 3) {
        const int a = dispTris_[t], b = dispTris_[t + 1], c = dispTris_[t + 2];
        halfEdges.insert(dirKey(a, b));
        halfEdges.insert(dirKey(b, c));
        halfEdges.insert(dirKey(c, a));
    }
    std::vector<char> isSeamVert(nd, 0), isBorderVert(nd, 0);
    for (size_t t = 0; t + 2 < dispTris_.size(); t += 3) {
        const int tri[3] = {dispTris_[t], dispTris_[t + 1], dispTris_[t + 2]};
        for (int k = 0; k < 3; ++k) {
            const int a = tri[k], b = tri[(k + 1) % 3];
            if (halfEdges.find(dirKey(b, a)) != halfEdges.end()) continue;
            if (sewnSubEdges.find(edgeKey(a, b)) != sewnSubEdges.end()) {
                isSeamVert[static_cast<size_t>(a)] = 1;
                isSeamVert[static_cast<size_t>(b)] = 1;
            } else {
                dispBorderEdges_.push_back(a);
                dispBorderEdges_.push_back(b);
                isBorderVert[static_cast<size_t>(a)] = 1;
                isBorderVert[static_cast<size_t>(b)] = 1;
            }
        }
    }
    // Flat pattern UVs for all display vertices (solver vertices from panelUV_, then midpoints in order)
    std::vector<fl::Vec2> uv(nd, fl::Vec2(0, 0));
    for (int p = 0; p < solver_->panelCount() && p < static_cast<int>(panelUV_.size()); ++p) {
        const int f0 = solver_->firstVertex(p);
        const auto& puv = panelUV_[static_cast<size_t>(p)];
        for (size_t k = 0; k < puv.size() && static_cast<size_t>(f0) + k < static_cast<size_t>(n); ++k)
            uv[static_cast<size_t>(f0) + k] = puv[k];
    }
    for (size_t e = 0; e < ne; ++e)
        uv[static_cast<size_t>(n) + e] = (uv[static_cast<size_t>(dispEdges_[2 * e])] + uv[static_cast<size_t>(dispEdges_[2 * e + 1])]) * fl::Real(0.5);

    std::vector<std::vector<std::pair<int, float>>> adj(nd);
    std::unordered_set<int64_t> seenAdj;
    seenAdj.reserve(dispTris_.size());
    for (size_t t = 0; t + 2 < dispTris_.size(); t += 3) {
        const int tri[3] = {dispTris_[t], dispTris_[t + 1], dispTris_[t + 2]};
        for (int k = 0; k < 3; ++k) {
            const int a = tri[k], b = tri[(k + 1) % 3];
            if (!seenAdj.insert(edgeKey(a, b)).second) continue;
            const float len = static_cast<float>(fl::length(uv[static_cast<size_t>(b)] - uv[static_cast<size_t>(a)]));
            adj[static_cast<size_t>(a)].push_back({b, len});
            adj[static_cast<size_t>(b)].push_back({a, len});
        }
    }
    auto boundedDist = [&](const std::vector<char>& seeds, float maxD) -> std::vector<float> {
        std::vector<float> dist(nd, maxD);
        using Node = std::pair<float, int>;
        std::priority_queue<Node, std::vector<Node>, std::greater<Node>> pq;
        for (size_t i = 0; i < nd; ++i)
            if (seeds[i]) { dist[i] = 0.0f; pq.push({0.0f, static_cast<int>(i)}); }
        while (!pq.empty()) {
            const auto [d, u] = pq.top();
            pq.pop();
            if (d > dist[static_cast<size_t>(u)]) continue;
            for (const auto& [v, w] : adj[static_cast<size_t>(u)]) {
                const float ndist = d + w;
                if (ndist < dist[static_cast<size_t>(v)]) {
                    dist[static_cast<size_t>(v)] = ndist;
                    pq.push({ndist, v});
                }
            }
        }
        return dist;
    };
    const std::vector<float> seamD = boundedDist(isSeamVert, 0.06f);
    const std::vector<float> hemD = boundedDist(isBorderVert, 0.06f);
    dispEdgeDist_.resize(nd);
    for (size_t i = 0; i < nd; ++i) dispEdgeDist_[i] = Vector2(seamD[i], hemD[i]);
}

PackedInt32Array FailoringSim::get_display_edges() const {
    PackedInt32Array out;
    if (!displayCurrent("get_display_edges")) return out;
    out.resize(static_cast<int64_t>(dispEdges_.size()));
    int32_t* o = out.ptrw();
    for (size_t i = 0; i < dispEdges_.size(); ++i) o[i] = dispEdges_[i];
    return out;
}

PackedInt32Array FailoringSim::get_display_border_edges() const {
    PackedInt32Array out;
    if (!displayCurrent("get_display_border_edges")) return out;
    out.resize(static_cast<int64_t>(dispBorderEdges_.size()));
    int32_t* o = out.ptrw();
    for (size_t i = 0; i < dispBorderEdges_.size(); ++i) o[i] = dispBorderEdges_[i];
    return out;
}

PackedVector2Array FailoringSim::get_display_edge_distances() const {
    PackedVector2Array out;
    if (!displayCurrent("get_display_edge_distances")) return out;
    out.resize(static_cast<int64_t>(dispEdgeDist_.size()));
    Vector2* o = out.ptrw();
    for (size_t i = 0; i < dispEdgeDist_.size(); ++i) o[i] = dispEdgeDist_[i];
    return out;
}

// The display topology is tied to the cloth vertex count at setup_display(): the midpoint of edge e is vertex n + e.
bool FailoringSim::displayCurrent(const char* who) const {
    if (dispVertexCount_ == solver_->vertexCount() && dispVertexCount_ >= 0) return true;
    if (dispVertexCount_ < 0)
        UtilityFunctions::push_error("FailoringSim: ", who, ": call setup_display() after the panels are added");
    else
        UtilityFunctions::push_error("FailoringSim: ", who, ": the cloth has ", solver_->vertexCount(), " vertices but setup_display() saw ",
                                     dispVertexCount_, "; call setup_display() again after adding panels");
    return false;
}

PackedInt32Array FailoringSim::get_display_indices() const {
    PackedInt32Array out;
    if (!displayCurrent("get_display_indices")) return out;
    out.resize(static_cast<int64_t>(dispTris_.size()));
    int32_t* o = out.ptrw();
    for (size_t i = 0; i < dispTris_.size(); ++i) o[i] = dispTris_[i];
    return out;
}

PackedVector3Array FailoringSim::get_display_positions(real_t margin) const {
    if (!displayCurrent("get_display_positions")) return PackedVector3Array();
    const auto& x = solver_->positions();
    const size_t n = x.size(), ne = dispEdges_.size() / 2, nd = n + ne;
    std::vector<fl::Vec3> P(nd), N(nd, fl::Vec3(0, 1, 0));
    std::vector<fl::Real> phi(nd, 1e30), lift(nd, 0);
    for (size_t i = 0; i < n; ++i) P[i] = x[i];
    // Symmetric seam welding: solver_->seamLinks() contains bidirectional links (A->B and B->A). The old one-way loop
    // (P[s.a] = to) swapped the two sides across each other and left visible cracks along trousers, waistbands and seams.
    // Instead, symmetrically average closed seam links onto their shared midpoint curve over 3 Jacobi passes, then snap
    // interior T-junction vertices cleanly onto their converged partner segment. Open/unsewn seams (> 5 cm) stay untouched.
    struct ClosedLink { int a, b0, b1; fl::Real t; };
    std::vector<ClosedLink> closed;
    if (dispLevels_ >= 2) {
        const auto links = solver_->seamLinks();
        closed.reserve(links.size());
        for (const auto& s : links) {
            const fl::Vec3 to = x[s.b0] * (1 - s.t) + x[s.b1] * s.t;
            if (fl::length(to - x[s.a]) < fl::Real(0.065)) closed.push_back({s.a, s.b0, s.b1, s.t});
        }
        if (!closed.empty()) {
            std::vector<fl::Vec3> sumP(n, fl::Vec3(0, 0, 0));
            std::vector<fl::Real> sumW(n, fl::Real(0));
            for (int pass = 0; pass < 8; ++pass) {
                std::fill(sumP.begin(), sumP.end(), fl::Vec3(0, 0, 0));
                std::fill(sumW.begin(), sumW.end(), fl::Real(0));
                for (const auto& s : closed) {
                    const fl::Vec3 to = P[static_cast<size_t>(s.b0)] * (1 - s.t) + P[static_cast<size_t>(s.b1)] * s.t;
                    const fl::Vec3 diff = to - P[static_cast<size_t>(s.a)];
                    sumP[static_cast<size_t>(s.a)] += P[static_cast<size_t>(s.a)] + diff * fl::Real(0.5);
                    sumW[static_cast<size_t>(s.a)] += fl::Real(1);
                    const fl::Real w0 = fl::Real(1) - s.t, w1 = s.t;
                    if (w0 > fl::Real(1e-6)) {
                        sumP[static_cast<size_t>(s.b0)] += (P[static_cast<size_t>(s.b0)] - diff * fl::Real(0.5)) * w0;
                        sumW[static_cast<size_t>(s.b0)] += w0;
                    }
                    if (w1 > fl::Real(1e-6)) {
                        sumP[static_cast<size_t>(s.b1)] += (P[static_cast<size_t>(s.b1)] - diff * fl::Real(0.5)) * w1;
                        sumW[static_cast<size_t>(s.b1)] += w1;
                    }
                }
                for (size_t i = 0; i < n; ++i)
                    if (sumW[i] > fl::Real(0)) P[i] = sumP[i] / sumW[i];
            }
            // Close any residual T-junction slits on mismatched/gathered seams: vertices whose link falls strictly
            // inside a partner edge (and are not directly pinned as another link's endpoint) project onto that segment.
            std::vector<char> hasEndpoint(n, 0);
            for (const auto& s : closed) {
                if (s.t <= fl::Real(0.02)) { hasEndpoint[static_cast<size_t>(s.a)] = 1; hasEndpoint[static_cast<size_t>(s.b0)] = 1; }
                else if (s.t >= fl::Real(0.98)) { hasEndpoint[static_cast<size_t>(s.a)] = 1; hasEndpoint[static_cast<size_t>(s.b1)] = 1; }
            }
            std::vector<fl::Vec3> tjSum(n, fl::Vec3(0, 0, 0));
            std::vector<int> tjCnt(n, 0);
            for (const auto& s : closed) {
                if (s.t > fl::Real(0.02) && s.t < fl::Real(0.98) && !hasEndpoint[static_cast<size_t>(s.a)]) {
                    tjSum[static_cast<size_t>(s.a)] += P[static_cast<size_t>(s.b0)] * (1 - s.t) + P[static_cast<size_t>(s.b1)] * s.t;
                    tjCnt[static_cast<size_t>(s.a)] += 1;
                }
            }
            for (size_t i = 0; i < n; ++i)
                if (tjCnt[i] > 0) P[i] = tjSum[i] / fl::Real(tjCnt[i]);
        }
    }
    // The distance to the body. With the body's grid baked on the GPU the CPU grid is of an older pose (the last CPU bake: the start, or
    // the last body_eval): pushing the display mesh out of that one left the walking body showing through the cloth and dented the cloth
    // where the body had been. The point is carried into the grid's pose with the skin next to it: the nearest body vertex and the frame
    // of one of its triangles, in the pose of now and in the grid's pose (a locally rigid motion; the normal comes back the same way).
    const bool carried = body_.gridStale && body_.grid && body_.gridVerts.size() == body_.verts.size() && body_.vertTri.size() == body_.verts.size();
    const double cell = 0.03;
    std::unordered_map<int64_t, std::vector<int>> near;
    auto cellOf = [&](double v) { return static_cast<int64_t>(std::floor(v / cell)); };
    auto key = [](int64_t x, int64_t y, int64_t z) { return static_cast<int64_t>((x * 73856093LL) ^ (y * 19349663LL) ^ (z * 83492791LL)); };
    if (carried)
        for (size_t i = 0; i < body_.verts.size(); ++i)
            near[key(cellOf(body_.verts[i].x), cellOf(body_.verts[i].y), cellOf(body_.verts[i].z))].push_back(static_cast<int>(i));
    auto frame = [&](const std::vector<fl::Vec3>& v, int k, fl::Vec3& e, fl::Vec3& t, fl::Vec3& nn) {
        const auto& o = body_.vertTri[static_cast<size_t>(k)];
        if (o[0] < 0) return false;
        const fl::Vec3 ab = v[static_cast<size_t>(o[0])] - v[static_cast<size_t>(k)], ac = v[static_cast<size_t>(o[1])] - v[static_cast<size_t>(k)];
        e = fl::normalized(ab);
        nn = fl::normalized(fl::cross(ab, ac));
        t = fl::cross(nn, e);
        return fl::dot(e, e) > 0.5 && fl::dot(nn, nn) > 0.5;
    };
    auto dist = [&](const fl::Vec3& p, fl::Vec3& nrm) -> fl::Real {
        if (!carried) return active_->eval(p, nrm);
        fl::Real best = 1e30;
        nrm = fl::Vec3(0, 1, 0);
        for (const auto& c : colliders_) {   // the floor and the other shapes stand still
            fl::Vec3 nc;
            const fl::Real d = c->eval(p, nc);
            if (d < best) { best = d; nrm = nc; }
        }
        const int64_t cx = cellOf(p.x), cy = cellOf(p.y), cz = cellOf(p.z);
        int k = -1;
        double bd = 1e30;
        for (int dx = -1; dx <= 1; ++dx)
            for (int dy = -1; dy <= 1; ++dy)
                for (int dz = -1; dz <= 1; ++dz) {
                    auto it = near.find(key(cx + dx, cy + dy, cz + dz));
                    if (it == near.end()) continue;
                    for (int i : it->second) {
                        const fl::Vec3 d = body_.verts[static_cast<size_t>(i)] - p;
                        const double d2 = fl::dot(d, d);
                        if (d2 < bd) { bd = d2; k = i; }
                    }
                }
        if (k < 0) return best;   // more than 3 cm from every body vertex: nothing to push out of
        fl::Vec3 e0, t0, n0, e1, t1, n1;
        fl::Vec3 pg = p - body_.verts[static_cast<size_t>(k)] + body_.gridVerts[static_cast<size_t>(k)];
        const bool rigid = frame(body_.verts, k, e0, t0, n0) && frame(body_.gridVerts, k, e1, t1, n1);
        if (rigid) {
            const fl::Vec3 q = p - body_.verts[static_cast<size_t>(k)];
            pg = body_.gridVerts[static_cast<size_t>(k)] + e1 * fl::dot(q, e0) + t1 * fl::dot(q, t0) + n1 * fl::dot(q, n0);
        }
        fl::Vec3 gr;
        const fl::Real d = body_.grid->eval(pg, &gr);
        if (d < best) {
            best = d;
            const fl::Real l = fl::length(gr);
            const fl::Vec3 ng = l > 1e-9 ? gr / l : fl::Vec3(0, 1, 0);
            nrm = rigid ? e0 * fl::dot(ng, e1) + t0 * fl::dot(ng, t1) + n0 * fl::dot(ng, n1) : ng;
        }
        return best;
    };
    // The cloth's own smooth normals (as get_display_normals), for curved midpoints below.
    static const bool curved = std::getenv("FL_FLATDISPLAY") == nullptr;
    std::vector<fl::Vec3> SN(curved ? nd : 0, fl::Vec3(0, 0, 0));
    if (curved) {
        auto ang = [](const fl::Vec3& a, const fl::Vec3& b) { return std::atan2(fl::length(fl::cross(a, b)), fl::dot(a, b)); };
        for (const auto& t : solver_->triangles()) {
            const fl::Vec3 &a = P[static_cast<size_t>(t[0])], &b = P[static_cast<size_t>(t[1])], &c = P[static_cast<size_t>(t[2])];
            const fl::Vec3 u = fl::normalized(fl::cross(b - a, c - a));
            SN[static_cast<size_t>(t[0])] += u * ang(b - a, c - a);
            SN[static_cast<size_t>(t[1])] += u * ang(a - b, c - b);
            SN[static_cast<size_t>(t[2])] += u * ang(a - c, b - c);
        }
        for (size_t i = 0; i < n; ++i) SN[i] = fl::normalized(SN[i]);
        // Symmetrically weld normals across smooth closed seams before PN-triangle curving so curvature stays continuous up to seams.
        if (!closed.empty()) {
            std::vector<fl::Vec3> wn(n, fl::Vec3(0, 0, 0));
            std::vector<fl::Real> ww(n, fl::Real(0));
            for (const auto& s : closed) {
                const fl::Vec3 na = SN[static_cast<size_t>(s.a)];
                const fl::Vec3 nb = fl::normalized(SN[static_cast<size_t>(s.b0)] * (1 - s.t) + SN[static_cast<size_t>(s.b1)] * s.t);
                if (fl::dot(na, nb) > fl::Real(0.20)) {
                    const fl::Vec3 midN = fl::normalized(na + nb);
                    wn[static_cast<size_t>(s.a)] += midN;
                    ww[static_cast<size_t>(s.a)] += fl::Real(1);
                    const fl::Real w0 = fl::Real(1) - s.t, w1 = s.t;
                    if (w0 > fl::Real(1e-6)) { wn[static_cast<size_t>(s.b0)] += midN * w0; ww[static_cast<size_t>(s.b0)] += w0; }
                    if (w1 > fl::Real(1e-6)) { wn[static_cast<size_t>(s.b1)] += midN * w1; ww[static_cast<size_t>(s.b1)] += w1; }
                }
            }
            for (size_t i = 0; i < n; ++i)
                if (ww[i] > fl::Real(0)) SN[i] = fl::normalized(wn[i]);
        }
    }
    if (active_)
        for (size_t i = 0; i < n; ++i) phi[i] = dist(P[i], N[i]);
    if (active_ && dispLevels_ >= 2)
        for (size_t i = 0; i < n; ++i)   // cloth vertices closer than the margin are shown at the margin
            for (int it = 0; it < 4 && phi[i] < fl::Real(margin) - 1e-5; ++it) {
                P[i] += N[i] * (fl::Real(margin) - phi[i]);
                phi[i] = dist(P[i], N[i]);
            }
    for (size_t e = 0; e < ne; ++e) {
        const int i = dispEdges_[2 * e], j = dispEdges_[2 * e + 1];
        fl::Vec3& m = P[n + e];
        m = (P[i] + P[j]) * 0.5;
        if (curved) {
            // The middle of the cubic through both ends that leaves each end in its tangent plane (the edge of a PN triangle, Vlachos
            // et al. 2001): the display mesh rounds a fold instead of drawing the cloth's 4 cm facets. Edges on the cloth's border
            // (hems, and seams, whose two sides have their own normals) stay straight, so sewn edges still meet.
            const fl::Vec3 ni = SN[static_cast<size_t>(i)], nj = SN[static_cast<size_t>(j)];
            if (dispEdgeInner_[e]) m = m - (ni * fl::dot(P[j] - P[i], ni) + nj * fl::dot(P[i] - P[j], nj)) * 0.125;
            SN[n + e] = fl::normalized(ni + nj);
        }
        if (!active_) continue;
        const bool closeEnds = !(phi[i] > 0.012 && phi[j] > 0.012);
        if (dispLevels_ < 2 && !closeEnds) continue;
        // a midpoint keeps the clearance of its ends (at least the margin): over a curved body the straight chord between
        // two cloth vertices dips into the skin, the cloth would follow the body there. With two levels every midpoint is
        // checked, also between two vertices that are far from the body: a coarse sleeve's hem edge can cut straight
        // through the arm with both ends 2 cm away.
        const fl::Real target = dispLevels_ >= 2 ? (closeEnds ? std::max(std::min(phi[i], phi[j]), fl::Real(margin)) : fl::Real(margin))
                                                  : std::min(phi[i], phi[j]);
        fl::Vec3 nm;
        fl::Real pm = dist(m, nm);
        // the body's distance field is exact only within 6 mm of the skin (SdfGrid band); deeper (a chord 2 cm into a
        // swinging arm) one step lands short, so step again from where it landed
        for (int it = 0; it < 4 && pm < target - 1e-5; ++it) {
            m += nm * (target - pm);
            pm = dist(m, nm);
        }
        phi[n + e] = std::max(pm, target);
        N[n + e] = nm;
    }
    if (active_ && dispLevels_ < 2)   // one level: lift whole triangles (at most 4 mm) where their middles dip in
        for (size_t t = 0; t + 2 < dispTris_.size(); t += 3) {
            const int a = dispTris_[t], b = dispTris_[t + 1], c = dispTris_[t + 2];
            if (phi[a] > 0.012 && phi[b] > 0.012 && phi[c] > 0.012) continue;
            const fl::Vec3 probe[4] = {(P[a] + P[b] + P[c]) / 3.0, (P[a] + P[b]) * 0.5, (P[b] + P[c]) * 0.5, (P[c] + P[a]) * 0.5};
            fl::Real low = 1e30;
            for (const fl::Vec3& q : probe) {
                fl::Vec3 nq;
                low = std::min(low, dist(q, nq));
            }
            const fl::Real need = std::min(fl::Real(0.004), margin - low);
            for (int v : {a, b, c})
                if (need > lift[v]) lift[v] = need;
        }
    PackedVector3Array out;
    out.resize(static_cast<int64_t>(nd));
    Vector3* o = out.ptrw();
    for (size_t i = 0; i < nd; ++i) o[i] = toGd(P[i] + N[i] * lift[i]);
    return out;
}

PackedVector3Array FailoringSim::get_display_normals(const PackedVector3Array& positions) const {
    PackedVector3Array out;
    if (!displayCurrent("get_display_normals")) return out;
    const int64_t nd = static_cast<int64_t>(dispVertexCount_) + static_cast<int64_t>(dispEdges_.size() / 2);
    if (positions.size() != nd) return out;  // not the display mesh of this sim: the caller computes them another way
    const Vector3* p = positions.ptr();
    // Smooth angle-weighted normals of the cloth triangles, welded across smooth closed seams (< 78 deg crease), with
    // Vlachos PN-triangle quadratic midpoint normals blended with the subdivided display normal wherever body push-out
    // visibly curved the mesh away from the cubic patch. FL_FLATNORMALS=1: raw display-triangle normals.
    static const bool flat = std::getenv("FL_FLATNORMALS") != nullptr;
    std::vector<Vector3> n(static_cast<size_t>(nd), Vector3());
    auto face = [&](std::vector<Vector3>& dst, int a, int b, int c) {
        const Vector3 e1 = p[b] - p[a], e2 = p[c] - p[a];
        const Vector3 fn = e1.cross(e2);
        const real_t len = fn.length();
        if (len <= 1e-12) return;
        const Vector3 u = fn / len;
        dst[static_cast<size_t>(a)] += u * e1.angle_to(e2);
        dst[static_cast<size_t>(b)] += u * (p[a] - p[b]).angle_to(p[c] - p[b]);
        dst[static_cast<size_t>(c)] += u * (p[a] - p[c]).angle_to(p[b] - p[c]);
    };
    if (flat) {
        for (size_t t = 0; t + 2 < dispTris_.size(); t += 3) face(n, dispTris_[t], dispTris_[t + 1], dispTris_[t + 2]);
    } else {
        for (const auto& t : solver_->triangles()) face(n, t[0], t[1], t[2]);
        const size_t nv = static_cast<size_t>(dispVertexCount_);
        for (size_t i = 0; i < nv; ++i) n[i] = n[i].length_squared() > 1e-12 ? n[i].normalized() : Vector3(0, 0, 1);
        // Cross-seam normal welding for closed seams so multi-panel garments shade continuously across joins.
        const auto links = solver_->seamLinks();
        if (!links.empty()) {
            std::vector<Vector3> wn(nv, Vector3());
            std::vector<real_t> ww(nv, 0.0);
            for (const auto& s : links) {
                const Vector3 to = p[s.b0] * static_cast<real_t>(1.0 - s.t) + p[s.b1] * static_cast<real_t>(s.t);
                if (p[s.a].distance_squared_to(to) > real_t(0.015 * 0.015)) continue;
                const Vector3 na = n[static_cast<size_t>(s.a)];
                Vector3 nb = n[static_cast<size_t>(s.b0)] * static_cast<real_t>(1.0 - s.t) + n[static_cast<size_t>(s.b1)] * static_cast<real_t>(s.t);
                if (nb.length_squared() <= 1e-12) continue;
                nb = nb.normalized();
                if (na.dot(nb) > real_t(0.20)) {
                    const Vector3 midN = (na + nb).normalized();
                    wn[static_cast<size_t>(s.a)] += midN;
                    ww[static_cast<size_t>(s.a)] += real_t(1.0);
                    const real_t w0 = static_cast<real_t>(1.0 - s.t), w1 = static_cast<real_t>(s.t);
                    if (w0 > real_t(1e-6)) { wn[static_cast<size_t>(s.b0)] += midN * w0; ww[static_cast<size_t>(s.b0)] += w0; }
                    if (w1 > real_t(1e-6)) { wn[static_cast<size_t>(s.b1)] += midN * w1; ww[static_cast<size_t>(s.b1)] += w1; }
                }
            }
            for (size_t i = 0; i < nv; ++i)
                if (ww[i] > real_t(0.0) && wn[i].length_squared() > 1e-12) n[i] = wn[i].normalized();
        }
        // Display-mesh normals (captures body push-out bends over knees, hips, shoulders where disp moved off the cubic patch).
        std::vector<Vector3> ndisp(static_cast<size_t>(nd), Vector3());
        for (size_t t = 0; t + 2 < dispTris_.size(); t += 3) face(ndisp, dispTris_[t], dispTris_[t + 1], dispTris_[t + 2]);
        for (size_t i = nv; i < static_cast<size_t>(nd); ++i)
            if (ndisp[i].length_squared() > 1e-12) ndisp[i] = ndisp[i].normalized();
        const size_t ne = dispEdges_.size() / 2;
        for (size_t e = 0; e < ne; ++e) {   // an edge's ends were made before its midpoint
            const size_t i = static_cast<size_t>(dispEdges_[2 * e]);
            const size_t j = static_cast<size_t>(dispEdges_[2 * e + 1]);
            const Vector3& ni = n[i];
            const Vector3& nj = n[j];
            Vector3 nm = ni + nj;
            if (dispEdgeInner_[e]) {
                const Vector3 d = p[j] - p[i];
                const real_t d2 = d.length_squared();
                if (d2 > real_t(1e-10)) {
                    const real_t v = real_t(2.0) * d.dot(nm) / d2;
                    const Vector3 npn = nm - d * v;
                    if (npn.length_squared() > real_t(1e-6) && npn.dot(nm) > real_t(0.2)) nm = npn;
                }
            }
            nm = nm.length_squared() > real_t(1e-12) ? nm.normalized() : Vector3(0, 0, 1);
            // If body push-out displaced this midpoint off the PN-curved position, blend smoothly toward the real surface normal.
            if (dispEdgeInner_[e] && ndisp[nv + e].length_squared() > real_t(0.5) && nm.dot(ndisp[nv + e]) > real_t(0.3)) {
                Vector3 pnMid = (p[i] + p[j]) * real_t(0.5);
                pnMid -= (ni * (p[j] - p[i]).dot(ni) + nj * (p[i] - p[j]).dot(nj)) * real_t(0.125);
                const real_t err = p[nv + e].distance_to(pnMid);
                if (err > real_t(0.0008)) {
                    const real_t w = std::min<real_t>(real_t(0.55), (err - real_t(0.0008)) / real_t(0.004));
                    nm = (nm * (real_t(1.0) - w) + ndisp[nv + e] * w).normalized();
                }
            }
            n[nv + e] = nm;
        }
    }
    out.resize(nd);
    Vector3* o = out.ptrw();
    for (size_t i = 0; i < n.size(); ++i) o[i] = n[i].length_squared() > 1e-12 ? n[i].normalized() : Vector3(0, 0, 1);
    return out;
}

Dictionary FailoringSim::compute_cloth_shading(const PackedVector3Array& disp, const PackedVector3Array& nrm, const PackedInt32Array& idx,
                                               const PackedFloat32Array& rest_area, const PackedVector3Array& body, real_t h, bool use_ao) {
    Dictionary res;
    const int64_t nd = disp.size();
    if (nd == 0 || nrm.size() != nd || rest_area.size() != nd) return res;
    const Vector3* p = disp.ptr();
    const Vector3* nn = nrm.ptr();
    const int32_t* tri = idx.ptr();
    const float* s2 = rest_area.ptr();
    const int64_t nidx = idx.size();

    std::vector<float> s3(static_cast<size_t>(nd), 0.0f);
    std::vector<Vector3> nb(static_cast<size_t>(nd), Vector3(0, 0, 0));
    std::vector<float> cnt(static_cast<size_t>(nd), 0.0f);
    for (int64_t t = 0; t + 2 < nidx; t += 3) {
        const int a = tri[t], b = tri[t + 1], c = tri[t + 2];
        if (a < 0 || b < 0 || c < 0 || a >= nd || b >= nd || c >= nd) continue;
        const Vector3 &pa = p[a], &pb = p[b], &pc = p[c];
        const float a3 = static_cast<float>(0.5 * (pb - pa).cross(pc - pa).length());
        s3[static_cast<size_t>(a)] += a3;
        s3[static_cast<size_t>(b)] += a3;
        s3[static_cast<size_t>(c)] += a3;
        nb[static_cast<size_t>(a)] += pb + pc;
        nb[static_cast<size_t>(b)] += pa + pc;
        nb[static_cast<size_t>(c)] += pa + pb;
        cnt[static_cast<size_t>(a)] += 2.0f;
        cnt[static_cast<size_t>(b)] += 2.0f;
        cnt[static_cast<size_t>(c)] += 2.0f;
    }

    auto hashKey = [](int64_t x, int64_t y, int64_t z) -> int64_t {
        return static_cast<int64_t>((x * 73856093LL) ^ (y * 19349663LL) ^ (z * 83492791LL));
    };
    auto smoothstepf = [](float e0, float e1, float x) -> float {
        const float t = std::max(0.0f, std::min(1.0f, (x - e0) / (e1 - e0)));
        return t * t * (3.0f - 2.0f * t);
    };

    // Dynamic body spatial hash (only vertices near the cloth's AABB) + cloth fold/layer self-occlusion hash
    const float bodyGap = 0.045f;
    const float bodyCell = 0.025f;
    const float invBodyCell = 1.0f / bodyCell;
    std::unordered_map<int64_t, std::vector<int>> bodyGrid;
    if (use_ao && !body.is_empty()) {
        Vector3 blo = p[0], bhi = p[0];
        for (int64_t i = 1; i < nd; ++i) {
            blo.x = std::min(blo.x, p[i].x); blo.y = std::min(blo.y, p[i].y); blo.z = std::min(blo.z, p[i].z);
            bhi.x = std::max(bhi.x, p[i].x); bhi.y = std::max(bhi.y, p[i].y); bhi.z = std::max(bhi.z, p[i].z);
        }
        const float pad = bodyGap + bodyCell;
        blo -= Vector3(pad, pad, pad);
        bhi += Vector3(pad, pad, pad);
        const Vector3* bp = body.ptr();
        const int64_t nbody = body.size();
        bodyGrid.reserve(static_cast<size_t>(std::min<int64_t>(nbody, 4096)));
        for (int64_t i = 0; i < nbody; ++i) {
            const Vector3& q = bp[i];
            if (q.x < blo.x || q.x > bhi.x || q.y < blo.y || q.y > bhi.y || q.z < blo.z || q.z > bhi.z) continue;
            bodyGrid[hashKey(static_cast<int64_t>(std::floor(q.x * invBodyCell)), static_cast<int64_t>(std::floor(q.y * invBodyCell)),
                             static_cast<int64_t>(std::floor(q.z * invBodyCell)))]
                .push_back(static_cast<int>(i));
        }
    }

    const float selfR = 0.024f;
    const float invSelfCell = 1.0f / selfR;
    std::unordered_map<int64_t, std::vector<int>> clothGrid;
    const int64_t selfStride = std::max<int64_t>(1, nd / 6000);
    if (use_ao && nd > 64) {
        clothGrid.reserve(static_cast<size_t>(nd / selfStride));
        for (int64_t i = 0; i < nd; i += selfStride) {
            const Vector3& q = p[i];
            clothGrid[hashKey(static_cast<int64_t>(std::floor(q.x * invSelfCell)), static_cast<int64_t>(std::floor(q.y * invSelfCell)),
                              static_cast<int64_t>(std::floor(q.z * invSelfCell)))]
                .push_back(static_cast<int>(i));
        }
    }

    PackedVector2Array sc;
    PackedFloat32Array ao;
    sc.resize(nd);
    ao.resize(nd);
    Vector2* scW = sc.ptrw();
    float* aoW = ao.ptrw();
    const float curvScale = 1.0f / std::max(0.002f, 0.48f * static_cast<float>(h));
    const Vector3* bp = body.ptr();

    for (int64_t i = 0; i < nd; ++i) {
        const size_t ui = static_cast<size_t>(i);
        float strain = 0.0f;
        if (s2[i] > 1e-12f) strain = s3[ui] / s2[i] - 1.0f;
        const float sn = std::max(-1.0f, std::min(1.0f, strain / 0.10f));
        float cn = 0.0f;
        if (cnt[ui] > 0.0f) {
            const Vector3 lap = nb[ui] / cnt[ui] - p[i];
            cn = std::max(-1.0f, std::min(1.0f, static_cast<float>(-lap.dot(nn[i])) * curvScale));
        }
        scW[i] = Vector2(sn, cn);

        float a = 1.0f;
        if (use_ao && !bodyGrid.empty()) {
            const int64_t cx = static_cast<int64_t>(std::floor(p[i].x * invBodyCell));
            const int64_t cy = static_cast<int64_t>(std::floor(p[i].y * invBodyCell));
            const int64_t cz = static_cast<int64_t>(std::floor(p[i].z * invBodyCell));
            float bestD2 = bodyGap * bodyGap;
            for (int dx = -1; dx <= 1; ++dx)
                for (int dy = -1; dy <= 1; ++dy)
                    for (int dz = -1; dz <= 1; ++dz) {
                        auto it = bodyGrid.find(hashKey(cx + dx, cy + dy, cz + dz));
                        if (it == bodyGrid.end()) continue;
                        const auto& bucket = it->second;
                        const size_t step = std::max<size_t>(1, bucket.size() / 12);
                        for (size_t k = 0; k < bucket.size(); k += step) {
                            const float d2 = static_cast<float>(p[i].distance_squared_to(bp[bucket[k]]));
                            if (d2 < bestD2) bestD2 = d2;
                        }
                    }
            const float bd = std::sqrt(bestD2);
            a *= 0.68f + 0.32f * smoothstepf(0.0f, bodyGap, bd);
        }
        if (use_ao && !clothGrid.empty()) {
            const int64_t cx = static_cast<int64_t>(std::floor(p[i].x * invSelfCell));
            const int64_t cy = static_cast<int64_t>(std::floor(p[i].y * invSelfCell));
            const int64_t cz = static_cast<int64_t>(std::floor(p[i].z * invSelfCell));
            float occ = 0.0f;
            const float r2 = selfR * selfR;
            for (int dx = -1; dx <= 1; ++dx)
                for (int dy = -1; dy <= 1; ++dy)
                    for (int dz = -1; dz <= 1; ++dz) {
                        auto it = clothGrid.find(hashKey(cx + dx, cy + dy, cz + dz));
                        if (it == clothGrid.end()) continue;
                        const auto& bucket = it->second;
                        const size_t step = std::max<size_t>(1, bucket.size() / 12);
                        for (size_t k = 0; k < bucket.size(); k += step) {
                            const int j = bucket[k];
                            if (j == i) continue;
                            const Vector3 diff = p[j] - p[i];
                            const float d2 = static_cast<float>(diff.length_squared());
                            if (d2 >= r2 || d2 < 1e-8f) continue;
                            const float proj = static_cast<float>(diff.dot(nn[i]));
                            if (proj <= 0.0022f) continue;  // only cloth sitting in front of this outward face (deep folds, overlapping layers)
                            const float d = std::sqrt(d2);
                            const float elev = proj / d;
                            occ += (1.0f - d / selfR) * elev * elev;
                        }
                    }
            const float selfAo = 1.0f - 0.34f * std::min(1.0f, occ * 0.38f);
            a *= selfAo;
        }
        a *= 1.0f - 0.42f * std::max(0.0f, -cn);
        a *= 1.0f - 0.18f * std::max(0.0f, -sn);
        aoW[i] = std::max(0.28f, std::min(1.0f, a));
    }
    res["sc"] = sc;
    res["ao"] = ao;
    return res;
}

Dictionary FailoringSim::solidify_cloth_frame(const PackedVector3Array& pos, const PackedVector3Array& nrm, const PackedColorArray& col,
                                              const PackedVector2Array& uv2, const PackedFloat32Array& thick_out,
                                              const PackedFloat32Array& thick_in, const PackedInt32Array& border_edges) {
    Dictionary res;
    const int64_t nd = pos.size();
    if (nd == 0 || nrm.size() != nd || col.size() != nd || uv2.size() != nd || thick_out.size() != nd || thick_in.size() != nd) return res;
    const int64_t nb = border_edges.size() / 2;
    const int64_t total = 2 * nd + 4 * nb;

    PackedVector3Array outP, outN;
    PackedColorArray outC;
    PackedVector2Array outU2;
    outP.resize(total);
    outN.resize(total);
    outC.resize(total);
    outU2.resize(total);

    const Vector3* p = pos.ptr();
    const Vector3* n = nrm.ptr();
    const Color* c = col.ptr();
    const Vector2* u2 = uv2.ptr();
    const float* to = thick_out.ptr();
    const float* ti = thick_in.ptr();
    const int32_t* be = border_edges.ptr();

    Vector3* op = outP.ptrw();
    Vector3* on = outN.ptrw();
    Color* oc = outC.ptrw();
    Vector2* ou2 = outU2.ptrw();

    for (int64_t i = 0; i < nd; ++i) {
        const Vector3 ni = n[i].length_squared() > real_t(1e-10) ? n[i].normalized() : Vector3(0, 0, 1);
        op[i] = p[i] + ni * to[i];
        on[i] = ni;
        oc[i] = c[i];
        ou2[i] = u2[i];

        const int64_t bi = nd + i;
        op[bi] = p[i] - ni * ti[i];
        on[bi] = -ni;
        oc[bi] = c[i];
        ou2[bi] = Vector2(u2[i].x, -u2[i].y);  // curvature sign flips on the inner face
    }

    for (int64_t k = 0; k < nb; ++k) {
        const int64_t u = be[2 * k];
        const int64_t v = be[2 * k + 1];
        const int64_t base = 2 * nd + 4 * k;
        if (u < 0 || v < 0 || u >= nd || v >= nd) continue;
        const Vector3 nu = on[u], nv = on[v];
        Vector3 nAvg = nu + nv;
        nAvg = nAvg.length_squared() > real_t(1e-10) ? nAvg.normalized() : nu;
        // Border edge (u -> v) is CCW around panel interior, so (p[v] - p[u]) x outward_normal points strictly outward.
        Vector3 rimN = (p[v] - p[u]).cross(nAvg);
        rimN = rimN.length_squared() > real_t(1e-10) ? rimN.normalized() : nAvg;
        // Softly rounded bevel normals so hems, necklines, cuffs and lapels catch studio light naturally.
        auto safeN = [&](const Vector3& v, const Vector3& fb) -> Vector3 {
            return v.length_squared() > real_t(1e-10) ? v.normalized() : fb;
        };
        const Vector3 nuOut = safeN(rimN * real_t(0.72) + nu * real_t(0.28), rimN);
        const Vector3 nvOut = safeN(rimN * real_t(0.72) + nv * real_t(0.28), rimN);
        const Vector3 nvIn = safeN(rimN * real_t(0.72) - nv * real_t(0.28), rimN);
        const Vector3 nuIn = safeN(rimN * real_t(0.72) - nu * real_t(0.28), rimN);

        op[base + 0] = op[u];       on[base + 0] = nuOut; oc[base + 0] = c[u]; ou2[base + 0] = u2[u];
        op[base + 1] = op[v];       on[base + 1] = nvOut; oc[base + 1] = c[v]; ou2[base + 1] = u2[v];
        op[base + 2] = op[nd + v];  on[base + 2] = nvIn;  oc[base + 2] = c[v]; ou2[base + 2] = u2[v];
        op[base + 3] = op[nd + u];  on[base + 3] = nuIn;  oc[base + 3] = c[u]; ou2[base + 3] = u2[u];
    }

    res["pos"] = outP;
    res["nrm"] = outN;
    res["col"] = outC;
    res["uv2"] = outU2;
    return res;
}

void FailoringSim::set_param(const String& name, real_t v) {
    fl::SolverParams& p = solver_->params();
    solver_->wake();   // a changed setting (gravity, stiffness, ...) wakes a sleeping cloth (SolverParams::sleepStep)
    if (name == "substeps") p.substeps = static_cast<int>(v);
    else if (name == "newton_iterations") p.newtonIterations = static_cast<int>(v);
    else if (name == "dt") p.dt = v;
    else if (name == "display_levels") dispLevels_ = std::max(1, std::min(3, static_cast<int>(v)));  // before setup_display()
    else if (name == "seam_stiffness") p.seamStiffness = v;
    else if (name == "seam_ramp_frames") p.seamRampFrames = static_cast<int>(v);
    else if (name == "damping_scale") solver_->setDampingScale(std::max(real_t(0), v));   // live: the model is rebuilt
    else if (name == "seam_scale") p.seamScale = std::max(real_t(0), v);   // 0 = unsewn, live (docs/LIVE_DRAPE_PLAN.md)
    else if (name == "self_collision") p.selfCollision = v != 0;
    else if (name == "self_thickness") p.selfThickness = std::max(real_t(0.0005), v);
    else if (name == "body_friction_mode") p.bodyFrictionMode = static_cast<int>(v);      // 0 after the solve, 2 inside it
    else if (name == "friction_slip_velocity") p.frictionSlipVelocity = v;              // m/s, mode 2 smoothing
    else if (name == "contact_offset") p.contactOffset = v;
    else if (name == "contact_band") p.contactBand = v;
    else if (name == "tension_stiffness") p.tensionStiffness = v != 0;
    else if (name == "hessian_auto") p.hessianAuto = v != 0;  // 0: always the model of tension_stiffness
    else if (name == "gravity_y") p.gravity.y = v;
    else if (name == "gpu") {  // 1: run the conjugate gradient on the GPU (with linear_solver 1)
        // the device is created here, on the calling (main) thread: created on the editor's worker thread and freed on the
        // main thread with the sim, Godot 4.3 crashed (measured with SwiftShader). The worker then only uses it.
        if (v != 0 && !gpu_) {
            gpu_ = std::make_shared<GpuCg>();
            if (!gpu_->ready()) UtilityFunctions::push_warning("FailoringSim: no GPU solver (", String(gpu_->error().c_str()), "), the CPU solves");
        }
        if (v == 0) gpu_.reset();
        attachGpu();
    }
    else if (name == "gpu_bake") gpuBake_ = v != 0;   // with gpu_step: the body's distance grid is baked on the GPU (gpu_bake_kernels.inc)
    else if (name == "gpu_bake_coarse") gpuBakeCoarse_ = std::max(0, static_cast<int>(v));   // 0: about 21 mm
    else if (name == "gpu_bake_band") gpuBakeBand_ = std::max<real_t>(0.001, v);
    else if (name == "gpu_persistent") { gpuPersistent_ = static_cast<int>(v); if (gpuStep_) gpuStep_->setPersistent(gpuPersistent_); }   // bit 0 CG, bit 1 line search + strain
    else if (name == "gpu_step") {  // 1: whole frames on the GPU (gpu_step.h); the device is made on the first stepped frame
        if (v != 0 && !gpuStep_) { gpuStep_ = std::make_shared<GpuStep>(); if (gpuPersistent_ >= 0) gpuStep_->setPersistent(gpuPersistent_); }
        if (v == 0) gpuStep_.reset();
    }
    else if (name == "gpu_verify") { if (gpu_) gpu_->setVerify(v != 0); }  // after "gpu": check every solve on the CPU
    // fast solve (docs/GPU_SOLVER_NOTES.md): linear_solver 0 = Cholesky, 1 = conjugate gradient
    else if (name == "linear_solver") p.linearSolver = v >= 1 ? fl::LinearSolver::ConjugateGradient : fl::LinearSolver::Cholesky;
    else if (name == "cg_block_jacobi") p.cgBlockJacobi = v != 0;
    else if (name == "cg_max_iterations") p.cgMaxIterations = static_cast<int>(v);
    else if (name == "newton_moving") p.newtonIterationsMoving = static_cast<int>(v);   // SolverParams::newtonIterationsMoving (GPU stepper)
    else if (name == "cvf_knit") p.cvfKnit = v != 0;   // SolverParams::cvfKnit
    else if (name == "substeps_moving") p.movingSubsteps = std::max(0, static_cast<int>(v));   // SolverParams::movingSubsteps (GPU stepper)
    else if (name == "cg_later") p.cgMaxIterationsLater = static_cast<int>(v);
    else if (name == "cg_tol_later") p.cgToleranceLater = std::max(real_t(0), v);
    else if (name == "settle_substeps") p.settleSubstepFactor = std::max(1, static_cast<int>(v));   // SolverParams::settleSubstepFactor
    else if (name == "cg_tolerance") p.cgTolerance = v;
    else if (name == "strain_limit") { p.strainLimit = v; solver_->strainParamsChanged(); }
    else if (name == "strain_stats") strainStats_ = v != 0;
    else if (name == "strain_passes") p.strainLimitPasses = static_cast<int>(v);
    else if (name == "strain_limit_knit") { p.strainLimitKnit = v; solver_->strainParamsChanged(); }   // the limit of knit edges (a strain)
    else if (name == "strain_limit_soft_below") { p.strainLimitSoftBelow = std::max(real_t(0), v); solver_->strainParamsChanged(); }   // N/m, SolverParams::strainLimitSoftBelow
    else if (name == "contact_velocity_filter") p.contactVelocityFilter = v != 0;   // docs/RESEARCH_RESULTS_SOLVER.md failure 1
    else if (name == "sleep_step") p.sleepStep = std::max(real_t(0), v);       // m: mean vertex motion per frame below which the cloth sleeps
    else if (name == "sleep_grip") p.sleepGrip = std::max(real_t(1), v);
    else if (name == "relax_frames") p.relaxFrames = std::max(0, static_cast<int>(v));   // SolverParams::relaxFrames: sewing without momentum
    else if (name == "sleep_skip") p.sleepSkip = v != 0;   // frozen cloth: frames are not simulated (SolverParams::sleepSkip)
    else if (name == "sleep_frames") p.sleepFrames = std::max(1, static_cast<int>(v));
    else if (name == "self_friction") p.selfFriction = std::max(real_t(0), v);       // cloth-on-cloth mu of the self-collision projection
    else if (name == "stretch_damping") p.stretchDamping = std::max(real_t(0), v);
    else if (name == "shear_damping") p.shearDamping = std::max(real_t(0), v);
    else if (name == "bend_damping") p.bendDamping = std::max(real_t(0), v);
    else if (name == "seam_damping") p.seamDamping = std::max(real_t(0), v);
    else if (name == "seam_huber_delta") p.seamHuberDelta = std::max(real_t(0), v);
    else if (name == "contact_al") p.contactAL = v != 0;
    else if (name == "contact_al_stiffness") p.contactALStiffness = std::max(real_t(0), v);
    else if (name == "contact_al_elastic") p.contactALElasticScale = std::max(real_t(0), v);
    else if (name == "contact_damping") p.contactDamping = std::max(real_t(0), v);
    else if (name == "cg_amg") { p.cgAmgMode = std::max(0, static_cast<int>(v)); solver_->strainParamsChanged(); }
    else if (name == "cg_amg_radius") { p.cgAmgRadius = std::max(1, static_cast<int>(v)); solver_->strainParamsChanged(); }
    else if (name == "cg_amg_parents") { p.cgAmgParents = std::max(1, std::min(4, static_cast<int>(v))); solver_->strainParamsChanged(); }
    else if (name == "cg_amg_coarse_iters") p.cgAmgCoarseIters = std::max(0, static_cast<int>(v));
    else if (name == "cg_amg_omega") p.cgAmgOmega = std::max(real_t(0.05), std::min(real_t(1.5), v));
    else if (name == "newton_tolerance") p.newtonTolerance = v;
    else UtilityFunctions::push_warning("FailoringSim: unknown parameter ", name);
}

void FailoringSim::step(int frames) {
    try {
        for (int i = 0; i < frames; ++i) {
            // moved props: their motion (and the body's, elsewhere) for this frame. Without props this branch is not taken.
            if (propsMoved_) solver_->setColliderMotion(propMotion());
            if (props_.empty() && solver_->canSkipFrame()) {   // asleep, still and nothing changed: the frame would change nothing
                solver_->setColliderMotion({});
                ++skippedFrames_;
                continue;
            }
            lastFrameBaked_ = false;
            if (gpuStepFrame()) lastFrameBaked_ = gpuBakeActive();
            else {
                ensureCpuGrid();   // the CPU solver reads the CPU grid, which the GPU bake leaves stale
                solver_->step();
            }
            // The surface motion described one frame; the solver keeps it until replaced, so clear it (the browser sets
            // it before every fl_step(1)). Otherwise a body moved once is dragged against the cloth on every later frame.
            solver_->setColliderMotion({});
            if (!props_.empty()) {
                bodyMotion_.clear();
                endPropFrame();
            }
        }
    } catch (const std::exception& e) {
        UtilityFunctions::push_error("FailoringSim: step failed: ", String(e.what()));
    }
}

PackedVector3Array FailoringSim::get_positions() const { return toGdArray(solver_->positions()); }
PackedVector3Array FailoringSim::get_velocities() const { return toGdArray(solver_->velocities()); }

PackedInt32Array FailoringSim::get_indices() const {
    PackedInt32Array out;
    const auto& t = solver_->triangles();
    out.resize(static_cast<int64_t>(t.size()) * 3);
    int32_t* o = out.ptrw();
    for (size_t i = 0; i < t.size(); ++i)
        for (int k = 0; k < 3; ++k) o[3 * i + k] = t[i][k];
    return out;
}

int FailoringSim::get_vertex_count() const { return solver_->vertexCount(); }
int FailoringSim::get_triangle_count() const { return solver_->triangleCount(); }
int FailoringSim::get_frames() const { return solver_->framesSimulated(); }
real_t FailoringSim::get_kinetic_energy() const { return solver_->kineticEnergy(); }
real_t FailoringSim::get_max_seam_gap() const { return solver_->maxSeamGap(); }
real_t FailoringSim::get_min_body_clearance() const { return lastFrameBaked_ ? solver_->gpuClearance() : solver_->minBodyClearance(); }

// The collision scene as the GPU stepper takes it; colliders it does not implement make the frame stay on the CPU.
bool FailoringSim::gpuStepFrame() {
    if (!gpuStep_) return false;
    GpuStep::Scene sc;
    for (const auto& c : colliders_) {
        if (auto pl = std::dynamic_pointer_cast<fl::PlaneCollider>(c)) { sc.planes.push_back(pl->point()); sc.planes.push_back(pl->normal()); }
        else if (auto sp = std::dynamic_pointer_cast<fl::SphereCollider>(c)) {
            sc.spheres.insert(sc.spheres.end(), {sp->center().x, sp->center().y, sp->center().z, sp->radius()});
        } else sc.unsupported = "a collider type the GPU does not implement (capsule, cylinder or ellipsoid)";
    }
    if (body_.enabled && body_.grid && !body_.grid->empty()) {
        if (gpuBakeActive()) {
            sc.bake.verts = &body_.verts; sc.bake.tris = &body_.tris; sc.bake.h = body_.h; sc.bake.band = gpuBakeBand_; sc.bake.coarse = gpuBakeCoarse_ > 0 ? gpuBakeCoarse_ : std::max(1, static_cast<int>(std::lround(0.021 / body_.h)));
            sc.bake.stamp = body_.stamp; sc.bake.mesh = body_.mesh;
        } else {
            ensureCpuGrid();
            sc.grid = body_.grid;
        }
    }
    for (const BoxProp& bp : props_) {
        const BoxFrame& f = bp.box->frame;
        for (const fl::Vec3& v : {f.origin, f.axis[0], f.axis[1], f.axis[2], bp.box->half}) sc.boxes.insert(sc.boxes.end(), {v.x, v.y, v.z});
    }
    return gpuStep_->stepFrame(*solver_, sc);
}

Dictionary FailoringSim::get_solver_stats() const {
    Dictionary d;
    d["sleeping"] = solver_->sleeping();   // sleep rule (SolverParams::sleepStep)
    d["skipped_frames"] = static_cast<int64_t>(skippedFrames_);   // frames not simulated at all (ClothSolver::canSkipFrame)
    if (strainStats_) {   // diagnostics (set_param strain_stats 1): largest edge stretch, its vertex, edges over 3 %
        int at = -1, over = 0;
        const fl::Real mx = solver_->maxEdgeStrain(&at, 0.03, &over);
        d["max_edge_strain"] = static_cast<double>(mx);
        d["max_edge_strain_vertex"] = at;
        d["edges_over_3pct"] = over;
    }
    if (gpuStep_) {
        d["gpu_step_frames"] = static_cast<int64_t>(gpuStep_->frames());
        d["gpu_step_device"] = String(gpuStep_->deviceName().c_str());
        d["gpu_step_error"] = String(gpuStep_->error().c_str());
        d["gpu_step_cpu_reason"] = String(gpuStep_->reason().c_str());
        d["gpu_step_last_ms"] = gpuStep_->lastMs();
        d["gpu_step_avg_ms"] = gpuStep_->avgMs();   // mean of the last 64 frames
        d["gpu_step_min_ms"] = gpuStep_->minMs();
        d["gpu_step_last_gpu_ms"] = gpuStep_->lastGpuMs();
        d["gpu_step_last_upload_ms"] = gpuStep_->lastUploadMs();
        d["gpu_step_last_record_ms"] = gpuStep_->lastRecordMs();
        d["gpu_step_last_read_ms"] = gpuStep_->lastReadMs();
        d["gpu_step_cg_iterations"] = gpuStep_->lastCgIterations();
        d["gpu_step_ls_rejects"] = gpuStep_->lastLsRejects();
        d["gpu_step_dispatches"] = gpuStep_->dispatchesPerFrame();
        d["gpu_bake_last_ms"] = gpuStep_->lastBakeMs();   // wall time of the last gpu_body_eval (bake, probe, sync)
    }
    d["line_search_failures"] = solver_->lineSearchFailures();
    d["newton_iterations"] = static_cast<int64_t>(solver_->newtonIterations());
    d["substeps"] = static_cast<int64_t>(solver_->substepsDone());
    d["cg_iterations"] = solver_->lastCgIterations();
    if (gpu_) {
        d["gpu_ready"] = gpu_->active();
        d["gpu_device"] = String(gpu_->deviceName().c_str());
        d["gpu_error"] = String(gpu_->error().c_str());
        d["gpu_solves"] = static_cast<int64_t>(gpu_->solves());
        d["gpu_last_ms"] = gpu_->lastMs();
        d["gpu_verify_max_rel"] = gpu_->verifyMaxRel();
        d["gpu_verify_ref_rel"] = gpu_->verifyRefRel();
        d["gpu_verify_ratio"] = gpu_->verifyRatio();
        d["gpu_verify_it_diff"] = gpu_->verifyItDiff();
    }
    return d;
}

bool FailoringSim::add_material(const String& id, const Dictionary& props) {
    if (id.is_empty()) {
        UtilityFunctions::push_error("FailoringSim: add_material needs a non-empty id");
        return false;
    }
    fl::FabricMaterial m;
    const fl::FabricMaterial* old = material(id);
    if (old) m = *old;
    m.id = id.utf8().get_data();
    bool ok = true;
    auto num = [&](const char* key, double& field, double scale, bool positive) {
        const String k(key);
        if (!props.has(k)) return;
        const Variant v = props[k];
        if (v.get_type() != Variant::FLOAT && v.get_type() != Variant::INT) {
            UtilityFunctions::push_error("FailoringSim: add_material: '", k, "' must be a number");
            ok = false;
            return;
        }
        const double x = static_cast<double>(v) * scale;
        if (!std::isfinite(x) || (positive ? x <= 0 : x < 0)) {
            UtilityFunctions::push_error("FailoringSim: add_material: '", k, "' is out of range");
            ok = false;
            return;
        }
        field = x;
    };
    num("density_g_m2", m.density, 0.001, true);
    num("thickness_mm", m.thickness, 0.001, true);
    num("tensile_warp_N_m", m.tensileWarp, 1.0, true);
    num("tensile_weft_N_m", m.tensileWeft, 1.0, true);
    num("shear_N_m_rad", m.shear, 1.0, true);
    num("bending_warp_Nm", m.bendWarp, 1.0, true);
    num("bending_weft_Nm", m.bendWeft, 1.0, true);
    num("compression_ratio", m.compressionRatio, 1.0, false);
    num("friction_static", m.frictionStatic, 1.0, false);
    num("friction_kinetic", m.frictionKinetic, 1.0, false);
    num("damping", m.damping, 1.0, false);
    if (props.has(String("name"))) m.name = String(props[String("name")]).utf8().get_data();
    if (props.has(String("category"))) m.category = String(props[String("category")]).utf8().get_data();
    if (!ok) return false;
    if (old) {
        for (auto& e : materials_)
            if (e.id == m.id) e = m;
    } else {
        materials_.push_back(m);
    }
    return true;
}

void FailoringSim::_bind_methods() {
    ClassDB::bind_method(D_METHOD("load_materials", "path"), &FailoringSim::load_materials);
    ClassDB::bind_method(D_METHOD("get_material_ids"), &FailoringSim::get_material_ids);
    ClassDB::bind_method(D_METHOD("get_material", "id"), &FailoringSim::get_material);
    ClassDB::bind_method(D_METHOD("get_recommended_edge_length", "id"), &FailoringSim::get_recommended_edge_length);
    ClassDB::bind_method(D_METHOD("add_material", "id", "properties"), &FailoringSim::add_material);

    ClassDB::bind_method(D_METHOD("begin"), &FailoringSim::begin);
    ClassDB::bind_method(D_METHOD("add_rect_panel", "width", "height", "edge_length", "material_id", "origin", "ex", "ey", "grain_angle", "name"), &FailoringSim::add_rect_panel);
    ClassDB::bind_method(D_METHOD("add_polygon_panel", "outline", "edge_length", "material_id", "origin", "ex", "ey", "grain_angle", "name"), &FailoringSim::add_polygon_panel);
    ClassDB::bind_method(D_METHOD("add_polygon_panel_with_holes", "outline", "holes", "edge_length", "material_id", "origin", "ex", "ey", "grain_angle", "name"), &FailoringSim::add_polygon_panel_with_holes);
    ClassDB::bind_method(D_METHOD("add_seam", "panel_a", "edge_a", "panel_b", "edge_b", "reverse"), &FailoringSim::add_seam);
    ClassDB::bind_method(D_METHOD("pin_vertex", "vertex", "pinned"), &FailoringSim::pin_vertex);
    ClassDB::bind_method(D_METHOD("set_vertex_position", "vertex", "position"), &FailoringSim::set_vertex_position);
    ClassDB::bind_method(D_METHOD("pin_vertices", "vertices", "pinned"), &FailoringSim::pin_vertices);
    ClassDB::bind_method(D_METHOD("drive_vertices", "vertices", "targets", "dt"), &FailoringSim::drive_vertices);
    ClassDB::bind_method(D_METHOD("add_point_seam", "a", "b", "share"), &FailoringSim::add_point_seam);
    ClassDB::bind_method(D_METHOD("remove_point_seam", "a", "b"), &FailoringSim::remove_point_seam);
    ClassDB::bind_method(D_METHOD("set_panel_rest_2d", "panel", "uv"), &FailoringSim::set_panel_rest_2d);
    ClassDB::bind_method(D_METHOD("set_positions", "positions"), &FailoringSim::set_positions);
    ClassDB::bind_method(D_METHOD("get_first_vertex", "panel"), &FailoringSim::get_first_vertex);
    ClassDB::bind_method(D_METHOD("get_panel_vertex_count", "panel"), &FailoringSim::get_panel_vertex_count);
    ClassDB::bind_method(D_METHOD("get_first_triangle", "panel"), &FailoringSim::get_first_triangle);
    ClassDB::bind_method(D_METHOD("get_panel_triangle_count", "panel"), &FailoringSim::get_panel_triangle_count);
    ClassDB::bind_method(D_METHOD("get_panel_count"), &FailoringSim::get_panel_count);
    ClassDB::bind_method(D_METHOD("get_edge_chain", "panel", "edge"), &FailoringSim::get_edge_chain);
    ClassDB::bind_method(D_METHOD("get_panel_vertices_2d", "panel"), &FailoringSim::get_panel_vertices_2d);
    ClassDB::bind_method(D_METHOD("get_warnings"), &FailoringSim::get_warnings);

    ClassDB::bind_method(D_METHOD("clear_colliders"), &FailoringSim::clear_colliders);
    ClassDB::bind_method(D_METHOD("add_ellipsoid", "center", "radii"), &FailoringSim::add_ellipsoid);
    ClassDB::bind_method(D_METHOD("add_sphere", "center", "radius"), &FailoringSim::add_sphere);
    ClassDB::bind_method(D_METHOD("add_capsule", "a", "b", "radius"), &FailoringSim::add_capsule);
    ClassDB::bind_method(D_METHOD("add_cylinder", "center", "radius", "half_height"), &FailoringSim::add_cylinder);
    ClassDB::bind_method(D_METHOD("add_plane", "point", "normal"), &FailoringSim::add_plane);
    ClassDB::bind_method(D_METHOD("add_box_prop", "transform", "half_extents"), &FailoringSim::add_box_prop);
    ClassDB::bind_method(D_METHOD("set_box_prop", "index", "transform"), &FailoringSim::set_box_prop);
    ClassDB::bind_method(D_METHOD("clear_box_props"), &FailoringSim::clear_box_props);
    ClassDB::bind_method(D_METHOD("get_box_prop_count"), &FailoringSim::get_box_prop_count);
    ClassDB::bind_method(D_METHOD("set_skin", "bind", "bone_index", "weight"), &FailoringSim::set_skin);
    ClassDB::bind_method(D_METHOD("skin", "bone_mats"), &FailoringSim::skin);
    ClassDB::bind_method(D_METHOD("encode_half", "values"), &FailoringSim::encode_half);
    ClassDB::bind_method(D_METHOD("decode_half", "bytes", "offset", "count"), &FailoringSim::decode_half);

    ClassDB::bind_method(D_METHOD("set_body_mesh", "vertices", "triangles", "edge_length"), &FailoringSim::set_body_mesh, DEFVAL(0.0));
    ClassDB::bind_method(D_METHOD("set_body_positions", "vertices"), &FailoringSim::set_body_positions);
    ClassDB::bind_method(D_METHOD("prefetch_body_positions", "vertices"), &FailoringSim::prefetch_body_positions);
    ClassDB::bind_method(D_METHOD("set_body_motion", "displacement"), &FailoringSim::set_body_motion);
    ClassDB::bind_method(D_METHOD("set_body_enabled", "on"), &FailoringSim::set_body_enabled);
    ClassDB::bind_method(D_METHOD("clear_body"), &FailoringSim::clear_body);
    ClassDB::bind_method(D_METHOD("has_body"), &FailoringSim::has_body);
    ClassDB::bind_method(D_METHOD("get_body_stats"), &FailoringSim::get_body_stats);
    ClassDB::bind_method(D_METHOD("body_eval", "points"), &FailoringSim::body_eval);
    ClassDB::bind_method(D_METHOD("gpu_body_eval", "points", "force"), &FailoringSim::gpu_body_eval, DEFVAL(false));
    ClassDB::bind_method(D_METHOD("body_exact", "points"), &FailoringSim::body_exact);
    ClassDB::bind_static_method("FailoringSim", D_METHOD("skin_pose", "rest", "skin_idx", "skin_w", "bone_mats", "nb"), &FailoringSim::skin_pose);
    ClassDB::bind_static_method("FailoringSim", D_METHOD("body_min_y", "all", "part", "part_a", "part_b", "nb"), &FailoringSim::body_min_y);
    ClassDB::bind_static_method("FailoringSim", D_METHOD("body_shift_y", "all", "dy"), &FailoringSim::body_shift_y);

    ClassDB::bind_method(D_METHOD("setup_display"), &FailoringSim::setup_display);
    ClassDB::bind_method(D_METHOD("get_display_indices"), &FailoringSim::get_display_indices);
    ClassDB::bind_method(D_METHOD("get_display_normals", "positions"), &FailoringSim::get_display_normals);
    ClassDB::bind_method(D_METHOD("get_display_edges"), &FailoringSim::get_display_edges);
    ClassDB::bind_method(D_METHOD("get_display_border_edges"), &FailoringSim::get_display_border_edges);
    ClassDB::bind_method(D_METHOD("get_display_edge_distances"), &FailoringSim::get_display_edge_distances);
    ClassDB::bind_method(D_METHOD("get_display_positions", "margin"), &FailoringSim::get_display_positions, DEFVAL(0.0008));
    ClassDB::bind_static_method("FailoringSim", D_METHOD("compute_cloth_shading", "disp", "nrm", "idx", "rest_area", "body", "h", "use_ao"),
                                &FailoringSim::compute_cloth_shading);
    ClassDB::bind_static_method("FailoringSim",
                                D_METHOD("solidify_cloth_frame", "pos", "nrm", "col", "uv2", "thick_out", "thick_in", "border_edges"),
                                &FailoringSim::solidify_cloth_frame);

    ClassDB::bind_method(D_METHOD("set_param", "name", "value"), &FailoringSim::set_param);
    ClassDB::bind_method(D_METHOD("step", "frames"), &FailoringSim::step, DEFVAL(1));

    ClassDB::bind_method(D_METHOD("get_positions"), &FailoringSim::get_positions);
    ClassDB::bind_method(D_METHOD("get_velocities"), &FailoringSim::get_velocities);
    ClassDB::bind_method(D_METHOD("get_indices"), &FailoringSim::get_indices);
    ClassDB::bind_method(D_METHOD("get_vertex_count"), &FailoringSim::get_vertex_count);
    ClassDB::bind_method(D_METHOD("get_triangle_count"), &FailoringSim::get_triangle_count);
    ClassDB::bind_method(D_METHOD("get_frames"), &FailoringSim::get_frames);
    ClassDB::bind_method(D_METHOD("get_kinetic_energy"), &FailoringSim::get_kinetic_energy);
    ClassDB::bind_method(D_METHOD("get_max_seam_gap"), &FailoringSim::get_max_seam_gap);
    ClassDB::bind_method(D_METHOD("get_min_body_clearance"), &FailoringSim::get_min_body_clearance);
    ClassDB::bind_method(D_METHOD("get_solver_stats"), &FailoringSim::get_solver_stats);
}
