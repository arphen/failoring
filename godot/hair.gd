# Long feminine wavy/curled hair for the mannequin (Look > Hair > "Long (mine)"): built from the body itself, so it
# fits any preset, measurements and face. Look only: the cloth does not collide with it.
#
#   cap      the scalp (matching skin.gdshader hair_mask) lifted gently off the head with a natural off-center part
#   parted   curved arched ribbons originating along the top part line, sweeping smoothly outward over the crown and
#            temples (covering the temples seamlessly without bald gaps or a top shelf)
#   framing  soft S-waved face-framing locks sweeping gracefully past the temples/cheeks (including a subtle curtain
#            wave on the wearer's left cheek)
#   locks    three continuous 360-degree layers of curved 3-vertex-wide arched ribbons falling from the crown and sides
#            to just past the shoulders with soft loose curls/waves at the ends, resting cleanly over/behind the
#            shoulders (no tangled clump on the center of the chest, no side gaps)
#
# Built once from the standing body in the body node's space, in the frame of the head (skin.gd head_frame), and placed
# on the posed head every frame by follow(), as the eyes are.
extends Node3D

const SkinMap = preload("res://skin.gd")
const SHADER := preload("res://shaders/hair.gdshader")
const SCALP_C := Vector3(0.0, 0.672, 0.030)   # skin.gd / skin.gdshader scalp_c (base mesh rest space)
const PART_X := 0.011                         # slight natural off-center part (+x = wearer's left / viewer's right)

var anchors := {}
var _mi: MeshInstance3D
var _mat: ShaderMaterial
var _rest_basis := Basis()
var _rest_mid := Vector3.ZERO
var _rest_scale := 1.0
var _built := false
var _base := PackedFloat32Array()
var _tris := PackedInt32Array()
var _nb := 0
var length_scale := 1.0     # 1: medium-long, falling just past the shoulders with loose wavy ends


func _init() -> void:
	_mi = MeshInstance3D.new()
	_mi.name = "HairMesh"
	_mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
	add_child(_mi)
	_mat = ShaderMaterial.new()
	_mat.shader = SHADER
	_mi.material_override = _mat


func setup(eye_anchors: Dictionary, base: PackedFloat32Array, tris: PackedInt32Array, nb: int) -> void:
	anchors = eye_anchors
	_base = base
	_tris = tris
	_nb = nb
	_built = false


func set_color(c: Color) -> void:
	_mat.set_shader_parameter("hair_col", c)


func idle(head: Transform3D) -> void:
	transform = head


func follow(verts: PackedVector3Array) -> void:
	if anchors.is_empty() or verts.size() < _nb or _nb == 0:
		visible = false
		return
	var fr: Dictionary = SkinMap.head_frame(verts, anchors["l"]["ring"], anchors["r"]["ring"], anchors["fore"])
	var mid := (SkinMap.centroid(verts, anchors["l"]["ring"]) + SkinMap.centroid(verts, anchors["r"]["ring"])) * 0.5
	if not _built:
		_rest_basis = fr["basis"]
		_rest_scale = float(fr["scale"])
		_rest_mid = mid
		_build(verts)
		_built = true
	visible = true
	var sc := float(fr["scale"]) / _rest_scale
	var b: Basis = (fr["basis"] as Basis) * _rest_basis.inverse()
	_mi.transform = Transform3D(b.scaled(Vector3(sc, sc, sc)), mid) * Transform3D(Basis(), -_rest_mid)


# The skin shader's scalp mask (skin.gdshader hair_mask) on a base-mesh rest position.
static func hair_mask(p: Vector3) -> float:
	var d := p - SCALP_C
	var r := maxf(d.length(), 1e-5)
	var dir := d / r
	var az := atan2(dir.x, dir.z)
	var el := asin(clampf(dir.y, -1.0, 1.0))
	var c1 := cos(az)
	var c2 := cos(2.0 * az)
	var line := deg_to_rad(-3.5 + 40.0 * c1 - 5.5 * c2) - deg_to_rad(6.0) * exp(-pow((absf(az) - 0.7) / 0.22, 2.0))
	var soft := deg_to_rad(3.0) + deg_to_rad(2.0) * maxf(c1, 0.0)
	var m := smoothstep(line - soft, line + soft, el)
	var ear := Vector3(signf(p.x) * 0.068, 0.633, 0.018)
	var de := (p - ear) / Vector3(0.03, 0.04, 0.034)
	m *= smoothstep(0.85, 1.15, de.length())
	m *= smoothstep(0.585, 0.60, p.y)
	return m


# Emits a 3-vertex-wide curved (arched) ribbon along `pts` with smooth fanned normals and root->tip tangents.
# arch_h: how much the center spine puffs outward relative to the edges (gives 3D cylindrical volume).
static func _emit_curved_ribbon(st: SurfaceTool, pts: Array, axis: Vector3, half_w0: float, half_w1: float,
		shade: float, layer_val: float, arch_k: float = 0.26, radial_center_y: float = -1e9) -> void:
	var n := pts.size()
	if n < 3:
		return
	var rows := []
	for s in n:
		var pa: Vector3 = pts[maxi(s - 1, 0)]
		var pb: Vector3 = pts[mini(s + 1, n - 1)]
		var t := (pb - pa).normalized()
		var p: Vector3 = pts[s]
		var out: Vector3
		if radial_center_y > -1e8:
			out = (p - Vector3(axis.x, radial_center_y, axis.z)).normalized()
		else:
			out = Vector3(p.x - axis.x, 0.0, p.z - axis.z).normalized()
		out = (out - t * out.dot(t))
		if out.length() < 1e-5:
			out = Vector3(0.0, 0.0, 1.0)
		else:
			out = out.normalized()
		var side := t.cross(out).normalized()
		var f := float(s) / float(n - 1)
		# Gently taper width at both root (first 12%) and tip so no blunt ribbon edge ever shows
		var root_taper := lerpf(0.62, 1.0, smoothstep(0.0, 0.12, f))
		var hw := lerpf(half_w0 * root_taper, half_w1, f * f)
		var arch := hw * arch_k
		var p_l := p - side * hw
		var p_c := p + out * arch
		var p_r := p + side * hw
		var n_l := (out - side * 0.42).normalized()
		var n_c := out
		var n_r := (out + side * 0.42).normalized()
		rows.append([p_l, p_c, p_r, n_l, n_c, n_r, t, f])

	var col := Color(shade, 1.0, layer_val, 1.0)
	for s in n - 1:
		var ra: Array = rows[s]
		var rb: Array = rows[s + 1]
		# Left half quad: [L_a, C_a, C_b, L_b], Right half quad: [C_a, R_a, R_b, C_b]
		var pairs := [[0, 1, 0.0, 0.5], [1, 2, 0.5, 1.0]]
		for pr in pairs:
			var ia: int = pr[0]
			var ib: int = pr[1]
			var ua: float = pr[2]
			var ub: float = pr[3]
			var qv := [
				[ra[ia], ra[ia + 3], ra[6], Vector2(ua, ra[7])],
				[ra[ib], ra[ib + 3], ra[6], Vector2(ub, ra[7])],
				[rb[ib], rb[ib + 3], rb[6], Vector2(ub, rb[7])],
				[rb[ia], rb[ia + 3], rb[6], Vector2(ua, rb[7])],
			]
			for q in [0, 1, 2, 0, 2, 3]:
				st.set_color(col)
				st.set_normal(qv[q][1])
				st.set_uv(qv[q][3])
				st.set_tangent(Plane(qv[q][2], 1.0))
				st.add_vertex(qv[q][0])


func _build(v: PackedVector3Array) -> void:
	var nb := _nb
	var nrm := PackedVector3Array()
	nrm.resize(nb)
	for t in _tris.size() / 3:
		var a := _tris[3 * t]
		var b := _tris[3 * t + 1]
		var c := _tris[3 * t + 2]
		if a >= nb or b >= nb or c >= nb:
			continue
		var n := (v[b] - v[a]).cross(v[c] - v[a])
		nrm[a] += n
		nrm[b] += n
		nrm[c] += n

	var mask := PackedFloat32Array()
	mask.resize(nb)
	var top := -1e9
	var scalp_sum := Vector3.ZERO
	var scalp_n := 0
	for i in nb:
		var rp := Vector3(_base[3 * i], _base[3 * i + 1], _base[3 * i + 2])
		mask[i] = hair_mask(rp) if rp.y > 0.55 else 0.0
		if mask[i] > 0.5:
			scalp_sum += v[i]
			scalp_n += 1
			top = maxf(top, v[i].y)
	if scalp_n == 0:
		return
	var axis := scalp_sum / float(scalp_n)
	var crown := top
	var head_cy := crown - 0.105

	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)

	# 1. Sculpted scalp cap (sits snugly 3.5..9 mm above skull with a soft natural part dip along PART_X)
	for t in _tris.size() / 3:
		var ids := [_tris[3 * t], _tris[3 * t + 1], _tris[3 * t + 2]]
		if ids[0] >= nb or ids[1] >= nb or ids[2] >= nb:
			continue
		if mask[ids[0]] < 0.05 or mask[ids[1]] < 0.05 or mask[ids[2]] < 0.05:
			continue
		for i in ids:
			var n := nrm[i].normalized()
			var crown_t := clampf((v[i].y - (crown - 0.13)) / 0.13, 0.0, 1.0)
			# Natural soft volume either side of the part line, subtly tucked at the part itself
			var dx_part := absf((v[i].x - axis.x) - PART_X)
			var part_dip := 1.0 - 0.55 * exp(-pow(dx_part / 0.009, 2.0)) * smoothstep(crown - 0.08, crown - 0.01, v[i].y)
			var lift := (0.0035 + 0.0065 * crown_t) * part_dip
			var p := v[i] + n * lift
			# Strands on the cap flow outward from the part line and down
			var side_sign := 1.0 if (v[i].x - axis.x) >= PART_X else -1.0
			var flow := Vector3(side_sign * 0.55 * crown_t, -0.85, -0.35 * (1.0 - crown_t)).normalized()
			var tang := (flow - n * n.dot(flow))
			tang = tang.normalized() if tang.length() > 1e-4 else Vector3(0.0, -1.0, 0.0)
			st.set_color(Color(0.45, 0.0, 0.0, mask[i]))
			st.set_normal(n)
			st.set_uv(Vector2(fposmod(atan2(p.x - axis.x, p.z - axis.z) * 5.0, 1.0), (crown - p.y) * 4.5))
			st.set_tangent(Plane(tang, 1.0))
			st.add_vertex(p)

	# Body radial outline table (azimuth x 1 cm height slabs) for smooth shoulder/neck clearance
	var bins := 96
	var y_lo := crown - 0.54
	var slabs := int(ceil((crown - y_lo) / 0.01)) + 1
	var rad := PackedFloat32Array()
	rad.resize(bins * slabs)
	for i in nb:
		var p := v[i]
		if p.y < y_lo or p.y > crown + 0.02:
			continue
		var dx := p.x - axis.x
		var dz := p.z - axis.z
		var az := atan2(dx, dz)
		var bi := posmod(int(floor((az + PI) / TAU * float(bins))), bins)
		var si := clampi(int((crown - p.y) / 0.01), 0, slabs - 1)
		var r := sqrt(dx * dx + dz * dz)
		if r > rad[si * bins + bi]:
			rad[si * bins + bi] = r

	var radius_at := func(az: float, y: float) -> float:
		var bi := posmod(int(floor((az + PI) / TAU * float(bins))), bins)
		var si := clampi(int((crown - y) / 0.01), 0, slabs - 1)
		var acc := 0.0
		var cnt := 0
		for ds in range(-2, 3):
			var row := clampi(si + ds, 0, slabs - 1)
			var best := 0.0
			for db in [-1, 0, 1]:
				best = maxf(best, rad[row * bins + posmod(bi + db, bins)])
			if best > 0.0:
				acc += best
				cnt += 1
		return acc / float(maxi(cnt, 1))

	# Spherical radius of the skull around (axis.x, head_cy, axis.z) for smooth parted top locks
	var scalp_pts: Array[Vector3] = []
	for i in nb:
		if mask[i] > 0.25:
			scalp_pts.append(v[i])

	var skull_surface := func(dir: Vector3) -> Vector3:
		var d := dir.normalized()
		var c := Vector3(axis.x, head_cy, axis.z)
		var r_acc := 0.0
		var w_acc := 0.0
		for sp in scalp_pts:
			var rel := sp - c
			var rl := rel.length()
			if rl < 0.02:
				continue
			var dp := (rel / rl).dot(d)
			if dp > 0.90:
				var w := pow((dp - 0.90) / 0.10, 2.0)
				r_acc += rl * w
				w_acc += w
		var r := (r_acc / w_acc) if w_acc > 1e-4 else 0.105
		return c + d * r

	var rng := RandomNumberGenerator.new()
	rng.seed = 4219

	# 2. Parted Crown & Temple Sweep Locks: originate along the part line (PART_X) from front hairline over the
	#    crown, arching gracefully out to left (+1) and right (-1) and wrapping far enough down the sides/back
	#    that they blend seamlessly into the hanging locks with zero horizontal seam.
	for side_i in [-1, 1]:
		var sgn := float(side_i)
		var n_part := 34
		for k in n_part:
			var t_fb := float(k) / float(n_part - 1)   # 0 front hairline .. 1 back of crown
			var pitch0 := lerpf(0.75, -1.18, t_fb) + rng.randf_range(-0.025, 0.025)
			var pts := []
			var steps := 16
			var max_roll := lerpf(1.36, 1.52, smoothstep(0.0, 0.45, t_fb))
			var lift_base := 0.0075 + 0.0040 * rng.randf()
			for j in steps + 1:
				var u := float(j) / float(steps)
				var roll := lerpf(0.032, max_roll, u) * sgn
				var pitch := pitch0 - u * lerpf(0.26, 0.16, t_fb)
				var sy := cos(pitch) * cos(roll)
				var sz := sin(pitch) * cos(roll)
				var sx := sin(roll)
				var base_p: Vector3 = skull_surface.call(Vector3(sx, sy, sz))
				# Gentle natural crown puff away from the part line, tapering flush back into the side locks at u -> 1
				var puff := lift_base * (0.45 + 0.90 * sin(u * PI * 0.92))
				var out_d := (base_p - Vector3(axis.x, head_cy, axis.z)).normalized()
				var p := base_p + out_d * puff
				p.x += PART_X * (1.0 - smoothstep(0.0, 0.35, u))
				pts.append(p)
			var shade := rng.randf_range(0.15, 0.92)
			var hw := 0.0125 + 0.003 * rng.randf()
			_emit_curved_ribbon(st, pts, axis, hw, hw * 0.72, shade, 0.82, 0.22, head_cy)

	# 3. Continuous 3-Layer Wavy/Curled Hanging Locks:
	#    No shoulder wings! Side locks curve smoothly around the neck either:
	#      - behind the shoulders (|az| -> 136..172 deg, where the upper back is narrow), or
	#      - forward beside the neck onto the outer collarbones (|az| -> 40..54 deg, soft framing).
	var layer_cfg := [
		{"n": 72, "off": 0.006, "hw": 0.0170, "len": 0.395, "amp": 0.006, "curl": 0.0035, "lv": 0.20},
		{"n": 88, "off": 0.011, "hw": 0.0145, "len": 0.430, "amp": 0.010, "curl": 0.0065, "lv": 0.64},
		{"n": 64, "off": 0.016, "hw": 0.0125, "len": 0.445, "amp": 0.012, "curl": 0.0085, "lv": 1.00},
	]

	for li in layer_cfg.size():
		var cfg: Dictionary = layer_cfg[li]
		var n_az: int = cfg["n"]
		var off: float = cfg["off"]
		var hw_base: float = cfg["hw"]
		var len_base: float = cfg["len"]
		var amp_base: float = cfg["amp"]
		var curl_base: float = cfg["curl"]
		var lv: float = cfg["lv"]

		for k in n_az:
			var az := -PI + (float(k) + 0.5 + 0.31 * float(li) + rng.randf_range(-0.20, 0.20)) / float(n_az) * TAU
			var aa := absf(az)
			if aa < deg_to_rad(54.0):
				continue

			# Root starts high and tucked cleanly under the parted crown locks
			var side_factor := 1.0 - smoothstep(deg_to_rad(55.0), deg_to_rad(135.0), aa)
			var y0 := crown - lerpf(0.016, 0.036, side_factor) - rng.randf_range(0.0, 0.010)
			var back_bonus := 0.048 * smoothstep(deg_to_rad(90.0), deg_to_rad(165.0), aa)
			var layer_var := rng.randf_range(-0.022, 0.020)
			var y1 := crown - (len_base + back_bonus - 0.055 * side_factor + layer_var) * length_scale

			var phase := rng.randf() * TAU
			var wl := rng.randf_range(0.095, 0.140)
			var amp := amp_base * rng.randf_range(0.8, 1.2)
			var curl_a := curl_base * rng.randf_range(0.75, 1.25)
			var drift := rng.randf_range(-0.07, 0.07)
			var shade := rng.randf_range(0.08, 0.96)
			var hw := hw_base * rng.randf_range(0.88, 1.14)

			# Route every lock cleanly PAST the shoulder crest (never over the wide outer deltoid at 75..128 deg!)
			var target_shift := 0.0
			if aa < deg_to_rad(138.0):
				# Front-side locks (54..76 deg, outer layers): drape softly down the sides of the neck onto the
				# outer collarbone (|az| ~ 42..56 deg). Everything else glides smoothly behind the shoulder (|az| >= 134 deg).
				var front_lock := (li >= 1) and (aa < deg_to_rad(74.0)) and (rng.randf() < 0.34)
				if front_lock:
					var want_az := signf(az) * lerpf(deg_to_rad(42.0), deg_to_rad(56.0), rng.randf())
					target_shift = want_az - az
				else:
					var t_back := clampf((aa - deg_to_rad(54.0)) / deg_to_rad(84.0), 0.0, 1.0)
					var want_back := signf(az) * lerpf(deg_to_rad(134.0), deg_to_rad(158.0), t_back)
					var blend := 1.0 - smoothstep(deg_to_rad(124.0), deg_to_rad(138.0), aa)
					target_shift = (want_back - az) * blend

			var segs := maxi(16, int((y0 - y1) / 0.011))
			var ang := PackedFloat32Array()
			var need := PackedFloat32Array()
			ang.resize(segs + 1)
			need.resize(segs + 1)
			for s in segs + 1:
				var f := float(s) / float(segs)
				var y := lerpf(y0, y1, f)
				var drop := y0 - y
				# Shift smoothly below ear height (drop 0.10..0.24 m) so locks pass behind/beside the neck cleanly
				ang[s] = az + drift * smoothstep(0.08, 0.36, drop) + target_shift * smoothstep(0.08, 0.23, drop)
				need[s] = float(radius_at.call(ang[s], y)) + 0.005 + 0.004 * float(li)
			for s in range(segs - 1, -1, -1):
				need[s] = maxf(need[s], need[s + 1] - 0.009)

			var r_prev := 0.0
			var widest := false
			var slope := lerpf(0.0035, 0.0065, smoothstep(deg_to_rad(110.0), deg_to_rad(155.0), aa))
			var pts := []
			for s in segs + 1:
				var f := float(s) / float(segs)
				var y := lerpf(y0, y1, f)
				var drop := y0 - y
				var r: float = float(radius_at.call(ang[s], y)) + lerpf(0.001, off, smoothstep(0.0, 0.09, drop))
				if s > 0 and r < r_prev:
					widest = true
				if widest:
					r = clampf(r, r_prev - 0.0035, r_prev + slope)
				r = maxf(r, need[s])
				r_prev = r

				var wave_env := smoothstep(0.12, 0.34, drop)
				var curl_env := smoothstep(0.55, 0.98, f)
				var w_lat := amp * sin(TAU * drop / wl + phase) * wave_env
				var curl_th := TAU * drop / (wl * 0.78) + phase * 1.3
				var c_lat := curl_a * sin(curl_th) * curl_env
				var c_rad := curl_a * 0.40 * cos(curl_th) * curl_env
				var a2 := ang[s] + (w_lat + c_lat) / maxf(r, 0.06)
				var r2 := maxf(r + 0.18 * w_lat + c_rad, need[s])
				pts.append(Vector3(axis.x + sin(a2) * r2, y, axis.z + cos(a2) * r2))

			_emit_curved_ribbon(st, pts, axis, hw, hw * 0.62, shade, lv, 0.28)

	# 4. Soft Cohesive Face-Framing Curtain/Side Waves:
	#    Start smoothly along the upper forehead corners/temples, curving gently beside the cheeks and resting softly
	#    around the outer collarbones (including the soft side-swept wave on the wearer's left / viewer's right).
	var framing_specs := [
		# [side (+1 left / -1 right), az_start_deg, az_mid_deg, az_end_deg, len_m, half_w, wave_amp, lift_extra, phase]
		[1.0,  28.0, 42.0, 48.0, 0.35, 0.0130, 0.0070, 0.009, 0.2],
		[1.0,  38.0, 48.0, 53.0, 0.37, 0.0150, 0.0080, 0.011, 1.0],
		[1.0,  47.0, 54.0, 57.0, 0.38, 0.0160, 0.0085, 0.012, 1.9],
		[1.0,  55.0, 60.0, 62.0, 0.39, 0.0160, 0.0085, 0.013, 2.7],
		[-1.0, 34.0, 48.0, 54.0, 0.35, 0.0140, 0.0070, 0.009, 0.6],
		[-1.0, 45.0, 55.0, 60.0, 0.37, 0.0155, 0.0080, 0.011, 1.5],
		[-1.0, 54.0, 62.0, 65.0, 0.38, 0.0160, 0.0085, 0.012, 2.4],
	]
	for sp in framing_specs:
		var sgn: float = sp[0]
		var az0 := deg_to_rad(float(sp[1])) * sgn
		var az_mid := deg_to_rad(float(sp[2])) * sgn
		var az1 := deg_to_rad(float(sp[3])) * sgn
		var flen := float(sp[4]) * length_scale
		var hw: float = sp[5]
		var wamp: float = sp[6]
		var extra: float = sp[7]
		var ph: float = sp[8]
		var y0 := crown - 0.018
		var y1 := y0 - flen
		var segs := 24
		var pts := []
		var r_prev := 0.0
		for s in segs + 1:
			var f := float(s) / float(segs)
			var y := lerpf(y0, y1, f)
			var a_base := lerpf(lerpf(az0, az_mid, f), lerpf(az_mid, az1, f), f)
			var body_r := float(radius_at.call(a_base, y))
			var r := body_r + lerpf(0.001, extra, smoothstep(0.0, 0.30, f))
			if s > 6:
				r = clampf(r, r_prev - 0.0035, r_prev + 0.005)
			r = maxf(r, body_r + 0.005)
			r_prev = r
			var wave := wamp * sin(f * TAU * 1.35 + ph) * smoothstep(0.22, 0.88, f)
			var a2 := a_base + wave / maxf(r, 0.06)
			pts.append(Vector3(axis.x + sin(a2) * (r + 0.20 * wave), y, axis.z + cos(a2) * (r + 0.20 * wave)))
		_emit_curved_ribbon(st, pts, axis, hw, hw * 0.65, rng.randf_range(0.42, 0.90), 0.94, 0.26)

	_mi.mesh = st.commit()
