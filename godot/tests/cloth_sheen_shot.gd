# Cloth shader look: four fabrics as spheres under a key and a rim light, for shader work (sheen, weave). No solver, no editor.
#   godot --path godot --script res://tests/cloth_sheen_shot.gd -- <out.png>      (needs a window: pixels)
extends SceneTree

const Look = preload("res://look.gd")

const FABRICS := ["cotton_poplin", "wool_suiting", "silk_charmeuse", "cotton_jersey"]
const COLORS := [Color("#6f8fc0"), Color("#7a5a48"), Color("#a83b5c"), Color("#c9c3b4")]


func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	var out := args[0] if args.size() > 0 else "cloth_sheen.png"
	var vp := SubViewport.new()
	vp.size = Vector2i(1200, 360)
	vp.own_world_3d = true
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(vp)
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.12, 0.12, 0.14)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.35, 0.37, 0.42)
	env.ambient_light_energy = 0.25
	var we := WorldEnvironment.new()
	we.environment = env
	vp.add_child(we)
	var key := DirectionalLight3D.new()
	key.rotation_degrees = Vector3(-35, 40, 0)
	key.light_energy = 0.9
	vp.add_child(key)
	var rim := DirectionalLight3D.new()
	rim.rotation_degrees = Vector3(-10, 160, 0)
	rim.light_energy = 1.4
	vp.add_child(rim)
	var cam := Camera3D.new()
	cam.position = Vector3(0, 0, 4.2)
	cam.fov = 28.0
	vp.add_child(cam)
	for i in FABRICS.size():
		var sm := SphereMesh.new()
		sm.radius = 0.45
		sm.height = 0.9
		sm.radial_segments = 96
		sm.rings = 48
		var arr := sm.get_mesh_arrays()
		var verts: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
		var cols := PackedColorArray()
		var uv2 := PackedVector2Array()
		var uv := PackedVector2Array()
		for v in verts:
			cols.append(Color(COLORS[i].r, COLORS[i].g, COLORS[i].b, 1.0))   # linear-ish: good enough for a comparison
			uv2.append(Vector2.ZERO)
			uv.append(Vector2(v.x, v.y) * 0.5 + Vector2(0.3, 0.3))
		arr[Mesh.ARRAY_COLOR] = cols
		arr[Mesh.ARRAY_TEX_UV] = uv
		arr[Mesh.ARRAY_TEX_UV2] = uv2
		var mesh := ArrayMesh.new()
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
		var mi := MeshInstance3D.new()
		mi.mesh = mesh
		mi.material_override = Look.cloth_material(FABRICS[i])
		mi.position = Vector3((i - 1.5) * 1.05, 0, 0)
		vp.add_child(mi)
	for i in 8:
		await process_frame
	var img := vp.get_texture().get_image()
	img.save_png(out)
	print("SHEEN saved ", out)
	quit(0)
