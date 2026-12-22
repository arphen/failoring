# Builds a FailoringSim garment exactly like the browser worker's 'build' message
# (app/src/worker.js): one material, solver params, floor + baked mesh body, panels in plan
# order, seams by piece id, start positions from FailoringWrap, display mesh. Quality is the
# browser's Standard (edge 0.04, 2 substeps, 8 Newton, 48 settle frames).
class_name FailoringPlanLoader
extends RefCounted

const Wrap = preload("res://wrap.gd")
const Seams = preload("res://seams.gd")
const Place3D = preload("res://place3d.gd")

const DISPLAY_MARGIN := 0.0008
const KNIT_STRAIN_LIMIT := 0.2   # the strain limit of knit edges in the fast solve (build: strain_limit_knit)


static func load_json(path: String) -> Dictionary:
	var text := FileAccess.get_file_as_string(path)
	if text.is_empty():
		return {}
	var v = JSON.parse_string(text)
	return v if v is Dictionary else {}


static func signed_area(outline: Array) -> float:
	var a := 0.0
	for i in outline.size():
		var q: Array = outline[(i + 1) % outline.size()]
		a += float(outline[i][0]) * float(q[1]) - float(q[0]) * float(outline[i][1])
	return a * 0.5


# Mirrors App.loadPattern: counter-clockwise outlines (remapping seam edges when a
# clockwise outline is reversed) plus piece defaults. Returns a deep copy.
static func normalize_plan(plan: Dictionary) -> Dictionary:
	var o: Dictionary = plan.duplicate(true)
	var seams: Array = o.get("seams", [])
	for p in o.get("pieces", []):
		var n: int = (p["outline"] as Array).size()
		if signed_area(p["outline"]) < 0.0:
			(p["outline"] as Array).reverse()
			for s in seams:
				for side in ["a", "b"]:
					if String(s[side][0]) == String(p["id"]):
						s[side] = Seams.reversed_side(s[side], n)
						s["reverse"] = not bool(s.get("reverse", false))
		p["grain"] = float(p.get("grain", 0.0))
		if not (p.get("table") is Dictionary):
			p["table"] = {"x": 0.0, "y": 0.0}
		if not (p.get("wrap") is Dictionary):
			p["wrap"] = {"theta": 0.0, "y": 0.5, "clear": 0.012}
		p["name"] = String(p.get("name", p.get("id", "?")))
	o["seams"] = seams.filter(func(s) -> bool: return s.has("a") and s.has("b"))
	return o


# plan pieces use [x, y] pairs; the sim takes PackedVector2Array.
static func to_outline(raw: Array) -> PackedVector2Array:
	var o := PackedVector2Array()
	o.resize(raw.size())
	for i in raw.size():
		o[i] = Vector2(float(raw[i][0]), float(raw[i][1]))
	return o


# Mirrors worker.js build(): returns {sim, order, first, n} or {} on error.
static func build(plan: Dictionary, sections: Dictionary, arms: Dictionary, standing: PackedVector3Array, body_tris: PackedInt32Array, fabric_id: String, quality: Dictionary, seam_stiffness: float, ramp_frames: int, self_collision: bool) -> Dictionary:
	var sim := FailoringSim.new()
	if not sim.load_materials("res://materials/fabrics.json"):
		push_error("plan_loader: cannot load materials")
		return {}
	sim.set_param("substeps", quality["sub"])
	sim.set_param("newton_iterations", quality["newton"])
	sim.set_param("seam_stiffness", seam_stiffness)
	sim.set_param("seam_ramp_frames", ramp_frames)
	if OS.has_environment("FL_SELF"):
		self_collision = OS.get_environment("FL_SELF") == "1"
	sim.set_param("self_collision", 1 if self_collision else 0)
	if self_collision:
		var edge_m := float(quality.get("edge", 0.025))
		var sth := float(OS.get_environment("FL_SELFTH")) if OS.has_environment("FL_SELFTH") else maxf(0.002, 0.08 * edge_m)
		sim.set_param("self_thickness", sth)
	sim.set_param("tension_stiffness", 1)  # the browser turns this on for garments
	# Skin friction inside the Newton solve (cloth_friction.cpp, mode 2): Coulomb with the contact force. The solver's
	# default (mode 0) scales friction with how deep a vertex sank into the body after the solve, and the contact keeps
	# that depth near zero, so it was almost frictionless: on a 15 degree slope a cotton patch slid 290 mm in 0.5 s where
	# Coulomb says 0 (test_friction). Walking average body, preview: cloth on the skin slid 4.4 -> 1.1 mm/frame (chinos)
	# and 3.2 -> 1.6 (tee), the tee sagged 18 -> 9 mm over the walk, its standing motion 2.1 -> 0.3 mm/frame.
	# FL_FRICTION=0 restores the old mode (comparisons).
	sim.set_param("body_friction_mode", float(OS.get_environment("FL_FRICTION")) if OS.has_environment("FL_FRICTION") else 2.0)
	# FL_FAST=1: the inexact solve of docs/GPU_SOLVER_NOTES.md (10 substeps, one linearised solve each, block-Jacobi CG
	# capped at 100 iterations, 3% strain limit), the GPU-shaped policy, for comparison with the Newton default.
	# FL_GPU_STEP=1 or quality["gpu"] (the editor's GPU solver): that solve with whole frames on the GPU
	# (gdextension/src/gpu_step.h); frames the GPU cannot run stay on the CPU with the same settings.
	var gpu_step := OS.get_environment("FL_GPU_STEP") == "1" or bool(quality.get("gpu", false))
	var fast_policy := false
	if OS.get_environment("FL_FAST") == "1" or gpu_step:
		sim.set_param("substeps", int(OS.get_environment("FL_SUB")) if OS.has_environment("FL_SUB") else 10)   # FL_SUB: solver experiments
		sim.set_param("newton_iterations", int(OS.get_environment("FL_NEWT")) if OS.has_environment("FL_NEWT") else 1)   # FL_NEWT: solver experiments
		sim.set_param("linear_solver", int(OS.get_environment("FL_LIN")) if OS.has_environment("FL_LIN") else 1)   # FL_LIN=0: Cholesky (experiments)
		sim.set_param("cg_block_jacobi", 1)
		# relative residual target of the CG: 1e-4, not the solver's 1e-5 (the iterations drop from 45 to 27 a substep, the rest
		# metrics of gpu_step_check stay within noise; 1e-3 cost the rest scenes 2x). FL_CGTOL: experiments
		sim.set_param("cg_tolerance", float(OS.get_environment("FL_CGTOL")) if OS.has_environment("FL_CGTOL") else 1e-4)
		sim.set_param("cg_max_iterations", float(OS.get_environment("FL_CG")) if OS.has_environment("FL_CG") else 100.0)
		sim.set_param("strain_limit", float(OS.get_environment("FL_STRAIN")) if OS.has_environment("FL_STRAIN") else 0.03)
		# the 3 % is a woven fabric's limit. Knits (tensile stiffness under 1000 N/m: jersey 100-250, fleece 400-800) stretch more, but not
		# without end: their linear stiffness is the loops sliding, and past 15-25 % the yarn itself carries the load. With the limit at
		# 100 % a tee was a rubber sheet: its neckline stretched over the shoulders and the tee slid down to the hips (Ultra, on the
		# standing body and in a Render), and walking at Preview it sagged 8 cm and came off one shoulder. FL_STRAINKNIT: experiments
		sim.set_param("strain_limit_knit", float(OS.get_environment("FL_STRAINKNIT")) if OS.has_environment("FL_STRAINKNIT") else KNIT_STRAIN_LIMIT)
		# sewing without momentum while the seams close (SolverParams::relaxFrames). FL_RELAX=0: the old start
		sim.set_param("relax_frames", float(OS.get_environment("FL_RELAX")) if OS.has_environment("FL_RELAX") else float(ramp_frames))
		sim.set_param("strain_limit_soft_below", float(OS.get_environment("FL_STRAINSOFT")) if OS.has_environment("FL_STRAINSOFT") else 1000.0)
		# Walking flutter (frame-to-frame alternation of a vertex): the single linearised solve. Photo and Ultra (self collision) are not interactive
		# (the body bake of a walking frame is 100+ ms there): while the body moves a substep runs 3 Newton iterations, the later ones with a CG that
		# stops after 8 steps or at 1e-2: Photo tiered skirt 0.52 -> 0.44 mm for +15 % on the solver. FL_NEWTM / FL_CGLATER / FL_CGTOLLATER override.
		var careful: bool = bool(quality.get("self", false))
		var submov_off: bool = OS.has_environment("FL_SUBMOV") and int(OS.get_environment("FL_SUBMOV")) <= 0
		sim.set_param("newton_moving", float(OS.get_environment("FL_NEWTM")) if OS.has_environment("FL_NEWTM") else (3.0 if (careful and not submov_off) else 0.0))
		sim.set_param("cg_later", float(OS.get_environment("FL_CGLATER")) if OS.has_environment("FL_CGLATER") else (8.0 if (careful and not submov_off) else 0.0))
		sim.set_param("cg_tol_later", float(OS.get_environment("FL_CGTOLLATER")) if OS.has_environment("FL_CGTOLLATER") else (0.01 if (careful and not submov_off) else 0.0))
		sim.set_param("substeps_moving", float(OS.get_environment("FL_SUBMOV")) if OS.has_environment("FL_SUBMOV") else 0.0)   # experiments: substeps of a moving-body frame
		sim.set_param("cvf_knit", 0.0 if OS.get_environment("FL_CVFKNIT") == "0" else 1.0)   # FL_CVFKNIT=0: a knit's strain limit feeds velocity (the old behaviour)
		if OS.has_environment("FL_TENS"):   # the Hessian model of the fast solve: 0 / 1 = without / with the tension term, fixed (experiments)
			sim.set_param("hessian_auto", 0.0)
			sim.set_param("tension_stiffness", float(OS.get_environment("FL_TENS")))
		fast_policy = true   # the settle factor is set once the cloth is built (its size decides it)
		if OS.has_environment("FL_DAMP"):   # FL_STRAIN, FL_DAMP: solver experiments (as FL_CG)
			sim.set_param("damping_scale", float(OS.get_environment("FL_DAMP")))
		# Rigid-motion-invariant per-mode Kelvin-Voigt strain-rate damping inside the variational energy:
		# damps internal elastic flutter/chatter with zero drag on rigid translation/rotation and zero static bias.
		var sd := float(OS.get_environment("FL_SDAMP")) if OS.has_environment("FL_SDAMP") else 0.0005
		var bd := float(OS.get_environment("FL_BDAMP")) if OS.has_environment("FL_BDAMP") else 0.002
		sim.set_param("stretch_damping", sd)
		sim.set_param("shear_damping", sd)
		sim.set_param("bend_damping", bd)
		if OS.has_environment("FL_SEAMDAMP"):
			sim.set_param("seam_damping", float(OS.get_environment("FL_SEAMDAMP")))
		if OS.has_environment("FL_HUBER"):
			sim.set_param("seam_huber_delta", float(OS.get_environment("FL_HUBER")))
		if OS.has_environment("FL_AL"):
			sim.set_param("contact_al", float(OS.get_environment("FL_AL")))
		if OS.has_environment("FL_ALSTIFF"):
			sim.set_param("contact_al_stiffness", float(OS.get_environment("FL_ALSTIFF")))
		if OS.has_environment("FL_ALEL"):
			sim.set_param("contact_al_elastic", float(OS.get_environment("FL_ALEL")))
		if OS.has_environment("FL_CDAMP"):
			sim.set_param("contact_damping", float(OS.get_environment("FL_CDAMP")))
		if OS.has_environment("FL_NEWTOL"):
			sim.set_param("newton_tolerance", float(OS.get_environment("FL_NEWTOL")))
		if OS.has_environment("FL_AMG"):
			sim.set_param("cg_amg", float(OS.get_environment("FL_AMG")))
		if OS.has_environment("FL_AMGP"):
			sim.set_param("cg_amg_parents", float(OS.get_environment("FL_AMGP")))
		if OS.has_environment("FL_AMGR"):
			sim.set_param("cg_amg_radius", float(OS.get_environment("FL_AMGR")))
		if OS.has_environment("FL_AMGC"):
			sim.set_param("cg_amg_coarse_iters", float(OS.get_environment("FL_AMGC")))
		if OS.has_environment("FL_AMGOM"):
			sim.set_param("cg_amg_omega", float(OS.get_environment("FL_AMGOM")))
		# Rest (docs/RESEARCH_RESULTS_SOLVER.md, failure 1: the fast solve never came to rest). Measured with rest_probe.tscn / bench_rest:
		# - contact_velocity_filter: the post-solve projections (body push-out, self collision) no longer turn their pushes into velocity.
		# - self_friction: cloth-on-cloth friction for the self-collision projection (real fabric about 0.3-0.5), so folds and layers
		#   that press on themselves stop chattering. Together: the tube dress on an ellipsoid, 3.7 mm of motion per frame and 113 mm
		#   excursion -> 0.02 mm and 0.5 mm.
		# - sleep_step / sleep_grip: after 10 frames in which the mean vertex moves less than 2 mm the cloth sleeps: velocity is dropped
		#   every substep (a relaxation, it cannot swing or chatter) and the body friction capacity is x100 (a resting contact holds).
		#   The tiered skirt (Photo mesh) held 1.0 mm per frame and 15-30 mm of excursion for ever; asleep it moves 0.03 mm and 2.5 mm.
		#   It wakes when the body moves, the model or a setting changes, or the cloth is disturbed (SolverParams::sleepStep).
		# FL_CVF=0, FL_SELFMU=0, FL_SLEEP=0 give the old behaviour; FL_GRIP overrides the grip.
		sim.set_param("contact_velocity_filter", 0.0 if OS.get_environment("FL_CVF") == "0" else 1.0)
		sim.set_param("self_friction", float(OS.get_environment("FL_SELFMU")) if OS.has_environment("FL_SELFMU") else 0.5)
		sim.set_param("sleep_step", float(OS.get_environment("FL_SLEEP")) if OS.has_environment("FL_SLEEP") else 0.002)   # m per frame
		sim.set_param("sleep_grip", float(OS.get_environment("FL_GRIP")) if OS.has_environment("FL_GRIP") else 100.0)
		# a cloth asleep for a second and moving under 0.1 mm a frame is not simulated at all (zero GPU and CPU cost until something
		# wakes it: body motion, an edit, a setting). FL_NOSKIP=1: simulate every frame (tests that count frames)
		sim.set_param("sleep_skip", 0.0 if OS.get_environment("FL_NOSKIP") == "1" else 1.0)
		# FL_GPU=1: those CG solves on the GPU (gdextension/src/gpu_cg.h); needs the Forward+ or Mobile renderer
		if OS.get_environment("FL_GPU") == "1":
			sim.set_param("gpu", 1)
		if gpu_step:
			sim.set_param("gpu_step", 1)
			# the body's distance grid is made on the GPU in the step's own submission (gdextension/src/gpu_bake_kernels.inc): 80-120 ms
			# of CPU bake per walking frame become a few ms of GPU. FL_NO_GPUBAKE=1: bake on the CPU (set_body_positions), as before
			sim.set_param("gpu_bake", 0.0 if OS.get_environment("FL_NO_GPUBAKE") == "1" else 1.0)
			if OS.has_environment("FL_BAKE_BAND"):
				sim.set_param("gpu_bake_band", float(OS.get_environment("FL_BAKE_BAND")))
			if OS.has_environment("FL_BAKE_COARSE"):
				sim.set_param("gpu_bake_coarse", float(OS.get_environment("FL_BAKE_COARSE")))
	if OS.has_environment("FL_SLIP"):
		sim.set_param("friction_slip_velocity", float(OS.get_environment("FL_SLIP")))
	sim.add_plane(Vector3.ZERO, Vector3.UP)  # feet stand on y = 0, like the browser floor
	if sim.set_body_mesh(standing, body_tris, float(quality.get("body_h", 0.007))) < 0.0:
		push_error("plan_loader: body bake failed")
		return {}
	if OS.has_environment("FL_PROF"):
		print("PROF build: %s at %d ms" % ["body mesh", Time.get_ticks_msec()])
	sim.begin()
	var order: Array = []
	var first := {}
	for pc in plan["pieces"]:
		# an outfit's merged plan carries each piece's own fabric (outfit.gd); a single garment uses fabric_id
		var fab := String(pc.get("fabric", fabric_id))
		var holes: Array = pc.get("holes", [])
		var idx := -1
		if holes.is_empty():
			idx = sim.add_polygon_panel(to_outline(pc["outline"]), quality["edge"], fab,
				Vector3.ZERO, Vector3.RIGHT, Vector3.UP, float(pc.get("grain", 0.0)), String(pc.get("id", "?")))
		else:
			# holes (a neck hole, a vent): the mesh has no cloth inside them and their edges are free
			var hole_outlines := []
			for h in holes:
				hole_outlines.append(to_outline(h))
			idx = sim.add_polygon_panel_with_holes(to_outline(pc["outline"]), hole_outlines, quality["edge"], fab,
				Vector3.ZERO, Vector3.RIGHT, Vector3.UP, float(pc.get("grain", 0.0)), String(pc.get("id", "?")))
		if idx < 0:
			push_error("plan_loader: panel failed: " + String(pc.get("id", "?")))
			return {}
		order.append(String(pc["id"]))
		first[String(pc["id"])] = sim.get_first_vertex(idx)
	var index_of := {}
	for i in order.size():
		index_of[order[i]] = i
	for s in plan.get("seams", []):
		var a: String = s["a"][0]
		var b: String = s["b"][0]
		if not index_of.has(a) or not index_of.has(b):
			continue
		if a == b and int(s["a"][1]) == int(s["b"][1]):
			continue  # a seam may join two edges of one piece, but not an edge to itself
		sim.add_seam(index_of[a], int(s["a"][1]), index_of[b], int(s["b"][1]), bool(s.get("reverse", false)))
	# Start positions: the wrap evaluated at the solver's own mesh vertices (worker.js P2).
	var pos := sim.get_positions()
	var uvs := {}
	var ranges := {}
	for pc in plan["pieces"]:
		var pid := String(pc["id"])
		var wrap := Wrap.new(pc, sections, arms)
		var uv := sim.get_panel_vertices_2d(index_of[pid])
		var f0: int = first[pid]
		uvs[pid] = uv
		ranges[pid] = {"first": f0, "count": uv.size()}
		for i in uv.size():
			pos[f0 + i] = wrap.point(uv[i].x, uv[i].y)
		Place3D.apply(pos, f0, uv.size(), pc)  # the piece's free move and turn in 3D, if it has one (place3d.gd)
	sim.set_positions(pos)
	if OS.has_environment("FL_PROF"):
		print("PROF build: %s at %d ms" % ["panels, seams, wrap", Time.get_ticks_msec()])
	var tacks := _sew_tacks(sim, plan, index_of, first, uvs)
	sim.setup_display()
	if OS.has_environment("FL_PROF"):
		print("PROF build: %s at %d ms" % ["tacks, display", Time.get_ticks_msec()])
	if fast_policy:
		# Settling takes more substeps (SolverParams::settleSubstepFactor): while the body is still and the cloth awake, 3x the substeps up to
		# 1200 vertices, 2x up to 3500, none above (the cost is only paid until the cloth sleeps, then it is zero). Measured on the GPU,
		# Preview mesh, tee / curvy tee / chinos, mean step per vertex per frame: 0.62 / 0.45 / 0.27 mm at 1x, 0.38 / 0.19 / 0.17 at 2x,
		# 0.13 / 0.19 / 0.13 at 3x (the worst vertex 5.8 / 11.3 / 2.0 mm at 1x, 0.9 / 1.0 / 1.0 at 3x).
		var nv := sim.get_vertex_count()
		var settle := 3.0 if (nv <= 1200 and not (self_collision and nv > 800)) else (2.0 if nv <= 3500 else 1.0)
		sim.set_param("settle_substeps", float(OS.get_environment("FL_SETTLE_SUB")) if OS.has_environment("FL_SETTLE_SUB") else settle)
		# Walking: 2 substeps of 8 Newton iterations instead of 10 of 1. Walk flutter (fourth difference / 16, GPU,
		# mean mm; tee / curvy tee / chinos / pencil, Preview): 0.52 / 0.39 / 0.57 / 0.28 before, 0.13 / 0.19 / 0.26 / 0.21 after, the exact solver
		# 0.17 / 0.19 / 0.29 / 0.12; Photo tiered skirt 0.44 -> 0.32. The solver step of a walking frame goes 13 -> 25 ms (Preview), 16 -> 31 (Standard),
		# 57 -> 74 (Photo with 12 iterations, 0.32 mm; 8 iterations: 50 ms, 0.37 mm, the Photo default: the CG ends at a residual of 1-3e-2 there, more
		# iterations buy little). That was hidden behind the CPU bake of the body's distance field (82 / 118 / 119 ms, prefetched beside the solve); with the
		# bake on the GPU (gpu_bake, 5 ms inside the step) it is the frame time: 29 / 35 / 71 ms a walking frame. Past 3500 vertices (Ultra) the
		# 10-substep policy above stays. FL_SUBMOV (0 = off) / FL_NEWTM override.
		var use_amg_default := (nv > 1024 and not OS.has_environment("FL_AMG")) or (OS.has_environment("FL_AMG") and int(OS.get_environment("FL_AMG")) >= 1)
		if use_amg_default:
			var amg_mode := int(OS.get_environment("FL_AMG")) if OS.has_environment("FL_AMG") else 2
			sim.set_param("cg_amg", float(amg_mode))
			sim.set_param("cg_amg_parents", float(OS.get_environment("FL_AMGP")) if OS.has_environment("FL_AMGP") else 1.0)
			sim.set_param("cg_amg_radius", float(OS.get_environment("FL_AMGR")) if OS.has_environment("FL_AMGR") else 4.0)
			sim.set_param("cg_amg_coarse_iters", float(OS.get_environment("FL_AMGC")) if OS.has_environment("FL_AMGC") else 8.0)
			sim.set_param("cg_amg_omega", float(OS.get_environment("FL_AMGOM")) if OS.has_environment("FL_AMGOM") else 0.45)
			if not OS.has_environment("FL_CG"):
				sim.set_param("cg_max_iterations", 20.0)
		var amg_on := use_amg_default
		var max_amg_walk := 5000 if amg_on else 3500
		if nv <= max_amg_walk and not OS.has_environment("FL_SUBMOV"):
			var self_tier: bool = bool(quality.get("self", false))
			sim.set_param("substeps_moving", 2.0)
			sim.set_param("newton_moving", float(OS.get_environment("FL_NEWTM")) if OS.has_environment("FL_NEWTM") else (4.0 if amg_on else 8.0))
			# With two-level AMG on large meshes (nv > 1024), 4 Newton iters with 20 / 10 AMG-CG iters (tol 5e-3) beats
			# 8-12 iters of 100-step block-Jacobi in both accuracy (Photo tiered flutter 0.35 -> 0.21 mm) and speed (48 -> 28 ms).
			var cheap_cg := nv <= 1200 and not self_tier
			var def_later := 10.0 if amg_on else (20.0 if cheap_cg else 0.0)
			var def_tol_later := 0.005 if amg_on else (0.01 if cheap_cg else 0.0)
			sim.set_param("cg_later", float(OS.get_environment("FL_CGLATER")) if OS.has_environment("FL_CGLATER") else def_later)
			sim.set_param("cg_tol_later", float(OS.get_environment("FL_CGTOLLATER")) if OS.has_environment("FL_CGTOLLATER") else def_tol_later)
	var chains := {}
	for pc in plan["pieces"]:
		var pid := String(pc["id"])
		var edge_lists := []
		for e in (pc["outline"] as Array).size():
			edge_lists.append(sim.get_edge_chain(index_of[pid], e))
		chains[pid] = edge_lists
	return {"sim": sim, "order": order, "first": first, "n": sim.get_vertex_count(), "warn": sim.get_warnings(),
		"uv": uvs, "ranges": ranges, "chains": chains, "p2": pos.duplicate(), "tris": sim.get_indices(), "tacks": tacks}


# Tacks (live_drape.gd, docs/LIVE_DRAPE_PLAN.md): p["tacks"] = [[x, y, other piece id, ox, oy]], pattern points sewn
# together by a point seam between the nearest vertices. The other piece's id is the table's; in a merged outfit it
# carries this piece's garment prefix. Returns the sewn vertex pairs.
static func _sew_tacks(sim: FailoringSim, plan: Dictionary, index_of: Dictionary, first: Dictionary, uvs: Dictionary) -> Array:
	var out := []
	for pc in plan["pieces"]:
		var pid := String(pc["id"])
		var pre := "g%d_" % int(pc["garment"]) if pc.has("garment") else ""   # outfit.gd prefix()
		for t in pc.get("tacks", []):
			var other := String(t[2])
			if not index_of.has(other) and index_of.has(pre + other):
				other = pre + other
			if not index_of.has(other):
				continue
			var a := _nearest(uvs[pid], Vector2(float(t[0]), float(t[1]))) + int(first[pid])
			var b := _nearest(uvs[other], Vector2(float(t[3]), float(t[4]))) + int(first[other])
			if a != b and sim.add_point_seam(a, b, 0.02):
				out.append([a, b])
	return out


static func _nearest(uv: PackedVector2Array, p: Vector2) -> int:
	var best := 0
	for j in uv.size():
		if uv[j].distance_squared_to(p) < uv[best].distance_squared_to(p):
			best = j
	return best
