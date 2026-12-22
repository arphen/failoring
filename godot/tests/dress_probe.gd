# How well a garment goes on and stays on, in numbers (no rendering). Runs the editor's own step functions and prints, for
# chosen frames: cloth edges that pass through the body (their middle more than 8 mm inside: a sleeve on the wrong side of
# the arm), cloth triangles that pass through each other, the largest seam gap, the kinetic energy, the solver time.
#   godot --headless --path godot res://tests/dress_probe.tscn
# Environment: PROBE_KEYS=fs-teagan,...  PROBE_PRESETS=average,...  PROBE_QUALITY=preview  PROBE_FRAMES=1,12,26,48,72
#   PROBE_JITTER=<n> (height + n * 0.1 mm: the same garment on practically the same body, does it still go on?)
#   PROBE_FABRIC=<id>  PROBE_STAND=1  PROBE_PIECES=1 (edges through the body per piece)  PROBE_OUTFIT=1 (all keys at once)
extends Node3D

const BodyGen = preload("res://body_gen.gd")
var ed: Node


func _env(k: String, d: String) -> String:
	return OS.get_environment(k) if OS.has_environment(k) else d


func _ready() -> void:
	ed = load("res://editor.tscn").instantiate()
	add_child(ed)
	ed.playing = false
	await get_tree().process_frame
	ed.set_process(false)
	ed.set_physics_process(false)
	var keys := _env("PROBE_KEYS", "fs-teagan").split(",")
	for pr in _env("PROBE_PRESETS", "average").split(","):
		if OS.has_environment("PROBE_OUTFIT"):
			_run(pr, keys)
		else:
			for k in keys:
				_run(pr, [k])
	get_tree().quit()


func _run(preset: String, keys: Array) -> void:
	ed.quality = _env("PROBE_QUALITY", "preview")
	ed.meas = (BodyGen.PRESETS[preset] as Dictionary).duplicate()
	ed.meas["height"] = float(ed.meas["height"]) + 0.0001 * float(_env("PROBE_JITTER", "0"))
	ed._set_single_garment(keys[0])
	ed.regen_and_rebuild()
	for i in range(1, keys.size()):
		ed._on_library_add(keys[i])
	if OS.has_environment("PROBE_FABRIC"):
		ed._store_active()
		for e in ed.outfit:
			e["fabric"] = OS.get_environment("PROBE_FABRIC")
		ed._activate(ed.active, false)
	ed.debounce.stop()
	if OS.has_environment("PROBE_SELF"):
		ed.self_collision = OS.get_environment("PROBE_SELF") == "1"
	ed.motion = "stand" if OS.has_environment("PROBE_STAND") else "walk"
	ed.rebuild()
	if ed.sim == null:
		print("PROBE FAIL ", keys, " did not build")
		return
	var tris: PackedInt32Array = ed.sim.get_indices()
	var seen := {}
	var edges := PackedInt32Array()
	for t in range(0, tris.size(), 3):
		for k in 3:
			var a := tris[t + k]
			var b := tris[t + (k + 1) % 3]
			var key := Vector2i(mini(a, b), maxi(a, b))
			if not seen.has(key):
				seen[key] = true
				edges.append(a)
				edges.append(b)
	var want := {}
	var last := 0
	for f in _env("PROBE_FRAMES", "1,12,26,48,72").split(","):
		want[int(f)] = true
		last = maxi(last, int(f))
	var worn := _arm_markers()
	var ms := 0.0
	var line := ""
	var move := 0.0
	var prev := PackedVector3Array()
	for f in range(1, last + 1):
		ed._collect(ed._run_step(ed._take_job()))
		var fr: Dictionary = ed.frames[-1]
		ms += float(fr["ms"])
		if want.has(f):
			var cl: PackedVector3Array = fr["cloth"]
			var mid := PackedVector3Array()
			mid.resize(edges.size() / 2)
			for e in mid.size():
				mid[e] = (cl[edges[2 * e]] + cl[edges[2 * e + 1]]) * 0.5
			var d: PackedFloat32Array = ed.sim.body_eval(mid)
			var bad := 0
			var per := {}
			for e in mid.size():
				if d[4 * e] < -0.008:
					bad += 1
					for pid in ed.meta["ranges"]:
						var r: Dictionary = ed.meta["ranges"][pid]
						if edges[2 * e] >= int(r["first"]) and edges[2 * e] < int(r["first"]) + int(r["count"]):
							per[pid] = int(per.get(pid, 0)) + 1
			line += " | f%d thru %d self %d gap %.1f KE %.4f" % [f, bad, (ed.sim.get_self_intersections() if ed.sim.has_method("get_self_intersections") else -1), float(fr["gap"]) * 1000.0, float(fr["ke"])]
			line += _worn(worn, fr)
			if OS.has_environment("PROBE_PIECES"):
				line += " " + str(per)
		if f == last - 1:
			prev = fr["cloth"]
		elif f == last:
			for i in prev.size():
				move += (fr["cloth"][i] - prev[i]).length() / prev.size()
	if OS.has_environment("PROBE_DUMP"):   # the last frame, for tools outside Godot: body and display cloth as text
		var f := FileAccess.open(OS.get_environment("PROBE_DUMP"), FileAccess.WRITE)
		var fr: Dictionary = ed.frames[-1]
		for a in [["bv", fr["body"]], ["cv", fr["cloth"]], ["dv", fr["pos"]]]:
			for v in a[1]:
				f.store_line("%s %.7f %.7f %.7f" % [a[0], v.x, v.y, v.z])
		for a in [["bt", ed._tris()], ["ct", tris], ["dt", ed.sim.get_display_indices()]]:
			for t in range(0, a[1].size(), 3):
				f.store_line("%s %d %d %d" % [a[0], a[1][t], a[1][t + 1], a[1][t + 2]])
		var bp: PackedFloat32Array = ed.sim.body_eval(fr["body"])
		for i in range(0, bp.size(), 4):
			f.store_line("be %.7f 0 0" % bp[i])
		f.close()
	print("PROBE %s %s %s: %d verts, %.0f ms/frame, last step %.2f mm%s" % [preset, "+".join(keys), ed.quality, ed.sim.get_vertex_count(), ms / last, move * 1000.0, line])


# Body vertices that mark each upper arm: a ring near the shoulder, a ring near the elbow, and the top of the shoulder.
func _arm_markers() -> Dictionary:
	var out := {}
	var body: PackedVector3Array = ed._start_v3
	for side in ["L", "R"]:
		var pts: Array = ed._start_body["arms"][side]["pts"]
		var a := Vector3(pts[0][0], pts[0][1], pts[0][2])
		var b := Vector3(pts[1][0], pts[1][1], pts[1][2])
		var ax := (b - a).normalized()
		var len := (b - a).length()
		var up := PackedInt32Array()
		var lo := PackedInt32Array()
		var top := 0
		for i in body.size():
			var s := (body[i] - a).dot(ax)
			if (body[i] - a - ax * s).length() < 0.09:
				if absf(s - 0.35 * len) < 0.012:
					up.append(i)
				elif absf(s - 0.85 * len) < 0.012:
					lo.append(i)
			if Vector2(body[i].x - a.x, body[i].z - a.z).length() < 0.03 and (body[top].y < body[i].y or top == 0):
				top = i
		out[side] = {"up": up, "lo": lo, "top": top}
	return out


# Is it worn as meant? For each arm: how much of the way round the upper arm there is sleeve (12/12 = the arm is in it), and
# the distance from the top of the shoulder to the nearest cloth (more than about 5 cm: it slipped off).
func _worn(marks: Dictionary, fr: Dictionary) -> String:
	var body: PackedVector3Array = fr["body"]
	var cl: PackedVector3Array = fr["cloth"]
	var out := ""
	for side in ["L", "R"]:
		var m: Dictionary = marks[side]
		var c := [Vector3.ZERO, Vector3.ZERO]
		for k in 2:
			var ids: PackedInt32Array = m["up"] if k == 0 else m["lo"]
			for i in ids:
				c[k] += body[i] / float(ids.size())
		var ax: Vector3 = (c[1] - c[0]).normalized()
		var u := ax.cross(Vector3(0, 0, 1)).normalized()
		var v := ax.cross(u)
		var bins := {}
		var near := 9.0
		for pid in ed.meta["ranges"]:
			var r: Dictionary = ed.meta["ranges"][pid]
			for i in range(int(r["first"]), int(r["first"]) + int(r["count"])):
				near = minf(near, cl[i].distance_to(body[int(m["top"])]))
				if not String(pid).to_lower().contains("sleeve"):
					continue
				var d: Vector3 = cl[i] - c[0]
				var s: float = d.dot(ax)
				d -= ax * s
				if s > -0.05 and s < 0.22 and d.length() < 0.11:
					bins[int(floor((atan2(d.dot(v), d.dot(u)) + PI) / TAU * 11.999))] = true
		out += " %s %d/12 %.0fmm" % [side, bins.size(), near * 1000.0]
	return out
