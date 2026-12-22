# Headless check of the upgraded cloth display pipeline:
#   - symmetric seam welding (no bidirectional swap cracks)
#   - cross-seam normal continuity
#   - free border vs sewn seam classification and geodesic edge distances
#   - CW outward winding, solidified thickness shell and beveled border rims
#   godot --headless --path godot --script res://tests/cloth_display_check.gd
extends SceneTree

const ClothShade = preload("res://cloth_shade.gd")
const Look = preload("res://look.gd")

var _fails := 0


func _check(ok: bool, what: String) -> void:
	print(("PASS " if ok else "FAIL ") + what)
	if not ok:
		_fails += 1


func _init() -> void:
	var sim := FailoringSim.new()
	_check(sim.load_materials("res://materials/fabrics.json"), "load materials")
	sim.begin()
	# Two 20x30 cm panels placed side by side with a 6 mm gap along their sewn vertical seam (edge 1 of A <-> edge 3 of B),
	# angled slightly into a gentle cylindrical curve (20 deg) so smooth cross-seam normal welding is exercised.
	var ang := deg_to_rad(15.0)
	var ex_a := Vector3(cos(ang), 0.0, sin(ang))
	var ex_b := Vector3(cos(ang), 0.0, -sin(ang))
	var p_a := sim.add_rect_panel(0.20, 0.30, 0.05, "denim_12oz", Vector3(-0.203, 0.5, 0.0), ex_a, Vector3.UP, 0.0, "left")
	var p_b := sim.add_rect_panel(0.20, 0.30, 0.05, "denim_12oz", Vector3(0.003, 0.5, 0.0), ex_b, Vector3.UP, 0.0, "right")
	_check(p_a == 0 and p_b == 1, "added two panels")
	_check(sim.add_seam(p_a, 1, p_b, 3, true), "sewed edge 1 to edge 3")
	sim.set_param("gravity_y", 0.0)
	sim.set_param("seam_stiffness", 10.0)  # very soft so a few mm seam gap remains in solver positions after 1 step
	sim.setup_display()
	sim.step(1)  # finalize() populates seamLinks()

	# Force a clean 6 mm gap across the seam in solver positions (x = -0.003 vs x = +0.003)
	var raw_pos := sim.get_positions()
	var ch_a := sim.get_edge_chain(p_a, 1)
	var ch_b := sim.get_edge_chain(p_b, 3)
	_check(ch_a.size() >= 3 and ch_a.size() == ch_b.size(), "matched seam chains (%d)" % ch_a.size())
	for k in ch_a.size():
		var va := ch_a[k]
		var vb := ch_b[ch_b.size() - 1 - k]
		var mid_y := 0.5 * (raw_pos[va].y + raw_pos[vb].y)
		raw_pos[va] = Vector3(-0.003, mid_y, 0.0)
		raw_pos[vb] = Vector3(0.003, mid_y, 0.0)
	sim.set_positions(raw_pos)

	var disp := sim.get_display_positions(0.0008)
	var nrm := sim.get_display_normals(disp)
	var max_welded_gap := 0.0
	var max_x_err := 0.0
	var min_nrm_dot := 1.0
	for k in ch_a.size():
		var va := ch_a[k]
		var vb := ch_b[ch_b.size() - 1 - k]
		max_welded_gap = maxf(max_welded_gap, disp[va].distance_to(disp[vb]))
		max_x_err = maxf(max_x_err, maxf(absf(disp[va].x), absf(disp[vb].x)))
		min_nrm_dot = minf(min_nrm_dot, nrm[va].dot(nrm[vb]))
	_check(max_welded_gap < 0.0002, "seam vertices welded symmetrically (gap %.4f mm)" % (max_welded_gap * 1000.0))
	_check(max_x_err < 0.0002, "seam meets at midpoint x=0, not swapped (err %.4f mm)" % (max_x_err * 1000.0))
	_check(min_nrm_dot > 0.995, "smooth cross-seam normals welded (min dot %.4f)" % min_nrm_dot)

	# Border edges must exclude sewn seam vertices and include free outer edges
	var borders := sim.get_display_border_edges()
	var edist := sim.get_display_edge_distances()
	_check(borders.size() > 0 and borders.size() % 2 == 0, "free border edges extracted (%d edges)" % (borders.size() / 2))
	_check(edist.size() == disp.size(), "edge distances match display vertex count (%d)" % edist.size())
	var seam_in_border := 0
	var seam_set := {}
	for v in ch_a:
		seam_set[v] = true
	for v in ch_b:
		seam_set[v] = true
	for k in range(0, borders.size(), 2):
		if seam_set.has(borders[k]) and seam_set.has(borders[k + 1]):
			seam_in_border += 1
	_check(seam_in_border == 0, "no sewn seam edges classified as free borders (%d)" % seam_in_border)
	_check(edist[ch_a[ch_a.size() / 2]].x < 1e-5, "seam midpoint has seam_dist == 0 (%.4f)" % edist[ch_a[ch_a.size() / 2]].x)
	_check(edist[ch_a[ch_a.size() / 2]].y > 0.05, "seam midpoint is far from free border (%.4f m)" % edist[ch_a[ch_a.size() / 2]].y)

	# ClothShade solidified CW shell + beveled rim + outward front-face winding check
	var nd := disp.size()
	var uv_a := sim.get_panel_vertices_2d(p_a)
	var uv_b := sim.get_panel_vertices_2d(p_b)
	var meta := {
		"n": sim.get_vertex_count(),
		"ranges": {
			"left": {"first": sim.get_first_vertex(p_a), "count": uv_a.size()},
			"right": {"first": sim.get_first_vertex(p_b), "count": uv_b.size()},
		},
		"uv": {"left": uv_a, "right": uv_b},
	}
	var pieces := [{"id": "left", "fabric": "denim_12oz", "grain": 0.0}, {"id": "right", "fabric": "denim_12oz", "grain": 0.0}]
	var shade := ClothShade.new()
	shade.set_quality("high")
	shade.setup(meta, sim.get_display_edges(), pieces, "denim_12oz", PackedVector3Array(), sim.get_display_indices(), borders, edist)
	var am := ArrayMesh.new()
	var mi := MeshInstance3D.new()
	var cols := PackedColorArray()
	cols.resize(nd)
	cols.fill(Look.cloth_base("#3d5c8c"))
	shade.fill(am, mi, disp, cols, nrm)
	_check(am.get_surface_count() == 1, "single fabric surface created")
	var arr := am.surface_get_arrays(0)
	var sp: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
	var sn: PackedVector3Array = arr[Mesh.ARRAY_NORMAL]
	var si: PackedInt32Array = arr[Mesh.ARRAY_INDEX]
	var expected_verts := 2 * nd + 2 * borders.size()
	_check(sp.size() == expected_verts, "solidified shell vertex count matches (%d == %d)" % [sp.size(), expected_verts])
	# Check outer triangle winding: Godot CW front faces have (p1-p0).cross(p2-p0) pointing OPPOSITE outward normal +N
	var a0 := si[0]
	var a1 := si[1]
	var a2 := si[2]
	var tri_cross := (sp[a1] - sp[a0]).cross(sp[a2] - sp[a0]).normalized()
	_check(tri_cross.dot(sn[a0]) < -0.9, "outer triangles wound CW for Godot front faces (dot %.3f)" % tri_cross.dot(sn[a0]))
	# Check physical thickness separation between outer and inner face
	var shell_th := sp[0].distance_to(sp[nd])
	_check(shell_th > 0.0010 and shell_th < 0.0025, "denim shell thickness realistic at free border (%.2f mm)" % (shell_th * 1000.0))
	var sm_a := ch_a[ch_a.size() / 2]
	var sm_b := ch_b[ch_b.size() - 1 - ch_a.size() / 2]
	var seam_outer_gap := sp[sm_a].distance_to(sp[sm_b])
	_check(seam_outer_gap < 0.0002, "solidified outer shells stay watertight on sewn seam (gap %.4f mm)" % (seam_outer_gap * 1000.0))
	mi.free()

	print("cloth_display_check: %s (%d failures)" % ["OK" if _fails == 0 else "FAILED", _fails])
	quit(0 if _fails == 0 else 1)
