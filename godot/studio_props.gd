# The tailor's studio's furniture and props (studio.gd places them): meshes built in code, surfaces from
# shaders/studio_surface.gdshader. Look only. Nothing here reaches the solver, the collision body or a test number.
# Conventions: metres, y up, +z towards the default camera. Each builder returns a Node3D with its origin on the floor
# under the object's centre (or at its anchor), so studio.gd only has to position and turn it.
extends RefCounted

const SURF := preload("res://shaders/studio_surface.gdshader")

static var _cache := {}


# ---------------------------------------------------------------- materials
# kind: see studio_surface.gdshader. p: uniform name -> value (col_a, col_b, col_c, scale, wear, dust, seed, pattern, ...).
# Props pattern in object space (use_world false) unless the caller says otherwise.
static func surf(kind: int, p: Dictionary = {}) -> ShaderMaterial:
	var key := str(kind) + str(p)
	if _cache.has(key):
		return _cache[key]
	var m := ShaderMaterial.new()
	m.shader = SURF
	m.set_shader_parameter("kind", kind)
	m.set_shader_parameter("use_world", false)
	for k in p.keys():
		m.set_shader_parameter(k, p[k])
	_cache[key] = m
	return m


static func world_surf(kind: int, p: Dictionary = {}) -> ShaderMaterial:
	var q := p.duplicate()
	q["use_world"] = true
	return surf(kind, q)


static func metal(c: Color, rough: float, metallic: float = 1.0) -> StandardMaterial3D:
	var key := "m" + str(c) + str(rough) + str(metallic)
	if _cache.has(key):
		return _cache[key]
	var m := StandardMaterial3D.new()
	m.albedo_color = c
	m.metallic = metallic
	m.roughness = rough
	_cache[key] = m
	return m


static func glow(c: Color, energy: float) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = c * 0.25
	m.roughness = 0.9
	m.emission_enabled = true
	m.emission = c
	m.emission_energy_multiplier = energy
	return m


static func mi(mesh: Mesh, mat: Material, xf: Transform3D = Transform3D.IDENTITY, shadow := true) -> MeshInstance3D:
	var n := MeshInstance3D.new()
	n.mesh = mesh
	n.material_override = mat
	n.transform = xf
	n.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON if shadow else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	return n


static func box(s: Vector3) -> BoxMesh:
	var b := BoxMesh.new()
	b.size = s
	return b


static func cyl(r_top: float, r_bot: float, h: float, segs: int = 24) -> CylinderMesh:
	var c := CylinderMesh.new()
	c.top_radius = r_top
	c.bottom_radius = r_bot
	c.height = h
	c.radial_segments = segs
	c.rings = 1
	return c


static func at(p: Vector3, rot_y_deg := 0.0) -> Transform3D:
	return Transform3D(Basis(Vector3.UP, deg_to_rad(rot_y_deg)), p)


# a box between two points, `w` wide in the plane perpendicular to the segment (rails, struts, legs)
static func strut(a: Vector3, b: Vector3, w: float, mat: Material, shadow := true) -> MeshInstance3D:
	var d := b - a
	var len := d.length()
	var up := d / len
	var ref := Vector3.RIGHT if absf(up.x) < 0.9 else Vector3.FORWARD
	var x := up.cross(ref).normalized()
	var z := x.cross(up)
	var bm := box(Vector3(w, len, w))
	return mi(bm, mat, Transform3D(Basis(x, up, z), (a + b) * 0.5), shadow)


static func rod(a: Vector3, b: Vector3, r: float, mat: Material, shadow := true) -> MeshInstance3D:
	var d := b - a
	var len := d.length()
	var up := d / len
	var ref := Vector3.RIGHT if absf(up.x) < 0.9 else Vector3.FORWARD
	var x := up.cross(ref).normalized()
	var z := x.cross(up)
	return mi(cyl(r, r, len, 12), mat, Transform3D(Basis(x, up, z), (a + b) * 0.5), shadow)


# ---------------------------------------------------------------- mesh builders
# Godot's front faces are clockwise seen from the front: flip any triangle that runs the other way round, judged
# against the vertex normals, so the builders below need not care about winding.
static func finish(v: PackedVector3Array, n: PackedVector3Array, idx: PackedInt32Array, uv: PackedVector2Array = PackedVector2Array()) -> ArrayMesh:
	var ix := idx.duplicate()
	for t in range(0, ix.size(), 3):
		var a := v[ix[t]]
		var fn := (v[ix[t + 1]] - a).cross(v[ix[t + 2]] - a)
		if fn.dot(n[ix[t]] + n[ix[t + 1]] + n[ix[t + 2]]) > 0.0:
			var tmp := ix[t + 1]
			ix[t + 1] = ix[t + 2]
			ix[t + 2] = tmp
	var arr: Array = []
	arr.resize(Mesh.ARRAY_MAX)
	arr[Mesh.ARRAY_VERTEX] = v
	arr[Mesh.ARRAY_NORMAL] = n
	if uv.size() == v.size():
		arr[Mesh.ARRAY_TEX_UV] = uv
	arr[Mesh.ARRAY_INDEX] = ix
	var m := ArrayMesh.new()
	m.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
	return m


# A surface of revolution about y. profile: Vector2(radius, y) from the bottom up. sx, sz stretch it (elliptical sections).
static func lathe(profile: Array, segs: int = 32, sx := 1.0, sz := 1.0) -> ArrayMesh:
	var v := PackedVector3Array()
	var n := PackedVector3Array()
	var idx := PackedInt32Array()
	var np := profile.size()
	for i in np:
		var p: Vector2 = profile[i]
		var d: Vector2 = (profile[mini(i + 1, np - 1)] as Vector2) - (profile[maxi(i - 1, 0)] as Vector2)
		var nr := Vector2(d.y, -d.x).normalized()
		for j in segs + 1:
			var a := TAU * float(j) / float(segs)
			var c := cos(a)
			var s := sin(a)
			v.append(Vector3(p.x * c * sx, p.y, p.x * s * sz))
			n.append(Vector3(nr.x * c / sx, nr.y, nr.x * s / sz).normalized())
	for i in np - 1:
		for j in segs:
			var a := i * (segs + 1) + j
			var b := a + segs + 1
			idx.append_array([a, b, a + 1, a + 1, b, b + 1])
	return finish(v, n, idx)


# A slab with vertical sides, rounded vertical corners and a rounded top edge, bottom at y0 (a platform, a step).
# part 0: the sides and the bevel; part 1: the flat top (so the two can take different materials).
static func rounded_slab(w: float, d: float, h: float, bev: float, corner: float, y0 := 0.0, part := 0, nb := 5, nc := 6) -> ArrayMesh:
	var pts: Array = []
	var nrm: Array = []
	var cxz := [Vector2(w * 0.5 - corner, d * 0.5 - corner), Vector2(-w * 0.5 + corner, d * 0.5 - corner),
		Vector2(-w * 0.5 + corner, -d * 0.5 + corner), Vector2(w * 0.5 - corner, -d * 0.5 + corner)]
	for k in 4:
		for s in nc + 1:
			var a := deg_to_rad(90.0 * float(k) + 90.0 * float(s) / float(nc))
			var dir := Vector2(cos(a), sin(a))
			pts.append((cxz[k] as Vector2) + dir * corner)
			nrm.append(dir)
	var rings: Array = [[0.0, y0, 0.0], [0.0, y0 + h - bev, 0.0]]     # inset, y, bevel angle
	for s in range(1, nb + 1):
		var a := 0.5 * PI * float(s) / float(nb)
		rings.append([bev * (1.0 - cos(a)), y0 + h - bev + bev * sin(a), a])
	var v := PackedVector3Array()
	var n := PackedVector3Array()
	var idx := PackedInt32Array()
	var np := pts.size()
	for r in rings:
		for i in np:
			var p: Vector2 = (pts[i] as Vector2) - (nrm[i] as Vector2) * float(r[0])
			var nn: Vector2 = nrm[i]
			var ca := cos(float(r[2]))
			v.append(Vector3(p.x, float(r[1]), p.y))
			n.append(Vector3(nn.x * ca, sin(float(r[2])), nn.y * ca))
	if part == 0:
		for r in rings.size() - 1:
			for i in np:
				var a := r * np + i
				var b := r * np + (i + 1) % np
				idx.append_array([a, a + np, b, b, a + np, b + np])
		return finish(v, n, idx)
	# top cap: a fan from the centre over the last ring
	var top_c := v.size()
	v.append(Vector3(0.0, y0 + h, 0.0))
	n.append(Vector3.UP)
	var base := v.size()
	var last := (rings.size() - 1) * np
	for i in np:
		v.append(v[last + i])
		n.append(Vector3.UP)
	for i in np:
		idx.append_array([top_c, base + i, base + (i + 1) % np])
	return finish(v, n, idx)


# ---------------------------------------------------------------- fabric
static func cloth_mat(hex: String, pattern: int, scale := 420.0, ps := 0.012) -> ShaderMaterial:
	var c := Color(hex)
	return surf(4, {"col_a": c, "col_b": c.lightened(0.28) if pattern != 3 else c.lightened(0.7), "col_c": c.darkened(0.35), "scale": scale,
		"pattern": pattern, "pat_size": ps, "dust": 0.4, "sheen": 0.3})


# ---------------------------------------------------------------- dress form
# A tailor's dress form on a pole and a tripod base, covered in linen. Origin on the floor; about 1.6 m tall.
static func dress_form(linen_hex := "#cdbf9f") -> Node3D:
	var root := Node3D.new()
	var linen := surf(4, {"col_a": Color(linen_hex), "col_b": Color(linen_hex).lightened(0.1), "col_c": Color(linen_hex).darkened(0.3), "scale": 380.0, "dust": 0.5, "sheen": 0.2})
	var y0 := 0.86
	# half-width profile (radius, y above the form's bottom); sections are wider than deep
	var prof := [Vector2(0.001, 0.0), Vector2(0.11, 0.0), Vector2(0.15, 0.03), Vector2(0.168, 0.11), Vector2(0.158, 0.2), Vector2(0.128, 0.3),
		Vector2(0.122, 0.34), Vector2(0.135, 0.42), Vector2(0.152, 0.5), Vector2(0.148, 0.56), Vector2(0.15, 0.62), Vector2(0.135, 0.66),
		Vector2(0.095, 0.69), Vector2(0.052, 0.71), Vector2(0.043, 0.74), Vector2(0.001, 0.745)]
	root.add_child(mi(lathe(prof, 40, 1.0, 0.72), linen, at(Vector3(0.0, y0, 0.0))))
	var wood := surf(3, {"col_a": Color("#7a5632"), "col_b": Color("#9a7448"), "col_c": Color("#a89a86"), "grain_axis": Vector3(0, 1, 0)})
	root.add_child(mi(cyl(0.03, 0.036, 0.07, 18), wood, at(Vector3(0.0, y0 + 0.78, 0.0))))
	var cap := SphereMesh.new()
	cap.radius = 0.034
	cap.height = 0.05
	root.add_child(mi(cap, wood, at(Vector3(0.0, y0 + 0.83, 0.0))))
	var brass := metal(Color("#b08d4a"), 0.3)
	root.add_child(mi(cyl(0.013, 0.013, 0.95, 14), brass, at(Vector3(0.0, 0.475, 0.0))))
	root.add_child(mi(cyl(0.03, 0.04, 0.05, 14), brass, at(Vector3(0.0, 0.1, 0.0))))
	for k in 3:
		var a := TAU * float(k) / 3.0 + 0.5
		var foot := Vector3(cos(a) * 0.3, 0.025, sin(a) * 0.3)
		root.add_child(rod(Vector3(0.0, 0.09, 0.0), foot, 0.011, brass))
		root.add_child(mi(cyl(0.026, 0.026, 0.03, 14), metal(Color("#202124"), 0.5, 0.4), at(foot - Vector3(0.0, 0.01, 0.0)), false))
	return root


# ---------------------------------------------------------------- mirror
# A three-panel fitting mirror: a wide centre panel and two side wings folded in, facing +z at the origin.
static func mirror3() -> Node3D:
	var root := Node3D.new()
	var frame := surf(6, {"col_a": Color("#2a2420"), "col_b": Color("#6a4a2e"), "col_c": Color("#4a443c"), "wear": 0.5, "dust": 0.5})
	var glass := StandardMaterial3D.new()
	glass.albedo_color = Color(0.78, 0.8, 0.8)
	glass.metallic = 1.0
	glass.metallic_specular = 1.0
	glass.roughness = 0.03
	var panels := [[0.0, 0.0, 0.62], [-1.0, 24.0, 0.5], [1.0, -24.0, 0.5]]
	var h := 1.75
	var y0 := 0.08
	var hinge_x := 0.0
	for pnl in panels:
		var side: float = pnl[0]
		var rot: float = pnl[1]
		var w: float = pnl[2]
		var p := Node3D.new()
		var ctr_x := side * (0.31 + 0.25 * cos(deg_to_rad(absf(rot))))
		var ctr_z := 0.0 if side == 0.0 else 0.25 * sin(deg_to_rad(absf(rot)))
		p.position = Vector3(ctr_x, 0.0, ctr_z)
		p.rotation.y = deg_to_rad(rot)
		var f := 0.045
		p.add_child(mi(box(Vector3(w, f, 0.04)), frame, at(Vector3(0.0, y0 + f * 0.5, 0.0))))
		p.add_child(mi(box(Vector3(w, f, 0.04)), frame, at(Vector3(0.0, y0 + h - f * 0.5, 0.0))))
		p.add_child(mi(box(Vector3(f, h, 0.04)), frame, at(Vector3(-w * 0.5 + f * 0.5, y0 + h * 0.5, 0.0))))
		p.add_child(mi(box(Vector3(f, h, 0.04)), frame, at(Vector3(w * 0.5 - f * 0.5, y0 + h * 0.5, 0.0))))
		var q := QuadMesh.new()
		q.size = Vector2(w - 2.0 * f, h - 2.0 * f)
		var gm := mi(q, glass, at(Vector3(0.0, y0 + h * 0.5, 0.012)), false)
		gm.name = "Glass%d" % int(pnl[0] + 1.0)
		gm.layers = 4                  # layer 3: the reflection camera leaves the glass (and what is smeared on it) out (mirror.gd)
		p.add_child(gm)
		# a foot under each panel
		p.add_child(mi(box(Vector3(0.06, 0.08, 0.34)), frame, at(Vector3(-w * 0.3, 0.04, 0.0))))
		p.add_child(mi(box(Vector3(0.06, 0.08, 0.34)), frame, at(Vector3(w * 0.3, 0.04, 0.0))))
		root.add_child(p)
	return root


# ---------------------------------------------------------------- lamps
# A pendant lamp: a brass rod from the ceiling, a gallery and an opal glass globe with its OmniLight3D. Returns {node, light}.
static func pendant(drop: float, warm: Color, energy: float, _rng_seed := 0.0) -> Dictionary:
	var root := Node3D.new()
	var brass := metal(Color("#b58f4c"), 0.28)
	root.add_child(mi(cyl(0.007, 0.007, drop, 8), brass, at(Vector3(0.0, drop * 0.5, 0.0)), false))
	root.add_child(mi(lathe([Vector2(0.001, -0.035), Vector2(0.03, -0.03), Vector2(0.065, -0.004), Vector2(0.066, 0.0)], 24), brass, at(Vector3(0.0, drop, 0.0)), false))
	root.add_child(mi(lathe([Vector2(0.066, -0.045), Vector2(0.068, -0.02), Vector2(0.05, 0.0), Vector2(0.02, 0.02), Vector2(0.014, 0.06), Vector2(0.007, 0.08)], 24), brass, at(Vector3.ZERO), false))
	# a schoolhouse globe: flattened, with a small foot; brighter below, where the lamp sits
	root.add_child(mi(lathe([Vector2(0.001, -0.262), Vector2(0.03, -0.26), Vector2(0.075, -0.245), Vector2(0.125, -0.205), Vector2(0.146, -0.155), Vector2(0.135, -0.105), Vector2(0.1, -0.07), Vector2(0.066, -0.05), Vector2(0.06, -0.03)], 32), glow(warm.lerp(Color.WHITE, 0.22), 2.7), at(Vector3.ZERO), false))
	var l := OmniLight3D.new()
	l.name = "Practical"
	l.position = Vector3(0.0, -0.16, 0.0)
	l.light_color = warm
	l.light_energy = energy
	l.omni_range = 5.5
	l.omni_attenuation = 1.8
	l.shadow_enabled = false
	l.light_specular = 0.5
	root.add_child(l)
	return {"node": root, "light": l}
