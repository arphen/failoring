# The house the atelier is in (studio.gd places it round the platform; look only): panelled and papered walls with real openings in
# them, a coffered ceiling, herringbone parquet, tall sash windows with velvet curtains and a street outside, a low winter
# sun that comes in through the glass, a fireplace that burns, and the shop door.
#
# A wall is built in its own frame: x along it, y up from the floor, z into the room. wall_frame() gives the frame, and
# local_x() turns a position in the room (x for the front and back walls, z for the side walls) into the wall's x.
extends RefCounted

const Props = preload("res://studio_props.gd")
const Kit = preload("res://studio_kit.gd")
const STREET := preload("res://shaders/street.gdshader")
const FLAME := preload("res://shaders/flame.gdshader")
const EMBER := preload("res://shaders/ember.gdshader")

const GREEN := Color("#33473d")          # the panelling's paint
const VELVET := Color("#4c1a1c")         # the curtains
const PANEL_H := 1.08                    # m, height of the panelling
const WALL_T := 0.4                      # m, thickness of the walls (the window reveals)
const SUN := Color(1.0, 0.80, 0.56)
const SUN_AZ := 35.0                     # degrees: the sun stands behind the back left corner ...
const SUN_EL := 37.0                     # ... this high. Its patch falls behind and beside the platform, never on the mannequin


static func wall_frame(wall: String, room: Dictionary) -> Transform3D:
	var fy: float = room["floor"]
	match wall:
		"b": return Transform3D(Basis(), Vector3(0.0, fy, -room["z"]))
		"l": return Transform3D(Basis(Vector3.UP, PI * 0.5), Vector3(-room["x"], fy, 0.0))
		"r": return Transform3D(Basis(Vector3.UP, -PI * 0.5), Vector3(room["x"], fy, 0.0))
	return Transform3D(Basis(Vector3.UP, PI), Vector3(0.0, fy, room["z"]))


static func local_x(wall: String, at: float) -> float:
	return at if wall in ["b", "r"] else -at


static func wallpaper() -> ShaderMaterial:
	var m := Props.world_surf(12, {"col_a": Color("#7f8268"), "col_b": Color("#a5a284"), "col_c": Color("#7a6c4e"), "wear": 0.5, "dust": 0.35})
	m.set_shader_parameter("motif", Kit.texture("damask.png"))
	return m


# ---------------------------------------------------------------- walls, floor, ceiling
# room: {x, z half sizes, floor, top (heights)}; openings: [{wall, at, sill, size}].
static func shell(room: Dictionary, openings: Array) -> Node3D:
	var b := Kit.Batch.new()
	var hx: float = room["x"]
	var hz: float = room["z"]
	var fy: float = room["floor"]
	var top: float = room["top"]
	var h := top - fy
	var t := WALL_T
	var parquet := Props.world_surf(11, {"col_a": Color("#5e3d22"), "col_b": Color("#93683c"), "col_c": Color("#8f8373"), "wear": 0.8, "dust": 0.5, "seed": 1.0})
	var plaster := Props.world_surf(1, {"col_a": Color("#e6decd"), "col_b": Color("#c9bda4"), "wear": 0.4, "dust": 0.3, "seed": 5.0})
	var papered := wallpaper()
	b.add(Kit.rbox(Vector3(2.0 * (hx + t), t, 2.0 * (hz + t)), 0.001), parquet, Props.at(Vector3(0, fy - t * 0.5, 0)), Color.WHITE, false)
	b.add(Kit.rbox(Vector3(2.0 * (hx + t), t, 2.0 * (hz + t)), 0.001), plaster, Props.at(Vector3(0, top + t * 0.5, 0)))
	for wall in ["b", "l", "r", "f"]:
		b.base = wall_frame(wall, room)
		var half := hx if wall in ["b", "f"] else hz
		var holes: Array = []
		for o in openings:
			if String(o["wall"]) == wall:
				var sz: Vector2 = o["size"]
				holes.append({"x": local_x(wall, o["at"]), "w": sz.x, "y0": float(o["sill"]), "y1": float(o["sill"]) + sz.y, "o": o})
		holes.sort_custom(func(p: Dictionary, q: Dictionary) -> bool: return p["x"] < q["x"])
		var ext := t if wall in ["b", "f"] else 0.0
		var x := -half - ext
		for hl in holes:
			var x0: float = hl["x"] - hl["w"] * 0.5
			var x1: float = hl["x"] + hl["w"] * 0.5
			_slab(b, papered, x, x0, 0.0, h, t)
			_slab(b, papered, x0, x1, 0.0, hl["y0"], t)
			_slab(b, papered, x0, x1, hl["y1"], h, t)
			x = x1
		_slab(b, papered, x, half + ext, 0.0, h, t)
		_panelling(b, wall, half, holes)
		# the cornice, and the picture rail under the frieze
		var white := Kit.paint(Color("#e2dac8"), 0.1)
		b.add(Kit.moulding([Vector2(0.0, -0.34), Vector2(0.022, -0.34), Vector2(0.022, -0.30), Vector2(0.045, -0.275), Vector2(0.045, -0.24), Vector2(0.075, -0.20),
			Vector2(0.12, -0.155), Vector2(0.175, -0.125), Vector2(0.175, -0.095), Vector2(0.20, -0.095), Vector2(0.225, -0.05), Vector2(0.24, -0.03), Vector2(0.24, 0.0)], 2.0 * half), white, Props.at(Vector3(0, h, 0)), Color.WHITE, false)
		var n_dent := int(2.0 * half / 0.11)
		for k in n_dent:      # dentils
			b.add(Kit.rbox(Vector3(0.06, 0.05, 0.05), 0.004), white, Props.at(Vector3(-half + (float(k) + 0.5) * 2.0 * half / float(n_dent), h - 0.265, 0.055)), Color.WHITE, false)
	b.base = Transform3D.IDENTITY
	_ceiling(b, hx, hz, top)
	return b.build("Room")


static func _slab(b: Kit.Batch, m: Material, x0: float, x1: float, y0: float, y1: float, t: float) -> void:
	if x1 - x0 > 0.002 and y1 - y0 > 0.002:
		b.add(Kit.rbox(Vector3(x1 - x0, y1 - y0, t), 0.0005), m, Props.at(Vector3((x0 + x1) * 0.5, (y0 + y1) * 0.5, -t * 0.5)))


# Raised-and-fielded panelling along a wall, broken where an opening comes down into it.
static func _panelling(b: Kit.Batch, wall: String, half: float, holes: Array) -> void:
	var gm := Kit.paint(GREEN, 0.08)
	var runs: Array = []
	var x := -half
	for hl in holes:
		if float(hl["y0"]) < PANEL_H + 0.05:
			runs.append([x, hl["x"] - hl["w"] * 0.5 - 0.1])
			x = hl["x"] + hl["w"] * 0.5 + 0.1
	runs.append([x, half])
	for r in runs:
		var x0: float = r[0]
		var len: float = r[1] - x0
		if len < 0.1:
			continue
		var mid := x0 + len * 0.5
		b.add(Kit.rbox(Vector3(len, PANEL_H, 0.02), 0.001), gm, Props.at(Vector3(mid, PANEL_H * 0.5, 0.01)), Color.WHITE, false)
		b.add(Kit.moulding([Vector2(0.045, 0.0), Vector2(0.045, 0.15), Vector2(0.036, 0.165), Vector2(0.036, 0.18), Vector2(0.024, 0.20), Vector2(0.018, 0.20)], len), gm, Props.at(Vector3(mid, 0, 0)), Color.WHITE, false)
		b.add(Kit.moulding([Vector2(0.018, -0.07), Vector2(0.03, -0.055), Vector2(0.034, -0.03), Vector2(0.056, -0.012), Vector2(0.06, 0.004), Vector2(0.054, 0.016), Vector2(0.0, 0.02)], len), gm, Props.at(Vector3(mid, PANEL_H, 0)), Color.WHITE, false)
		b.add(Kit.rbox(Vector3(len, 0.085, 0.034), 0.003), gm, Props.at(Vector3(mid, 0.24, 0.017)), Color.WHITE, false)
		b.add(Kit.rbox(Vector3(len, 0.085, 0.034), 0.003), gm, Props.at(Vector3(mid, PANEL_H - 0.105, 0.017)), Color.WHITE, false)
		var n := maxi(1, roundi(len / 0.62))
		var pw := len / float(n)
		for k in n + 1:
			b.add(Kit.rbox(Vector3(0.085, PANEL_H - 0.24, 0.0335), 0.003), gm, Props.at(Vector3(x0 + clampf(float(k) * pw, 0.043, len - 0.043), PANEL_H * 0.5 + 0.07, 0.017)), Color.WHITE, false)
		for k in n:
			b.add(Kit.rbox(Vector3(pw - 0.15, PANEL_H - 0.485, 0.036), 0.0175), gm, Props.at(Vector3(x0 + (float(k) + 0.5) * pw, (0.2825 + PANEL_H - 0.1475) * 0.5, 0.013)), Color.WHITE, false)


# Dark beams both ways make coffers; a small moulding softens each beam's foot on the plaster.
static func _ceiling(b: Kit.Batch, hx: float, hz: float, top: float) -> void:
	for z in [-3.2, -1.07, 1.07, 3.2]:
		Kit.board(b, "walnut", Vector3(2.0 * hx, 0.24, 0.2), Vector3(0, top - 0.12, z), Vector3.ZERO, 0.012, false)
		Kit.board(b, "walnut", Vector3(2.0 * hx, 0.05, 0.28), Vector3(0, top - 0.025, z), Vector3.ZERO, 0.02, false)
	for x in [-2.4, 0.0, 2.4]:
		Kit.board(b, "walnut", Vector3(0.17, 0.2, 2.0 * hz), Vector3(x, top - 0.1, 0), Vector3.ZERO, 0.012, false)
		Kit.board(b, "walnut", Vector3(0.25, 0.045, 2.0 * hz), Vector3(x, top - 0.0225, 0), Vector3.ZERO, 0.018, false)


# ---------------------------------------------------------------- windows
# Everything belonging to one opening, in its wall's frame: the lining of the reveal, the sashes, the architrave, curtains on a brass
# pole. seat: a panelled window seat with cushions under it.
static func window(b: Kit.Batch, x: float, sill: float, sz: Vector2, seat: bool, seed_v: float) -> void:
	var white := Kit.paint(Color("#ddd5c2"), 0.3)
	var w := sz.x
	var h := sz.y
	var cy := sill + h * 0.5
	var zs := -0.24                                                    # the sashes stand this deep in the wall
	for s in [-1.0, 1.0]:
		b.add(Kit.rbox(Vector3(0.02, h, 0.4), 0.002), white, Props.at(Vector3(x + s * (w * 0.5 - 0.01), cy, -0.2)))
		b.add(Kit.rbox(Vector3(0.06, h, 0.09), 0.006), white, Props.at(Vector3(x + s * (w * 0.5 - 0.05), cy, zs)))
		b.add(Kit.rbox(Vector3(0.11, h + 0.11, 0.035), 0.008), white, Props.at(Vector3(x + s * (w * 0.5 + 0.045), cy + 0.055, 0.017)), Color.WHITE, false)
		b.add(Kit.rbox(Vector3(0.03, h + 0.13, 0.055), 0.01), white, Props.at(Vector3(x + s * (w * 0.5 + 0.095), cy + 0.065, 0.027)), Color.WHITE, false)
	b.add(Kit.rbox(Vector3(w, 0.02, 0.4), 0.002), white, Props.at(Vector3(x, sill + h - 0.01, -0.2)))
	b.add(Kit.rbox(Vector3(w, 0.07, 0.09), 0.006), white, Props.at(Vector3(x, sill + h - 0.045, zs)))
	b.add(Kit.rbox(Vector3(w, 0.09, 0.09), 0.006), white, Props.at(Vector3(x, sill + 0.045, zs)))
	b.add(Kit.rbox(Vector3(w + 0.24, 0.13, 0.04), 0.01), white, Props.at(Vector3(x, sill + h + 0.06, 0.02)), Color.WHITE, false)
	# two sashes, the lower one nearer the room, small panes
	var cols := maxi(2, roundi(w / 0.42))
	var rows := 2 * maxi(2, roundi(h / 0.96))
	for k in range(1, cols):
		var major := cols % 2 == 0 and k == cols / 2 and w > 1.8
		b.add(Kit.rbox(Vector3(0.075 if major else 0.024, h, 0.07 if major else 0.036), 0.006), white, Props.at(Vector3(x - w * 0.5 + w * float(k) / float(cols), cy, zs)))
	for k in range(1, rows):
		var meet := k == rows / 2
		b.add(Kit.rbox(Vector3(w, 0.05 if meet else 0.024, 0.07 if meet else 0.036), 0.006), white, Props.at(Vector3(x, sill + h * float(k) / float(rows), zs)))
	b.add(Kit.rbox(Vector3(0.05, 0.018, 0.03), 0.005), Kit.brass(), Props.at(Vector3(x + 0.12, sill + h * 0.5 + 0.034, zs + 0.03)), Color.WHITE, false)
	if seat:
		_window_seat(b, x, sill, w)
	else:
		b.add(Kit.rbox(Vector3(w + 0.26, 0.045, 0.36), 0.012), white, Props.at(Vector3(x, sill - 0.01, -0.07)))
	# curtains
	var rod_y := sill + h + 0.2
	var brass := Kit.brass()
	b.add(Kit.bar(0.016, w + 1.25, 14), brass, Kit.along(Vector3(x - w * 0.5 - 0.62, rod_y, 0.13), Vector3(x + w * 0.5 + 0.62, rod_y, 0.13)))
	for s in [-1.0, 1.0]:
		b.add(Kit.lathe([Vector2(0.001, 0.0), Vector2(0.016, 0.0), Vector2(0.034, 0.025), Vector2(0.036, 0.045), Vector2(0.02, 0.07), Vector2(0.001, 0.078)], 14), brass,
			Transform3D(Basis(Vector3.BACK, -s * PI * 0.5), Vector3(x + s * (w * 0.5 + 0.62), rod_y, 0.13)), Color.WHITE, false)
		b.add(Kit.bar(0.01, 0.13, 8), brass, Kit.along(Vector3(x + s * (w * 0.5 + 0.58), rod_y, 0.0), Vector3(x + s * (w * 0.5 + 0.58), rod_y, 0.13)), Color.WHITE, false)
		_curtain(b, x + s * w * 0.5, s, rod_y - 0.03, seed_v + s)


static func _curtain(b: Kit.Batch, x: float, s: float, top: float, seed_v: float) -> void:
	var tie := 0.62                                                    # down the curtain: where the cord gathers it
	var f := func(u: float, v: float) -> Vector3:
		var g := exp(-pow((v - tie) / 0.13, 2.0))                      # gathered here
		var below := smoothstep(tie, 1.0, v)
		var wd := lerpf(0.56 - 0.12 * smoothstep(0.0, tie, v), 0.17, g) + 0.03 * below
		var off := 0.27 + 0.15 * smoothstep(0.05, tie, v) - 0.03 * below
		var ph := u * TAU * 6.5 + 0.5 * sin(v * 4.0 + seed_v) + seed_v
		var amp := lerpf(0.038 + 0.014 * v, 0.02, g)
		var sag := 0.05 * sin(PI * clampf(v / tie, 0.0, 1.0)) * (1.0 - u if s > 0.0 else u)
		return Vector3(x + s * off + (u - 0.5) * wd - s * sag, top - v * (top - 0.012), 0.13 + amp * sin(ph) + 0.35 * amp * sin(ph * 2.0 + 1.0) + 0.02 * g)
	b.add(Kit.sheet(84, 26, f, Vector3.BACK), Kit.velvet(VELVET))
	var y := top - tie * (top - 0.012)
	var cord: Array = []
	for k in 17:
		var a := TAU * float(k) / 16.0
		cord.append(Vector3(x + s * 0.42 + 0.115 * cos(a), y - 0.03 * cos(a) * s, 0.15 + 0.062 * sin(a)))
	b.add(Kit.tube(cord, _fill(0.008, 17), 8, Vector3.UP), Kit.cloth(0), Transform3D.IDENTITY, Color("#c79a48"), false)
	# its tassel
	b.add(Kit.lathe([Vector2(0.001, -0.19), Vector2(0.026, -0.19), Vector2(0.021, -0.08), Vector2(0.013, -0.05), Vector2(0.019, -0.03), Vector2(0.012, 0.0), Vector2(0.001, 0.005)], 14), Kit.cloth(0),
		Props.at(Vector3(x + s * 0.35, y - 0.03, 0.225)), Color("#c79a48"), false)


static func _fill(r: float, n: int) -> Array:
	var a: Array = []
	a.resize(n)
	a.fill(r)
	return a


static func _window_seat(b: Kit.Batch, x: float, sill: float, w: float) -> void:
	var gm := Kit.paint(GREEN, 0.08)
	var d := 0.5
	var L := w + 0.1
	b.add(Kit.rbox(Vector3(L, sill - 0.06, d), 0.004), gm, Props.at(Vector3(x, (sill - 0.06) * 0.5, d * 0.5)))
	for k in 4:
		b.add(Kit.rbox(Vector3(L / 4.0 - 0.13, sill - 0.27, 0.03), 0.013), gm, Props.at(Vector3(x - L * 0.5 + (float(k) + 0.5) * L / 4.0, sill * 0.5 + 0.02, d + 0.003)), Color(1.18, 1.18, 1.18), false)
	Kit.board(b, "mahogany", Vector3(L + 0.04, 0.035, d + 0.27), Vector3(x, sill - 0.045, d * 0.5 - 0.1), Vector3.ZERO, 0.01)
	b.add(Kit.puff(Vector3(L - 0.06, 0.11, d - 0.03), 0.22, 40, 10), Kit.leather(Color("#6b3a20")), Props.at(Vector3(x, sill + 0.022, d * 0.5)))
	var cols := [Color("#80683a"), Color("#2b3d33"), Color("#5a2022")]
	for k in 3:
		var px: float = [-0.92, -0.62, 0.9][k]
		b.add(Kit.pillow(0.46, 0.44, 0.17), Kit.velvet(cols[k]), Transform3D(Basis.from_euler(Vector3(-0.32, 0.25 - 0.3 * float(k), 0.12 * float(k - 1))), Vector3(x + px, sill + 0.25, 0.15 + 0.05 * float(k % 2))))


# ---------------------------------------------------------------- outside
# The houses opposite, one plane per wall with a window in it.
static func street(room: Dictionary) -> Node3D:
	var root := Node3D.new()
	root.name = "Street"
	var i := 0
	for w in ["b", "l", "f"]:
		var m := ShaderMaterial.new()
		m.shader = STREET
		m.set_shader_parameter("seed", [0.37, 4.21, 9.6][i])
		m.set_shader_parameter("sun_x", [-3.4, 9.0, 60.0][i])
		m.set_shader_parameter("bright", [0.95, 0.95, 0.75][i])
		var q := QuadMesh.new()
		q.size = Vector2(64.0, 46.0)
		var fr := wall_frame(w, room)
		var n := Props.mi(q, m, fr * Transform3D(Basis(), Vector3(0.0, 7.0, -15.0)), false)
		n.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
		root.add_child(n)
		i += 1
	return root


# The low sun: one far lamp behind the back left corner, so its rays are close to parallel; the walls' openings and the glazing
# bars shape it. Only this light reaches the haze (Look.environment), so the air shows its shafts and nothing else.
static func sun() -> SpotLight3D:
	var az := deg_to_rad(SUN_AZ)
	var el := deg_to_rad(SUN_EL)
	var d := Vector3(sin(az) * cos(el), -sin(el), cos(az) * cos(el))
	var l := SpotLight3D.new()
	l.name = "Sun"
	var aim := Vector3(-1.5, 0.6, -1.4)
	l.transform = Transform3D(Basis.looking_at(d, Vector3.UP), aim - d * 17.0)
	l.light_color = SUN
	l.light_energy = 13.0
	l.spot_range = 40.0
	l.spot_attenuation = 0.0                      # the sun does not weaken across a room
	l.spot_angle = 20.0
	l.spot_angle_attenuation = 0.05
	l.light_size = 0.0                            # a plain filtered shadow: the soft-source search ran on every pixel of the room for an edge a few mm wide
	l.light_specular = 0.7
	l.light_volumetric_fog_energy = 1.7
	l.shadow_enabled = true
	l.shadow_bias = 0.03
	l.shadow_normal_bias = 1.0
	l.shadow_blur = 1.0
	return l


# Dust turning in the light under the back window.
static func motes() -> GPUParticles3D:
	var ps := GPUParticles3D.new()
	ps.name = "Motes"
	ps.position = Vector3(0.9, 1.15, -3.2)
	ps.amount = 220
	ps.lifetime = 16.0
	ps.preprocess = 16.0
	ps.visibility_aabb = AABB(Vector3(-3, -2, -2.5), Vector3(6, 4, 5))
	ps.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var pm := ParticleProcessMaterial.new()
	pm.emission_shape = ParticleProcessMaterial.EMISSION_SHAPE_BOX
	pm.emission_box_extents = Vector3(1.9, 1.1, 1.3)
	pm.gravity = Vector3(0, -0.002, 0)
	pm.initial_velocity_min = 0.0
	pm.initial_velocity_max = 0.02
	pm.spread = 180.0
	pm.turbulence_enabled = true
	pm.turbulence_noise_strength = 0.06
	pm.turbulence_noise_scale = 2.0
	pm.scale_min = 0.4
	pm.scale_max = 1.2
	var gr := Gradient.new()
	gr.offsets = PackedFloat32Array([0.0, 0.2, 0.8, 1.0])
	gr.colors = PackedColorArray([Color(1, 1, 1, 0), Color(1, 1, 1, 1), Color(1, 1, 1, 1), Color(1, 1, 1, 0)])
	var gt := GradientTexture1D.new()
	gt.gradient = gr
	pm.color_ramp = gt
	ps.process_material = pm
	var q := QuadMesh.new()
	q.size = Vector2(0.004, 0.004)
	var m := StandardMaterial3D.new()
	m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	m.blend_mode = BaseMaterial3D.BLEND_MODE_ADD
	m.billboard_mode = BaseMaterial3D.BILLBOARD_PARTICLES
	m.vertex_color_use_as_albedo = true
	m.albedo_color = Color(1.0, 0.82, 0.55, 0.5)
	var rg := GradientTexture2D.new()
	var g2 := Gradient.new()
	g2.colors = PackedColorArray([Color(1, 1, 1, 1), Color(1, 1, 1, 0)])
	rg.gradient = g2
	rg.width = 16
	rg.height = 16
	rg.fill = GradientTexture2D.FILL_RADIAL
	rg.fill_from = Vector2(0.5, 0.5)
	rg.fill_to = Vector2(1.0, 0.5)
	m.albedo_texture = rg
	q.material = m
	ps.draw_pass_1 = q
	return ps


# ---------------------------------------------------------------- the shop door
# One wide leaf with a big pane, in a panelled frame; the gilt name on the glass is lettered for the street, so from in here it reads
# backwards.
static func door(b: Kit.Batch, x: float, w: float, h: float) -> void:
	var white := Kit.paint(GREEN, 0.12)
	var brass := Kit.brass()
	var z := -0.16
	var lw := w - 0.1
	for s in [-1.0, 1.0]:
		b.add(Kit.rbox(Vector3(0.14, h + 0.14, 0.05), 0.012), white, Props.at(Vector3(x + s * (w * 0.5 + 0.06), (h + 0.14) * 0.5, 0.025)), Color.WHITE, false)
		b.add(Kit.rbox(Vector3(0.05, h, 0.4), 0.003), white, Props.at(Vector3(x + s * (w * 0.5 - 0.025), h * 0.5, -0.2)))
		b.add(Kit.rbox(Vector3(0.11, h - 0.03, 0.05), 0.005), white, Props.at(Vector3(x + s * (lw * 0.5 - 0.055), h * 0.5, z)))
		b.add(Kit.rbox(Vector3(lw * 0.5 - 0.16, 0.5, 0.03), 0.013), white, Props.at(Vector3(x + s * (lw * 0.25 - 0.01), 0.42, z + 0.02)), Color(1.15, 1.15, 1.15), false)
	b.add(Kit.rbox(Vector3(lw, 0.8, 0.04), 0.005), white, Props.at(Vector3(x, 0.4, z)))
	b.add(Kit.rbox(Vector3(lw, 0.13, 0.05), 0.005), white, Props.at(Vector3(x, h - 0.065, z)))
	b.add(Kit.rbox(Vector3(lw - 0.04, 0.12, 0.004), 0.0015), brass, Props.at(Vector3(x, 0.08, z + 0.024)), Color.WHITE, false)
	var hx := x + lw * 0.5 - 0.055
	b.add(Kit.rbox(Vector3(0.055, 0.3, 0.006), 0.002), brass, Props.at(Vector3(hx, 1.05, z + 0.028)), Color.WHITE, false)
	b.add(Kit.lathe([Vector2(0.012, 0.0), Vector2(0.011, 0.025), Vector2(0.026, 0.035), Vector2(0.03, 0.05), Vector2(0.022, 0.064), Vector2(0.001, 0.07)], 18), brass, Transform3D(Basis(Vector3.RIGHT, PI * 0.5), Vector3(hx, 1.08, z + 0.03)), Color.WHITE, false)
	b.add(Kit.rbox(Vector3(w + 0.34, 0.16, 0.06), 0.014), white, Props.at(Vector3(x, h + 0.08, 0.03)), Color.WHITE, false)
	b.add(Kit.moulding([Vector2(0.03, 0.0), Vector2(0.07, 0.02), Vector2(0.09, 0.05), Vector2(0.12, 0.06), Vector2(0.12, 0.08), Vector2(0.0, 0.085)], w + 0.42), white, Props.at(Vector3(x, h + 0.15, 0.0)), Color.WHITE, false)
	b.add(Kit.quad(lw - 0.26, (lw - 0.26) * 0.5), Kit.decor("sign.png", {"cut_out": true, "metal": 0.7, "rough": 0.35}), Transform3D(Basis(Vector3.UP, PI), Vector3(x, 1.58, -0.165)), Color.WHITE, false)
	# a mat inside the door and a brass bell above it
	b.add(Kit.rbox(Vector3(1.1, 0.02, 0.6), 0.006), Kit.cloth(6), Props.at(Vector3(x, 0.01, 0.42)), Color("#5a4a34"), false)
	b.add(Kit.lathe([Vector2(0.045, -0.055), Vector2(0.036, -0.045), Vector2(0.026, -0.01), Vector2(0.012, 0.008), Vector2(0.001, 0.01)], 16), brass, Props.at(Vector3(x, h - 0.03, 0.1)), Color.WHITE, false)
	b.add(Kit.tube([Vector3(x, h - 0.02, 0.1), Vector3(x, h + 0.05, 0.12), Vector3(x, h + 0.08, 0.06)], _fill(0.004, 3), 8), brass, Transform3D.IDENTITY, Color.WHITE, false)


# ---------------------------------------------------------------- the fireplace
const BREAST_W := 1.9
const BREAST_D := 0.36

# The chimney breast with its marble surround, the firebox and the grate. The fire itself (fire()) is not merged: it moves.
static func fireplace(b: Kit.Batch, x: float, h: float) -> void:
	var papered := wallpaper()
	var gm := Kit.paint(GREEN, 0.08)
	var marble := Props.world_surf(15, {"col_a": Color("#d8d2c6"), "col_b": Color("#6f6a66"), "dust": 0.3})
	var brick := Props.world_surf(16, {"col_a": Color("#3a2019"), "col_b": Color("#241814"), "col_c": Color("#15110f"), "dims": Vector2(0.21, 0.065)})
	var iron := Kit.iron()
	var ow := 0.86
	var oh := 0.78
	var D := BREAST_D
	for s in [-1.0, 1.0]:
		b.add(Kit.rbox(Vector3((BREAST_W - ow) * 0.5, h, D), 0.003), papered, Props.at(Vector3(x + s * (BREAST_W + ow) * 0.25, h * 0.5, D * 0.5)))
		b.add(Kit.rbox(Vector3(0.012, oh, D), 0.001), brick, Props.at(Vector3(x + s * (ow * 0.5 - 0.006), oh * 0.5, D * 0.5)), Color.WHITE, false)
		# marble pilaster with a sunk panel and a corbel under the shelf
		var px: float = x + s * (ow * 0.5 + 0.12)
		b.add(Kit.rbox(Vector3(0.24, 0.98, 0.07), 0.006), marble, Props.at(Vector3(px, 0.49, D + 0.035)))
		b.add(Kit.rbox(Vector3(0.27, 0.13, 0.1), 0.01), marble, Props.at(Vector3(px, 0.065, D + 0.05)))
		b.add(Kit.rbox(Vector3(0.13, 0.62, 0.03), 0.012), marble, Props.at(Vector3(px, 0.5, D + 0.068)), Color(0.86, 0.85, 0.83), false)
		b.add(Kit.rbox(Vector3(0.2, 0.16, 0.13), 0.03), marble, Props.at(Vector3(px, 0.98, D + 0.075)))
		# the panelling returns on the breast either side of the marble
		b.add(Kit.rbox(Vector3((BREAST_W - ow) * 0.5 - 0.25, PANEL_H, 0.03), 0.006), gm, Props.at(Vector3(x + s * (BREAST_W * 0.5 - ((BREAST_W - ow) * 0.5 - 0.25) * 0.5), PANEL_H * 0.5, D + 0.012)), Color.WHITE, false)
	b.add(Kit.rbox(Vector3(ow, h - oh, D), 0.003), papered, Props.at(Vector3(x, (h + oh) * 0.5, D * 0.5)))
	b.add(Kit.rbox(Vector3(ow + 0.48, 0.24, 0.07), 0.006), marble, Props.at(Vector3(x, oh + 0.12, D + 0.035)))
	b.add(Kit.rbox(Vector3(0.3, 0.15, 0.05), 0.02), marble, Props.at(Vector3(x, oh + 0.13, D + 0.06)), Color(0.88, 0.87, 0.85), false)
	b.add(Kit.rbox(Vector3(1.78, 0.055, 0.3), 0.014), marble, Props.at(Vector3(x, 1.095, D + 0.11)))
	b.add(Kit.moulding([Vector2(0.07, -0.07), Vector2(0.09, -0.05), Vector2(0.14, -0.03), Vector2(0.2, -0.02), Vector2(0.2, 0.0)], 1.6), marble, Props.at(Vector3(x, 1.068, D)), Color.WHITE, false)
	b.add(Kit.rbox(Vector3(ow, oh, 0.02), 0.001), brick, Props.at(Vector3(x, oh * 0.5, 0.05)), Color(0.8, 0.8, 0.8), false)
	b.add(Kit.rbox(Vector3(ow + 0.9, 0.05, 0.55), 0.008), marble, Props.at(Vector3(x, 0.025, D + 0.26)), Color(0.62, 0.62, 0.62), false)
	b.add(Kit.rbox(Vector3(ow, 0.05, D), 0.001), brick, Props.at(Vector3(x, 0.025, D * 0.5)), Color(0.7, 0.7, 0.7), false)
	b.add(Kit.moulding([Vector2(0.0, -0.34), Vector2(0.022, -0.34), Vector2(0.022, -0.30), Vector2(0.045, -0.275), Vector2(0.045, -0.24), Vector2(0.075, -0.20), Vector2(0.12, -0.155), Vector2(0.175, -0.125), Vector2(0.175, -0.095),
		Vector2(0.225, -0.05), Vector2(0.24, 0.0)], BREAST_W, 1.0, 1.0), Kit.paint(Color("#e2dac8"), 0.1), Props.at(Vector3(x, h, D)), Color.WHITE, false)
	for s in [-1.0, 1.0]:      # its returns down the sides of the breast
		b.add(Kit.moulding([Vector2(0.0, -0.34), Vector2(0.022, -0.34), Vector2(0.022, -0.30), Vector2(0.045, -0.275), Vector2(0.045, -0.24), Vector2(0.075, -0.20), Vector2(0.12, -0.155), Vector2(0.175, -0.125), Vector2(0.175, -0.095),
			Vector2(0.225, -0.05), Vector2(0.24, 0.0)], D, 1.0 if s > 0.0 else 0.0, 0.0 if s > 0.0 else 1.0), Kit.paint(Color("#e2dac8"), 0.1), Transform3D(Basis(Vector3.UP, s * PI * 0.5), Vector3(x + s * BREAST_W * 0.5, h, D * 0.5)), Color.WHITE, false)
	# the grate: bars, legs, finials
	for k in 9:
		b.add(Kit.bar(0.006, 0.17, 8), iron, Props.at(Vector3(x - 0.28 + 0.07 * float(k), 0.225, D - 0.06)), Color.WHITE, false)
	for y in [0.14, 0.31]:
		b.add(Kit.bar(0.009, 0.62, 8), iron, Kit.along(Vector3(x - 0.31, y, D - 0.06), Vector3(x + 0.31, y, D - 0.06)), Color.WHITE, false)
	for s in [-1.0, 1.0]:
		b.add(Kit.lathe([Vector2(0.02, 0.05), Vector2(0.012, 0.09), Vector2(0.016, 0.2), Vector2(0.011, 0.36), Vector2(0.021, 0.39), Vector2(0.021, 0.415), Vector2(0.001, 0.44)], 12), Kit.brass(), Props.at(Vector3(x + s * 0.33, 0.0, D - 0.05)), Color.WHITE, false)
	# fire irons on a stand, split logs in a copper bin
	var tx := x + 0.74
	b.add(Kit.lathe([Vector2(0.001, 0.05), Vector2(0.08, 0.05), Vector2(0.075, 0.07), Vector2(0.012, 0.085), Vector2(0.009, 0.62), Vector2(0.02, 0.65), Vector2(0.001, 0.68)], 14), Kit.brass(), Props.at(Vector3(tx, 0.0, D + 0.3)), Color.WHITE, false)
	for k in 3:
		var a := TAU * float(k) / 3.0
		b.add(Kit.bar(0.005, 0.5, 8), iron, Props.at(Vector3(tx + 0.045 * cos(a), 0.37, D + 0.3 + 0.045 * sin(a))), Color.WHITE, false)
	b.add(Kit.lathe([Vector2(0.001, 0.05), Vector2(0.15, 0.05), Vector2(0.19, 0.2), Vector2(0.205, 0.33), Vector2(0.21, 0.335), Vector2(0.19, 0.3), Vector2(0.14, 0.09)], 22), Props.metal(Color("#8a4f2c"), 0.36), Props.at(Vector3(x - 0.8, 0.0, D + 0.32)))
	for k in 8:
		var a := float(k) * 2.4
		var r := 0.035 + 0.012 * float(k % 3)
		b.add(Kit.bar(r, 0.36, 9), Kit.wood("oak", Vector3.UP), Transform3D(Basis.from_euler(Vector3(0.22 * cos(a), a, 0.22 * sin(a))), Vector3(x - 0.8 + 0.08 * cos(a), 0.27 + 0.012 * float(k), D + 0.32 + 0.08 * sin(a))), Color(0.72, 0.66, 0.6))


# The burning part: logs and coals, three flames and the light they throw. Returns {node, light}.
static func fire(energy: float) -> Dictionary:
	var root := Node3D.new()
	root.name = "Fire"
	var em := ShaderMaterial.new()
	em.shader = EMBER
	var b := Kit.Batch.new()
	for k in 15:
		var a := float(k) * 2.399
		b.add(Kit.puff(Vector3(0.09, 0.06, 0.08) * (0.8 + 0.4 * absf(sin(a * 3.0))), 0.6, 9, 6), em, Transform3D(Basis(Vector3.UP, a), Vector3(0.24 * sin(a * 1.7), 0.15 + 0.02 * float(k % 3), 0.06 * cos(a))), Color.WHITE, false)
	for k in 3:
		var y: float = [0.21, 0.215, 0.275][k]
		var ang: float = [0.18, -0.14, 0.45][k]
		b.add(Kit.bar(0.042, 0.46, 10), em, Transform3D(Basis.from_euler(Vector3(0, ang, PI * 0.5 + 0.08 * float(k - 1))), Vector3(0.02 * float(k), y, [-0.05, 0.05, 0.0][k])), Color.WHITE, false)
	root.add_child(b.build("Logs"))
	for k in 4:
		var q := QuadMesh.new()
		q.size = Vector2([0.4, 0.3, 0.28, 0.22][k], [0.46, 0.36, 0.32, 0.4][k])
		var m := ShaderMaterial.new()
		m.shader = FLAME
		m.set_shader_parameter("seed", float(k) * 1.7 + 0.3)
		root.add_child(Props.mi(q, m, Props.at(Vector3([0.0, -0.14, 0.15, 0.04][k], 0.2 + q.size.y * 0.5, [0.0, 0.03, -0.02, 0.05][k])), false))
	var l := OmniLight3D.new()
	l.name = "Firelight"
	l.position = Vector3(0, 0.42, 0.3)
	l.light_color = Color(1.0, 0.46, 0.15)
	l.light_energy = energy
	l.omni_range = 4.2
	l.omni_attenuation = 1.6
	l.shadow_enabled = false
	l.light_specular = 0.6
	l.light_volumetric_fog_energy = 0.0
	root.add_child(l)
	return {"node": root, "light": l}


# ---------------------------------------------------------------- what moves in the room
# The clock keeps the computer's time, its pendulum swings, the fire flickers, and furniture steps aside for the camera.
class Life:
	extends Node
	var hour_hand: Node3D
	var minute_hand: Node3D
	var pendulum: Node3D
	var fire_light: Light3D
	var fire_energy := 1.0
	var movable: Array = []          # [Node3D, AABB in the room]: furniture that steps aside for the camera
	var _t := 0.0

	# Furniture that stands between the camera and the mannequin, or that the camera would be inside of, is not drawn: she can be
	# looked at from every side of a full room. Only while the camera looks towards her: the room views show everything.
	static func in_the_way(box: AABB, eye: Vector3, fwd: Vector3) -> bool:
		if box.grow(0.12).has_point(eye):
			return true
		var to := Vector3(0.0, 0.9, 0.0) - eye
		if Vector2(to.x, to.z).length() < 1.0 or fwd.dot(to.normalized()) < 0.9:
			return false
		for y in [0.05, 0.6, 1.1, 1.65]:
			for x in [-0.28, 0.0, 0.28]:
				var side := Vector3(-to.z, 0.0, to.x).normalized() * float(x)
				if box.intersects_segment(eye, Vector3(0.0, y, 0.0) + side) != null:
					return true
		return false

	func _process(dt: float) -> void:
		_t += dt
		var cam := get_viewport().get_camera_3d()
		if cam != null:
			var eye := cam.global_position
			var fwd := -cam.global_transform.basis.z
			for m in movable:
				var show := not in_the_way(m[1], eye, fwd)
				if (m[0] as Node3D).visible != show:
					(m[0] as Node3D).visible = show
		if pendulum != null:
			pendulum.rotation.z = 0.13 * sin(_t * PI)                    # a second each way
		if hour_hand != null:
			var now := Time.get_time_dict_from_system()
			var m := float(now["minute"]) + float(now["second"]) / 60.0
			minute_hand.rotation.z = -TAU * m / 60.0
			hour_hand.rotation.z = -TAU * (float(int(now["hour"]) % 12) + m / 60.0) / 12.0
		if fire_light != null:
			var f := 0.55 * sin(_t * 9.1 + 1.3 * sin(_t * 3.7)) + 0.3 * sin(_t * 17.3 + 2.0) + 0.35 * sin(_t * 2.3)
			fire_light.light_energy = fire_energy * (1.0 + 0.16 * f)
