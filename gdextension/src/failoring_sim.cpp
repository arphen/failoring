#include "failoring_sim.h"

#include "failoring/parallel.hpp"
#include "gpu_cg.h"

#include <algorithm>
#include <cmath>
#include <thread>
#include <cstring>
#include <exception>
#include <unordered_map>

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
    panelEdges_.clear();
    sewnEdges_.clear();
    panelLayer_.clear();
    warnings_ = 0;
    panelUV_.clear();
    dispEdges_.clear();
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
        sewnEdges_.insert({a, ea});
        sewnEdges_.insert({b, eb});
        solver_->addSeam(a, ea, b, eb, reverse);
    } catch (const std::exception& e) {
        UtilityFunctions::push_error("FailoringSim: add_seam: ", String(e.what()), " (begin() starts a new simulation)");
        return false;
    }
    return true;
}

void FailoringSim::set_panel_layer(int panel, int layer) {
    if (!validPanel(panel, "set_panel_layer")) return;
    if (panelLayer_.size() <= static_cast<size_t>(panel)) panelLayer_.resize(static_cast<size_t>(panel) + 1, 0);
    panelLayer_[static_cast<size_t>(panel)] = std::max(0, layer);
}

void FailoringSim::pin_vertex(int v, bool pinned) {
    if (v < 0 || v >= solver_->vertexCount()) return;
    solver_->pinVertex(v, pinned);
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
    fl::SdfGridParams p;
    if (edge_length > 0) p.h = edge_length;
    std::vector<fl::Vec3> verts = toFlArray(vertices);
    auto grid = std::make_shared<fl::SdfGrid>();
    if (!grid->bake(verts, tris, p)) {
        body_.grid.reset();
        body_.enabled = false;
        rebuildColliders();
        UtilityFunctions::push_error("FailoringSim: set_body_mesh: the mesh could not be baked");
        return -1;
    }
    body_.grid = grid;
    body_.enabled = true;
    body_.verts = std::move(verts);
    body_.tris = std::move(tris);
    body_.h = p.h;
    rebuildColliders();
    return static_cast<real_t>(grid->stats().msTotal);
}

// Bakes the body grid of the given vertices (the same call on the main thread or on a background thread).
// cloth: its bounding box when the bake is asked for; the fine level covers that plus what the cloth can move in a frame.
static std::shared_ptr<fl::SdfGrid> bakeBody(const std::vector<fl::Vec3>& verts, const std::vector<std::array<int, 3>>& tris, fl::Real h,
                                             const std::pair<fl::Vec3, fl::Vec3>& cloth) {
    fl::SdfGridParams p;
    p.h = h;
    const int hc = static_cast<int>(std::thread::hardware_concurrency());
    p.threads = std::max(1, std::min(6, hc / 2));
    p.slabs = p.threads > 1 ? 6 : 1;  // the slabs' halos cost a fifth more work: only worth it on several cores
    if (cloth.first.x <= cloth.second.x) {
        const fl::Vec3 m(0.10, 0.10, 0.10);
        p.clip = true;
        p.clipLo = cloth.first - m;
        p.clipHi = cloth.second + m;
    }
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
    if (!grid) grid = bakeBody(next, body_.tris, body_.h, clothBox());
    if (!grid) {
        UtilityFunctions::push_error("FailoringSim: set_body_positions: the body could not be baked");
        return -1;
    }
    const std::vector<fl::Vec3> cloth = solver_->positions();
    std::vector<fl::Vec3> motion = surfaceMotion(body_.verts, next, cloth);
    if (!props_.empty()) bodyMotion_ = motion;  // kept for the props' step (propMotion); without props nothing changes
    solver_->setColliderMotion(std::move(motion));
    body_.verts = std::move(next);
    body_.grid = grid;
    rebuildColliders();
    return static_cast<real_t>(grid->stats().msTotal);
}

std::pair<fl::Vec3, fl::Vec3> FailoringSim::clothBox() const {
    fl::Vec3 lo(1e9, 1e9, 1e9), hi(-1e9, -1e9, -1e9);
    for (const fl::Vec3& p : solver_->positions()) {
        if (!std::isfinite(p.x + p.y + p.z)) return {fl::Vec3(1, 0, 0), fl::Vec3(-1, 0, 0)};  // no box: bake everything
        lo = fl::Vec3(std::min(lo.x, p.x), std::min(lo.y, p.y), std::min(lo.z, p.z));
        hi = fl::Vec3(std::max(hi.x, p.x), std::max(hi.y, p.y), std::max(hi.z, p.z));
    }
    return {lo, hi};
}

void FailoringSim::prefetch_body_positions(const PackedVector3Array& vertices) {
    if (!body_.grid || vertices.size() != static_cast<int64_t>(body_.verts.size())) return;
    auto pend = std::make_unique<PendingBake>();
    pend->verts = toFlArray(vertices);
    // the thread owns its copies of the vertices and triangles; the solver is not touched
    pend->grid = std::async(std::launch::async, [v = pend->verts, t = body_.tris, h = body_.h, box = clothBox()]() { return bakeBody(v, t, h, box); });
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

PackedFloat32Array FailoringSim::body_eval(const PackedVector3Array& points) const {
    PackedFloat32Array out;
    out.resize(points.size() * 4);
    float* o = out.ptrw();
    const Vector3* p = points.ptr();
    const bool on = body_.grid != nullptr;  // like the browser's fl_body_eval: evaluates whenever a grid exists, enabled or not
    const fl::GridCollider c(on ? body_.grid : nullptr);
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

// Each level splits every display triangle into four at its edge midpoints. Level 1's midpoints are of cloth vertices,
// level 2's of level-1 display vertices; a midpoint is always numbered after both of its ends, so positions, colours and
// UVs can be filled in order (out[n + e] from out[a] and out[b]). Two levels make a 5 cm cloth triangle 16 display
// triangles of 1.25 cm: the chord of a flat 5 cm triangle across a 3.5 cm shin is ~9 mm deep (skin shows through it),
// of a 1.25 cm one ~0.6 mm, and get_display_positions pushes every display vertex out of the body.
void FailoringSim::setup_display() {
    const auto& tris = solver_->triangles();
    const int64_t n = solver_->vertexCount();
    dispEdges_.clear();
    dispTris_.clear();
    std::unordered_map<int64_t, int> edgeOf;
    auto mid = [&](int a, int b) {  // the midpoint vertex n + e of the edge (a, b)
        const int64_t k = a < b ? (int64_t(a) << 32) | b : (int64_t(b) << 32) | a;
        auto it = edgeOf.find(k);
        if (it != edgeOf.end()) return static_cast<int>(n) + it->second;
        const int e = static_cast<int>(dispEdges_.size() / 2);
        edgeOf.emplace(k, e);
        dispEdges_.push_back(a);
        dispEdges_.push_back(b);
        return static_cast<int>(n) + e;
    };
    std::vector<int> cur;
    cur.reserve(tris.size() * 3);
    for (const auto& t : tris) cur.insert(cur.end(), {t[0], t[1], t[2]});
    const int levels = std::max(1, std::min(dispLevels_, 3));
    dispLevelTris_.clear();
    dispLevelEdges_.assign(1, 0);
    for (int lv = 0; lv < levels; ++lv) {
        dispLevelTris_.push_back(cur);
        std::vector<int> next;
        next.reserve(cur.size() * 4);
        for (size_t i = 0; i + 2 < cur.size(); i += 3) {
            const int a = cur[i], b = cur[i + 1], c = cur[i + 2];
            const int ab = mid(a, b), bc = mid(b, c), ca = mid(c, a);
            next.insert(next.end(), {a, ab, ca, ab, b, bc, ca, bc, c, ab, bc, ca});
        }
        cur.swap(next);
        dispLevelEdges_.push_back(static_cast<int>(dispEdges_.size() / 2));
    }
    dispTris_.swap(cur);
    dispVertexCount_ = static_cast<int>(n);
    setupEdgeData();
}

// Where the hems and seams run, per display vertex, in the flat pattern: the shader draws the turned hem with its
// stitching and the seam line from this, and the normals of the two sides of a seam are blended with it.
void FailoringSim::setupEdgeData() {
    const size_t n = static_cast<size_t>(solver_->vertexCount()), ne = dispEdges_.size() / 2, nd = n + ne;
    const std::vector<fl::Vec2>& uv = solver_->restUV();
    std::vector<fl::Vec2> U(nd);
    std::vector<int> panel(nd, 0);
    for (int p = 0; p < solver_->panelCount(); ++p)
        for (int k = 0; k < solver_->vertexCountOfPanel(p); ++k) panel[static_cast<size_t>(solver_->firstVertex(p) + k)] = p;
    for (size_t i = 0; i < n; ++i) U[i] = uv[i];
    for (size_t e = 0; e < ne; ++e) {
        U[n + e] = (U[dispEdges_[2 * e]] + U[dispEdges_[2 * e + 1]]) * 0.5;
        panel[n + e] = panel[dispEdges_[2 * e]];
    }
    // boundary edges of the cloth mesh; an outline edge is a seam when add_seam was given it, else a hem
    std::unordered_map<int64_t, int> cnt;
    auto key = [](int a, int b) { return a < b ? (int64_t(a) << 32) | b : (int64_t(b) << 32) | a; };
    for (const auto& t : solver_->triangles())
        for (int k = 0; k < 3; ++k) ++cnt[key(t[k], t[(k + 1) % 3])];
    struct Seg { fl::Vec2 a, b; double s0; };
    std::vector<std::vector<Seg>> hem(static_cast<size_t>(solver_->panelCount())), seam(hem.size());
    for (int p = 0; p < solver_->panelCount(); ++p) {
        double sH = 0, sS = 0;  // running lengths along the outline, so that stitches carry on from edge to edge
        for (int e = 0;; ++e) {
            if (e >= (p < static_cast<int>(panelEdges_.size()) ? panelEdges_[static_cast<size_t>(p)] : 0)) break;
            const std::vector<int>& ch = solver_->edgeChain(p, e);
            for (size_t k = 0; k + 1 < ch.size(); ++k) {
                const int a = ch[k], b = ch[k + 1];
                auto it = cnt.find(key(a, b));
                if (it == cnt.end() || it->second != 1) continue;
                const double len = fl::length(uv[b] - uv[a]);
                if (sewnEdges_.count({p, e})) { seam[static_cast<size_t>(p)].push_back({uv[a], uv[b], sS}); sS += len; }
                else { hem[static_cast<size_t>(p)].push_back({uv[a], uv[b], sH}); sH += len; }
            }
        }
    }
    auto nearest = [](const std::vector<Seg>& segs, const fl::Vec2& q, float& d, float& s) {
        double best = 1e30;
        d = 1.0f; s = 0.0f;  // no such edge: a metre away
        for (const Seg& g : segs) {
            const fl::Vec2 ab = g.b - g.a;
            const double l2 = fl::dot(ab, ab);
            const double t = l2 > 0 ? std::min(1.0, std::max(0.0, fl::dot(q - g.a, ab) / l2)) : 0;
            const fl::Vec2 c = g.a + ab * t - q;
            const double dd = fl::dot(c, c);
            if (dd < best) { best = dd; s = static_cast<float>(g.s0 + t * std::sqrt(l2)); }
        }
        if (best < 1e29) d = static_cast<float>(std::min(1.0, std::sqrt(best)));
    };
    dispEdgeData_.assign(4 * nd, 0.0f);
    dispOnSeam_.clear();
    for (size_t i = 0; i < nd; ++i) {
        float* o = &dispEdgeData_[4 * i];
        nearest(hem[static_cast<size_t>(panel[i])], U[i], o[0], o[1]);
        nearest(seam[static_cast<size_t>(panel[i])], U[i], o[2], o[3]);
        if (o[2] < 1e-5f) dispOnSeam_.push_back(static_cast<int>(i));
    }
    dispPanel_ = std::move(panel);
}

PackedFloat32Array FailoringSim::get_display_edge_data() const {
    PackedFloat32Array out;
    if (!displayCurrent("get_display_edge_data")) return out;
    out.resize(static_cast<int64_t>(dispEdgeData_.size()));
    std::copy(dispEdgeData_.begin(), dispEdgeData_.end(), out.ptrw());
    return out;
}

namespace {
// Unit normals of a triangle list, each face weighted by its angle at the vertex.
void angleNormals(const std::vector<int>& tris, const std::vector<fl::Vec3>& P, size_t n, std::vector<fl::Vec3>& N) {
    N.assign(n, fl::Vec3());
    for (size_t t = 0; t + 2 < tris.size(); t += 3) {
        const int v[3] = {tris[t], tris[t + 1], tris[t + 2]};
        const fl::Vec3 fn = fl::cross(P[v[1]] - P[v[0]], P[v[2]] - P[v[0]]);
        const fl::Real len = fl::length(fn);
        if (len <= 1e-12) continue;
        const fl::Vec3 u = fn / len;
        for (int k = 0; k < 3; ++k) {
            const fl::Vec3 a = P[v[(k + 1) % 3]] - P[v[k]], b = P[v[(k + 2) % 3]] - P[v[k]];
            N[v[k]] += u * std::atan2(len, fl::dot(a, b));
        }
    }
    for (fl::Vec3& q : N) q = fl::normalized(q);
}
}  // namespace

// The two sides of a seam share their normals: without this every seam shows as a hard line of shading.
// `idx`: display vertices on seams (present in P/N), blended with those of other panels within `r`.
void FailoringSim::weldNormals(const std::vector<fl::Vec3>& P, std::vector<fl::Vec3>& N, fl::Real r) const {
    if (dispOnSeam_.empty()) return;
    const fl::Real inv = 1 / r;
    std::unordered_map<int64_t, std::vector<int>> cell;
    auto id = [&](const fl::Vec3& p, int dx, int dy, int dz) {
        const int64_t x = static_cast<int64_t>(std::floor(p.x * inv)) + dx, y = static_cast<int64_t>(std::floor(p.y * inv)) + dy, z = static_cast<int64_t>(std::floor(p.z * inv)) + dz;
        return (x & 0x1fffff) | ((y & 0x1fffff) << 21) | ((z & 0x1fffff) << 42);
    };
    for (int i : dispOnSeam_) if (static_cast<size_t>(i) < N.size() && std::isfinite(P[i].x + P[i].y + P[i].z)) cell[id(P[i], 0, 0, 0)].push_back(i);
    std::vector<fl::Vec3> add(dispOnSeam_.size());
    for (size_t k = 0; k < dispOnSeam_.size(); ++k) {
        const int i = dispOnSeam_[k];
        if (static_cast<size_t>(i) >= N.size() || !std::isfinite(P[i].x + P[i].y + P[i].z)) continue;
        fl::Vec3 s;
        fl::Real w = 0;
        for (int dx = -1; dx <= 1; ++dx)
            for (int dy = -1; dy <= 1; ++dy)
                for (int dz = -1; dz <= 1; ++dz) {
                    auto it = cell.find(id(P[i], dx, dy, dz));
                    if (it == cell.end()) continue;
                    for (int j : it->second) {
                        if (dispPanel_[j] == dispPanel_[i]) continue;
                        const fl::Real d = fl::length(P[j] - P[i]);
                        if (d >= r || fl::dot(N[j], N[i]) < -0.2) continue;  // facing away: a folded edge, not a seam
                        const fl::Real q = (1 - d * inv) * (1 - d * inv);
                        s += N[j] * q;
                        w += q;
                    }
                }
        if (w > 0) add[k] = s / w;
    }
    for (size_t k = 0; k < dispOnSeam_.size(); ++k) {
        const int i = dispOnSeam_[k];
        if (static_cast<size_t>(i) < N.size() && fl::length2(add[k]) > 0) N[i] = fl::normalized(N[i] + add[k]);
    }
}

PackedInt32Array FailoringSim::get_display_edges() const {
    PackedInt32Array out;
    if (!displayCurrent("get_display_edges")) return out;
    out.resize(static_cast<int64_t>(dispEdges_.size()));
    int32_t* o = out.ptrw();
    for (size_t i = 0; i < dispEdges_.size(); ++i) o[i] = dispEdges_[i];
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
    // seams are soft: the two sides sit a few mm apart while walking, and skin shows through the crack. Shown closed.
    if (dispLevels_ >= 2) {
        if (dispSmooth_) {
            // both sides meet in the middle
            std::vector<fl::Vec3> to(n);
            std::vector<fl::Real> w(n, 0);
            for (const auto& s : solver_->seamLinks()) { to[s.a] += x[s.b0] * (1 - s.t) + x[s.b1] * s.t; w[s.a] += 1; }
            for (size_t i = 0; i < n; ++i) if (w[i] > 0) P[i] = (x[i] + to[i] / w[i]) * 0.5;
            // then each side runs on a little past the seam line, under or over the other (a seam allowance): the two sides
            // have different vertices along the line, and between them a hairline would stay open
            std::vector<fl::Vec3> away(n);
            std::vector<fl::Vec3> nrm;
            angleNormals(dispLevelTris_[0], P, n, nrm);
            for (size_t t = 0; t + 2 < dispLevelTris_[0].size(); t += 3) {
                const int v[3] = {dispLevelTris_[0][t], dispLevelTris_[0][t + 1], dispLevelTris_[0][t + 2]};
                const fl::Vec3 c = (P[v[0]] + P[v[1]] + P[v[2]]) / 3.0;
                for (int k : v) if (w[k] > 0) away[k] += P[k] - c;
            }
            for (size_t i = 0; i < n; ++i) {
                if (w[i] <= 0) continue;
                const fl::Vec3 a = fl::normalized(away[i] - nrm[i] * fl::dot(away[i], nrm[i]));
                P[i] += a * 0.0025;
            }
        } else
            for (const auto& s : solver_->seamLinks()) P[s.a] = x[s.b0] * (1 - s.t) + x[s.b1] * s.t;
    }
    if (active_)
        for (size_t i = 0; i < n; ++i) phi[i] = active_->eval(P[i], N[i]);
    if (active_ && dispLevels_ >= 2)
        for (size_t i = 0; i < n; ++i)   // cloth vertices closer than the margin are shown at the margin
            for (int it = 0; it < 4 && phi[i] < fl::Real(margin) - 1e-5; ++it) {
                P[i] += N[i] * (fl::Real(margin) - phi[i]);
                phi[i] = active_->eval(P[i], N[i]);
            }
    // Curved midpoints (display_smooth): the cloth between two solver vertices is not a chord, it bends the way the normals
    // at its ends say (the edge of a cubic "PN triangle", Vlachos et al. 2001). The normals come from the mesh of the level
    // before, so folds are round and the outline of a sleeve is a curve instead of a polygon.
    std::vector<fl::Vec3> S;
    size_t lv = 0;
    for (size_t e = 0; e < ne; ++e) {
        const int i = dispEdges_[2 * e], j = dispEdges_[2 * e + 1];
        if (dispSmooth_ && lv + 1 < dispLevelEdges_.size() && e == static_cast<size_t>(dispLevelEdges_[lv])) {
            angleNormals(dispLevelTris_[lv], P, n + e, S);
            weldNormals(P, S, 0.012);
            ++lv;
        }
        fl::Vec3& m = P[n + e];
        m = (P[i] + P[j]) * 0.5;
        if (dispSmooth_) {
            const fl::Vec3 d = P[j] - P[i];
            fl::Vec3 bulge = (S[j] * fl::dot(d, S[j]) - S[i] * fl::dot(d, S[i])) * 0.125;
            const fl::Real b = fl::length(bulge), cap = 0.12 * fl::length(d);  // crumpled cloth: normals there say little
            if (b > cap) bulge *= cap / b;
            m += bulge;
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
        fl::Real pm = active_->eval(m, nm);
        // the body's distance field is exact only within 6 mm of the skin (SdfGrid band); deeper (a chord 2 cm into a
        // swinging arm) one step lands short, so step again from where it landed
        for (int it = 0; it < 4 && pm < target - 1e-5; ++it) {
            m += nm * (target - pm);
            pm = active_->eval(m, nm);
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
                low = std::min(low, active_->eval(q, nq));
            }
            const fl::Real need = std::min(fl::Real(0.004), margin - low);
            for (int v : {a, b, c})
                if (need > lift[v]) lift[v] = need;
        }
    // outer garments are drawn a little further out (3 mm a layer): the solver keeps the layers apart at its vertices only,
    // and between them the flat triangles of the inner one show through the outer
    if (active_ && !panelLayer_.empty())
        for (size_t i = 0; i < nd; ++i) {
            const int p = dispPanel_[i];
            const int layer = p < static_cast<int>(panelLayer_.size()) ? panelLayer_[static_cast<size_t>(p)] : 0;
            if (layer <= 0) continue;
            if (phi[i] > 1e29) phi[i] = active_->eval(P[i], N[i]);
            if (phi[i] < 0.10) lift[i] += 0.003 * layer;
        }
    PackedVector3Array out;
    out.resize(static_cast<int64_t>(nd));
    Vector3* o = out.ptrw();
    for (size_t i = 0; i < nd; ++i) o[i] = toGd(P[i] + N[i] * lift[i]);
    return out;
}

// The cloth's stretch in the plane of the pattern, for the shader's fine creases: Green strain per cloth triangle in
// pattern (u, v), averaged at the vertices by area.
PackedFloat32Array FailoringSim::get_display_strain() const {
    PackedFloat32Array out;
    if (!displayCurrent("get_display_strain")) return out;
    const auto& x = solver_->positions();
    const auto& tris = solver_->triangles();
    const size_t n = x.size(), ne = dispEdges_.size() / 2;
    std::vector<fl::Vec2> uv(n);
    for (int p = 0; p < solver_->panelCount() && p < static_cast<int>(panelUV_.size()); ++p)
        for (size_t k = 0; k < panelUV_[static_cast<size_t>(p)].size(); ++k) uv[static_cast<size_t>(solver_->firstVertex(p)) + k] = panelUV_[static_cast<size_t>(p)][k];
    out.resize(static_cast<int64_t>(4 * (n + ne)));
    float* o = out.ptrw();
    std::fill(o, o + 4 * (n + ne), 0.0f);
    for (const auto& t : tris) {
        const fl::Vec2 a = uv[t[1]] - uv[t[0]], b = uv[t[2]] - uv[t[0]];
        const double det = fl::cross(a, b), area = 0.5 * std::fabs(det);
        if (area < 1e-12) continue;
        const fl::Vec3 d1 = x[t[1]] - x[t[0]], d2 = x[t[2]] - x[t[0]];
        const fl::Vec3 wu = (d1 * b.y - d2 * a.y) / det, wv = (d2 * a.x - d1 * b.x) / det;
        const double e[3] = {0.5 * (fl::dot(wu, wu) - 1), 0.5 * (fl::dot(wv, wv) - 1), 0.5 * fl::dot(wu, wv)};
        for (int v : t) {
            for (int k = 0; k < 3; ++k) o[4 * v + k] += static_cast<float>(e[k] * area);
            o[4 * v + 3] += static_cast<float>(area);
        }
    }
    for (size_t i = 0; i < n; ++i) {
        const float w = o[4 * i + 3] > 0 ? 1.0f / o[4 * i + 3] : 0.0f;
        for (int k = 0; k < 3; ++k) o[4 * i + k] = std::max(-0.5f, std::min(0.5f, o[4 * i + k] * w));
        o[4 * i + 3] = 0;
    }
    for (size_t e = 0; e < ne; ++e)
        for (int k = 0; k < 3; ++k) o[4 * (n + e) + k] = 0.5f * (o[4 * dispEdges_[2 * e] + k] + o[4 * dispEdges_[2 * e + 1] + k]);
    return out;
}

PackedVector3Array FailoringSim::get_display_normals(const PackedVector3Array& positions) const {
    PackedVector3Array out;
    if (!displayCurrent("get_display_normals")) return out;
    const int64_t nd = static_cast<int64_t>(dispVertexCount_) + static_cast<int64_t>(dispEdges_.size() / 2);
    if (positions.size() != nd) return out;  // not the display mesh of this sim: the caller computes them another way
    const Vector3* p = positions.ptr();
    // Smooth normals, each face weighted by the angle it subtends at the vertex, so long thin triangles do not pull the
    // shading; across a seam the two sides share theirs.
    std::vector<fl::Vec3> P(static_cast<size_t>(nd)), N;
    for (size_t i = 0; i < P.size(); ++i) P[i] = toFl(p[i]);
    angleNormals(dispTris_, P, P.size(), N);
    if (dispSmooth_) weldNormals(P, N, 0.006);
    out.resize(nd);
    Vector3* o = out.ptrw();
    for (size_t i = 0; i < N.size(); ++i) o[i] = toGd(N[i]);
    return out;
}

void FailoringSim::set_param(const String& name, real_t v) {
    fl::SolverParams& p = solver_->params();
    if (name == "substeps") p.substeps = static_cast<int>(v);
    else if (name == "newton_iterations") p.newtonIterations = static_cast<int>(v);
    else if (name == "dt") p.dt = v;
    else if (name == "display_levels") dispLevels_ = std::max(1, std::min(3, static_cast<int>(v)));  // before setup_display()
    else if (name == "seam_stiffness") p.seamStiffness = v;
    else if (name == "seam_ramp_frames") p.seamRampFrames = static_cast<int>(v);
    else if (name == "seam_close_frames") p.seamCloseFrames = static_cast<int>(v);  // seams shorten to nothing over this many frames
    else if (name == "self_collision") p.selfCollision = v != 0;
    else if (name == "body_friction_mode") p.bodyFrictionMode = static_cast<int>(v);      // 0 after the solve, 2 inside it
    else if (name == "friction_slip_velocity") p.frictionSlipVelocity = v;              // m/s, mode 2 smoothing
    else if (name == "contact_offset") p.contactOffset = v;
    else if (name == "contact_band") p.contactBand = v;
    else if (name == "tension_stiffness") p.tensionStiffness = v != 0;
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
    else if (name == "gpu_verify") { if (gpu_) gpu_->setVerify(v != 0); }  // after "gpu": check every solve on the CPU
    // fast solve (docs/GPU_SOLVER_NOTES.md): linear_solver 0 = Cholesky, 1 = conjugate gradient
    else if (name == "linear_solver") p.linearSolver = v >= 1 ? fl::LinearSolver::ConjugateGradient : fl::LinearSolver::Cholesky;
    else if (name == "cg_block_jacobi") p.cgBlockJacobi = v != 0;
    else if (name == "cg_max_iterations") p.cgMaxIterations = static_cast<int>(v);
    else if (name == "strain_limit") p.strainLimit = v;
    else if (name == "newton_tolerance") p.newtonTolerance = v;
    else if (name == "display_smooth") dispSmooth_ = v != 0;  // curved display surface and shared seam normals
    else if (name == "single_precision") p.singlePrecision = v != 0;
    // air resistance (cloth_air.cpp): drag coefficient (0 = no air), wind in m/s
    else if (name == "air_drag") p.airDrag = v;
    else if (name == "wind_x") p.wind.x = v;
    else if (name == "wind_y") p.wind.y = v;
    else if (name == "wind_z") p.wind.z = v;
    else if (name == "edge_contact") p.edgeContact = v;       // N/m, body contact at edge middles (0 = vertices only)
    else if (name == "self_friction") p.selfFriction = v;     // cloth on cloth, times the fabric's own friction coefficient
    else if (name == "self_thickness") p.selfThickness = v;   // m
    else if (name == "threads") fl::ThreadPool::get().setThreads(static_cast<int>(v));  // 0 = automatic
    else UtilityFunctions::push_warning("FailoringSim: unknown parameter ", name);
}

void FailoringSim::step(int frames) {
    try {
        for (int i = 0; i < frames; ++i) {
            // moved props: their motion (and the body's, elsewhere) for this frame. Without props this branch is not taken.
            if (propsMoved_) solver_->setColliderMotion(propMotion());
            solver_->step();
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

PackedInt32Array FailoringSim::get_indices() const {
    PackedInt32Array out;
    const auto& t = solver_->triangles();
    out.resize(static_cast<int64_t>(t.size()) * 3);
    int32_t* o = out.ptrw();
    for (size_t i = 0; i < t.size(); ++i)
        for (int k = 0; k < 3; ++k) o[3 * i + k] = t[i][k];
    return out;
}

int FailoringSim::get_self_intersections() { return solver_->selfIntersections(); }

int FailoringSim::get_vertex_count() const { return solver_->vertexCount(); }
int FailoringSim::get_triangle_count() const { return solver_->triangleCount(); }
int FailoringSim::get_frames() const { return solver_->framesSimulated(); }
real_t FailoringSim::get_kinetic_energy() const { return solver_->kineticEnergy(); }
real_t FailoringSim::get_max_seam_gap() const { return solver_->maxSeamGap(); }
real_t FailoringSim::get_min_body_clearance() const { return solver_->minBodyClearance(); }

Dictionary FailoringSim::get_solver_stats() const {
    Dictionary d;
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

    ClassDB::bind_method(D_METHOD("setup_display"), &FailoringSim::setup_display);
    ClassDB::bind_method(D_METHOD("get_display_indices"), &FailoringSim::get_display_indices);
    ClassDB::bind_method(D_METHOD("get_display_normals", "positions"), &FailoringSim::get_display_normals);
    ClassDB::bind_method(D_METHOD("get_display_edges"), &FailoringSim::get_display_edges);
    ClassDB::bind_method(D_METHOD("set_panel_layer", "panel", "layer"), &FailoringSim::set_panel_layer);
    ClassDB::bind_method(D_METHOD("get_display_strain"), &FailoringSim::get_display_strain);
    ClassDB::bind_method(D_METHOD("get_display_edge_data"), &FailoringSim::get_display_edge_data);
    ClassDB::bind_method(D_METHOD("get_display_positions", "margin"), &FailoringSim::get_display_positions, DEFVAL(0.0008));

    ClassDB::bind_method(D_METHOD("set_param", "name", "value"), &FailoringSim::set_param);
    ClassDB::bind_method(D_METHOD("step", "frames"), &FailoringSim::step, DEFVAL(1));

    ClassDB::bind_method(D_METHOD("get_positions"), &FailoringSim::get_positions);
    ClassDB::bind_method(D_METHOD("get_indices"), &FailoringSim::get_indices);
    ClassDB::bind_method(D_METHOD("get_vertex_count"), &FailoringSim::get_vertex_count);
    ClassDB::bind_method(D_METHOD("get_triangle_count"), &FailoringSim::get_triangle_count);
    ClassDB::bind_method(D_METHOD("get_frames"), &FailoringSim::get_frames);
    ClassDB::bind_method(D_METHOD("get_kinetic_energy"), &FailoringSim::get_kinetic_energy);
    ClassDB::bind_method(D_METHOD("get_max_seam_gap"), &FailoringSim::get_max_seam_gap);
    ClassDB::bind_method(D_METHOD("get_min_body_clearance"), &FailoringSim::get_min_body_clearance);
    ClassDB::bind_method(D_METHOD("get_self_intersections"), &FailoringSim::get_self_intersections);
    ClassDB::bind_method(D_METHOD("get_solver_stats"), &FailoringSim::get_solver_stats);
}
