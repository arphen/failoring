#include "gpu_step.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <cstdio>
#include <regex>
#include <set>

#include <godot_cpp/classes/rd_shader_source.hpp>
#include <godot_cpp/classes/rd_shader_spirv.hpp>
#include <godot_cpp/classes/rd_uniform.hpp>
#include <godot_cpp/classes/rendering_device.hpp>
#include <godot_cpp/classes/rendering_server.hpp>
#include <godot_cpp/core/memory.hpp>
#include <godot_cpp/variant/typed_array.hpp>

using namespace godot;

namespace {

// ---------------------------------------------------------------------------------------------------------------------
// Buffers. Every kernel declares exactly the buffers its source mentions (found by scanning the source for these names),
// so names in kernels are upper case and nothing else in a kernel is. Types: f float, i int.
const std::vector<std::pair<const char*, char>> kBuffers = {
    // state: substep start position, displacement within the substep, velocity, predicted displacement, its backup, the
    // CG solution
    {"XP", 'f'}, {"U", 'f'}, {"V", 'f'}, {"UT", 'f'}, {"UB", 'f'}, {"DX", 'f'},
    // the displacement as the solve left it (before the body push-out and self collision), for the contact velocity filter
    {"USOL", 'f'},
    // per vertex constants
    {"W", 'f'}, {"M", 'f'}, {"DAMP", 'f'}, {"MUK", 'f'}, {"RAD", 'f'}, {"KNIT", 'f'},
    // contact: normal, offset distance, normal force of the hold; friction: mu*lambda, lagged normal, on flag, body motion
    {"CN", 'f'}, {"CPHI", 'f'}, {"RF", 'f'}, {"FLAM", 'f'}, {"FN", 'f'}, {"FON", 'i'}, {"MOT", 'f'},
    // elements
    {"TRI", 'i'}, {"TPAR", 'f'}, {"BND", 'i'}, {"BALPHA", 'f'}, {"SEAM", 'i'}, {"SPAR", 'f'},
    // assembly scratch and gather lists
    {"HS", 'f'}, {"GS", 'f'}, {"BLKS", 'i'}, {"BLKI", 'i'}, {"GST", 'i'}, {"GIT", 'i'},
    // the system
    {"ROW", 'i'}, {"COLI", 'i'}, {"DIAG", 'i'}, {"K", 'f'}, {"RHS", 'f'}, {"FILT", 'f'},
    // CG
    {"PINV", 'f'}, {"R", 'f'}, {"Z", 'f'}, {"P", 'f'}, {"AP", 'f'},
    // reductions, scalars, flags, parameters
    {"PART", 'f'}, {"SC", 'f'}, {"FL", 'i'}, {"PF", 'f'}, {"PQ", 'i'},
    // colliders: primitives, the distance grid
    {"CL", 'f'}, {"BRICK", 'i'}, {"FINE", 'f'}, {"COARSE", 'f'},
    // strain limiting
    {"EA", 'i'}, {"EB", 'i'}, {"EL0", 'f'}, {"COLS", 'i'},
    // self collision: triangles per hash cell (count, start, fill cursor, items), correction accumulators (fixed point,
    // 4 ints per vertex), excluded (vertex, triangle) pairs
    {"HCNT", 'i'}, {"HST", 'i'}, {"HCUR", 'i'}, {"HITEM", 'i'}, {"ACC", 'i'}, {"NCS", 'i'}, {"NCT", 'i'},
    // the body bake (gpu_bake_kernels.inc): vertices, indices, triangle records, buried flags, bucket heads / next / entry triangle /
    // counter, row counts and crossings, fine and coarse squared-distance bits, coarse carried triangle, jumping twins, probe points / results
    {"BKV", 'f'}, {"BKT", 'i'}, {"BKG", 'f'}, {"BKI", 'i'}, {"BKF", 'f'}, {"BKBUR", 'i'}, {"BKH", 'i'}, {"BKN", 'i'}, {"BKE", 'i'}, {"BKC", 'i'},
    {"BKRC", 'i'}, {"BKRX", 'f'}, {"BKD", 'i'}, {"BKCD", 'i'}, {"BKCT", 'i'}, {"BKCD2", 'i'}, {"BKCT2", 'i'}, {"BKP", 'f'}, {"BKO", 'f'},
    // strain-rate damping substep-start constraints (C0 = [3*nTri tri | nBend bend | 3*nSeam seam]),
    // adaptive contactAL state (AL = [2*i: lambda, 2*i+1: rho]), and two-level AMG hierarchy
    {"C0", 'f'}, {"AL", 'f'}, {"VSTF", 'f'},
    {"AMGP", 'i'}, {"AMGPW", 'f'}, {"AMGRS", 'i'}, {"AMGRF", 'i'}, {"AMGRW", 'f'},
    {"AMGCROW", 'i'}, {"AMGCCOL", 'i'}, {"AMGCDIAG", 'i'},
    {"AMGCBS", 'i'}, {"AMGCBF", 'i'}, {"AMGCBR", 'i'}, {"AMGCBC", 'i'}, {"AMGCBW", 'f'},
    {"AMGK", 'f'}, {"AMGPINV", 'f'}, {"AMGR", 'f'}, {"AMGE", 'f'},
    {"AMGCR", 'f'}, {"AMGCZ", 'f'}, {"AMGCP", 'f'}, {"AMGCAP", 'f'}, {"AMGT", 'f'},
};

// PF (float parameters) and PQ (int parameters), SC (float scalars), FL (int flags): indices as used in the kernels
//   PF: 0 h, 1 1/h^2, 2-4 gravity, 5 seam ramp scale, 6 contact band, 7 friction eps (slip per substep), 8 1/substeps,
//       9 1 + strain limit, 10 CG tolerance, 11 line search tolerance (relative), 12-14 grid fine origin, 15 fine h,
//       16 1/fine h, 17-19 coarse origin, 20 coarse h, 21 1/coarse h
//   PQ: 0 N, 1 triangles, 2 hinges, 3 seam links, 4 nnz, 5 tension term, 6 has grid, 7-9 bricks per axis, 10-12 coarse
//       samples per axis, 13 planes, 14 spheres, 15 boxes, 16 has body motion, 17 friction (mode 2), 18 push-out after
//       the solve, 19 any collider, 20 PART region stride, 21 self collision, 22 hash table size, 23 hash item capacity
//   PF (cont.): 22 1/hash cell, 23 self contact thickness, 24 point seam scale, 25 self friction mu, 27 CG tolerance of later Newton iterations, 28 asleep (1) or sewing without momentum (2),
//       29 sleep grip (friction capacity multiplier while asleep)
//   PQ (cont.): 24 contact velocity filter, 25 the grid is dense (baked on the GPU: the brick table is the identity)
//   SC: 1 |b|
//   FL: 0 CG done, 1 line search accepted, 2 CG iterations (frame), 3 failed line searches (frame)

const char* kPrelude = R"GLSL(
#version 450
#extension GL_KHR_shader_subgroup_basic : enable
#extension GL_KHR_shader_subgroup_arithmetic : enable
layout(local_size_x = WG) in;
layout(push_constant, std430) uniform Pc { ivec4 pc; };
#define LD3(A, i) vec3(A[3 * (i)], A[3 * (i) + 1], A[3 * (i) + 2])
#define ST3(A, i, v) { vec3 t_ = (v); A[3 * (i)] = t_.x; A[3 * (i) + 1] = t_.y; A[3 * (i) + 2] = t_.z; }
#define LDM(A, k) transpose(mat3(A[9 * (k)], A[9 * (k) + 1], A[9 * (k) + 2], A[9 * (k) + 3], A[9 * (k) + 4], A[9 * (k) + 5], A[9 * (k) + 6], A[9 * (k) + 7], A[9 * (k) + 8]))
#define STM(A, k, m) { mat3 m_ = transpose(m); A[9 * (k)] = m_[0][0]; A[9 * (k) + 1] = m_[0][1]; A[9 * (k) + 2] = m_[0][2]; A[9 * (k) + 3] = m_[1][0]; A[9 * (k) + 4] = m_[1][1]; A[9 * (k) + 5] = m_[1][2]; A[9 * (k) + 6] = m_[2][0]; A[9 * (k) + 7] = m_[2][1]; A[9 * (k) + 8] = m_[2][2]; }
// inverse by the adjugate (0 for a singular block), as fl::cgBlockJacobiFloat
mat3 inv3(mat3 a) {
    float det = determinant(a);
    if (det == 0.0) return mat3(0.0);
    return inverse(a);
}
// friction smoothing (cloth_friction.cpp)
float fr0(float y, float eps) { return y < eps ? y * y / eps - y * y * y / (3.0 * eps * eps) + eps / 3.0 : y; }
float fr1(float y, float eps) { return y < eps ? 2.0 * y / eps - y * y / (eps * eps) : 1.0; }
// unsigned dihedral angle of a hinge and its gradient (detail::hingeAngle); -1 for a degenerate hinge. The flat limit is
// cut at s < 1e-5 (the CPU's 1e-9 is below float noise: there the gradient q/s is noise over noise).
float hinge(vec3 x1, vec3 x2, vec3 x3, vec3 x4, out vec3 g0, out vec3 g1, out vec3 g2, out vec3 g3) {
    g0 = vec3(0.0); g1 = vec3(0.0); g2 = vec3(0.0); g3 = vec3(0.0);
    vec3 e = x2 - x1, p3 = x3 - x1, p4 = x4 - x1;
    vec3 c3 = cross(e, p3), c4 = cross(e, p4);
    float l3 = length(c3), l4 = length(c4);
    if (l3 < 1e-14 || l4 < 1e-14) return -1.0;
    vec3 n1 = c3 / l3, n2 = c4 / l4;
    float d = dot(n1, n2);
    float s = length(cross(n1, n2));
    float theta = atan(s, -d);
    if (s < 1e-5) return theta;
    vec3 q3 = (cross(e, n2) + cross(n1, e) * d) / l3;
    vec3 q4 = (cross(e, n1) + cross(n2, e) * d) / l4;
    vec3 q2 = -(cross(p3, n2) + cross(n1, p3) * d) / l3 - (cross(p4, n1) + cross(n2, p4) * d) / l4;
    vec3 q1 = -q2 - q3 - q4;
    float k = -1.0 / s;
    g0 = q1 * k; g1 = q2 * k; g2 = q3 * k; g3 = q4 * k;
    return theta;
}
)GLSL";

// Position of vertex i and the difference x_j - x_i (start positions and displacements subtracted separately).
const char* kPosLib = R"GLSL(
vec3 posAt(int i) { return LD3(XP, i) + LD3(U, i); }
vec3 difAt(int i, int j) { return (LD3(XP, j) - LD3(XP, i)) + (LD3(U, j) - LD3(U, i)); }
)GLSL";

// Partial sums in PART, 6 regions of PQ[20] floats (2 per workgroup): 0 p.Ap, 1-2 (r.r, r.z) ping-pong, 3 energy before
// the line search, 4-5 trial energies ping-pong. wgSum2 writes the workgroup's two sums into a region; sumPart adds a
// region up over `groups` workgroups (every workgroup computes the same sums in the same order, so they all agree; this
// replaces a separate reduction dispatch). Every thread of the group must call both.
const char* kRedLib = R"GLSL(
shared float red0[128];
shared float red1[128];
// workgroup sum of two values: subgroup sums (Apple: 32 lanes), the subgroups' partials through shared memory. One barrier
// (the tree of shared-memory halvings was 7 of them and the loop's cost on the M3)
vec2 wgAdd2(float a, float b) {
    float sa = subgroupAdd(a), sb = subgroupAdd(b);
    if (subgroupElect()) { red0[gl_SubgroupID] = sa; red1[gl_SubgroupID] = sb; }
    barrier();
    float ra = 0.0, rb = 0.0;
    for (uint k = 0u; k < gl_NumSubgroups; ++k) { ra += red0[k]; rb += red1[k]; }
    barrier();
    return vec2(ra, rb);
}
float wgMax1(float a) {
    float sa = subgroupMax(a);
    if (subgroupElect()) red0[gl_SubgroupID] = sa;
    barrier();
    float ra = 0.0;
    for (uint k = 0u; k < gl_NumSubgroups; ++k) ra = max(ra, red0[k]);
    barrier();
    return ra;
}
void wgSum2(int region, float a, float b) {
    vec2 r = wgAdd2(a, b);
    if (gl_LocalInvocationID.x == 0u) { int o = region * PQ[20] + 2 * int(gl_WorkGroupID.x); PART[o] = r.x; PART[o + 1] = r.y; }
}
vec2 sumPart(int region, int groups) {
    int t = int(gl_LocalInvocationID.x);
    int o = region * PQ[20];
    float a = 0.0, b = 0.0;
    for (int g = t; g < groups; g += int(gl_WorkGroupSize.x)) { a += PART[o + 2 * g]; b += PART[o + 2 * g + 1]; }
    return wgAdd2(a, b);
}
bool lsAccept(float e, float e0) { return !isnan(e) && !isinf(e) && e <= e0 + PF[11] * abs(e0); }
)GLSL";

// Colliders: planes, spheres, the distance grid (port of fl::SdfGrid::evalFine / evalCoarse), oriented boxes; the
// nearest one wins (fl::UnionCollider), in the order the CPU builds the union.
const char* kSdfLib = R"GLSL(
void bspl(float t, out vec3 w, out vec3 d) {
    float a = 0.5 - t, b = 0.5 + t;
    w = vec3(0.5 * a * a, 0.75 - t * t, 0.5 * b * b);
    d = vec3(-a, -2.0 * t, b);
}
bool evalFine(vec3 p, out float v, out vec3 gr) {
    v = 0.0; gr = vec3(0.0);
    vec3 g = (p - vec3(PF[12], PF[13], PF[14])) * PF[16];
    ivec3 ix = ivec3(floor(g + 0.5));
    int bnx = PQ[7], bny = PQ[8], bnz = PQ[9];
    if (ix.x < 1 || ix.y < 1 || ix.z < 1 || ix.x + 1 >= 2 * bnx || ix.y + 1 >= 2 * bny || ix.z + 1 >= 2 * bnz) return false;
    vec3 wx, wy, wz, dx, dy, dz;
    bspl(g.x - float(ix.x), wx, dx); bspl(g.y - float(ix.y), wy, dy); bspl(g.z - float(ix.z), wz, dz);
    float val = 0.0, g0 = 0.0, g1 = 0.0, g2 = 0.0;
    for (int c = 0; c < 3; ++c)
        for (int b = 0; b < 3; ++b) {
            int zz = ix.z - 1 + c, yy = ix.y - 1 + b;
            int row = ((zz >> 1) * bny + (yy >> 1)) * bnx, lrow = (((zz & 1) << 1) + (yy & 1)) << 1;
            float wyz = wy[b] * wz[c], dyz = dy[b] * wz[c], wdz = wy[b] * dz[c];
            for (int a = 0; a < 3; ++a) {
                int xx = ix.x - 1 + a;
                int br = PQ[25] != 0 ? row + (xx >> 1) : BRICK[row + (xx >> 1)];   // PQ[25]: baked on the GPU, every brick present
                if (br < 0) return false;
                float s = FINE[(br << 3) + lrow + (xx & 1)];
                if (s > 1e29) return false;   // a sample the GPU bake left empty (farther than its reach from the skin)
                val += wx[a] * wyz * s;
                g0 += dx[a] * wyz * s;
                g1 += wx[a] * dyz * s;
                g2 += wx[a] * wdz * s;
            }
        }
    v = val;
    gr = vec3(g0, g1, g2) * PF[16];
    return true;
}
float evalCoarse(vec3 p, out vec3 gr) {
    float ch = PF[20], ci = PF[21];
    int cnx = PQ[10], cny = PQ[11], cnz = PQ[12];
    vec3 g = (p - vec3(PF[17], PF[18], PF[19])) * ci;
    vec3 c = clamp(g, vec3(1.0), vec3(float(cnx - 2), float(cny - 2), float(cnz - 2)));
    vec3 off = (g - c) * ch;
    ivec3 ix = ivec3(floor(c + 0.5));
    vec3 wx, wy, wz, dx, dy, dz;
    bspl(c.x - float(ix.x), wx, dx); bspl(c.y - float(ix.y), wy, dy); bspl(c.z - float(ix.z), wz, dz);
    float val = 0.0, g0 = 0.0, g1 = 0.0, g2 = 0.0;
    for (int cc = 0; cc < 3; ++cc)
        for (int b = 0; b < 3; ++b) {
            int row = ((ix.z - 1 + cc) * cny + (ix.y - 1 + b)) * cnx + (ix.x - 1);
            float wyz = wy[b] * wz[cc], dyz = dy[b] * wz[cc], wdz = wy[b] * dz[cc];
            for (int a = 0; a < 3; ++a) {
                float s = COARSE[row + a];
                val += wx[a] * wyz * s;
                g0 += dx[a] * wyz * s;
                g1 += wx[a] * dyz * s;
                g2 += wx[a] * wdz * s;
            }
        }
    float o = length(off);
    if (o > 0.0) { gr = off / o; return val + o; }
    gr = vec3(g0, g1, g2) * ci;
    return val;
}
// sh: added to p for the moving colliders (the body grid, box props), not for planes and spheres; see bodyShift
float colEval(vec3 p, vec3 sh, out vec3 n) {
    float best = 1e30;
    n = vec3(0.0, 1.0, 0.0);
    int np = PQ[13], ns = PQ[14], nb = PQ[15];
    for (int k = 0; k < np; ++k) {
        vec3 q = vec3(CL[6 * k], CL[6 * k + 1], CL[6 * k + 2]), nn = vec3(CL[6 * k + 3], CL[6 * k + 4], CL[6 * k + 5]);
        float d = dot(p - q, nn);
        if (d < best) { best = d; n = nn; }
    }
    for (int k = 0; k < ns; ++k) {
        int o = 6 * np + 4 * k;
        vec3 dd = p - vec3(CL[o], CL[o + 1], CL[o + 2]);
        float l = length(dd);
        float d = l - CL[o + 3];
        if (d < best) { best = d; n = l > 1e-12 ? dd / l : vec3(0.0, 1.0, 0.0); }
    }
    if (PQ[6] != 0) {
        float v;
        vec3 gr;
        if (!evalFine(p + sh, v, gr)) v = evalCoarse(p + sh, gr);
        if (v < best) { float l = length(gr); best = v; n = l > 1e-9 ? gr / l : vec3(0.0, 1.0, 0.0); }
    }
    for (int k = 0; k < nb; ++k) {
        int o = 6 * np + 4 * ns + 15 * k;
        vec3 org = vec3(CL[o], CL[o + 1], CL[o + 2]);
        vec3 ax0 = vec3(CL[o + 3], CL[o + 4], CL[o + 5]), ax1 = vec3(CL[o + 6], CL[o + 7], CL[o + 8]), ax2 = vec3(CL[o + 9], CL[o + 10], CL[o + 11]);
        vec3 h = vec3(CL[o + 12], CL[o + 13], CL[o + 14]);
        vec3 d = p + sh - org;
        vec3 l = vec3(dot(d, ax0), dot(d, ax1), dot(d, ax2));
        vec3 q = abs(l) - h;
        vec3 nl = vec3(0.0);
        bool outside = false;
        for (int i = 0; i < 3; ++i)
            if (q[i] > 0.0) { outside = true; nl[i] = l[i] >= 0.0 ? q[i] : -q[i]; }
        float dist;
        if (outside) { dist = length(nl); nl /= dist; }
        else {
            int m = 0;
            for (int i = 1; i < 3; ++i) if (q[i] > q[m]) m = i;
            dist = q[m];
            nl[m] = l[m] >= 0.0 ? 1.0 : -1.0;
        }
        if (dist < best) { best = dist; n = ax0 * nl.x + ax1 * nl.y + ax2 * nl.z; }
    }
    return best;
}
// The body moves within the frame: it is baked once, at the frame's end, and at substep `sub` (of PQ count, see PF[8])
// it is still short of that by the part of its motion to come. Seen from cloth vertex i, that is the vertex moved
// forward by that part of the body's motion at the vertex (MOT, over the whole frame). Without it the body jumped a
// whole frame at the first substep: a knee swinging at 4 m/s moved 7 cm, past the middle of the leg, and cloth caught
// in it was pushed out of the far side (the runway walk).
vec3 bodyShift(int i, int sub) {
    if (PQ[16] == 0) return vec3(0.0);
    float rest = 1.0 - float(sub + 1) * PF[8];
    return LD3(MOT, i) * rest;
}
)GLSL";


// The variational energy of item e: vertices (inertia, friction, contactAL), triangles, hinges, seam links (the order of the CPU's
// variationalEnergy). Shared by the energy kernel and the persistent line search.
const char* kEnergyLib = R"GLSL(
float energyItem(int e, int sub) {
    int n = PQ[0], nt = PQ[1], nb = PQ[2];
    float en = 0.0;
        if (e < n) {
            if (W[e] != 0.0) {
                vec3 du = LD3(U, e) - LD3(UT, e);
                en = 0.5 * M[e] * PF[1] * dot(du, du);
                if (PQ[17] != 0 && FON[e] != 0) {
                    vec3 nn = LD3(FN, e);
                    vec3 u = LD3(U, e) - (PQ[16] != 0 ? LD3(MOT, e) * PF[8] : vec3(0.0));
                    u -= nn * dot(u, nn);
                    en += FLAM[e] * fr0(length(u), PF[7]);
                }
                if (PQ[26] != 0 && PQ[19] != 0) {
                    vec3 nrm;
                    float g = colEval(posAt(e), bodyShift(e, sub), nrm) - RAD[e];
                    float lam = AL[2 * e], rho = AL[2 * e + 1];
                    if (lam - rho * g > 0.0) {
                        en += -lam * g + 0.5 * rho * g * g;
                        if (PF[38] > 0.0) {
                            vec3 urel = LD3(U, e) - (PQ[16] != 0 ? LD3(MOT, e) * PF[8] : vec3(0.0));
                            float dn = dot(urel, LD3(CN, e));
                            en += 0.5 * PF[38] * rho * dn * dn;
                        }
                    } else {
                        en += -lam * lam / (2.0 * rho);
                    }
                }
            }
        } else if (e < n + nt) {
            int t = e - n;
            int i0 = TRI[3 * t], i1 = TRI[3 * t + 1], i2 = TRI[3 * t + 2];
            int o = 11 * t;
            float a = TPAR[o], b = TPAR[o + 1], c = TPAR[o + 2], d = TPAR[o + 3];
            vec3 d1 = difAt(i0, i1), d2 = difAt(i0, i2);
            vec3 wu = d1 * a + d2 * c, wv = d1 * b + d2 * d;
            float cu = length(wu) - 1.0, cv = length(wv) - 1.0, cs = dot(wu, wv);
            float lockU = TPAR[o + 8], lockV = TPAR[o + 9], ratio = TPAR[o + 10], comp = TPAR[o + 7];
            float ku = 1.0 / TPAR[o + 4], kv = 1.0 / TPAR[o + 5], ks = 1.0 / TPAR[o + 6];
            if (lockU > 0.0 && cu > lockU) { float cl = cu - lockU; en += 0.5 * ku * lockU * lockU + ku * lockU * cl + 0.5 * ratio * ku * cl * cl; }
            else en += 0.5 * (cu < 0.0 ? comp : 1.0) * ku * cu * cu;
            if (lockV > 0.0 && cv > lockV) { float cl = cv - lockV; en += 0.5 * kv * lockV * lockV + kv * lockV * cl + 0.5 * ratio * kv * cl * cl; }
            else en += 0.5 * (cv < 0.0 ? comp : 1.0) * kv * cv * cv;
            en += 0.5 * ks * cs * cs;
            if (PF[31] > 0.0) {
                float du = cu - C0[3 * t], dv = cv - C0[3 * t + 1];
                en += 0.5 * PF[31] * (ku * du * du + kv * dv * dv);
            }
            if (PF[32] > 0.0) {
                float ds = cs - C0[3 * t + 2];
                en += 0.5 * PF[32] * ks * ds * ds;
            }
        } else if (e < n + nt + nb) {
            int h = e - n - nt;
            int i0 = BND[4 * h];
            vec3 g0, g1, g2, g3;
            float th = hinge(vec3(0.0), difAt(i0, BND[4 * h + 1]), difAt(i0, BND[4 * h + 2]), difAt(i0, BND[4 * h + 3]), g0, g1, g2, g3);
            if (th >= 0.0) {
                float kb = 1.0 / BALPHA[h];
                en = 0.5 * kb * th * th;
                if (PF[33] > 0.0) { float db = th - C0[3 * nt + h]; en += 0.5 * PF[33] * kb * db * db; }
            }
        } else {
            int s = e - n - nt - nb;
            int ia = SEAM[3 * s];
            float t = SPAR[2 * s];
            vec3 dd = -(difAt(ia, SEAM[3 * s + 1]) * (1.0 - t) + difAt(ia, SEAM[3 * s + 2]) * t);
            float al = SPAR[2 * s + 1];
            float k = (al < 0.0 ? PF[24] : PF[5]) / abs(al);
            float huber = PF[35];
            int so = 3 * nt + nb + 3 * s;
            if (huber > 0.0) {
                float invDel2 = 1.0 / (huber * huber);
                float sc = sqrt(1.0 + dot(dd, dd) * invDel2);
                en = k * huber * huber * (sc - 1.0);
                if (PF[34] > 0.0) {
                    vec3 d0 = vec3(C0[so], C0[so + 1], C0[so + 2]);
                    vec3 diff = dd - d0;
                    float k0 = k / sqrt(1.0 + dot(d0, d0) * invDel2);
                    en += 0.5 * PF[34] * k0 * dot(diff, diff);
                }
            } else {
                en = 0.5 * k * dot(dd, dd);
                if (PF[34] > 0.0) {
                    vec3 diff = dd - vec3(C0[so], C0[so + 1], C0[so + 2]);
                    en += 0.5 * PF[34] * k * dot(diff, diff);
                }
            }
        }
    return en;
}
)GLSL";

struct KernelSrc { const char* name; int wg; const char* body; };

#include "gpu_bake_kernels.inc"

const KernelSrc kKernels[] = {
    // damping, gravity, prediction (xTilde - XP = UT; the first iterate is the prediction)
    {"predict", 64, R"GLSL(
void main() {
    int i = int(gl_GlobalInvocationID.x);
    if (i == 0) FL[4] = 0;
    if (i >= pc.x) return;
    if (W[i] == 0.0) { ST3(V, i, vec3(0.0)); ST3(U, i, vec3(0.0)); ST3(UT, i, vec3(0.0)); return; }
    float h = PF[0];
    vec3 v = LD3(V, i) * exp(-DAMP[i] * h) + vec3(PF[2], PF[3], PF[4]) * h;
    ST3(V, i, v);
    ST3(UT, i, v * h);
    ST3(U, i, v * h);
}
)GLSL"},
    // substep-start constraints at XP for rigid-motion-invariant strain-rate damping
    {"recC0", 64, R"GLSL(
void main() {
    int e = int(gl_GlobalInvocationID.x);
    if (e >= pc.x) return;
    int nt = PQ[1], nb = PQ[2];
    if (e < nt) {
        int i0 = TRI[3 * e], i1 = TRI[3 * e + 1], i2 = TRI[3 * e + 2];
        int o = 11 * e;
        float a = TPAR[o], b = TPAR[o + 1], c = TPAR[o + 2], d = TPAR[o + 3];
        vec3 p0 = LD3(XP, i0), d1 = LD3(XP, i1) - p0, d2 = LD3(XP, i2) - p0;
        vec3 wu = d1 * a + d2 * c, wv = d1 * b + d2 * d;
        C0[3 * e] = length(wu) - 1.0;
        C0[3 * e + 1] = length(wv) - 1.0;
        C0[3 * e + 2] = dot(wu, wv);
    } else if (e < nt + nb) {
        int h = e - nt;
        int i0 = BND[4 * h];
        vec3 p0 = LD3(XP, i0), g0, g1, g2, g3;
        float th = hinge(vec3(0.0), LD3(XP, BND[4 * h + 1]) - p0, LD3(XP, BND[4 * h + 2]) - p0, LD3(XP, BND[4 * h + 3]) - p0, g0, g1, g2, g3);
        C0[3 * nt + h] = th >= 0.0 ? th : 0.0;
    } else {
        int s = e - nt - nb;
        int ia = SEAM[3 * s], ib0 = SEAM[3 * s + 1], ib1 = SEAM[3 * s + 2];
        float t = SPAR[2 * s];
        vec3 dd = LD3(XP, ia) - (LD3(XP, ib0) * (1.0 - t) + LD3(XP, ib1) * t);
        int so = 3 * nt + nb + 3 * s;
        C0[so] = dd.x; C0[so + 1] = dd.y; C0[so + 2] = dd.z;
    }
}
)GLSL"},
    // friction normal force and normal of the end of the previous substep (frictionLag)
    {"fricLag", 64, R"GLSL(
void main() {
    int i = int(gl_GlobalInvocationID.x);
    if (i >= pc.x) return;
    float lam = PQ[26] != 0 ? AL[2 * i] : max(RF[i], 0.0);
    float now = (W[i] != 0.0 && (PQ[26] != 0 || CPHI[i] < 1e29)) ? lam * MUK[i] : 0.0;
    if (PF[28] > 1.5) now = 0.0;   // sewing without momentum: the pieces slide on the skin (SolverParams::relaxFrames)
    else if (PF[28] > 0.5) now *= PF[29];   // asleep: a resting contact holds (SolverParams::sleepGrip)
    FLAM[i] = now;
    ST3(FN, i, LD3(CN, i));
}
)GLSL"},
    // lift penetrating vertices onto the body (or evaluate signed gap for contactAL), record distance and normal
    {"contact", 64, R"GLSL(
void main() {
    if (pc.y != 0 && FL[4] != 0) return;
    int i = int(gl_GlobalInvocationID.x);
    if (i >= pc.x) return;
    if (PQ[26] != 0) AL[2 * i + 1] = max(PF[36] * max(M[i], 1e-12) * PF[1], PF[37] * VSTF[i]);
    if (PQ[19] == 0 || W[i] == 0.0) { CPHI[i] = 1e30; return; }
    vec3 n;
    float d = colEval(posAt(i), bodyShift(i, pc.w), n) - RAD[i];
    if (PQ[26] == 0 && d < 0.0) { ST3(U, i, LD3(U, i) - n * d); d = 0.0; }
    ST3(CN, i, n);
    CPHI[i] = d;
}
)GLSL"},
    // per element: gradient pieces into GS, Hessian blocks into HS (assembleEnergy)
    {"elem", 64, R"GLSL(
void addC(inout mat3 hh[16], inout vec3 gg[4], int n, vec3 g[4], float c, float kap) {
    for (int a = 0; a < n; ++a) gg[a] += g[a] * (kap * c);
    for (int a = 0; a < n; ++a)
        for (int b = 0; b < n; ++b) hh[a * n + b] += kap * outerProduct(g[a], g[b]);
}
void addT(inout mat3 hh[16], float beta[3], vec3 nrm, float s) {
    mat3 pr = mat3(1.0) - outerProduct(nrm, nrm);
    for (int a = 0; a < 3; ++a)
        for (int b = 0; b < 3; ++b) hh[a * 3 + b] += (s * beta[a] * beta[b]) * pr;
}
void main() {
    if (FL[4] != 0) return;
    int e = int(gl_GlobalInvocationID.x);
    if (e >= pc.x) return;
    int nt = PQ[1], nb = PQ[2];
    mat3 hh[16];
    vec3 gg[4];
    for (int q = 0; q < 16; ++q) hh[q] = mat3(0.0);
    for (int a = 0; a < 4; ++a) gg[a] = vec3(0.0);
    vec3 g[4];
    g[3] = vec3(0.0);
    int nv, hbase, gbase;
    if (e < nt) {
        int i0 = TRI[3 * e], i1 = TRI[3 * e + 1], i2 = TRI[3 * e + 2];
        int o = 11 * e;
        float a = TPAR[o], b = TPAR[o + 1], c = TPAR[o + 2], d = TPAR[o + 3];
        float alU = TPAR[o + 4], alV = TPAR[o + 5], alS = TPAR[o + 6], comp = TPAR[o + 7];
        float lockU = TPAR[o + 8], lockV = TPAR[o + 9], ratio = TPAR[o + 10];
        bool tension = PQ[5] != 0;
        vec3 d1 = difAt(i0, i1), d2 = difAt(i0, i2);
        vec3 wu = d1 * a + d2 * c, wv = d1 * b + d2 * d;
        float lu = length(wu), lv = length(wv);
        if (lu > 1e-12) {
            vec3 nu = wu / lu;
            g[0] = -(nu * a + nu * c); g[1] = nu * a; g[2] = nu * c;
            float cc = lu - 1.0;
            float beta[3] = float[3](-(a + c), a, c);
            float kv = PF[31] > 0.0 ? PF[31] / alU : 0.0;
            float fv = PF[31] > 0.0 ? kv * (cc - C0[3 * e]) : 0.0;
            if (lockU > 0.0 && cc > lockU) {
                float k = 1.0 / alU, cl = cc - lockU, dedc = k * lockU + ratio * k * cl, kap = ratio * k;
                float kt = kap + kv;
                addC(hh, gg, 3, g, (dedc + fv) / kt, kt);
                if (tension) addT(hh, beta, nu, dedc / lu);
            } else {
                float ke = (cc < 0.0 ? comp : 1.0) / alU;
                float kt = ke + kv;
                addC(hh, gg, 3, g, PF[31] > 0.0 ? (ke * cc + fv) / kt : cc, kt);
                if (tension && cc > 0.0) addT(hh, beta, nu, cc / (alU * lu));
            }
        }
        if (lv > 1e-12) {
            vec3 nv2 = wv / lv;
            g[0] = -(nv2 * b + nv2 * d); g[1] = nv2 * b; g[2] = nv2 * d;
            float cc = lv - 1.0;
            float beta[3] = float[3](-(b + d), b, d);
            float kv = PF[31] > 0.0 ? PF[31] / alV : 0.0;
            float fv = PF[31] > 0.0 ? kv * (cc - C0[3 * e + 1]) : 0.0;
            if (lockV > 0.0 && cc > lockV) {
                float k = 1.0 / alV, cl = cc - lockV, dedc = k * lockV + ratio * k * cl, kap = ratio * k;
                float kt = kap + kv;
                addC(hh, gg, 3, g, (dedc + fv) / kt, kt);
                if (tension) addT(hh, beta, nv2, dedc / lv);
            } else {
                float ke = (cc < 0.0 ? comp : 1.0) / alV;
                float kt = ke + kv;
                addC(hh, gg, 3, g, PF[31] > 0.0 ? (ke * cc + fv) / kt : cc, kt);
                if (tension && cc > 0.0) addT(hh, beta, nv2, cc / (alV * lv));
            }
        }
        {
            vec3 g1 = wv * a + wu * b, g2 = wv * c + wu * d;
            g[0] = -(g1 + g2); g[1] = g1; g[2] = g2;
            float cs = dot(wu, wv), ke = 1.0 / alS;
            float kv = PF[32] > 0.0 ? PF[32] * ke : 0.0;
            float fv = PF[32] > 0.0 ? kv * (cs - C0[3 * e + 2]) : 0.0;
            if (PF[32] > 0.0) {
                float kt = ke + kv;
                addC(hh, gg, 3, g, (ke * cs + fv) / kt, kt);
            } else {
                addC(hh, gg, 3, g, cs, ke);
            }
        }
        nv = 3; hbase = 9 * e; gbase = 3 * e;
    } else if (e < nt + nb) {
        int h = e - nt;
        int i0 = BND[4 * h], i1 = BND[4 * h + 1], i2 = BND[4 * h + 2], i3 = BND[4 * h + 3];
        float th = hinge(vec3(0.0), difAt(i0, i1), difAt(i0, i2), difAt(i0, i3), g[0], g[1], g[2], g[3]);
        if (th >= 0.0) {
            float ke = 1.0 / BALPHA[h];
            if (PF[33] > 0.0) {
                float kv = PF[33] * ke, kt = ke + kv;
                addC(hh, gg, 4, g, (ke * th + kv * (th - C0[3 * nt + h])) / kt, kt);
            } else {
                addC(hh, gg, 4, g, th, ke);
            }
        }
        nv = 4; hbase = 9 * nt + 16 * h; gbase = 3 * nt + 4 * h;
    } else {
        int s = e - nt - nb;
        int ia = SEAM[3 * s], ib0 = SEAM[3 * s + 1], ib1 = SEAM[3 * s + 2];
        float al = SPAR[2 * s + 1];
        float t = SPAR[2 * s], k = (al < 0.0 ? PF[24] : PF[5]) / abs(al);
        // x_a - ((1 - t) x_b0 + t x_b1), differences taken before the sum
        vec3 dd = -(difAt(ia, ib0) * (1.0 - t) + difAt(ia, ib1) * t);
        float w3[3] = float[3](1.0, -(1.0 - t), -t);
        float huber = PF[35];
        int so = 3 * nt + nb + 3 * s;
        if (huber > 0.0) {
            float invDel2 = 1.0 / (huber * huber);
            float sc = sqrt(1.0 + dot(dd, dd) * invDel2);
            float keff = k / sc;
            float outerCoef = -keff * invDel2 / (sc * sc);
            float kv = 0.0;
            vec3 d0 = vec3(0.0);
            if (PF[34] > 0.0) {
                d0 = vec3(C0[so], C0[so + 1], C0[so + 2]);
                kv = PF[34] * (k / sqrt(1.0 + dot(d0, d0) * invDel2));
            }
            vec3 fd = dd * keff + (PF[34] > 0.0 ? (dd - d0) * kv : vec3(0.0));
            mat3 hbaseM = mat3(keff + kv) + outerCoef * outerProduct(dd, dd);
            for (int a = 0; a < 3; ++a) {
                gg[a] = fd * w3[a];
                for (int b = 0; b < 3; ++b) hh[a * 3 + b] = hbaseM * (w3[a] * w3[b]);
            }
        } else if (PF[34] > 0.0) {
            float kv = PF[34] * k;
            vec3 fd = dd * k + (dd - vec3(C0[so], C0[so + 1], C0[so + 2])) * kv;
            float kt = k + kv;
            for (int a = 0; a < 3; ++a) {
                gg[a] = fd * w3[a];
                for (int b = 0; b < 3; ++b) hh[a * 3 + b] = mat3(kt * w3[a] * w3[b]);
            }
        } else {
            for (int a = 0; a < 3; ++a) {
                gg[a] = dd * (k * w3[a]);
                for (int b = 0; b < 3; ++b) hh[a * 3 + b] = mat3(k * w3[a] * w3[b]);
            }
        }
        nv = 3; hbase = 9 * nt + 16 * nb + 9 * s; gbase = 3 * nt + 4 * nb + 3 * s;
    }
    for (int q = 0; q < nv * nv; ++q) STM(HS, hbase + q, hh[q]);
    for (int a = 0; a < nv; ++a) ST3(GS, gbase + a, gg[a]);
}
)GLSL"},
    // gather the Hessian blocks
    {"gatherK", 64, R"GLSL(
void main() {
    if (FL[4] != 0) return;
    int k = int(gl_GlobalInvocationID.x);
    if (k >= pc.x) return;
    mat3 s = mat3(0.0);
    for (int q = BLKS[k]; q < BLKS[k + 1]; ++q) s += LDM(HS, BLKI[q]);
    STM(K, k, s);
}
)GLSL"},
    // per vertex: gradient, friction (assembleFriction), contactAL, right-hand side, contact hold filter
    {"vertex", 64, R"GLSL(
void main() {
    if (FL[4] != 0) return;
    int i = int(gl_GlobalInvocationID.x);
    if (i >= pc.x) return;
    vec3 g = vec3(0.0);
    for (int q = GST[i]; q < GST[i + 1]; ++q) g += LD3(GS, GIT[q]);
    int dk = DIAG[i];
    mat3 dblk = LDM(K, dk);
    bool dmod = false;
    bool al = PQ[26] != 0 && PQ[19] != 0 && W[i] != 0.0;
    float fAl = al ? (AL[2 * i] - AL[2 * i + 1] * CPHI[i]) : 0.0;
    if (PQ[17] != 0) {
        FON[i] = 0;
        bool touching = al ? (fAl > 0.0) : (CPHI[i] < PF[6]);
        if (FLAM[i] > 0.0 && touching) {
            FON[i] = 1;
            vec3 n = LD3(FN, i);
            vec3 u = LD3(U, i) - (PQ[16] != 0 ? LD3(MOT, i) * PF[8] : vec3(0.0));
            u -= n * dot(u, n);
            float y = length(u), eps = PF[7];
            float s = y > 1e-20 ? fr1(y, eps) / y : 2.0 / eps;
            g += u * (FLAM[i] * s);
            dblk += (FLAM[i] * s) * (mat3(1.0) - outerProduct(n, n));
            dmod = true;
        }
    }
    if (al && fAl > 0.0) {
        vec3 n = LD3(CN, i);
        g -= n * fAl;
        float kn = AL[2 * i + 1];
        if (PF[38] > 0.0) {
            vec3 urel = LD3(U, i) - (PQ[16] != 0 ? LD3(MOT, i) * PF[8] : vec3(0.0));
            float dn = dot(urel, n);
            float kd = PF[38] * AL[2 * i + 1];
            g += n * (kd * dn);
            kn += kd;
        }
        dblk += kn * outerProduct(n, n);
        dmod = true;
    }
    if (dmod) STM(K, dk, dblk);
    vec3 rhs = W[i] == 0.0 ? vec3(0.0) : -((LD3(U, i) - LD3(UT, i)) * (M[i] * PF[1]) + g);
    mat3 f = mat3(0.0);
    bool act = false;
    if (W[i] != 0.0) {
        f = mat3(1.0);
        if (!al) {
            vec3 n = LD3(CN, i);
            if (CPHI[i] < PF[6] && dot(rhs, n) < 0.0) { f -= outerProduct(n, n); act = true; }
        }
    }
    STM(FILT, i, f);
    RF[i] = al ? max(0.0, fAl) : (act ? -dot(rhs, LD3(CN, i)) : 0.0);
    ST3(RHS, i, rhs);
}
)GLSL"},
    // CG start: block-Jacobi inverses, r = F b, z = F P r, p = z, x = 0; partial sums (r.r, r.z) into region 1.
    {"cgInit", 64, R"GLSL(
void main() {
    if (FL[4] != 0) return;
    int i = int(gl_GlobalInvocationID.x);
    float a = 0.0, b = 0.0;
    if (i < pc.x) {
        mat3 f = LDM(FILT, i);
        mat3 df = LDM(K, DIAG[i]) + mat3(M[i] * PF[1]);
        mat3 pi = inv3(f * df * f + (mat3(1.0) - f));
        STM(PINV, i, pi);
        vec3 r = f * LD3(RHS, i);
        vec3 z = f * (pi * r);
        ST3(R, i, r); ST3(Z, i, z); ST3(P, i, z); ST3(DX, i, vec3(0.0));
        a = dot(r, r); b = dot(r, z);
    }
    wgSum2(1, a, b);
}
)GLSL"},
    // Ap = F A p for the first iteration, partial sums of p.Ap into region 0; |b| and the empty-system stop
    {"cgAp0", 64, R"GLSL(
void main() {
    if (FL[4] != 0) return;
    int i = int(gl_GlobalInvocationID.x);
    vec2 s = sumPart(1, pc.y);
    if (i == 0) { SC[1] = sqrt(s.x); FL[0] = sqrt(s.x) > 1e-30 ? 0 : 1; }
    float a = 0.0;
    if (i < pc.x) {
        vec3 acc = LD3(P, i) * (M[i] * PF[1]);
        for (int k = ROW[i]; k < ROW[i + 1]; ++k) acc += LDM(K, k) * LD3(P, COLI[k]);
        vec3 ap = LDM(FILT, i) * acc;
        ST3(AP, i, ap);
        a = dot(LD3(P, i), ap);
    }
    wgSum2(0, a, 0.0);
}
)GLSL"},
    // iteration pc.z: alpha = r.z / p.Ap; x += alpha p, r -= alpha Ap, z = F P r; partial sums (r.r, r.z) into the other
    // ping-pong region
    {"cgUpd", 64, R"GLSL(
void main() {
    if (FL[4] != 0 || FL[0] != 0) return;
    int i = int(gl_GlobalInvocationID.x);
    int q = pc.z & 1;
    float rz = sumPart(1 + q, pc.y).y;
    float pap = sumPart(0, pc.y).x;
    if (i == 0) { SC[6] = pap; SC[7] = rz; }
    if (!(pap > 0.0)) { if (i == 0) { FL[0] = 1; SC[9] = 2.0; } return; }
    float al = rz / pap;
    if (i == 0) FL[2] += 1;
    float a = 0.0, b = 0.0;
    if (i < pc.x) {
        ST3(DX, i, LD3(DX, i) + LD3(P, i) * al);
        vec3 r = LD3(R, i) - LD3(AP, i) * al;
        vec3 z = LDM(FILT, i) * (LDM(PINV, i) * r);
        ST3(R, i, r); ST3(Z, i, z);
        a = dot(r, r); b = dot(r, z);
    }
    wgSum2(2 - q, a, b);
}
)GLSL"},
    // diagnostics (FL_CG_RES=1): after each CG solve the relative residual it ended with: SC[3] sum, SC[4] count, SC[5] worst
    {"cgRes", 64, R"GLSL(
void main() {
    if (FL[4] != 0) return;
    if (gl_GlobalInvocationID.x != 0) return;
    float r = SC[2];
    SC[3] += r; SC[4] += 1.0; SC[5] = max(SC[5], r);
}
)GLSL"},
    // iteration pc.z: stop on the tolerance; else beta = r.z new / old, p = z + beta p, Ap = F A z + beta Ap; partial p.Ap
    {"cgP", 64, R"GLSL(
void main() {
    if (FL[4] != 0 || FL[0] != 0) return;
    int i = int(gl_GlobalInvocationID.x);
    int q = pc.z & 1;
    vec2 nw = sumPart(2 - q, pc.y);
    if (i == 0) SC[2] = sqrt(nw.x) / max(SC[1], 1e-30);   // the relative residual of this iteration (cgRes sums what the last one left)
    if (sqrt(nw.x) <= ((pc.w != 0 && PF[27] > 0.0) ? PF[27] : PF[10]) * SC[1]) { if (i == 0) FL[0] = 1; return; }
    float beta = nw.y / sumPart(1 + q, pc.y).y;
    float a = 0.0;
    if (i < pc.x) {
        vec3 acc = LD3(Z, i) * (M[i] * PF[1]);
        for (int k = ROW[i]; k < ROW[i + 1]; ++k) acc += LDM(K, k) * LD3(Z, COLI[k]);
        vec3 p = LD3(Z, i) + LD3(P, i) * beta;
        vec3 ap = LDM(FILT, i) * acc + LD3(AP, i) * beta;
        ST3(P, i, p);
        ST3(AP, i, ap);
        a = dot(p, ap);
    }
    wgSum2(0, a, 0.0);
}
)GLSL"},
    // The whole CG loop in ONE workgroup (SolverParams::cgMaxIterations iterations of cgUpd + cgP, same arithmetic): on the
    // M3 a dispatch of these small kernels costs about 11 us whatever it computes (the launch and the barrier before it are
    // the cost), and the loop was 200 dispatches of the ~280 a substep took. One workgroup of WG threads loops over the
    // vertices, reduces with shared memory and synchronises with barrier(): an iteration is two barriers and two reductions,
    // not two launches. pc: x vertices, y workgroups of the kernels that wrote the starting partial sums, z iteration cap.
    {"cgAll", 1024, R"GLSL(
#ifdef TREE
shared float cr0[WG];
shared float cr1[WG];
vec2 wgReduce2(float a, float b) {
    uint t = gl_LocalInvocationID.x;
    cr0[t] = a;
    cr1[t] = b;
    memoryBarrierBuffer();
    barrier();
    for (uint s = WG / 2u; s > 0u; s >>= 1u) {
        if (t < s) { cr0[t] += cr0[t + s]; cr1[t] += cr1[t + s]; }
        barrier();
    }
    vec2 r = vec2(cr0[0], cr1[0]);
    barrier();
    return r;
}
#else
vec2 wgReduce2(float a, float b) {
    memoryBarrierBuffer();
    return wgAdd2(a, b);
}
#endif
vec2 partSum(int region, int groups) {
    int t = int(gl_LocalInvocationID.x);
    int o = region * PQ[20];
    float a = 0.0, b = 0.0;
    for (int g = t; g < groups; g += WG) { a += PART[o + 2 * g]; b += PART[o + 2 * g + 1]; }
    return wgReduce2(a, b);
}
void main() {
    if (FL[4] != 0) return;
    int t = int(gl_LocalInvocationID.x);
    int n = pc.x;
    float rz, pap;
    if (pc.w != 0) {   // started right after vertexInit: |b|, the empty-system stop and Ap0 = F A p0 are done here (cgAp0)
        vec2 s1 = partSum(1, pc.y);
        float bn = sqrt(s1.x);
        if (t == 0) { SC[1] = bn; FL[0] = bn > 1e-30 ? 0 : 1; }
        if (!(bn > 1e-30)) return;
        rz = s1.y;
        float c0 = 0.0;
        for (int i = t; i < n; i += WG) {
            vec3 acc = LD3(P, i) * (M[i] * PF[1]);
            for (int k = ROW[i]; k < ROW[i + 1]; ++k) acc += LDM(K, k) * LD3(P, COLI[k]);
            vec3 ap = LDM(FILT, i) * acc;
            ST3(AP, i, ap);
            c0 += dot(LD3(P, i), ap);
        }
        pap = wgReduce2(c0, 0.0).x;
    } else {
        if (FL[0] != 0) return;
        rz = partSum(1, pc.y).y;     // r.z from cgInit
        pap = partSum(0, pc.y).x;    // p.Ap from cgAp0
    }
    float tol = (((pc.w & 2) != 0 && PF[27] > 0.0) ? PF[27] : PF[10]) * SC[1];   // pc.w bit 1: a later Newton iteration (SolverParams::cgToleranceLater)
    for (int it = 0; it < pc.z; ++it) {
        if (!(pap > 0.0)) { if (t == 0) FL[0] = 1; break; }
        float al = rz / pap;
        if (t == 0) FL[2] += 1;
        float a = 0.0, b = 0.0;
        for (int i = t; i < n; i += WG) {
            ST3(DX, i, LD3(DX, i) + LD3(P, i) * al);
            vec3 r = LD3(R, i) - LD3(AP, i) * al;
            vec3 z = LDM(FILT, i) * (LDM(PINV, i) * r);
            ST3(R, i, r); ST3(Z, i, z);
            a += dot(r, r); b += dot(r, z);
        }
        vec2 nw = wgReduce2(a, b);
        if (sqrt(nw.x) <= tol) { if (t == 0) FL[0] = 1; break; }
        float beta = nw.y / rz;
        float c = 0.0;
        for (int i = t; i < n; i += WG) {
            vec3 acc = LD3(Z, i) * (M[i] * PF[1]);
            for (int k = ROW[i]; k < ROW[i + 1]; ++k) acc += LDM(K, k) * LD3(Z, COLI[k]);
            vec3 p = LD3(Z, i) + LD3(P, i) * beta;
            vec3 ap = LDM(FILT, i) * acc + LD3(AP, i) * beta;
            ST3(P, i, p);
            ST3(AP, i, ap);
            c += dot(p, ap);
        }
        pap = wgReduce2(c, 0.0).x;
        rz = nw.y;
    }
}
)GLSL"},
    // The line search in ONE workgroup (lsBegin, energy, lsTrial x trials, lsEnd: 23 dispatches a substep): copy U, the
    // energy at the start, then trial t = backup + 0.5^t dx projected out of the body until its energy is not above the
    // start's (relative slack PF[11]); none accepted: back to the start (FL[3] counts those). pc: x vertices, y items
    // (vertices + triangles + hinges + seam links), z trials, w substep.
    {"lsAll", 1024, R"GLSL(
float lsEnergy() {
    memoryBarrierBuffer();   // the trial positions were written by other threads
    barrier();
    float s = 0.0;
    for (int e = int(gl_LocalInvocationID.x); e < pc.y; e += WG) s += energyItem(e, pc.w);
    memoryBarrierBuffer();
    return wgAdd2(s, 0.0).x;
}
void main() {
    if (FL[4] != 0) return;
    int t = int(gl_LocalInvocationID.x);
    int n = pc.x;
    if (PF[30] > 0.0) {
        float mdx = 0.0;
        for (int i = t; i < n; i += WG) mdx = max(mdx, length(LD3(DX, i)));
        if (wgMax1(mdx) < PF[30]) { if (t == 0) { FL[1] = 1; FL[4] = 1; } return; }
    }
    for (int i = t; i < n; i += WG) ST3(UB, i, LD3(U, i));
    float e0 = lsEnergy();
    bool ok = false;
    for (int tr = 0; tr < pc.z; ++tr) {
        float sc = exp2(-float(tr));
        for (int i = t; i < n; i += WG) {
            vec3 u = LD3(UB, i) + LD3(DX, i) * sc;
            if (PQ[26] == 0 && PQ[19] != 0 && W[i] != 0.0) {
                vec3 nn;
                float d = colEval(LD3(XP, i) + u, bodyShift(i, pc.w), nn) - RAD[i];
                if (d < 0.0) u -= nn * d;
            }
            ST3(U, i, u);
        }
        float e = lsEnergy();
        if (lsAccept(e, e0)) { ok = true; break; }
    }
    if (!ok) {
        for (int i = t; i < n; i += WG) ST3(U, i, LD3(UB, i));
        if (t == 0) FL[3] += 1;
    } else if (PF[30] > 0.0) {
        float mm = 0.0;
        for (int i = t; i < n; i += WG) mm = max(mm, length(LD3(U, i) - LD3(UB, i)));
        if (wgMax1(mm) < PF[30] && t == 0) FL[4] = 1;
    }
    if (t == 0) FL[1] = ok ? 1 : 0;
}
)GLSL"},
    // The strain limit's passes in ONE workgroup (strain x colours x passes: 40 dispatches a substep): the colours in
    // order with a barrier between them, as the CPU's Gauss-Seidel. pc: x colours, y passes; COLS = colour starts.
    {"strainAll", 1024, R"GLSL(
void main() {
    int t = int(gl_LocalInvocationID.x);
    for (int pass = 0; pass < pc.y; ++pass)
        for (int c = 0; c < pc.x; ++c) {
            int e1 = COLS[c + 1];
            for (int e = COLS[c] + t; e < e1; e += WG) {
                int a = EA[e], b = EB[e];
                float wa = W[a], wb = W[b];
                if (wa + wb == 0.0) continue;
                vec3 d = difAt(a, b);
                float l = length(d), lmax = PF[9] * EL0[e];
                if (l <= lmax) continue;
                vec3 cc = d * ((l - lmax) / (l * (wa + wb)));
                ST3(U, a, LD3(U, a) + cc * wa);
                ST3(U, b, LD3(U, b) - cc * wb);
            }
            memoryBarrierBuffer();
            barrier();
        }
}
)GLSL"},
    // predict + fricLag + contact in one dispatch (per vertex, the order of the three kernels): the first thing of a substep.
    {"pre", 64, R"GLSL(
void main() {
    int i = int(gl_GlobalInvocationID.x);
    if (i == 0) FL[4] = 0;
    if (i >= pc.x) return;
    if (PQ[26] != 0) AL[2 * i + 1] = max(PF[36] * max(M[i], 1e-12) * PF[1], PF[37] * VSTF[i]);
    if (PQ[17] != 0) {   // fricLag: the normal force and normal of the end of the previous substep
        float lam = PQ[26] != 0 ? AL[2 * i] : max(RF[i], 0.0);
        float now = (W[i] != 0.0 && (PQ[26] != 0 || CPHI[i] < 1e29)) ? lam * MUK[i] : 0.0;
        if (PF[28] > 1.5) now = 0.0;
        else if (PF[28] > 0.5) now *= PF[29];
        FLAM[i] = now;
        ST3(FN, i, LD3(CN, i));
    }
    if (W[i] == 0.0) { ST3(V, i, vec3(0.0)); ST3(U, i, vec3(0.0)); ST3(UT, i, vec3(0.0)); CPHI[i] = 1e30; return; }
    float h = PF[0];
    vec3 v = LD3(V, i) * exp(-DAMP[i] * h) + vec3(PF[2], PF[3], PF[4]) * h;
    ST3(V, i, v);
    ST3(UT, i, v * h);
    ST3(U, i, v * h);
    if (PQ[19] == 0) { CPHI[i] = 1e30; return; }
    vec3 n;
    float d = colEval(posAt(i), bodyShift(i, pc.w), n) - RAD[i];
    if (PQ[26] == 0 && d < 0.0) { ST3(U, i, LD3(U, i) - n * d); d = 0.0; }
    ST3(CN, i, n);
    CPHI[i] = d;
}
)GLSL"},
    // vertex + cgInit in one dispatch: the right-hand side, the hold filter (or contactAL), then the CG start (per vertex, then the sums)
    {"vertexInit", 64, R"GLSL(
void main() {
    if (FL[4] != 0) return;
    int i = int(gl_GlobalInvocationID.x);
    float sa = 0.0, sb = 0.0;
    if (i < pc.x) {
        vec3 g = vec3(0.0);
        for (int q = GST[i]; q < GST[i + 1]; ++q) g += LD3(GS, GIT[q]);
        int dk = DIAG[i];
        mat3 dblk = LDM(K, dk);
        bool dmod = false;
        bool al = PQ[26] != 0 && PQ[19] != 0 && W[i] != 0.0;
        float fAl = al ? (AL[2 * i] - AL[2 * i + 1] * CPHI[i]) : 0.0;
        if (PQ[17] != 0) {
            FON[i] = 0;
            bool touching = al ? (fAl > 0.0) : (CPHI[i] < PF[6]);
            if (FLAM[i] > 0.0 && touching) {
                FON[i] = 1;
                vec3 n = LD3(FN, i);
                vec3 u = LD3(U, i) - (PQ[16] != 0 ? LD3(MOT, i) * PF[8] : vec3(0.0));
                u -= n * dot(u, n);
                float y = length(u), eps = PF[7];
                float s = y > 1e-20 ? fr1(y, eps) / y : 2.0 / eps;
                g += u * (FLAM[i] * s);
                dblk += (FLAM[i] * s) * (mat3(1.0) - outerProduct(n, n));
                dmod = true;
            }
        }
        if (al && fAl > 0.0) {
            vec3 n = LD3(CN, i);
            g -= n * fAl;
            float kn = AL[2 * i + 1];
            if (PF[38] > 0.0) {
                vec3 urel = LD3(U, i) - (PQ[16] != 0 ? LD3(MOT, i) * PF[8] : vec3(0.0));
                float dn = dot(urel, n);
                float kd = PF[38] * AL[2 * i + 1];
                g += n * (kd * dn);
                kn += kd;
            }
            dblk += kn * outerProduct(n, n);
            dmod = true;
        }
        if (dmod) STM(K, dk, dblk);
        vec3 rhs = W[i] == 0.0 ? vec3(0.0) : -((LD3(U, i) - LD3(UT, i)) * (M[i] * PF[1]) + g);
        mat3 f = mat3(0.0);
        bool act = false;
        if (W[i] != 0.0) {
            f = mat3(1.0);
            if (!al) {
                vec3 n = LD3(CN, i);
                if (CPHI[i] < PF[6] && dot(rhs, n) < 0.0) { f -= outerProduct(n, n); act = true; }
            }
        }
        STM(FILT, i, f);
        RF[i] = al ? max(0.0, fAl) : (act ? -dot(rhs, LD3(CN, i)) : 0.0);
        ST3(RHS, i, rhs);
        // cgInit: exact tangent-subspace block-Jacobi pseudoinverse (F D F + (I - F))^-1, r = F b, z = F P r, p = z, x = 0
        mat3 df = dblk + mat3(M[i] * PF[1]);
        mat3 pi = inv3(f * df * f + (mat3(1.0) - f));
        STM(PINV, i, pi);
        vec3 r = f * rhs;
        vec3 z = f * (pi * r);
        ST3(R, i, r); ST3(Z, i, z); ST3(P, i, z); ST3(DX, i, vec3(0.0));
        sa = dot(r, r); sb = dot(r, z);
    }
    wgSum2(1, sa, sb);
}
)GLSL"},
    // saveU + body + velocity in one dispatch (no self collision between them)
    {"post", 64, R"GLSL(
void main() {
    int i = int(gl_GlobalInvocationID.x);
    if (i >= pc.x) return;
    if (PQ[24] == 1 || (PQ[24] == 2 && KNIT[i] == 0.0)) ST3(USOL, i, LD3(U, i));
    if (PQ[26] == 0 && !(PQ[19] == 0 || PQ[18] == 0 || W[i] == 0.0)) {
        vec3 n;
        float d = colEval(posAt(i), bodyShift(i, pc.w), n) - RAD[i];
        if (d < 0.0) ST3(U, i, LD3(U, i) - n * d);
    }
    if (W[i] == 0.0) return;
    vec3 u = LD3(U, i);
    vec3 v = u / PF[0];
    if (PQ[24] != 0) {
        vec3 us = LD3(USOL, i);
        vec3 c = u - us;
        float cl = length(c);
        v = us / PF[0];
        if (cl > 1e-11) {
            vec3 dir = c / cl;
            float approach = max(0.0, -dot(v, dir));
            v += dir * min(cl / PF[0], approach);
        }
    }
    float sp = length(v);
    if (sp > 50.0) v *= 50.0 / sp;
    if (PF[28] > 0.5) v = vec3(0.0);
    ST3(V, i, v);
    ST3(XP, i, LD3(XP, i) + u);
    ST3(U, i, vec3(0.0));
}
)GLSL"},
    {"lsBegin", 64, R"GLSL(
void main() {
    if (FL[4] != 0) return;
    int i = int(gl_GlobalInvocationID.x);
    if (i == 0) FL[1] = 0;
    if (i >= pc.x) return;
    ST3(UB, i, LD3(U, i));
}
)GLSL"},
    // variational energy (variationalEnergy + frictionEnergy + contactAL), partial sums into region pc.y (3: before the line search,
    // 4-5: trials); items: vertices, triangles, hinges, seam links
    {"energy", 64, R"GLSL(
void main() {
    if (FL[4] != 0) return;
    if (pc.y != 3 && FL[1] != 0) return;
    int e = int(gl_GlobalInvocationID.x);
    float en = e < pc.x ? energyItem(e, pc.w) : 0.0;
    wgSum2(pc.y, en, 0.0);
}
)GLSL"},
    // trial pc.y of the line search (pc.z workgroups of energy sums): accept the previous trial if its energy is not above
    // the start; else x = backup + 0.5^trial dx, projected out of the body
    {"lsTrial", 64, R"GLSL(
void main() {
    if (FL[4] != 0 || FL[1] != 0) return;
    int i = int(gl_GlobalInvocationID.x);
    int t = pc.y;
    if (t > 0) {
        float e0 = sumPart(3, pc.z).x;
        float e = sumPart(4 + ((t - 1) & 1), pc.z).x;
        if (lsAccept(e, e0)) { if (i == 0) FL[1] = 1; return; }
    }
    if (i >= pc.x) return;
    vec3 u = LD3(UB, i) + LD3(DX, i) * exp2(-float(t));
    if (PQ[26] == 0 && PQ[19] != 0 && W[i] != 0.0) {
        vec3 n;
        float d = colEval(LD3(XP, i) + u, bodyShift(i, pc.w), n) - RAD[i];
        if (d < 0.0) u -= n * d;
    }
    ST3(U, i, u);
}
)GLSL"},
    // after the last trial pc.y: keep it if accepted, else go back to the start of the line search
    {"lsEnd", 64, R"GLSL(
void main() {
    if (FL[4] != 0 || FL[1] != 0) return;
    int i = int(gl_GlobalInvocationID.x);
    float e0 = sumPart(3, pc.z).x;
    float e = sumPart(4 + (pc.y & 1), pc.z).x;
    if (lsAccept(e, e0)) { if (i == 0) FL[1] = 1; return; }
    if (i == 0) FL[3] += 1;
    if (i >= pc.x) return;
    ST3(U, i, LD3(UB, i));
}
)GLSL"},
    // one colour of strain-limit edges (limitStrain): pc.x edges from pc.y
    {"strain", 64, R"GLSL(
void main() {
    int k = int(gl_GlobalInvocationID.x);
    if (k >= pc.x) return;
    int e = pc.y + k;
    int a = EA[e], b = EB[e];
    float wa = W[a], wb = W[b];
    if (wa + wb == 0.0) return;
    vec3 d = difAt(a, b);
    float l = length(d), lmax = PF[9] * EL0[e];
    if (l <= lmax) return;
    vec3 c = d * ((l - lmax) / (l * (wa + wb)));
    ST3(U, a, LD3(U, a) + c * wa);
    ST3(U, b, LD3(U, b) - c * wb);
}
)GLSL"},
    // push-out after the solve (solveBody; friction mode 2 is inside the solve)
    {"body", 64, R"GLSL(
void main() {
    int i = int(gl_GlobalInvocationID.x);
    if (i >= pc.x || PQ[19] == 0 || PQ[18] == 0 || W[i] == 0.0) return;
    vec3 n;
    float d = colEval(posAt(i), bodyShift(i, pc.w), n) - RAD[i];
    if (d < 0.0) ST3(U, i, LD3(U, i) - n * d);
}
)GLSL"},
    // self collision (solveSelfCollision), Jacobi form: triangles are counted into the hash cells their padded box covers,
    // the counts scanned to starts, the triangles filled in; then every vertex tests the triangles of its own cell and
    // adds its corrections (and the triangle corners') into fixed-point accumulators (1e-9 m units); selfApply moves each
    // vertex by the average of what it received. Detect + apply run in rounds (selfRounds) on the same hash. The CPU
    // applies the same corrections one at a time (Gauss-Seidel).
    {"selfClear", 64, R"GLSL(
void main() {
    int i = int(gl_GlobalInvocationID.x);
    if (i >= pc.x) return;
    if (i <= PQ[22]) HCNT[i] = 0;
    if (i < PQ[0]) { ACC[4 * i] = 0; ACC[4 * i + 1] = 0; ACC[4 * i + 2] = 0; ACC[4 * i + 3] = 0; }
}
)GLSL"},
    {"selfCount", 64, R"GLSL(
void main() {
    int t = int(gl_GlobalInvocationID.x);
    if (t >= pc.x) return;
    int ta = TRI[3 * t], tb = TRI[3 * t + 1], tc = TRI[3 * t + 2];
    vec3 a = posAt(ta), b = posAt(tb), c = posAt(tc);
    vec3 a0 = LD3(XP, ta), b0 = LD3(XP, tb), c0 = LD3(XP, tc);
    vec3 mn = min(min(a, min(b, c)), min(a0, min(b0, c0)));
    vec3 mx = max(max(a, max(b, c)), max(a0, max(b0, c0)));
    float pad = PF[23], inv = PF[22];
    ivec3 lo = ivec3(floor((mn - pad) * inv)), hi = ivec3(floor((mx + pad) * inv));
    ivec3 ext = hi - lo + 1;
    if (ext.x * ext.y * ext.z > 27) return;  // a diverged triangle (the CPU skips them too)
    uint mask = uint(PQ[22] - 1);
    for (int x = lo.x; x <= hi.x; ++x)
        for (int y = lo.y; y <= hi.y; ++y)
            for (int z = lo.z; z <= hi.z; ++z)
                atomicAdd(HCNT[int(((uint(x) * 73856093u) ^ (uint(y) * 19349663u) ^ (uint(z) * 83492791u)) & mask)], 1);
}
)GLSL"},
    // exclusive scan of the counts (one workgroup): starts and fill cursors
    {"selfScan", 64, R"GLSL(
shared int part[64];
void main() {
    int t = int(gl_LocalInvocationID.x);
    int n = PQ[22];
    int chunk = (n + 63) / 64;
    int b = t * chunk, e = min(n, b + chunk);
    int s = 0;
    for (int k = b; k < e; ++k) s += HCNT[k];
    part[t] = s;
    barrier();
    if (t == 0) {
        int run = 0;
        for (int k = 0; k < 64; ++k) { int v = part[k]; part[k] = run; run += v; }
        HST[n] = run;
    }
    barrier();
    int run = part[t];
    for (int k = b; k < e; ++k) { HST[k] = run; HCUR[k] = run; run += HCNT[k]; }
}
)GLSL"},
    {"selfFill", 64, R"GLSL(
void main() {
    int t = int(gl_GlobalInvocationID.x);
    if (t >= pc.x) return;
    int ta = TRI[3 * t], tb = TRI[3 * t + 1], tc = TRI[3 * t + 2];
    vec3 a = posAt(ta), b = posAt(tb), c = posAt(tc);
    vec3 a0 = LD3(XP, ta), b0 = LD3(XP, tb), c0 = LD3(XP, tc);
    vec3 mn = min(min(a, min(b, c)), min(a0, min(b0, c0)));
    vec3 mx = max(max(a, max(b, c)), max(a0, max(b0, c0)));
    float pad = PF[23], inv = PF[22];
    ivec3 lo = ivec3(floor((mn - pad) * inv)), hi = ivec3(floor((mx + pad) * inv));
    ivec3 ext = hi - lo + 1;
    if (ext.x * ext.y * ext.z > 27) return;
    uint mask = uint(PQ[22] - 1);
    for (int x = lo.x; x <= hi.x; ++x)
        for (int y = lo.y; y <= hi.y; ++y)
            for (int z = lo.z; z <= hi.z; ++z) {
                int slot = atomicAdd(HCUR[int(((uint(x) * 73856093u) ^ (uint(y) * 19349663u) ^ (uint(z) * 83492791u)) & mask)], 1);
                if (slot < PQ[23]) HITEM[slot] = t;
            }
}
)GLSL"},
    {"selfDetect", 64, R"GLSL(
// closest point on triangle (a, b, c) to the origin (Ericson 5.1.5, as closestOnTriangle), barycentrics in bc
vec3 closest0(vec3 a, vec3 b, vec3 c, out vec3 bc) {
    vec3 ab = b - a, ac = c - a, ap = -a;
    float d1 = dot(ab, ap), d2 = dot(ac, ap);
    if (d1 <= 0.0 && d2 <= 0.0) { bc = vec3(1, 0, 0); return a; }
    vec3 bp = -b;
    float d3 = dot(ab, bp), d4 = dot(ac, bp);
    if (d3 >= 0.0 && d4 <= d3) { bc = vec3(0, 1, 0); return b; }
    float vc = d1 * d4 - d3 * d2;
    if (vc <= 0.0 && d1 >= 0.0 && d3 <= 0.0) { float v = d1 / (d1 - d3); bc = vec3(1.0 - v, v, 0); return a + ab * v; }
    vec3 cp = -c;
    float d5 = dot(ab, cp), d6 = dot(ac, cp);
    if (d6 >= 0.0 && d5 <= d6) { bc = vec3(0, 0, 1); return c; }
    float vb = d5 * d2 - d1 * d6;
    if (vb <= 0.0 && d2 >= 0.0 && d6 <= 0.0) { float w = d2 / (d2 - d6); bc = vec3(1.0 - w, 0, w); return a + ac * w; }
    float va = d3 * d6 - d5 * d4;
    if (va <= 0.0 && (d4 - d3) >= 0.0 && (d5 - d6) >= 0.0) { float w = (d4 - d3) / ((d4 - d3) + (d5 - d6)); bc = vec3(0, 1.0 - w, w); return b + (c - b) * w; }
    float den = 1.0 / (va + vb + vc);
    float v = vb * den, w = vc * den;
    bc = vec3(1.0 - v - w, v, w);
    return a + ab * v + ac * w;
}
void push(int k, vec3 d) {
    ivec3 q = ivec3(round(d * 1e9));
    atomicAdd(ACC[4 * k], q.x); atomicAdd(ACC[4 * k + 1], q.y); atomicAdd(ACC[4 * k + 2], q.z); atomicAdd(ACC[4 * k + 3], 1);
}
void main() {
    int i = int(gl_GlobalInvocationID.x);
    if (i >= pc.x) return;
    float th = PF[23];
    vec3 pi = posAt(i);
    ivec3 cl = ivec3(floor(pi * PF[22]));
    uint mask = uint(PQ[22] - 1);
    int key = int(((uint(cl.x) * 73856093u) ^ (uint(cl.y) * 19349663u) ^ (uint(cl.z) * 83492791u)) & mask);
    int qe = min(HST[key + 1], PQ[23]);
    for (int q = HST[key]; q < qe; ++q) {
        int t = HITEM[q];
        int ta = TRI[3 * t], tb = TRI[3 * t + 1], tc = TRI[3 * t + 2];
        if (ta == i || tb == i || tc == i) continue;
        // corners relative to the vertex (differences of positions taken in parts, see difAt)
        vec3 a = difAt(i, ta), b = difAt(i, tb), c = difAt(i, tc);
        vec3 bc;
        vec3 cq = closest0(a, b, c, bc);
        vec3 diff = -cq;
        float dist = length(diff);
        bool interior = bc.x > 1e-6 && bc.y > 1e-6 && bc.z > 1e-6;
        if (dist >= th && !(interior && dist < 0.025)) continue;
        float wp = W[i], wa = W[ta], wb = W[tb], wc = W[tc];
        float den = wp + bc.x * bc.x * wa + bc.y * bc.y * wb + bc.z * bc.z * wc;
        if (den <= 0.0) continue;
        bool excluded = false;
        for (int k = NCS[i]; k < NCS[i + 1]; ++k) if (NCT[k] == t) { excluded = true; break; }
        if (excluded) continue;
        vec3 n;
        float amount;
        if (interior) {
            vec3 cr = cross(b - a, c - a);
            if (dot(cr, cr) == 0.0) continue;
            n = normalize(cr);
            float s = dot(diff, n);
            // which side the vertex was on at the start of the substep: keep it there (also catches anti-tunneling crossings > th)
            vec3 xa = LD3(XP, ta) - LD3(XP, i), xb = LD3(XP, tb) - LD3(XP, i), xc = LD3(XP, tc) - LD3(XP, i);
            vec3 crp = cross(xb - xa, xc - xa);
            if (dot(crp, crp) == 0.0) continue;
            vec3 np = normalize(crp);
            vec3 qp = xa * bc.x + xb * bc.y + xc * bc.z;
            float s0 = dot(-qp, np);
            float side = s0 >= 0.0 ? 1.0 : -1.0;
            bool crossed = (s0 * s <= 0.0) && (abs(s0) < 0.025);
            if (!crossed && dist >= th) continue;
            if (side * s >= th) continue;
            amount = side * th - s;
        } else {
            if (dist < 1e-12) continue;
            n = diff / dist;
            amount = th - dist;
        }
        float lam = amount / den;
        vec3 ci = n * (wp * lam), ca = -n * (bc.x * wa * lam), cb = -n * (bc.y * wb * lam), cc = -n * (bc.z * wc * lam);
        if (PF[25] > 0.0) {
            // Coulomb friction between the layers (as the CPU): the relative tangential motion of the vertex and the contact
            // point over the substep so far (U) is cut to mu * push. Added to the same push, so the averaging count is unchanged.
            vec3 rel = LD3(U, i) - (LD3(U, ta) * bc.x + LD3(U, tb) * bc.y + LD3(U, tc) * bc.z);
            rel -= n * dot(rel, n);
            float rl = length(rel);
            if (rl > 1e-11) {
                float k = min(1.0, PF[25] * abs(amount) / rl) / den;
                ci -= rel * (wp * k); ca += rel * (bc.x * wa * k); cb += rel * (bc.y * wb * k); cc += rel * (bc.z * wc * k);
            }
        }
        if (wp > 0.0) push(i, ci);
        if (wa > 0.0) push(ta, ca);
        if (wb > 0.0) push(tb, cb);
        if (wc > 0.0) push(tc, cc);
    }
}
)GLSL"},
    // Edge-Edge self collision (Ericson 5.1.9) using the already-built triangle hash: stops ribbons/sashes/lapels from slicing between vertices on coarse meshes!
    {"selfEdge", 64, R"GLSL(
void segSeg(vec3 p1, vec3 q1, vec3 p2, vec3 q2, out float s, out float t) {
    vec3 d1 = q1 - p1, d2 = q2 - p2, r = p1 - p2;
    float a = dot(d1, d1), e = dot(d2, d2), f = dot(d2, r);
    if (a <= 1e-12 && e <= 1e-12) { s = 0.0; t = 0.0; return; }
    if (a <= 1e-12) { s = 0.0; t = clamp(f / e, 0.0, 1.0); return; }
    float c = dot(d1, r);
    if (e <= 1e-12) { t = 0.0; s = clamp(-c / a, 0.0, 1.0); return; }
    float b = dot(d1, d2);
    float denom = a * e - b * b;
    s = denom != 0.0 ? clamp((b * f - c * e) / denom, 0.0, 1.0) : 0.0;
    t = (b * s + f) / e;
    if (t < 0.0) { t = 0.0; s = clamp(-c / a, 0.0, 1.0); }
    else if (t > 1.0) { t = 1.0; s = clamp((b - c) / a, 0.0, 1.0); }
}
void pushE(int k, vec3 d) {
    ivec3 q = ivec3(clamp(round(d * 1e9), vec3(-2e9), vec3(2e9)));
    atomicAdd(ACC[4 * k], q.x); atomicAdd(ACC[4 * k + 1], q.y); atomicAdd(ACC[4 * k + 2], q.z); atomicAdd(ACC[4 * k + 3], 1);
}
void main() {
    int e = int(gl_GlobalInvocationID.x);
    if (e >= pc.x) return;
    int ea = EA[e], eb = EB[e];
    float wa = W[ea], wb = W[eb];
    if (wa + wb == 0.0) return;
    float th = PF[23];
    vec3 pa = posAt(ea), pb = posAt(eb);
    vec3 mid = 0.5 * (pa + pb);
    float pad = max(th, 0.012);
    vec3 emin = min(pa, pb) - pad, emax = max(pa, pb) + pad;
    ivec3 cl = ivec3(floor(mid * PF[22]));
    uint mask = uint(PQ[22] - 1);
    int key = int(((uint(cl.x) * 73856093u) ^ (uint(cl.y) * 19349663u) ^ (uint(cl.z) * 83492791u)) & mask);
    int qe = min(HST[key + 1], PQ[23]);
    vec3 xa = LD3(XP, ea), xb = LD3(XP, eb);
    for (int q = HST[key]; q < qe; ++q) {
        int t = HITEM[q];
        int tri[3] = int[3](TRI[3 * t], TRI[3 * t + 1], TRI[3 * t + 2]);
        if (tri[0] == ea || tri[1] == ea || tri[2] == ea || tri[0] == eb || tri[1] == eb || tri[2] == eb) continue;
        vec3 tp[3] = vec3[3](posAt(tri[0]), posAt(tri[1]), posAt(tri[2]));
        vec3 tmin = min(tp[0], min(tp[1], tp[2])), tmax = max(tp[0], max(tp[1], tp[2]));
        if (tmax.x < emin.x || tmin.x > emax.x || tmax.y < emin.y || tmin.y > emax.y || tmax.z < emin.z || tmin.z > emax.z) continue;
        bool excl = false;
        for (int k = NCS[ea]; k < NCS[ea + 1]; ++k) if (NCT[k] == t) { excl = true; break; }
        if (!excl) for (int k = NCS[eb]; k < NCS[eb + 1]; ++k) if (NCT[k] == t) { excl = true; break; }
        if (excl) continue;
        for (int ei = 0; ei < 3; ++ei) {
            int j1 = (ei + 1) % 3;
            int c0 = tri[ei], c1 = tri[j1];
            if (min(ea, eb) >= min(c0, c1)) continue;  // test each edge pair canonically once
            float wc0 = W[c0], wc1 = W[c1];
            vec3 pc0 = tp[ei], pc1 = tp[j1];
            float s, u;
            segSeg(pa, pb, pc0, pc1, s, u);
            if (s < 0.02 || s > 0.98 || u < 0.02 || u > 0.98) continue;  // endpoints are handled by vertex-triangle selfDetect
            vec3 diff = (pa + (pb - pa) * s) - (pc0 + (pc1 - pc0) * u);
            float dist = length(diff);
            if (dist >= pad) continue;
            vec3 diff0 = (xa + (xb - xa) * s) - (LD3(XP, c0) + (LD3(XP, c1) - LD3(XP, c0)) * u);
            float d0l = length(diff0);
            bool crossed = (d0l > 1e-7 && d0l < 0.012 && dist < 0.012 && dot(diff, diff0) < 0.0);
            if (!crossed && dist >= th) continue;
            vec3 n;
            float amount;
            if (crossed) {
                n = diff0 / d0l;
                amount = th - dot(diff, n);
            } else {
                if (dist < 1e-12) {
                    if (d0l < 1e-12) continue;
                    n = diff0 / d0l;
                    amount = th;
                } else {
                    n = diff / dist;
                    if (d0l > 1e-7 && dot(n, diff0) < 0.0) { n = -n; amount = th + dist; }
                    else amount = th - dist;
                }
            }
            if (amount <= 0.0) continue;
            float sa = 1.0 - s, sb = s, sc0 = 1.0 - u, sc1 = u;
            float den = sa * sa * wa + sb * sb * wb + sc0 * sc0 * wc0 + sc1 * sc1 * wc1;
            if (den <= 0.0) continue;
            float lam = amount / den;
            vec3 ca = n * (sa * wa * lam), cb = n * (sb * wb * lam);
            vec3 cc0 = -n * (sc0 * wc0 * lam), cc1 = -n * (sc1 * wc1 * lam);
            if (PF[25] > 0.0) {
                vec3 rel = (LD3(U, ea) * sa + LD3(U, eb) * sb) - (LD3(U, c0) * sc0 + LD3(U, c1) * sc1);
                rel -= n * dot(rel, n);
                float rl = length(rel);
                if (rl > 1e-11) {
                    float kf = min(1.0, PF[25] * amount / rl) / den;
                    ca -= rel * (sa * wa * kf); cb -= rel * (sb * wb * kf);
                    cc0 += rel * (sc0 * wc0 * kf); cc1 += rel * (sc1 * wc1 * kf);
                }
            }
            if (wa > 0.0) pushE(ea, ca);
            if (wb > 0.0) pushE(eb, cb);
            if (wc0 > 0.0) pushE(c0, cc0);
            if (wc1 > 0.0) pushE(c1, cc1);
        }
    }
}
)GLSL"},
    // each vertex moves by the average correction it received, the accumulators are cleared for the next round
    {"selfApply", 64, R"GLSL(
void main() {
    int i = int(gl_GlobalInvocationID.x);
    if (i >= pc.x) return;
    int cnt = ACC[4 * i + 3];
    if (cnt == 0) return;
    vec3 d = vec3(float(ACC[4 * i]), float(ACC[4 * i + 1]), float(ACC[4 * i + 2])) * (1e-9 / float(cnt));
    ST3(U, i, LD3(U, i) + d);
    ACC[4 * i] = 0; ACC[4 * i + 1] = 0; ACC[4 * i + 2] = 0; ACC[4 * i + 3] = 0;
}
)GLSL"},
    // the displacement as the solve left it, before the body push-out and the self collision (contact velocity filter)
    {"saveU", 64, R"GLSL(
void main() {
    int i = int(gl_GlobalInvocationID.x);
    if (i >= pc.x) return;
    if (PQ[24] == 2 && KNIT[i] != 0.0) return;   // a knit vertex keeps the solve from before the strain limit (saveU0)
    ST3(USOL, i, LD3(U, i));
}
)GLSL"},
    // the same before the strain limit: knit vertices' reference of the contact velocity filter (SolverParams::cvfKnit)
    {"saveU0", 64, R"GLSL(
void main() {
    int i = int(gl_GlobalInvocationID.x);
    if (i >= pc.x) return;
    ST3(USOL, i, LD3(U, i));
}
)GLSL"},
    // velocity from the substep's displacement (with the 50 m/s guard), then the displacement goes into the position.
    // Contact velocity filter (SolverParams::contactVelocityFilter): the velocity of the solve plus only as much of the
    // projections' push as cancels the approach along it, so a depenetration does not become a rebound.
    {"velocity", 64, R"GLSL(
void main() {
    int i = int(gl_GlobalInvocationID.x);
    if (i >= pc.x || W[i] == 0.0) return;
    vec3 u = LD3(U, i);
    vec3 v = u / PF[0];
    if (PQ[24] != 0) {
        vec3 us = LD3(USOL, i);
        vec3 c = u - us;
        float cl = length(c);
        v = us / PF[0];
        if (cl > 1e-11) {
            vec3 dir = c / cl;
            float approach = max(0.0, -dot(v, dir));
            v += dir * min(cl / PF[0], approach);
        }
    }
    float sp = length(v);
    if (sp > 50.0) v *= 50.0 / sp;
    if (PF[28] > 0.5) v = vec3(0.0);   // asleep (SolverParams::sleepStep): the velocity is dropped after every substep
    ST3(V, i, v);
    ST3(XP, i, LD3(XP, i) + u);
    ST3(U, i, vec3(0.0));
}
)GLSL"},
    // contactAL: PHR multiplier update after Newton solve (lambda <- max(0, lambda - rho * g))
    {"alUpdate", 64, R"GLSL(
void main() {
    int i = int(gl_GlobalInvocationID.x);
    if (i >= pc.x) return;
    if (W[i] == 0.0 || PQ[19] == 0) { AL[2 * i] = 0.0; RF[i] = 0.0; CPHI[i] = 1e30; return; }
    vec3 n;
    float g = colEval(posAt(i), bodyShift(i, pc.w), n) - RAD[i];
    float lam = max(0.0, AL[2 * i] - AL[2 * i + 1] * g);
    AL[2 * i] = lam;
    RF[i] = lam;
    CPHI[i] = g;
    ST3(CN, i, n);
}
)GLSL"},
    // ---- Two-level AMG preconditioner kernels (cloth_amg.cpp) ----
    // Gather exact Galerkin coarse operator A_c = P^T (F A F) P into AMGK
    {"amgAsm", 64, R"GLSL(
void main() {
    if (FL[4] != 0) return;
    int cb = int(gl_GlobalInvocationID.x);
    if (cb >= pc.x) return;
    mat3 acc = mat3(0.0);
    bool useFilt = PQ[26] == 0;
    for (int q = AMGCBS[cb]; q < AMGCBS[cb + 1]; ++q) {
        int fk = AMGCBF[q], i = AMGCBR[q], j = AMGCBC[q];
        float wt = AMGCBW[q];
        mat3 B = LDM(K, fk);
        if (i == j) B += mat3(M[i] * PF[1]);
        if (useFilt) B = LDM(FILT, i) * B * LDM(FILT, j);
        acc += B * wt;
    }
    STM(AMGK, cb, acc);
}
)GLSL"},
    // Regularize coarse diagonal and invert 3x3 blocks for coarse block-Jacobi PCG
    {"amgPinv", 64, R"GLSL(
void main() {
    if (FL[4] != 0) return;
    int I = int(gl_GlobalInvocationID.x);
    if (I >= pc.x) return;
    int dk = AMGCDIAG[I];
    mat3 D = LDM(AMGK, dk);
    float tr = (D[0][0] + D[1][1] + D[2][2]) / 3.0;
    float reg = max(1e-6, 1e-4 * tr);
    D += mat3(reg);
    STM(AMGK, dk, D);
    STM(AMGPINV, I, inv3(D));
}
)GLSL"},
    // Start of AMG V-cycle: check residual norm (set SC[1]/FL[0] on init, or check tol in loop) and apply pre-smooth 1 from 0
    // pc.x = N, pc.y = gN, pc.z = checkReg | (isInit ? 128 : 0), pc.w = nit > 0 ? 1 : 0
    {"amgSmooth0", 64, R"GLSL(
void main() {
    if (FL[4] != 0) return;
    int i = int(gl_GlobalInvocationID.x);
    int reg = pc.z & 127;
    bool isInit = (pc.z & 128) != 0;
    if (!isInit && FL[0] != 0) return;
    vec2 s = sumPart(reg, pc.y);
    float rn = sqrt(s.x);
    if (isInit) {
        if (i == 0) { SC[1] = rn; SC[2] = 1.0; FL[0] = rn > 1e-30 ? 0 : 1; }
        if (!(rn > 1e-30)) return;
    } else {
        if (i == 0) SC[2] = rn / max(SC[1], 1e-30);
        float tol = ((pc.w != 0 && PF[27] > 0.0) ? PF[27] : PF[10]) * SC[1];
        if (rn <= tol) { if (i == 0) FL[0] = 1; return; }
    }
    if (i >= pc.x) return;
    float w0 = PQ[30] >= 3 ? 0.28 : PF[39];
    vec3 z = LDM(FILT, i) * (LDM(PINV, i) * LD3(R, i) * w0);
    ST3(Z, i, z);
}
)GLSL"},
    // Fine residual AMGT = R - F A Z. When pc.z != 0, also checks CG convergence from PART[pc.z] (fusing amgSmooth0 out of the CG loop!).
    {"amgRes", 64, R"GLSL(
void main() {
    if (FL[4] != 0 || FL[0] != 0) return;
    int i = int(gl_GlobalInvocationID.x);
    if (pc.z != 0) {
        vec2 s = sumPart(pc.z, pc.y);
        float rn = sqrt(s.x);
        if (i == 0) SC[2] = rn / max(SC[1], 1e-30);
        float tol = ((pc.w != 0 && PF[27] > 0.0) ? PF[27] : PF[10]) * SC[1];
        if (rn <= tol) { if (i == 0) FL[0] = 1; return; }
    }
    if (i >= pc.x) return;
    vec3 acc = LD3(Z, i) * (M[i] * PF[1]);
    for (int k = ROW[i]; k < ROW[i + 1]; ++k) acc += LDM(K, k) * LD3(Z, COLI[k]);
    ST3(AMGT, i, LD3(R, i) - LDM(FILT, i) * acc);
}
)GLSL"},
    // Fine smoother update: pc.z == 0 -> Z += w * F * PINV * AMGT; pc.z == 1 -> AMGT = Z + w * F * PINV * AMGT (feeds race-free amgPost)
    {"amgStep", 64, R"GLSL(
void main() {
    if (FL[4] != 0 || FL[0] != 0) return;
    int i = int(gl_GlobalInvocationID.x);
    if (i >= pc.x) return;
    float w = float(pc.y) * 1e-4;
    vec3 z = LD3(Z, i) + LDM(FILT, i) * (LDM(PINV, i) * LD3(AMGT, i) * w);
    if (pc.z != 0) { ST3(AMGT, i, z); }
    else { ST3(Z, i, z); }
}
)GLSL"},
    // Fused restriction (rc = P^T src) + coarse block-Jacobi PCG in ONE compact 128-thread workgroup (4 subgroups on M3!)
    // pc.z == 0: restrict from AMGT (V-cycle); pc.z != 0: check convergence from PART[pc.z] and restrict directly from R (Additive AMG!)
    // Fast path when nc <= WG (128): holds ce, cr, cp, pinv in registers and only sP[128] in threadgroup shared memory (zero global CG traffic!).
    {"amgCoarse", 128, R"GLSL(
shared vec3 sP[WG];
void main() {
    if (FL[4] != 0) return;
    int t = int(gl_LocalInvocationID.x);
    int nc = pc.x;
    bool addMode = pc.z != 0;
    if (addMode) {
        int reg = pc.z & 127;
        bool isInit = (pc.z & 128) != 0;
        if (!isInit && FL[0] != 0) return;
        int o = reg * PQ[20];
        float sx = 0.0;
        for (int g = t; g < pc.y; g += WG) sx += PART[o + 2 * g];
        float rn = sqrt(wgAdd2(sx, 0.0).x);
        if (isInit) {
            if (t == 0) { SC[1] = rn; SC[2] = 1.0; FL[0] = rn > 1e-30 ? 0 : 1; }
            if (!(rn > 1e-30)) return;
        } else {
            if (t == 0) SC[2] = rn / max(SC[1], 1e-30);
            float tol = ((pc.w != 0 && PF[27] > 0.0) ? PF[27] : PF[10]) * SC[1];
            if (rn <= tol) { if (t == 0) FL[0] = 1; return; }
        }
    } else if (FL[0] != 0) {
        return;
    }
    if (nc <= WG) {
        vec3 ce = vec3(0.0), cr = vec3(0.0), cp = vec3(0.0);
        mat3 pinv = mat3(0.0);
        float b2 = 0.0, rz = 0.0;
        if (t < nc) {
            if (addMode) {
                for (int q = AMGRS[t]; q < AMGRS[t + 1]; ++q) cr += LD3(R, AMGRF[q]) * AMGRW[q];
            } else {
                for (int q = AMGRS[t]; q < AMGRS[t + 1]; ++q) cr += LD3(AMGT, AMGRF[q]) * AMGRW[q];
            }
            pinv = LDM(AMGPINV, t);
            cp = pinv * cr;
            b2 = dot(cr, cr);
            rz = dot(cr, cp);
        }
        vec2 s0 = wgAdd2(b2, rz);
        if (!(s0.x > 1e-30)) {
            if (t < nc) { ST3(AMGE, t, vec3(0.0)); }
            return;
        }
        float tol2 = 1e-6 * s0.x;
        rz = s0.y;
        int r0 = t < nc ? AMGCROW[t] : 0;
        int r1 = t < nc ? AMGCROW[t + 1] : 0;
        for (int it = 0; it < PQ[29]; ++it) {
            sP[t] = cp;
            barrier();
            vec3 cap = vec3(0.0);
            float pap = 0.0;
            if (t < nc) {
                for (int k = r0; k < r1; ++k) cap += LDM(AMGK, k) * sP[AMGCCOL[k]];
                pap = dot(cp, cap);
            }
            pap = wgAdd2(pap, 0.0).x;
            if (!(pap > 0.0)) break;
            float al = rz / pap;
            float r2 = 0.0, rzN = 0.0;
            vec3 cz = vec3(0.0);
            if (t < nc) {
                ce += cp * al;
                cr -= cap * al;
                cz = pinv * cr;
                r2 = dot(cr, cr);
                rzN = dot(cr, cz);
            }
            vec2 nw = wgAdd2(r2, rzN);
            if (nw.x <= tol2 || !(abs(rz) > 1e-30)) break;
            float beta = nw.y / rz;
            cp = cz + cp * beta;
            rz = nw.y;
        }
        if (t < nc) { ST3(AMGE, t, ce); }
        return;
    }
    float b2 = 0.0, rz = 0.0;
    for (int I = t; I < nc; I += WG) {
        vec3 rc = vec3(0.0);
        if (addMode) {
            for (int q = AMGRS[I]; q < AMGRS[I + 1]; ++q) rc += LD3(R, AMGRF[q]) * AMGRW[q];
        } else {
            for (int q = AMGRS[I]; q < AMGRS[I + 1]; ++q) rc += LD3(AMGT, AMGRF[q]) * AMGRW[q];
        }
        vec3 cz = LDM(AMGPINV, I) * rc;
        ST3(AMGCR, I, rc);
        ST3(AMGCZ, I, cz);
        ST3(AMGCP, I, cz);
        ST3(AMGE, I, vec3(0.0));
        b2 += dot(rc, rc);
        rz += dot(rc, cz);
    }
    memoryBarrierBuffer();
    vec2 s0 = wgAdd2(b2, rz);
    if (!(s0.x > 1e-30)) return;
    float tol2 = 1e-6 * s0.x;
    rz = s0.y;
    for (int it = 0; it < PQ[29]; ++it) {
        float pap = 0.0;
        for (int I = t; I < nc; I += WG) {
            vec3 acc = vec3(0.0);
            for (int k = AMGCROW[I]; k < AMGCROW[I + 1]; ++k) acc += LDM(AMGK, k) * LD3(AMGCP, AMGCCOL[k]);
            ST3(AMGCAP, I, acc);
            pap += dot(LD3(AMGCP, I), acc);
        }
        memoryBarrierBuffer();
        pap = wgAdd2(pap, 0.0).x;
        if (!(pap > 0.0)) break;
        float al = rz / pap;
        float r2 = 0.0, rzN = 0.0;
        for (int I = t; I < nc; I += WG) {
            ST3(AMGE, I, LD3(AMGE, I) + LD3(AMGCP, I) * al);
            vec3 r = LD3(AMGCR, I) - LD3(AMGCAP, I) * al;
            vec3 z = LDM(AMGPINV, I) * r;
            ST3(AMGCR, I, r);
            ST3(AMGCZ, I, z);
            r2 += dot(r, r);
            rzN += dot(r, z);
        }
        memoryBarrierBuffer();
        vec2 nw = wgAdd2(r2, rzN);
        if (nw.x <= tol2 || !(abs(rz) > 1e-30)) break;
        float beta = nw.y / rz;
        for (int I = t; I < nc; I += WG) ST3(AMGCP, I, LD3(AMGCZ, I) + LD3(AMGCP, I) * beta);
        memoryBarrierBuffer();
        barrier();
        rz = nw.y;
    }
}
)GLSL"},
    // Prolong coarse correction: pc.y == 0 -> Z += F P AMGE; pc.y == 1 -> AMGT = Z + F P AMGE (feeds race-free amgPost)
    {"amgProl", 64, R"GLSL(
void main() {
    if (FL[4] != 0 || FL[0] != 0) return;
    int i = int(gl_GlobalInvocationID.x);
    if (i >= pc.x) return;
    vec3 c = vec3(0.0);
    for (int m = 0; m < 4; ++m) {
        int I = AMGP[4 * i + m];
        if (I < 0) break;
        c += LD3(AMGE, I) * AMGPW[4 * i + m];
    }
    vec3 z = LD3(Z, i) + LDM(FILT, i) * c;
    if (pc.y != 0) { ST3(AMGT, i, z); }
    else { ST3(Z, i, z); }
}
)GLSL"},
    // Additive AMG prolong + fine Jacobi smoother + (r.r, r.z) reduction in ONE dispatch!
    {"amgAddProl", 64, R"GLSL(
void main() {
    if (FL[4] != 0 || FL[0] != 0) return;
    int i = int(gl_GlobalInvocationID.x);
    float a = 0.0, b = 0.0;
    if (i < pc.x) {
        vec3 r = LD3(R, i);
        vec3 c = vec3(0.0);
        for (int m = 0; m < 4; ++m) {
            int I = AMGP[4 * i + m];
            if (I < 0) break;
            c += LD3(AMGE, I) * AMGPW[4 * i + m];
        }
        vec3 z = LDM(FILT, i) * (LDM(PINV, i) * r * PF[39] + c);
        ST3(Z, i, z);
        a = dot(r, r);
        b = dot(r, z);
    }
    wgSum2(pc.y, a, b);
}
)GLSL"},
    // Fused final fine residual + post-smooth (reads AMGT read-only, writes Z race-free!) and reduce (r.r, r.z) into PART[pc.y]
    {"amgPost", 64, R"GLSL(
void main() {
    if (FL[4] != 0 || FL[0] != 0) return;
    int i = int(gl_GlobalInvocationID.x);
    float a = 0.0, b = 0.0;
    if (i < pc.x) {
        float w = PQ[30] >= 3 ? 0.28 : PF[39];
        vec3 r = LD3(R, i);
        vec3 z0 = LD3(AMGT, i);
        vec3 acc = z0 * (M[i] * PF[1]);
        for (int k = ROW[i]; k < ROW[i + 1]; ++k) acc += LDM(K, k) * LD3(AMGT, COLI[k]);
        mat3 f = LDM(FILT, i);
        vec3 res = r - f * acc;
        vec3 z = z0 + f * (LDM(PINV, i) * res * w);
        ST3(Z, i, z);
        a = dot(r, r);
        b = dot(r, z);
    }
    wgSum2(pc.y, a, b);
}
)GLSL"},
    // AMG-PCG initial direction: P = Z, AP = F A Z, reduce p.Ap into PART[0]
    {"amgCgP0", 64, R"GLSL(
void main() {
    if (FL[4] != 0 || FL[0] != 0) return;
    int i = int(gl_GlobalInvocationID.x);
    float a = 0.0;
    if (i < pc.x) {
        vec3 z = LD3(Z, i);
        vec3 acc = z * (M[i] * PF[1]);
        for (int k = ROW[i]; k < ROW[i + 1]; ++k) acc += LDM(K, k) * LD3(Z, COLI[k]);
        vec3 ap = LDM(FILT, i) * acc;
        ST3(P, i, z);
        ST3(AP, i, ap);
        a = dot(z, ap);
    }
    wgSum2(0, a, 0.0);
}
)GLSL"},
    // AMG-PCG update: DX += al * P, R -= al * AP, pre-smooth Z = w0 * F * PINV * R (for V-cycle), reduce r.r into PART[2 - q]
    {"amgCgUpd", 64, R"GLSL(
void main() {
    if (FL[4] != 0 || FL[0] != 0) return;
    int i = int(gl_GlobalInvocationID.x);
    int q = pc.z & 1;
    float rz = sumPart(1 + q, pc.y).y;
    float pap = sumPart(0, pc.y).x;
    if (!(pap > 0.0)) { if (i == 0) FL[0] = 1; return; }
    float al = rz / pap;
    if (i == 0) FL[2] += 1;
    float a = 0.0;
    if (i < pc.x) {
        ST3(DX, i, LD3(DX, i) + LD3(P, i) * al);
        vec3 r = LD3(R, i) - LD3(AP, i) * al;
        ST3(R, i, r);
        if (PQ[30] >= 2) {
            float w0 = PQ[30] >= 3 ? 0.28 : PF[39];
            ST3(Z, i, LDM(FILT, i) * (LDM(PINV, i) * r * w0));
        }
        a = dot(r, r);
    }
    wgSum2(2 - q, a, 0.0);
}
)GLSL"},
    // AMG-PCG direction update: beta = rz_new / rz_old, P = Z + beta * P, AP = F A Z + beta * AP, reduce p.Ap into PART[0]
    {"amgCgP", 64, R"GLSL(
void main() {
    if (FL[4] != 0 || FL[0] != 0) return;
    int i = int(gl_GlobalInvocationID.x);
    int q = pc.z & 1;
    float rzOld = sumPart(1 + q, pc.y).y;
    float rzNew = sumPart(2 - q, pc.y).y;
    if (!(rzOld > 0.0)) { if (i == 0) FL[0] = 1; return; }
    float beta = rzNew / rzOld;
    float a = 0.0;
    if (i < pc.x) {
        vec3 acc = LD3(Z, i) * (M[i] * PF[1]);
        for (int k = ROW[i]; k < ROW[i + 1]; ++k) acc += LDM(K, k) * LD3(Z, COLI[k]);
        vec3 p = LD3(Z, i) + LD3(P, i) * beta;
        vec3 ap = LDM(FILT, i) * acc + LD3(AP, i) * beta;
        ST3(P, i, p);
        ST3(AP, i, ap);
        a = dot(p, ap);
    }
    wgSum2(0, a, 0.0);
}
)GLSL"},
};

PackedByteArray bytesOf(const void* p, size_t n) {
    PackedByteArray b;
    b.resize(static_cast<int64_t>(n));
    if (n) std::memcpy(b.ptrw(), p, n);
    return b;
}

std::vector<float> flat3(const std::vector<fl::Vec3>& v) {
    std::vector<float> o(3 * v.size());
    for (size_t i = 0; i < v.size(); ++i) { o[3 * i] = static_cast<float>(v[i].x); o[3 * i + 1] = static_cast<float>(v[i].y); o[3 * i + 2] = static_cast<float>(v[i].z); }
    return o;
}

}  // namespace

GpuStep::~GpuStep() {
    if (!rd_) return;
    freeAll();
    memdelete(rd_);
    rd_ = nullptr;
}

void GpuStep::freeAll() {
    for (auto* kernels : {&k_, &kb_})
        for (auto& kv : *kernels) {
            Kernel& k = kv.second;
            if (k.set.is_valid() && rd_->uniform_set_is_valid(k.set)) rd_->free_rid(k.set);
            if (k.pipeline.is_valid()) rd_->free_rid(k.pipeline);
            if (k.shader.is_valid()) rd_->free_rid(k.shader);
        }
    k_.clear();
    kb_.clear();
    bakeReady_ = false;
    bkValid_ = false;
    for (auto& kv : bufs_)
        if (kv.second.rid.is_valid()) rd_->free_rid(kv.second.rid);
    bufs_.clear();
}

std::string GpuStep::deviceName() const {
    if (!rd_) return "";
    return std::string(rd_->get_device_name().utf8().get_data());
}

bool GpuStep::ready() {
    if (!tried_) {
        tried_ = true;
        if (!init()) {
            if (rd_) { freeAll(); memdelete(rd_); rd_ = nullptr; }
            return false;
        }
    }
    return rd_ != nullptr;
}

bool GpuStep::init() {
    RenderingServer* rs = RenderingServer::get_singleton();
    if (!rs) { error_ = "no RenderingServer"; return false; }
    rd_ = rs->create_local_rendering_device();
    if (!rd_) { error_ = "no local RenderingDevice (headless, or the Compatibility renderer: needs Forward+ or Mobile)"; return false; }
    for (const KernelSrc& ks : kKernels) {
        Kernel k;
        k.name = ks.name;
        std::string body = ks.body;
        std::string libs;
        if (body.find("posAt") != std::string::npos || body.find("difAt") != std::string::npos || body.find("colEval") != std::string::npos || body.find("energyItem") != std::string::npos) libs += kPosLib;
        if (body.find("colEval") != std::string::npos || body.find("energyItem") != std::string::npos) libs += kSdfLib;
        if (body.find("energyItem") != std::string::npos) libs += kEnergyLib;
        int wg = ks.wg;
        if (k.name == "cgAll") {   // experiments: the workgroup size and the shared-memory tree reduction
            if (const char* e = std::getenv("FL_PCG_WG")) wg = std::atoi(e);
            if (std::getenv("FL_PCG_TREE")) libs += "#define TREE\n";
        }
        if (body.find("wgSum2") != std::string::npos || body.find("sumPart") != std::string::npos || body.find("wgAdd2") != std::string::npos || body.find("wgMax1") != std::string::npos) libs += kRedLib;
        if (!compile(k, std::string("#define WG ") + std::to_string(wg) + "\n" + libs + "\n" + body)) return false;
        k_[k.name] = std::move(k);
    }
    return true;
}

bool GpuStep::compile(Kernel& k, const std::string& code) {
    // the buffers this kernel mentions, in registry order
    std::set<std::string> words;
    static const std::regex id("[A-Za-z_][A-Za-z0-9_]*");
    for (auto it = std::sregex_iterator(code.begin(), code.end(), id); it != std::sregex_iterator(); ++it) words.insert(it->str());
    std::string decl;
    for (const auto& b : kBuffers) {
        if (!words.count(b.first)) continue;
        const int binding = static_cast<int>(k.bufs.size());
        k.bufs.push_back(b.first);
        decl += "layout(set = 0, binding = " + std::to_string(binding) + ", std430) restrict buffer B_" + b.first + " { " +
                (b.second == 'i' ? "int " : "float ") + b.first + "[]; };\n";
    }
    // "#version" must come first: the prelude starts with it, the WG define and the declarations follow
    std::string pre = kPrelude;
    const size_t eol = pre.find('\n', pre.find("#version"));
    const size_t wgDef = code.find('\n');
    const std::string src = pre.substr(0, eol + 1) + code.substr(0, wgDef + 1) + pre.substr(eol + 1) + decl + code.substr(wgDef + 1);
    Ref<RDShaderSource> s;
    s.instantiate();
    s->set_language(RenderingDevice::SHADER_LANGUAGE_GLSL);
    s->set_stage_source(RenderingDevice::SHADER_STAGE_COMPUTE, String(src.c_str()));
    Ref<RDShaderSPIRV> spirv = rd_->shader_compile_spirv_from_source(s, false);
    if (spirv.is_null()) { error_ = "kernel " + k.name + ": compile returned nothing"; return false; }
    const String err = spirv->get_stage_compile_error(RenderingDevice::SHADER_STAGE_COMPUTE);
    if (!err.is_empty()) { error_ = "kernel " + k.name + ": " + std::string(err.utf8().get_data()); return false; }
    k.shader = rd_->shader_create_from_spirv(spirv, String(("fl_" + k.name).c_str()));
    if (!k.shader.is_valid()) { error_ = "kernel " + k.name + ": shader_create_from_spirv failed"; return false; }
    k.pipeline = rd_->compute_pipeline_create(k.shader);
    if (!k.pipeline.is_valid()) { error_ = "kernel " + k.name + ": compute_pipeline_create failed"; return false; }
    return true;
}

bool GpuStep::buf(const std::string& name, size_t bytes, char type) {
    bytes = std::max<size_t>(bytes, 16);
    Buf& b = bufs_[name];
    b.type = type;
    if (b.rid.is_valid() && b.bytes >= bytes) return true;
    if (b.rid.is_valid()) rd_->free_rid(b.rid);
    b.bytes = bytes + bytes / 4 + 64;
    b.bytes = (b.bytes + 15) / 16 * 16;
    b.rid = rd_->storage_buffer_create(static_cast<uint32_t>(b.bytes));
    ++bufVersion_;
    if (!b.rid.is_valid()) { error_ = "storage_buffer_create failed for " + name; return false; }
    return true;
}

bool GpuStep::upload(const std::string& name, const void* data, size_t bytes) {
    const char type = bufs_.count(name) ? bufs_[name].type : 'f';
    if (!buf(name, bytes, type)) return false;
    if (bytes) rd_->buffer_update(bufs_[name].rid, 0, static_cast<uint32_t>(bytes), bytesOf(data, bytes));
    return true;
}

bool GpuStep::bindSet(Kernel& k) {
    if (k.setVersion == bufVersion_ && k.set.is_valid()) return true;
    if (k.set.is_valid() && rd_->uniform_set_is_valid(k.set)) rd_->free_rid(k.set);
    TypedArray<RDUniform> us;
    for (size_t b = 0; b < k.bufs.size(); ++b) {
        auto it = bufs_.find(k.bufs[b]);
        if (it == bufs_.end() || !it->second.rid.is_valid()) { error_ = "kernel " + k.name + ": buffer " + k.bufs[b] + " missing"; return false; }
        Ref<RDUniform> u;
        u.instantiate();
        u->set_uniform_type(RenderingDevice::UNIFORM_TYPE_STORAGE_BUFFER);
        u->set_binding(static_cast<int32_t>(b));
        u->add_id(it->second.rid);
        us.push_back(u);
    }
    k.set = rd_->uniform_set_create(us, k.shader, 0);
    k.setVersion = bufVersion_;
    if (!k.set.is_valid()) { error_ = "kernel " + k.name + ": uniform_set_create failed"; return false; }
    return true;
}

void GpuStep::dispatch(int64_t cl, Kernel& k, int items, int a, int b, int c) {
    const int32_t pc[4] = {items, a, b, c};
    const int groups = (items + 63) / 64;
    if (groups <= 0) return;
    rd_->compute_list_bind_compute_pipeline(cl, k.pipeline);
    rd_->compute_list_bind_uniform_set(cl, k.set, 0);
    rd_->compute_list_set_push_constant(cl, bytesOf(pc, sizeof(pc)), sizeof(pc));
    rd_->compute_list_dispatch(cl, static_cast<uint32_t>(groups), 1, 1);
    rd_->compute_list_add_barrier(cl);
    ++dispatches_;
}

// The line search of one Newton iteration: one workgroup, or the multi-dispatch form
void GpuStep::lineSearch(int64_t c, int N, int E, int gAll, int sub) {
    if (persistentLs_) {
        dispatchOne(c, k_["lsAll"], N, N + E, 10, sub);
        return;
    }
    dispatch(c, k_["lsBegin"], N);
    dispatch(c, k_["energy"], N + E, 3, 0, sub);
    const int trials = 10;
    for (int t = 0; t < trials; ++t) {
        dispatch(c, k_["lsTrial"], N, t, gAll, sub);
        dispatch(c, k_["energy"], N + E, 4 + (t & 1), 0, sub);
    }
    dispatch(c, k_["lsEnd"], N, trials - 1, gAll);
}

void GpuStep::recordAmgVcycle(int64_t c, int N, int gN, int dstReg, int checkReg, int nit, int amgMode) {
    if (amgMode == 1) {
        // Ultra-fast Additive Two-Level Schwarz: ONLY 2 dispatches per preconditioner application (0 extra fine SpMVs!)
        dispatchOne(c, k_["amgCoarse"], model_.amgNc, gN, checkReg, nit > 0 ? 1 : 0);
        dispatch(c, k_["amgAddProl"], N, dstReg);
        return;
    }
    const bool cheb = amgMode >= 3;
    const bool isInit = (checkReg & 128) != 0;
    if (isInit) {
        dispatch(c, k_["amgSmooth0"], N, gN, checkReg, nit > 0 ? 1 : 0);
        if (cheb) {
            dispatch(c, k_["amgRes"], N);
            dispatch(c, k_["amgStep"], N, 5500);
        }
        dispatch(c, k_["amgRes"], N);
    } else {
        // amgCgUpd already wrote Z = w0 * F * PINV * R; amgRes checks convergence from PART[checkReg] and computes AMGT in one dispatch!
        dispatch(c, k_["amgRes"], N, gN, checkReg, nit > 0 ? 1 : 0);
        if (cheb) {
            dispatch(c, k_["amgStep"], N, 5500);
            dispatch(c, k_["amgRes"], N);
        }
    }
    dispatchOne(c, k_["amgCoarse"], model_.amgNc, 0, 0, 0);
    if (cheb) {
        dispatch(c, k_["amgProl"], N, 0);
        dispatch(c, k_["amgRes"], N);
        dispatch(c, k_["amgStep"], N, 5500, 1);
    } else {
        dispatch(c, k_["amgProl"], N, 1);
    }
    // Fused final fine residual + post-smooth + (r.r, r.z) reduction in ONE dispatch (reads AMGT, writes Z)!
    dispatch(c, k_["amgPost"], N, dstReg);
}

// One workgroup (the persistent kernels: the whole loop runs inside it, see cgAll)
void GpuStep::dispatchOne(int64_t cl, Kernel& k, int items, int a, int b, int c) {
    const int32_t pc[4] = {items, a, b, c};
    rd_->compute_list_bind_compute_pipeline(cl, k.pipeline);
    rd_->compute_list_bind_uniform_set(cl, k.set, 0);
    rd_->compute_list_set_push_constant(cl, bytesOf(pc, sizeof(pc)), sizeof(pc));
    rd_->compute_list_dispatch(cl, 1, 1, 1);
    rd_->compute_list_add_barrier(cl);
    ++dispatches_;
}

bool GpuStep::uploadModel(fl::ClothSolver& s) {
    if (modelOf_ == &s && modelVersion_ == s.modelVersion()) return model_.unsupported.empty();
    model_ = s.gpuModel();
    modelOf_ = &s;
    modelVersion_ = s.modelVersion();
    if (!model_.unsupported.empty()) return false;
    const fl::GpuModel& m = model_;
    const size_t N = static_cast<size_t>(m.n);
    bool ok = true;
    auto upF = [&](const char* n, const std::vector<float>& v) { bufs_[n].type = 'f'; ok = ok && upload(n, v.data(), 4 * v.size()); };
    auto upI = [&](const char* n, const std::vector<int>& v) { bufs_[n].type = 'i'; ok = ok && upload(n, v.data(), 4 * v.size()); };
    auto mk = [&](const char* n, size_t floats, char t) { ok = ok && buf(n, 4 * floats, t); };
    upF("W", m.w); upF("M", m.mass); upF("DAMP", m.damp); upF("MUK", m.muK); upF("RAD", m.radius); upF("KNIT", m.knit); knitAny_ = std::any_of(m.knit.begin(), m.knit.end(), [](float k) { return k != 0.0f; });
    upF("VSTF", m.vertStiff);
    upI("TRI", m.triIdx); upF("TPAR", m.triPar); upI("BND", m.bendIdx); upF("BALPHA", m.bendAlpha);
    upI("SEAM", m.seamIdx); upF("SPAR", m.seamPar);
    upI("BLKS", m.blkStart); upI("BLKI", m.blkItem); upI("GST", m.gStart); upI("GIT", m.gItem);
    upI("ROW", m.rowStart); upI("COLI", m.col); upI("DIAG", m.diag);
    upI("EA", m.edgeA); upI("EB", m.edgeB); upF("EL0", m.edgeL0); upI("COLS", m.colStart);
    upI("NCS", m.ncStart); upI("NCT", m.ncTri);
    mk("C0", std::max<size_t>(1, 3 * static_cast<size_t>(m.nTri) + static_cast<size_t>(m.nBend) + 3 * static_cast<size_t>(m.nSeam)), 'f');
    mk("AL", 2 * N, 'f');
    mk("AMGT", 3 * N, 'f');
    if (m.amgNc > 0) {
        const size_t nc = static_cast<size_t>(m.amgNc), cnnz = static_cast<size_t>(m.amgCNnz);
        upI("AMGP", m.amgPCol); upF("AMGPW", m.amgPW);
        upI("AMGRS", m.amgRStart); upI("AMGRF", m.amgRFine); upF("AMGRW", m.amgRW);
        upI("AMGCROW", m.amgCRowStart); upI("AMGCCOL", m.amgCCol); upI("AMGCDIAG", m.amgCDiag);
        upI("AMGCBS", m.amgCBlkStart); upI("AMGCBF", m.amgCBlkFine); upI("AMGCBR", m.amgCBlkRow); upI("AMGCBC", m.amgCBlkCol); upF("AMGCBW", m.amgCBlkW);
        mk("AMGK", 9 * cnnz, 'f'); mk("AMGPINV", 9 * nc, 'f');
        for (const char* n : {"AMGR", "AMGE", "AMGCR", "AMGCZ", "AMGCP", "AMGCAP"}) mk(n, 3 * nc, 'f');
    } else {
        for (const char* n : {"AMGP", "AMGRS", "AMGRF", "AMGCROW", "AMGCCOL", "AMGCDIAG", "AMGCBS", "AMGCBF", "AMGCBR", "AMGCBC"}) mk(n, 4, 'i');
        for (const char* n : {"AMGPW", "AMGRW", "AMGCBW", "AMGK", "AMGPINV", "AMGR", "AMGE", "AMGCR", "AMGCZ", "AMGCP", "AMGCAP"}) mk(n, 4, 'f');
    }
    mk("HCNT", static_cast<size_t>(m.hashTable) + 1, 'i');
    mk("HST", static_cast<size_t>(m.hashTable) + 1, 'i');
    mk("HCUR", static_cast<size_t>(m.hashTable) + 1, 'i');
    hashCap_ = 27 * std::max(1, m.nTri);
    mk("HITEM", static_cast<size_t>(hashCap_), 'i');
    mk("ACC", 4 * N, 'i');
    for (const char* n : {"XP", "U", "V", "UT", "UB", "DX", "USOL", "CN", "FN", "MOT", "RHS", "R", "Z", "P", "AP"}) mk(n, 3 * N, 'f');
    for (const char* n : {"CPHI", "RF", "FLAM"}) mk(n, N, 'f');
    mk("FON", N, 'i');
    mk("FILT", 9 * N, 'f');
    mk("PINV", 9 * N, 'f');
    mk("K", 9 * static_cast<size_t>(m.nnz), 'f');
    mk("HS", 9 * (9 * static_cast<size_t>(m.nTri) + 16 * static_cast<size_t>(m.nBend) + 9 * static_cast<size_t>(m.nSeam)), 'f');
    mk("GS", 3 * (3 * static_cast<size_t>(m.nTri) + 4 * static_cast<size_t>(m.nBend) + 3 * static_cast<size_t>(m.nSeam)), 'f');
    groupsMax_ = (m.n + m.nTri + m.nBend + m.nSeam + 63) / 64 + 1;
    mk("PART", 6 * 2 * static_cast<size_t>(groupsMax_), 'f');
    mk("SC", 16, 'f');
    mk("FL", 16, 'i');
    mk("PF", 48, 'f');
    mk("PQ", 48, 'i');
    mk("CL", 16, 'f');
    if (!bufs_.count("BRICK")) { mk("BRICK", 4, 'i'); mk("FINE", 4, 'f'); mk("COARSE", 4, 'f'); }
    if (!ok) { modelOf_ = nullptr; return false; }
    return true;
}

// ---- the body bake on the GPU (gpu_bake_kernels.inc) ---------------------------------------------------------------------------------

bool GpuStep::initBake() {
    if (bakeReady_) return true;
    for (const KernelSrc& ks : kBakeKernels) {
        Kernel k;
        k.name = ks.name;
        const std::string body = ks.body;
        std::string libs;
        if (body.find("colEval") != std::string::npos) libs += std::string(kPosLib) + kSdfLib;
        if (body.find("//BKLIB") != std::string::npos) libs += kBakeLib;
        if (!compile(k, std::string("#define WG ") + std::to_string(ks.wg) + "\n" + libs + "\n" + body)) return false;
        kb_[k.name] = std::move(k);
    }
    bakeReady_ = true;
    return true;
}

// The grid's entries of PF and PQ, from the dimensions of the last bake (the layout of fl::SdfGrid::bake: the same pad, bricks and coarse box).
void GpuStep::gridParams(float* pf, int* pq) const {
    const BakeDims& d = bk_;
    pf[12] = static_cast<float>(d.fo.x); pf[13] = static_cast<float>(d.fo.y); pf[14] = static_cast<float>(d.fo.z);
    pf[15] = static_cast<float>(d.h); pf[16] = static_cast<float>(1.0 / d.h);
    pf[17] = static_cast<float>(d.co.x); pf[18] = static_cast<float>(d.co.y); pf[19] = static_cast<float>(d.co.z);
    pf[20] = static_cast<float>(d.ch); pf[21] = static_cast<float>(1.0 / d.ch);
    pq[6] = 1; pq[7] = d.bnx; pq[8] = d.bny; pq[9] = d.bnz; pq[10] = d.cnx; pq[11] = d.cny; pq[12] = d.cnz;
    pq[25] = 1;
}

bool GpuStep::prepareBake(const BodyBake& b, bool force, bool& dirty) {
    if (!initBake()) return false;
    const int nv = static_cast<int>(b.verts->size()), nt = static_cast<int>(b.tris->size());
    if (nv == 0 || nt == 0) { error_ = "body bake: empty mesh"; return false; }
    dirty = force || !(bkValid_ && b.stamp == bkStamp_ && b.mesh == bkMesh_ && b.h == bkH_ && b.band == bkBand_ && b.coarse == bkCoarse_);
    if (!dirty) return true;
    const double h = b.h, band = b.band;
    fl::Vec3 lo = (*b.verts)[0], hi = lo;
    for (const fl::Vec3& v : *b.verts) {
        lo = fl::Vec3(std::min(lo.x, v.x), std::min(lo.y, v.y), std::min(lo.z, v.z));
        hi = fl::Vec3(std::max(hi.x, v.x), std::max(hi.y, v.y), std::max(hi.z, v.z));
    }
    // dimensions exactly as SdfGrid::bake makes them (fine: pad = reach + 2 h, bricks of 2; coarse: `coarse` h, margin 8 cm)
    const double reach = band + 1.5 * std::sqrt(3.0) * h, pad = reach + 2 * h, R = reach + 0.25 * h, margin = 0.08;
    auto bricks = [&](double ext) { return (static_cast<int>(std::ceil(ext / h)) + 1 + 1) / 2; };
    BakeDims& d = bk_;
    d.nt = nt; d.nv = nv; d.h = h;
    d.fo = lo - fl::Vec3(pad, pad, pad);
    d.bnx = bricks(hi.x - lo.x + 2 * pad); d.bny = bricks(hi.y - lo.y + 2 * pad); d.bnz = bricks(hi.z - lo.z + 2 * pad);
    d.ch = h * std::max(1, b.coarse);
    d.co = lo - fl::Vec3(margin, margin, margin);
    d.cnx = static_cast<int>(std::ceil((hi.x - lo.x + 2 * margin) / d.ch)) + 1;
    d.cny = static_cast<int>(std::ceil((hi.y - lo.y + 2 * margin) / d.ch)) + 1;
    d.cnz = static_cast<int>(std::ceil((hi.z - lo.z + 2 * margin) / d.ch)) + 1;
    const int nsx = 2 * d.bnx, nsy = 2 * d.bny, nsz = 2 * d.bnz;
    const size_t nFine = 8 * static_cast<size_t>(d.bnx) * d.bny * d.bnz, nCoarse = static_cast<size_t>(d.cnx) * d.cny * d.cnz;
    const double cell = 0.004;
    const int bny = static_cast<int>((hi.y - lo.y) / cell) + 1, bnz = static_cast<int>((hi.z - lo.z) / cell) + 1;
    d.cells = bny * bnz;
    {   // entries of the bucket lists: the cells of each triangle's (y, z) box, counted as bkBInsert will visit them
        long long entries = 0;
        for (const auto& tr : *b.tris) {
            const fl::Vec3 &a = (*b.verts)[static_cast<size_t>(tr[0])], &bb = (*b.verts)[static_cast<size_t>(tr[1])], &c = (*b.verts)[static_cast<size_t>(tr[2])];
            const int j0 = std::max(0, static_cast<int>((std::min({a.y, bb.y, c.y}) - lo.y) / cell)), j1 = std::min(bny - 1, static_cast<int>((std::max({a.y, bb.y, c.y}) - lo.y) / cell));
            const int k0 = std::max(0, static_cast<int>((std::min({a.z, bb.z, c.z}) - lo.z) / cell)), k1 = std::min(bnz - 1, static_cast<int>((std::max({a.z, bb.z, c.z}) - lo.z) / cell));
            entries += static_cast<long long>(std::max(0, j1 - j0 + 1)) * std::max(0, k1 - k0 + 1);
        }
        d.entryCap = static_cast<int>(std::min<long long>(entries + entries / 16 + 64, 1 << 28));   // float rounding on the GPU may differ by a cell
    }
    d.rowsTotal = nsy * nsz + d.cny * d.cnz;
    const int cap = 48;   // crossings kept per row (a ray meets a body in a handful of surfaces; more are dropped)
    d.jfaSteps.clear();
    {
        int mx = std::max(d.cnx, std::max(d.cny, d.cnz)), s = 1;
        while (s < mx) s <<= 1;
        for (s >>= 1; s >= 1; s >>= 1) d.jfaSteps.push_back(s);
        d.jfaSteps.push_back(1);   // jump flooding + 1
    }
    bool ok = true;
    auto mk = [&](const char* n, size_t bytes, char t) { ok = ok && buf(n, bytes, t); };
    mk("BKV", 12 * static_cast<size_t>(nv), 'f'); mk("BKT", 12 * static_cast<size_t>(nt), 'i'); mk("BKG", 48 * static_cast<size_t>(nt), 'f');
    mk("BKBUR", 4 * static_cast<size_t>(nt), 'i'); mk("BKH", 4 * static_cast<size_t>(d.cells), 'i');
    mk("BKN", 4 * static_cast<size_t>(d.entryCap), 'i'); mk("BKE", 4 * static_cast<size_t>(d.entryCap), 'i'); mk("BKC", 16, 'i');
    mk("BKRC", 4 * static_cast<size_t>(d.rowsTotal), 'i'); mk("BKRX", 8 * static_cast<size_t>(cap) * d.rowsTotal, 'f');
    mk("BKD", 4 * nFine, 'i'); mk("FINE", 4 * nFine, 'f');
    mk("BKCD", 4 * nCoarse, 'i'); mk("BKCT", 4 * nCoarse, 'i'); mk("BKCD2", 4 * nCoarse, 'i'); mk("BKCT2", 4 * nCoarse, 'i'); mk("COARSE", 4 * nCoarse, 'f');
    mk("BKP", 16, 'f'); mk("BKO", 16, 'f');
    if (!ok) return false;
    if (b.mesh != bkTriMesh_) {
        std::vector<int> ti(3 * static_cast<size_t>(nt));
        for (int t = 0; t < nt; ++t)
            for (int k = 0; k < 3; ++k) ti[3 * static_cast<size_t>(t) + k] = (*b.tris)[static_cast<size_t>(t)][k];
        bufs_["BKT"].type = 'i';
        if (!upload("BKT", ti.data(), 4 * ti.size())) return false;
        bkTriMesh_ = b.mesh;
    }
    std::vector<float> vf(3 * static_cast<size_t>(nv));
    for (int i = 0; i < nv; ++i) {
        const fl::Vec3& v = (*b.verts)[static_cast<size_t>(i)];
        vf[3 * static_cast<size_t>(i)] = static_cast<float>(v.x); vf[3 * static_cast<size_t>(i) + 1] = static_cast<float>(v.y); vf[3 * static_cast<size_t>(i) + 2] = static_cast<float>(v.z);
    }
    int bi[32] = {0};
    float bf[32] = {0};
    bi[0] = nt; bi[1] = nv; bi[2] = nsy; bi[3] = nsz; bi[4] = nsx; bi[5] = nsy; bi[6] = nsz; bi[7] = d.bnx; bi[8] = d.bny; bi[9] = d.bnz;
    bi[10] = d.cnx; bi[11] = d.cny; bi[12] = d.cnz; bi[13] = cap; bi[14] = 1; bi[15] = bny; bi[16] = bnz; bi[17] = d.entryCap;
    bf[0] = static_cast<float>(d.fo.x); bf[1] = static_cast<float>(d.fo.y); bf[2] = static_cast<float>(d.fo.z); bf[3] = static_cast<float>(h); bf[4] = static_cast<float>(1.0 / h);
    bf[5] = static_cast<float>(d.co.x); bf[6] = static_cast<float>(d.co.y); bf[7] = static_cast<float>(d.co.z); bf[8] = static_cast<float>(d.ch); bf[9] = static_cast<float>(1.0 / d.ch);
    bf[10] = static_cast<float>(R * R); bf[11] = static_cast<float>(R);
    bf[12] = static_cast<float>(lo.y); bf[13] = static_cast<float>(lo.z); bf[14] = static_cast<float>(cell); bf[15] = static_cast<float>(1.0 / cell);
    bf[16] = static_cast<float>(0.000137 * h); bf[17] = static_cast<float>(0.000263 * h);
    bf[18] = static_cast<float>(0.000137 * d.ch); bf[19] = static_cast<float>(0.000263 * d.ch);
    bf[20] = 0.001f;   // SdfGridParams::buriedOffset
    bufs_["BKI"].type = 'i'; bufs_["BKF"].type = 'f';
    if (!upload("BKV", vf.data(), 4 * vf.size()) || !upload("BKI", bi, sizeof(bi)) || !upload("BKF", bf, sizeof(bf))) return false;
    for (auto& kv : kb_)
        if (kv.first != "bkProbe" && !bindSet(kv.second)) return false;
    bkStamp_ = b.stamp; bkMesh_ = b.mesh; bkH_ = b.h; bkBand_ = b.band; bkCoarse_ = b.coarse;
    bkValid_ = true;
    return true;
}

void GpuStep::recordBake(int64_t c) {
    const BakeDims& d = bk_;
    static const std::string skip = std::getenv("FL_BK_SKIP") ? std::string(",") + std::getenv("FL_BK_SKIP") + "," : std::string();   // profiling: leave kernels out
    auto dispatch = [&](int64_t cl, Kernel& k, int items, int a = 0, int b = 0, int cc = 0) {
        if (!skip.empty() && skip.find("," + k.name + ",") != std::string::npos) return;
        this->dispatch(cl, k, items, a, b, cc);
    };
    const size_t nFine64 = size_t(8) * size_t(d.bnx) * size_t(d.bny) * size_t(d.bnz);
    const size_t nCoarse64 = size_t(d.cnx) * size_t(d.cny) * size_t(d.cnz);
    if (nFine64 > size_t(INT_MAX) || nCoarse64 > size_t(INT_MAX)) return;
    const int nFine = static_cast<int>(nFine64), nCoarse = static_cast<int>(nCoarse64);
    dispatch(c, kb_["bkTri"], d.nt);
    dispatch(c, kb_["bkBClear"], d.cells);
    dispatch(c, kb_["bkBInsert"], d.nt);
    dispatch(c, kb_["bkBuried"], d.nt);
    dispatch(c, kb_["bkRClear"], d.rowsTotal);
    dispatch(c, kb_["bkRows"], d.nt, 0);
    dispatch(c, kb_["bkRows"], d.nt, 1);
    dispatch(c, kb_["bkFClear"], nFine);
    dispatch(c, kb_["bkFSplat"], d.nt);
    dispatch(c, kb_["bkFSign"], nFine);
    dispatch(c, kb_["bkCClear"], nCoarse);
    dispatch(c, kb_["bkCSplat"], d.nt);
    dispatch(c, kb_["bkCTri"], d.nt);
    int dir = 0;   // 0: the result is in (BKCD, BKCT), the next pass writes the twins
    for (int step : d.jfaSteps) {
        dispatch(c, kb_["bkCJfa"], nCoarse, step, dir);
        dir ^= 1;
    }
    dispatch(c, kb_["bkCOut"], nCoarse, dir);   // dir 1: the last pass wrote the twins
}

bool GpuStep::evalBody(const BodyBake& b, const std::vector<fl::Vec3>& pts, std::vector<float>& out, bool force) {
    if (!ready()) return false;
    const auto t0 = std::chrono::steady_clock::now();
    bool dirty = false;
    if (!prepareBake(b, force, dirty)) return false;
    const size_t n = pts.size();
    std::vector<float> pf3(3 * std::max<size_t>(n, 1), 0.0f);
    for (size_t i = 0; i < n; ++i) { pf3[3 * i] = static_cast<float>(pts[i].x); pf3[3 * i + 1] = static_cast<float>(pts[i].y); pf3[3 * i + 2] = static_cast<float>(pts[i].z); }
    bufs_["BKP"].type = 'f'; bufs_["BKO"].type = 'f';
    if (!upload("BKP", pf3.data(), 4 * pf3.size()) || !buf("BKO", 16 * std::max<size_t>(n, 1), 'f')) return false;
    // colEval's other buffers (positions, motion ...) are not used for a grid probe, but the kernel declares them
    Kernel& pk = kb_["bkProbe"];
    for (const std::string& name : pk.bufs) {
        if (bufs_.count(name) && bufs_[name].rid.is_valid()) continue;
        char t = 'f';
        for (const auto& kb : kBuffers) if (name == kb.first) t = kb.second;
        if (!buf(name, 64, t)) return false;
    }
    float pf[48] = {0};
    int pq[48] = {0};
    gridParams(pf, pq);
    if (!upload("PF", pf, sizeof(pf)) || !upload("PQ", pq, sizeof(pq))) return false;
    for (auto& kv : kb_)
        if (!bindSet(kv.second)) return false;
    dispatches_ = 0;
    const int64_t c = rd_->compute_list_begin();
    if (dirty) recordBake(c);
    dispatch(c, pk, static_cast<int>(n));
    rd_->compute_list_end();
    const PackedByteArray rb = rd_->buffer_get_data(bufs_["BKO"].rid, 0, static_cast<uint32_t>(16 * n));
    if (static_cast<size_t>(rb.size()) < 16 * n) { error_ = "evalBody: read-back too small"; return false; }
    out.resize(4 * n);
    std::memcpy(out.data(), rb.ptr(), 16 * n);
    lastBakeMs_ = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
    return true;
}

bool GpuStep::uploadGrid(const fl::SdfGrid& g) {
    bkValid_ = false;   // FINE / BRICK / COARSE now hold this grid, not the baked one
    const fl::SdfGrid::Raw r = g.raw();
    bufs_["BRICK"].type = 'i';
    bufs_["FINE"].type = 'f';
    bufs_["COARSE"].type = 'f';
    return upload("BRICK", r.brickOf->data(), 4 * r.brickOf->size()) && upload("FINE", r.fine->data(), 4 * r.fine->size()) &&
           upload("COARSE", r.coarse->data(), 4 * r.coarse->size());
}

bool GpuStep::stepFrame(fl::ClothSolver& s, const Scene& scene) {
    if (!ready()) { reason_ = error_; return false; }
    if (!scene.unsupported.empty()) { reason_ = scene.unsupported; return false; }
    const fl::SolverParams& p = s.params();
    if (s.vertexCount() == 0) { reason_ = "no cloth"; return false; }
    const auto t0 = std::chrono::steady_clock::now();
    if (!uploadModel(s)) { reason_ = model_.unsupported.empty() ? error_ : model_.unsupported; return false; }
    const fl::GpuModel& m = model_;
    const int N = m.n;

    // collision scene
    const bool bake = scene.bake.verts != nullptr;   // the body's grid is made on the GPU in this submission
    bool bakeDirty = false;
    if (bake) {
        if (!prepareBake(scene.bake, false, bakeDirty)) { reason_ = error_; return false; }
        gridHeld_.reset();   // a CPU grid uploaded later must replace what the bake wrote
    } else if (scene.grid != gridHeld_) {
        if (scene.grid && !scene.grid->empty() && !uploadGrid(*scene.grid)) { reason_ = error_; return false; }
        gridHeld_ = scene.grid;
    }
    const bool hasGrid = bake || (scene.grid && !scene.grid->empty());
    std::vector<float> cl;
    for (size_t k = 0; k + 1 < scene.planes.size(); k += 2)
        for (const fl::Vec3& v : {scene.planes[k], scene.planes[k + 1]}) { cl.push_back(static_cast<float>(v.x)); cl.push_back(static_cast<float>(v.y)); cl.push_back(static_cast<float>(v.z)); }
    for (fl::Real v : scene.spheres) cl.push_back(static_cast<float>(v));
    for (fl::Real v : scene.boxes) cl.push_back(static_cast<float>(v));
    const int nPlanes = static_cast<int>(scene.planes.size() / 2), nSpheres = static_cast<int>(scene.spheres.size() / 4),
              nBoxes = static_cast<int>(scene.boxes.size() / 15);
    const bool anyCollider = hasGrid || nPlanes || nSpheres || nBoxes;

    // parameters
    const bool bodyMoves = static_cast<int>(s.colliderMotion().size()) == N;
    const int S = (bodyMoves && p.movingSubsteps > 0) ? p.movingSubsteps : s.effectiveSubsteps();
    s.noteGpuFrameSubsteps(S);
    const double h = p.dt / S;
    float pf[48] = {0};
    int pq[48] = {0};
    pf[0] = static_cast<float>(h);
    pf[1] = static_cast<float>(1.0 / (h * h));
    pf[2] = static_cast<float>(p.gravity.x); pf[3] = static_cast<float>(p.gravity.y); pf[4] = static_cast<float>(p.gravity.z);
    pf[5] = static_cast<float>(s.seamScaleNow());
    pf[24] = static_cast<float>(s.pointSeamScaleNow());   // point seams (tacks): not switched off by seam_scale
    pf[6] = static_cast<float>(p.contactBand);
    pf[7] = static_cast<float>(p.frictionSlipVelocity * h);
    pf[8] = static_cast<float>(1.0 / S);
    pf[9] = static_cast<float>(1.0 + p.strainLimit);
    pf[10] = static_cast<float>(p.cgTolerance);
    pf[11] = 1e-6f;
    pq[0] = N; pq[1] = m.nTri; pq[2] = m.nBend; pq[3] = m.nSeam; pq[4] = m.nnz;
    pq[5] = s.gpuTension() ? 1 : 0;
    if (bake) gridParams(pf, pq);
    else if (hasGrid) {
        const fl::SdfGrid::Raw r = scene.grid->raw();
        pf[12] = static_cast<float>(r.fo.x); pf[13] = static_cast<float>(r.fo.y); pf[14] = static_cast<float>(r.fo.z);
        pf[15] = static_cast<float>(r.fh); pf[16] = static_cast<float>(r.finv);
        pf[17] = static_cast<float>(r.co.x); pf[18] = static_cast<float>(r.co.y); pf[19] = static_cast<float>(r.co.z);
        pf[20] = static_cast<float>(r.ch); pf[21] = static_cast<float>(r.cinv);
        pq[6] = 1; pq[7] = r.bnx; pq[8] = r.bny; pq[9] = r.bnz; pq[10] = r.cnx; pq[11] = r.cny; pq[12] = r.cnz;
    }
    pq[13] = nPlanes; pq[14] = nSpheres; pq[15] = nBoxes;
    const std::vector<fl::Vec3>& mot = s.colliderMotion();
    pq[16] = static_cast<int>(mot.size()) == N ? 1 : 0;
    pq[17] = (p.bodyFrictionMode == 2 && anyCollider) ? 1 : 0;
    pq[18] = p.bodyPushAfterSolve ? 1 : 0;
    pq[19] = anyCollider ? 1 : 0;
    pq[20] = 2 * groupsMax_;
    pq[21] = p.selfCollision ? 1 : 0;
    pq[22] = m.hashTable;
    pq[23] = hashCap_;
    pq[24] = p.contactVelocityFilter ? ((p.cvfKnit && knitAny_ && p.strainLimit > 0) ? 2 : 1) : 0;
    pf[25] = static_cast<float>(p.selfFriction);
    pf[27] = static_cast<float>(p.cgToleranceLater);
    pf[28] = s.sleeping() ? 1.0f : (s.relaxing() ? 2.0f : 0.0f);   // 1 asleep (no velocity, sleep grip), 2 sewing without momentum (no velocity)
    pf[29] = static_cast<float>(p.sleepGrip);
    pf[30] = static_cast<float>(p.newtonTolerance);
    const float dampMask = s.relaxing() ? 0.0f : 1.0f;
    pf[31] = dampMask * static_cast<float>(p.stretchDamping / h);
    pf[32] = dampMask * static_cast<float>(p.shearDamping / h);
    pf[33] = dampMask * static_cast<float>(p.bendDamping / h);
    pf[34] = dampMask * static_cast<float>(p.seamDamping / h);
    pf[35] = static_cast<float>(p.seamHuberDelta);
    pf[36] = static_cast<float>(p.contactALStiffness);
    pf[37] = static_cast<float>(p.contactALElasticScale);
    pf[38] = static_cast<float>(p.contactDamping / h);
    pf[39] = static_cast<float>(p.cgAmgOmega);
    const bool useAl = p.contactAL && anyCollider;
    pq[26] = useAl ? 1 : 0;
    pq[27] = m.amgNc;
    pq[28] = m.amgCNnz;
    pq[29] = std::max(1, p.cgAmgCoarseIters);
    pq[30] = p.cgAmgMode;
    pf[22] = 1.0f / m.hashCell;
    pf[23] = static_cast<float>(p.selfThickness);
    // Jacobi rounds of self collision. Two layers dropped on a sphere (gpu_step_check scene 4, 90 frames): upper-layer
    // vertices under the lower layer / kinetic energy at the end: 2 rounds 107 / -, 4 rounds 3 / 4e-4 J, 8 rounds 20 /
    // 0.026 J (jitter); summed instead of averaged corrections 1 / 0.01 J (jitter). The CPU (Gauss-Seidel): 0 / 1e-4 J.
    const int selfRounds = 4;

    // state
    std::vector<fl::Vec3> x, v, nrm;
    std::vector<fl::Real> force, phi, alLam;
    s.gpuState(x, v, force, phi, nrm);
    s.gpuAlState(alLam);
    std::vector<float> ff(N), pp(N), fa(2 * N, 0.0f);
    for (int i = 0; i < N; ++i) { ff[i] = static_cast<float>(force[i]); pp[i] = static_cast<float>(std::min<fl::Real>(phi[i], 1e30)); fa[2 * i] = static_cast<float>(alLam[i]); }
    const int zeros[16] = {0};
    const float fzeros[16] = {0};
    bool ok = upload("PF", pf, sizeof(pf)) && upload("PQ", pq, sizeof(pq)) && upload("CL", cl.data(), 4 * cl.size()) &&
              upload("XP", flat3(x).data(), 12 * static_cast<size_t>(N)) && upload("V", flat3(v).data(), 12 * static_cast<size_t>(N)) &&
              upload("RF", ff.data(), 4 * static_cast<size_t>(N)) && upload("CPHI", pp.data(), 4 * static_cast<size_t>(N)) &&
              upload("CN", flat3(nrm).data(), 12 * static_cast<size_t>(N)) && upload("AL", fa.data(), 8 * static_cast<size_t>(N)) &&
              upload("FL", zeros, sizeof(zeros)) && upload("SC", fzeros, sizeof(fzeros));
    if (ok && pq[16]) ok = upload("MOT", flat3(mot).data(), 12 * static_cast<size_t>(N));
    if (!ok) { reason_ = error_; return false; }
    for (auto& kv : k_)
        if (!bindSet(kv.second)) { reason_ = error_; return false; }
    if (bakeDirty)
        for (auto& kv : kb_)
            if (kv.first != "bkProbe" && !bindSet(kv.second)) { reason_ = error_; return false; }

    const auto tUp = std::chrono::steady_clock::now();
    // record the frame
    dispatches_ = 0;
    const int E = m.nTri + m.nBend + m.nSeam;
    const int gN = (N + 63) / 64, gAll = (N + E + 63) / 64;
    const int newtonIts = std::max(1, std::min((bodyMoves && p.newtonIterationsMoving > 0) ? p.newtonIterationsMoving : p.newtonIterations, 12));   // per substep (the fast policy: 1)
    const bool anyDamp = p.stretchDamping > 0 || p.shearDamping > 0 || p.bendDamping > 0 || p.seamDamping > 0;
    const bool useAmg = p.cgAmgMode >= 1 && m.amgNc > 0 && !(persistentCg_ && N <= pcgMax_);
    const int64_t c = rd_->compute_list_begin();
    if (bakeDirty) recordBake(c);
    for (int sub = 0; sub < S; ++sub) {
        if (anyDamp) dispatch(c, k_["recC0"], E);
        if (fusePre_) dispatch(c, k_["pre"], N, 0, 0, sub);
        else {
            dispatch(c, k_["predict"], N);
            if (pq[17]) dispatch(c, k_["fricLag"], N);
            dispatch(c, k_["contact"], N, 0, 0, sub);
        }
        for (int nit = 0; nit < newtonIts; ++nit) {
            const int cgCap = std::max(1, (nit > 0 && p.cgMaxIterationsLater > 0) ? p.cgMaxIterationsLater : p.cgMaxIterations);   // later iterations: a few CG steps
            if (nit > 0) dispatch(c, k_["contact"], N, 1, 0, sub);   // the second and later iterations lift/eval at the new positions (pc.y=1 -> skip if FL[4]!=0)
            dispatch(c, k_["elem"], E);
            dispatch(c, k_["gatherK"], m.nnz);
            const bool pcg = persistentCg_ && N <= pcgMax_;
            if (fuseVi_) dispatch(c, k_["vertexInit"], N);
            else {
                dispatch(c, k_["vertex"], N);
                dispatch(c, k_["cgInit"], N);
            }
            if (pcg) {
                if (!fuseVi_) dispatch(c, k_["cgAp0"], N, gN);
                dispatchOne(c, k_["cgAll"], N, gN, cgCap, (fuseVi_ ? 1 : 0) | (nit > 0 ? 2 : 0));
            } else if (useAmg) {
                dispatch(c, k_["amgAsm"], m.amgCNnz);
                dispatch(c, k_["amgPinv"], m.amgNc);
                recordAmgVcycle(c, N, gN, 1, 1 | 128, nit, p.cgAmgMode);
                dispatch(c, k_["amgCgP0"], N);
                for (int it = 0; it < cgCap; ++it) {
                    const int q = it & 1;
                    dispatch(c, k_["amgCgUpd"], N, gN, it);
                    recordAmgVcycle(c, N, gN, 2 - q, 2 - q, nit, p.cgAmgMode);
                    dispatch(c, k_["amgCgP"], N, gN, it);
                }
                if (cgRes_) dispatch(c, k_["cgRes"], 1);
            } else {
                dispatch(c, k_["cgAp0"], N, gN);
                for (int it = 0; it < cgCap; ++it) {
                    dispatch(c, k_["cgUpd"], N, gN, it);
                    dispatch(c, k_["cgP"], N, gN, it, nit > 0 ? 1 : 0);
                }
                if (cgRes_) dispatch(c, k_["cgRes"], 1);
            }
            lineSearch(c, N, E, gAll, sub);
        }
        if (useAl) dispatch(c, k_["alUpdate"], N, 0, 0, sub);
        if (pq[24] == 2) dispatch(c, k_["saveU0"], N);   // knit vertices: the filter's reference is the solve before the strain limit
        if (p.strainLimit > 0) {
            if (persistentStrain_) dispatchOne(c, k_["strainAll"], static_cast<int>(m.colStart.size()) - 1, std::max(1, p.strainLimitPasses));
            else
                for (int pass = 0; pass < std::max(1, p.strainLimitPasses); ++pass)
                    for (size_t col = 0; col + 1 < m.colStart.size(); ++col)
                        dispatch(c, k_["strain"], m.colStart[col + 1] - m.colStart[col], m.colStart[col]);
        }
        if (fusePost_ && !p.selfCollision) { dispatch(c, k_["post"], N, 0, 0, sub); continue; }
        if (pq[24]) dispatch(c, k_["saveU"], N);
        if (!useAl) dispatch(c, k_["body"], N, 0, 0, sub);
        if (p.selfCollision) {
            dispatch(c, k_["selfClear"], std::max(m.hashTable + 1, N));
            dispatch(c, k_["selfCount"], m.nTri);
            dispatch(c, k_["selfScan"], 64);
            dispatch(c, k_["selfFill"], m.nTri);
            const int nEdges = static_cast<int>(m.edgeA.size());
            for (int round = 0; round < selfRounds; ++round) {
                dispatch(c, k_["selfDetect"], N);
                if (nEdges > 0 && (round & 1) == 0) dispatch(c, k_["selfEdge"], nEdges);
                dispatch(c, k_["selfApply"], N);
            }
            dispatch(c, k_["body"], N, 0, 0, sub);
        }
        dispatch(c, k_["velocity"], N);
    }
    rd_->compute_list_end();
    // The results are gathered into one buffer and read back once: every buffer_get_data waits for the device on its
    // own, and six of them cost about 120 ms a frame on the M3 while the editor draws (live drape, 2026-10-29).
    const size_t n12 = 12 * static_cast<size_t>(N), n4 = 4 * static_cast<size_t>(N);
    const size_t oX = 0, oV = n12, oF = 2 * n12, oP = 2 * n12 + n4, oN = 2 * n12 + 2 * n4, oAl = 3 * n12 + 2 * n4, oFl = 3 * n12 + 4 * n4;
    const size_t rbBytes = oFl + 16;
    if (!buf("RB", rbBytes, 'f')) return false;
    {
        const RID rb = bufs_["RB"].rid;
        const struct { const char* n; size_t off, bytes; } parts[] = {
            {"XP", oX, n12}, {"V", oV, n12}, {"RF", oF, n4}, {"CPHI", oP, n4}, {"CN", oN, n12}, {"AL", oAl, 2 * n4}, {"FL", oFl, 16}};
        for (const auto& pt : parts)
            if (rd_->buffer_copy(bufs_[pt.n].rid, rb, 0, static_cast<uint32_t>(pt.off), static_cast<uint32_t>(pt.bytes)) != godot::OK) {
                error_ = reason_ = std::string("buffer_copy failed for ") + pt.n;
                return false;
            }
    }
    const auto t1 = std::chrono::steady_clock::now();
    // No submit() + sync(): buffer_get_data submits everything recorded and waits for it itself, so the frame costs one
    // trip to the device instead of two (each trip queues behind the editor's own drawing). lastGpuMs_ is then 0 and
    // lastReadMs_ holds the GPU time too.
    const auto t2 = t1;

    // read back
    const PackedByteArray rbd = rd_->buffer_get_data(bufs_["RB"].rid, 0, static_cast<uint32_t>(rbBytes));
    if (static_cast<size_t>(rbd.size()) < rbBytes) {
        error_ = reason_ = "buffer_get_data returned too little";
        return false;
    }
    const uint8_t* rbp = rbd.ptr();
    const float* fx = reinterpret_cast<const float*>(rbp + oX);
    const float* fv = reinterpret_cast<const float*>(rbp + oV);
    const float* fF = reinterpret_cast<const float*>(rbp + oF);
    const float* fP = reinterpret_cast<const float*>(rbp + oP);
    const float* fN = reinterpret_cast<const float*>(rbp + oN);
    const float* fAl = reinterpret_cast<const float*>(rbp + oAl);
    for (int i = 0; i < N; ++i) {
        x[i] = fl::Vec3(fx[3 * i], fx[3 * i + 1], fx[3 * i + 2]);
        v[i] = fl::Vec3(fv[3 * i], fv[3 * i + 1], fv[3 * i + 2]);
        force[i] = fF[i];
        phi[i] = fP[i] >= 1e29f ? 1e30 : fP[i];
        nrm[i] = fl::Vec3(fN[3 * i], fN[3 * i + 1], fN[3 * i + 2]);
        alLam[i] = fAl[2 * i];
    }
    int fl4[4];
    std::memcpy(fl4, rbp + oFl, sizeof(fl4));
    if (cgRes_) {   // diagnostics: the CG's final relative residuals of this frame (one line every 20 frames)
        const PackedByteArray scb = rd_->buffer_get_data(bufs_["SC"].rid, 0, 64);
        if (scb.size() >= 40 && frames_ % 20 == 0) {
            const float* sc = reinterpret_cast<const float*>(scb.ptr());
            std::fprintf(stderr, "CGRES frame %lld: %.0f solves, mean final residual %.2e, worst %.2e (tol %.0e, cap %d) [pap=%.2e rzOld=%.2e rzNew=%.2e stop=%.0f]\n", frames_, sc[4], sc[4] > 0 ? sc[3] / sc[4] : 0.0f, sc[5], p.cgTolerance, p.cgMaxIterations, sc[6], sc[7], sc[8], sc[9]);
        }
    }
    lastCgIts_ = fl4[2];
    lastLsRejects_ = fl4[3];
    if (useAl) s.setGpuAlState(alLam);
    s.gpuEndFrame(x, v, force, phi, nrm);
    lastDispatches_ = dispatches_;
    lastGpuMs_ = std::chrono::duration<double, std::milli>(t2 - t1).count();
    auto ms = [](auto a, auto b) { return std::chrono::duration<double, std::milli>(b - a).count(); };
    lastUploadMs_ = ms(t0, tUp);
    lastRecordMs_ = ms(tUp, t1);
    lastReadMs_ = ms(t2, std::chrono::steady_clock::now());
    lastMs_ = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
    ring_[frames_ & 63] = lastMs_;
    ++frames_;
    reason_.clear();
    return true;
}
