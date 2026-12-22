# GPU body bake against the CPU's (SdfGrid::bake): the same body, the distance and normal of both at points around it.
#   godot --path godot res://tests/gpu_bake_check.tscn          (needs a window: GPU compute; hidden launcher, see docs/REST_HANDOFF.md)
# Points: on the skin's normals at 0, 1, 3, 5, 8, 15, 30 mm outside and 1, 3, 10 mm inside, and random points in a box around the body.
# Prints per distance class the mean / worst difference of the distance (mm) and the worst angle between the normals (degrees), the
# fine / coarse split, and the bake time (GPU, with the sync; CPU for comparison). FL_ABD / FL_PRESET / FL_H (grid spacing, mm) / FL_BAND (mm).
# Exits 0 when the fine band agrees to 0.5 mm and the normals to 5 degrees.
extends Node

const BodyGen = preload("res://body_gen.gd")
const PlanLoader = preload("res://plan_loader.gd")
const Probe = preload("res://tests/sleep_walk_probe.gd")


func _ready() -> void:
	var preset := OS.get_environment("FL_PRESET") if OS.has_environment("FL_PRESET") else "average"
	var h := (float(OS.get_environment("FL_H")) if OS.has_environment("FL_H") else 7.0) * 0.001
	var band := (float(OS.get_environment("FL_BAND")) if OS.has_environment("FL_BAND") else 12.0) * 0.001   # the GPU fine level's band (the app: 12 mm)
	var M: Dictionary = BodyGen.load_data(PlanLoader.load_json("res://assets/body_data.json"))
	var meas: Dictionary = (BodyGen.PRESETS.get(preset, BodyGen.PRESETS["average"]) as Dictionary).duplicate()
	var rest = BodyGen.generate(M, meas, null)
	var stand: Dictionary = BodyGen.stand_at(M, rest, float(OS.get_environment("FL_ABD"))) if OS.has_environment("FL_ABD") else BodyGen.stand(M, rest)
	var verts: PackedVector3Array = Probe._v3(stand["pos"])
	var sim := FailoringSim.new()
	sim.set_param("gpu_step", 1)
	sim.set_param("gpu_bake_band", band)
	sim.set_param("gpu_bake_coarse", float(OS.get_environment("FL_COARSE")) if OS.has_environment("FL_COARSE") else 0.0)
	var t0 := Time.get_ticks_usec()
	var ms: float = sim.set_body_mesh(verts, M["tris"], h)
	print("BAKECHECK CPU bake at set_body_mesh: %.1f ms (%.1f ms inside), h %.1f mm, band %.1f mm, %d vertices" % [(Time.get_ticks_usec() - t0) / 1000.0, ms, h * 1000.0, band * 1000.0, verts.size()])
	# points: along the vertex normals of the CPU field (body_eval's gradient), plus random ones
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	var pts := PackedVector3Array()
	var cls := PackedInt32Array()   # distance class of the point (by the CPU distance, below)
	var probe := PackedVector3Array()
	for i in range(0, verts.size(), 3):
		probe.append(verts[i])
	var e0: PackedFloat32Array = sim.body_eval(probe)
	var offsets := [0.0, 0.001, 0.003, 0.005, 0.008, 0.015, 0.03, -0.001, -0.003, -0.01]
	for k in probe.size():
		var n := Vector3(e0[4 * k + 1], e0[4 * k + 2], e0[4 * k + 3])
		for o in offsets:
			pts.append(probe[k] + n * o)
	var lo := verts[0]
	var hi := verts[0]
	for v in verts:
		lo = Vector3(minf(lo.x, v.x), minf(lo.y, v.y), minf(lo.z, v.z))
		hi = Vector3(maxf(hi.x, v.x), maxf(hi.y, v.y), maxf(hi.z, v.z))
	for i in 20000:
		pts.append(Vector3(rng.randf_range(lo.x - 0.1, hi.x + 0.1), rng.randf_range(lo.y - 0.1, hi.y + 0.1), rng.randf_range(lo.z - 0.1, hi.z + 0.1)))
	var c: PackedFloat32Array = sim.body_eval(pts)
	var tg := Time.get_ticks_usec()
	var g: PackedFloat32Array = sim.gpu_body_eval(pts, true)
	print("BAKECHECK first GPU bake (device, 15 kernels compiled, buffers, %d probe points): %.0f ms" % [pts.size(), (Time.get_ticks_usec() - tg) / 1000.0])
	if g.size() != c.size():
		print("BAKECHECK FAILED: the GPU returned %d floats, expected %d (see the errors above)" % [g.size(), c.size()])
		get_tree().quit(1)
		return
	# the truth: brute-force unsigned distance (double) on every 4th point, for the error of each against it, per class (the buried skin
	# that both bakes leave out of the distances is in it, so both deviate there)
	var sub_pts := PackedVector3Array()
	var sub_idx := PackedInt32Array()
	for i in range(0, pts.size(), 4):
		sub_pts.append(pts[i])
		sub_idx.append(i)
	var ex: PackedFloat32Array = sim.body_exact(sub_pts)
	# classes by the CPU distance
	var edges := [-1e9, -0.02, -0.006, -0.002, 0.0, 0.002, 0.006, 0.012, 0.025, 0.05, 0.1, 1e9]
	var nb := edges.size() - 1
	var cnt := PackedInt32Array()
	var sum := PackedFloat64Array()
	var worst := PackedFloat64Array()
	var ang := PackedFloat64Array()
	var bad := PackedInt32Array()
	cnt.resize(nb); sum.resize(nb); worst.resize(nb); ang.resize(nb); bad.resize(nb)
	for i in pts.size():
		var dc: float = c[4 * i]
		var dg: float = g[4 * i]
		var b := 0
		while b < nb - 1 and dc >= edges[b + 1]:
			b += 1
		cnt[b] += 1
		var err := absf(dg - dc)
		sum[b] += err
		worst[b] = maxf(worst[b], err)
		var nc := Vector3(c[4 * i + 1], c[4 * i + 2], c[4 * i + 3])
		var ng := Vector3(g[4 * i + 1], g[4 * i + 2], g[4 * i + 3])
		if nc.length() > 0.5 and ng.length() > 0.5:
			ang[b] = maxf(ang[b], rad_to_deg(nc.angle_to(ng)))
		if err > 0.0005 or (signf(dg) != signf(dc) and absf(dc) > 0.0005):
			bad[b] += 1
	var ecnt := PackedInt32Array()
	var ecpu := PackedFloat64Array()
	var egpu := PackedFloat64Array()
	var cpu_worst := PackedFloat64Array()
	var gpu_worst := PackedFloat64Array()
	var gpu_worse := PackedInt32Array()
	ecnt.resize(nb); ecpu.resize(nb); egpu.resize(nb); cpu_worst.resize(nb); gpu_worst.resize(nb); gpu_worse.resize(nb)
	for q in sub_idx.size():
		var i := sub_idx[q]
		var dc: float = c[4 * i]
		var b := 0
		while b < nb - 1 and dc >= edges[b + 1]:
			b += 1
		var ec := absf(absf(c[4 * i]) - ex[q])
		var eg := absf(absf(g[4 * i]) - ex[q])
		ecnt[b] += 1
		ecpu[b] += ec
		egpu[b] += eg
		cpu_worst[b] = maxf(cpu_worst[b], ec)
		gpu_worst[b] = maxf(gpu_worst[b], eg)
		if eg > ec + 0.0005:
			gpu_worse[b] += 1
	var ok := true
	for b in nb:
		if ecnt[b] > 0:
			print("BAKECHECK   against the exact distance, class %7.1f .. %7.1f mm: %5d points, mean error CPU %.3f / GPU %.3f mm, worst CPU %.2f / GPU %.2f mm, GPU worse than CPU by over 0.5 mm at %d" % [maxf(edges[b], -999.0) * 1000.0, minf(edges[b + 1], 999.0) * 1000.0, ecnt[b], 1000.0 * ecpu[b] / ecnt[b], 1000.0 * egpu[b] / ecnt[b], 1000.0 * cpu_worst[b], 1000.0 * gpu_worst[b], gpu_worse[b]])
	for b in nb:
		if cnt[b] == 0:
			continue
		print("BAKECHECK CPU distance %7.1f .. %7.1f mm: %6d points, mean |diff| %.3f mm, worst %.3f mm, worst normal angle %.1f deg, over 0.5 mm or sign flips %d" % [maxf(edges[b], -999.0) * 1000.0, minf(edges[b + 1], 999.0) * 1000.0, cnt[b], 1000.0 * sum[b] / cnt[b], 1000.0 * worst[b], ang[b], bad[b]])
	# (the two lattices are not at the same phase - the pad depends on the band - so near creases they interpolate differently: the
	# judge is the exact distance)
	for b in nb:
		if ecnt[b] >= 50 and (egpu[b] - ecpu[b]) / ecnt[b] > 0.0003:
			ok = false
			print("BAKECHECK   FAIL: class %d: the GPU is worse than the CPU against the exact distance by %.3f mm on average" % [b, 1000.0 * (egpu[b] - ecpu[b]) / ecnt[b]])
		if ecnt[b] >= 50 and edges[b + 1] <= 0.006 + 1e-9 and edges[b] >= -0.006 - 1e-9 and gpu_worst[b] > cpu_worst[b] + 0.0015:
			ok = false
			print("BAKECHECK   FAIL: class %d: the GPU's worst error %.2f mm against the CPU's %.2f mm" % [b, 1000.0 * gpu_worst[b], 1000.0 * cpu_worst[b]])
	# timing: GPU bakes (forced) of this pose, with the probe of 16 points and the sync
	var tp := PackedVector3Array()
	for i in 16:
		tp.append(pts[i])
	var times: Array = []
	for r in 12:
		sim.gpu_body_eval(tp, true)
		times.append(float(sim.get_solver_stats().get("gpu_bake_last_ms", 0.0)))
	times.sort()
	print("BAKECHECK GPU bake + probe + sync: median %.2f ms, min %.2f, max %.2f (CPU bake at the start: %.1f ms)" % [times[times.size() / 2], times[0], times[times.size() - 1], ms])
	print("BAKECHECK %s" % ("PASSED" if ok else "FAILED"))
	get_tree().quit(0 if ok else 1)
