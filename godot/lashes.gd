# 3D curved feminine eyelashes for the mannequin: upper and subtle lower lash fans fitted directly to each eye's
# lid-margin vertices (skin.gd eye_anchors), following the posed head, idle motion, resting lid posture and blinks.
# Look only: nothing here reaches the solver or the collision body.
extends Node3D

const SHADER := preload("res://shaders/lash.gdshader")
const SkinMap = preload("res://skin.gd")

var anchors: Dictionary = {}
var _mat: ShaderMaterial
var _upper := {}     # "l", "r" -> MeshInstance3D
var _lower := {}     # "l", "r" -> MeshInstance3D
var _frame := {}     # "l", "r" -> {c, hb, sc}
var _blink := 0.0
var _lid_rest := Vector2.ZERO
var _built := false


func setup(a: Dictionary) -> void:
	anchors = a
	_built = false
	if _mat == null:
		_mat = ShaderMaterial.new()
		_mat.shader = SHADER
	for s in ["l", "r"]:
		if not _upper.has(s):
			var mu := MeshInstance3D.new()
			mu.name = "UpperLash_" + s
			mu.material_override = _mat
			mu.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			add_child(mu)
			_upper[s] = mu
		if not _lower.has(s):
			var ml := MeshInstance3D.new()
			ml.name = "LowerLash_" + s
			ml.material_override = _mat
			ml.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			add_child(ml)
			_lower[s] = ml


func set_color(c: Color) -> void:
	if _mat != null:
		# Lashes read darker than hair colour (soft natural mascara / dark espresso)
		_mat.set_shader_parameter("lash_col", c.darkened(0.65))


func set_lid_rest(v: Vector2) -> void:
	if v != _lid_rest:
		_lid_rest = v
		_place()


func idle(blink_val: float, head: Transform3D) -> void:
	transform = head
	if absf(blink_val - _blink) > 1e-4:
		_blink = blink_val
		_place()


# Fits the lash arches to the current posed head's lid rings and places them.
func follow(verts: PackedVector3Array) -> void:
	if anchors.is_empty():
		visible = false
		return
	var ring_l: PackedInt32Array = anchors["l"]["ring"]
	var ring_r: PackedInt32Array = anchors["r"]["ring"]
	var fore: PackedInt32Array = anchors["fore"]
	var maxi_v := 0
	for arr in [ring_l, ring_r, fore]:
		for i in arr:
			maxi_v = maxi(maxi_v, i)
	if verts.size() <= maxi_v:
		visible = false
		return
	visible = true
	var fr: Dictionary = SkinMap.head_frame(verts, ring_l, ring_r, fore)
	var b: Basis = fr["basis"]
	var sc: float = float(fr["scale"]) / float(anchors["rest_scale"])
	var rb_inv: Basis = (anchors["rest_basis"] as Basis).inverse()
	var hb := b * rb_inv
	var hb_inv := hb.inverse()
	for s in ["l", "r"]:
		var ring: PackedInt32Array = anchors[s]["ring"]
		var lc: Vector3 = SkinMap.centroid(verts, ring)
		var off: Vector3 = anchors[s]["off"]
		var c := lc + b * off * float(fr["scale"])
		_frame[s] = {"c": c, "hb": hb, "sc": sc}
		if not _built:
			# Express the lid-ring vertices in the eye's rest-oriented local frame (metres, eye centre = 0)
			var pts: Array[Vector3] = []
			for vi in ring:
				pts.append(hb_inv * (verts[vi] - c) / maxf(sc, 1e-5))
			(_upper[s] as MeshInstance3D).mesh = _build_lash_strip(pts, s == "l", true)
			(_lower[s] as MeshInstance3D).mesh = _build_lash_strip(pts, s == "l", false)
	_built = true
	_place()


func _place() -> void:
	# Match skin.gdshader lid_shift() rotation angles about the eye centre (+x axis)
	var ang_up := _blink * 0.66 + (1.0 - _blink) * _lid_rest.x
	var ang_lo := _blink * -0.14 + (1.0 - _blink) * -_lid_rest.y
	for s in ["l", "r"]:
		if not _frame.has(s):
			continue
		var f: Dictionary = _frame[s]
		var hb: Basis = f["hb"]
		var sc: float = float(f["sc"])
		var c: Vector3 = f["c"]
		var bu := (hb * Basis(Vector3.RIGHT, ang_up)).scaled(Vector3(sc, sc, sc))
		var bl := (hb * Basis(Vector3.RIGHT, ang_lo)).scaled(Vector3(sc, sc, sc))
		(_upper[s] as MeshInstance3D).transform = Transform3D(bu, c)
		(_lower[s] as MeshInstance3D).transform = Transform3D(bl, c)


# Builds a smooth curved lash fan along the upper (or lower) lid margin from the actual lid-ring points.
# In local eye space: +x is body left, +y is up, +z is forward.
# For the left eye (is_left=true): inner corner is -x, outer corner is +x.
# For the right eye (is_left=false): inner corner is +x, outer corner is -x.
static func _build_lash_strip(pts: Array[Vector3], is_left: bool, is_upper: bool) -> ArrayMesh:
	var dir_out := 1.0 if is_left else -1.0
	# Separate upper vs lower margin vertices by local y relative to ring midpoint
	var y_mid := 0.0
	var x_min := 1e9
	var x_max := -1e9
	for p in pts:
		y_mid += p.y
		x_min = minf(x_min, p.x)
		x_max = maxf(x_max, p.x)
	y_mid /= maxf(1.0, float(pts.size()))
	var x_span := maxf(x_max - x_min, 0.018)
	var x_mid := 0.5 * (x_min + x_max)

	# Fit a smooth arch across 20 samples from inner (u=0) to outer (u=1) corner
	var segs_u := 20
	var segs_v := 4
	var roots: Array[Vector3] = []
	for i in segs_u + 1:
		var u := float(i) / float(segs_u)
		# Span from 8% past inner corner to 96% at outer corner
		var t_x := lerpf(-0.44, 0.47, u) * dir_out
		var x := x_mid + t_x * x_span
		# Find weighted y, z of the closest lid-ring vertices on the upper or lower side
		var wy := 0.0
		var wz := 0.0
		var wsum := 0.0
		for p in pts:
			if is_upper and p.y < y_mid - 0.0012:
				continue
			if not is_upper and p.y > y_mid + 0.0012:
				continue
			var dx := (p.x - x) / (x_span * 0.22)
			var w := exp(-0.5 * dx * dx)
			wy += p.y * w
			wz += p.z * w
			wsum += w
		var y := wy / maxf(wsum, 1e-6) if wsum > 1e-5 else (y_mid + (0.0048 if is_upper else -0.0032))
		var z := wz / maxf(wsum, 1e-6) if wsum > 1e-5 else 0.0095
		# The face is not shrunk, so roots tuck directly into the outer lid rim (0.2 mm inward along local radial)
		var r_dir := Vector3(x * 0.35, y * 0.35, maxf(z, 0.004)).normalized()
		var root_p := Vector3(x, y, z) - r_dir * 0.0002
		if is_upper:
			root_p.y -= 0.0002
		# Keep safely outside the eyeball surface (radius 10.6 mm + cornea bulge)
		var min_r := 0.0117
		if root_p.length() < min_r and root_p.length_squared() > 1e-12:
			root_p = root_p.normalized() * min_r
		roots.append(root_p)

	# Smooth the root curve twice so it never zigzags across coarse vertices
	for _pass in 2:
		var sm: Array[Vector3] = roots.duplicate()
		for i in range(1, roots.size() - 1):
			sm[i] = roots[i - 1] * 0.25 + roots[i] * 0.5 + roots[i + 1] * 0.25
		roots = sm

	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	var grid: Array = []   # [i][j] -> [pos, normal]
	for i in segs_u + 1:
		var u := float(i) / float(segs_u)
		var rp := roots[i]
		# Feminine lash length profile: delicate at inner corner, fuller and subtly winged at outer third
		var len_profile: float
		if is_upper:
			len_profile = (0.0028 + 0.0034 * smoothstep(0.08, 0.80, u)) * (1.0 - 0.14 * smoothstep(0.88, 1.0, u))
		else:
			# Subtle lower lashes mostly along outer 60% of lower lid
			len_profile = 0.0014 * smoothstep(0.32, 0.78, u) * (1.0 - 0.25 * smoothstep(0.88, 1.0, u))
		# Splay gently outward toward outer corner and curl gracefully upward (upper) or softly down (lower)
		var splay_x := dir_out * lerpf(-0.12, 0.45, u)
		var row: Array = []
		for j in segs_v + 1:
			var v := float(j) / float(segs_v)
			var curl_y: float
			var fwd_z: float
			if is_upper:
				# Emerges cleanly from lid rim and curls gracefully upward
				fwd_z = v * (1.0 - 0.22 * v * v)
				curl_y = 0.06 * v + 0.76 * v * v
			else:
				fwd_z = v * 0.92
				curl_y = -0.32 * v - 0.18 * v * v
			var off_v := Vector3(splay_x * v * 0.35, curl_y, fwd_z) * len_profile
			var pos := rp + off_v
			var nrm := Vector3(splay_x * 0.2, 0.7 if is_upper else -0.7, 0.7).normalized()
			row.append([pos, nrm])
		grid.append(row)

	var opacity := 0.95 if is_upper else 0.72
	var kind := 1.0 if is_upper else 0.0
	for i in segs_u:
		var u0 := float(i) / float(segs_u)
		var u1 := float(i + 1) / float(segs_u)
		for j in segs_v:
			var v0 := float(j) / float(segs_v)
			var v1 := float(j + 1) / float(segs_v)
			var a: Array = grid[i][j]
			var b: Array = grid[i + 1][j]
			var c: Array = grid[i + 1][j + 1]
			var d: Array = grid[i][j + 1]
			var col := Color(opacity, kind, 0.0, 1.0)
			for tri in [[a, u0, v0], [b, u1, v0], [c, u1, v1], [a, u0, v0], [c, u1, v1], [d, u0, v1]]:
				st.set_color(col)
				st.set_normal(tri[0][1])
				st.set_uv(Vector2(tri[1], tri[2]))
				st.add_vertex(tri[0][0])
	return st.commit()
