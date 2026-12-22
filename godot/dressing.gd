# Dressing: the mannequin puts the garment on herself while the timeline goes from Arrange to Fit (tl 1 .. 2). Look only: it
# ends exactly on the start of the simulation (the cloth's p2 on the start body), so nothing here reaches the solver.
#
# Every garment is one act, one after the other in outfit order:
#   over   tops and dresses closed at the front: the arms go up, the garment slides down over the head, the sleeves down the arms
#   coat   open fronts (robes, jackets): one arm into its sleeve, then the other, a shrug, the hands draw the fronts closed
#   pull   skirts and trousers: she bends, takes the waistband with both hands and pulls it up
#
# A sleeve lives in ARM COORDINATES: how far along the arm (shoulder - elbow - wrist, going on past the fingertips) and where round
# it. Sliding a sleeve on is one number, the shift along the arm, and the arm may move as it likes meanwhile: the sleeve
# stays round it. The other pieces move with their garment: down over the head, up the legs, or swung open like a door.
#
# The arms are posed by directions (upper arm, forearm) or by a place for the hand (two-bone reach), see _arm_*.
extends RefCounted

const BodyGen = preload("res://body_gen.gd")
const LifeShapes = preload("res://life_shapes.gd")
const SECONDS := 4.6          # of one act at timeline speed 1

var acts: Array = []           # [{uid, kind, pieces: [{pid, first, count, role, side, ...}], ...}]
var ok := false

var _m: Dictionary
var _body: Dictionary          # the rest body (BodyGen.generate)
var _p2: PackedVector3Array
var _start: Dictionary         # the start body: joints, armAbduct
var _rot0: Array               # its bone rotations
var _bi := {}                  # joint name -> bone index
var _j0 := {}                  # joint name -> Vector3 in the start pose
var _w0 := {}                  # side -> {u, f}: world rotation (Quaternion) of the upper arm and forearm in the start pose
var _du := {}                  # side -> rest direction of the upper arm; _df: of the forearm
var _df := {}
var _far := {}                 # pid -> Vector3 (the editor's hover offset)
var _y_waist := 1.0
var _y_neck := 1.4
var _rest_flat: PackedFloat32Array


func setup(m: Dictionary, body_rest: Dictionary, start: Dictionary, p2: PackedVector3Array, meta: Dictionary, pieces: Array, far: Dictionary) -> void:
	ok = false
	acts.clear()
	if body_rest.is_empty() or start.is_empty() or p2.is_empty():
		return
	_m = m
	_body = body_rest
	_start = start
	_p2 = p2
	_far = far
	_rest_flat = body_rest["allPos"]
	for k in (m["bones"] as Array).size():
		_bi[String(m["bones"][k]["joint"])] = k
	_rot0 = BodyGen.rotations(m, body_rest, 0.0, {"stride": 0.0, "arms": 0.0, "armAbduct": float(start["armAbduct"])})
	for jn in (start["joints"] as Dictionary):
		_j0[jn] = _v(start["joints"][jn])
	for s in ["l", "r"]:
		var j: Dictionary = body_rest["joints"]
		_du[s] = (_v(j[s + "-elbow"]) - _v(j[s + "-shoulder"])).normalized()
		_df[s] = (_v(j[s + "-hand"]) - _v(j[s + "-elbow"])).normalized()
		var r: Array = _rot0[_bi[s + "-shoulder"]]
		var q := Quaternion(Basis.from_euler(Vector3(r[0], r[1], r[2])))
		_w0[s] = {"u": q, "f": q}
	_y_waist = float(start["landmarks"]["waist"][1]) if (start["landmarks"] as Dictionary).has("waist") else _j0["spine-3"].y
	_y_neck = _j0["neck"].y
	# the garments, in outfit order
	var by := {}
	for p in pieces:
		var pid := String(p["id"])
		if not (meta["ranges"] as Dictionary).has(pid):
			continue
		var uid := int(p.get("garment", 0))
		if not by.has(uid):
			by[uid] = {"uid": uid, "pieces": []}
			acts.append(by[uid])
		var r: Dictionary = meta["ranges"][pid]
		var pc := {"pid": pid, "first": int(r["first"]), "count": int(r["count"]), "role": "body", "side": ""}
		var w: Dictionary = p.get("wrap", {})
		if String(w.get("mode", "")) == "arm":
			pc["role"] = "sleeve"
			pc["side"] = "l" if String(w.get("side", "L")) == "L" else "r"
		_bounds(pc)
		(by[uid]["pieces"] as Array).append(pc)
	for a in acts:
		_classify(a)
		for pc in a["pieces"]:
			if pc["role"] == "sleeve":
				_arm_coords(pc)
	ok = not acts.is_empty()


func seconds() -> float:
	var t := SECONDS
	for a in acts:
		if a["kind"] == "coat":
			t = SECONDS * 1.45      # two arms, one after the other
	return t * maxf(1.0, float(acts.size()))


static func _v(a: Variant) -> Vector3:
	return a if a is Vector3 else Vector3(float(a[0]), float(a[1]), float(a[2]))


func _bounds(pc: Dictionary) -> void:
	var lo := Vector3(1e9, 1e9, 1e9)
	var hi := -lo
	var c := Vector3.ZERO
	for i in range(int(pc["first"]), int(pc["first"]) + int(pc["count"])):
		lo = lo.min(_p2[i])
		hi = hi.max(_p2[i])
		c += _p2[i]
	pc["lo"] = lo
	pc["hi"] = hi
	pc["c"] = c / maxf(1.0, float(pc["count"]))


func _classify(a: Dictionary) -> void:
	var top := -1e9
	var bottom := 1e9
	var sleeves := 0
	var closed := false
	for pc in a["pieces"]:
		if pc["role"] == "sleeve":
			sleeves += 1
			continue
		top = maxf(top, pc["hi"].y)
		bottom = minf(bottom, pc["lo"].y)
	for pc in a["pieces"]:
		if pc["role"] == "sleeve":
			continue
		# one piece reaching well past the middle on both sides, in front, above the waist: the front is closed
		if pc["c"].z > 0.0 and pc["lo"].x < -0.09 and pc["hi"].x > 0.09 and pc["hi"].y > _y_waist + 0.1:
			closed = true
	a["top"] = top
	a["bottom"] = bottom
	# how wide it is on each side at every 2 cm of height (the hinge of an open front, where the hands take a waistband)
	var wide := {}
	for pc in a["pieces"]:
		if pc["role"] == "sleeve" or pc["hi"].y - pc["lo"].y < 0.09:      # not a sash: it stands off the body
			continue
		for i in range(int(pc["first"]), int(pc["first"]) + int(pc["count"])):
			var b := int(_p2[i].y / 0.02)
			wide[b] = maxf(float(wide.get(b, 0.0)), absf(_p2[i].x))
	a["wide"] = wide
	a["knots"] = {}
	a["half"] = clampf(_half_at(a, _y_waist if top > _y_waist else top - 0.03), 0.12, 0.30)
	if top < _y_waist + 0.12 and sleeves == 0:
		a["kind"] = "pull"
	elif closed or sleeves == 0:
		a["kind"] = "over"
	else:
		a["kind"] = "coat"
	for pc in a["pieces"]:
		if pc["role"] == "sleeve" or a["kind"] != "coat":
			continue
		if pc["c"].z < -0.01:
			pc["role"] = "back"
		elif absf(pc["c"].x) < 0.035 and pc["hi"].x - pc["lo"].x < 0.16 and pc["lo"].x < 0.0 and pc["hi"].x > 0.0:
			pc["role"] = "last"          # a knot, the ends of a sash
		else:
			pc["role"] = "door"
			pc["side"] = "l" if pc["c"].x > 0.0 else "r"


# Half the garment's width at height y: the widest within 10 cm at every 20 cm, straight in between (a coarse mesh's own
# outline is jagged).
func _half_at(a: Dictionary, y: float) -> float:
	var k := int(floor(y / 0.2))
	return lerpf(_half_knot(a, k), _half_knot(a, k + 1), y / 0.2 - float(k))


func _half_knot(a: Dictionary, k: int) -> float:
	var knots: Dictionary = a["knots"]
	if not knots.has(k):
		var wide: Dictionary = a["wide"]
		var w := 0.0
		for b in range(10 * k - 5, 10 * k + 6):
			w = maxf(w, float(wide.get(b, 0.0)))
		# above and below the garment: as at its edge
		knots[k] = w if w > 0.0 else 0.17
	return knots[k]


# The middle of a leg at height y in a pose: hip, knee, ankle.
static func _leg_mid(j: Dictionary, s: String, y: float) -> Vector3:
	var h: Vector3 = j[s + "-upper-leg"]
	var k: Vector3 = j[s + "-knee"]
	var f: Vector3 = j[s + "-ankle"]
	if y >= k.y:
		return k.lerp(h, clampf((y - k.y) / maxf(h.y - k.y, 0.01), 0.0, 1.0))
	return f.lerp(k, clampf((y - f.y) / maxf(k.y - f.y, 0.01), 0.0, 1.0))


# ---------------------------------------------------------------- arm coordinates
# The arm's line in the start pose: three points and a frame per segment; the forearm's goes on past the hand.
func _arm_coords(pc: Dictionary) -> void:
	var s: String = pc["side"]
	var S: Vector3 = _j0[s + "-shoulder"]
	var E: Vector3 = _j0[s + "-elbow"]
	var H: Vector3 = _j0[s + "-hand"]
	var l1 := S.distance_to(E)
	var a1 := (E - S) / l1
	var a2 := (H - E).normalized()
	var u := PackedFloat32Array()
	var off := PackedVector3Array()
	u.resize(int(pc["count"]))
	off.resize(int(pc["count"]))
	var lo := 1e9
	for k in int(pc["count"]):
		var p: Vector3 = _p2[int(pc["first"]) + k]
		var t1 := (p - S).dot(a1)
		var t2 := (p - E).dot(a2)
		var t := t1 if t1 < l1 or t2 < 0.0 else l1 + t2
		var on := S + a1 * t1 if t == t1 else E + a2 * t2
		u[k] = t
		off[k] = p - on
		lo = minf(lo, t)
	pc["u"] = u
	pc["off"] = off
	pc["ulo"] = lo


# Where the sleeve's vertices are when it is `shift` further down the arm than where it belongs. pose: the posed joints and
# the arm's world rotations since the start pose (dq).
func _on_arm(pc: Dictionary, shift: float, pose: Dictionary, out: PackedVector3Array) -> void:
	var s: String = pc["side"]
	var S: Vector3 = pose["j"][s + "-shoulder"]
	var E: Vector3 = pose["j"][s + "-elbow"]
	var H: Vector3 = pose["j"][s + "-hand"]
	var l1 := S.distance_to(E)
	var a1 := (E - S) / l1
	var a2 := (H - E).normalized()
	var q1: Quaternion = pose["dq"][s]["u"]
	var q2: Quaternion = pose["dq"][s]["f"]
	var u: PackedFloat32Array = pc["u"]
	var off: PackedVector3Array = pc["off"]
	var first := int(pc["first"])
	for k in u.size():
		var t := u[k] + shift
		var w := smoothstep(l1 - 0.07, l1 + 0.07, t)                 # the frames blend over the elbow
		var line := S + a1 * t if t < l1 else E + a2 * (t - l1)
		if w <= 0.0:
			out[first + k] = line + q1 * off[k]
		elif w >= 1.0:
			out[first + k] = line + q2 * off[k]
		else:
			out[first + k] = line + q1.slerp(q2, w) * off[k]


# ---------------------------------------------------------------- the pose
static func _ease(a: float, b: float, x: float) -> float:
	return smoothstep(0.0, 1.0, clampf((x - a) / maxf(b - a, 1e-6), 0.0, 1.0))


# A key list [[v, upper arm direction, forearm direction], ...] for the LEFT arm (x outward); null directions: the start pose.
func _arm_keys(s: String, keys: Array, v: float) -> Dictionary:
	var i := 0
	while i < keys.size() - 2 and v > float(keys[i + 1][0]):
		i += 1
	var qa := _key_q(s, keys[i])
	var qb := _key_q(s, keys[i + 1])
	var k := _ease(float(keys[i][0]), float(keys[i + 1][0]), v)
	return {"u": (qa["u"] as Quaternion).slerp(qb["u"], k), "f": (qa["f"] as Quaternion).slerp(qb["f"], k)}


func _key_q(s: String, key: Array) -> Dictionary:
	if key[1] == null:
		return _w0[s]
	var m := Vector3(1.0 if s == "l" else -1.0, 1.0, 1.0)
	return _dirs_q(s, (key[1] as Vector3) * m, (key[2] as Vector3) * m)


# World rotations that point the upper arm along `up` and the forearm along `fo`, turning as little as possible from the start pose.
func _dirs_q(s: String, up: Vector3, fo: Vector3) -> Dictionary:
	var q0: Quaternion = _w0[s]["u"]
	var u := Quaternion((q0 * (_du[s] as Vector3)).normalized(), up.normalized()) * q0
	var f := Quaternion((u * (_df[s] as Vector3)).normalized(), fo.normalized()) * u
	return {"u": u.normalized(), "f": f.normalized()}


# The arm that puts the wrist at `target` from a shoulder at `S`, the elbow towards `pole`.
func _reach_q(s: String, S: Vector3, target: Vector3, pole: Vector3) -> Dictionary:
	var l1: float = _j0[s + "-shoulder"].distance_to(_j0[s + "-elbow"])
	var l2: float = _j0[s + "-elbow"].distance_to(_j0[s + "-hand"])
	var d := target - S
	var len := clampf(d.length(), absf(l1 - l2) + 0.01, (l1 + l2) * 0.995)
	var ax := d.normalized()
	var a := (l1 * l1 - l2 * l2 + len * len) / (2.0 * len)
	var h := sqrt(maxf(0.0, l1 * l1 - a * a))
	var pl := (pole - ax * pole.dot(ax)).normalized()
	var E := S + ax * a + pl * h
	return _dirs_q(s, E - S, S + ax * len - E)


static func _mix(a: Dictionary, b: Dictionary, k: float) -> Dictionary:
	return {"u": (a["u"] as Quaternion).slerp(b["u"], k), "f": (a["f"] as Quaternion).slerp(b["f"], k)}


# The body at u (0..1 over all acts): {body (PackedVector3Array), joints, j, dq, look, face, lids}.
func pose_at(u: float) -> Dictionary:
	var n := maxi(1, acts.size())
	var ai := clampi(int(u * n), 0, n - 1)
	return _pose(acts[ai], clampf(u * n - ai, 0.0, 1.0))


# Look and face of the act, and the moves of everything but the arms.
func _script(a: Dictionary, v: float) -> Dictionary:
	var p := {"spine": Vector3.ZERO, "hips": Vector3.ZERO, "knees": 0.0, "clav": {"l": 0.0, "r": 0.0}, "hand": {}, "look": Vector2.ZERO, "face": {}, "lids": 0.0}
	match String(a["kind"]):
		"over":
			var up := _ease(0.12, 0.30, v) * (1.0 - _ease(0.62, 0.80, v))
			p["clav"] = {"l": 0.34 * up, "r": 0.34 * up}
			p["spine"] = Vector3(-0.16 * up + 0.10 * _ease(0.05, 0.12, v) * (1.0 - _ease(0.12, 0.24, v)), 0.05 * sin(v * 26.0) * _ease(0.36, 0.44, v) * (1.0 - _ease(0.62, 0.72, v)), 0.0)
			p["knees"] = 0.16 * _ease(0.03, 0.10, v) * (1.0 - _ease(0.12, 0.24, v)) + 0.10 * absf(sin((v - 0.84) * 40.0)) * _ease(0.84, 0.88, v) * (1.0 - _ease(0.94, 0.98, v))
			p["hand"] = {"reach": _ease(0.10, 0.24, v) * (1.0 - _ease(0.64, 0.76, v)), "grip": _ease(0.80, 0.86, v) * (1.0 - _ease(0.92, 0.98, v))}
			# up at the garment, eyes shut while it goes over the head, then down at it, then up again, delighted
			p["look"] = Vector2(0.0, 0.42 * _ease(0.02, 0.16, v) * (1.0 - _ease(0.36, 0.46, v)) - 0.36 * _ease(0.70, 0.80, v) * (1.0 - _ease(0.91, 0.99, v)))
			p["lids"] = _ease(0.36, 0.42, v) * (1.0 - _ease(0.62, 0.67, v))
			p["face"] = _joy(lerpf(0.55, 1.0, _ease(0.62, 0.74, v)) * (1.0 - 0.5 * float(p["lids"])))
		"coat":
			var turn := -0.20 * _ease(0.02, 0.14, v) * (1.0 - _ease(0.34, 0.46, v)) + 0.20 * _ease(0.36, 0.48, v) * (1.0 - _ease(0.60, 0.70, v))
			var shrug := _ease(0.60, 0.67, v) * (1.0 - _ease(0.70, 0.78, v))
			p["spine"] = Vector3(0.06 * shrug, turn, 0.0)
			p["clav"] = {"l": 0.24 * shrug, "r": 0.24 * shrug}
			p["hand"] = {"reach": maxf(_ease(0.05, 0.14, v) * (1.0 - _ease(0.36, 0.42, v)), _ease(0.36, 0.44, v) * (1.0 - _ease(0.58, 0.64, v))), "grip": _ease(0.72, 0.77, v) * (1.0 - _ease(0.90, 0.96, v))}
			p["look"] = Vector2(-0.62 * _ease(0.02, 0.12, v) * (1.0 - _ease(0.32, 0.42, v)) + 0.62 * _ease(0.36, 0.46, v) * (1.0 - _ease(0.58, 0.66, v)),
				-0.18 * _ease(0.02, 0.12, v) * (1.0 - _ease(0.58, 0.66, v)) - 0.40 * _ease(0.70, 0.77, v) * (1.0 - _ease(0.89, 0.97, v)))
			p["face"] = _joy(lerpf(0.5, 1.0, _ease(0.62, 0.74, v)))
		"pull":
			var bend := _ease(0.04, 0.24, v) * (1.0 - _ease(0.34, 0.68, v))
			p["spine"] = Vector3(0.62 * bend, 0.0, 0.07 * sin((v - 0.62) * 42.0) * _ease(0.60, 0.68, v) * (1.0 - _ease(0.80, 0.88, v)))
			p["hips"] = Vector3(0.30 * bend, 0.0, 0.0)
			p["knees"] = 0.42 * bend
			p["knees"] += 0.10 * absf(sin((v - 0.76) * 34.0)) * _ease(0.76, 0.80, v) * (1.0 - _ease(0.90, 0.95, v))
			p["hand"] = {"grip": _ease(0.22, 0.28, v) * (1.0 - _ease(0.82, 0.88, v))}
			p["look"] = Vector2(0.0, -0.34 * _ease(0.02, 0.10, v) * (1.0 - _ease(0.84, 0.96, v)))
			p["face"] = _joy(lerpf(0.45, 1.0, _ease(0.70, 0.84, v)))
	return p


# A smile of strength k: 0.3 content .. 1 delighted (a wide smile, raised brows, eyes open under a little squint). The lips stay
# nearly closed: the mouth is only painted inside, and opened wide it shows.
static func _joy(k: float) -> Dictionary:
	var big := clampf((k - 0.5) / 0.5, 0.0, 1.0)
	return {"smile": 0.95 * k + 0.20 * big, "open": -0.03 * k, "brows_in": 0.35 * k + 0.55 * big, "brows": 0.45 * big, "wide": 0.30 * big}


func _pose(a: Dictionary, v: float) -> Dictionary:
	var sc := _script(a, v)
	var rot: Array = _rot0.duplicate(true)
	var sp: Vector3 = sc["spine"]
	for jn in ["spine-4", "spine-3", "spine-2", "spine-1"]:
		rot[_bi[jn]] = [sp.x * 0.25, sp.y * 0.25, sp.z * 0.25]
	var hp: Vector3 = sc["hips"]
	rot[_bi["pelvis"]] = [hp.x, hp.y, hp.z]
	# the head stays with the chest's turn but keeps itself upright (the look goes on top, in the idle layer)
	rot[_bi["neck"]] = [-0.35 * (sp.x + hp.x), -0.3 * sp.y, 0.0]
	rot[_bi["head"]] = [-0.25 * (sp.x + hp.x), -0.3 * sp.y, 0.0]
	var kn: float = sc["knees"]
	for s in ["l", "r"]:
		var sg := 1.0 if s == "l" else -1.0
		var r: Array = rot[_bi[s + "-upper-leg"]]
		rot[_bi[s + "-upper-leg"]] = [-kn - hp.x, 0.0, r[2]]
		rot[_bi[s + "-knee"]] = [2.0 * kn, 0.0, 0.0]
		rot[_bi[s + "-ankle"]] = [-kn, 0.0, 0.0]
		rot[_bi[s + "-clavicle"]] = [0.0, 0.0, sg * float(sc["clav"][s])]
	# bent hips and knees move the pelvis back over the feet and down: solved below from where the ankles end up
	var w := BodyGen.fk(_m, _body, rot, null)
	var ank := (_bone_pt(w, "l-ankle", "l-ankle") + _bone_pt(w, "r-ankle", "r-ankle")) * 0.5
	var ank0: Vector3 = (_j0["l-ankle"] + _j0["r-ankle"]) * 0.5
	var root := [ank0.x - ank.x, ank0.y - ank.y, ank0.z - ank.z]
	w = BodyGen.fk(_m, _body, rot, root)
	var arms := _arms(a, v, w)
	for s in ["l", "r"]:
		var par: Dictionary = w[_bi[s + "-clavicle"]]
		var qp := _bone_q(par)
		var q: Dictionary = arms[s]
		rot[_bi[s + "-shoulder"]] = _euler(qp.inverse() * (q["u"] as Quaternion))
		rot[_bi[s + "-elbow"]] = _euler((q["u"] as Quaternion).inverse() * (q["f"] as Quaternion))
	var body := _body
	var hw := {}
	var hand_sum := 0.0
	for k in sc["hand"]:
		var x: float = float(sc["hand"][k])
		hand_sum += x
		for s in ["l", "r"]:
			hw[k + "_" + s] = x
	if hand_sum > 0.0:
		var rsub := -LifeShapes.HAND_REST * minf(hand_sum, 1.0)
		hw["relax_l"] = rsub
		hw["relax_r"] = rsub
	if not hw.is_empty():
		body = _body.duplicate()
		body["allPos"] = LifeShapes.add_flat(_rest_flat.duplicate(), hw)
	var p := BodyGen.pose_explicit(_m, body, rot, root)
	var j := {}
	for jn in p["joints"]:
		j[jn] = _v(p["joints"][jn])
	var dq := {}
	for s in ["l", "r"]:
		dq[s] = {"u": (arms[s]["u"] as Quaternion) * (_w0[s]["u"] as Quaternion).inverse(), "f": (arms[s]["f"] as Quaternion) * (_w0[s]["f"] as Quaternion).inverse()}
	var sp_v: Vector3 = sp + hp
	var dq_torso := Quaternion.from_euler(sp_v)
	return {"pos": p["pos"], "joints": p["joints"], "j": j, "dq": dq, "dq_torso": dq_torso, "look": sc["look"], "face": sc["face"], "lids": sc["lids"], "act": a, "v": v}


static func _euler(q: Quaternion) -> Array:
	var e := Basis(q.normalized()).get_euler()      # YXZ, the order of BodyGen._rot_m
	return [e.x, e.y, e.z]


static func _bone_q(b: Dictionary) -> Quaternion:
	var a: Array = b["A"]
	return Quaternion(Basis(Vector3(a[0], a[3], a[6]), Vector3(a[1], a[4], a[7]), Vector3(a[2], a[5], a[8])).orthonormalized())


func _bone_pt(w: Array, bone: String, joint: String) -> Vector3:
	var b: Dictionary = w[_bi[bone]]
	var a: Array = b["A"]
	var t: Array = b["t"]
	var p := _v(_body["joints"][joint])
	return Vector3(a[0] * p.x + a[1] * p.y + a[2] * p.z + t[0], a[3] * p.x + a[4] * p.y + a[5] * p.z + t[1], a[6] * p.x + a[7] * p.y + a[8] * p.z + t[2])


func _arms(a: Dictionary, v: float, w: Array) -> Dictionary:
	var out := {}
	for s in ["l", "r"]:
		var sg := 1.0 if s == "l" else -1.0
		var S := _bone_pt(w, s + "-clavicle", s + "-shoulder")
		match String(a["kind"]):
			"over":
				var q := _arm_keys(s, [[0.0, null, null], [0.10, Vector3(0.45, -0.80, 0.30), Vector3(0.12, -0.35, 0.90)],
					[0.30, Vector3(0.62, 0.74, 0.34), Vector3(0.16, 0.95, 0.22)], [0.62, Vector3(0.66, 0.74, 0.16), Vector3(0.20, 0.97, 0.10)],
					[0.76, Vector3(0.90, -0.05, 0.40), Vector3(0.55, 0.05, 0.80)], [0.84, Vector3(0.62, -0.72, 0.18), Vector3(-0.10, -0.80, 0.58)],
					[0.93, Vector3(0.56, -0.80, 0.10), Vector3(0.10, -0.95, 0.25)], [1.0, null, null]], v)
				out[s] = q
			"coat":
				var keys: Array
				if s == "r":
					keys = [[0.0, null, null], [0.13, Vector3(0.80, -0.55, 0.10), Vector3(0.90, -0.40, 0.18)], [0.36, Vector3(0.88, -0.44, 0.12), Vector3(0.94, -0.28, 0.20)],
						[0.50, Vector3(0.62, -0.76, 0.16), Vector3(0.35, -0.70, 0.62)], [0.64, Vector3(0.58, -0.80, 0.10), Vector3(0.10, -0.30, 0.95)], [1.0, null, null]]
				else:
					keys = [[0.0, null, null], [0.14, Vector3(0.52, -0.84, 0.14), Vector3(0.10, -0.55, 0.83)], [0.32, Vector3(0.52, -0.84, 0.14), Vector3(0.10, -0.55, 0.83)],
						[0.42, Vector3(0.80, -0.55, 0.10), Vector3(0.90, -0.40, 0.18)], [0.60, Vector3(0.88, -0.44, 0.12), Vector3(0.94, -0.28, 0.20)],
						[0.68, Vector3(0.58, -0.80, 0.10), Vector3(0.10, -0.30, 0.95)], [1.0, null, null]]
				var q := _arm_keys(s, keys, v)
				# both hands take the fronts and draw them together
				var hold := _ease(0.66, 0.74, v) * (1.0 - _ease(0.90, 1.0, v))
				if hold > 0.0:
					var shut := _ease(0.72, 0.88, v)
					var y := lerpf(_y_waist + 0.24, _y_waist + 0.10, shut)
					var t := Vector3(sg * lerpf(0.24, 0.07, shut), y, lerpf(0.16, 0.27, shut))
					q = _mix(q, _reach_q(s, S, t, Vector3(sg * 0.9, -0.5, -0.25)), hold)
				out[s] = q
			_:
				var q: Dictionary = _w0[s]
				var hold := _ease(0.12, 0.26, v) * (1.0 - _ease(0.84, 1.0, v))
				if hold > 0.0:
					var t := Vector3(sg * (float(a["half"]) + 0.06 + 0.03 * sin(PI * _ease(0.30, 0.70, v))), _band_y(a, v) + 0.02, 0.05 + 0.05 * (1.0 - _ease(0.34, 0.62, v)))
					q = _mix(q, _reach_q(s, S, t, Vector3(sg * 0.55, 0.1, -0.85)), hold)
				out[s] = q
	return out


# Height of the waistband while it is pulled up.
func _band_y(a: Dictionary, v: float) -> float:
	return lerpf(minf(0.60, float(a["top"]) - 0.1), float(a["top"]), _ease(0.30, 0.70, v))


# ---------------------------------------------------------------- the cloth
# The cloth at u, `p` from pose_at(u). near: pid -> 0 far .. 1 already in its place (the editor's hover state).
func cloth_at(u: float, p: Dictionary, near: Dictionary) -> PackedVector3Array:
	var out := _p2.duplicate()
	var n := maxi(1, acts.size())
	for i in n:
		var v := clampf(u * n - i, 0.0, 1.0)
		if v >= 1.0:
			# worn already: its sleeves follow the arms into the next act
			for pc in acts[i]["pieces"]:
				if pc["role"] == "sleeve":
					_on_arm(pc, 0.0, p, out)
				else:
					for q in range(int(pc["first"]), int(pc["first"]) + int(pc["count"])):
						out[q] = _worn(_p2[q], p)
			continue
		for pc in acts[i]["pieces"]:
			var k: float = 1.0 - clampf(float(near.get(pc["pid"], 0.0)), 0.0, 1.0)
			if pc["role"] == "sleeve":
				_sleeve(acts[i], pc, v, k, p, out)
			elif k > 0.0:
				_panel(acts[i], pc, v, k, p, out)
			else:
				for q in range(int(pc["first"]), int(pc["first"]) + int(pc["count"])):
					out[q] = _worn(_p2[q], p)
	return out


# Cloth that is on already goes with the hips, the bending legs, and the bending/turning torso.
func _worn(q: Vector3, p: Dictionary) -> Vector3:
	var hip: Vector3 = _j0["pelvis"]
	var low: Vector3 = p["j"]["pelvis"] - hip
	var dq_t: Quaternion = p.get("dq_torso", Quaternion.IDENTITY)
	if low.length() < 0.0005 and dq_t.angle_to(Quaternion.IDENTITY) < 0.002:
		return q
	var s := "l" if q.x > 0.0 else "r"
	var y := q.y + low.y * clampf(q.y / maxf(hip.y, 0.01), 0.0, 1.0)
	var d := _leg_mid(p["j"], s, y) - _leg_mid(_j0, s, q.y)
	var up := smoothstep(hip.y - 0.12, hip.y + 0.12, q.y)
	var out := Vector3(q.x + d.x * (1.0 - up) * smoothstep(0.0, 0.06, absf(q.x)) + low.x * up, y, q.z + lerpf(d.z, low.z, up))
	if up > 0.0 and dq_t.angle_to(Quaternion.IDENTITY) >= 0.002:
		var piv: Vector3 = p["j"]["pelvis"]
		var rot_p := piv + dq_t * (out - piv)
		out = out.lerp(rot_p, up)
	return out


func _sleeve(a: Dictionary, pc: Dictionary, v: float, k: float, p: Dictionary, out: PackedVector3Array) -> void:
	var s: String = pc["side"]
	var t := [0.02, 0.30, 0.34, 0.64]                    # flies to the hand from .. to, slides up the arm from .. to
	if a["kind"] == "coat":
		t = [0.0, 0.12, 0.13, 0.36] if s == "r" else [0.18, 0.40, 0.41, 0.60]
	var arm: float = _j0[s + "-shoulder"].distance_to(_j0[s + "-elbow"]) + _j0[s + "-elbow"].distance_to(_j0[s + "-hand"])
	var slide := 1.0 - _ease(t[2], t[3], v)
	_on_arm(pc, (arm + 0.19) * slide * k, p, out)              # 19 cm past the wrist: just off the fingertips
	var fly := (1.0 - _ease(t[0], t[1], v)) * k
	if fly <= 0.0:
		return
	# as a rigid thing between its hover place and the hand
	var first := int(pc["first"])
	var c := Vector3.ZERO
	for q in int(pc["count"]):
		c += out[first + q]
	c /= maxf(1.0, float(pc["count"]))
	var c_far: Vector3 = pc["c"] + (_far.get(pc["pid"], Vector3.ZERO) as Vector3)
	var back: Quaternion = (p["dq"][s]["f"] as Quaternion).inverse()
	var r := Quaternion.IDENTITY.slerp(back, fly)
	var c2 := c.lerp(c_far, fly) + Vector3(0.0, 0.10 * sin(PI * fly), 0.0)
	var bend := _ease(0.55, 1.0, fly)              # hovering, it still has the bend of the arm it was laid round
	var off := (_far.get(pc["pid"], Vector3.ZERO) as Vector3)
	for q in int(pc["count"]):
		var rigid := c2 + r * (out[first + q] - c)
		out[first + q] = rigid.lerp(_p2[first + q] + off, bend) if bend > 0.0 else rigid


func _panel(a: Dictionary, pc: Dictionary, v: float, k: float, p: Dictionary, out: PackedVector3Array) -> void:
	var first := int(pc["first"])
	var far: Vector3 = (_far.get(pc["pid"], Vector3.ZERO) as Vector3) * k
	var top: float = a["top"]
	match String(a["kind"]):
		"over":
			var fly := 1.0 - _ease(0.02, 0.30, v)
			var h := 0.70 * (1.0 - _ease(0.34, 0.66, v)) * k
			var len: float = maxf(0.05, top - float(a["bottom"]))
			var squash := lerpf(clampf(0.42 / len, 0.25, 1.0), 1.0, _ease(0.42, 0.72, v))    # gathered up in the hands, then it falls open
			squash = lerpf(1.0, squash, k)
			var wide := 1.0 + 0.34 * clampf(h / 0.4, 0.0, 1.0)                    # room for the head
			for i in range(first, first + int(pc["count"])):
				var q := _p2[i]
				var over := Vector3(q.x * wide, top + h - (top - q.y) * squash, q.z * wide)
				out[i] = over.lerp(q + far, fly) if fly > 0.0 else over
		"pull":
			var fly := 1.0 - _ease(0.0, 0.24, v)
			var yb := lerpf(top, _band_y(a, v), k)
			var len: float = maxf(0.05, top - float(a["bottom"]))
			var room := clampf((yb - 0.04) / len, 0.05, 1.0)                    # the hem stays off the floor
			var up := _ease(0.30, 0.70, v)
			var wide := 1.0 + 0.26 * sin(PI * clampf(0.30 + 0.70 * up, 0.0, 1.0)) * k      # over the hips
			for i in range(first, first + int(pc["count"])):
				var q := _p2[i]
				var y := yb - (top - q.y) * minf(1.0, room)
				# the ring of cloth from height q.y sits round the legs at height y, wherever the bent legs are there
				var s := "l" if q.x > 0.0 else "r"
				var to := _leg_mid(p["j"], s, y)
				var was := _leg_mid(_j0, s, q.y)
				var side := smoothstep(0.0, 0.06, absf(q.x))
				var on := Vector3((q.x - was.x * side) * wide + to.x * side, y, (q.z - was.z) * wide + to.z)
				on = on.lerp(_worn(q, p), _ease(0.60, 0.74, v))                              # up at the waist it is where the simulation starts
				out[i] = on.lerp(q + far, fly) if fly > 0.0 else on
		_:
			match String(pc["role"]):
				"back":
					var fly := (1.0 - _ease(0.0, 0.32, v)) * k
					for i in range(first, first + int(pc["count"])):
						out[i] = _p2[i] + far * fly
				"door":
					# the front of one side, swung open round the side of the body and closed at the end
					# its middle goes round her in an arc from where it hovers, and it turns open on the way
					var sg := 1.0 if pc["side"] == "l" else -1.0
					var here := _ease(0.0, 0.34, v) if pc["side"] == "r" else _ease(0.10, 0.46, v)
					var b := Basis(Vector3.UP, sg * 2.75 * here * (1.0 - _ease(0.72, 0.90, v)) * k)
					var move := Vector3.ZERO
					if here < 1.0:
						var c: Vector3 = pc["c"]
						var hc := Vector3(sg * _half_at(a, c.y), 0.0, -0.01)
						var to: Vector3 = hc + b * (Vector3(c.x, 0.0, c.z) - hc)
						var from := Vector3(c.x, 0.0, c.z) + (_far.get(pc["pid"], Vector3.ZERO) as Vector3)
						var a0 := atan2(from.x, from.z)
						var a1 := atan2(to.x, to.z)
						if sg * a1 < 0.0:
							a1 += sg * TAU                       # round her own side, not across the other
						var ang := lerpf(a0, a1, here)
						var rad := lerpf(Vector2(from.x, from.z).length(), Vector2(to.x, to.z).length(), here * here)
						move = (Vector3(sin(ang) * rad, from.y * (1.0 - here), cos(ang) * rad) - to) * k
					for i in range(first, first + int(pc["count"])):
						var q := _p2[i]
						var hinge := Vector3(sg * _half_at(a, q.y), 0.0, -0.01)
						var r := hinge + b * (Vector3(q.x, 0.0, q.z) - hinge)
						out[i] = Vector3(r.x, q.y, r.z) + move
				_:
					# a sash's knot and ends wait at her side, out of the way of the arms, and are tied on at the end
					var fly := (1.0 - _ease(0.80, 0.98, v)) * k
					var wait := far.lerp(Vector3(-0.85, -0.05, 0.10), _ease(0.0, 0.10, v))
					for i in range(first, first + int(pc["count"])):
						out[i] = _p2[i] + wait * fly


# ---------------------------------------------------------------- before and after
# While the pieces still hover (tl 0 .. 1) she looks them over: glances and a growing smile.
func waiting(x: float) -> Dictionary:
	var g := Vector2(0.38 * sin(x * 7.0), 0.10 * sin(x * 11.0 + 1.0)) * _ease(0.05, 0.25, x) * (1.0 - _ease(0.85, 1.0, x))
	return {"look": g, "face": _joy(lerpf(0.30, 0.62, _ease(0.1, 0.7, x))), "lids": 0.0}


# While it is sewn (tl 2 .. 3) she watches the needles, one side and then the other.
func sewing(x: float) -> Dictionary:
	var side := 0.40 * sin(x * 6.5) * _ease(0.0, 0.12, x) * (1.0 - _ease(0.86, 1.0, x))
	return {"look": Vector2(side, -0.26 * _ease(0.0, 0.12, x) * (1.0 - _ease(0.86, 1.0, x))), "face": _joy(0.62), "lids": 0.0}


# After the drape, standing: she looks at herself in it. t in seconds; the bone moves are a real body for the solver, so the cloth
# swings with her. Ends on the standing pose.
const ADMIRE := 4.2


static func admire_mood(t: float) -> Dictionary:
	var down := _ease(0.0, 0.35, t) * (1.0 - _ease(2.6, 3.0, t))
	var turn := sin(PI * clampf((t - 0.5) / 2.2, 0.0, 1.0) * 2.0)
	var joy := lerpf(0.75, 1.0, _ease(2.4, 2.9, t)) * (1.0 - 0.55 * _ease(5.0, 9.0, t))
	return {"look": Vector2(0.34 * turn * down, -0.34 * down), "face": _joy(joy), "lids": 0.0}


# The body's rotations at t of the admiring, from those of the standing pose.
static func admire_rot(m: Dictionary, body: Dictionary, abd: float, t: float) -> Array:
	var rot := BodyGen.rotations(m, body, 0.0, {"stride": 0.0, "arms": 0.0, "armAbduct": abd})
	var bi := {}
	for k in (m["bones"] as Array).size():
		bi[String(m["bones"][k]["joint"])] = k
	var x := clampf(t / ADMIRE, 0.0, 1.0)
	var env := _ease(0.0, 0.10, x) * (1.0 - _ease(0.86, 1.0, x))
	var turn := sin(TAU * clampf((x - 0.08) / 0.58, 0.0, 1.0)) * _ease(0.0, 0.1, x)
	for jn in ["spine-4", "spine-3", "spine-2", "spine-1"]:
		rot[bi[jn]] = [0.012 * env, 0.085 * turn, 0.02 * turn]
	var glee := _ease(0.64, 0.72, x) * (1.0 - _ease(0.80, 0.94, x))
	for s in ["l", "r"]:
		var sg := 1.0 if s == "l" else -1.0
		var r: Array = rot[bi[s + "-shoulder"]]
		var out := 0.20 * env + 0.10 * sg * turn
		rot[bi[s + "-shoulder"]] = [r[0] - 0.22 * env * (1.0 - glee) - 0.30 * glee, 0.0, r[2] + sg * out]
		rot[bi[s + "-elbow"]] = [-0.30 * env - 0.75 * glee, 0.0, 0.0]
		rot[bi[s + "-clavicle"]] = [0.0, 0.0, sg * 0.16 * glee]
	return rot
