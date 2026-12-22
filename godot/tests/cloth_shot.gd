# Renders garments on the mannequin from fixed cameras, for look work on the cloth (folds, hems, seams, fabrics). Runs the
# editor's own step functions one frame after another (as bench_step does), so the pictures show what the editor shows.
# Needs pixels: on a machine without a display run it under xvfb-run with --rendering-driver opengl3.
#   godot --path godot res://tests/cloth_shot.tscn
# Environment: SHOT_OUT=<dir>  SHOT_KEYS=fs-teagan,fs-penelope  SHOT_FABRICS=cotton_jersey,denim_12oz (one per garment)
#   SHOT_COLORS=#aabbcc,...  SHOT_PRESET=average  SHOT_QUALITY=preview  SHOT_FRAMES=59,111 (settle frames, then walking)
#   SHOT_VIEWS=front,back,...  SHOT_SIZE=800x1000  SHOT_TAG=<prefix>  SHOT_LOOK=high (render quality)  SHOT_STAND=1
extends Node3D

const Look = preload("res://look.gd")
const BodyGen = preload("res://body_gen.gd")
const VIEWS := {
	# camera, target, vertical field of view
	"front": [Vector3(0.0, 1.15, 3.6), Vector3(0.0, 0.92, 0.0), 30.0],
	"back": [Vector3(0.9, 1.25, -3.3), Vector3(0.0, 0.92, 0.0), 30.0],
	"q34": [Vector3(-2.2, 1.3, 2.9), Vector3(0.0, 0.92, 0.0), 30.0],
	"torso": [Vector3(-0.75, 1.25, 1.75), Vector3(0.0, 1.14, 0.0), 24.0],
	"side": [Vector3(-3.4, 1.1, 0.4), Vector3(0.0, 0.92, 0.0), 30.0],
	"hem": [Vector3(-0.45, 0.95, 1.1), Vector3(-0.03, 0.86, 0.05), 20.0],
	"sleeve": [Vector3(-1.05, 1.2, 0.75), Vector3(-0.2, 1.2, 0.0), 18.0],
	"arm_f": [Vector3(-0.35, 1.3, 1.1), Vector3(-0.24, 1.22, 0.0), 24.0],
	"arm_b": [Vector3(-0.35, 1.3, -1.1), Vector3(-0.24, 1.22, 0.0), 24.0],
	"arm_t": [Vector3(-0.3, 2.3, 0.05), Vector3(-0.24, 1.25, 0.0), 24.0],
	"legs": [Vector3(-0.9, 0.7, 2.0), Vector3(0.0, 0.5, 0.0), 30.0],
}

var ed: Node


func _env(k: String, d: String) -> String:
	return OS.get_environment(k) if OS.has_environment(k) else d


func _ready() -> void:
	ed = load("res://editor.tscn").instantiate()
	add_child(ed)
	ed.playing = false
	await get_tree().process_frame
	await get_tree().process_frame
	ed.playing = false
	var out := _env("SHOT_OUT", ".")
	DirAccess.make_dir_recursive_absolute(out)
	ed.quality = _env("SHOT_QUALITY", ed.quality)
	if OS.has_environment("SHOT_STAND"):
		ed.motion = "stand"
	ed.meas = (BodyGen.PRESETS[_env("SHOT_PRESET", "average")] as Dictionary).duplicate()
	var keys := _env("SHOT_KEYS", "fs-teagan").split(",")
	ed._set_single_garment(keys[0])
	ed.render_q = _env("SHOT_LOOK", "high")
	ed._apply_render_quality()
	ed.regen_and_rebuild()
	for i in range(1, keys.size()):
		ed._on_library_add(keys[i])
	var fabs := _env("SHOT_FABRICS", "").split(",", false)
	var cols := _env("SHOT_COLORS", "").split(",", false)
	ed._store_active()
	for i in ed.outfit.size():
		if i < fabs.size(): ed.outfit[i]["fabric"] = fabs[i]
		if i < cols.size(): ed.outfit[i]["color"] = cols[i]
	ed._activate(ed.active, false)
	ed.debounce.stop()
	ed.motion = "stand" if OS.has_environment("SHOT_STAND") else "walk"
	ed.idle.enabled = false    # the body the cloth was simulated against, not one breathing and shifting its weight
	ed.set_process(false)      # frames are made here, one after another
	ed.set_physics_process(false)
	ed.rebuild()
	if ed.sim == null:
		print("SHOT FAIL the garment did not build")
		get_tree().quit(1)
		return
	var want: Array = []
	for f in _env("SHOT_FRAMES", "59").split(","):
		want.append(int(f))
	var sz := _env("SHOT_SIZE", "800x1000").split("x")
	var last: int = want.max()
	var ms := 0.0
	while ed.frames.size() < last:
		ed._collect(ed._run_step(ed._take_job()))
		ms += ed.step_ms
		if want.has(ed.frames.size()):
			await _shoot(out, ed.frames.size(), Vector2i(int(sz[0]), int(sz[1])))
	var fr: Dictionary = ed.frames[-1]
	print("SHOT done: %d frames, solver %.1f ms/frame, ke %.6f J, seam gap %.2f mm, clearance %.2f mm" % [last, ms / last, fr["ke"], fr["gap"] * 1000.0, fr["clear"] * 1000.0])
	get_tree().quit()


func _shoot(out: String, f: int, size: Vector2i) -> void:
	var fr: Dictionary = ed.frames[-1]
	ed.shoot_busy = true
	ed.tl_t = 4.0
	ed.sel = null
	ed._col_key = []
	ed._stitch_mesh.visible = false
	ed._seam_mesh.visible = false
	ed.sub_view.size = size
	if OS.has_environment("SHOT_PIECES"):   # a colour per piece, to see which cloth is where
		var col := PackedColorArray(ed._cloth_colors())
		var order: Array = ed.meta["order"]
		for i in order.size():
			var r: Dictionary = ed.meta["ranges"][order[i]]
			for k in int(r["count"]):
				col[int(r["first"]) + k] = Color.from_hsv(float(i) / order.size(), 0.75, 0.6)
		for e in ed.mesh_edges.size() / 2:
			col[int(ed.meta["n"]) + e] = col[ed.mesh_edges[2 * e]]
		ed._col_cache = col
		ed._col_key = [ed._merged_sel()]
	ed._set_cloth_mesh(fr["pos"], fr["normal"], fr["strain"])
	ed.body_node.show_pose(fr["body"])
	ed.cam_pivot.position = Vector3.ZERO
	ed.cam_pivot.rotation = Vector3.ZERO
	var h: float = float(ed.meas.get("height", 1.68)) / 1.68
	for v in _env("SHOT_VIEWS", "front").split(","):
		var c: Array = VIEWS[v]
		var tgt := (c[1] as Vector3) * Vector3(1, h, 1)
		ed.cam.position = (c[0] as Vector3) * Vector3(1, h, 1)
		ed.cam.fov = c[2]
		ed.cam.look_at(tgt)
		Look.focus(ed.cam.position.distance_to(tgt))
		for k in 3:
			await RenderingServer.frame_post_draw
		var img: Image = ed.sub_view.get_texture().get_image()
		img.save_png("%s/%s_%s_%d.png" % [out, _env("SHOT_TAG", "shot"), v, f])
	ed.shoot_busy = false
