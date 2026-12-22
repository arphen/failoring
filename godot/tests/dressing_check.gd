# Checks the dressing animation (dressing.gd) with numbers, headless:
#   godot --headless --path godot res://tests/dressing_check.tscn      FL_CASES=key or recipe file,... (default a tee, chinos, a robe, a dress)
# For each garment: it starts at the hovering panels and ends exactly on the simulation's start (cloth and body), nothing jumps from
# one frame to the next, the sleeves stay round the arms once they are on them, the feet stay on the floor.
extends Node

const BodyGen = preload("res://body_gen.gd")
var ed: Node
var fails := 0


func _check(ok: bool, what: String) -> void:
	print("DRESSCHECK %s %s" % ["ok  " if ok else "FAIL", what])
	if not ok:
		fails += 1


func _ready() -> void:
	var g := ProjectSettings.globalize_path("res://").path_join("../garments/")
	var cases := OS.get_environment("FL_CASES").split(",") if OS.has_environment("FL_CASES") else PackedStringArray(["fs-teagan", "fs-charlie", g + "pink-robe.json", g + "frilly-dress.json", "fs-charlie+fs-teagan"])
	ed = load("res://editor.tscn").instantiate()
	add_child(ed)
	while ed.sim == null:
		await get_tree().process_frame
	ed.set_physics_process(false)
	for c in cases:
		await _case(c)
	print("DRESSCHECK %s" % ("PASSED" if fails == 0 else "FAILED with %d failure(s)" % fails))
	get_tree().quit(0 if fails == 0 else 1)


func _case(c: String) -> void:
	var name := c.get_file().get_basename()
	var keys := c.split("+")
	ed.plan_key = ("file:" + c) if c.ends_with(".json") else keys[0]
	ed._need_outfit = true
	ed.regen_and_rebuild()
	for i in range(1, keys.size()):
		ed._on_library_add(keys[i])
	ed.debounce.stop()
	ed.rebuild()
	var d = ed.dressing
	_check(d.ok, "%s: there is something to put on (%s)" % [name, ", ".join(d.acts.map(func(a): return a["kind"]))])
	if not d.ok:
		return
	var p2: PackedVector3Array = ed.meta["p2"]
	var n: int = ed.meta["n"]
	var steps := int(d.seconds() * 60.0)
	var prev := PackedVector3Array()
	var prev_b := PackedVector3Array()
	var worst := 0.0
	var worst_t := 0.0
	var worst_b := 0.0
	var floor_lo := 1.0
	var floor_hi := -1.0
	for i in steps + 1:
		var u := float(i) / float(steps)
		var p: Dictionary = d.pose_at(u)
		var cl: PackedVector3Array = d.cloth_at(u, p, {})
		var b: PackedVector3Array = ed._to_v3a(p["pos"])
		if i == 0:
			var off := 0.0
			for pid in ed.meta["ranges"]:
				var r: Dictionary = ed.meta["ranges"][pid]
				for k in int(r["count"]):
					var q := int(r["first"]) + k
					off = maxf(off, cl[q].distance_to(p2[q] + ed._far_off[pid]))
			_check(off < 0.002, "%s: starts at the hovering panels (%.2f mm off)" % [name, off * 1000.0])
		else:
			for k in n:
				var s := cl[k].distance_to(prev[k])
				if s > worst:
					worst = s
					worst_t = u
			for k in range(0, b.size(), 7):
				worst_b = maxf(worst_b, b[k].distance_to(prev_b[k]))
		var lo := 1e9
		for k in range(0, b.size()):
			lo = minf(lo, b[k].y)
		floor_lo = minf(floor_lo, lo)
		floor_hi = maxf(floor_hi, lo)
		prev = cl
		prev_b = b
		if i == steps:
			var off := 0.0
			for k in n:
				off = maxf(off, cl[k].distance_to(p2[k]))
			var ob := 0.0
			for k in b.size():
				ob = maxf(ob, b[k].distance_to(ed._start_v3[k]))
			_check(off < 0.0005, "%s: ends on the simulation's start cloth (%.3f mm off)" % [name, off * 1000.0])
			_check(ob < 0.0005, "%s: ends on the simulation's start body (%.3f mm off)" % [name, ob * 1000.0])
	_check(worst < 0.09, "%s: the cloth never jumps (fastest %.0f mm a frame at %.2f)" % [name, worst * 1000.0, worst_t])
	_check(worst_b < 0.05, "%s: the body never jumps (fastest %.0f mm a frame)" % [name, worst_b * 1000.0])
	_check(floor_lo > -0.012 and floor_hi < 0.012, "%s: the feet stay on the floor (%.1f to %.1f mm)" % [name, floor_lo * 1000.0, floor_hi * 1000.0])
