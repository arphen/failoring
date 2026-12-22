# One scene, a few frames, the same settings on the CPU and on the GPU, at one substep (a single solve): how far apart are they?
# The float noise floor of a solve is about 0.08 mm (gpu_persist_check), so a difference far above it is a difference of method.
#   godot --path godot res://tests/gpu_cpu_check.tscn     FL_SCENE (default 2), FL_FRAMES (default 3), FL_SUB (default 1), FL_NEWT
extends Node

const Check = preload("res://tests/gpu_step_check.gd")


func _ready() -> void:
	var scene := int(OS.get_environment("FL_SCENE")) if OS.has_environment("FL_SCENE") else 2
	var frames := int(OS.get_environment("FL_FRAMES")) if OS.has_environment("FL_FRAMES") else 3
	var sub := int(OS.get_environment("FL_SUB")) if OS.has_environment("FL_SUB") else 1
	var chk = Check.new()
	var body: Dictionary = chk._body() if scene == 2 or scene == 3 else {}
	var cpu: FailoringSim = chk._make(false, scene, body)
	var gpu: FailoringSim = chk._make(true, scene, body)
	var twin: FailoringSim = chk._make(false, scene, body, true)   # CPU, gravity 1e-6 stronger: the noise floor
	for s in [cpu, gpu, twin]:
		s.set_param("substeps", sub)
	for f in range(1, frames + 1):
		cpu.step(1)
		gpu.step(1)
		twin.step(1)
		var a := cpu.get_positions()
		var b := gpu.get_positions()
		var c := twin.get_positions()
		var d := 0.0
		var n := 0.0
		for i in a.size():
			d = maxf(d, a[i].distance_to(b[i]))
			n = maxf(n, a[i].distance_to(c[i]))
		print("CPUGPU frame %d: CPU vs GPU %.3f mm, CPU vs its gravity twin %.3f mm" % [f, d * 1000.0, n * 1000.0])
	get_tree().quit(0)
