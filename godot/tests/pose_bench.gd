# Cost of the walking frame's body on the main thread (the editor's _make_job): BodyGen.pose (rotations, forward kinematics, skinning, the
# foot offset), the PackedFloat32Array -> PackedVector3Array copy, and the soft tissue. Median ms over FL_FRAMES (default 120).
#   godot --headless --path godot res://tests/pose_bench.tscn
extends Node

const BodyGen = preload("res://body_gen.gd")
const PlanLoader = preload("res://plan_loader.gd")
const Soft = preload("res://soft_tissue.gd")
const Editor = preload("res://editor.gd")


func _med(a: Array) -> float:
	var s := a.duplicate()
	s.sort()
	return s[s.size() / 2]


func _ready() -> void:
	var frames := int(OS.get_environment("FL_FRAMES")) if OS.has_environment("FL_FRAMES") else 120
	var M: Dictionary = BodyGen.load_data(PlanLoader.load_json("res://assets/body_data.json"))
	var meas: Dictionary = (BodyGen.PRESETS["average"] as Dictionary).duplicate()
	var rest = BodyGen.generate(M, meas, null)
	var stand: Dictionary = BodyGen.stand(M, rest)
	var soft = Soft.new()
	soft.setup(M, meas, int(M["nb"]))
	# the native loops against the GDScript ones: the poses of 8 phases, the largest difference (m) of the positions and of the joints
	var worst := 0.0
	var worst_j := 0.0
	for k in 8:
		var op := {"stride": 1.0, "arms": 1.0, "armAbduct": stand.get("armAbduct", BodyGen.ARM_ABDUCT)}
		BodyGen.NO_NATIVE_POSE = false
		var a: Dictionary = BodyGen.pose(M, rest, float(k) / 8.0, op)
		BodyGen.NO_NATIVE_POSE = true
		var b: Dictionary = BodyGen.pose(M, rest, float(k) / 8.0, op)
		BodyGen.NO_NATIVE_POSE = false
		var pa: PackedFloat32Array = a["allPos"]
		var pb: PackedFloat32Array = b["allPos"]
		if pa.size() != pb.size():
			print("POSEBENCH FAILED: sizes differ")
			get_tree().quit(1)
			return
		for i in pa.size():
			worst = maxf(worst, absf(pa[i] - pb[i]))
		for jn in (a["joints"] as Dictionary).keys():
			for q in 3:
				worst_j = maxf(worst_j, absf(float(a["joints"][jn][q]) - float(b["joints"][jn][q])))
	print("POSEBENCH native against GDScript: positions differ by at most %s m, joints %s m" % [String.num_scientific(worst), String.num_scientific(worst_j)])
	var t_rot: Array = []
	var t_fk: Array = []
	var t_pose: Array = []
	var t_v3: Array = []
	var t_soft: Array = []
	var chk := 0.0
	for k in range(1, frames + 1):
		var phase := fposmod(float(k) / 64.0, 1.0)
		var opts := {"stride": 1.0, "arms": 1.0, "armAbduct": stand.get("armAbduct", BodyGen.ARM_ABDUCT)}
		var t0 := Time.get_ticks_usec()
		var rot := BodyGen.rotations(M, rest, phase, opts)
		var t1 := Time.get_ticks_usec()
		BodyGen.fk(M, rest, rot, [0.0, 0.0, 0.0])
		var t2 := Time.get_ticks_usec()
		var pose: Dictionary = BodyGen.pose(M, rest, phase, opts)
		var t3 := Time.get_ticks_usec()
		var v3 := Editor._to_v3a(pose["pos"])
		var t4 := Time.get_ticks_usec()
		var body := soft.apply(v3, true)
		var t5 := Time.get_ticks_usec()
		chk += body[1000].x + body[5000].y
		t_rot.append((t1 - t0) / 1000.0)
		t_fk.append((t2 - t1) / 1000.0)
		t_pose.append((t3 - t2) / 1000.0)
		t_v3.append((t4 - t3) / 1000.0)
		t_soft.append((t5 - t4) / 1000.0)
	print("POSEBENCH rotations %.2f ms, forward kinematics %.2f ms, whole BodyGen.pose %.2f ms (includes those), _to_v3a %.2f ms, soft tissue %.2f ms | checksum %.6f" % [_med(t_rot), _med(t_fk), _med(t_pose), _med(t_v3), _med(t_soft), chk])
	get_tree().quit(0 if worst < 1e-5 and worst_j < 1e-5 else 1)
