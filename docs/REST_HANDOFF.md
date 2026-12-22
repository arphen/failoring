# Rest stability of the fast solve: what was done, what is measured, what is next

## Intent (the user's words, binding on whoever continues)

"There is now a report pushed by the other agent, start working on it. I want better performance and fidelity, I just want to pull
all the stops we can. I understand my MacBook isn't exactly the best hardware but it's what a lot of people use, so if it's going to
be useful it needs to cater to consumer hardware, and I want to go as far as we can in making it feel good. Obviously for final renders
we can't do it in real time, I understand that, but I'm sure we can still make a lot of improvements."

"I don't want an agent telling me 'better to shoot low'. I want the improvements if they're possible and meaningful. No lowballing
with 'gaps exist and are documented'."

What that means for the work: a gap is a to-do, not a finding. Do not stop at "documented and deferred". If an improvement is
possible and meaningful (rest, speed, fidelity, look), do it, measure it, and keep going down the roadmap. Targets are the
M3-class laptop (8 cores, 16 GB, Metal), not a CUDA workstation. Be honest about numbers (below), but honesty is not a reason to
aim low. The user also asked that long computations are not wasted: every run bounded, no mistakes in anything that takes minutes.

Session of 2026-10-30, working from `docs/RESEARCH_RESULTS_SOLVER.md` (research report, branch `live-drape`), failure 1
("never comes to rest"). **Nothing is committed.** The working tree has the changes below; `godot/bin/libfailoring.dylib` is a
local build product (rebuilt with `tools/build_gdext.sh`, never commit it). Another session (`failoring-8b`) may use the same
tree, so check `git status` first.

## Session 4 (2026-12-13 to 2026-12-22): AMG, Kelvin-Voigt damping, Pseudo-Huber seams, GPU AL / selfEdge, review fixes.

- `cloth_core/src/cloth_amg.cpp` (two-level smoothed-aggregation preconditioner) is wired into CMake, CPU, and GPU and **enabled by default** for `nv > 1024` in `godot/plan_loader.gd` (`FL_AMG=0` disables; `FL_AMG=2` now also keeps the tuned defaults). Note: GPU treats `cgAmgMode >= 3` as 2-sweep Chebyshev (mode 4 BGS is CPU-only), uses float32 regularization `max(1e-6, 1e-4 * tr)` vs CPU double `max(1e-12, 1e-8 * tr)`, and clamps `cg_amg_coarse_iters` to `>= 1`.
- Kelvin-Voigt strain-rate damping (`stretch_damping`, `shear_damping`, `bend_damping`), Pseudo-Huber seams (`seam_huber_delta`), GPU `contactAL`, and GPU `selfEdge` anti-tunneling were also added.
- Review fixes (2026-12-22): `body_eval()` mutex locking in `FailoringSim`, `max(0.0, d2)` and `atomicExchange` in `gpu_bake_kernels.inc`, `red0/red1[128]` for non-Apple subgroups, `pushE` clamp, `rz` zero guards in `cloth_amg.cpp` and `gpu_step.cpp`, `nFine64` overflow guard, `solidify_cloth_frame` safe rim normals, and `FL_SUBMOV=0` / `FL_AMG=2` fixes in `plan_loader.gd`.

## Session 3 (2026-11-16): garments stay on (knit limit 20 %, sewing without momentum). Nothing committed.

The user's report: a tee slid off the body in a Render (Ultra, catwalk), skin showed everywhere while the garment was sewn, the robe fell weird.
Reproduced with two new probes: `godot/tests/render_probe.tscn` (the Render's simulation, `ShowcasePrerender.work`, for several solver variants in one
launch, with pictures) and `godot/tests/wear_probe.tscn` (the editor's timeline and the walk after it, pictures of the 3D view, `FL_TRACE=n` per frame).

1. **The knit strain limit of 100 % (Step 3/4) made knits a rubber sheet.** Tee, Ultra, catwalk: the neckline stretched over the shoulders and the tee
   ended at the hips (top of the garment 1.42 -> 1.09 m; of eight switches only `FL_STRAINSOFT=0` kept it on). At Preview it sagged 8 cm in 6 s of walking
   and came off one shoulder. **Now 20 %** (`plan_loader.gd` `KNIT_STRAIN_LIMIT`; 10 % and 30 % also hold): the top moves 1.0 cm through the catwalk, the
   Preview hem stays (0.765 -> 0.762 m in 10 s). Cost, measured with `sleep_walk_probe` (tee): walk flutter 0.21 / 0.70 mm (0.13 / 0.43 at 100 %), 6 wake-ups
   in 90 frames of idle breath (0 before), largest edge strain 63 % (the passes do not enforce the limit fully). To do: the material's J-curve
   (`lock_strain_warp / weft`, `lock_stiffness_ratio`, already in the CPU and GPU solver) instead of a tight clamp: stiffening inside the solve has no
   clamp to turn into velocity. Not measured yet.
2. **The start of the drape was a snap.** The start pose's strain and the seam gaps (up to 14 cm) were released with momentum: 0.3 J "Energy spike", a
   robe's fronts blown off the chest, a tee's hem over the belly. **`SolverParams::relaxFrames`** (`relax_frames`, set to the seam ramp's 20 frames by
   `plan_loader.gd` for the fast policy, `FL_RELAX=0` = old): until the widest seam gap is under 1 cm (at most 3 x relaxFrames) the velocity is dropped after
   every substep and the body does not rub (with friction the pieces did not slide to their seams: 140 mm open at frame 15). CPU and GPU (`PF[28] = 2`).
   Robe at Preview: seam gap 118 -> 6 mm with zero kinetic energy, then 0.1 J as it drops onto the body.
3. `prerender.gd` `GPU_VERSION` 3 (the cached renders show the garment sliding off); `garment_health.gd` checks open seams from frame 62 (the sewing is slower).

Checked: tee Ultra catwalk, tee Preview editor walk, robe Preview and Ultra in the editor (Ultra: collar, sash on top, closed through 12 s of walking).
Not run: `gpu_step_check`, `test_sleep`, the other garments, the robe's Render. Open: the robe opens while walking at Preview (no cloth-on-cloth
contact there, the sash holds nothing); a Render starts sleeved garments on the standing body (no dressing pose), the tee's sleeves bunch at the shoulder.

## Session 2 (2026-10-30 to 31): sleep proven, awake chatter cut 2-5x, walking flutter at the exact solver's level, GPU step 2x faster, the body bake on the GPU (walking 3-4x faster). Nothing committed.

Everything below was measured on the M3 (8 cores, Metal, 16 GB) with the scratch build dir (`-DFL_BENCH=ON`) and
`tools/build_gdext.sh`. GPU runs go through a launcher that hides the window (see "Running things" at the end).

### Re-verification of session 1 (before building on it)
`test_sleep` ok; `gpu_step_check` scenes 0-5 with `FL_REST=1 FL_FRAMES=240` all pass (also after every later change of this
session, last run at the end); the default Newton path is bit-identical to pristine HEAD (`test_garment` dump, 672 vertices,
`cmp`); the slow CPU tests are in "Slow tests" below.

### Step 2: the sleep rule in the walking editor (done, with one fix)
New probe `godot/tests/sleep_walk_probe.tscn`: the editor's own sequence (`Seams.expand`, dressing pose with the arms up,
`Arrange.fit_sleeve`, gravity ramp, arms lowered, standing, idle breath through `soft_tissue.gd`, then the walk with the editor's
stride ramp and soft tissue), two copies side by side: A with the app's sleep rule, B never sleeping (the control). GPU, Preview mesh:

| garment | asleep from frame | 60 frames of idle breath | wakes on | walk (hem height, seam gap, clearance) vs the control |
|---|---|---|---|---|
| tee (jersey, teagan) | 57 | stays asleep | walk frame 1 | alike |
| pencil skirt (penelope, average) | 46 | stays asleep | walk frame 1 | alike |
| pencil skirt, curvy | 46 | stays asleep | walk frame 1 | alike |
| chinos (charlie) | 46 | stays asleep | walk frame 1 | alike |

Nothing stuck. Found by reading the wake paths: a kinematic drag (`drive_vertices`, live drape's grab and holds) and a teleport
(`set_vertex_position`) did not wake a sleeping cloth, so a slow drag across the body would have met the x100 sleep grip. Both now
wake when a vertex moves more than `sleepStep / 2` (tests added to `test_sleep`).

### Step 3 and 4: the tee's armpit flicker and the awake chatter (reproduced, diagnosed, cut 2-5x, not zero)
Reproduced on the editor-faithful flow (`tests/sleep_walk_probe`, `FL_AUTOPSY=60`: per vertex the summed motion, the count of
frames over 3 mm, its panel, `body_eval` distance and normal). The hot vertices are the sleeve / front / back vertices at the
armpit (y 1.18-1.28 m), with phi about 0 and a body normal that flips between the arm's and the torso's. Per substep trace on one:
the Newton solve moves it 5-30 mm in 1.7 ms, then the strain limit or the push-out takes 2-15 mm back (a period-2 limit cycle of the
contact set). The arm touches the torso at the armpit, so the cloth there has no room: a wedge. Added on the way: **a knit strain limit**. The 3 % limit is a woven fabric's number; jersey stretches 40-100 % on a body. Edges of a
material whose softest tensile stiffness is below `strainLimitSoftBelow` (N/m; the app sets 1000) get `strainLimitKnit` (the app sets 1.0
= 100 %) instead of `strainLimit`. (A force-based rule, `max(strainLimit, force / stiffness)`, came first; it was replaced: it moved the
chatter only inside the noise, and the plain per-material number is simpler and, with `cvfKnit` below, calm.) Choice of the knit number,
GPU, walk flutter of the tee / curvy tee and rest wake-ups in 120 static frames, before the moving policy: 3 % on jersey 0.88 / 0.46, 0 wakes;
150 % 0.33 / 0.51, 1-2 wakes; none (250 %) 0.34 / 0.55, up to 3; **100 % 0.47-0.52 / 0.37-0.40, 0 wakes**; 70 % 0.35 / 0.59-0.70, 0 wakes. The CG is irrelevant to the chatter (cap 1000 gives identical results; tolerance 1e-2 changes nothing).

**What cuts it: more substeps while the cloth settles** (`SolverParams::settleSubstepFactor`, `plan_loader.gd`: 3x up to 1200 vertices,
2x up to 3500, none above): while the body is still (no body motion this frame) and the cloth awake, a frame runs 30 substeps instead
of 10; asleep or with a moving body it runs `substeps`. The cost is paid only until the cloth sleeps (about a second), then zero.
GPU, Preview mesh, awake, body still, mean step per vertex per frame / the worst vertex (four settle lengths averaged):

| garment | 10 substeps | 20 | 30 (the app) | 40 |
|---|---|---|---|---|
| tee (jersey) | 0.62 / 5.8 mm | 0.38 / 2.1 | **0.13 / 0.9** | 0.10 / 0.9 |
| tee, curvy body | 0.45 / 11.3 | 0.19 / 2.2 | **0.19 / 1.0** | 0.14 / 1.7 |
| chinos | 0.27 / 2.0 | 0.17 / 2.1 | **0.13 / 1.0** | 0.12 / 1.6 |

Frame cost while settling (never asleep): Preview skirt 7.6 -> 11.7 ms, Standard tee 8.5 -> 8.7, Photo (2x) 27 -> 45 ms. In the editor's
own flow (static body, no breath) all four garments still fall asleep (frame 46-63) and stay asleep (0 wakes in 120 frames); the
walk is unchanged. (A stress test that moves the collider a little every frame, `FL_BREATH`, woke the tee 3 times in 60 frames: the
editor does not do that while standing.) The exact Newton solver on the same flow measures 0.29 mm for the tee: the awake solver is now
below it on this metric, and below the sleeping threshold for all of them.

Tried and **removed** (all measured, none robust): smoothing the distance field to fill the armpit slit; 8 / 16 strain passes; a second
strain limit after the push-out; a larger contact band (0.5-4 mm: worse); a contact normal that is blended with the previous substep's
(one setting cut the tee 0.63 -> 0.42, the next blew it up to 0.99 / 15 mm); a limit on the Newton step of a vertex near the body (1 mm cut
the tee 0.62 -> 0.16 on the CPU, 0.25 mm made the cloth fall apart, the tube dress got twice as bad); two Newton iterations per substep
(`FL_NEWT=2`, kept as a knob: CPU means improved in all 5 garments, on the GPU the curvy tee got worse, and it costs 1.25-2x); a
second iteration with the CG capped at 3 / 4 / 8 / 12 steps or loosened to 1e-2 (CPU: 2-4x better and 1.4-3.4x with cap 8, but the tube
dress got 26x worse at cap 3 and the GPU's float32 CG, which stops at the cap, gave other numbers than the CPU's); damped block-Jacobi
sweeps instead of the CG (only an odd number of sweeps worked); double substeps while asleep. Lesson: the CPU's chatter numbers
do not predict the GPU's (the CG that stops at its cap is rounding-sensitive); judge a remedy on the GPU, on at least three garments,
by the mean and the worst vertex, and keep the ones with no cliff next to them: only the substep count has none.

### Step 5: performance (the GPU step; Preview-size garments are 2x faster, mid sizes 1.3-2x, Photo 1.1x)
M3, `tests/gpu_frame_bench.tscn` (median of 120 frames, static body, 3 repeats agree within 0.1 ms), cloth awake:

| scene | before this session | now | what moved it |
|---|---|---|---|
| pencil skirt, Preview mesh, 517 vertices | 11.9 ms/frame, 2740 dispatches | 5.2 ms, 80 dispatches | persistent kernels, fusion, CG tolerance |
| tee, Standard mesh, 637 vertices | 12.0 ms | 5.5 ms | same |
| tiered skirt, Photo mesh, 2878 vertices | 29.8 ms | 26 ms | CG tolerance, persistent line search and strain |
| any garment, asleep and still | full cost | 0 ms | frozen frames are skipped |

1. **CG tolerance 1e-4** (was 1e-5): 453 -> 270 iterations a frame on the skirt. The rest metrics of `gpu_step_check` stay within noise
   (A-line 0.015 / 0.013 mm per frame CPU / GPU against 0.014 / 0.010 before; tiered 0.036 / 0.036 against 0.031 / 0.031); at 1e-3 two
   rest scenes got twice as bad and one failed, so 1e-4 it is. `plan_loader.gd` sets it (`FL_CGTOL`).
2. **Persistent kernels** (one workgroup runs a loop with barriers instead of hundreds of dispatches): `cgAll` (the whole CG; only up to
   900 vertices: above it one core's memory traffic loses, 1078 vertices 15 ms against 13), `lsAll` (line search), `strainAll`
   (colour passes). A dispatch of these small kernels costs 5-11 us whatever it computes; the CG alone was 200 of the 280 dispatches of
   a substep. The measured first guess ("dispatch overhead 32-71 us on Metal") was wrong for this app: native-Metal Godot 4.7.2
   (official release, `~/toolchain/godot-4.7.2-stable`, loads the existing extension unchanged) runs the solver frame in the same time
   (10.5 ms against 10.5 for the multi-dispatch form, 8.2 against 7.2 for the persistent CG): its gain is in submit overhead
   (30 dispatches x 1000 frames: 240 ms against 2683 ms), which is not this solver's cost. Staying on 4.3 costs nothing here.
3. **Fusion**: `pre` = predict + fricLag + contact, `vertexInit` = vertex + cgInit (+ the first Ap inside `cgAll`), `post` = saveU + body
   + velocity: 140 -> 80 dispatches, 5.7 -> 5.2 ms. The subgroup reductions in the multi-dispatch CG: -10 %.
4. **Frozen frames**: a cloth asleep for 60 frames that moves under 0.1 mm per frame, with no body motion, no pin, no setting
   changed this frame, is not simulated (`ClothSolver::canSkipFrame`, `SolverParams::sleepSkip`, `plan_loader.gd` turns it on; tests set
   `FL_NOSKIP=1` or leave it off). 294 of 300 frames skipped in the bench; 0.00 ms for them.
5. Checks: `tests/gpu_persist_check.tscn` runs the kernels against the plain multi-dispatch ones, one substep per frame with a converged CG
   (a solve that stops at its iteration cap is a chaotic map of the rounding, and a drape amplifies it: 10 mm after one Photo frame): they
   agree to 0.016 mm (A-line) and 0.042 mm (Photo) in the first frame, the float noise floor of a converged solve. The first lsAll missed a
   barrier, was non-deterministic and showed up as 23 mm here: fixed.

### Step 6 (partly): bending audit and sheen
`bench_peirce` (`-DFL_BENCH=ON`): a strip clamped at one end, overhang 2 bending lengths (41.5 degrees), settled with the exact
solver, bending length from the large-deflection elastica; the ratio B_measured / B_material, poplin (c = 22 mm):

| mesh | n = overhang / h | 3 | 4 | 6 | 8 | 12 | 16 |
|---|---|---|---|---|---|---|---|
| the editor's polygon mesh, strip as wide as the overhang | | 0.69 | 0.88 | 0.85 | 0.88 | 0.83 | 0.86 |
| the same, strip a third as wide (free edges) | | 0.53 | 0.58 | 0.63 | 0.65 | 0.76 | 0.72 |
| grid mesh (one diagonal per square) | | 0.54 | 0.61 | 0.67 | 0.69 | 0.72 | 0.74 |

So the material's bending number is the model's only 0.85-0.88x on the editor's mesh at 41 degrees (small deflection in
`test_cantilever` agrees to 2 %: the hinge model softens with the deflection angle, and `kBendMeshFactor = 1.5` was fitted at 3.5 mm
on a wide strip); a grid mesh is softer still (0.72-0.74); a narrow strip loses another 15 % at its free edges; and a garment mesh
(25-50 mm) puts a poplin at n = 1-2, where the hinge model does not resolve the sag at all. Light fabrics are therefore softer in the
editor than their table values, heavy ones less so. No fix made: the dependence on angle and mesh is not one scalar. Preset bending
lengths (c = (B / rho g)^(1/3)): poplin 22 mm, wool suiting 23, silk charmeuse 14, chiffon 14, jersey 13, denim 29, linen 28, canvas 39,
leather 37 (B differs as c cubed). Real fabrics of those kinds are typically stiffer than the lighter presets suggest (jersey, wool,
denim, canvas, leather most of all: by my recollection of textbook bending lengths, roughly 1.3-2x in c, i.e. 2-8x in B; not measured
here, no data in the repo): an audit needs measured values (Kenkare, KES-F, FAST) and a Cusick drape series on the editor's mesh sizes
(`test_drape` is monotone in the presets but has one mesh size).

Sheen: `shaders/cloth.gdshader` now has the Charlie sheen lobe with the Neubelt visibility term (Estevez and Kulla; the cloth model of
Filament) instead of a light-independent grazing-angle fuzz: per-fabric roughness and tint (`look.gd`), `tests/cloth_sheen_shot.gd`
renders four fabrics as spheres for before/after. The difference is a subtle one (the shadow-side rim no longer glows); the weave
height/normal maps already existed.

### Step 7: walking flutter, the bake that bounds a walking frame, the neck 2-cycle (done; numbers measured on the M3)
**Metric.** The fourth difference of a vertex's position / 16 is the amplitude of a frame-to-frame alternation (the walk's own smooth
swing cancels): `sleep_walk_probe` prints "flutter of B", mean over vertices / mean of the worst 20, mm. About 0.3-0.5 mm is near what
the eye picks out. The exact solver (CPU, Cholesky, 2 substeps x 8 Newton iterations) measures tee 0.165 / 0.39, curvy tee 0.185 / 0.69,
chinos 0.288 / 0.97, pencil 0.124 / 0.25; the fast policy (10 substeps x 1 solve) on the GPU 0.52 / 0.39 / 0.57 / 0.28, i.e. 2-3x the
exact solver, uniformly over contact, near and free cloth. It is not the CG (cap 900 and tolerance 1e-5 change nothing) and not the step
size alone (CPU, 1 Newton iteration, 2 or 5 substeps: still 1.3 on the chinos); it takes about 8 Newton iterations.

**A walking frame was bound by the body, not the solver** (until Step 8; `gpu_frame_bench`, `FL_WALKBENCH=1`, tee, M3): pose + soft tissue in GDScript
13 ms; `set_body_positions`, the body's distance-field bake, 82 ms on the Preview grid (10 mm) and 118 ms on the Standard / Photo grid
(7 mm); the solver step 13 ms (Preview), 16 ms (Standard), 57 ms (Photo tiered skirt, 2878 vertices). The editor prefetches the next
bake on a worker (`prefetch_body_positions`) while the solver steps, so the frame period is about max(bake, step), the bake. Solver time up
to the bake is free while the body moves, and a faster bake (ROI-limited around the cloth, a GPU bake, per-part SDFs) is the biggest
remaining win for how walking feels (see "To do next").

**The policy: while the body moves, 2 substeps x 8 Newton iterations with the full CG** (`SolverParams::movingSubsteps`,
`newtonIterationsMoving`; `plan_loader.gd` for up to 3500 vertices, 12 iterations on the self-colliding tiers; `FL_SUBMOV=0` turns it off,
`FL_SUBMOV` / `FL_NEWTM` override). Walk flutter, GPU, mean / worst 20, mm:

| garment (Preview mesh) | 10 x 1 before | 2 x 8 now | exact solver |
|---|---|---|---|
| tee | 0.52 / 1.9 | **0.13 / 0.43** | 0.17 / 0.39 |
| curvy tee | 0.39 / 1.2 | **0.19 / 0.90** | 0.19 / 0.69 |
| chinos | 0.57 / 1.5 | **0.26 / 0.95** | 0.29 / 0.97 |
| pencil | 0.28 / 0.71 | **0.21 / 0.71** | 0.12 / 0.25 |
| tiered skirt, Photo | 0.44 / 1.5 (10 x 3) | **0.32 / 1.28** (2 x 12) | |

Solver step of a walking frame: Preview tee 13 -> 25 ms, Standard 16 -> 31 ms, Photo 57 -> 75 ms; all under the bake (82 / 118 / 119 ms).
Photo variants (flutter): 2 x 8 0.37 (50 ms), 2 x 12 0.32 (75 ms), 3 x 6 0.34, 4 x 4 0.39; a CG that stops after 8 steps or at 1e-2 in the
later iterations costs +0 ms on Preview (flutter 0.17 / 0.22 / 0.29 / 0.25) but is 0.80 on Photo, so the app uses the full CG. Ultra (over
3500 vertices) keeps the old policy: its solver step would outlast the bake (the Ultra bench run timed out, not measured). Second
differences of the walk (jitter) halve (tee 3.0 -> 1.5 mm, chinos 3.3 -> 2.3, pencil 2.0 -> 1.8) and the tee's 4 mm penetration at walk frame 48
(clearance -4.1 mm) is gone (1.8). Back coverage in `skirt_cover_check` is unchanged (1.000 pencil, 0.994 penelope).

*Not a fidelity measure:* mean positions. The tee's hem is 0.74-0.75 m under the new policy against 0.778 under the old one and 0.777-0.79
for the exact solver (CPU fast policy 10 x 1: 0.80-0.82; CPU fast 2 x 8: 0.775-0.786), the pencil's 0.431 / 0.443 against 0.450 / 0.467 old and
0.445 / 0.461 exact, but two implementations of the same policy differ by 1-3 cm and a CPU run with gravity x (1 + 1e-6) differs from
itself by 1-3 cm: the drape is chaotic at that scale. The edge strain at the end of the tee's walk is at the knit clamp (100 %) under the new
policy, 88 % under the old, 77 % exact; the pencil 10 % against 3.7 % old and 5.6 % exact: worth watching, not understood.

**Large substeps are wrong for a body that stands still.** The same 2 x 8 for the frames of a still body (experiment, removed): the tee
drifts (A against the never-sleeping B 77 mm after 200 frames, mean step 2-5 mm, kinetic energy rising). That is why the settle factor goes the
other way (more substeps), and why the moving policy is keyed on body motion.

**The neck 2-cycle (found by the rest wake-ups after the moving policy; it was there before).** A vertex in the middle of the tee's back
neckline (v233 of the Preview mesh, over the groove of the spine) jumps 10-25 mm **every substep**: a period-2 limit cycle (mean step
10.8 mm per substep; per frame it aliases to occasional 18-24 mm pops), awake and asleep, on the GPU and, as 2-8 mm pops, on the CPU. It
was hidden because the sleep rule wakes only on a mean step over 6 mm or a largest step over 20 mm (18 mm passes); the moving policy shifted
the pops over 20 mm (the tee woke 6-7 times in 120 static frames, a frozen frame was never reached). Mean substep step of v233 by ablation
(probe: `FL_SUBTRACE=119 FL_TRACE=119 FL_TRACEV=233`, one substep per step at dt/10): base 10.8, 3 Newton iterations 7.1, 8 Newton iterations
1.15, knit limit 250 % 0.01, contact velocity filter off 1.29, sleep grip 1 jitters 1-9 mm. Cause: a knit's 100 % limit is a hard clamp after one
linearised solve; the solve's displacement *including the clamp's* became the velocity, which carried the next substep's prediction further out.
**Fix: `SolverParams::cvfKnit` (default on, `FL_CVFKNIT=0` = old).** At the vertices of knit-limited edges the contact velocity filter's
reference is the solve from before the strain limit, so the clamp's push becomes velocity only as far as it cancels an approach (GPU:
kernel `saveU0` before the strain limit, `KNIT` per-vertex buffer; CPU: `xPreStrain_`, `knitVertex_`). v233: 10.84 -> 0.03 mm per substep; tee
rest wake-ups 7 / 6 -> 0 / 0 (two settle lengths), curvy 0 / 0; walk flutter unchanged within noise. Woven edges keep the old behaviour: the
filter on all vertices made the chinos' awake settle chatter 0.134 / 1.04 -> 0.751 / 8.05 (a woven's 3 % limit is a constraint of the
material and its velocity damps). Awake settle chatter with it, mean / worst, 30 substeps: tee 0.115 / 1.02 -> 0.153 / 1.26, curvy
0.245 / 2.75 -> 0.280 / 2.15, chinos 0.134 / 1.04 unchanged (the tee is a little worse on the mean; its neck no longer pops).

### Step 8: the body's distance grid baked on the GPU (done; numbers measured on the M3)
The bake was the walking pipeline's bottleneck (Step 7): 82 ms (Preview grid, 10 mm), 117-123 ms (7 mm) on the CPU per pose, serial inside
`SdfGrid::bake` (60 % of it the closest-triangle propagation). It now runs on the GPU in the same submission as the solve
(`gdextension/src/gpu_bake_kernels.inc`, `GpuStep::prepareBake / recordBake`, 15 kernels, none of them in the solver's kernel set; they compile
on first use, 190 ms) and the grid never leaves the GPU. The same field in the same layout, so the solver's `evalFine` / `evalCoarse` read it
unchanged (a dense brick table: `PQ[25]`, and 1e30 marks a sample the bake left empty).

How: (1) one record per triangle (a, b, c, unit normal); (2) the triangles in linked lists over a 4 mm (y, z) grid (`atomicExchange`, no sort) and,
by a ray along +x through the lists, the winding number at four points 1 mm outside each triangle: buried skin, which counts for inside / outside but
not for the distance (`dropBuried`); (3) per level the crossings of the mesh with the rows of samples along +x (`atomicAdd` per row, 48 kept), the
winding number of a sample = the signs beyond it (correct for the overlapping parts of a body, unlike a normal-based sign); (4) **fine level: every
visible triangle writes its exact distance to the samples within reach of its box (`atomicMin` on the bits of the squared distance), only over the
rounded box and only where nothing nearer is there yet**: each sample gets the exact distance to its nearest triangle when that is within
`reach = band + 1.5 sqrt(3) h`, nothing otherwise (no propagation, so no approximation); (5) coarse level: exact seeds within one cell, the nearest
triangle's id kept, jump flooding with exact distances to the carried triangles, then the sign. Grid size follows the pose's box every frame (buffers only
grow). The CPU still bakes once at `set_body_mesh` (123 ms), and again on demand: `body_eval`, the CPU solver as the fallback when the GPU cannot
step (`ensureCpuGrid`), props (box props need the CPU grid every frame, so `gpuBakeActive()` is off with props).

Settings: fine band 12 mm (`gpu_bake_band`; the CPU's is 6 mm: the fine level is exact for queries within it, and beyond the coarse level takes over, so a
wider band keeps the transition zone accurate: 6 mm gave 4.4 mm mean error at 12-25 mm from the skin, 12 mm gives 0.65) and a coarse spacing of
about 21 mm (`gpu_bake_coarse`, 0 = automatic: 3 samples at 7 mm, 2 at 10 mm; the CPU's is 42 mm). `FL_NO_GPUBAKE=1` bakes on the CPU as before.

Accuracy, `tests/gpu_bake_check.tscn` (13 380-vertex body, 8 000 points around it, brute-force exact distance in double as the judge; the CPU's grid and
the GPU's against it): inside the CPU's band (+-6 mm) mean error 0.49 / 0.63 / 0.76 mm for CPU and 0.49 / 0.63 / 0.78 for GPU by class (the error is
the buried skin, which both leave out and the reference does not; they are equal), 6-12 mm 0.458 / 0.455, 12-25 mm 0.49 / 0.65 (worst 10.3 / 5.3),
25-50 mm 1.9 / 1.2, 50-100 mm 3.1 / 0.8, over 100 mm 5.3 / 2.2: equal to the CPU where the cloth is, better beyond. The same on a curvy body with the
arms out and at h = 10 mm. The two lattices are not at the same phase (the pad depends on the band), so GPU against CPU shows 0.6-0.8 mm differences in
1 % of the points near creases that are interpolation, not error.

Time (M3; GPU bake + probe + sync, `gpu_bake_check`): 5.5 ms against 123 ms (7 mm), 4.5 against 89 ms (10 mm); by kernel (skipped one by one with
`FL_BK_SKIP`): fine splat 2.5, buried test 1.0, jump flooding 1.1, coarse seeds 0.75, rows 0.9, fine clear + sign 1.2, the rest 0.4.
A walking frame in `gpu_frame_bench` (`FL_WALKBENCH=1`, serial: pose in GDScript + set_body_positions + step), CPU bake -> GPU bake:

| quality | pose | bake | step | frame, CPU bake | frame, GPU bake |
|---|---|---|---|---|---|
| Preview tee | 13 ms | 82 -> 0.5 ms | 23 -> 29 (the bake is inside) | 117 ms | **42 ms** |
| Standard tee | 13 | 117 -> 0.6 | 30 -> 35 | 160 | **49** |
| Photo tiered skirt | 13 | 118 -> 1.0 | 67 -> 71 | 197 | **84** |

In the editor the pose (main thread) overlaps the worker's step, so the period is about the step: **29 / 35 / 71 ms where it was 83 / 118 / 119**
(Preview / Standard / Photo): walking goes from about 12 fps to about 34 on the Preview mesh. The bake no longer hides the moving policy of Step 7: its
2 x 8 costs 11-16 ms of frame time now (28.6 ms against about 17 with 10 x 1 on Preview); it stays, it is what makes the flutter exact-solver level.

What it did not change (checked): the dynamics. `sleep_walk_probe` GPU bake against CPU bake, tee / chinos / pencil: flutter 0.14 / 0.30 / 0.21 against
0.13 / 0.26 / 0.21 mm, jitter, seam gap, hem, end-of-walk strain equal within noise; rest wake-ups 0 / 0 on the tee and curvy tee; `gpu_step_check` scenes
0-5 pass with the GPU twin on the GPU bake (A-line skirt rest 0.011 mm per frame, tiered Photo 0.027; apart from the CPU twin 3.1 / 3.6 cm against the
2.6 / 2.3 cm CPU-against-itself floor); `skirt_cover_check` unchanged (1.000 pencil, 0.994 penelope); `gpu_persist_check` passes; the default CPU path is
still bit-identical to HEAD. The sabotaged bake (fine splat skipped) changes the gate numbers, which shows the gate scenes use it. **The A-line skirt's rest on the GPU bake is bistable**: at the default band it
ends at 0.029 mm per frame with a 6.06 mm excursion over the 30 rest frames, at the band +-0.01 mm (a field that differs by a float rounding) at 0.010-0.012 and 0.99-1.58 mm, with the CPU
grid at 0.012 / 1.05: the cloth settles into one of two rest states and a vertex in the worse one flips by 6 mm (the same kind of cycle as the tee's neck, not looked into; the faster
fine splat only skips candidates that cannot win, so it should give the same field up to float rounding (not compared bit for bit; the old kernel landed in the good state, the
new one at the default band in the bad one: `FL_BAKE_BAND` in `gpu_step_check` probes it). A worst-vertex rest check over
such perturbations would count how often a garment lands in the bad state. A diagnostic that read
the stale CPU grid, `get_min_body_clearance`, now comes from the GPU frame's own distances (`ClothSolver::gpuClearance`).

Bugs of mine on the way: the gate scenes 2 and 3 never used the GPU bake (the sim is made by `plan_loader.gd` before `gpu_step` is set: the first
"identical" numbers were the CPU grid's), found by sabotaging the kernel; the first accuracy run judged the GPU against the CPU, which is itself
approximate, hence the brute-force reference; the bake kernels leaked 15 shaders at exit (`freeAll` did not know them).

### Step 9: half the walking step (done; numbers measured on the M3)
With the bake on the GPU the 2 x 8 walking policy of Step 7 set the frame time (Preview step 29 ms, Standard 36, Photo 76). Its second and later Newton
iterations compute a small correction, so their CG does not need the full tolerance: **the CG of iterations 2 to 8 stops after 20 steps or at a relative residual of
1e-2** (`cg_later` 20, `cg_tol_later` 0.01; `plan_loader.gd`, up to 1200 vertices without self collision; `FL_CGLATER` / `FL_CGTOLLATER` override).
Walking step on the GPU: Preview 29 -> **15.5 ms**, Standard 36 -> **18.3**; walk flutter (mean / worst 20, mm) Preview tee 0.138 / 0.43, curvy tee 0.165 / 0.61,
chinos 0.269 / 0.76, pencil 0.202 / 0.54 against 0.137 / 0.180 / 0.263 / 0.211 with the full CG; Standard 0.168 / 0.238 / 0.186 against 0.182 / 0.262 / 0.186. Variants:
cap 12 at 3e-2 (cheapest, 13.4 ms): as good on the Preview mesh, a little worse on Standard; cap 40 at 3e-3 (18 ms): same flutter; **cap 8** at 1e-2: worse
(0.17 / 0.22 / 0.29 / 0.25, Step 7); 5 Newton iterations instead of 8: worse (0.17 / 0.22 / 0.34 / 0.25); 6 iterations saves 6 ms. **Photo cannot use it**: the
tiered skirt (2878 vertices, self collision) goes from 0.35 to 0.85 mm with 20 / 1e-2 or 12 / 3e-2 (44 against 76 ms), so it keeps the full CG and its 76 ms.
(Not a bug of the variants but of my loader: for a while the block that sets the walking policy reset `cg_later` after reading the env, so the first timings of these
variants measured the same configuration and differed only by load; the machine was at a load average of 4-5 while I measured, so every number in this step was
repeated with the baseline between them.) A walking frame in the editor's pipeline is now about the step: **16-19 ms (Preview, Standard) against 83 / 118 before
the GPU bake**, with the 13 ms pose on the main thread the next bound. Coverage through the walk is unchanged (`skirt_cover_check`), jitter 1.44 / 3.12 (tee).

### Step 10: the body's pose in C++ (done; numbers measured on the M3)
`tests/pose_bench.tscn` (headless): of the 13 ms a walking frame spent on the main thread, rotations (0.06 ms), forward kinematics (0.08), the soft tissue (0.18) and the
`PackedFloat32Array -> PackedVector3Array` copy (0.55) are small; **the linear blend skinning of 13 380 vertices (4 bones each) and the foot-offset loops in
`BodyGen.pose_explicit` / `pose` were 12 ms of GDScript**. They are now `FailoringSim.skin_pose`, `body_min_y` and `body_shift_y` (static, C++, double arithmetic as
GDScript's, the bone matrices passed as a `PackedFloat64Array`): `BodyGen.pose` 12.6 -> **0.4 ms**, and the positions and joints of 8 phases are **bit-identical** to the
GDScript path (`FL_NO_NATIVE_POSE=1` runs that one; the bench compares them). A walking frame in `gpu_frame_bench` (serial: pose, set_body_positions, step, and what the
editor's worker does after the step: display positions 0.5 ms, display normals 0.2, statistics 0.0): Preview **16.6 ms** (pose 1.2, step 14.6), Standard **20.5 ms** (step
17.9), Photo 75 ms (step 73.8). Since this session began (CPU bake, 10 x 1 solves, GDScript pose): 117 / 160 / 197 ms. In the editor the main thread's work overlaps the
worker's step, so the period is the larger of the two: about the step, 15-19 ms, i.e. 55-65 fps on the Preview and Standard meshes.

### Step 11: why Photo is slow, and 8 Newton iterations there too (done; numbers measured on the M3)
Photo (tiered skirt, 2878 vertices, self collision) walks at 74 ms a frame. `gpu_frame_bench` shows 5000 dispatches and **2400 CG iterations a frame = 24 solves x the cap of 100**: no
solve ever stops on its tolerance. New diagnostic `FL_CG_RES=1` (multi-dispatch CG only: the relative residual each solve ends with, one line every 20 frames): **2 x 12 ends at
1.2-2.6e-2 after 100 iterations (tolerance 1e-4); 10 x 1 ends at 2.7-5.4e-4**. So with large substeps the Photo solve is genuinely unconverged (inexact Newton with a 2 % residual), and
the flutter follows the CG accuracy: 2 x 12 with the cap at 100 / 70 / 50 / 35 gives 0.32-0.35 / 0.42 / 0.52 / 0.86 mm (16 iterations: 0.60 at cap 50, 0.86 at 35). Not the seams (1012
CG iterations a frame in gate scene 3 with them, 1107 without, 1037 at a tenth of the stiffness) and not self collision (1008): the cloth's own stiffness against its mass at 25 mm
edges. Looser tolerances do not help (1e-3 and 3e-3 cost the same: the cap is what stops it), and the cheap later-iteration CG of Step 9 is wrong on Photo. What is free: fewer Newton
iterations. **Photo now walks with 2 x 8 like the other tiers** (it was 12): step 74 -> **57.5 ms**, flutter 0.349 / 1.32 mm (2 x 12: 0.317 / 1.28, 2 x 9: 0.367, the old 10 x 3 default 0.436 at 57 ms: better
than it at the same cost).
What would help beyond that is a preconditioner that handles the smooth modes, a coarse-level correction (aggregates of the fine vertices, the coarse operator assembled by a
gather, the coarse system solved in the one-workgroup CG that exists for up to 900 vertices): it would bring the solves to convergence (flutter nearer the exact solver's, Photo
perhaps 0.25), but each outer iteration then costs a launch more and an inner solve (about 100 us for a 70-aggregate level, 350 us for 290), so a dispatch-bound estimate says 1.2-1.7x
in time at best and much work (flexible CG, aggregation, filter handling): not started; the data is here for whoever does.

### Step 12: a one-dispatch CG iteration for Photo (tried 2026-11-14, taken out: slower at equal accuracy)
The pipelined CG of Ghysels and Vanroose (one reduction an iteration: gamma = r.u, delta = w.u, the vector updates deferred to the next
dispatch, which recomputes each neighbour's updated w for its own product; K F P stored per block) as one dispatch an iteration instead of
`cgUpd` + `cgP`. Tiered skirt, Photo, walking (`gpu_frame_bench`, `FL_CG_RES=1`), old path: 65 ms, 3368 dispatches, final residual 0.7-1.6e-2.
Without residual replacement: 55 ms, 1800 dispatches, but the residual ends at 0.4-0.8 (worst 5): the recurrences drift in float.
With replacement (r, s, w, z from x and p, 3 dispatches) every 20 / 10 / 5 iterations: 61 / 68 / 76 ms and a residual of 0.08-0.5 / 0.01-0.1 /
1.2-1.4e-2: only every 5 matches the old accuracy, and it is slower than the old path. Two lessons: (1) the pipelined recurrences are not
usable in float at this conditioning; (2) a dispatch is not a fixed 11 us at Photo size: the old kernels cost 19 us each, the heavier one 28 us
(18 floats read per block instead of 12, four reductions), so halving the dispatch count does not halve the time. The coarse-level
preconditioner (fewer iterations, not cheaper ones) stays the lever.

### Bugs found in my own work on the way (fixed before they shipped)
`get_solver_stats()` walked the strain-limit edges before the solver was finalized and crashed the editor's `garment shots`; the
edge-strain figures are now opt-in (`set_param("strain_stats", 1)`). The first persistent line search read trial positions other
threads had just written (no barrier before the energy sum): non-deterministic, 23 mm off in one frame; fixed, and
`gpu_persist_check` is the guard.

## Result of session 1 in one table (fast policy, Apple M3)

| scene | before | after | where measured |
|---|---|---|---|
| tube dress on an ellipsoid, 200 frames | **76 mm/frame, 1.1 m excursion, KE 2 J (it blows up)** | 0.008 mm/frame, KE 0, asleep by frame 44 | `bench_rest`, `test_sleep` |
| tiered skirt, Photo mesh, GPU, 600 frames | 1.0 mm/frame, 15-30 mm excursion, KE 5e-3 J, never rests | 0.03 mm/frame, 2.5 mm excursion, KE 0 | `rest_probe.tscn` |
| A-line skirt (240 + 30 frames) | 1.2 mm/frame (at 90 f) | 0.010-0.014 mm/frame, 1.0-1.3 mm | `gpu_step_check.tscn` |
| drape on a sphere | 0.27 mm/frame, 16 mm | 0.004-0.007 mm/frame, 0.8-1.0 mm | same |
| two layers on a sphere | stays draped only with the new settings (old: slides to the floor) | 0.03-0.04 mm/frame | same |

The exact Newton solver on the same coarse tiered skirt reaches 0.004 mm/frame, so rest is reachable; the fast policy now gets
within an order of magnitude of it.

## What was wrong (diagnosed, in the order found)

1. **Post-solve projections became velocity.** `v = (x - xPrev) / h` after body push-out and self-collision projection turns
   every depenetration push into velocity (1 mm push at h = 1.7 ms is 0.6 m/s), every substep. -> `contactVelocityFilter`.
2. **No cloth-on-cloth friction** in the self-collision projection: folds and layers resting on themselves slide and chatter.
   -> `selfFriction` (position-based Coulomb). The filter alone leaves 9 mm; friction alone leaves 7 mm/frame; both are needed.
3. **Sleeping alone made the skirt slide down the body** (waist and hem together, -5 cm in 10 s) while with body friction off it
   stood still to 0.1 mm. The friction capacity `mu * lambda` from the lagged hold force is far too low for a hanging garment
   (grip x1 slides, x5 and x20 still slide, x100 and x300 hold). -> `sleepGrip` (capacity multiplier while asleep).
4. **The CG cap is NOT the cause on the skirt**: CG 100 and CG 1000 give bit-identical results (it converges first). The
   report's "capped CG residual" diagnosis does not apply there; what remains in the awake state is the single linearised step
   (substeps 20 cut the resting KE 100x, but cost 2x).

## What was added (all opt-in, defaults = old behaviour; `plan_loader.gd` turns them on for the fast policy)

`SolverParams` in `cloth_core/include/failoring/cloth.hpp` (each has a long comment with the measurements):

- `contactVelocityFilter` (bool): velocity gets only what cancels the approach along the projection's push.
- `selfFriction` (mu, 0.5 in the app): cloth-on-cloth friction for the vertex-triangle projection.
- `sleepStep` (m, 0.002 in the app), `sleepFrames` (10), `sleepGrip` (100 in the app): sleep rule. After `sleepFrames` frames with
  mean vertex motion < `sleepStep`, velocity is dropped every substep (a relaxation: cannot swing or chatter) and body friction
  capacity is x`sleepGrip`. Wakes on: body/prop motion above `sleepStep / 2` per frame, `modelVersion_` change (pins), seam
  scale change, a frame moving the mean by > 3x or one vertex by > 10x `sleepStep`, any `set_param`, or `wake()`.
- `ClothSolver::restUpdate()` runs once per frame (end of `step()` and in `gpuEndFrame`), so CPU and GPU share the rule.

GPU (`gdextension/src/gpu_step.cpp`): kernels `saveU` (new), `velocity` (filter, sleep), `selfDetect` (friction, folded into the
single push so the Jacobi averaging count is unchanged), `fricLag` (grip); new buffer `USOL`; `PQ[24]`, `PF[25]`, `PF[28]`, `PF[29]`.
Bindings in `failoring_sim.cpp`: `contact_velocity_filter`, `self_friction`, `sleep_step`, `sleep_frames`, `sleep_grip`,
`get_velocities()`, `sleeping` in `get_solver_stats()`. `set_param` wakes the cloth.

Tried and **removed** (did not earn their place): air drag (helps the skirt 2x, makes the tube slower to settle), velocity blend
(KE down 50x on the coarse skirt but changes where the hem settles), friction memory (EMA of the normal force: helps the skirt,
breaks the tube: 0.3 -> 0.3 mm/frame, 0.6 -> blow-up).

## Tests and tools added

- `cloth_core/tests/test_sleep.cpp` (ctest, ~3 s): old settings vs rest settings on the fast tube, sleeping, wake-ups (pin, moving
  body, `wake()`), a 0.5 mm body motion does not wake. Passes.
- `cloth_core/tests/bench_rest.cpp` (`cmake -DFL_BENCH=ON`, target `bench_rest`): step size, excursion, KE, time-to-rest for scenes
  `tube` and `hang`, policies `newton` and `fast`; knobs `FL_RB_*` (see the file header). The `hang` scene is NOT a stress test
  (rests under both policies).
- `godot/tests/rest_probe.tscn` (needs a window for the GPU, `FL_CPU=1` for CPU): one scene stepped for `FL_WINDOWS` x 30 frames,
  prints motion/excursion/KE/lowest point per window, waist and hem ring heights, and (at the end) KE by height band.
- `godot/tests/gpu_step_check.gd`: `FL_REST=1` applies the rest settings to scenes built directly; `FL_FRAMES=240` longer runs;
  prints "rest over 30 more frames". **Changed on purpose:** `_crossings` is now pose independent (the old one compared heights
  and read garbage on a drape; a no-self-collision control gives ~280 crossings so the new one is meaningful); the lowest-point
  tolerance is 2 cm + 2x the twin-run drift; the layer check is `GPU <= 2 x CPU + 10`; the average-apart tolerance is 1 cm + 3x
  control. Reason: the layers now stay draped on the sphere (old code slid the whole cloth to the floor), and where a chaotic
  drape falls asleep differs between CPU and GPU.

## Tests and tools added in session 2

- `godot/tests/sleep_walk_probe.tscn`: the editor's flow for one garment, A with the sleep rule against a never-sleeping control B; idle
  breath; walk; `FL_AUTOPSY=n` (who moves), `FL_WATCH`, `FL_SCAN`, `FL_STRAINMAP`, `FL_TRACE`, `FL_ABD`, `FL_DRESS` for diagnosis.
- `godot/tests/pose_bench.tscn` (Step 10: the pose's cost by part, native against GDScript),
  `godot/tests/gpu_bake_check.tscn` (Step 8: GPU grid against the CPU's and the exact distance, timing; `FL_H`, `FL_PRESET`, `FL_ABD`, `FL_BAND`, `FL_COARSE`),
  `godot/tests/gpu_frame_bench.tscn`, `gpu_persist_check.tscn` (see "Step 5"), `gpu_cpu_check.tscn` (CPU against GPU, one substep: they agree to
  0.05-1 mm with a converged CG and differ by millimetres at the working tolerance, where the CG stops at its cap), `cloth_sheen_shot.gd`
  (spheres, four fabrics).
- `cloth_core/tests/bench_peirce.cpp` (`-DFL_BENCH=ON`): the bending audit; `test_sleep` gained the drag wake-ups.
- `get_solver_stats`: `skipped_frames`, `gpu_step_avg_ms` / `min_ms` (last 64 frames), `sleeping`; `strain_stats` opt-in adds `max_edge_strain`.
- Parameters: `strain_limit_soft_below`, `strain_limit_knit`, `cvf_knit`, `strain_passes`, `sleep_skip`, `settle_substeps`, `substeps_moving`,
  `newton_moving`, `cg_later`, `cg_tol_later`, `gpu_bake`, `gpu_bake_band`, `gpu_bake_coarse`, `cg_tolerance`, `gpu_persistent` (bits: 1 CG, 2 line search, 4 strain, 8/16/32 the three
  fusions), `newton_iterations` on the GPU (cap 12).
- `sleep_walk_probe` also: `FL_TRACEV=vertex` (its position every frame), `FL_SUBTRACE=frame` (one substep per step from that frame on).

## Checks run (all passing unless noted)

Session 2, final state of the tree (nothing committed):
- Default Newton path bit-identical to pristine HEAD (`test_garment`, 672 vertex positions, `cmp` identical), after every change of the session
  (last: after `cvfKnit` and the knit per-vertex flags; they only act with soft edges, which the default has none of).
- ctest group `test_basics`, `test_cantilever`, `test_friction`, `test_sleep` (now with the drag wake-ups): ok.
- The slow CPU tests, new tree against pristine HEAD (`git archive HEAD` into a scratch dir), identical outcomes: `test_drape` ok both (130 s);
  `test_static` 1 failure both (174 s); `test_wedge` 4 failures both (123 s); `test_layers` 1 failure both. The failures are old.
- `gpu_step_check` scenes 0-5, `FL_REST=1 FL_FRAMES=240 FL_NOSKIP=1`: PASSED, re-run after Step 7 (A-line 0.013 / 0.012 mm per frame CPU / GPU,
  tiered Photo 0.032 / 0.028, two layers 0.043 / 0.035, drape on a sphere 0.009 / 0.005).
- `gpu_persist_check` scenes 2 and 3: PASSED (kernels vs plain no further apart than the gravity twin; re-run after Step 7).
- `skirt_cover_check` on the GPU (`FL_GPU_STEP=1`; pencil/average, penelope/curvy, teagan/average, charlie/average): ok, back coverage 1.000
  after the drape and through the walk for all four.
- `sleep_walk_probe` for tee, pencil (average and curvy) and chinos: see "Step 2"; after Step 7 the tee and curvy tee: 0 wake-ups in 120
  static frames at two settle lengths (200 / 260 frames), walk flutter and jitter in "Step 7".
- `skirt_cover_check` again after the moving policy: pencil average / curvy 1.000 through the walk, penelope 0.994, pencil plus / petite the old
  known, not gated cases.

## Running things (read before running anything)

- **No windows over the user's work.** GPU runs need a window (`--headless` has no GPU); the user does not want them popping up or taking
  focus. Use a copy of `Godot.app` with `LSUIElement` set (no Dock icon, no activation): `cp -cR Godot.app agent.app; plutil -insert
  LSUIElement -bool true agent.app/Contents/Info.plist; codesign --force --deep --sign - agent.app`, and start it with
  `--minimized --position -4000,-4000 --resolution 320x240`. One GPU run at a time, never in parallel. `--headless` for anything the CPU can do.
- **zsh does not word-split `$var`**: `env $vars cmd` silently drops all but the first variable (it corrupted three batches in session 1).
  Use `env ${=vars} cmd` or a function with `"$@"`.
- Every run bounded: `perl -e 'alarm N; exec @ARGV' cmd` (macOS has no `timeout`).
- Do not rebuild `godot/bin/libfailoring.dylib` while a GPU run is going: scenes load it as they start.
- Scenes 2 and 3 of `gpu_step_check` are built by `plan_loader.gd`, which turns the rest settings on and `sleep_skip`: for a fixed frame
  count set `FL_NOSKIP=1`; a true "old" baseline needs `FL_CVF=0 FL_SELFMU=0 FL_SLEEP=0`. Scenes 0, 1, 4 only get them with `FL_REST=1`.
- GDScript `print` formats do not support `%e`; use `String.num_scientific`. macOS `sed -i` needs `''`.
- The drape scenes are chaotic: compare statistics, not positions. A solve's float noise floor is 0.08 mm per substep (gravity x (1+1e-6)
  moves a vertex that much) and ~10 mm after the first frame of a Photo drape: `gpu_persist_check` measures it every time.
- A kernel that reads what other threads of its workgroup just wrote needs `memoryBarrierBuffer(); barrier();` before the read.
- After rebuilding the extension run `godot --headless --path godot --import` once.
- A watchdog around a GPU run must not hold the caller's pipe open: mine did (an orphaned `sleep` inherited stdout), which added 200-250 s to
  every run of a matrix until the watchdog's own output went to /dev/null and it killed its child (`pkill -P`). A run takes about 5 s for a
  Preview garment. `perl alarm` does not kill a Godot that hung: one hung 30+ minutes in `Main::cleanup -> ClassDB::cleanup` after it had
  finished its work (intermittent, not reproduced in about 14 short runs; a lead if the app ever hangs at quit).
- A `sed -i` on macOS without `''` fails, and in an `&&` chain it silently skips the rest (it once left an old shader in the tree).
- Timing: `tests/gpu_frame_bench.tscn` (median of 120 frames, `FL_CASE=garment:preset FL_Q=preview|standard|fine|photo`, switches
  `FL_NO_PCG`, `FL_NO_PLS`, `FL_NO_FUSE`, `FL_PCG_MAX`, `FL_CG`, `FL_CGTOL`, `FL_NEWT`, `FL_SUB`, `FL_NOSKIP=1`), the cloth sleeps and is then
  skipped unless `FL_NOSKIP=1`.

## To do next, in order (each is work to be done, not a note)

1. Review and, when the user says so, commit. Never commit `godot/bin/libfailoring.dylib` or `sim_000_end_*.png`.
2. **Walking on Preview and Standard is about 16-20 ms a frame** (Steps 8-10: bake 5 ms on the GPU, step 15 / 18, pose 1.2). What is left there: the GPU step itself (bake 5.4 of
   the 14.6 ms: fine splat 2.5), the CPU `surfaceMotion` (0.5 ms), the CPU grid made lazily at `set_body_mesh` (123 ms per rebuild). **Photo is 57 ms: item 3.**
   Smaller leads: the cheap later CG for the tiers between Standard and Photo (the limit of 1200 vertices is where the settle factor changes, not a measured
   boundary: measure Fine); Ultra (over 3500 vertices) keeps the 10-substep policy (measure its step against its frame with a longer budget); the tee's end-of-walk
   strain sits at the knit clamp (100 %) under the moving policy against 77 % for the exact solver; the sleep rule wakes on a mean step over 6 mm or a largest step
   over 20 mm, which hides a single vertex popping 18 mm (the neck cycle did): a worst-vertex check in the probes would catch the next one; the GPU and CPU solvers
   differ by 1-3 cm in a drape (chaos floor) but the hanging patch (no contact) hangs 7 mm lower on the GPU (0.759 against 0.766 m): not looked into.
3. **Photo is CG-bound and unconverged** (Step 11: 57.5 ms a walking frame, 2400 CG iterations at the cap, residual 1-3e-2). A coarse-level preconditioner is the one lever left (see Step 11
   for the estimate: 1.2-1.7x and a converged solve); also a multi-workgroup persistent CG with a grid barrier (not guaranteed to make progress on Metal: only with a measured safety margin),
   the block matrix in an ELL layout (the K reads are 36-byte strided), warm start. The single-workgroup CG loses above ~1000 vertices (one core's memory traffic).
4. Bending: the discrete model is softer than the table value on the editor's mesh (0.85-0.88 on a wide strip at 41 degrees, 0.55-0.7 at
   n = 3-6, grid meshes 0.72) and the presets look limp against textbook bending lengths. Needs measured data, an angle- and mesh-aware
   calibration of `kBendMeshFactor`, and a Cusick series at the editor's mesh sizes (`bench_peirce` is the tool for the first half).
5. Report change 3 (seam-graph placement with a frozen reference piece and layer ordering, gather-aware start: not started), change 8
   (coarse-to-fine drape and edge-aligned refinement in gather zones: not started), change 9 second half (Cycles Metal-RT + OIDN for stills:
   not started; the live sheen is in), an anisotropic highlight along the yarn for satin.
6. The editor on Godot 4.7.2 (native Metal): the extension loads unchanged and the solver frame costs the same; the editor's own UI and
   rendering were not tried there. Not worth a project upgrade for the solver; worth a look for the viewport.

## Prompt for a fresh session

```
Continue the Failoring solver work in /Users/swozny/projects/failoring. Read docs/REST_HANDOFF.md first (its "Intent" section is the
user's own words and binds you; then "Session 2" and "To do next"), then docs/RESEARCH_RESULTS_SOLVER.md ("Ten changes", "Staged roadmap").

Intent: I want better performance AND fidelity, pulling all the stops, on consumer hardware (an M3 MacBook, Metal, 16 GB) so it feels
good to use; final renders may be slow/offline but there is still a lot to improve. Do not lowball. Do not tell me it is better to
shoot low, and do not stop at "gaps exist and are documented": if an improvement is possible and meaningful, make it, measure it
on the M3, and go on to the next one. Be honest about numbers, but a gap is a to-do.

State: nothing is committed (two sessions of work: rest stability, sleep, GPU persistent kernels). Run `git status`, review the diff,
rebuild and re-verify before building on it. Do not commit unless I say so; never commit godot/bin/libfailoring.dylib. GPU runs must not
pop windows over my work: use the hidden launcher described under "Running things", one run at a time. I do not want a long silence:
say in a few words what you are doing before every long step, and keep experiments to what the next decision needs.

Work through "To do next".
```
