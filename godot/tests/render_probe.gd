# Render probe: does a garment stay on the body through a Render (render_mode.gd -> ShowcasePrerender.work)? The editor
# is started with one garment, and the showcase simulation of a scenario is run on the main thread for one or more
# solver variants, printing per piece where it hangs as the body moves, how much cloth is inside the body and whether the
# cloth sleeps. Needs a window for the GPU solver (FL_CPU=1 for the CPU).
#   godot --path godot res://tests/render_probe.tscn
# Environment: FL_CASE=library key or recipe file (default fs-teagan), FL_BODY=preset (default average), FL_Q=sim quality of
# the render (default ultra), FL_SCEN=scenario id (default runway), FL_EVERY=frames between printed lines (default 15),
# FL_VARIANTS="name:K=V,K=V;name2:..." (plan_loader.gd's FL_ switches, set for that run only; default "base:"),
# FL_MAXSTEPS=steps of the scenario to run (default all), FL_OUT=dir: the 3D view with the cloth at a few frames (png).
extends Node

const BodyGen = preload("res://body_gen.gd")

var ed: Node
var _rows := []
var _top0 := {}
var _every := 15
var _name := ""
var _out := ""
var _summary := {}
var _snaps := []
var _snap_settle := [2, 5, 10, 15, 20, 30, 45, 60]


func _ready() -> void:
	get_tree().create_timer(1500.0).timeout.connect(func() -> void:
		print("RPROBE timed out")
		get_tree().quit(1))
	var garment := OS.get_environment("FL_CASE") if OS.has_environment("FL_CASE") else "fs-teagan"
	var body := OS.get_environment("FL_BODY") if OS.has_environment("FL_BODY") else "average"
	var qkey := OS.get_environment("FL_Q") if OS.has_environment("FL_Q") else "ultra"
	var scen := OS.get_environment("FL_SCEN") if OS.has_environment("FL_SCEN") else "runway"
	_every = int(OS.get_environment("FL_EVERY")) if OS.has_environment("FL_EVERY") else 15
	_out = OS.get_environment("FL_OUT")
	if garment.ends_with(".json"):
		OS.set_environment("FL_GARMENT", garment)
	ed = load("res://editor.tscn").instantiate()
	add_child(ed)
	while ed.sim == null or ed.body_stand == null:
		await get_tree().process_frame
	ed.keep_simulating = false
	if not garment.ends_with(".json"):
		ed.plan_key = garment
	ed.meas = (BodyGen.PRESETS[body] as Dictionary).duplicate()
	ed._need_outfit = true
	ed.regen_and_rebuild()
	await get_tree().create_timer(1.0).timeout
	while ed.debounce.time_left > 0.0 or ed.sim == null:
		await get_tree().process_frame
	var lib: Dictionary = ShowcaseScenarios.load_library()
	var sc: Dictionary = lib["by_id"][scen]
	var variants := (OS.get_environment("FL_VARIANTS") if OS.has_environment("FL_VARIANTS") else "base:").split(";")
	for v in variants:
		var nm := String(v).get_slice(":", 0)
		var sets := String(v).substr(nm.length() + 1)
		var keys := []
		for kv in sets.split(",", false):
			var k := String(kv).get_slice("=", 0)
			OS.set_environment(k, String(kv).substr(k.length() + 1))
			keys.append(k)
		await _run(nm, sc, qkey)
		for k in keys:
			OS.unset_environment(k)
	print("RPROBE summary (%s, %s, %s, %s):" % [garment, body, qkey, scen])
	for nm in _summary:
		print("RPROBE   %-18s %s" % [nm, _summary[nm]])
	get_tree().quit(0)


func _run(nm: String, sc: Dictionary, qkey: String) -> void:
	_name = nm
	_top0 = {}
	_rows = []
	var inputs: Dictionary = ed.showcase_inputs(qkey)
	var job := {"inputs": inputs, "scenario": sc, "on_frame": _on_frame}
	if OS.has_environment("FL_MAXSTEPS"):
		job["max_steps"] = int(OS.get_environment("FL_MAXSTEPS"))
	var t0 := Time.get_ticks_msec()
	var pre := ShowcasePrerender.new()
	var res: Dictionary = pre.work(job)
	var sec := (Time.get_ticks_msec() - t0) / 1000.0
	if res.is_empty():
		print("RPROBE %s: the render failed: %s" % [nm, pre.poll()["error"]])
		return
	# how far the garment's top came down from where the settle left it, at the end and at the worst frame
	var worst := 0.0
	var last := 0.0
	var inside := 0
	for r in _rows:
		if String(r["stage"]) == "run":
			worst = minf(worst, float(r["drop"]))
			last = float(r["drop"])
			inside = maxi(inside, int(r["inside"]))
	_summary[nm] = "top drop end %+.1f cm, worst %+.1f cm, most vertices inside the body %d, %.0f s" % [last * 100.0, worst * 100.0, inside, sec]
	await get_tree().process_frame
	await _draw_snaps()


# Pictures of the stored moments: the body and the cloth from the front and from the side, in a viewport of their own.
func _draw_snaps() -> void:
	if _snaps.is_empty():
		return
	DirAccess.make_dir_recursive_absolute(_out)
	var vp := SubViewport.new()
	vp.size = Vector2i(500, 800)
	vp.own_world_3d = true
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	add_child(vp)
	var env := WorldEnvironment.new()
	env.environment = Environment.new()
	env.environment.background_mode = Environment.BG_COLOR
	env.environment.background_color = Color(0.85, 0.85, 0.88)
	env.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.environment.ambient_light_color = Color(0.6, 0.6, 0.6)
	vp.add_child(env)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-35, 30, 0)
	vp.add_child(sun)
	var cam := Camera3D.new()
	cam.projection = Camera3D.PROJECTION_ORTHOGONAL
	cam.size = 1.9
	vp.add_child(cam)
	var body_mi := MeshInstance3D.new()
	var cloth_mi := MeshInstance3D.new()
	var bm := StandardMaterial3D.new()
	bm.albedo_color = Color(0.85, 0.62, 0.5)
	var cm := StandardMaterial3D.new()
	cm.albedo_color = Color(0.25, 0.45, 0.8)
	cm.cull_mode = BaseMaterial3D.CULL_DISABLED
	body_mi.material_override = bm
	cloth_mi.material_override = cm
	vp.add_child(body_mi)
	vp.add_child(cloth_mi)
	var tris: PackedInt32Array = ed._tris()
	for sn in _snaps:
		var body: PackedVector3Array = sn["body"]
		var c := Vector3.ZERO
		for i in range(0, body.size(), 32):
			c += body[i]
		c /= float((body.size() + 31) / 32)
		body_mi.mesh = _mesh(body, tris)
		cloth_mi.mesh = _mesh(sn["cloth"], sn["idx"])
		var sheet := Image.create(1000, 800, false, Image.FORMAT_RGB8)
		for view in 2:
			var dir := Vector3(0, 0, 1) if view == 0 else Vector3(1, 0, 0)
			cam.position = Vector3(c.x, 0.95, c.z) + dir * 3.0
			cam.look_at(Vector3(c.x, 0.95, c.z), Vector3.UP)
			RenderingServer.force_draw(false)
			await get_tree().process_frame
			RenderingServer.force_draw(false)
			var img := vp.get_texture().get_image()
			img.convert(Image.FORMAT_RGB8)
			sheet.blit_rect(img, Rect2i(0, 0, 500, 800), Vector2i(500 * view, 0))
		sheet.save_png(_out.path_join(String(sn["tag"]) + ".png"))
	_snaps = []
	vp.queue_free()


static func _mesh(pos: PackedVector3Array, idx: PackedInt32Array) -> ArrayMesh:
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	for p in pos:
		st.add_vertex(p)
	for i in idx:
		st.add_index(i)
	st.generate_normals()
	return st.commit()


# After every solver step of the render: the cloth against the body it is on.
func _on_frame(sim: FailoringSim, built: Dictionary, stage: String, k: int, body: PackedVector3Array) -> void:
	# experiment: FL_X_RELAX=n: the first n frames with air damping so high that no momentum builds up (a quasi-static start)
	if OS.has_environment("FL_X_RELAX"):
		if stage == "built":
			sim.set_param("damping_scale", 5000.0)
		elif stage == "settle" and k == int(OS.get_environment("FL_X_RELAX")):
			sim.set_param("damping_scale", 1.0)
	if stage == "built":
		return
	var cloth := sim.get_positions()
	var by := -1e9
	var bc := Vector3.ZERO
	for i in range(0, body.size(), 16):
		by = maxf(by, body[i].y)
		bc += body[i]
	bc /= float((body.size() + 15) / 16)
	var lo := 1e9
	var hi := -1e9
	var cc := Vector3.ZERO
	for p in cloth:
		lo = minf(lo, p.y)
		hi = maxf(hi, p.y)
		cc += p
	cc /= float(maxi(cloth.size(), 1))
	# the top of the garment against the top of the head (the body bobs while it walks)
	var top := hi - by
	if stage == "settle":
		_top0["v"] = top
	var drop := top - float(_top0.get("v", top))
	var show := (stage == "settle" and (k % (_every * 2) == 0)) or (stage == "run" and k % _every == 0)
	var row := {"stage": stage, "k": k, "drop": drop, "inside": 0}
	if show:
		var d := sim.body_eval(cloth)
		var inside := 0
		var deep := 0.0
		for i in cloth.size():
			var phi := d[4 * i]
			if phi < -0.003:
				inside += 1
			deep = minf(deep, phi)
		row["inside"] = inside
		var st: Dictionary = sim.get_solver_stats()
		print("RPROBE %-12s %-6s %3d  y %.3f..%.3f  top vs head %+.3f (drop %+.1f cm)  cloth-body centre z %+.3f  inside %d (deepest %.1f mm)  ke %s  %s%s" % [
			_name, stage, k, lo, hi, top, drop * 100.0, cc.z - bc.z, inside, deep * 1000.0, String.num_scientific(sim.get_kinetic_energy()),
			"asleep" if bool(st.get("sleeping", false)) else "awake", "" if String(st.get("gpu_step_cpu_reason", "")) == "" else "  CPU: " + String(st.get("gpu_step_cpu_reason", ""))])
		if show and stage == "run" and k % (_every * 4) == 0:
			_pieces(built, cloth)
	_rows.append(row)
	if _out != "" and ((stage == "settle" and k in _snap_settle) or (stage == "run" and k % 45 == 0)):
		_snaps.append({"tag": "%s_%s_%03d" % [_name, stage, k], "cloth": sim.get_display_positions(0.0008), "idx": sim.get_display_indices(), "body": body})


func _pieces(built: Dictionary, cloth: PackedVector3Array) -> void:
	var parts := PackedStringArray()
	for pid in built["order"]:
		var r: Dictionary = built["ranges"][pid]
		var lo := 1e9
		var hi := -1e9
		for i in range(int(r["first"]), int(r["first"]) + int(r["count"])):
			lo = minf(lo, cloth[i].y)
			hi = maxf(hi, cloth[i].y)
		parts.append("%s %.2f..%.2f" % [RegEx.create_from_string("^g[0-9]+_").sub(String(pid), ""), lo, hi])
	print("RPROBE   pieces: " + ", ".join(parts))
