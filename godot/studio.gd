# The tailor's fitting studio the mannequin stands in (look only): a room with a raised fitting platform and a runway, a
# lighting rig you can see, the lights that come out of it, warm practical lamps and the furniture of a tailor's shop.
# Built once by editor.gd (_build_scene); look.gd holds the environment and the quality levels. studio_house.gd builds the house
# (walls, windows, fireplace, door), studio_trade.gd the tailor's furniture and tools, studio_atelier.gd the dress forms, the desk and
# the tea table; studio_kit.gd merges their thousands of pieces into a few meshes.
#
# The rig is a classic fashion set-up, as a studio with no budget limit would light a fitting:
#   key    150 cm octabox, front left of the default camera, high (about 35 degrees above the chest), soft shadows
#   fill   a white V-flat on the other side bouncing the key back into the shadows (a weak, shadowless light)
#   rims   two tall strip boxes behind, left and right, drawing a bright edge down the shoulders, arms and legs
#   top    a small box on a boom above and behind the head (hair and shoulder light)
# Each lamp is a real light (SpotLight3D at the diffuser, inverse-square falloff) and a visible fixture whose diffuser
# glows; every lamp that is shown casts a shadow from where it stands (rims and top throw theirs towards the camera, the
# key throws its own back and to the right). The same lamps are painted into the sky that feeds the ambient light and the
# reflections (shaders/studio_sky.gdshader). Warm pendant lamps and cool window light mix with the softboxes.
#
# Coordinates: the mannequin stands at the origin with its feet on y = 0, which is the top of the platform (the
# solver's floor); the room's floor is PODIUM_H lower. +z points at the default camera.
extends RefCounted

const SKY_SHADER := preload("res://shaders/studio_sky.gdshader")
const Props = preload("res://studio_props.gd")
const Atelier = preload("res://studio_atelier.gd")
const Kit = preload("res://studio_kit.gd")
const House = preload("res://studio_house.gd")
const Trade = preload("res://studio_trade.gd")

const CENTER := Vector3(0.0, 1.1, 0.0)        # the subject's chest: lamps aim here, the sky is seen from here
const LAMP_FLOOR := 0.02                      # a lamp that is switched off keeps this share of its energy: with every spot at exactly 0 the
#                                              global illumination (SDFGI) turned the whole room black, windows and bulbs included
const SKY_GLOW := 0.3                         # a diffuser's radiance in the sky, per unit of its fixture glow

# kind: octa (octagonal softbox, size = width), strip / box (size = width, height), vflat (size = panel width, height)
# energy: SpotLight3D energy at the lamp; with inverse-square falloff the light on the subject is energy / distance^2.
const LAMPS := [
	{"id": "key", "label": "Key softbox", "kind": "octa", "pos": Vector3(-2.25, 2.35, 2.25), "aim": Vector3(0.0, 1.15, 0.0), "size": Vector2(1.5, 1.5),
		"color": Color(1.0, 0.955, 0.9), "energy": 8.0, "angle": 45.0, "soft": 0.9, "shadow": true, "glow": 5.0},
	{"id": "fill", "label": "Fill (V-flat)", "kind": "vflat", "pos": Vector3(2.55, 1.2, 1.55), "aim": Vector3(0.0, 1.0, 0.0), "size": Vector2(1.2, 2.4),
		"color": Color(1.0, 0.97, 0.94), "energy": 2.6, "angle": 75.0, "soft": 1.5, "shadow": false, "glow": 0.0},
	{"id": "rim_l", "label": "Rim light, left", "kind": "strip", "pos": Vector3(-1.95, 1.3, -2.1), "aim": Vector3(0.0, 1.05, 0.0), "size": Vector2(0.35, 1.7),
		"color": Color(0.93, 0.96, 1.0), "energy": 4.5, "angle": 32.0, "soft": 0.35, "shadow": true, "glow": 6.0},
	{"id": "rim_r", "label": "Rim light, right", "kind": "strip", "pos": Vector3(2.05, 1.3, -1.95), "aim": Vector3(0.0, 1.05, 0.0), "size": Vector2(0.35, 1.7),
		"color": Color(0.93, 0.96, 1.0), "energy": 3.8, "angle": 32.0, "soft": 0.35, "shadow": true, "glow": 6.0},
	{"id": "top", "label": "Top light", "kind": "box", "pos": Vector3(0.0, 2.95, -0.75), "aim": Vector3(0.0, 1.45, 0.0), "size": Vector2(0.6, 0.6),
		"color": Color(1.0, 0.97, 0.93), "energy": 1.2, "angle": 60.0, "soft": 0.4, "shadow": true, "glow": 4.0},
]

# Warm practical lamps (opal globes, 2700 K) and cool daylight from the windows.
const WARM := Color(1.0, 0.68, 0.38)
const DAYLIGHT := Color(0.74, 0.85, 1.0)
const PENDANTS := [
	{"pos": Vector3(-3.6, 0.0, -0.05), "energy": 1.9}, {"pos": Vector3(-3.6, 0.0, 1.45), "energy": 1.9},
	{"pos": Vector3(-2.75, 0.0, -3.0), "energy": 4.0}, {"pos": Vector3(2.75, 0.0, -3.0), "energy": 4.0},
	{"pos": Vector3(3.3, 0.0, 1.5), "energy": 2.2},
]
# openings in the walls: wall (b back z-, l left x-, r right x+, f front z+), centre along the wall, sill height above the floor, size,
# and the strength of the daylight that comes in; seat: a window seat under it, door: the shop door
const WINDOWS := [
	{"wall": "b", "at": 0.0, "sill": 0.56, "size": Vector2(2.4, 2.5), "day": 1.5, "seat": true},
	{"wall": "l", "at": 0.65, "sill": 1.12, "size": Vector2(2.2, 1.95), "day": 1.1}, {"wall": "l", "at": 3.65, "sill": 1.12, "size": Vector2(1.0, 1.95), "day": 0.6},
	{"wall": "f", "at": -2.5, "sill": 1.12, "size": Vector2(1.2, 1.95), "day": 0.8}, {"wall": "f", "at": 2.5, "sill": 1.12, "size": Vector2(1.2, 1.95), "day": 0.8},
	{"wall": "f", "at": 0.0, "sill": 0.0, "size": Vector2(1.16, 2.3), "day": 0.9, "door": true},
]
const FIRE_AT := -1.28          # m, the fireplace's middle along the right wall (z)

# the room: panelled and papered walls, a parquet floor; the platform stands PODIUM_H above the floor, its top at y = 0
const ROOM_X := 4.8             # m, half width (x)
const ROOM_Z := 4.8             # m, half depth (z)
const CEIL_Y := 3.6             # m, ceiling height above the platform top
const PODIUM_H := 0.18          # m
const PODIUM := Vector2(1.8, 1.8)
const RUNWAY_W := 1.1
const RUNWAY_END := 3.45        # m, front edge of the runway on z
const FLOOR_Y := -PODIUM_H      # the room's floor
const MIRROR_POS := Vector3(-3.35, FLOOR_Y, -1.55)    # the three-panel fitting mirror, turned towards the platform
const TABLE_POS := Vector3(-3.72, FLOOR_Y, 0.65)      # the cutting bench under the left window

const METAL := Color("#1b1c1e")
const FABRIC := Color("#0f0f10")


# Builds everything under `parent`. Returns {lights: {id: SpotLight3D}, key: SpotLight3D, sky: Sky, fixtures: [Node3D],
# practicals: [Light3D], root: Node3D}.
static func build(parent: Node3D) -> Dictionary:
	var root := Node3D.new()
	root.name = "Studio"
	parent.add_child(root)
	root.add_child(House.shell(room(), WINDOWS))
	root.add_child(platform())
	var practicals := []
	root.add_child(furnish(practicals))
	root.add_child(House.street(room()))
	root.add_child(House.sun())
	root.add_child(House.motes())
	var lights := {}
	var fixtures := []
	var fixture_of := {}
	for lamp in LAMPS:
		var l := spot(lamp)
		root.add_child(l)
		lights[lamp["id"]] = l
		var fx := fixture(lamp)
		root.add_child(fx)
		fixtures.append(fx)
		fixture_of[lamp["id"]] = fx
	# only the sun shows in the haze: the softboxes would draw cones of light in the air round the mannequin
	for n in root.find_children("*", "Light3D", true, false):
		if n.name != "Sun":
			(n as Light3D).light_volumetric_fog_energy = 0.0
	return {"root": root, "lights": lights, "key": lights["key"], "sky": sky(), "fixtures": fixtures, "fixture_of": fixture_of, "practicals": practicals}


# Switches one lamp on or off, so that the picture shows it: its light (down to LAMP_FLOOR of its energy), the glow of its
# diffuser, and its share of the studio sky (the ambient light and the reflections).
static func set_lamp(st: Dictionary, id: String, on: bool) -> void:
	for i in LAMPS.size():
		var lamp: Dictionary = LAMPS[i]
		if String(lamp["id"]) != id:
			continue
		var k := 1.0 if on else LAMP_FLOOR
		(st["lights"][id] as Light3D).light_energy = float(lamp["energy"]) * k
		var fx := (st["fixture_of"] as Dictionary).get(id) as Node3D
		if fx != null and fx.has_meta("glow_mat"):
			(fx.get_meta("glow_mat") as StandardMaterial3D).emission_energy_multiplier = float(lamp["glow"]) * (1.0 if on else 0.0)
		var sky_res := st.get("sky") as Sky
		if sky_res != null and sky_res.sky_material is ShaderMaterial and sky_res.has_meta("lamp_col0"):
			var base: PackedVector3Array = sky_res.get_meta("lamp_col0")
			var cols := base.duplicate()
			var m := sky_res.sky_material as ShaderMaterial
			var now = m.get_shader_parameter("lamp_col")
			if now is PackedVector3Array:
				cols = (now as PackedVector3Array).duplicate()
			cols[i] = base[i] * k
			m.set_shader_parameter("lamp_col", cols)
		return


# The light itself: a spot at the diffuser's centre, aimed at the subject.
static func spot(lamp: Dictionary) -> SpotLight3D:
	var l := SpotLight3D.new()
	l.name = "Light_" + String(lamp["id"])
	var pos: Vector3 = lamp["pos"]
	var aim: Vector3 = lamp["aim"]
	l.transform = Transform3D(Basis.looking_at(aim - pos, Vector3.UP), pos)
	l.light_color = lamp["color"]
	l.light_energy = float(lamp["energy"])
	l.spot_range = 14.0
	l.spot_attenuation = 2.0                      # inverse square: the floor and walls fall off as in a real studio
	l.spot_angle = float(lamp["angle"])
	# The beam covers the subject and the floor round it, no more: the shadow map spans the beam, and a 140 degree beam
	# spread the key's shadow texels too thin (its shadow edge ran a few cm into the lit side). A slow falloff to the
	# edge hides where the beam ends, as a softbox's light has no edge.
	l.spot_angle_attenuation = 2.2
	l.light_size = float(lamp["soft"])            # soft shadows (Forward+), as from a diffuser this wide
	l.light_specular = 0.6
	l.shadow_enabled = bool(lamp["shadow"])
	# the body mesh is coarse on the limbs (edges up to 2.5 cm): with less normal bias its flat faces shadow themselves
	# near the terminator, which drew dark lines down the legs and the cheeks
	l.shadow_bias = 0.06
	l.shadow_normal_bias = 3.0
	l.shadow_blur = 2.5                            # wide filter
	return l


# A sky that is the studio seen from the subject (ambient and reflections only).
static func sky() -> Sky:
	var s := Sky.new()
	var m := ShaderMaterial.new()
	m.shader = SKY_SHADER
	var dirs := PackedVector3Array()
	var ups := PackedVector3Array()
	var halves := PackedVector3Array()
	var cols := PackedVector3Array()
	for lamp in LAMPS:
		var pos: Vector3 = lamp["pos"]
		var to := pos - CENTER
		var dist := to.length()
		var f := to / dist
		var up := (Vector3.UP - f * f.dot(Vector3.UP)).normalized()
		var sz: Vector2 = lamp["size"]
		var kind := String(lamp["kind"])
		dirs.append(f)
		ups.append(up)
		halves.append(Vector3(0.5 * sz.x / dist, 0.5 * sz.y / dist, 1.0 if kind == "octa" else 0.0))
		# radiance of the diffuser: its glow, or for the V-flat the key's light bounced off white paint
		var c: Color = lamp["color"]
		var rad := SKY_GLOW * float(lamp["glow"]) if kind != "vflat" else 0.25
		cols.append(Vector3(c.r, c.g, c.b) * rad)
	m.set_shader_parameter("lamp_n", LAMPS.size())
	m.set_shader_parameter("lamp_dir", dirs)
	m.set_shader_parameter("lamp_up", ups)
	m.set_shader_parameter("lamp_half", halves)
	m.set_shader_parameter("lamp_col", cols)
	s.set_meta("lamp_col0", cols)
	s.sky_material = m
	s.radiance_size = Sky.RADIANCE_SIZE_256
	s.process_mode = Sky.PROCESS_MODE_QUALITY
	return s


# ---------------------------------------------------------------- the room
static func room() -> Dictionary:
	return {"x": ROOM_X, "z": ROOM_Z, "floor": FLOOR_Y, "top": CEIL_Y}


# The fitting platform and the runway that leads to it: mahogany sides, a brass nosing, a dark wool top.
static func platform() -> Node3D:
	var root := Node3D.new()
	root.name = "Platform"
	var side := Props.world_surf(3, {"col_a": Color("#2f1810"), "col_b": Color("#54291a"), "col_c": Color("#8a7a66"), "wear": 0.6, "dust": 0.4, "grain_axis": Vector3(1, 0, 0), "seed": 3.0})
	var felt := Props.world_surf(2, {"col_a": Color("#25282a"), "col_b": Color("#3c3f40"), "col_c": Color("#5a5e62"), "wear": 0.7, "dust": 0.4})
	var ph := PODIUM_H
	# platform: bottom at the floor, top at y = 0, 2.5 cm bevel
	root.add_child(Props.mi(Props.rounded_slab(PODIUM.x, PODIUM.y, ph, 0.025, 0.06, FLOOR_Y, 0), side))
	root.add_child(Props.mi(Props.rounded_slab(PODIUM.x, PODIUM.y, ph, 0.025, 0.06, FLOOR_Y, 1), felt))
	# runway: from inside the platform to RUNWAY_END, its top 3 mm lower (no z-fighting, and a believable seam)
	var rl := RUNWAY_END - 0.5
	var r_off := Transform3D(Basis(), Vector3(0.0, -0.003, 0.5 + rl * 0.5))
	root.add_child(Props.mi(Props.rounded_slab(RUNWAY_W, rl, ph, 0.02, 0.04, FLOOR_Y, 0), side, r_off))
	root.add_child(Props.mi(Props.rounded_slab(RUNWAY_W, rl, ph, 0.02, 0.04, FLOOR_Y, 1), felt, r_off))
	# a step at the front of the runway
	var st := Transform3D(Basis(), Vector3(0.0, 0.0, RUNWAY_END + 0.15))
	root.add_child(Props.mi(Props.rounded_slab(RUNWAY_W, 0.34, ph * 0.5, 0.015, 0.03, FLOOR_Y, 0), side, st))
	root.add_child(Props.mi(Props.rounded_slab(RUNWAY_W, 0.34, ph * 0.5, 0.015, 0.03, FLOOR_Y, 1), felt, st))
	# brass along the edges, a plinth at the foot
	var b := Kit.Batch.new()
	var hx := PODIUM.x * 0.5
	var hz := PODIUM.y * 0.5
	var rx := RUNWAY_W * 0.5
	for q in [[Vector3(-hx, 0, -hz + 0.06), Vector3(-hx, 0, hz - 0.06)], [Vector3(hx, 0, -hz + 0.06), Vector3(hx, 0, hz - 0.06)], [Vector3(-hx + 0.06, 0, -hz), Vector3(hx - 0.06, 0, -hz)],
			[Vector3(-hx + 0.06, 0, hz), Vector3(-rx - 0.005, 0, hz)], [Vector3(rx + 0.005, 0, hz), Vector3(hx - 0.06, 0, hz)],
			[Vector3(-rx, 0, hz), Vector3(-rx, 0, RUNWAY_END - 0.04)], [Vector3(rx, 0, hz), Vector3(rx, 0, RUNWAY_END - 0.04)], [Vector3(-rx + 0.04, 0, RUNWAY_END), Vector3(rx - 0.04, 0, RUNWAY_END)]]:
		var a: Vector3 = q[0]
		var c: Vector3 = q[1]
		var s := Vector3(0.007, 0.014, a.distance_to(c)) if absf(a.x - c.x) < 1.0e-4 else Vector3(a.distance_to(c), 0.014, 0.007)
		b.add(Kit.rbox(s, 0.003), Kit.brass(), Props.at((a + c) * 0.5 + Vector3(0, -0.034, 0)), Color.WHITE, false)
		var pl := Vector3(0.024, 0.04, s.z + 0.02) if s.z > s.x else Vector3(s.x + 0.02, 0.04, 0.024)
		Kit.board(b, "mahogany", pl, (a + c) * 0.5 + Vector3(0, FLOOR_Y + 0.02, 0), Vector3.ZERO, 0.009, false)
	root.add_child(b.build("Trim"))
	return root


# The furniture round the platform, each piece one merged node. Back wall: cloth on shelves either side of a tall window with a seat
# in it. Left wall: the pressing bench under the card patterns, the fitting mirror, the cutting bench under its own window. Right
# wall: finished coats, the fireplace, the sewing machine under the wall of thread, the desk. Front: the shop door, a leather chair
# and the tea table for whoever is waiting.
static func furnish(practicals: Array) -> Node3D:
	var root := Node3D.new()
	root.name = "Furniture"
	var rng := RandomNumberGenerator.new()
	rng.seed = 20261222
	var fy := FLOOR_Y
	var rm := room()
	var back := House.wall_frame("b", rm)
	var left := House.wall_frame("l", rm)
	var right := House.wall_frame("r", rm)
	var front := House.wall_frame("f", rm)
	var put := func(piece: String, base: Transform3D, f: Callable) -> void:
		var b := Kit.Batch.new()
		b.base = base
		f.call(b)
		root.add_child(b.build(piece))

	root.add_child(Atelier.rug(5.4, 3.9, fy + 0.007))
	root.get_child(0).position.z = 0.5
	put.call("RugFringe", Transform3D(Basis(), Vector3(0, fy, 0.5)), func(b: Kit.Batch) -> void: Atelier.rug_fringe(b, 5.4, 3.9))

	# windows and the door, with the curtains
	for w in WINDOWS:
		var wl := String(w["wall"])
		var sz: Vector2 = w["size"]
		var x := House.local_x(wl, w["at"])
		var fr := House.wall_frame(wl, rm)
		if w.has("door"):
			put.call("Door", fr, func(b: Kit.Batch) -> void: House.door(b, x, sz.x, sz.y))
		else:
			put.call("Window", fr, func(b: Kit.Batch) -> void: House.window(b, x, w["sill"], sz, w.has("seat"), float(w["at"])))
		# the sky's light: a cool shadowless lamp just inside the glass (the sun is a lamp of its own)
		var dl := OmniLight3D.new()
		dl.name = "Daylight"
		dl.light_color = DAYLIGHT
		dl.light_energy = float(w["day"])
		dl.omni_range = 6.0
		dl.omni_attenuation = 1.8
		dl.shadow_enabled = false
		dl.light_specular = 0.25
		dl.position = fr * Vector3(x, float(w["sill"]) + sz.y * 0.55, 0.55)
		root.add_child(dl)
		practicals.append(dl)

	# back wall
	put.call("ClothWallLeft", back * Props.at(Vector3(-3.3, 0, 0)), func(b: Kit.Batch) -> void: Trade.cloth_wall(b, 2.66, rng, 0))
	put.call("ClothWallRight", back * Props.at(Vector3(3.3, 0, 0)), func(b: Kit.Batch) -> void: Trade.cloth_wall(b, 2.66, rng, 24))
	put.call("Ladder", back * Props.at(Vector3(-2.72, 0, Trade.DEPTH + 0.09)), func(b: Kit.Batch) -> void: Trade.ladder(b, 2.84, 0.72))
	put.call("Sign", back * Props.at(Vector3(0, 3.36, 0.03)), func(b: Kit.Batch) -> void:
		Kit.board(b, "ebony", Vector3(1.5, 0.27, 0.03), Vector3.ZERO, Vector3.ZERO, 0.01, false)
		b.add(Kit.quad(1.3, 0.21, Rect2(0.05, 0.155, 0.9, 0.29)), Kit.decor("sign.png", {"cut_out": true, "metal": 0.6, "rough": 0.38}), Props.at(Vector3(0, 0, 0.0165)), Color(1.2, 1.15, 1.05), false))
	put.call("Bolts", Transform3D(Basis(), Vector3(1.72, fy, -4.1)), func(b: Kit.Batch) -> void: Trade.basket(b, rng))

	# left wall
	put.call("Patterns", left * Props.at(Vector3(2.65, 0, 0)), func(b: Kit.Batch) -> void: Trade.pattern_rail(b, 2.9, 2.78, rng))
	put.call("PressingBench", left * Props.at(Vector3(3.2, 0, 0.36)), func(b: Kit.Batch) -> void: Trade.pressing(b, rng))
	put.call("CuttingBench", Transform3D(Basis(Vector3.UP, PI * 0.5), TABLE_POS), func(b: Kit.Batch) -> void: Trade.bench(b, rng))
	put.call("BenchChair", Transform3D(Basis(Vector3.UP, -PI * 0.5 - 0.4), Vector3(-2.72, fy, 1.45)), func(b: Kit.Batch) -> void: Trade.bentwood(b))
	put.call("Scraps", Transform3D(Basis(), Vector3(-2.95, fy, 0.7)), func(b: Kit.Batch) -> void: Trade.scraps(b, Vector2(0.45, 1.3), 34, rng))
	put.call("Rolls", Transform3D(Basis(), Vector3(-4.45, fy, 2.5)), func(b: Kit.Batch) -> void: Trade.basket(b, rng))
	# the fitting mirror, turned towards the platform, with lipstick smeared on its middle panel
	var mr := Props.mirror3()
	var mp := MIRROR_POS
	mr.transform = Transform3D(Basis(Vector3.UP, atan2(-mp.x, -mp.z)), mp)
	mr.name = "Mirror"
	mr.add_child(Atelier.smear(0.52, 1.64, Vector3(0.0, 0.08 + 1.75 * 0.5, 0.0145), 3.0))
	root.add_child(mr)

	# right wall
	var life := House.Life.new()
	life.name = "Life"
	root.add_child(life)
	put.call("CoatRail", right * Props.at(Vector3(-3.3, 0, 0.02)), func(b: Kit.Batch) -> void: Trade.coat_rail(b, 1.7, rng))
	var hands := {}
	var hearth := right * Props.at(Vector3(FIRE_AT, 0, 0))
	put.call("Fireplace", right, func(b: Kit.Batch) -> void:
		House.fireplace(b, FIRE_AT, CEIL_Y - fy)
		b.base = hearth
		hands.merge(Trade.mantel(b, 1.1225, House.BREAST_D + 0.12, rng))
		Trade.framed(b, 6, 0.92, Vector3(0, 2.13, House.BREAST_D), true)
		for s in [-1.0, 1.0]:
			Trade.sconce(b, Vector3(s * 0.68, 1.95, House.BREAST_D)))
	for k in hands:
		(hands[k] as Node3D).transform = hearth * (hands[k] as Node3D).transform
		root.add_child(hands[k])
	# the clock's parts turn about their own z: a pivot node holds them in the wall's frame
	life.hour_hand = _spindle(root, hands["hour"])
	life.minute_hand = _spindle(root, hands["minute"])
	life.pendulum = _spindle(root, hands["pendulum"])
	var fire := House.fire(2.4)
	(fire["node"] as Node3D).transform = hearth * Props.at(Vector3(0, 0, House.BREAST_D - 0.17))
	root.add_child(fire["node"])
	life.fire_light = fire["light"]
	life.fire_energy = 2.4
	practicals.append(fire["light"])
	var sl := OmniLight3D.new()      # the two sconces and the candles, as one lamp
	sl.name = "Practical"
	sl.light_color = WARM
	sl.light_energy = 1.3
	sl.omni_range = 4.0
	sl.omni_attenuation = 1.8
	sl.light_specular = 0.3
	sl.position = hearth * Vector3(0, 2.0, House.BREAST_D + 0.45)
	root.add_child(sl)
	practicals.append(sl)
	put.call("ThreadWall", right * Props.at(Vector3(1.4, 0, 0)), func(b: Kit.Batch) -> void:
		Trade.thread_wall(b, 1.62, 1.12, 1.24, rng)
		Trade.framed(b, 4, 0.5, Vector3(1.12, 1.72, 0))
		Trade.framed(b, 1, 0.5, Vector3(1.12, 2.36, 0)))
	put.call("Machine", right * Props.at(Vector3(1.4, 0, 0.36)), func(b: Kit.Batch) -> void: Trade.treadle(b, rng))
	put.call("MachineChair", Transform3D(Basis(Vector3.UP, PI * 0.5 + 0.3), Vector3(3.72, fy, 1.3)), func(b: Kit.Batch) -> void: Trade.bentwood(b))
	# the desk (a lamp, make-up, a lipstick-smeared hand mirror), its chair, a shelf of ledgers and pictures over it
	var dk := Atelier.desk(rng)
	dk.transform = Transform3D(Basis(Vector3.UP, -PI * 0.5), Vector3(4.4, fy, 3.55))
	root.add_child(dk)
	put.call("DeskChair", Transform3D(Basis(Vector3.UP, PI * 0.5 - 0.35), Vector3(3.55, fy, 3.65)), func(b: Kit.Batch) -> void: Trade.bentwood(b))
	put.call("DeskWall", right * Props.at(Vector3(3.55, 0, 0)), func(b: Kit.Batch) -> void:
		Trade.shelf(b, 1.5, 1.72)
		Trade.books(b, 0.92, Vector3(-0.24, 1.733, 0.015), rng)
		Trade.hat_box(b, Vector3(0.52, 1.733, 0.125), 0.11, 0.15, Color("#6a2a26"))
		Trade.framed(b, 0, 0.56, Vector3(-0.5, 2.42, 0))
		Trade.framed(b, 2, 0.56, Vector3(0.04, 2.42, 0), true)
		Trade.framed(b, 5, 0.56, Vector3(0.58, 2.42, 0)))

	# dress forms in half-made garments, either side of the window and by the fire
	var kinds := ["blouse", "pants", "bare"]
	var at := [Vector3(1.75, fy, -2.95), Vector3(-1.62, fy, -3.2), Vector3(3.15, fy, -2.35)]
	for k in 3:
		var df := Atelier.dead_form(kinds[k], rng)
		df.transform = Transform3D(Basis(Vector3.UP, [-0.45, 0.4, -0.95][k]), at[k])
		df.name = "Form%d" % k
		root.add_child(df)

	# by the door: a chair for the customer, tea, a lamp, a coat stand
	put.call("Armchair", Transform3D(Basis(Vector3.UP, atan2(3.45, -3.2)), Vector3(-3.45, fy, 3.3)), func(b: Kit.Batch) -> void: Trade.armchair(b))
	var tea := Atelier.tea_corner()
	tea.name = "Tea"
	tea.position = Vector3(-2.55, fy, 3.85)
	root.add_child(tea)
	put.call("FloorLamp", Transform3D(Basis(), Vector3(-4.3, fy, 3.15)), func(b: Kit.Batch) -> void: Trade.floor_lamp(b, 1.55))
	var fl := OmniLight3D.new()
	fl.name = "Practical"
	fl.light_color = WARM
	fl.light_energy = 1.5
	fl.omni_range = 4.0
	fl.omni_attenuation = 1.8
	fl.light_specular = 0.3
	fl.position = Vector3(-4.2, fy + 1.6, 3.2)
	root.add_child(fl)
	practicals.append(fl)
	put.call("CoatStand", Transform3D(Basis(Vector3.UP, 0.3), Vector3(3.5, fy, 4.42)), func(b: Kit.Batch) -> void: Trade.coat_stand(b, rng))

	# the opal globes
	var pi := 0
	for pd in PENDANTS:
		var drop := 0.72 + 0.1 * float(pi % 2)
		var pnd := Props.pendant(drop, WARM, float(pd["energy"]), float(pi))
		var pp: Vector3 = pd["pos"]
		(pnd["node"] as Node3D).position = Vector3(pp.x, CEIL_Y - drop, pp.z)
		root.add_child(pnd["node"])
		practicals.append(pnd["light"])
		pi += 1
	for nm in ["Ladder", "Bolts", "BenchChair", "Rolls", "MachineChair", "DeskChair", "Armchair", "FloorLamp", "CoatStand", "Form0", "Form1", "Form2", "Tea", "Mirror"]:
		var piece := root.get_node(nm) as Node3D
		life.movable.append([piece, bounds(piece)])
	return root


# The box that holds everything under a node that is not yet in the tree, in the frame of the node's parent.
static func bounds(n: Node3D, xf := Transform3D.IDENTITY) -> AABB:
	var t := xf * n.transform
	var out := AABB()
	if n is MeshInstance3D and (n as MeshInstance3D).mesh != null:
		out = t * (n as MeshInstance3D).mesh.get_aabb()
	for c in n.get_children():
		if c is Node3D:
			var k := bounds(c, t)
			if k.size != Vector3.ZERO:
				out = k if out.size == Vector3.ZERO else out.merge(k)
	return out


# Puts `n` under a pivot that keeps its place and heading, so that n.rotation.z turns it on the clock's face.
static func _spindle(root: Node3D, n: Node3D) -> Node3D:
	var p := Node3D.new()
	p.transform = n.transform
	root.remove_child(n)
	n.transform = Transform3D.IDENTITY
	p.add_child(n)
	root.add_child(p)
	return n


# ---------------------------------------------------------------- camera containment
# The orbit camera lives inside the room. How far from `pivot` can it go along the unit vector `dir` before it meets a
# wall, the floor or the ceiling (keeping `margin` away)?
const FIXED := [
	AABB(Vector3(-4.7, FLOOR_Y, -4.8), Vector3(2.8, 3.3, 0.5)), AABB(Vector3(1.9, FLOOR_Y, -4.8), Vector3(2.8, 3.3, 0.5)),        # the cloth walls
	AABB(Vector3(-4.7, FLOOR_Y, -4.8), Vector3(2.8, 0.9, 0.66)), AABB(Vector3(1.9, FLOOR_Y, -4.8), Vector3(2.8, 0.9, 0.66)),      # their counters
	AABB(Vector3(4.2, FLOOR_Y, -4.2), Vector3(0.6, 2.4, 1.75)),                                                                  # the coat rail
	AABB(Vector3(4.44, FLOOR_Y, FIRE_AT - 0.95), Vector3(0.36, 3.78, 1.9)), AABB(Vector3(4.15, FLOOR_Y, FIRE_AT - 0.9), Vector3(0.65, 1.55, 1.8)),   # chimney, mantel
	AABB(Vector3(-4.3, FLOOR_Y, -0.65), Vector3(1.15, 0.94, 2.6)), AABB(Vector3(4.2, FLOOR_Y, 0.85), Vector3(0.6, 1.3, 1.1)),      # the cutting bench, the machine
	AABB(Vector3(4.0, FLOOR_Y, 2.85), Vector3(0.8, 1.3, 1.4)),                                                                   # the desk
]

static func max_orbit_dist(pivot: Vector3, dir: Vector3, margin := 0.35) -> float:
	var t := 1.0e9
	var lo := Vector3(-ROOM_X + margin, FLOOR_Y + margin, -ROOM_Z + margin)
	var hi := Vector3(ROOM_X - margin, CEIL_Y - margin, ROOM_Z - margin)
	for a in 3:
		if absf(dir[a]) < 1.0e-5:
			continue
		t = minf(t, ((hi[a] if dir[a] > 0.0 else lo[a]) - pivot[a]) / dir[a])
	# what is built in stops it too (loose furniture steps aside instead: House.Life)
	for box in FIXED:
		var g: AABB = (box as AABB).grow(margin * 0.6)
		if g.has_point(pivot):
			continue
		var hit: Variant = g.intersects_segment(pivot, pivot + dir * t)
		if hit != null:
			t = minf(t, pivot.distance_to(hit))
	return maxf(t, 0.3)


# A camera at `pos` looking at `tgt` with vertical field of view `fov` (degrees), pulled in along its line of sight until it
# is inside the room, with the field of view widened so that the framing at the target stays the same. {pos, fov}.
static func fit_camera(pos: Vector3, tgt: Vector3, fov: float) -> Dictionary:
	var d := pos - tgt
	var len := d.length()
	if len < 1.0e-4:
		return {"pos": pos, "fov": fov}
	var t := minf(len, max_orbit_dist(tgt, d / len))
	if t >= len - 1.0e-4:
		return {"pos": pos, "fov": fov}
	var k := t / len
	return {"pos": tgt + d * k, "fov": rad_to_deg(2.0 * atan(tan(deg_to_rad(fov) * 0.5) / k))}


# ---------------------------------------------------------------- fixtures
static func _mat(c: Color, rough: float, metal: float = 0.0) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = c
	m.roughness = rough
	m.metallic = metal
	# the orbiting camera can come close to a stand: fade it out instead of clipping through it
	m.distance_fade_mode = BaseMaterial3D.DISTANCE_FADE_PIXEL_DITHER
	m.distance_fade_min_distance = 0.35
	m.distance_fade_max_distance = 1.1
	return m


static func _glow_mat(c: Color, energy: float) -> StandardMaterial3D:
	var m := _mat(Color(0.9, 0.9, 0.9), 1.0)
	m.emission_enabled = true
	m.emission = c
	m.emission_energy_multiplier = energy
	return m


static func _part(mesh: Mesh, mat: Material, xf: Transform3D, shadow := false) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	mi.material_override = mat
	mi.transform = xf
	# fixtures stand outside the beams: only the V-flat's boards cast shadows (they catch the key's shadow of the mannequin)
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON if shadow else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	return mi


static func _cyl(r_top: float, r_bot: float, h: float, segs: int = 12) -> CylinderMesh:
	var c := CylinderMesh.new()
	c.top_radius = r_top
	c.bottom_radius = r_bot
	c.height = h
	c.radial_segments = segs
	c.rings = 1
	return c


static func _box(s: Vector3) -> BoxMesh:
	var b := BoxMesh.new()
	b.size = s
	return b


# A light stand from the floor to `top`: a pole and three legs.
static func _stand(root: Node3D, top: Vector3, metal: Material) -> void:
	var base := Vector3(top.x, FLOOR_Y, top.z)
	var h := maxf(0.2, top.y - FLOOR_Y - 0.05)
	root.add_child(_part(_cyl(0.014, 0.019, h, 10), metal, Transform3D(Basis(), base + Vector3(0, h * 0.5, 0)), false))
	for k in 3:
		var a := TAU * float(k) / 3.0 + 0.4
		var foot := base + Vector3(cos(a) * 0.5, 0.0, sin(a) * 0.5)
		var hip := base + Vector3(0.0, 0.55, 0.0)
		var mid := (foot + hip) * 0.5
		var len := foot.distance_to(hip)
		var up := (hip - foot).normalized()
		var bx := Basis(up.cross(Vector3.FORWARD).normalized() if absf(up.dot(Vector3.FORWARD)) < 0.99 else Vector3.RIGHT, up, Vector3.ZERO)
		bx.z = bx.x.cross(bx.y).normalized()
		root.add_child(_part(_cyl(0.01, 0.01, len, 8), metal, Transform3D(bx, mid), false))


static func fixture(lamp: Dictionary) -> Node3D:
	var root := Node3D.new()
	root.name = "Fixture_" + String(lamp["id"])
	var pos: Vector3 = lamp["pos"]
	var aim: Vector3 = lamp["aim"]
	var sz: Vector2 = lamp["size"]
	var kind := String(lamp["kind"])
	var metal := _mat(METAL, 0.45, 0.6)
	var fabric := _mat(FABRIC, 0.9)
	var glow := _glow_mat(lamp["color"], float(lamp["glow"]))
	root.set_meta("glow_mat", glow)   # set_lamp() turns the diffuser's glow off with the lamp
	# the head: -z points at the subject
	var head := Node3D.new()
	head.transform = Transform3D(Basis.looking_at(aim - pos, Vector3.UP), pos)
	root.add_child(head)
	match kind:
		"octa":
			var depth := 0.5
			# shell: an eight-sided cone from the speed ring (back) to the diffuser (front)
			var shell := _cyl(0.1, 0.5 * sz.x / 0.9238795, depth, 8)
			head.add_child(_part(shell, fabric, Transform3D(Basis(Vector3.RIGHT, PI * 0.5), Vector3(0, 0, depth * 0.5))))
			var face := _cyl(0.5 * sz.x / 0.9238795 - 0.02, 0.5 * sz.x / 0.9238795 - 0.02, 0.01, 8)
			head.add_child(_part(face, glow, Transform3D(Basis(Vector3.RIGHT, PI * 0.5), Vector3(0, 0, -0.006)), false))
			# speed ring and strobe head behind it
			head.add_child(_part(_cyl(0.075, 0.075, 0.28, 16), metal, Transform3D(Basis(Vector3.RIGHT, PI * 0.5), Vector3(0, 0, depth + 0.14))))
			_stand(root, pos + (pos - aim).normalized() * 0.65 - Vector3(0, 0.25, 0), metal)
		"strip", "box":
			var depth := 0.35 if kind == "strip" else 0.3
			head.add_child(_part(_box(Vector3(sz.x + 0.04, sz.y + 0.04, depth)), fabric, Transform3D(Basis(), Vector3(0, 0, depth * 0.5))))
			var q := QuadMesh.new()
			q.size = sz
			# QuadMesh faces +z; turn it to face the subject (-z)
			head.add_child(_part(q, glow, Transform3D(Basis(Vector3.UP, PI), Vector3(0, 0, -0.004)), false))
			head.add_child(_part(_cyl(0.07, 0.07, 0.22, 16), metal, Transform3D(Basis(Vector3.RIGHT, PI * 0.5), Vector3(0, 0, depth + 0.11))))
			if kind == "strip":
				_stand(root, Vector3(pos.x, pos.y - sz.y * 0.5 - 0.05, pos.z) + (pos - aim).normalized() * 0.15, metal)
			else:
				# boom: a horizontal arm from a stand further back
				var back := pos + Vector3(0.0, 0.0, -1.4)
				_stand(root, back, metal)
				var arm_len := back.distance_to(pos + Vector3(0, 0.15, 0))
				var dir := (pos + Vector3(0, 0.15, 0) - back).normalized()
				var bx := Basis.looking_at(dir, Vector3.UP) * Basis(Vector3.RIGHT, PI * 0.5)
				root.add_child(_part(_cyl(0.015, 0.015, arm_len, 10), metal, Transform3D(bx, (back + pos + Vector3(0, 0.15, 0)) * 0.5), false))
				root.add_child(_part(_cyl(0.06, 0.06, 0.25, 12), metal, Transform3D(Basis(), back + (back - pos).normalized() * 0.4 + Vector3(0, 0.05, 0)), false))
		"vflat":
			# two white boards hinged at 90 degrees, open towards the subject, standing on the floor
			var white := _mat(Color("#ecebe8"), 0.95)
			var to := (aim - pos)
			to.y = 0.0
			to = to.normalized()
			var hinge := Vector3(pos.x, FLOOR_Y, pos.z) - to * 0.45
			for side in [-1.0, 1.0]:
				var leaf_dir := to.rotated(Vector3.UP, side * PI * 0.25)
				var c := hinge + leaf_dir * sz.x * 0.5 + Vector3(0, sz.y * 0.5, 0)
				var bx := Basis(leaf_dir, Vector3.UP, leaf_dir.cross(Vector3.UP))
				root.add_child(_part(_box(Vector3(sz.x, sz.y, 0.05)), white, Transform3D(bx, c), true))
	return root
