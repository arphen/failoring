# Faster cloth: where the time goes and what can go on the GPU

Measurements from the opus/vbd branch (October 2026). The machine is a shared 2-core Xeon cloud container at 2.8 GHz,
so absolute times are this machine's and only the ratios carry over. Nothing here was measured on a GPU or on the M3 Pro.

## Where the time goes now (implicit Newton + sparse Cholesky)

gprof on `test_garment` (672 vertices, 4 substeps, 40 frames):

| function | share |
|---|---|
| `SparseCholesky::factor` (incl. `updateBlock`) | 85% |
| `SparseCholesky::solve` | 6% |
| `assembleEnergy` | 4% |
| everything else | 5% |

- There are 43 factorisations per frame: 4 substeps × 10.8 Newton iterations; the cap is 12 and is often reached.
- The factorisation is supernodal with geometric nested-dissection ordering. Factor-only benchmark
  (`fbench`, a cloth-like 3x3-block 2-ring stencil):
  - 900 vertices: 61 MFLOP in 17 ms;
  - 3025 vertices: 483 MFLOP in 124 ms;
  - 3.6–3.9 GFLOP/s throughout, about a third of this CPU's peak without AVX.
- A register-tiled update kernel (`updateBlock`, 4x4 tiles, no intermediate buffer) gave the same factor to the last bit
  and about 10% speed. The kernel is not the problem; the number of factorisations is.

### Newton tolerance

`newtonTolerance` is 1e-6 m, i.e. the largest vertex update must fall below one micrometre.

`test_garment` per frame:

| tolerance | Newton/substep | ms/frame | hem height |
|---|---|---|---|
| 1e-6 | 9.95 | 494 | 156.4 mm |
| 1e-5 | 4.99 | 255 | 156.2 mm |
| 1e-4 | 6.43 | 338 | 162.4 mm |

The predicted hem height is 161.2 mm.

At 1e-5 the frame cost halves with the same result. The settled state jitters a little more (the test's KE < 1e-6 settle
check trips at frame 247 instead of 160), so the total run time only drops from 79 s to 63 s.

### Reusing a stale factor (CholeskyPCG)

Hanging 0.8 m patch, 900 vertices: 8.3 factorisations per frame instead of 20, but each PCG iteration is a full pair of
triangular solves (118 per frame), so the frame costs the same (332 vs 347 ms). No win.

## GPU-shaped solvers on real cotton (6000/4000 N/m tensile)

The question for a GPU port is how many cheap parallel iterations replace one Newton step.

### Newton + conjugate gradient

Same answer as Cholesky. Iterations per frame on the hanging 0.8 m patch:

| vertices | SSOR (sequential) | block-Jacobi (GPU-parallel) |
|---|---|---|
| 441 | 1106 | 2081 |
| 900 | 2115 | 5193 |
| 1681 | 2664 | 5551 |

Each iteration is a few kernels plus two global reductions, so thousands per frame on a GPU is roughly 10k–20k
dispatches. Not attractive without a multigrid preconditioner (Tamstorf et al. 2015), which is a project of its own.

### Vertex Block Descent (Chen et al. 2024), `Integrator::VBD`

Per-vertex 3x3 Newton over graph colours.

- At 2 substeps it needs about 200 sweeps to match Newton on the hanging 0.4 m patch.
- With 20–40 sweeps it is not merely soft: it keeps 1.9 J of stretch energy after 20 sweeps, where the converged state
  stores almost none. That energy returns as motion, and the patch swings up past its pins.
- The global energy falls on every sweep (checked with `FL_VBD_DEBUG=<frame>`), so this is slow convergence of long
  stretch modes, not an energy bug.
- Chebyshev acceleration (rho 0.9) did not help at 40 sweeps.
- The adaptive initialisation (paper section 3.5) did not fix it at 2 substeps either.

**Small steps work.** Many substeps with one sweep each, for the same total sweeps (hanging 0.4 m patch, frame 119):

| configuration | lowest point | KE | strain p95 / max while moving | strain p95 / max at f119 |
|---|---|---|---|---|
| Newton, 2 substeps | 0.600 m | 3.6e-3 J | 0.12% / 2.5% | 0.18% / 0.95% |
| VBD 40 substeps × 1 sweep | 0.610 m | 1.4e-3 J | 1.3–1.7% / 7.7% | 0.28% / 1.6% |
| VBD 60 × 1 | 0.709 m | 2.1e-4 J | 0.6% / 3.7% | 0.21% / 1.7% |
| VBD 20 × 2 | 0.601 m | 3.9e-3 J | 1.4% / 19% | 0.42% / 5.8% |

So small-step VBD reaches the right shape. It stretches about 10× more than Newton while the cloth is moving, which
shows as rubberiness in fast motion.

### On the garment (`test_garment`, tube on an ellipsoid, VBD 40 substeps × 1 sweep)

| configuration | result |
|---|---|
| friction mode 2, self-collision off | settles: KE 6.9e-6 J, seam gap 2.4 mm, clearance 1.65 mm, hem 139.7 mm (Newton 156.4, predicted 161.2) |
| friction off | blows up: KE 18 J, seams 59 mm apart |
| self-collision on | blows up |

Self-collision is the post-solve vertex-triangle projection. At small h its position corrections become large velocities.

## Inexact linearised solve + strain limiting (the Baraff-Witkin / commercial-tool policy)

One Newton iteration per substep, conjugate gradient with block-Jacobi preconditioning capped at a fixed iteration
budget (not run to tolerance), then a strain-limiting pass (Provot 1995) that shortens any edge longer than
(1 + strainLimit) x rest.

New options:
- `SolverParams::strainLimit`, `strainLimitPasses`;
- `cgWarmStart` (it did not help here).

On the hanging 0.4 m patch, 5 substeps x 1 linearised solve x 50 CG iterations already matches Newton without a strain
limit:

| | lowest point | strain p95 / max at f119 | time |
|---|---|---|---|
| this policy | 0.599 m | 0.22% / 2.5% | 4.3 ms/frame |
| exact | 0.600 m | 0.18% / 0.95% | 22 ms/frame |

On larger hanging patches (900+ vertices) 50 iterations cannot carry the weight to the two pinned corners. Without a
strain limit it blows up; with one it stays stable but hangs wrong. Hanging from two points is the worst case for an
iteration budget, because every load has to travel across the whole mesh.

`test_garment` (tube resting on a body, the real use case), 300 frames:

| configuration | KE | seam gap | clearance | hem (predicted 161.2) | ms/frame |
|---|---|---|---|---|---|
| Newton + Cholesky (default) | 9.3e-7 | 0.56 mm | 1.65 mm | 156.4 mm | 494 |
| 4 substeps, CG 50, no limit | blows up | | | | |
| 5 substeps, CG 50, limit 3% | 9.4e-3 | 5.33 mm | 1.65 mm | 111.2 mm | 18 |
| 5 substeps, CG 200, limit 3% | 3.1e-4 | 3.26 mm | 1.65 mm | 135.0 mm | 49 |
| 10 substeps, CG 50, limit 3% | 2.9e-4 | 2.33 mm | 1.65 mm | 138.9 mm | 37 |
| **10 substeps, CG 100, limit 3%** | 1.6e-4 | 1.49 mm | 1.65 mm | 146.6 mm | 57 |

The last two pass every threshold of the test (KE < 5e-4, gap < 4 mm, clearance > -1 mm, hem within 40 mm). That is
9-13x faster than the current solver on the CPU. Every operation in the loop is data-parallel:
- assembling the 3x3 blocks;
- the sparse block matrix-vector product;
- the 3x3 block-Jacobi inverse;
- dot products;
- strain limiting (Jacobi or coloured on the GPU).

On the CPU the CG cost is the matrix-vector product (callgrind: ~63% of instructions), about 30 ns per unknown per
iteration on this machine (double precision, 2-ring 3x3 blocks, single thread).

### In the editor (`FL_FAST=1`, plan_loader.gd)

Tee, average body, standing, 60 frames; wall time per frame including the editor:

| quality | vertices | Newton (default) | fast | speed-up |
|---|---|---|---|---|
| preview | 475 | 187 ms | 67 ms | 2.8x |
| fine | 1131 | 1013 ms | 138 ms | 7.3x |

Front and back renders at frame 59 show the same drape, hem and sleeve shape. The fine fast run has one fold at the right
neckline. The sleeve-hem artifacts are present in both.

## What this means for the GPU plan

0. **Recommended (now built, see "The GPU solver" below):** the inexact linearised solve above (10 substeps, CG 100, strain limit 3%) as the GPU solver. It
   uses the same energies, matrix and contact handling as the current Newton path, so the editor keeps its behaviour.
   It passes the garment test today on the CPU. The GPU work is the matrix-vector product, the block-Jacobi
   preconditioner, the dot-product reductions and the strain-limit pass. The cost per frame is
   substeps x CG iterations x (a few kernels), so fusing each CG iteration into 2-3 dispatches matters.
1. Small-step VBD is the other GPU-shaped method that converges on stiff cotton. Its cost is substeps × colours dispatches.
   - Per-dispatch overhead on the M3 Pro through Godot/MoltenVK is **unmeasured**.
   - That number decides whether it is fast.
2. Before porting, VBD needs:
   - self-contact as an energy inside the sweep (as in the VBD paper), not the post-solve projection;
   - the frictionless blow-up understood;
   - a stretch fix for fast motion (more sweeps, or a strain-limiting pass).
3. Meanwhile the CPU path has cheap wins with no change in result: `newtonTolerance` 1e-5 (2× per frame), threads over
   independent subtrees of the nested-dissection tree, and Apple Accelerate's sparse Cholesky on macOS (unmeasured here).

## The GPU solver (done 2026-10-15)

`gdextension/src/gpu_cg.{h,cpp}`: the block-Jacobi conjugate gradient of the fast solve as one Godot compute shader
(GLSL, compiled by Godot to SPIR-V; Vulkan on Linux and Windows, Metal through MoltenVK on macOS).

**Design.** The whole CG solve is **one dispatch of one 256-thread workgroup**. It loops over the iterations with
workgroup barriers between the steps (matrix-vector product, reductions, updates). There are no per-iteration dispatches
or read-backs. Per substep the CPU still assembles the matrix (3x3 blocks) and the right-hand side, uploads them, runs
the dispatch, waits, and reads back the step. A cloth system of a few thousand vertices fits one compute unit. Splitting
each CG step into its own dispatch would mean ~4000-6000 launches per frame, so launch overhead would dominate.

**Wiring.**
- `ClothSolver::setExternalLinearSolver` (cloth_core) hands every CG solve to an outside solver through
  `LinearSystemView`.
- `FailoringSim.set_param("gpu", 1)` attaches the GPU solver; `FL_FAST=1 FL_GPU=1` in the editor.
- When there is no GPU device (headless, Compatibility renderer), every solve falls back to the CPU CG and
  `get_solver_stats()["gpu_error"]` says why.

**Threading.** With the GPU on, the editor steps on the main thread. With the device used from the editor's worker
thread while the main thread drew, Godot 4.3 crashed (SwiftShader, SIGSEGV in the main loop). Creating the device on
the main thread was not enough on its own. A device shared with the renderer's queue is the likely reason (unverified).

**Correctness.** `cgBlockJacobiFloat` / `cgBlockJacobiDouble` (cloth_core/src/linear_ext.cpp) are the same algorithm on
the CPU in single and double precision. With `set_param("gpu_verify", 1)` every GPU solve is redone on the CPU for the
same number of iterations in both precisions. In single precision this CG is sensitive to summation order on garment
systems: float vs double, same iterations, differs by up to 3.4% of the solution (`test_garment` fast settings). So the
check is that the GPU is as close to the double result as the CPU's own float run.
`godot/tests/gpu_check.tscn`, on SwiftShader (software Vulkan, see below):

| scene | worst solve vs double: GPU | CPU float | worst per-solve GPU / CPU-float error ratio | after 90 frames vs the double CPU run |
|---|---|---|---|---|
| hanging patch (479 vertices) | 1.96e-4 | 1.97e-4 | 1.47 | 0.27 cm average, 2.5 cm at most |
| drape on a sphere (949 vertices) | 2.85e-3 | 2.42e-3 | 1.33 | 1.33 cm average, 6.7 cm at most (folds) |

The same iteration counts in every solve. Solves whose largest step is below 1 nm are skipped by the check: a cloth at
rest solves for 1e-17 m steps, where the GPU flushes tiny floats to zero (one such solve showed a ratio of 419 for an
error of 1e-20 m).

The fine tee in the editor on the GPU path (60 frames, 600 GPU solves) shows no skin through the cloth (poke.py:
0.00%), and its front and back renders look like the CPU fast solve. Both have the fast solve's ragged sleeve hem.

**Speed: not measured on a real GPU.** SwiftShader runs the shader on this machine's 2 CPU cores, about 60-150 ms per
solve, so its timings say nothing. The number to measure on the M3 Pro is `gpu_last_ms` (upload, dispatch, wait,
download per solve) for the fine tee: the CPU CG costs about 10 ms per solve there (138 ms/frame over 10 substeps,
assembly included).

### Running it on the Mac

```
tools/build_gdext.sh                                   # rebuilds godot/bin/libfailoring.dylib
godot --path godot res://tests/gpu_check.tscn          # needs a window (Forward+ renderer); prints GPU lines, ms/frame
FL_FAST=1 FL_GPU=1 godot --path godot                  # the editor with the GPU solve
```

`get_solver_stats()` reports `gpu_ready`, `gpu_device`, `gpu_last_ms`, `gpu_solves`, `gpu_error`. If `gpu_last_ms` is
dominated by upload and wait rather than the shader, the next steps are:
- assemble the matrix on the GPU too (no per-substep upload);
- keep the whole substep on the GPU.

### Software Vulkan for testing here (SwiftShader)

No GPU in the cloud container. SwiftShader (github.com/google/swiftshader) built from source with its Vulkan driver
only (`-DREACTOR_BACKEND=Subzero`, tests off). It has no Xlib surface, which Godot 4.3 needs on X11, so a local patch adds
`vkCreateXlibSurfaceKHR` on top of its XCB surface (`XGetXCBConnection` from libX11-xcb, loaded at runtime). Then:

```
VK_ICD_FILENAMES=.../build-ss/Linux/vk_swiftshader_icd.json xvfb-run -a godot --rendering-driver vulkan --path godot res://tests/gpu_check.tscn
```

SwiftShader allows 4 descriptor sets, so Godot's 3D scene shaders fail to compile (the 3D view stays empty). The compute
shader uses one set and runs.

## Tools (scratch, not in the repo)

- `probe.cpp`: hanging patch, Newton vs VBD; env SUB, CAP, TOL, EVERY.
- `scale.cpp`: Cholesky vs CG(SSOR) vs CG(block-Jacobi) vs CholeskyPCG at a given spacing.
- `fbench.cpp`: factor-only benchmark.
- `tg.cpp`: `test_garment` with env TOL, SUB, NOSELF, FR, KC, INIT, NF.

## The GPU substep (done 2026-10-29)

`gdextension/src/gpu_step.{h,cpp}` runs whole frames of the fast solve on the GPU; `cloth_core/src/cloth_gpu_model.cpp`
exports the solver as flat arrays (`fl::GpuModel`). `set_param("gpu_step", 1)`, `FL_GPU_STEP=1`, or the editor's
**GPU solver** checkbox (Fabric tab, on by default with a window; `FL_CPU=1` turns the default off).

**Measured on the M3 first (phase 0, `godot/tests/gpu_dispatch_bench.tscn`).**
- A tiny dispatch costs 1.3-1.9 us of GPU time inside one compute list with barriers, plus 0.2 us to record.
  So the CG is many small multi-workgroup dispatches, not one workgroup looping.
- A local RenderingDevice made, used and freed on a worker thread ran 1000 frames. Made on a worker and freed on the
  main thread while it draws: fine 20 times out of 20. So the editor keeps its step worker and Render mode its thread.

**Layout.** One submission per frame, one read-back (positions, velocities, contact state); the CPU solver stays the
owner of the state, so pins, teleports and a switch back to the CPU need nothing special. Per substep: predict, lagged
friction, contact lift, element kernel (local gradients and 3x3 blocks into scratch), gather into the block matrix and
the gradient (precomputed lists, no float atomics), right-hand side and hold filter, block-Jacobi CG in the pipelined
form (Ap by recurrence; 2 dispatches per iteration, the dot products summed by every workgroup from per-group partials
instead of a reduction dispatch), line search on the variational energy (10 trials), strain limit by colour, push-out,
self collision, velocity.

**Precision.** float32. Positions are the substep's start XP plus the displacement U: friction's stick threshold
(1.7e-8 m per substep) is below the float spacing of absolute positions near 1 m (6e-8 m), not of U.

**Self collision** is the CPU's vertex-triangle projection in Jacobi form: spatial hash by counting sort (int atomics),
corrections summed in fixed point (1e-9 m) and averaged per vertex, 4 rounds per substep. Two layers dropped on a
sphere, 90 frames: upper-layer vertices under the lower layer 0 (CPU) / 3 (GPU) / ~450 without self collision.

**Strain-limit order.** The CPU now projects strain-limit edges in greedy colour order (the GPU projects a colour at a
time). Sorted order vs colour order drifted 0.7 mm apart in the first frame of the A-line skirt; with the same order
the GPU tracks the CPU to 0.004 mm. Only the fast solve uses strain limiting; the Newton default is unchanged
(`test_garment` hem 165.6 mm before and after).

**The body moves through the frame.** The body is baked once per frame, at its end. On the GPU the contact of substep
k sees it short of that by the rest of its motion (the per-vertex surface motion the friction uses, times
1 - (k+1)/S), for the body grid and box props. Without it the whole frame's motion arrived at the first substep: in the
runway walk a knee swinging at about 4 m/s moved 7 cm in one frame, past the middle of the leg, and pushed the skirt
out through the front. The CPU path still moves the body once per frame.

**Not on the GPU** (the frame stays on the CPU, `gpu_step_cpu_reason` says why): barrier contact, contact multipliers,
the soft skin, hinges with a rest angle, friction mode 0, capsule / cylinder / ellipsoid colliders.

**Check: `godot/tests/gpu_step_check.tscn`** (window needed). Each scene against the CPU fast solve and a control (the
CPU with gravity 1e-6 stronger: how chaotic the scene is). 90 frames, M3:

| scene | verts | CPU fast ms/frame | GPU ms/frame | GPU-CPU apart (avg) | control |
|---|---|---|---|---|---|
| hanging patch | 479 | 13.0 | 20.2 | 0.36 cm | 0.23 cm |
| drape on a sphere | 949 | 26.1 | 21.6 | 1.79 cm | 1.13 cm |
| A-line skirt on the body | 680 | 14.0 | 17.4 | 1.11 cm | 1.33 cm |
| tiered skirt, Photo mesh, self collision | 2878 | 92.2 | 33.9 | 2.14 cm | 1.16 cm |
| two layers on a sphere, self collision | 2154 | 65.9 | 30.0 | 5.2 cm | 8.2 cm |

Plus a box prop (rests on it, carried 0.4 m up, nothing inside) and the tiered skirt walking in `skirt_cover_check`
(`FL_GPU_STEP=1`: 144 of 144 frames on the GPU, back covered throughout). The GPU's cost is nearly flat up to a few
thousand vertices (about 2700 dispatches of ~7 us), so small garments are not faster than the CPU; Photo-size
garments are about 3x faster than the CPU fast solve and about 45x faster than the CPU's default Newton solve at Photo
quality (1.5 s/frame for the tiered skirt).


## Persistent kernels, fusion and frozen frames (2026-10-30)

On the M3 a GPU dispatch of this solver's small kernels costs 5-11 us whatever it computes (the launch, the barrier before it and the
reductions inside it): the CG was 200 of the ~280 dispatches of a substep. Native-Metal Godot 4.7.2 does not change the solver frame
(10.5 ms against 10.5 on the Preview skirt; its gain is in submit overhead, 240 against 2683 ms for 1000 frames of 30 trivial
dispatches). What worked: a workgroup of 1024 threads that runs the whole CG loop (`cgAll`), the line search (`lsAll`) and the strain
colour passes (`strainAll`) with barriers; fused `pre` / `vertexInit` / `post`; a CG tolerance of 1e-4; skipping frames of a cloth that
has slept for a second. A single workgroup is one core: the CG loses above about 1000 vertices (1078: 15 ms against 13), so large meshes keep
the multi-dispatch CG (Photo, 2878 vertices: 26 ms, 2230 dispatches, CG-bound). Numbers, the equivalence check (`gpu_persist_check`, with a
float noise floor) and the failures on the way (a missing barrier made the first line search non-deterministic): `docs/REST_HANDOFF.md`, "Step 5".


## Walking frames spend the bake's time on Newton iterations; the knit clamp and the velocity filter (2026-10-31)

While the body moves, `set_body_positions` (the distance-field bake, 82-120 ms) is prefetched beside the solver step, so a frame lasts
max(bake, step). `SolverParams::movingSubsteps` / `newtonIterationsMoving` (`plan_loader.gd`: 2 x 8, 2 x 12 on the self-colliding tiers, up to
3500 vertices, full CG) therefore cost nothing visible: walk flutter falls to the exact solver's level (tee 0.52 -> 0.13 mm); the step
goes 13 -> 25 ms on Preview and 57 -> 75 ms on Photo. Two substeps are wrong for a still body (the cloth drifts), so the policy follows body
motion (`colliderMotion`). A CG that stops early in the later iterations is free on Preview and wrong on Photo. The strain pass of a knit
(100 % limit) is a hard clamp after one linearised solve; counted in the velocity the solve leaves, it fed a 2-cycle of 10-25 mm per substep at
the tee's neck. Kernel `saveU0` (before the strain pass) and the `KNIT` per-vertex buffer give knit vertices the pre-clamp solve as the
contact velocity filter's reference (`cvfKnit`); woven vertices keep the clamp's velocity (their 3 % limit damps). Details and numbers:
`docs/REST_HANDOFF.md`, "Step 7".


## The body bake on the GPU (2026-10-31)

`gdextension/src/gpu_bake_kernels.inc`: the distance grid of a posed body in the layout the solver kernels read, 5.5 ms against the CPU's 123 ms. Distances come from
splatting: a thread per visible triangle writes its exact distance to the fine samples in the rounded box of reach `band + 1.5 sqrt(3) h + h/4` around it with
`atomicMin` on the bits of the squared distance (non-negative floats order like ints), skipping samples a nearer triangle already holds (the plane distance is a lower
bound); a sample within reach of the skin ends up with the exact distance to its nearest triangle, so no propagation and no approximation (the CPU's Dial queue is
the approximate and the serial part). Signs are winding numbers along +x rows (crossings appended with an atomic counter per row, the sample sums the signs beyond
it), so overlapping parts of a body (arm on torso) stay correct; the buried skin that the CPU leaves out of the distances is found with the same ray through
`atomicExchange` linked lists over a 4 mm (y, z) grid, with no sort. The coarse level seeds exact distances, keeps the nearest triangle's id, and floods with
exact distances to the carried triangles (jump flooding, steps n/2 ... 1 and 1 again). Edge functions of the ray test are antisymmetric in the vertex order in float
too, so two triangles sharing an edge agree on which one a ray near it hits. Metal's fast-math makes infinity unsafe: empty is 1e30. Judge a baked field against a
brute-force distance, not against the CPU's grid (itself approximate, and its lattice sits at another phase). Numbers: `docs/REST_HANDOFF.md`, "Step 8".

