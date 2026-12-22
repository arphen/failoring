// The body's distance grid baked on the GPU (included by gpu_step.cpp inside its anonymous namespace; docs/GPU_SOLVER_NOTES.md,
// "The body bake on the GPU"). The same field fl::SdfGrid::bake makes on the CPU in 80-120 ms, in the layout the solver kernels
// read (kSdfLib: evalFine / evalCoarse), so the grid never leaves the GPU.
//
//   triangles   bkTri: one record per triangle (a, b, c, unit normal; a zero normal marks a degenerate sliver).
//   buried skin bkBClear / bkBInsert: the triangles in a 4 mm grid over (y, z) (linked lists, no sort); bkBuried: the winding number
//               at four points 1 mm outside each triangle (a ray along +x through the lists), 2 or more inside = buried
//               (SdfGridParams::dropBuried: buried skin counts for inside / outside but not for the distance).
//   signs       bkRClear / bkRows: per level the crossings of the mesh with the rows of samples along +x (x and +-1 by the normal),
//               appended with an atomic counter per row; the winding number of a sample is the sum of the signs beyond it.
//   fine level  bkFClear / bkFSplat: every visible triangle writes its exact distance to the samples within `reach` of its box
//               (atomicMin on the bits of the squared distance, which order like the floats), so each sample holds the exact distance to
//               the nearest triangle when that is within reach and nothing otherwise; bkFSign: sign, 1e30 where nothing was written.
//               The layout is the CPU's brick order with every brick present (the evalFine of kSdfLib reads it with PQ[25] = 1).
//   coarse      bkCClear / bkCSplat / bkCTri: exact seeds within one cell of the triangles (the nearest triangle's id kept), bkCJfa: jump
//               flooding with exact distances to the carried triangles (steps n/2 ... 1 and 1 again), bkCOut: sign.
//   probe       bkProbe: colEval at points, for the tests.
//
// Buffers (BK*): BKV vertices (3 floats), BKT indices (3 ints), BKG triangle records (12 floats), BKBUR buried flags, BKH / BKN / BKE
// bucket heads, entry next, entry triangle, BKC entry counter, BKRC row counts, BKRX row crossings (x, sign), BKD / BKCD squared distance
// bits, BKCT / BKCD2 / BKCT2 the coarse carried triangle and the jump-flooding twins, BKP / BKO probe points and results.
// BKI (ints)   0 triangles, 1 vertices, 2 fine rows along y, 3 fine rows along z, 4-6 fine samples per axis, 7-9 fine bricks per axis,
//              10-12 coarse samples per axis, 13 crossings per row (CAP), 14 dropBuried, 15-16 bucket cells along y and z, 17 entry capacity
// BKF (floats) 0-2 fine origin, 3 h, 4 1/h, 5-7 coarse origin, 8 ch, 9 1/ch, 10 reach^2, 11 reach, 12-13 bucket origin (y, z), 14 bucket
//              cell, 15 1 / cell, 16-17 fine row shift (y, z), 18-19 coarse row shift, 20 buried offset

const char* kBakeLib = R"GLSL(
vec3 tA(int t) { return vec3(BKG[12 * t], BKG[12 * t + 1], BKG[12 * t + 2]); }
vec3 tB(int t) { return vec3(BKG[12 * t + 3], BKG[12 * t + 4], BKG[12 * t + 5]); }
vec3 tC(int t) { return vec3(BKG[12 * t + 6], BKG[12 * t + 7], BKG[12 * t + 8]); }
vec3 tN(int t) { return vec3(BKG[12 * t + 9], BKG[12 * t + 10], BKG[12 * t + 11]); }
bool tOk(int t) { vec3 n = tN(t); return dot(n, n) > 0.5; }
const int INFBITS = 0x7149F2CA;   // 1e30 as float bits: "empty" (not infinity: Metal compiles with fast-math, where infinity and its comparisons are undefined)
// squared distance from p to the triangle (Ericson, Real-Time Collision Detection 5.1.5), as fl's Mesh::dist2
float dist2Tri(vec3 p, vec3 a, vec3 b, vec3 c) {
    vec3 ab = b - a, ac = c - a, ap = p - a;
    float d1 = dot(ab, ap), d2 = dot(ac, ap);
    vec3 q;
    if (d1 <= 0.0 && d2 <= 0.0) q = a;
    else {
        vec3 bp = p - b;
        float d3 = dot(ab, bp), d4 = dot(ac, bp);
        if (d3 >= 0.0 && d4 <= d3) q = b;
        else {
            float vc = d1 * d4 - d3 * d2;
            if (vc <= 0.0 && d1 >= 0.0 && d3 <= 0.0) q = a + ab * (d1 / (d1 - d3));
            else {
                vec3 cp = p - c;
                float d5 = dot(ab, cp), d6 = dot(ac, cp);
                if (d6 >= 0.0 && d5 <= d6) q = c;
                else {
                    float vb = d5 * d2 - d1 * d6;
                    if (vb <= 0.0 && d2 >= 0.0 && d6 <= 0.0) q = a + ac * (d2 / (d2 - d6));
                    else {
                        float va = d3 * d6 - d5 * d4;
                        if (va <= 0.0 && (d4 - d3) >= 0.0 && (d5 - d6) >= 0.0) q = b + (c - b) * ((d4 - d3) / ((d4 - d3) + (d5 - d6)));
                        else {
                            float den = 1.0 / (va + vb + vc);
                            q = a + ab * (vb * den) + ac * (vc * den);
                        }
                    }
                }
            }
        }
    }
    vec3 d = p - q;
    return dot(d, d);
}
// the +x ray through (y, z) against triangle t: the x of the crossing (the edge functions antisymmetric in the vertex order, so
// two triangles sharing an edge agree on which one a ray near it hits)
bool rayHit(int t, float y, float z, out float x) {
    vec3 a = tA(t), b = tB(t), c = tC(t);
    float ay = a.y - y, az = a.z - z, by = b.y - y, bz = b.z - z, cy = c.y - y, cz = c.z - z;
    float wa = by * cz - bz * cy, wb = cy * az - cz * ay, wc = ay * bz - az * by;
    if (!((wa >= 0.0 && wb >= 0.0 && wc >= 0.0) || (wa <= 0.0 && wb <= 0.0 && wc <= 0.0))) return false;
    float s = wa + wb + wc;
    if (abs(s) < 1e-20) return false;
    x = (wa * a.x + wb * b.x + wc * c.x) / s;
    return true;
}
int windingRow(float x, int r) {
    int cap = BKI[13];
    int cnt = min(BKRC[r], cap), w = 0;
    for (int q = 0; q < cnt; ++q) {
        int o = 2 * (r * cap + q);
        if (BKRX[o] > x) w += int(BKRX[o + 1]);
    }
    return w;
}
// brick-major index of fine sample (i, j, k): bricks of 2 x 2 x 2, x fastest, brick table order (every brick present)
int fineIndex(int i, int j, int k) {
    int bnx = BKI[7], bny = BKI[8];
    return ((((k >> 1) * bny + (j >> 1)) * bnx + (i >> 1)) << 3) + ((((k & 1) << 1) + (j & 1)) << 1) + (i & 1);
}
void fineCoords(int s, out int i, out int j, out int k) {
    int bnx = BKI[7], bny = BKI[8];
    int b = s >> 3, l = s & 7;
    i = ((b % bnx) << 1) + (l & 1);
    j = (((b / bnx) % bny) << 1) + ((l >> 1) & 1);
    k = ((b / (bnx * bny)) << 1) + (l >> 2);
}
void coarseCoords(int s, out int i, out int j, out int k) {
    int cnx = BKI[10], cny = BKI[11];
    i = s % cnx; j = (s / cnx) % cny; k = s / (cnx * cny);
}
)GLSL";

const KernelSrc kBakeKernels[] = {
    {"bkTri", 64, R"GLSL(
//BKLIB
void main() {
    int t = int(gl_GlobalInvocationID.x);
    if (t >= pc.x) return;
    vec3 a = LD3(BKV, BKT[3 * t]), b = LD3(BKV, BKT[3 * t + 1]), c = LD3(BKV, BKT[3 * t + 2]);
    vec3 cr = cross(b - a, c - a);
    float l = length(cr);
    vec3 n = l > 1e-14 ? cr / l : vec3(0.0);
    ST3(BKG, 4 * t, a); ST3(BKG, 4 * t + 1, b); ST3(BKG, 4 * t + 2, c); ST3(BKG, 4 * t + 3, n);
}
)GLSL"},
    {"bkBClear", 64, R"GLSL(
//BKLIB
void main() {
    int i = int(gl_GlobalInvocationID.x);
    if (i == 0) BKC[0] = 0;
    if (i >= pc.x) return;
    BKH[i] = -1;
}
)GLSL"},
    {"bkBInsert", 64, R"GLSL(
//BKLIB
void main() {
    int t = int(gl_GlobalInvocationID.x);
    if (t >= pc.x || !tOk(t)) return;
    vec3 a = tA(t), b = tB(t), c = tC(t);
    float inv = BKF[15], ly = BKF[12], lz = BKF[13];
    int ny = BKI[15], nz = BKI[16];
    int j0 = max(0, int((min(a.y, min(b.y, c.y)) - ly) * inv)), j1 = min(ny - 1, int((max(a.y, max(b.y, c.y)) - ly) * inv));
    int k0 = max(0, int((min(a.z, min(b.z, c.z)) - lz) * inv)), k1 = min(nz - 1, int((max(a.z, max(b.z, c.z)) - lz) * inv));
    for (int k = k0; k <= k1; ++k)
        for (int j = j0; j <= j1; ++j) {
            int e = atomicAdd(BKC[0], 1);
            if (e >= BKI[17]) return;
            BKE[e] = t;
            BKN[e] = atomicExchange(BKH[j + ny * k], e);
        }
}
)GLSL"},
    {"bkBuried", 64, R"GLSL(
//BKLIB
int windingAt(vec3 p) {
    float cell = BKF[14], inv = BKF[15];
    float y = p.y + 0.000137 * cell, z = p.z + 0.000263 * cell;
    int j = int((y - BKF[12]) * inv), k = int((z - BKF[13]) * inv);
    int ny = BKI[15], nz = BKI[16];
    if (j < 0 || k < 0 || j >= ny || k >= nz) return 0;
    int w = 0;
    for (int e = BKH[j + ny * k]; e >= 0; e = BKN[e]) {
        int t = BKE[e];
        float nx = BKG[12 * t + 9];
        if (nx == 0.0) continue;
        float x;
        if (rayHit(t, y, z, x) && x > p.x) w += nx > 0.0 ? 1 : -1;
    }
    return w;
}
void main() {
    int t = int(gl_GlobalInvocationID.x);
    if (t >= pc.x) return;
    if (BKI[14] == 0 || !tOk(t)) { BKBUR[t] = 0; return; }
    vec3 a = tA(t), b = tB(t), c = tC(t), n = tN(t);
    vec3 ctr = (a + b + c) / 3.0;
    vec3 pts[4] = vec3[4](ctr, (ctr + a) * 0.5, (ctr + b) * 0.5, (ctr + c) * 0.5);
    int in_ = 0;
    for (int q = 0; q < 4; ++q) in_ += windingAt(pts[q] + n * BKF[20]) > 0 ? 1 : 0;
    BKBUR[t] = in_ >= 2 ? 1 : 0;
}
)GLSL"},
    {"bkRClear", 64, R"GLSL(
//BKLIB
void main() {
    int i = int(gl_GlobalInvocationID.x);
    if (i >= pc.x) return;
    BKRC[i] = 0;
}
)GLSL"},
    // pc.y: 0 the fine level, 1 the coarse level
    {"bkRows", 64, R"GLSL(
//BKLIB
void main() {
    int t = int(gl_GlobalInvocationID.x);
    if (t >= pc.x || !tOk(t)) return;
    vec3 a = tA(t), b = tB(t), c = tC(t), n = tN(t);
    if (n.x == 0.0) return;
    float oy, oz, h, ey, ez;
    int ny, nz, base;
    if (pc.y == 0) { oy = BKF[1]; oz = BKF[2]; h = BKF[3]; ey = BKF[16]; ez = BKF[17]; ny = BKI[2]; nz = BKI[3]; base = 0; }
    else { oy = BKF[6]; oz = BKF[7]; h = BKF[8]; ey = BKF[18]; ez = BKF[19]; ny = BKI[11]; nz = BKI[12]; base = BKI[2] * BKI[3]; }
    float ylo = min(a.y, min(b.y, c.y)), yhi = max(a.y, max(b.y, c.y)), zlo = min(a.z, min(b.z, c.z)), zhi = max(a.z, max(b.z, c.z));
    int j0 = max(0, int(ceil((ylo - oy - ey) / h))), j1 = min(ny - 1, int(floor((yhi - oy - ey) / h)));
    int k0 = max(0, int(ceil((zlo - oz - ez) / h))), k1 = min(nz - 1, int(floor((zhi - oz - ez) / h)));
    int cap = BKI[13];
    float sg = n.x > 0.0 ? 1.0 : -1.0;
    for (int k = k0; k <= k1; ++k)
        for (int j = j0; j <= j1; ++j) {
            float x;
            if (!rayHit(t, oy + float(j) * h + ey, oz + float(k) * h + ez, x)) continue;
            int r = base + j + ny * k;
            int slot = atomicAdd(BKRC[r], 1);
            if (slot < cap) { int o = 2 * (r * cap + slot); BKRX[o] = x; BKRX[o + 1] = sg; }
        }
}
)GLSL"},
    {"bkFClear", 64, R"GLSL(
//BKLIB
void main() {
    int i = int(gl_GlobalInvocationID.x);
    if (i >= pc.x) return;
    BKD[i] = INFBITS;
}
)GLSL"},
    {"bkFSplat", 64, R"GLSL(
//BKLIB
void main() {
    int t = int(gl_GlobalInvocationID.x);
    if (t >= pc.x || !tOk(t) || BKBUR[t] != 0) return;
    vec3 a = tA(t), b = tB(t), c = tC(t), n = tN(t);
    vec3 fo = vec3(BKF[0], BKF[1], BKF[2]);
    float h = BKF[3], inv = BKF[4], reach = BKF[11], r2 = BKF[10];
    vec3 tlo = min(a, min(b, c)), thi = max(a, max(b, c));
    vec3 lo = tlo - vec3(reach), hi = thi + vec3(reach);
    int nsx = BKI[4], nsy = BKI[5], nsz = BKI[6];
    ivec3 i0 = max(ivec3(0), ivec3(ceil((lo - fo) * inv)));
    ivec3 i1 = min(ivec3(nsx - 1, nsy - 1, nsz - 1), ivec3(floor((hi - fo) * inv)));
    for (int k = i0.z; k <= i1.z; ++k) {
        float pz = fo.z + float(k) * h;
        float dz = max(0.0, max(tlo.z - pz, pz - thi.z));
        if (dz * dz > r2) continue;
        for (int j = i0.y; j <= i1.y; ++j) {
            float py = fo.y + float(j) * h;
            float dy = max(0.0, max(tlo.y - py, py - thi.y));
            float rem = r2 - dz * dz - dy * dy;
            if (rem < 0.0) continue;
            // the samples of this row within reach of the triangle's box (a rounded box): only those can be within reach of the triangle
            float dxm = sqrt(rem);
            int ia = max(i0.x, int(ceil((tlo.x - dxm - fo.x) * inv))), ib = min(i1.x, int(floor((thi.x + dxm - fo.x) * inv)));
            for (int i = ia; i <= ib; ++i) {
                vec3 p = vec3(fo.x + float(i) * h, py, pz);
                float pd = dot(p - a, n);
                if (pd * pd > r2) continue;
                int s = fineIndex(i, j, k);
                float cur = intBitsToFloat(BKD[s]);
                if (pd * pd >= cur) continue;   // the plane distance is a lower bound: a nearer triangle is already there
                float d2 = max(0.0, dist2Tri(p, a, b, c));
                if (d2 <= r2 && d2 < cur) atomicMin(BKD[s], floatBitsToInt(d2));
            }
        }
    }
}
)GLSL"},
    {"bkFSign", 64, R"GLSL(
//BKLIB
void main() {
    int s = int(gl_GlobalInvocationID.x);
    if (s >= pc.x) return;
    float d2 = intBitsToFloat(BKD[s]);
    if (!(d2 <= BKF[10])) { FINE[s] = 1e30; return; }
    int i, j, k;
    fineCoords(s, i, j, k);
    int w = windingRow(BKF[0] + float(i) * BKF[3], j + BKI[2] * k);
    float d = sqrt(d2);
    FINE[s] = w > 0 ? -d : d;
}
)GLSL"},
    {"bkCClear", 64, R"GLSL(
//BKLIB
void main() {
    int s = int(gl_GlobalInvocationID.x);
    if (s >= pc.x) return;
    BKCD[s] = INFBITS; BKCT[s] = -1;
}
)GLSL"},
    // seeds: exact distances within one coarse cell of every visible triangle
    {"bkCSplat", 64, R"GLSL(
//BKLIB
void main() {
    int t = int(gl_GlobalInvocationID.x);
    if (t >= pc.x || !tOk(t) || BKBUR[t] != 0) return;
    vec3 a = tA(t), b = tB(t), c = tC(t), n = tN(t);
    vec3 co = vec3(BKF[5], BKF[6], BKF[7]);
    float ch = BKF[8], inv = BKF[9];
    vec3 lo = min(a, min(b, c)) - vec3(ch), hi = max(a, max(b, c)) + vec3(ch);
    int cnx = BKI[10], cny = BKI[11], cnz = BKI[12];
    ivec3 i0 = max(ivec3(0), ivec3(ceil((lo - co) * inv)));
    ivec3 i1 = min(ivec3(cnx - 1, cny - 1, cnz - 1), ivec3(floor((hi - co) * inv)));
    for (int k = i0.z; k <= i1.z; ++k)
        for (int j = i0.y; j <= i1.y; ++j)
            for (int i = i0.x; i <= i1.x; ++i) {
                int s = (k * cny + j) * cnx + i;
                vec3 p = co + vec3(float(i), float(j), float(k)) * ch;
                float pd = dot(p - a, n);
                if (pd * pd >= intBitsToFloat(BKCD[s])) continue;
                float d2 = max(0.0, dist2Tri(p, a, b, c));
                if (d2 < intBitsToFloat(BKCD[s])) atomicMin(BKCD[s], floatBitsToInt(d2));
            }
}
)GLSL"},
    // the triangle that gave each seed its distance (any of equal ones; the compare has a little slack, two kernels may round differently)
    {"bkCTri", 64, R"GLSL(
//BKLIB
void main() {
    int t = int(gl_GlobalInvocationID.x);
    if (t >= pc.x || !tOk(t) || BKBUR[t] != 0) return;
    vec3 a = tA(t), b = tB(t), c = tC(t), n = tN(t);
    vec3 co = vec3(BKF[5], BKF[6], BKF[7]);
    float ch = BKF[8], inv = BKF[9];
    vec3 lo = min(a, min(b, c)) - vec3(ch), hi = max(a, max(b, c)) + vec3(ch);
    int cnx = BKI[10], cny = BKI[11], cnz = BKI[12];
    ivec3 i0 = max(ivec3(0), ivec3(ceil((lo - co) * inv)));
    ivec3 i1 = min(ivec3(cnx - 1, cny - 1, cnz - 1), ivec3(floor((hi - co) * inv)));
    for (int k = i0.z; k <= i1.z; ++k)
        for (int j = i0.y; j <= i1.y; ++j)
            for (int i = i0.x; i <= i1.x; ++i) {
                int s = (k * cny + j) * cnx + i;
                float best = intBitsToFloat(BKCD[s]);
                if (!(best < 1e30)) continue;
                vec3 p = co + vec3(float(i), float(j), float(k)) * ch;
                float pd = dot(p - a, n);
                if (pd * pd > best * 1.0001 + 1e-12) continue;
                float d2 = max(0.0, dist2Tri(p, a, b, c));
                if (d2 <= best * 1.0001 + 1e-12) atomicExchange(BKCT[s], t);
            }
}
)GLSL"},
    // one jump-flooding pass: pc.y the step, pc.z 0 reads (BKCD, BKCT) and writes the twins, 1 the other way round
    {"bkCJfa", 64, R"GLSL(
//BKLIB
void main() {
    int s = int(gl_GlobalInvocationID.x);
    if (s >= pc.x) return;
    int i, j, k;
    coarseCoords(s, i, j, k);
    int cnx = BKI[10], cny = BKI[11], cnz = BKI[12];
    vec3 p = vec3(BKF[5], BKF[6], BKF[7]) + vec3(float(i), float(j), float(k)) * BKF[8];
    float bestD; int bestT;
    if (pc.z == 0) { bestD = intBitsToFloat(BKCD[s]); bestT = BKCT[s]; }
    else { bestD = intBitsToFloat(BKCD2[s]); bestT = BKCT2[s]; }
    int st = pc.y;
    for (int dz = -1; dz <= 1; ++dz)
        for (int dy = -1; dy <= 1; ++dy)
            for (int dx = -1; dx <= 1; ++dx) {
                if (dx == 0 && dy == 0 && dz == 0) continue;
                int ni = i + dx * st, nj = j + dy * st, nk = k + dz * st;
                if (ni < 0 || nj < 0 || nk < 0 || ni >= cnx || nj >= cny || nk >= cnz) continue;
                int ns = (nk * cny + nj) * cnx + ni;
                int nt = pc.z == 0 ? BKCT[ns] : BKCT2[ns];
                if (nt < 0) continue;
                float d2 = dist2Tri(p, tA(nt), tB(nt), tC(nt));
                if (d2 < bestD) { bestD = d2; bestT = nt; }
            }
    if (pc.z == 0) { BKCD2[s] = floatBitsToInt(bestD); BKCT2[s] = bestT; }
    else { BKCD[s] = floatBitsToInt(bestD); BKCT[s] = bestT; }
}
)GLSL"},
    // the coarse level from the flooding result: pc.y which pair holds it (0 BKCD, 1 BKCD2)
    {"bkCOut", 64, R"GLSL(
//BKLIB
void main() {
    int s = int(gl_GlobalInvocationID.x);
    if (s >= pc.x) return;
    float d2 = pc.y == 0 ? intBitsToFloat(BKCD[s]) : intBitsToFloat(BKCD2[s]);
    if (!(d2 < 1e30)) { COARSE[s] = 1e30; return; }
    int i, j, k;
    coarseCoords(s, i, j, k);
    int w = windingRow(BKF[5] + float(i) * BKF[8], BKI[2] * BKI[3] + j + BKI[11] * k);
    float d = sqrt(d2);
    COARSE[s] = w > 0 ? -d : d;
}
)GLSL"},
    // colEval of the points BKP (3 floats each) into BKO (distance, normal)
    {"bkProbe", 64, R"GLSL(
void main() {
    int i = int(gl_GlobalInvocationID.x);
    if (i >= pc.x) return;
    vec3 n;
    float d = colEval(LD3(BKP, i), vec3(0.0), n);
    BKO[4 * i] = d; BKO[4 * i + 1] = n.x; BKO[4 * i + 2] = n.y; BKO[4 * i + 3] = n.z;
}
)GLSL"},
};
