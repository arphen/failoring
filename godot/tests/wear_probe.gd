# Wear probe: what the user sees when a garment goes on. The editor is started with one garment, Play runs the whole
# timeline (cut, place, sew, drape) and the cloth keeps simulating afterwards; the 3D view is saved along the way and the
# cloth is measured against the body (where each piece hangs, how much skin is in front of the cloth).
#   godot --path godot res://tests/wear_probe.tscn      (needs a window; FL_FORCEDRAW=1 when the window is hidden)
# Environment: FL_CASE=library key or recipe file (default fs-teagan), FL_BODY=preset (default average), FL_Q=the editor's
# simulation quality (default preview), FL_MOTION=stand|walk (default walk), FL_AFTER=seconds to keep watching after the
# timeline (default 8), FL_OUT=dir for the pictures, FL_RENDER=scenario id: then Render that activity (FL_RENDER_SIM=index
# of the cloth quality, default 4 = ultra) and save movie frames.
extends Node

const BodyGen = preload("res://body_gen.gd")

var ed: Node
var out := ""


func _wait(sec: float) -> void:
	await get_tree().create_timer(sec).timeout


func _ready() -> void:
	get_tree().create_timer(1500.0).timeout.connect(func() -> void:
		print("WEAR timed out")
		get_tree().quit(1))
	var garment := OS.get_environment("FL_CASE") if OS.has_environment("FL_CASE") else "fs-teagan"
	var body := OS.get_environment("FL_BODY") if OS.has_environment("FL_BODY") else "average"
	var qkey := OS.get_environment("FL_Q") if OS.has_environment("FL_Q") else "preview"
	var after := float(OS.get_environment("FL_AFTER")) if OS.has_environment("FL_AFTER") else 8.0
	out = OS.get_environment("FL_OUT")
	if out != "":
		DirAccess.make_dir_recursive_absolute(out)
	if garment.ends_with(".json"):
		OS.set_environment("FL_GARMENT", garment)
	ed = load("res://editor.tscn").instantiate()
	add_child(ed)
	while ed.sim == null or ed.body_stand == null:
		await get_tree().process_frame
	if not garment.ends_with(".json"):
		ed.plan_key = garment
	ed.quality = qkey
	if OS.has_environment("FL_MOTION"):
		ed.motion = OS.get_environment("FL_MOTION")
	ed.meas = (BodyGen.PRESETS[body] as Dictionary).duplicate()
	ed._need_outfit = true
	ed.regen_and_rebuild()
	await _wait(1.0)
	while ed.debounce.time_left > 0.0 or ed.sim == null:
		await get_tree().process_frame
	ed.layout.maximize()
	print("WEAR %s on %s at %s, %d vertices, motion %s, target %d frames" % [garment, body, qkey, ed.sim.get_vertex_count(), ed.motion, ed.target])
	ed.tl_t = 0.0
	ed._on_play()
	var marks := [0.6, 1.2, 1.8, 2.1, 2.4, 2.7, 2.95, 3.1, 3.25, 3.4, 3.55, 3.7, 3.85, 3.99]
	var mi := 0
	var t0 := Time.get_ticks_msec()
	while (ed.playing or ed.frames.size() < ed.target) and Time.get_ticks_msec() - t0 < 400000:
		await get_tree().process_frame
		if mi < marks.size() and ed.tl_t >= marks[mi]:
			await _shot("t%.2f" % marks[mi])
			mi += 1
	await _shot("end")
	if OS.has_environment("FL_TRACE"):   # the first frames of the drape, one line each: is the sewing calm?
		for i in mini(int(OS.get_environment("FL_TRACE")), ed.frames.size()):
			var fr: Dictionary = ed.frames[i]
			var lo := 1e9
			var hi := -1e9
			for p in (fr["cloth"] as PackedVector3Array):
				lo = minf(lo, p.y)
				hi = maxf(hi, p.y)
			print("WEAR frame %3d  ke %-12s seam gap %6.1f mm  y %.3f..%.3f  clearance %.1f mm" % [i + 1, String.num_scientific(float(fr["ke"])), float(fr["gap"]) * 1000.0, lo, hi, float(fr["clear"]) * 1000.0])
	var t1 := Time.get_ticks_msec()
	var k := 0
	while (Time.get_ticks_msec() - t1) / 1000.0 < after:
		await _wait(after / 4.0)
		k += 1
		await _shot("after%d" % k)
	if OS.has_environment("FL_RENDER"):
		await _render(OS.get_environment("FL_RENDER"))
	get_tree().quit(0)


func _shot(tag: String) -> void:
	RenderingServer.force_draw(false)
	await get_tree().process_frame
	var line := "WEAR %-8s tl %.2f frames %d/%d %s" % [tag, ed.tl_t, ed.frames.size(), ed.target, "playing" if ed.playing else "stopped"]
	if not ed.frames.is_empty() and ed.tl_t >= 3.0:
		var i: int = ed._frame_idx()
		var fr: Dictionary = ed.frames[maxi(i, 0)]
		var cloth: PackedVector3Array = fr["cloth"]
		var lo := 1e9
		var hi := -1e9
		for p in cloth:
			lo = minf(lo, p.y)
			hi = maxf(hi, p.y)
		line += "  shown frame %d: y %.3f..%.3f, clearance %.1f mm, seam gap %.1f mm, ke %s" % [i, lo, hi, float(fr["clear"]) * 1000.0, float(fr["gap"]) * 1000.0, String.num_scientific(float(fr["ke"]))]
		var st: Dictionary = ed._solver_stats
		line += "  %s" % ("asleep" if bool(st.get("sleeping", false)) else "awake")
		if String(st.get("gpu_step_cpu_reason", "")) != "":
			line += "  CPU: " + String(st["gpu_step_cpu_reason"])
	if ed.health_text != "":
		line += "  HEALTH: " + ed.health_text.replace("\n", " | ")
	print(line)
	if out != "":
		var img: Image = ed.sub_view.get_texture().get_image()
		if img != null and not img.is_empty():
			img.save_png(out.path_join("%s.png" % tag))


func _render(scen: String) -> void:
	var rm = ed.render_mode
	for i in rm._scenarios.size():
		if String(rm._scenarios[i]["id"]) == scen:
			rm._act_opt.select(i)
	rm._sim_opt.select(int(OS.get_environment("FL_RENDER_SIM")) if OS.has_environment("FL_RENDER_SIM") else 4)
	rm._out_opt.select(0)
	rm.start()
	var t0 := Time.get_ticks_msec()
	var last := ""
	while rm.state != rm.S.PLAY and Time.get_ticks_msec() - t0 < 900000:
		await _wait(1.0)
		var s := "%s %s" % [rm.S.keys()[rm.state], rm._msg.text]
		if s.left(24) != last.left(24):
			print("WEAR render: " + s)
			last = s
		if rm.state == rm.S.SIM and not rm._cancel_btn.visible and not bool(ed._showcase.api_status()["busy"]):
			break
	print("WEAR render ended in state %s after %.0f s" % [rm.S.keys()[rm.state], (Time.get_ticks_msec() - t0) / 1000.0])
	if rm.state == rm.S.PLAY and out != "":
		var frames: Array = rm._movie["frames"]
		for f in [0, frames.size() / 6, frames.size() / 3, frames.size() / 2, 2 * frames.size() / 3, frames.size() - 1]:
			var fa := FileAccess.open(out.path_join("movie_%03d.jpg" % f), FileAccess.WRITE)
			fa.store_buffer(frames[f])
			fa.close()
		print("WEAR movie frames saved (%d frames)" % frames.size())
