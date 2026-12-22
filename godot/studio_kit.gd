# The joiner's kit for the atelier (studio_house.gd and studio_trade.gd build with it): shapes as plain vertex arrays, and a Batch that
# merges hundreds of small pieces into one mesh per material. The room holds several thousand pieces (every bolt, spool, drawer
# pull and book is there); as separate nodes they would be thousands of draw calls, merged they are about a hundred.
# Look only: nothing here reaches the solver. Metres, y up.
#
# A shape is [vertices, normals, indices, uvs]; uvs may be empty.
extends RefCounted

const Props = preload("res://studio_props.gd")
const DECOR := preload("res://shaders/decor.gdshader")
const TEX_DIR := "res://assets/room/"

static var _tex := {}
static var _mats := {}
static var _rbox_idx := PackedInt32Array()


# ---------------------------------------------------------------- the batch
class Group:
	var mat: Material
	var shadow := true
	var v := PackedVector3Array()
	var n := PackedVector3Array()
	var c := PackedColorArray()
	var uv := PackedVector2Array()
	var idx := PackedInt32Array()


class Batch:
	var groups := {}
	var tris := 0
	var base := Transform3D.IDENTITY      # where the thing being built stands: every add() is relative to it

	# Adds a shape. `tint` multiplies the material (sRGB). Pieces too small to throw a shadow worth seeing pass shadow = false.
	func add(shape: Array, mat: Material, local := Transform3D.IDENTITY, tint := Color.WHITE, shadow := true) -> void:
		var xf := base * local
		var key := str(mat.get_instance_id()) + ("s" if shadow else "n")
		var g: Group = groups.get(key)
		if g == null:
			g = Group.new()
			g.mat = mat
			g.shadow = shadow
			groups[key] = g
		var sv: PackedVector3Array = shape[0]
		var sn: PackedVector3Array = shape[1]
		var si: PackedInt32Array = shape[2]
		var base := g.v.size()
		g.v.append_array(xf * sv)
		g.n.append_array(Transform3D(xf.basis, Vector3.ZERO) * sn)
		var cols := PackedColorArray()
		cols.resize(sv.size())
		cols.fill(tint)
		g.c.append_array(cols)
		var suv: PackedVector2Array = shape[3] if shape.size() > 3 else PackedVector2Array()
		if suv.size() != sv.size():
			suv = PackedVector2Array()
			suv.resize(sv.size())
		g.uv.append_array(suv)
		for i in si:
			g.idx.append(base + i)
		tris += si.size() / 3

	func build(node_name: String) -> Node3D:
		var root := Node3D.new()
		root.name = node_name
		for key in groups:
			var g: Group = groups[key]
			var arr: Array = []
			arr.resize(Mesh.ARRAY_MAX)
			arr[Mesh.ARRAY_VERTEX] = g.v
			arr[Mesh.ARRAY_NORMAL] = g.n
			arr[Mesh.ARRAY_COLOR] = g.c
			arr[Mesh.ARRAY_TEX_UV] = g.uv
			arr[Mesh.ARRAY_INDEX] = g.idx
			var m := ArrayMesh.new()
			m.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
			root.add_child(Props.mi(m, g.mat, Transform3D.IDENTITY, g.shadow))
		return root


# ---------------------------------------------------------------- shapes
# Turns every triangle to face the way its vertex normals point (Godot's front faces are clockwise).
static func wind(v: PackedVector3Array, n: PackedVector3Array, idx: PackedInt32Array) -> PackedInt32Array:
	var ix := idx.duplicate()
	for t in range(0, ix.size(), 3):
		var a := v[ix[t]]
		var fn := (v[ix[t + 1]] - a).cross(v[ix[t + 2]] - a)
		if fn.dot(n[ix[t]] + n[ix[t + 1]] + n[ix[t + 2]]) > 0.0:
			var tmp := ix[t + 1]
			ix[t + 1] = ix[t + 2]
			ix[t + 2] = tmp
	return ix


# A box with eased edges, centred: `bev` wide, shaded as if rounded. Real joinery and folded cloth have no knife edges, and
# it is the light caught along them that makes a thing look made. 24 vertices, 44 triangles.
static func rbox(s: Vector3, bev := 0.004) -> Array:
	var b := minf(bev, 0.49 * minf(s.x, minf(s.y, s.z)))
	var h := s * 0.5
	var v := PackedVector3Array()
	var n := PackedVector3Array()
	for c in 8:
		var sg := Vector3(1.0 if c & 1 else -1.0, 1.0 if c & 2 else -1.0, 1.0 if c & 4 else -1.0)
		for a in 3:
			var p := h - Vector3(b, b, b)
			p[a] = h[a]
			v.append(p * sg)
			var nn := Vector3.ZERO
			nn[a] = sg[a]
			n.append(nn)
	if _rbox_idx.is_empty():
		var ix := PackedInt32Array()
		for a in 3:
			var u := 1 << ((a + 1) % 3)
			var w := 1 << ((a + 2) % 3)
			for side in [0, 1 << a]:
				var q := [side, side | u, side | u | w, side | w]
				ix.append_array([q[0] * 3 + a, q[1] * 3 + a, q[2] * 3 + a, q[0] * 3 + a, q[2] * 3 + a, q[3] * 3 + a])
			# the four edges that run along axis a, between the faces of the two other axes
			var e := (a + 1) % 3
			var f := (a + 2) % 3
			for m in [0, u, w, u | w]:
				var c1: int = m
				var c2: int = m | (1 << a)
				ix.append_array([c1 * 3 + e, c2 * 3 + e, c2 * 3 + f, c1 * 3 + e, c2 * 3 + f, c1 * 3 + f])
		for c in 8:
			ix.append_array([c * 3, c * 3 + 1, c * 3 + 2])
		_rbox_idx = wind(v, n, ix)
	return [v, n, _rbox_idx]


# A flat picture facing +z, `r` its rectangle in the texture (0..1).
static func quad(w: float, h: float, r := Rect2(0, 0, 1, 1)) -> Array:
	var v := PackedVector3Array([Vector3(-w, h, 0) * 0.5, Vector3(w, h, 0) * 0.5, Vector3(w, -h, 0) * 0.5, Vector3(-w, -h, 0) * 0.5])
	var n := PackedVector3Array([Vector3.BACK, Vector3.BACK, Vector3.BACK, Vector3.BACK])
	var uv := PackedVector2Array([r.position, Vector2(r.end.x, r.position.y), r.end, Vector2(r.position.x, r.end.y)])
	return [v, n, PackedInt32Array([0, 1, 2, 0, 2, 3]), uv]


# A surface of revolution about y; profile: Vector2(radius, y) from the bottom up. Turned work: legs, spools, jars, lamps.
static func lathe(profile: Array, segs := 20, sx := 1.0, sz := 1.0) -> Array:
	var v := PackedVector3Array()
	var n := PackedVector3Array()
	var ix := PackedInt32Array()
	var np := profile.size()
	for i in np:
		var p: Vector2 = profile[i]
		var d: Vector2 = (profile[mini(i + 1, np - 1)] as Vector2) - (profile[maxi(i - 1, 0)] as Vector2)
		var nr := Vector2(d.y, -d.x).normalized()
		for j in segs + 1:
			var a := TAU * float(j) / float(segs)
			v.append(Vector3(p.x * cos(a) * sx, p.y, p.x * sin(a) * sz))
			n.append(Vector3(nr.x * cos(a) / sx, nr.y, nr.x * sin(a) / sz).normalized())
	for i in np - 1:
		for j in segs:
			var a := i * (segs + 1) + j
			var b := a + segs + 1
			ix.append_array([a, b, a + 1, a + 1, b, b + 1])
	return [v, n, wind(v, n, ix)]


# A round bar with flat ends, centred, along y.
static func bar(r: float, h: float, segs := 14, r2 := -1.0) -> Array:
	var rt := r if r2 < 0.0 else r2
	var out := lathe([Vector2(r, -h * 0.5), Vector2(rt, h * 0.5)], segs)
	var v: PackedVector3Array = out[0]
	var n: PackedVector3Array = out[1]
	var ix: PackedInt32Array = out[2]
	for e in [-1.0, 1.0]:
		var c := v.size()
		v.append(Vector3(0, e * h * 0.5, 0))
		n.append(Vector3(0, e, 0))
		for j in segs + 1:
			var a := TAU * float(j) / float(segs)
			v.append(Vector3(cos(a), 0, sin(a)) * (r if e < 0.0 else rt) + Vector3(0, e * h * 0.5, 0))
			n.append(Vector3(0, e, 0))
		for j in segs:
			ix.append_array([c, c + 1 + j, c + 2 + j])
	return [v, n, wind(v, n, ix)]


# The transform that lays a y-aligned bar from a to b.
static func along(a: Vector3, b: Vector3) -> Transform3D:
	var up := (b - a).normalized()
	var ref := Vector3.RIGHT if absf(up.x) < 0.9 else Vector3.FORWARD
	var x := up.cross(ref).normalized()
	return Transform3D(Basis(x, up, x.cross(up)), (a + b) * 0.5)


# A tube along a path; radii per point (Vector2: across, through). Its ends are closed.
static func tube(path: Array, radii: Array, segs := 12, side := Vector3.RIGHT) -> Array:
	var v := PackedVector3Array()
	var n := PackedVector3Array()
	var ix := PackedInt32Array()
	var np := path.size()
	var x := side
	for i in np:
		var t: Vector3 = ((path[mini(i + 1, np - 1)] as Vector3) - (path[maxi(i - 1, 0)] as Vector3)).normalized()
		x = (x - t * x.dot(t)).normalized()
		var z := t.cross(x)
		var r: Vector2 = radii[i] if radii[i] is Vector2 else Vector2(radii[i], radii[i])
		for j in segs + 1:
			var a := TAU * float(j) / float(segs)
			v.append((path[i] as Vector3) + x * cos(a) * r.x + z * sin(a) * r.y)
			n.append((x * cos(a) / maxf(r.x, 1e-5) + z * sin(a) / maxf(r.y, 1e-5)).normalized())
	for i in np - 1:
		for j in segs:
			var a := i * (segs + 1) + j
			var b := a + segs + 1
			ix.append_array([a, b, a + 1, a + 1, b, b + 1])
	for e in [0, np - 1]:
		var c := v.size()
		var dir: Vector3 = ((path[0] as Vector3) - (path[1] as Vector3)).normalized() if e == 0 else ((path[np - 1] as Vector3) - (path[np - 2] as Vector3)).normalized()
		v.append(path[e])
		n.append(dir)
		for j in segs + 1:
			v.append(v[e * (segs + 1) + j])
			n.append(dir)
		for j in segs:
			ix.append_array([c, c + 1 + j, c + 2 + j])
	return [v, n, wind(v, n, ix)]


# A moulding: a profile of (out, up) points run `len` along x, facing +z. Faceted: each step of the profile keeps its own light.
# m0 and m1 mitre its two ends for an outside corner (1: cut back at 45 degrees, meeting a run that turns away).
static func moulding(profile: Array, len: float, m0 := 0.0, m1 := 0.0) -> Array:
	var v := PackedVector3Array()
	var n := PackedVector3Array()
	var ix := PackedInt32Array()
	for i in profile.size() - 1:
		var a: Vector2 = profile[i]
		var b: Vector2 = profile[i + 1]
		var d := (b - a).normalized()
		var nn := Vector3(0.0, -d.x, d.y)
		var k := v.size()
		for p in [a, b]:
			for s in [-0.5, 0.5]:
				v.append(Vector3(len * s + (-m0 if s < 0.0 else m1) * p.x, p.y, p.x))
				n.append(nn)
		ix.append_array([k, k + 1, k + 2, k + 1, k + 3, k + 2])
	return [v, n, wind(v, n, ix)]


# A cloth: a grid of (nu + 1) x (nv + 1) points from f(u, v) -> Vector3, u and v 0..1, smooth normals towards `face`.
static func sheet(nu: int, nv: int, f: Callable, face := Vector3.BACK) -> Array:
	var v := PackedVector3Array()
	var ix := PackedInt32Array()
	var uv := PackedVector2Array()
	for j in nv + 1:
		for i in nu + 1:
			var u := Vector2(float(i) / float(nu), float(j) / float(nv))
			v.append(f.call(u.x, u.y))
			uv.append(u)
	for j in nv:
		for i in nu:
			var a := j * (nu + 1) + i
			var b := a + nu + 1
			ix.append_array([a, b, a + 1, a + 1, b, b + 1])
	var n := PackedVector3Array()
	n.resize(v.size())
	for t in range(0, ix.size(), 3):
		var fn := (v[ix[t + 1]] - v[ix[t]]).cross(v[ix[t + 2]] - v[ix[t]])
		for k in 3:
			n[ix[t + k]] += fn
	var sum := Vector3.ZERO
	for q in n:
		sum += q
	var sg := 1.0 if sum.dot(face) >= 0.0 else -1.0
	for i in n.size():
		n[i] = n[i].normalized() * sg
	return [v, n, wind(v, n, ix), uv]


# A folded bolt of cloth: `s` wide (x), thick (y) and deep (z), centred; its front is the round of the fold, a slight waist between
# the wraps. The ends show the layers' edges only as a flat face: they sit against a shelf's side.
static func fold(s: Vector3, segs := 7) -> Array:
	var pr: Array = [[Vector2(-s.z * 0.5, -s.y * 0.5), Vector2(0, -1)]]
	var r := s.y * 0.5
	for i in segs + 1:
		var a := -PI * 0.5 + PI * float(i) / float(segs)
		pr.append([Vector2(s.z * 0.5 - r + r * cos(a), r * sin(a)), Vector2(cos(a), sin(a))])
	pr.append([Vector2(-s.z * 0.5, s.y * 0.5), Vector2(0, 1)])
	var v := PackedVector3Array()
	var n := PackedVector3Array()
	var ix := PackedInt32Array()
	for q in pr:
		for e in [-0.5, 0.5]:
			v.append(Vector3(e * s.x, (q[0] as Vector2).y, (q[0] as Vector2).x))
			n.append(Vector3(0, (q[1] as Vector2).y, (q[1] as Vector2).x))
	for i in pr.size() - 1:
		ix.append_array([2 * i, 2 * i + 1, 2 * i + 2, 2 * i + 1, 2 * i + 3, 2 * i + 2])
	for e in [-1.0, 1.0]:
		var c := v.size()
		for q in pr:
			v.append(Vector3(e * 0.5 * s.x, (q[0] as Vector2).y, (q[0] as Vector2).x))
			n.append(Vector3(e, 0, 0))
		for i in range(1, pr.size() - 1):
			ix.append_array([c, c + i, c + i + 1])
	return [v, n, wind(v, n, ix)]


# A scatter cushion facing z: full in the middle, its corners drawn out and its sides drawn in.
static func pillow(w: float, h: float, t: float, n := 12) -> Array:
	var out: Array = [PackedVector3Array(), PackedVector3Array(), PackedInt32Array()]
	for side in [1.0, -1.0]:
		var f := func(a: float, b: float) -> Vector3:
			var u := sin((a - 0.5) * PI)
			var v := sin((b - 0.5) * PI)
			var full := pow(maxf((1.0 - u * u) * (1.0 - v * v), 0.0), 0.42)
			return Vector3(0.5 * w * u * (1.0 - 0.13 * (1.0 - v * v) * u * u), 0.5 * h * v * (1.0 - 0.13 * (1.0 - u * u) * v * v), side * 0.5 * t * full * (1.0 - 0.06 * sin(a * 9.0 + b * 5.0)))
		var s := sheet(n, n, f, Vector3(0, 0, side))
		var base: int = (out[0] as PackedVector3Array).size()
		out[0].append_array(s[0])
		out[1].append_array(s[1])
		for i in s[2]:
			out[2].append(base + i)
	return out


# A stuffed thing (a cushion, a ham, a pincushion): a superellipsoid, squarer as `e` falls from 1 (an egg) to 0 (a block).
static func puff(s: Vector3, e := 0.5, nu := 18, nv := 10) -> Array:
	var v := PackedVector3Array()
	var n := PackedVector3Array()
	var ix := PackedInt32Array()
	for j in nv + 1:
		var b := PI * (float(j) / float(nv) - 0.5)
		for i in nu + 1:
			var a := TAU * float(i) / float(nu)
			var cb := _sp(cos(b), e)
			v.append(Vector3(cb * _sp(cos(a), e), _sp(sin(b), e), cb * _sp(sin(a), e)) * s * 0.5)
			var cn := _sp(cos(b), 2.0 - e)
			n.append((Vector3(cn * _sp(cos(a), 2.0 - e), _sp(sin(b), 2.0 - e), cn * _sp(sin(a), 2.0 - e)) / s).normalized())
	for j in nv:
		for i in nu:
			var a := j * (nu + 1) + i
			var b := a + nu + 1
			ix.append_array([a, b, a + 1, a + 1, b, b + 1])
	return [v, n, wind(v, n, ix)]


static func _sp(x: float, e: float) -> float:
	return signf(x) * pow(absf(x), e)


# ---------------------------------------------------------------- pictures
# Loads a drawn picture straight from its file (no import step), with mipmaps. A missing file gives a plain sheet of paper.
static func texture(file: String) -> Texture2D:
	if _tex.has(file):
		return _tex[file]
	var path := ProjectSettings.globalize_path(TEX_DIR + file)
	var img: Image = Image.load_from_file(path) if FileAccess.file_exists(path) else null
	if img == null or img.is_empty():
		push_warning("atelier: no picture " + path)
		img = Image.create(4, 4, false, Image.FORMAT_RGBA8)
		img.fill(Color("#cbbf9f"))
	img.generate_mipmaps()
	var t := ImageTexture.create_from_image(img)
	_tex[file] = t
	return t


static func decor(file: String, p := {}) -> ShaderMaterial:
	var key := "d" + file + str(p)
	if _mats.has(key):
		return _mats[key]
	var m := ShaderMaterial.new()
	m.shader = DECOR
	m.set_shader_parameter("tex", texture(file))
	for k in p:
		m.set_shader_parameter(k, p[k])
	_mats[key] = m
	return m


# ---------------------------------------------------------------- the house's materials
# Wood by name, its grain along the piece's longest side.
const WOODS := {
	"mahogany": [Color("#2f1810"), Color("#54291a"), 0.45],
	"walnut": [Color("#33241a"), Color("#553c29"), 0.5],
	"oak": [Color("#8a6640"), Color("#ac8454"), 0.8],
	"beech": [Color("#b08a5c"), Color("#c8a576"), 0.7],
	"ebony": [Color("#17130f"), Color("#2a211a"), 0.4],
}

static func wood(kind: String, axis := Vector3.UP) -> ShaderMaterial:
	var w: Array = WOODS[kind]
	return Props.surf(3, {"col_a": w[0], "col_b": w[1], "col_c": Color("#8a7a66"), "wear": w[2], "dust": 0.3, "grain_axis": axis, "seed": 3.0})


static func grain(s: Vector3) -> Vector3:
	return Vector3.RIGHT if s.x >= s.y and s.x >= s.z else (Vector3.UP if s.y >= s.z else Vector3.BACK)


# A board: an eased box of wood with its grain along its length, each a little lighter or darker than its neighbour.
static func board(b: Batch, kind: String, s: Vector3, at: Vector3, rot := Vector3.ZERO, bev := 0.004, shadow := true) -> void:
	var k := 0.88 + 0.12 * absf(sin(at.x * 12.9 + at.y * 78.2 + at.z * 37.7))
	var bs := Basis.from_euler(rot)
	b.add(rbox(s, bev), wood(kind, snap(b.base.basis * bs * grain(s))), Transform3D(bs, at), Color(k, k, k), shadow)


# The room axis nearest to a direction: merged pieces are patterned in room coordinates, so the grain must be given in them.
static func snap(d: Vector3) -> Vector3:
	return grain(d.abs())


static func brass(rough := 0.28) -> StandardMaterial3D:
	return Props.metal(Color("#b58f4c"), rough)


static func iron() -> StandardMaterial3D:
	return Props.metal(Color("#1b1b1d"), 0.42, 0.55)


static func steel() -> StandardMaterial3D:
	return Props.metal(Color("#b4b5ba"), 0.24)


static func paint(c: Color, wear := 0.25) -> ShaderMaterial:
	return Props.surf(6, {"col_a": c, "col_b": Color("#6a5236"), "col_c": c.darkened(0.35), "wear": wear, "dust": 0.4})


# Paint coloured by the vertex.
static func enamel() -> ShaderMaterial:
	return Props.surf(6, {"col_a": Color.WHITE, "col_b": Color.WHITE, "col_c": Color(0.7, 0.68, 0.64), "wear": 0.0, "dust": 0.25})


static func leather(c: Color) -> ShaderMaterial:
	return Props.surf(13, {"col_a": c, "col_b": c.lightened(0.16), "wear": 0.9})


static func velvet(c: Color) -> ShaderMaterial:
	return Props.surf(14, {"col_a": c, "sheen": 0.16})


static func paper() -> ShaderMaterial:
	return Props.surf(7, {"col_a": Color("#dcd2b8"), "col_b": Color("#b8ae98"), "dust": 0.3})


# Cloth coloured by the vertex. pattern: studio_surface.gdshader (0 plain, 3 pinstripe, 4 herringbone, 5 windowpane, 6 tweed).
static func cloth(pattern := 0) -> ShaderMaterial:
	var size: float = [0.012, 0.012, 0.03, 0.014, 0.02, 0.045, 0.02][pattern]
	return Props.surf(4, {"col_a": Color.WHITE, "col_c": Color(0.06, 0.055, 0.05), "scale": 420.0 if pattern != 4 else 900.0, "pattern": pattern, "pat_size": size, "dust": 0.25, "sheen": 0.3, "tinted": true})


static func glass(tint := Color(0.86, 0.93, 0.9, 0.16)) -> StandardMaterial3D:
	var key := "g" + str(tint)
	if _mats.has(key):
		return _mats[key]
	var m := StandardMaterial3D.new()
	m.albedo_color = tint
	m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	m.roughness = 0.16
	m.metallic_specular = 0.35
	_mats[key] = m
	return m
