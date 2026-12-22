# Cloth display data for the editor view. Per display vertex: smooth seam-welded normals (C++ get_display_normals),
# pattern (u,v) in metres, strain and curvature (UV2), seam/hem proximity + face side + grain angle (CUSTOM0), and
# dynamic body + fold-valley + cloth-layer occlusion in vertex colour alpha.
#
# Winding & thickness: solver triangles are CCW seen from outside, while Godot's front faces are CW (see body_loader.gd).
# Every fabric surface emits an outer face (CW, outward normal), an inner wrong-side face (CW from inside, inward normal),
# and rounded beveled border rims along unsewn free edges (hems, necklines, cuffs, lapels, holes) driven by each fabric's
# physical thickness. Outer vertices stay at indices 0..nd-1 so callers inspecting surface arrays see them unchanged.
class_name ClothShade
extends RefCounted

const Look = preload("res://look.gd")

const AO_CELL := 0.02     # m, fallback body distance grid cell
const AO_FAR := 0.06      # m, distances past this count as open air
const AO_GAP := 0.035     # m, fallback distance at which the contact term is fully open
const CUSTOM0_FLAGS := Mesh.ARRAY_CUSTOM_RGBA_FLOAT << Mesh.ARRAY_FORMAT_CUSTOM0_SHIFT

var _q: Dictionary = Look.quality("medium")
var _tick := 0
var _nd := 0
var _idx := PackedInt32Array()          # raw CCW display triangles (sim.get_display_indices)
var _rest := PackedVector2Array()       # pattern (u,v) per display vertex
var _uv_solid := PackedVector2Array()   # static UVs for outer + inner + rim vertices
var _custom0_solid := PackedFloat32Array()  # static (seam_prox, hem_prox, face_kind, grain_angle) per solidified vertex
var _thick_out := PackedFloat32Array()  # per display vertex outward shell offset, m
var _thick_in := PackedFloat32Array()   # per display vertex inward shell offset, m
var _border_edges := PackedInt32Array() # unsewn free CCW display boundary edges [u, v, ...]
var _s2 := PackedFloat32Array()         # flat-pattern area summed over each display vertex's triangles
var _h := 0.04                          # typical display triangle size, m
var _groups: Array = []                 # [{idx: PackedInt32Array, mat: ShaderMaterial}], one per fabric (CW solidified)
var _mats := {}                         # fabric id -> ShaderMaterial
var _body_stand := PackedVector3Array() # standing body positions (fallback when live_body is not passed)
var _org := Vector3.ZERO                # fallback GDScript body distance grid origin
var _dims := Vector3i.ZERO
var _grid := PackedFloat32Array()
var _ao := PackedFloat32Array()         # per display vertex, colour alpha
var _sc := PackedVector2Array()         # per display vertex (strain, curvature), each in [-1, 1]
var _cached := false
var _use_native := false


func set_quality(level: String) -> void:
	_q = Look.quality(level)
	_tick = 0
	_cached = false
	for fid in _mats.keys():
		(_mats[fid] as ShaderMaterial).set_shader_parameter("weave_on", 1.0 if bool(_q["weave"]) else 0.0)


# Once per build. meta: plan_loader build result (n, ranges, uv); edges: midpoint edge pairs (editor mesh_edges);
# pieces: the merged pieces with their fabric & grain; body: standing body positions; disp_idx: raw CCW display triangles;
# border_edges: optional free CCW boundary edges; edge_dists: optional per-vertex (seam_dist, hem_dist) in metres.
func setup(meta: Dictionary, edges: PackedInt32Array, pieces: Array, default_fabric: String, body: PackedVector3Array,
		disp_idx: PackedInt32Array, border_edges := PackedInt32Array(), edge_dists := PackedVector2Array()) -> void:
	_use_native = ClassDB.class_exists("FailoringSim")
	var n: int = meta["n"]
	var ecount := edges.size() / 2
	_nd = n + ecount
	_idx = disp_idx
	_border_edges = border_edges
	_body_stand = body
	_rest = PackedVector2Array()
	_rest.resize(_nd)
	var piece_of := PackedInt32Array()
	piece_of.resize(_nd)
	var grain_of := PackedFloat32Array()
	grain_of.resize(_nd)
	var fabric_of: Array = []
	for pi in pieces.size():
		var pc: Dictionary = pieces[pi]
		var pid := String(pc["id"])
		fabric_of.append(String(pc.get("fabric", default_fabric)))
		var g_ang := float(pc.get("grain", 0.0))
		var r: Dictionary = meta["ranges"][pid]
		var uv: PackedVector2Array = meta["uv"][pid]
		var f0: int = r["first"]
		for k in uv.size():
			_rest[f0 + k] = uv[k]
			piece_of[f0 + k] = pi
			grain_of[f0 + k] = g_ang
	for e in ecount:
		var a: int = edges[2 * e]
		var b: int = edges[2 * e + 1]
		_rest[n + e] = (_rest[a] + _rest[b]) * 0.5
		piece_of[n + e] = piece_of[a]
		grain_of[n + e] = grain_of[a]

	# Per-vertex fabric thickness and seam/hem proximity attributes
	var has_ed := edge_dists.size() == _nd
	_thick_out = PackedFloat32Array()
	_thick_out.resize(_nd)
	_thick_in = PackedFloat32Array()
	_thick_in.resize(_nd)
	var seam_prox := PackedFloat32Array()
	seam_prox.resize(_nd)
	var hem_prox := PackedFloat32Array()
	hem_prox.resize(_nd)
	for i in _nd:
		var fid := default_fabric
		if piece_of[i] < fabric_of.size():
			fid = fabric_of[piece_of[i]]
		var sp := clampf(1.0 - edge_dists[i].x / 0.015, 0.0, 1.0) if has_ed else 0.0
		var hp := clampf(1.0 - edge_dists[i].y / 0.025, 0.0, 1.0) if has_ed else 0.0
		seam_prox[i] = sp
		hem_prox[i] = hp
		var th := Look.fabric_thickness(fid)
		# Taper shell thickness smoothly to 0 right on sewn stitch lines (recovers full thickness 4 mm away)
		# so sewn joins stay 100% watertight at any fold angle while free hems/cuffs/lapels keep full thickness.
		var seam_taper := smoothstep(0.0, 0.004, edge_dists[i].x) if has_ed else 1.0
		var t_eff := th * seam_taper
		var t_in := minf(t_eff * 0.30, 0.0006)
		_thick_in[i] = t_in
		_thick_out[i] = t_eff - t_in

	# Flat-pattern areas and CW solidified index groups (outer + inner + beveled border rim per fabric)
	var ntri := _idx.size() / 3
	_s2 = PackedFloat32Array()
	_s2.resize(_nd)
	var len_sum := 0.0
	var by_fab := {}
	var order: Array = []
	for t in ntri:
		var a := _idx[3 * t]
		var b := _idx[3 * t + 1]
		var c := _idx[3 * t + 2]
		var p := _rest[a]
		var q := _rest[b] - p
		var r := _rest[c] - p
		var a2 := 0.5 * absf(q.x * r.y - q.y * r.x)
		_s2[a] += a2
		_s2[b] += a2
		_s2[c] += a2
		len_sum += sqrt(2.0 * a2)
		var fid := default_fabric
		if piece_of[a] < fabric_of.size():
			fid = fabric_of[piece_of[a]]
		if not by_fab.has(fid):
			by_fab[fid] = PackedInt32Array()
			order.append(fid)
		var arr: PackedInt32Array = by_fab[fid]
		# Outer shell: flip CCW (a, b, c) -> CW (a, c, b) for Godot front faces
		arr.append(a)
		arr.append(c)
		arr.append(b)
		# Inner wrong-side shell: (nd + a, nd + b, nd + c) is CW seen from inside the garment
		arr.append(_nd + a)
		arr.append(_nd + b)
		arr.append(_nd + c)
		by_fab[fid] = arr

	var nb := _border_edges.size() / 2
	for k in nb:
		var u := _border_edges[2 * k]
		var v := _border_edges[2 * k + 1]
		if u < 0 or u >= _nd or v < 0 or v >= _nd:
			continue
		var fid := default_fabric
		if piece_of[u] < fabric_of.size():
			fid = fabric_of[piece_of[u]]
		if not by_fab.has(fid):
			continue
		var base := 2 * _nd + 4 * k
		var arr: PackedInt32Array = by_fab[fid]
		arr.append(base + 0)
		arr.append(base + 1)
		arr.append(base + 2)
		arr.append(base + 0)
		arr.append(base + 2)
		arr.append(base + 3)
		by_fab[fid] = arr

	_groups = []
	for fid in order:
		_groups.append({"idx": by_fab[fid], "mat": _mat(String(fid))})
	_h = maxf(len_sum / maxf(float(ntri), 1.0), 0.005)

	# Static solidified UVs and CUSTOM0 (seam_prox, hem_prox, face_kind [0=outer, 0.5=rim, 1=inner], grain_angle)
	var total := 2 * _nd + 4 * nb
	_uv_solid = PackedVector2Array()
	_uv_solid.resize(total)
	_custom0_solid = PackedFloat32Array()
	_custom0_solid.resize(4 * total)
	for i in _nd:
		var uv_i := _rest[i]
		var sp := seam_prox[i]
		var hp := hem_prox[i]
		var ga := grain_of[i]
		_uv_solid[i] = uv_i
		_custom0_solid[4 * i + 0] = sp
		_custom0_solid[4 * i + 1] = hp
		_custom0_solid[4 * i + 2] = 0.0  # outer face
		_custom0_solid[4 * i + 3] = ga
		var bi := _nd + i
		_uv_solid[bi] = uv_i
		_custom0_solid[4 * bi + 0] = sp
		_custom0_solid[4 * bi + 1] = hp
		_custom0_solid[4 * bi + 2] = 1.0  # inner wrong-side face
		_custom0_solid[4 * bi + 3] = ga
	for k in nb:
		var u := _border_edges[2 * k]
		var v := _border_edges[2 * k + 1]
		if u < 0 or v < 0 or u >= _nd or v >= _nd:
			continue
		var base := 2 * _nd + 4 * k
		var verts := [u, v, v, u]
		for m in 4:
			var src: int = verts[m]
			var dst := base + m
			_uv_solid[dst] = _rest[src]
			_custom0_solid[4 * dst + 0] = seam_prox[src]
			_custom0_solid[4 * dst + 1] = 1.0  # right on the free hem/border
			_custom0_solid[4 * dst + 2] = 0.5  # beveled border rim
			_custom0_solid[4 * dst + 3] = grain_of[src]

	if not _use_native:
		_build_field(body)
	_ao = PackedFloat32Array()
	_ao.resize(_nd)
	_ao.fill(1.0)
	_sc = PackedVector2Array()
	_sc.resize(_nd)
	_tick = 0
	_cached = false


func _mat(fid: String) -> ShaderMaterial:
	if not _mats.has(fid):
		var m := Look.cloth_material(fid)
		m.set_shader_parameter("weave_on", 1.0 if bool(_q["weave"]) else 0.0)
		_mats[fid] = m
	return _mats[fid]


# Writes the solidified cloth into the ArrayMesh (one surface per fabric) and sets each surface's material on the node.
# colors: the editor's per-vertex albedo (not modified). nrm: smooth seam-welded display normals from C++
# get_display_normals (falls back to Look.cloth_normals when missing). live_body: current posed body for dynamic AO.
func fill(am: ArrayMesh, node: MeshInstance3D, disp: PackedVector3Array, colors: PackedColorArray,
		nrm := PackedVector3Array(), live_body := PackedVector3Array()) -> void:
	if _groups.is_empty() or disp.size() != _nd or colors.size() != _nd:
		return
	_tick += 1
	if nrm.size() != _nd:
		nrm = Look.cloth_normals(disp, _idx)
	var every := int(_q["heavy_every"])
	var cols := colors
	if every > 0:
		if not _cached or (_tick - 1) % every == 0:
			_update_cache(disp, nrm, live_body if not live_body.is_empty() else _body_stand)
			_cached = true
		cols = colors.duplicate()
		for i in _nd:
			var c := cols[i]
			c.a = _ao[i]
			cols[i] = c
	else:
		_sc.fill(Vector2.ZERO)
		cols = colors.duplicate()
		for i in _nd:
			var c := cols[i]
			c.a = 1.0
			cols[i] = c

	var solid: Dictionary = FailoringSim.solidify_cloth_frame(disp, nrm, cols, _sc, _thick_out, _thick_in, _border_edges) if _use_native else _solidify_gd(disp, nrm, cols, _sc)
	if solid.is_empty():
		return
	var arr := []
	arr.resize(Mesh.ARRAY_MAX)
	arr[Mesh.ARRAY_VERTEX] = solid["pos"]
	arr[Mesh.ARRAY_NORMAL] = solid["nrm"]
	arr[Mesh.ARRAY_COLOR] = solid["col"]
	arr[Mesh.ARRAY_TEX_UV] = _uv_solid
	arr[Mesh.ARRAY_TEX_UV2] = solid["uv2"]
	arr[Mesh.ARRAY_CUSTOM0] = _custom0_solid
	am.clear_surfaces()
	for s in _groups.size():
		arr[Mesh.ARRAY_INDEX] = _groups[s]["idx"]
		am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr, [], {}, CUSTOM0_FLAGS)
	node.mesh = am  # the node sizes its surface overrides from the mesh, so it must see the surfaces first
	for s in _groups.size():
		node.set_surface_override_material(s, _groups[s]["mat"])


# Strain, curvature and live body + fold + layer occlusion. Uses the C++ helper when available.
func _update_cache(disp: PackedVector3Array, nrm: PackedVector3Array, body: PackedVector3Array) -> void:
	var use_ao: bool = bool(_q["ao"])
	if _use_native:
		var r: Dictionary = FailoringSim.compute_cloth_shading(disp, nrm, _idx, _s2, body, _h, use_ao)
		if not r.is_empty():
			_sc = r["sc"]
			_ao = r["ao"]
			return
	var s3 := PackedFloat32Array()
	s3.resize(_nd)
	var nb := PackedVector3Array()
	nb.resize(_nd)
	var cnt := PackedFloat32Array()
	cnt.resize(_nd)
	var t := 0
	while t < _idx.size():
		var a := _idx[t]
		var b := _idx[t + 1]
		var c := _idx[t + 2]
		var pa := disp[a]
		var pb := disp[b]
		var pc := disp[c]
		var a3 := 0.5 * (pb - pa).cross(pc - pa).length()
		s3[a] += a3
		s3[b] += a3
		s3[c] += a3
		nb[a] += pb + pc
		nb[b] += pa + pc
		nb[c] += pa + pb
		cnt[a] += 2.0
		cnt[b] += 2.0
		cnt[c] += 2.0
		t += 3
	var curv_scale := 1.0 / (0.5 * _h)
	for i in _nd:
		var strain := 0.0
		if _s2[i] > 1e-12:
			strain = s3[i] / _s2[i] - 1.0
		var sn := clampf(strain / 0.1, -1.0, 1.0)
		var cn := 0.0
		if cnt[i] > 0.0:
			var lap := nb[i] / cnt[i] - disp[i]
			cn = clampf(-lap.dot(nrm[i]) * curv_scale, -1.0, 1.0)
		_sc[i] = Vector2(sn, cn)
		var a := 1.0
		if use_ao:
			a *= 0.75 + 0.25 * smoothstep(0.0, AO_GAP, _body_dist(disp[i]))
		a *= 1.0 - 0.35 * clampf(-cn, 0.0, 1.0)
		a *= 1.0 - 0.25 * clampf(-sn, 0.0, 1.0)
		_ao[i] = a


# GDScript fallback when FailoringSim is not loaded.
func _solidify_gd(pos: PackedVector3Array, nrm: PackedVector3Array, col: PackedColorArray, uv2: PackedVector2Array) -> Dictionary:
	var nb := _border_edges.size() / 2
	var total := 2 * _nd + 4 * nb
	var op := PackedVector3Array()
	var on := PackedVector3Array()
	var oc := PackedColorArray()
	var ou2 := PackedVector2Array()
	op.resize(total)
	on.resize(total)
	oc.resize(total)
	ou2.resize(total)
	for i in _nd:
		var ni := nrm[i].normalized() if nrm[i].length_squared() > 1e-10 else Vector3(0, 0, 1)
		op[i] = pos[i] + ni * _thick_out[i]
		on[i] = ni
		oc[i] = col[i]
		ou2[i] = uv2[i]
		var bi := _nd + i
		op[bi] = pos[i] - ni * _thick_in[i]
		on[bi] = -ni
		oc[bi] = col[i]
		ou2[bi] = Vector2(uv2[i].x, -uv2[i].y)
	for k in nb:
		var u := _border_edges[2 * k]
		var v := _border_edges[2 * k + 1]
		if u < 0 or u >= _nd or v < 0 or v >= _nd:
			continue
		var base := 2 * _nd + 4 * k
		var nu := on[u]
		var nv := on[v]
		var navg := (nu + nv).normalized() if (nu + nv).length_squared() > 1e-10 else nu
		var rim_n := (pos[v] - pos[u]).cross(navg)
		rim_n = rim_n.normalized() if rim_n.length_squared() > 1e-10 else navg
		op[base + 0] = op[u]; on[base + 0] = (rim_n * 0.72 + nu * 0.28).normalized(); oc[base + 0] = col[u]; ou2[base + 0] = uv2[u]
		op[base + 1] = op[v]; on[base + 1] = (rim_n * 0.72 + nv * 0.28).normalized(); oc[base + 1] = col[v]; ou2[base + 1] = uv2[v]
		op[base + 2] = op[_nd + v]; on[base + 2] = (rim_n * 0.72 - nv * 0.28).normalized(); oc[base + 2] = col[v]; ou2[base + 2] = uv2[v]
		op[base + 3] = op[_nd + u]; on[base + 3] = (rim_n * 0.72 - nu * 0.28).normalized(); oc[base + 3] = col[u]; ou2[base + 3] = uv2[u]
	return {"pos": op, "nrm": on, "col": oc, "uv2": ou2}


func _body_dist(p: Vector3) -> float:
	if _dims == Vector3i.ZERO:
		return AO_FAR
	var c := ((p - _org) / AO_CELL).round()
	var ix := int(c.x)
	var iy := int(c.y)
	var iz := int(c.z)
	if ix < 0 or iy < 0 or iz < 0 or ix >= _dims.x or iy >= _dims.y or iz >= _dims.z:
		return AO_FAR
	return minf(_grid[(iz * _dims.y + iy) * _dims.x + ix] * AO_CELL, AO_FAR)


func _build_field(body: PackedVector3Array) -> void:
	_grid = PackedFloat32Array()
	_dims = Vector3i.ZERO
	if body.is_empty():
		return
	var lo := body[0]
	var hi := body[0]
	for p in body:
		lo = lo.min(p)
		hi = hi.max(p)
	var pad := Vector3.ONE * (AO_FAR + AO_CELL)
	lo -= pad
	hi += pad
	_org = lo
	var span := (hi - lo) / AO_CELL
	_dims = Vector3i(ceili(span.x) + 1, ceili(span.y) + 1, ceili(span.z) + 1)
	var nx := _dims.x
	var ny := _dims.y
	var nz := _dims.z
	_grid.resize(nx * ny * nz)
	_grid.fill(AO_FAR / AO_CELL + 1.0)
	for p in body:
		var c := ((p - lo) / AO_CELL).round()
		var ix := clampi(int(c.x), 0, nx - 1)
		var iy := clampi(int(c.y), 0, ny - 1)
		var iz := clampi(int(c.z), 0, nz - 1)
		_grid[(iz * ny + iy) * nx + ix] = 0.0
	for z in nz:
		for y in ny:
			for x in nx:
				var i := (z * ny + y) * nx + x
				var d := _grid[i]
				if x > 0:
					d = minf(d, _grid[i - 1] + 1.0)
				if y > 0:
					d = minf(d, _grid[i - nx] + 1.0)
				if z > 0:
					d = minf(d, _grid[i - nx * ny] + 1.0)
				_grid[i] = d
	for z in range(nz - 1, -1, -1):
		for y in range(ny - 1, -1, -1):
			for x in range(nx - 1, -1, -1):
				var i := (z * ny + y) * nx + x
				var d := _grid[i]
				if x < nx - 1:
					d = minf(d, _grid[i + 1] + 1.0)
				if y < ny - 1:
					d = minf(d, _grid[i + nx] + 1.0)
				if z < nz - 1:
					d = minf(d, _grid[i + nx * ny] + 1.0)
				_grid[i] = d
