# The persistent and fused GPU kernels (CG in one workgroup, line search and strain passes in one workgroup each, the pre /
# vertexInit / post fusions) against the plain multi-dispatch ones, on the same start: A runs with them (set_param gpu_persistent
# 63), B without (0). A solve that stops at the iteration cap is a chaotic map of the rounding (float summation order), and a drape
# amplifies whatever differs, so the kernels are compared where they must agree: ONE substep per frame (no settle factor) with a
# converged CG (tolerance 1e-7, up to 1000 iterations), frame by frame. The first frame has to agree within 0.2 mm (the noise floor
# of a converged solve: 0.04-0.08 mm); later frames are printed, they grow with the chaos of the drape.
#   godot --path godot res://tests/gpu_persist_check.tscn      FL_SCENE (default 2), FL_FRAMES (default 5), FL_BITS / FL_BBITS
extends Node

const Check = preload("res://tests/gpu_step_check.gd")


func _ready() -> void:
	var scene := int(OS.get_environment("FL_SCENE")) if OS.has_environment("FL_SCENE") else 2
	var frames := int(OS.get_environment("FL_FRAMES")) if OS.has_environment("FL_FRAMES") else 5
	var chk = Check.new()
	var body: Dictionary = chk._body() if scene == 2 or scene == 3 else {}
	var a: FailoringSim = chk._make(true, scene, body)
	var b: FailoringSim = chk._make(true, scene, body)
	for s in [a, b]:
		s.set_param("substeps", 1)
		s.set_param("settle_substeps", 1)
		s.set_param("cg_tolerance", 1e-7)
		s.set_param("cg_max_iterations", 1000)
	a.set_param("gpu_persistent", int(OS.get_environment("FL_BITS")) if OS.has_environment("FL_BITS") else 63)
	b.set_param("gpu_persistent", int(OS.get_environment("FL_BBITS")) if OS.has_environment("FL_BBITS") else 0)
	var fails := 0
	for f in range(1, frames + 1):
		a.step(1)
		b.step(1)
		var pa := a.get_positions()
		var pb := b.get_positions()
		var ab := 0.0
		for i in pa.size():
			ab = maxf(ab, pa[i].distance_to(pb[i]))
		print("PERSIST frame %d: kernels vs plain %.3f mm; dispatches %d vs %d" % [f, ab * 1000.0, int(a.get_solver_stats().get("gpu_step_dispatches", 0)), int(b.get_solver_stats().get("gpu_step_dispatches", 0))])
		if f == 1 and ab > 2e-4:
			fails += 1
	print("PERSIST %s (first frame within 0.2 mm)" % ["PASSED" if fails == 0 else "FAILED"])
	get_tree().quit(1 if fails > 0 else 0)
