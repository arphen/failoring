# Sleep rule in the walking editor (docs/REST_HANDOFF.md, to do 2): the editor's flow on a standing body, then the walk.
# Two copies of the same garment are stepped side by side, A with the app's sleep rule and B with it off (the control), through
# the editor's own sequence: the gravity ramp, standing frames, then the walk (editor.gd _make_job: stride ramp, step-to-step
# variation, soft tissue). It prints when A falls asleep, how A behaves when the body starts to move (does it wake at once; is
# anything stuck: A's cloth is compared with the control's), and optionally an idle breath on the standing body (it must not
# wake A). GPU frames when a window is available (FL_CPU=1 for the CPU).
#   godot --path godot res://tests/sleep_walk_probe.tscn
# Environment: FL_CASE=garment:preset (default teagan:average; garment teagan, penelope, charlie, or a built-in plan such as
# tiered), FL_Q=preview|photo (default preview), FL_STAND frames before the walk (default 240), FL_BREATH=frames of idle breath
# on the standing body before the walk (default 90), FL_WALK walk frames (default 120). FL_SLEEP / FL_GRIP etc. as plan_loader.gd.
extends Node

const BodyGen = preload("res://body_gen.gd")
const PlanLoader = preload("res://plan_loader.gd")
const Builtin = preload("res://builtin_plans.gd")
const Table = preload("res://table.gd")
const Outfit = preload("res://outfit.gd")
const Soft = preload("res://soft_tissue.gd")
const Seams = preload("res://seams.gd")
const Arrange = preload("res://arrange.gd")
const DRESS_ABDUCT := 0.55   # editor.gd: garments with sleeves are dressed with the arms raised, which then come down
const DRESS_HOLD := 26
const DRESS_LOWER := 18

const QUALITIES := {
	"preview": {"edge": 0.050, "sub": 2, "newton": 8, "frames": 48, "body_h": 0.010},
	"standard": {"edge": 0.040, "sub": 2, "newton": 8, "frames": 48, "body_h": 0.007},
	"fine": {"edge": 0.028, "sub": 2, "newton": 10, "frames": 60, "body_h": 0.007},
	"photo": {"edge": 0.025, "sub": 3, "newton": 12, "frames": 60, "self": true, "body_h": 0.007},
}
const SEAM_STIFFNESS := 20000.0
const RAMP := 20          # gravity ramp frames (editor default ramp_frames)
const CYCLE := 64.0
const WALK_RAMP := 24.0


static func _v3(p: PackedFloat32Array) -> PackedVector3Array:
	var out := PackedVector3Array()
	out.resize(p.size() / 3)
	for i in p.size() / 3:
		out[i] = Vector3(p[3 * i], p[3 * i + 1], p[3 * i + 2])
	return out


static func _smooth(x: float) -> float:
	x = clampf(x, 0.0, 1.0)
	return x * x * (3.0 - 2.0 * x)


func _build(garment: String, preset: String, b: Dictionary, q: Dictionary) -> Dictionary:
	var M: Dictionary = b["M"]
	var stand: Dictionary = b["stand"]
	var plan := {}
	if Builtin.all().has(garment):
		plan = (Builtin.all()[garment] as Dictionary).duplicate(true)
	else:
		plan = PlanLoader.load_json("res://assets/%s/plan_%s.json" % [preset, garment])
	plan = PlanLoader.normalize_plan(plan)
	var valid := Table.valid_pieces(plan["pieces"])
	var merged := Outfit.merge([{"uid": 1, "fabric": String(plan["fabric"]), "pieces": valid["pieces"], "seams": plan["seams"]}])
	var split: Dictionary = Seams.expand(merged["pieces"], merged["seams"])   # editor.gd rebuild()
	var pieces: Array = split["pieces"]
	var seams: Array = split["seams"]
	var start: Dictionary = stand
	var dress: Dictionary = b.get("dress", {})
	if not dress.is_empty():
		for p in pieces:
			if String((p.get("wrap", {}) as Dictionary).get("mode", "")) == "arm":
				start = dress
				break
	for p in pieces:
		var pw: Dictionary = p.get("wrap", {})
		if String(pw.get("mode", "")) == "arm" and not pw.has("cap"):
			p["wrap"] = Arrange.fit_sleeve(p, pw, pieces, seams, start["sections"], start["arms"])
	var built: Dictionary = PlanLoader.build({"pieces": pieces, "seams": seams}, start["sections"], start["arms"],
		_v3(start["pos"]), M["tris"], String(plan["fabric"]), q, SEAM_STIFFNESS, RAMP, bool(q.get("self", false)))
	built["start_abd"] = float(start["armAbduct"]) if start != stand else 0.0
	return built


func _ready() -> void:
	var spec := (OS.get_environment("FL_CASE") if OS.has_environment("FL_CASE") else "teagan:average").split(":")
	var garment := spec[0]
	var preset := spec[1] if spec.size() > 1 else "average"
	var qkey := OS.get_environment("FL_Q") if OS.has_environment("FL_Q") else "preview"
	var stand_n := int(OS.get_environment("FL_STAND")) if OS.has_environment("FL_STAND") else 240
	var breath_n := int(OS.get_environment("FL_BREATH")) if OS.has_environment("FL_BREATH") else 90
	var walk_n := int(OS.get_environment("FL_WALK")) if OS.has_environment("FL_WALK") else 120
	var q: Dictionary = (QUALITIES[qkey] as Dictionary).duplicate()
	q["gpu"] = not OS.has_environment("FL_CPU")
	var M: Dictionary = BodyGen.load_data(PlanLoader.load_json("res://assets/body_data.json"))
	var meas: Dictionary = (BodyGen.PRESETS.get(preset, BodyGen.PRESETS["average"]) as Dictionary).duplicate()
	var rest = BodyGen.generate(M, meas, null)
	var stand: Dictionary = BodyGen.stand_at(M, rest, float(OS.get_environment("FL_ABD"))) if OS.has_environment("FL_ABD") else BodyGen.stand(M, rest)   # FL_ABD: arm abduction (rad) of the standing pose
	var dress_abd := float(OS.get_environment("FL_DRESS")) if OS.has_environment("FL_DRESS") else DRESS_ABDUCT
	var dress: Dictionary = BodyGen.stand_at(M, rest, dress_abd) if dress_abd > float(stand["armAbduct"]) + 0.05 else {}
	var b := {"M": M, "stand": stand, "dress": dress}
	var ba := _build(garment, preset, b, q)
	var bb := _build(garment, preset, b, q)
	if ba.is_empty() or bb.is_empty():
		print("SLEEPWALK build failed")
		get_tree().quit(1)
		return
	var sa: FailoringSim = ba["sim"]
	var sb: FailoringSim = bb["sim"]
	sb.set_param("sleep_step", 0.0)   # the control never sleeps
	var soft = Soft.new()
	soft.setup(M, meas, int(M["nb"]))
	var body0 := _v3(stand["pos"])
	print("SLEEPWALK %s:%s %s, %d vertices, sleep_step A %.4f" % [garment, preset, qkey, sa.get_vertex_count(), float(OS.get_environment("FL_SLEEP")) if OS.has_environment("FL_SLEEP") else 0.002])
	var pa := sa.get_positions()
	var pb := sb.get_positions()
	var t0 := Time.get_ticks_msec()
	var fell := -1
	# --- standing: the gravity ramp, then the body still
	for f in range(1, stand_n + 1):
		if f <= RAMP + 1:
			var g := -9.81 * minf(1.0, pow(float(f) / float(RAMP), 2.0))
			sa.set_param("gravity_y", g)
			sb.set_param("gravity_y", g)
		if OS.has_environment("FL_SUBTRACE") and f == int(OS.get_environment("FL_SUBTRACE")):   # from this frame on one substep per step (dt / 10): the trace shows a vertex substep by substep
			for sim_ in [sa, sb]:
				sim_.set_param("substeps", 1)
				sim_.set_param("settle_substeps", 1)
				sim_.set_param("dt", 1.0 / 600.0)
		var dbody := _dress_body(f, ba, M, rest, stand, body0)
		if not dbody.is_empty():
			sa.set_body_positions(dbody)
			sb.set_body_positions(dbody)
		sa.step(1)
		sb.step(1)
		var na := sa.get_positions()
		var nb := sb.get_positions()
		var asleep: bool = sa.get_solver_stats().get("sleeping", false)
		if asleep and fell < 0 and f > DRESS_HOLD + DRESS_LOWER + 1:
			fell = f
		if OS.has_environment("FL_TRACE") and f >= int(OS.get_environment("FL_TRACE")):   # every frame from this one: mean, largest step and where
			var mx := 0.0
			var at := 0
			for i in na.size():
				var d := pa[i].distance_to(na[i])
				if d > mx:
					mx = d
					at = i
			print("SLEEPWALK trace f=%3d %s mean %.3f mm max %.2f mm at v%d (%.3f %.3f %.3f)  KE %s" % [f, "asleep" if asleep else "awake ", _mean_step(pa, na), mx * 1000.0, at, na[at].x, na[at].y, na[at].z, String.num_scientific(sa.get_kinetic_energy())])
		if OS.has_environment("FL_TRACEV") and f >= int(OS.get_environment("FL_TRACE") if OS.has_environment("FL_TRACE") else "0"):   # FL_TRACEV=vertex: its position every frame (with FL_TRACE=first frame)
			var tv := int(OS.get_environment("FL_TRACEV"))
			print("SLEEPWALK tv f=%3d %s v%d (%.4f %.4f %.4f) step %.2f mm" % [f, "asleep" if asleep else "awake ", tv, na[tv].x, na[tv].y, na[tv].z, pa[tv].distance_to(na[tv]) * 1000.0])
		if f % 30 == 0 or f == stand_n:
			print("SLEEPWALK stand f=%3d A: %s step %.3f mm  B: step %.3f mm  |A-B| %.2f mm  KE A %s B %s" % [f, "asleep" if asleep else "awake ", _mean_step(pa, na), _mean_step(pb, nb), _mean_dist(na, nb), String.num_scientific(sa.get_kinetic_energy()), String.num_scientific(sb.get_kinetic_energy())])
		pa = na
		pb = nb
	print("SLEEPWALK A asleep from frame %d of %d" % [fell, stand_n])
	var autopsy := int(OS.get_environment("FL_AUTOPSY")) if OS.has_environment("FL_AUTOPSY") else 0
	if autopsy > 0:
		_autopsy(sa, ba, autopsy)
	# --- idle breath on the standing body: sub-millimetre motion of the collider must not wake A
	var woke_breath := 0
	var was_asleep: bool = sa.get_solver_stats().get("sleeping", false)
	for f in breath_n:
		if not OS.has_environment("FL_BREATH_STATIC"):   # FL_BREATH_STATIC=1: the body stays put (the editor's standing frames), no breath
			var body := soft.apply(body0, false)
			sa.set_body_positions(body)
			sb.set_body_positions(body)
		sa.step(1)
		sb.step(1)
		if was_asleep and not sa.get_solver_stats().get("sleeping", false):
			woke_breath += 1
			was_asleep = false
		elif not was_asleep and sa.get_solver_stats().get("sleeping", false):
			was_asleep = true
	if breath_n > 0:
		print("SLEEPWALK idle breath, %d frames: A %s at the end, woke %d time(s)" % [breath_n, "asleep" if was_asleep else "awake", woke_breath])
	# --- the walk, the way the editor makes the jobs
	pa = sa.get_positions()
	pb = sb.get_positions()
	var prev_body := soft.apply(body0, false)
	var wake_k := -1
	var jit_a := PackedFloat32Array()   # walk jitter: per vertex the summed second difference of its position over the frames after the stride ramp
	var jit_b := PackedFloat32Array()
	jit_a.resize(pa.size())
	jit_b.resize(pa.size())
	var ppa := pa
	var ppb := pb
	var h3b := pb   # B's positions 3 and 4 frames ago, for the fourth difference (kills the walk's smooth swing, keeps frame-to-frame flutter)
	var h4b := pb
	var d4b := PackedFloat32Array()
	d4b.resize(pa.size())
	var jit_n := 0
	var slept0: bool = sa.get_solver_stats().get("sleeping", false)
	var low_a := _lowest_ring(pa)
	var hem := _hem_ids(pa)
	soft.reset()
	for k in range(1, walk_n + 1):
		var stride := _smooth(minf(1.0, float(k) / WALK_RAMP))
		var phase := fposmod(float(k) / CYCLE, 1.0)
		var cyc := float(k) / CYCLE
		var vary := 0.6 * sin(TAU * 0.37 * cyc) + 0.4 * sin(TAU * 0.71 * cyc + 1.3)
		var pose: Dictionary = BodyGen.pose(M, rest, phase, {"stride": stride * (1.0 + 0.04 * vary), "arms": stride * (1.0 + 0.08 * vary),
			"armAbduct": stand.get("armAbduct", BodyGen.ARM_ABDUCT)})
		var body := soft.apply(_v3(pose["pos"]), true)
		sa.set_body_positions(body)
		sb.set_body_positions(body)
		sa.step(1)
		sb.step(1)
		var na := sa.get_positions()
		var nb := sb.get_positions()
		var asleep: bool = sa.get_solver_stats().get("sleeping", false)
		if slept0 and not asleep and wake_k < 0:
			wake_k = k
		if k <= 24 and k % 2 == 0 or k % 12 == 0:
			print("SLEEPWALK walk k=%3d A: %s step %.3f mm  B: step %.3f mm  body max %.2f mm  |A-B| %.2f mm  hem y A %.4f B %.4f  clearance A %.1f B %.1f mm  seam gap A %.1f B %.1f mm" % [
				k, "asleep" if asleep else "awake ", _mean_step(pa, na), _mean_step(pb, nb), _max_step(prev_body, body), _mean_dist(na, nb),
				_mean_y(na, hem), _mean_y(nb, hem), sa.get_min_body_clearance() * 1000.0, sb.get_min_body_clearance() * 1000.0,
				sa.get_max_seam_gap() * 1000.0, sb.get_max_seam_gap() * 1000.0])
		if k > 30:
			for i in na.size():
				jit_a[i] += (na[i] - pa[i] * 2.0 + ppa[i]).length()
				jit_b[i] += (nb[i] - pb[i] * 2.0 + ppb[i]).length()
				d4b[i] += (nb[i] - pb[i] * 4.0 + ppb[i] * 6.0 - h3b[i] * 4.0 + h4b[i]).length() / 16.0
			jit_n += 1
		h4b = h3b
		h3b = ppb
		ppa = pa
		ppb = pb
		pa = na
		pb = nb
		prev_body = body
	if jit_n > 0:
		var evb: PackedFloat32Array = sb.body_eval(pb)   # by distance to the body at the last frame: contact (< 3 mm), near (< 20 mm), free
		var cls := [0.0, 0.0, 0.0]
		var cn := [0, 0, 0]
		for i in pb.size():
			var d := 1000.0 * evb[4 * i]
			var c := 0 if d < 3.0 else (1 if d < 20.0 else 2)
			cls[c] += jit_b[i]
			cn[c] += 1
		print("SLEEPWALK jitter of B by distance to the body: contact %.2f (%d vertices), near %.2f (%d), free %.2f (%d) mm" % [
			1000.0 * cls[0] / maxf(1.0, cn[0]) / float(jit_n), cn[0], 1000.0 * cls[1] / maxf(1.0, cn[1]) / float(jit_n), cn[1], 1000.0 * cls[2] / maxf(1.0, cn[2]) / float(jit_n), cn[2]])
		var t4 := 0.0
		for x in d4b:
			t4 += x
		var top4 := Array(d4b)
		top4.sort()
		var w4 := 0.0
		for k in mini(20, top4.size()):
			w4 += top4[top4.size() - 1 - k]
		print("SLEEPWALK flutter of B (fourth difference / 16 = the amplitude of a frame-to-frame alternation, mm; mean / worst 20): %.3f / %.2f" % [
			1000.0 * t4 / float(d4b.size()) / float(jit_n), 1000.0 * w4 / 20.0 / float(jit_n)])
		print("SLEEPWALK jitter (mean second difference of a vertex's position per frame, mm; mean over vertices / mean of the worst 20), frames 31-%d: A %s   B %s" % [walk_n, _jit_text(jit_a, jit_n), _jit_text(jit_b, jit_n)])
	sb.set_param("strain_stats", 1.0)
	var sst: Dictionary = sb.get_solver_stats()
	print("SLEEPWALK edge strain at the end of the walk (B): largest %.1f %%, %d edges over 3 %%" % [100.0 * float(sst["max_edge_strain"]), int(sst["edges_over_3pct"])])
	print("SLEEPWALK was asleep at the walk start: %s; woke on walk frame %d" % [str(slept0), wake_k])
	var gst: Dictionary = sa.get_solver_stats()
	var gl := "SLEEPWALK gpu stats A:"
	for k in gst.keys():
		if String(k).begins_with("gpu_step"):
			gl += " %s=%s" % [String(k).substr(9), str(gst[k])]
	print(gl)
	print("SLEEPWALK done: %.0f ms per frame pair" % (float(Time.get_ticks_msec() - t0) / float(stand_n + breath_n + walk_n)))
	get_tree().quit(0)


# editor.gd _make_job: the dressing pose for DRESS_HOLD frames, the arms lowered over DRESS_LOWER, the standing body once. {} = no change this frame.
func _dress_body(f: int, built: Dictionary, M: Dictionary, rest: Dictionary, stand: Dictionary, body0: PackedVector3Array) -> PackedVector3Array:
	var abd0: float = float(built["start_abd"])
	if abd0 <= 0.0:
		return PackedVector3Array()
	if f <= DRESS_HOLD:
		return PackedVector3Array()   # the sim was built on the dressing pose
	if f <= DRESS_HOLD + DRESS_LOWER:
		var u := _smooth(float(f - DRESS_HOLD) / float(DRESS_LOWER))
		var abd := lerpf(abd0, float(stand["armAbduct"]), u)
		return _v3(BodyGen.pose(M, rest, 0.0, {"stride": 0.0, "arms": 0.0, "armAbduct": abd})["pos"])
	if f == DRESS_HOLD + DRESS_LOWER + 1:
		return body0
	return PackedVector3Array()


static func _jit_text(j: PackedFloat32Array, n: int) -> String:
	var v := Array(j)
	var tot := 0.0
	for x in v:
		tot += x
	v.sort()
	var top := 0.0
	var m := mini(20, v.size())
	for k in m:
		top += v[v.size() - 1 - k]
	return "%.3f / %.2f" % [1000.0 * tot / float(maxi(1, v.size())) / float(n), 1000.0 * top / float(maxi(1, m)) / float(n)]


static func _mean_step(a: PackedVector3Array, b: PackedVector3Array) -> float:
	return _mean_dist(a, b)


static func _mean_dist(a: PackedVector3Array, b: PackedVector3Array) -> float:
	var s := 0.0
	for i in a.size():
		s += a[i].distance_to(b[i])
	return 1000.0 * s / maxf(1.0, float(a.size()))


static func _max_step(a: PackedVector3Array, b: PackedVector3Array) -> float:
	var m := 0.0
	for i in a.size():
		m = maxf(m, a[i].distance_to(b[i]))
	return 1000.0 * m


# The lowest 5 % of the cloth by height (the hem ring), by index
static func _hem_ids(p: PackedVector3Array) -> PackedInt32Array:
	var order := range(p.size())
	order.sort_custom(func(x: int, y: int) -> bool: return p[x].y < p[y].y)
	var out := PackedInt32Array()
	for k in maxi(5, p.size() / 20):
		out.append(order[k])
	return out


static func _lowest_ring(p: PackedVector3Array) -> float:
	var lo := 1e9
	for v in p:
		lo = minf(lo, v.y)
	return lo


static func _mean_y(p: PackedVector3Array, ids: PackedInt32Array) -> float:
	var s := 0.0
	for i in ids:
		s += p[i].y
	return s / maxf(1.0, float(ids.size()))


# Who moves while the cloth stands: per vertex, the summed step over `n` frames and the number of frames it moved more than 3 mm,
# with its panel, its distance to the body (phi, mm) and the body normal there. The top of the list is the flicker.
func _autopsy(sim: FailoringSim, built: Dictionary, n: int) -> void:
	var cnt := sim.get_vertex_count()
	var sum := PackedFloat32Array()
	sum.resize(cnt)
	var big := PackedInt32Array()
	big.resize(cnt)
	var prev := sim.get_positions()
	var watch := PackedInt32Array()
	if OS.has_environment("FL_WATCH"):
		for w in OS.get_environment("FL_WATCH").split(","):
			watch.append(int(w))
	for f in n:
		sim.step(1)
		var cur := sim.get_positions()
		if watch.size() > 0 and f >= n - 16:
			var pts := PackedVector3Array()
			for w in watch:
				pts.append(cur[w])
			var e: PackedFloat32Array = sim.body_eval(pts)
			var line := "SLEEPWALK watch f=%d" % f
			for k in watch.size():
				line += " | v%d (%.4f %.4f %.4f) step %.1f phi %.1f n(%.2f %.2f %.2f)" % [watch[k], cur[watch[k]].x, cur[watch[k]].y, cur[watch[k]].z, 1000.0 * prev[watch[k]].distance_to(cur[watch[k]]), 1000.0 * e[4 * k], e[4 * k + 1], e[4 * k + 2], e[4 * k + 3]]
			print(line)
		for i in cnt:
			var d := prev[i].distance_to(cur[i])
			sum[i] += d
			if d > 0.003:
				big[i] += 1
		prev = cur
	if OS.has_environment("FL_SCAN"):   # FL_SCAN=vertex: phi and normal of the body along z and along y through that vertex (the crease)
		var c: Vector3 = prev[int(OS.get_environment("FL_SCAN"))]
		for axis in 3:
			var pts := PackedVector3Array()
			var d := Vector3.ZERO
			d[axis] = 1.0
			for k in range(-12, 13):
				pts.append(c + d * (0.004 * k))
			var e: PackedFloat32Array = sim.body_eval(pts)
			var line := "SLEEPWALK scan axis %d:" % axis
			for k in pts.size():
				line += " %d:%.1f(%.2f %.2f %.2f)" % [4 * (k - 12), 1000.0 * e[4 * k], e[4 * k + 1], e[4 * k + 2], e[4 * k + 3]]
			print(line)
	if OS.has_environment("FL_STRAINMAP"):
		sim.set_param("strain_stats", 1.0)
		var sst: Dictionary = sim.get_solver_stats()
		print("SLEEPWALK strain: largest edge stretch %.1f %% at v%d, %d edges over 3 %%" % [100.0 * float(sst["max_edge_strain"]), int(sst["max_edge_strain_vertex"]), int(sst["edges_over_3pct"])])
	var order := range(cnt)
	order.sort_custom(func(a: int, c: int) -> bool: return sum[a] > sum[c])
	var ev: PackedFloat32Array = sim.body_eval(prev)
	var ranges: Dictionary = built["ranges"]
	var tot := 0.0
	for i in cnt:
		tot += sum[i]
	print("SLEEPWALK autopsy over %d frames: mean step %.3f mm per vertex; top vertices:" % [n, 1000.0 * tot / float(cnt) / float(n)])
	for k in 14:
		var i: int = order[k]
		var pid := "?"
		for key in ranges:
			var r: Dictionary = ranges[key]
			if i >= int(r["first"]) and i < int(r["first"]) + int(r["count"]):
				pid = String(key)
		print("SLEEPWALK   v%-4d %-10s step %.2f mm/frame, %2d frames over 3 mm, at (%.3f %.3f %.3f) phi %.1f mm, body normal (%.2f %.2f %.2f)" % [
			i, pid, 1000.0 * sum[i] / float(n), big[i], prev[i].x, prev[i].y, prev[i].z, 1000.0 * ev[4 * i], ev[4 * i + 1], ev[4 * i + 2], ev[4 * i + 3]])
