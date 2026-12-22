# GPU frame bench: one garment, one sim, the editor's setup (dressing flow of sleep_walk_probe.gd); times sim.step(1) on the main
# thread with a static body (the solver alone) and optionally while walking (FL_WALKBENCH=1: body pose, soft tissue and the SDF bake
# included, as the editor's worker thread does). Prints median / mean / min ms per frame, and the GPU stepper's counters.
#   godot --path godot res://tests/gpu_frame_bench.tscn
# Environment: FL_CASE (garment:preset, default penelope:average), FL_Q (preview|photo|standard), FL_FRAMES (default 120), FL_SETTLE
# (frames before timing, default 80), FL_CPU=1 (CPU path), plus every solver switch of plan_loader.gd (FL_SUB, FL_CG, FL_NEWT, ...).
extends Node

const Probe = preload("res://tests/sleep_walk_probe.gd")
const BodyGen = preload("res://body_gen.gd")
const PlanLoader = preload("res://plan_loader.gd")
const Soft = preload("res://soft_tissue.gd")


func _ready() -> void:
	var spec := (OS.get_environment("FL_CASE") if OS.has_environment("FL_CASE") else "penelope:average").split(":")
	var qkey := OS.get_environment("FL_Q") if OS.has_environment("FL_Q") else "preview"
	var frames := int(OS.get_environment("FL_FRAMES")) if OS.has_environment("FL_FRAMES") else 120
	var settle := int(OS.get_environment("FL_SETTLE")) if OS.has_environment("FL_SETTLE") else 80
	var walk := OS.get_environment("FL_WALKBENCH") == "1"
	var q: Dictionary = (Probe.QUALITIES[qkey] as Dictionary).duplicate()
	q["gpu"] = not OS.has_environment("FL_CPU")
	var M: Dictionary = BodyGen.load_data(PlanLoader.load_json("res://assets/body_data.json"))
	var meas: Dictionary = (BodyGen.PRESETS.get(spec[1], BodyGen.PRESETS["average"]) as Dictionary).duplicate()
	var rest = BodyGen.generate(M, meas, null)
	var stand: Dictionary = BodyGen.stand(M, rest)
	var probe = Probe.new()
	var built: Dictionary = probe._build(spec[0], spec[1], {"M": M, "stand": stand, "dress": {}}, q)
	built["start_abd"] = 0.0
	if built.is_empty():
		print("BENCHF build failed")
		get_tree().quit(1)
		return
	var sim: FailoringSim = built["sim"]
	var soft = Soft.new()
	soft.setup(M, meas, int(M["nb"]))
	var body0 := Probe._v3(stand["pos"])
	for f in range(1, settle + 1):
		if f <= 21:
			sim.set_param("gravity_y", -9.81 * minf(1.0, pow(float(f) / 20.0, 2.0)))
		sim.step(1)
	var times: Array = []
	var t_pose := 0.0
	var t_bake := 0.0
	var t_step := 0.0
	var t_disp := 0.0
	var t_norm := 0.0
	var t_misc := 0.0
	for k in range(1, frames + 1):
		var t0 := Time.get_ticks_usec()
		if walk:
			var stride := Probe._smooth(minf(1.0, float(k) / 24.0))
			var pose: Dictionary = BodyGen.pose(M, rest, fposmod(float(k) / 64.0, 1.0), {"stride": stride, "arms": stride, "armAbduct": stand.get("armAbduct", BodyGen.ARM_ABDUCT)})
			var body := soft.apply(Probe._v3(pose["pos"]), true)
			var t1 := Time.get_ticks_usec()
			sim.set_body_positions(body)
			var t2 := Time.get_ticks_usec()
			t_pose += (t1 - t0) / 1000.0 / frames
			t_bake += (t2 - t1) / 1000.0 / frames
		var t3 := Time.get_ticks_usec()
		sim.step(1)
		t_step += (Time.get_ticks_usec() - t3) / 1000.0 / frames
		if walk:   # what the editor's worker does after the step (_run_step): the display mesh, its normals, the cloth positions, the statistics
			var t4 := Time.get_ticks_usec()
			var disp := sim.get_display_positions(0.0008)
			var t5 := Time.get_ticks_usec()
			sim.get_display_normals(disp)
			var t6 := Time.get_ticks_usec()
			sim.get_positions()
			sim.get_kinetic_energy()
			sim.get_max_seam_gap()
			sim.get_min_body_clearance()
			sim.get_solver_stats()
			var t7 := Time.get_ticks_usec()
			t_disp += (t5 - t4) / 1000.0 / frames
			t_norm += (t6 - t5) / 1000.0 / frames
			t_misc += (t7 - t6) / 1000.0 / frames
		times.append((Time.get_ticks_usec() - t0) / 1000.0)
	if walk:
		print("BENCHF walking frame split: body pose + soft tissue (GDScript) %.1f ms, set_body_positions (the SDF bake) %.1f ms, sim.step %.1f ms | after the step: display positions %.1f ms, display normals %.1f ms, positions + statistics %.1f ms" % [t_pose, t_bake, t_step, t_disp, t_norm, t_misc])
	var sorted := times.duplicate()
	sorted.sort()
	var mean := 0.0
	for t in times:
		mean += t / times.size()
	var st: Dictionary = sim.get_solver_stats()
	print("BENCHF %s:%s %s %d vertices, %s: median %.2f ms, mean %.2f, min %.2f, p90 %.2f | dispatches %s, cg its %s, asleep %s, frames skipped %s, device %s" % [spec[0], spec[1], qkey, sim.get_vertex_count(),
		"walking" if walk else "standing", sorted[sorted.size() / 2], mean, sorted[0], sorted[int(sorted.size() * 0.9)], str(st.get("gpu_step_dispatches", "-")), str(st.get("gpu_step_cg_iterations", "-")), str(st.get("sleeping", "-")), str(st.get("skipped_frames", "-")), str(st.get("gpu_step_device", "cpu"))])
	get_tree().quit(0)
