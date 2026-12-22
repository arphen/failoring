# Pictures of the mannequin putting a garment on (dressing.gd): one per timeline position.
#   godot --path godot res://tests/dressing_shot.tscn      FL_CASE=library key or recipe file, FL_OUT=dir, FL_BODY=preset,
#   FL_T_LIST=0.6,1.1,... timeline positions, FL_VIEW=yaw,pitch,dist (radians, metres), FL_LOOK=low|medium|high,
#   FL_FILM=fps: the whole timeline and the admiring after it, frame by frame, as jpg; FL_SUIT=1 a plain bodysuit
extends Node

const BodyGen = preload("res://body_gen.gd")
var ed: Node
var shot := 0


func _env(k: String, d: String) -> String:
	return OS.get_environment(k) if OS.has_environment(k) else d


func _ready() -> void:
	var garment := _env("FL_CASE", "fs-teagan")
	if garment.ends_with(".json"):
		OS.set_environment("FL_GARMENT", garment)
	ed = load("res://editor.tscn").instantiate()
	add_child(ed)
	while ed.sim == null or ed.body_stand == null:
		await get_tree().process_frame
	if not garment.ends_with(".json"):
		ed.plan_key = garment
	ed.quality = _env("FL_Q", "preview")
	ed.motion = "stand"
	ed.meas = (BodyGen.PRESETS[_env("FL_BODY", "average")] as Dictionary).duplicate()
	ed._need_outfit = true
	ed.regen_and_rebuild()
	await get_tree().create_timer(1.0).timeout
	while ed.debounce.time_left > 0.0 or ed.sim == null:
		await get_tree().process_frame
	ed.layout.maximize()
	ed.set_physics_process(false)
	ed.set_process(false)
	ed.render_q = _env("FL_LOOK", "medium")
	ed._apply_render_quality() if ed.has_method("_apply_render_quality") else null
	var kinds := []
	for a in ed.dressing.acts:
		var roles := {}
		for pc in a["pieces"]:
			roles[pc["role"]] = int(roles.get(pc["role"], 0)) + 1
		kinds.append("%s %s" % [a["kind"], str(roles)])
	print("DRESS acts ", kinds)
	if OS.has_environment("FL_ADD"):      # more garments on top
		for k in OS.get_environment("FL_ADD").split(","):
			ed._on_library_add(k)
		ed.debounce.stop()
		ed.rebuild()
	if OS.has_environment("FL_HAIR"):     # the long hair, without a face likeness
		ed.body_node.set_long_hair(true, ed.M)
	if OS.has_environment("FL_SUIT"):     # a plain bodysuit under it all, for pictures to show around
		(ed.body_node.material_override as ShaderMaterial).set_shader_parameter("bodysuit", 1.0)
	var out := _env("FL_OUT", "/tmp/dress")
	DirAccess.make_dir_recursive_absolute(out)
	if OS.has_environment("FL_FILM"):
		await _film(out)
		get_tree().quit()
		return
	var v := _env("FL_VIEW", "0.45,-0.08,3.4").split(",")
	for t in _env("FL_T_LIST", "0.6,1.12,1.25,1.4,1.55,1.7,1.85,2.0").split(","):
		ed.tl_t = float(t)
		ed.playing = true
		ed.yaw = float(v[0])
		ed.pitch = float(v[1])
		ed.dist = float(v[2])
		if OS.has_environment("FL_FOCUS"):
			ed.cam_focus = OS.get_environment("FL_FOCUS")
		ed._last_shown = ""
		var t0 := Time.get_ticks_usec()
		ed._show_current()
		var ms := (Time.get_ticks_usec() - t0) / 1000.0
		for k in 25:                  # the look and the expression get there
			ed._idle_gains(0.05)
			ed.body_node._process(0.05)
		if OS.has_environment("FL_JOY"):    # look work: a smile of this strength
			ed.body_node.face_to = ed.Dressing._joy(float(OS.get_environment("FL_JOY").split(",")[mini(shot, OS.get_environment("FL_JOY").split(",").size() - 1)]))
			for k in 40:
				ed.body_node._process(0.05)
			shot += 1
		for k in 90:
			ed._update_camera()
		await RenderingServer.frame_post_draw
		await RenderingServer.frame_post_draw
		var img: Image = ed.sub_view.get_texture().get_image()
		img.save_png("%s/t%s.png" % [out, t])
		print("DRESS t %s drawn in %.0f ms, face %s" % [t, ms, str(ed.body_node._face)])
	get_tree().quit()


# The timeline as it plays, stepped by the clock of the film: every solver frame is made before the picture that needs it.
func _film(out: String) -> void:
	var fps := float(_env("FL_FILM", "12"))
	var v := _env("FL_VIEW", "0.35,-0.06,3.3").split(",")
	ed.keep_simulating = true
	ed._use_worker = false
	ed.tl_t = float(_env("FL_FROM", "0.0"))
	ed.playing = true
	var t := 0.0
	var after := 0.0
	var n := 0
	var ticks := 60.0 / fps
	var acc := 0.0
	while after < float(_env("FL_AFTER", "5")):
		acc += ticks
		while acc >= 1.0:
			acc -= 1.0
			if ed.playing:
				var was: float = ed.tl_t
				if ed.tl_t >= 3.0:
					while ed.frames.size() < mini(ed.target, int(ceil((ed.tl_t - 3.0 + 0.02) * ed.target)) + 1):
						ed._submit_step(ed._take_job())
				ed._advance()
				if was >= 3.0 and not ed.playing:
					while ed.frames.size() < ed.target:
						ed._submit_step(ed._take_job())
			elif ed._admiring():
				ed._submit_step(ed._take_job())
			ed._show_current()
			ed._idle_gains(1.0 / 60.0)
			ed.body_node.idle_paused = false
			ed.body_node._process(1.0 / 60.0)
		if not ed.playing:
			after += 1.0 / fps
		ed.yaw = float(v[0])
		ed.pitch = float(v[1])
		ed.dist = float(v[2])
		ed._update_camera()
		await RenderingServer.frame_post_draw
		var img: Image = ed.sub_view.get_texture().get_image()
		img.save_jpg("%s/f%04d.jpg" % [out, n], 0.93)
		n += 1
		t += 1.0 / fps
		if n % 24 == 0:
			print("DRESS film %d pictures, timeline %.2f, frames %d" % [n, ed.tl_t, ed.frames.size()])
	print("DRESS film done, %d pictures" % n)
