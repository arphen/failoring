# Expressions and hand poses of the mannequin: named sets of vertex offsets on the rest body (assets/life_shapes.json, made by
# tools/make_life_shapes.py from MakeHuman's CC0 expression units and finger rig). A weight per shape, added up.
#   face   smile, open (jaw), part (lips), teeth (upper lip raised), brows, brows_in, wide (eyes), purse
#   hands  relax_l/r, grip_l/r, reach_l/r: offsets from MakeHuman's open, splayed hand
extends RefCounted

const PATH := "res://assets/life_shapes.json"
const HAND_REST := 0.85     # how relaxed the resting hands are: BodyGen bakes this much of "relax" into every body

static var _shapes := {}
static var _loaded := false


static func shapes() -> Dictionary:
	if not _loaded:
		_loaded = true
		var f := FileAccess.open(PATH, FileAccess.READ)
		if f == null:
			push_warning("LifeShapes: could not open " + PATH)
			return _shapes
		var j = JSON.parse_string(f.get_as_text())
		if j is Dictionary and j.has("shapes"):
			for k in j["shapes"]:
				var s: Dictionary = j["shapes"][k]
				var raw := PackedFloat32Array(s["d"])
				var d := PackedVector3Array()
				d.resize(raw.size() / 3)
				for i in d.size():
					d[i] = Vector3(raw[3 * i], raw[3 * i + 1], raw[3 * i + 2])
				_shapes[String(k)] = {"idx": PackedInt32Array(s["idx"]), "d": d}
		else:
			push_warning("LifeShapes: failed to parse " + PATH)
	return _shapes


# Adds the shapes to `verts` (drawn positions); `b` turns rest directions into drawn ones (the head's rotation and scale).
static func add(verts: PackedVector3Array, weights: Dictionary, b := Basis.IDENTITY) -> PackedVector3Array:
	var out := verts
	var sh := shapes()
	for k in weights:
		var w: float = float(weights[k])
		if absf(w) < 0.004 or not sh.has(k):
			continue
		var s: Dictionary = sh[k]
		var idx: PackedInt32Array = s["idx"]
		var d: PackedVector3Array = s["d"]
		if idx.is_empty() or idx[idx.size() - 1] >= out.size():
			continue
		var bw := b.scaled(Vector3(w, w, w))
		for q in idx.size():
			out[idx[q]] += bw * d[q]
	return out


# The same on a flat x, y, z array: a rest body, before it is posed.
static func add_flat(p: PackedFloat32Array, weights: Dictionary, k := 1.0) -> PackedFloat32Array:
	var sh := shapes()
	for name in weights:
		var w: float = float(weights[name]) * k
		if absf(w) < 0.004 or not sh.has(name):
			continue
		var s: Dictionary = sh[name]
		var idx: PackedInt32Array = s["idx"]
		var d: PackedVector3Array = s["d"]
		if idx.is_empty() or 3 * idx[idx.size() - 1] + 2 >= p.size():
			continue
		for q in idx.size():
			var i := idx[q]
			p[3 * i] += d[q].x * w
			p[3 * i + 1] += d[q].y * w
			p[3 * i + 2] += d[q].z * w
	return p
