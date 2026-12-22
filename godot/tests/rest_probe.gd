# Rest probe (docs/RESEARCH_RESULTS_SOLVER.md, failure 1): one scene of gpu_step_check on the GPU only, stepped for a long
# time, printing the motion of every 30-frame window: mean vertex motion per frame, the largest excursion of a vertex from
# its window mean, the kinetic energy and the lowest point. A cloth at rest prints zeros; a settling drop prints a
# decaying series; a swing or a creep prints a plateau.
#   godot --path godot res://tests/rest_probe.tscn
# Environment: FL_SCENE (default 3, the tiered skirt), FL_WINDOWS (default 20), plus every setting of gpu_step_check
# (FL_REST=1 FL_SELFMU= FL_DRAG= for the rest settings; FL_CVF=0 FL_SELFMU=0 for the old plan_loader behaviour; FL_EDGE,
# FL_NOSELF, FL_NOFRIC, FL_NOSTRAIN, FL_CG, FL_STRAIN, FL_DAMP). FL_CPU=1 steps on the CPU instead.
extends Node

const Check = preload("res://tests/gpu_step_check.gd")


func _ready() -> void:
	var scene := int(OS.get_environment("FL_SCENE")) if OS.has_environment("FL_SCENE") else 3
	var windows := int(OS.get_environment("FL_WINDOWS")) if OS.has_environment("FL_WINDOWS") else 20
	var chk = Check.new()
	var body: Dictionary = chk._body() if scene == 2 or scene == 3 else {}
	var sim: FailoringSim = chk._make(not OS.has_environment("FL_CPU"), scene, body)
	if OS.get_environment("FL_POLICY") == "newton":   # the exact solver on the CPU instead of the fast policy: Preview settings
		sim.set_param("gpu_step", 0)
		sim.set_param("substeps", 2)
		sim.set_param("newton_iterations", 8)
		sim.set_param("linear_solver", 0)
		sim.set_param("cg_block_jacobi", 0)
		sim.set_param("cg_max_iterations", 2000)
		sim.set_param("strain_limit", 0.0)
	print("REST scene %d, %d vertices" % [scene, sim.get_vertex_count()])
	# the vertices that start highest (the waist) and lowest (the hem): where do they go?
	var p0 := sim.get_positions()
	var order := range(p0.size())
	order.sort_custom(func(a: int, b: int) -> bool: return p0[a].y > p0[b].y)
	var top: Array = order.slice(0, maxi(5, p0.size() / 20))
	var bot: Array = order.slice(-maxi(5, p0.size() / 20))
	var t0 := Time.get_ticks_msec()
	for w in windows:
		var r: Array = chk._rest(sim)
		var lo := 1e9
		for p in sim.get_positions():
			lo = minf(lo, p.y)
		var pc := sim.get_positions()
		var ty := 0.0
		var by := 0.0
		for i in top:
			ty += pc[i].y / top.size()
		for i in bot:
			by += pc[i].y / bot.size()
		print("REST   waist ring y %.4f m, hem ring y %.4f m" % [ty, by])
		print("REST frames %4d-%4d: %.3f mm/frame, excursion %6.2f mm, KE %s J, lowest %.3f m%s" % [30 * w, 30 * w + 30, r[0], r[1], String.num_scientific(sim.get_kinetic_energy()), lo, "  asleep" if sim.get_solver_stats().get("sleeping", false) else ""])
	_where(sim)
	var st: Dictionary = sim.get_solver_stats()
	print("REST done: %.0f ms/frame, GPU frames %d" % [float(Time.get_ticks_msec() - t0) / (30 * windows), int(st.get("gpu_step_frames", 0))])
	var keys := st.keys()
	keys.sort()
	var line := "REST stats:"
	for k in keys:
		if String(k).begins_with("gpu_step"):
			line += " %s=%s" % [String(k).substr(9), str(st[k])]
	print(line)
	get_tree().quit(0)


# Where the kinetic energy sits: per 10 cm height band, the vertex count, the share of the kinetic energy and the mean speed
# (needs the solver's velocities: FailoringSim.get_velocities).
func _where(sim: FailoringSim) -> void:
	if not sim.has_method("get_velocities"):
		return
	var pos := sim.get_positions()
	var vel: PackedVector3Array = sim.get_velocities()
	var bands := {}
	var total := 0.0
	for i in pos.size():
		var b := int(floor(pos[i].y / 0.1))
		var e := vel[i].length_squared()
		total += e
		if not bands.has(b):
			bands[b] = [0, 0.0, 0.0]
		bands[b][0] += 1
		bands[b][1] += e
		bands[b][2] += vel[i].length()
	var keys := bands.keys()
	keys.sort()
	for b in keys:
		var d: Array = bands[b]
		print("REST band y %.1f-%.1f m: %4d vertices, %5.1f %% of the KE, mean speed %.1f mm/s" % [b * 0.1, b * 0.1 + 0.1, d[0], 100.0 * d[1] / maxf(total, 1e-30), 1000.0 * d[2] / d[0]])
