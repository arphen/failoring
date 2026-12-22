# The tailor's trade, for the atelier (studio.gd places it; look only): the wall of cloth with its haberdashery drawers and ladder,
# the cutting bench with a job on it, card patterns hanging on their rail, the wall of thread and the treadle machine, the pressing
# bench, finished coats on the rail, and the things people leave about. Built with studio_kit.gd.
# Each builder works in its own frame (x along the piece, y up from the floor, +z out to whoever uses it) and adds to a Batch
# whose `base` says where the piece stands.
extends RefCounted

const Props = preload("res://studio_props.gd")
const Kit = preload("res://studio_kit.gd")

# Cloth as a tailor stocks it, by shelf: [tints, patterns]. Mostly suiting, a few shelves of linings, silks and shirting.
const STOCK := [
	[["#1c2436", "#232d45", "#2c3a57", "#19202f", "#34435f"], [0, 3, 4, 5]],
	[["#4a4b4e", "#5f6063", "#37383b", "#74757a", "#2a2b2e"], [4, 0, 3, 5]],
	[["#6b553a", "#7d6647", "#5a4630", "#8f7a58", "#4b3a28"], [6, 4, 5]],
	[["#37452f", "#475539", "#2c3828", "#5e6646", "#6e7152"], [6, 4, 5]],
	[["#c9b994", "#d6c9a8", "#b7a47c", "#e0d6bd", "#a8946c"], [0, 4]],
	[["#5c1f24", "#74292c", "#45161b", "#8a3b34"], [0, 6]],
	[["#d9dde0", "#b9c9d8", "#e6ded2", "#cfd8d2", "#a9bcd0"], [0, 3, 5]],
	[["#1a1a1c", "#222225", "#141416", "#2c2a2c"], [0, 4, 3]],
	[["#8d4a2a", "#a86a34", "#6f3b22", "#b98a4a"], [6, 5, 0]],
	[["#2f5a5c", "#7a3b5a", "#b58a3a", "#3c3f6e", "#8a2f38"], [0]],
]


# The dye of a cloth: suiting is darker and greyer than a colour picked on a screen.
static func dye(hex: String, k := 1.0) -> Color:
	var c := Color(hex)
	var g := c.r * 0.3 + c.g * 0.55 + c.b * 0.15
	return c.lerp(Color(g, g, g * 0.98), 0.38 * k).darkened(0.1 * k)


static func _pick(rng: RandomNumberGenerator, a: Array) -> Variant:
	return a[rng.randi() % a.size()]


static func _label(b: Kit.Batch, k: int, w: float, h: float, xf: Transform3D) -> void:
	b.add(Kit.quad(w, h, Rect2(float(k % 4) / 4.0, float((k / 4) % 8) / 8.0, 0.25, 0.125)), Kit.decor("labels.jpg"), xf, Color.WHITE, false)


# ---------------------------------------------------------------- the cloth wall
const DEPTH := 0.46

# Mahogany shelving `w` wide: labelled drawers below, a counter, five tiers of folded bolts, rolls and boxes, a cornice.
static func cloth_wall(b: Kit.Batch, w: float, rng: RandomNumberGenerator, first_label: int) -> void:
	var brass := Kit.brass()
	var bh := 0.86
	var bd := DEPTH + 0.12
	Kit.board(b, "mahogany", Vector3(w, bh, bd - 0.03), Vector3(0, bh * 0.5, (bd - 0.03) * 0.5), Vector3.ZERO, 0.003)
	Kit.board(b, "mahogany", Vector3(w + 0.03, 0.09, bd + 0.01), Vector3(0, 0.045, bd * 0.5), Vector3.ZERO, 0.01)
	Kit.board(b, "mahogany", Vector3(w + 0.05, 0.035, bd + 0.05), Vector3(0, bh + 0.0175, bd * 0.5 + 0.015), Vector3.ZERO, 0.014)
	var dc := 6
	var dw := w / float(dc)
	var lab := first_label
	for r in 4:
		var y0: float = [0.105, 0.33, 0.52, 0.69][r]
		var dh: float = [0.215, 0.18, 0.16, 0.155][r]
		for c in dc:
			var p := Vector3(-w * 0.5 + (float(c) + 0.5) * dw, y0 + dh * 0.5, bd - 0.024)
			if r == 2 and c == 1:
				p.z += 0.05                                      # one drawer has been left open
			Kit.board(b, "mahogany", Vector3(dw - 0.014, dh - 0.012, 0.028), p, Vector3.ZERO, 0.007, false)
			b.add(Kit.rbox(Vector3(0.115, 0.048, 0.004), 0.0015), brass, Props.at(p + Vector3(0, 0.032, 0.015)), Color.WHITE, false)
			_label(b, lab, 0.1, 0.036, Props.at(p + Vector3(0, 0.032, 0.0178)))
			lab = (lab + 1) % 32
			b.add(Kit.puff(Vector3(0.075, 0.034, 0.045), 0.75, 12, 8), brass, Props.at(p + Vector3(0, -0.028, 0.016)), Color.WHITE, false)
	# shelves
	var cols := 4
	var rows := 5
	var y1 := bh + 0.035
	var top := 3.02
	var cw := w / float(cols)
	var ch := (top - y1) / float(rows)
	Kit.board(b, "mahogany", Vector3(w, top - y1, 0.016), Vector3(0, (top + y1) * 0.5, 0.008), Vector3.ZERO, 0.001, false)
	for c in cols + 1:
		var x := -w * 0.5 + float(c) * cw
		x = clampf(x, -w * 0.5 + 0.014, w * 0.5 - 0.014)
		Kit.board(b, "mahogany", Vector3(0.028, top - y1, DEPTH), Vector3(x, (top + y1) * 0.5, DEPTH * 0.5), Vector3.ZERO, 0.003)
		Kit.board(b, "mahogany", Vector3(0.06, top - y1, 0.018), Vector3(clampf(x, -w * 0.5 + 0.03, w * 0.5 - 0.03), (top + y1) * 0.5, DEPTH + 0.004), Vector3.ZERO, 0.007)
	for r in range(1, rows + 1):
		Kit.board(b, "mahogany", Vector3(w, 0.026, DEPTH), Vector3(0, y1 + float(r) * ch, DEPTH * 0.5), Vector3.ZERO, 0.003)
	Kit.board(b, "mahogany", Vector3(w + 0.02, 0.14, DEPTH + 0.02), Vector3(0, top + 0.07, (DEPTH + 0.02) * 0.5), Vector3.ZERO, 0.004)
	var corn := Kit.moulding([Vector2(0.0, 0.0), Vector2(0.015, 0.0), Vector2(0.015, 0.02), Vector2(0.03, 0.045), Vector2(0.065, 0.07), Vector2(0.09, 0.08), Vector2(0.09, 0.1), Vector2(0.11, 0.12), Vector2(0.11, 0.135), Vector2(-0.05, 0.14)], w + 0.16)
	b.add(corn, Kit.wood("mahogany", Kit.snap(b.base.basis * Vector3.RIGHT)), Props.at(Vector3(0, top + 0.07, DEPTH + 0.02)), Color.WHITE, false)
	for r in rows:
		for c in cols:
			var base := b.base
			b.base = base * Transform3D(Basis(), Vector3(-w * 0.5 + (float(c) + 0.5) * cw, y1 + float(r) * ch + (0.013 if r > 0 else 0.0), 0.0))
			var iw := cw - 0.07
			var ih := ch - 0.03
			var roll := rng.randf()
			if r == 0 and c % 3 == 1:
				_jars(b, iw, rng)
			elif roll < 0.74:
				_bolts(b, iw, ih, rng)
			elif roll < 0.9:
				_rolls(b, iw, ih, rng)
			else:
				_boxes(b, iw, ih, rng)
			b.base = base
	# the ladder's rail
	b.add(Kit.bar(0.013, w + 0.02, 12), brass, Kit.along(Vector3(-w * 0.5, top - 0.12, DEPTH + 0.07), Vector3(w * 0.5, top - 0.12, DEPTH + 0.07)))
	for c in cols + 1:
		var x := clampf(-w * 0.5 + float(c) * cw, -w * 0.5 + 0.03, w * 0.5 - 0.03)
		b.add(Kit.bar(0.008, 0.07, 8), brass, Kit.along(Vector3(x, top - 0.12, DEPTH), Vector3(x, top - 0.12, DEPTH + 0.07)), Color.WHITE, false)
	# picture lamps on the cornice
	for s in [-0.5, 0.5]:
		b.add(Kit.tube([Vector3(s * w * 0.5, top + 0.16, DEPTH + 0.1), Vector3(s * w * 0.5, top + 0.2, DEPTH + 0.2), Vector3(s * w * 0.5, top + 0.15, DEPTH + 0.27)], [0.006, 0.006, 0.006], 8), brass, Transform3D.IDENTITY, Color.WHITE, false)
		b.add(Kit.bar(0.026, 0.42, 14), brass, Kit.along(Vector3(s * w * 0.5 - 0.21, top + 0.14, DEPTH + 0.28), Vector3(s * w * 0.5 + 0.21, top + 0.14, DEPTH + 0.28)), Color.WHITE, false)
		b.add(Kit.rbox(Vector3(0.38, 0.006, 0.03), 0.002), Props.glow(Color(1.0, 0.75, 0.45), 6.0), Props.at(Vector3(s * w * 0.5, top + 0.113, DEPTH + 0.277)), Color.WHITE, false)


# A stack of folded bolts: every one a different thickness, not quite square to its neighbours, one or two pulled forward.
static func _bolts(b: Kit.Batch, iw: float, ih: float, rng: RandomNumberGenerator) -> void:
	var fam: Array = _pick(rng, STOCK if rng.randf() < 0.75 else STOCK.slice(0, 4))
	var y := 0.0
	var fill := ih * rng.randf_range(0.66, 0.98)
	while true:
		var th := rng.randf_range(0.04, 0.078)
		if y + th > fill:
			break
		var ww := iw - rng.randf_range(0.0, 0.05)
		var d := DEPTH - rng.randf_range(0.05, 0.1)
		var fwd := rng.randf_range(-0.012, 0.012) + (0.045 if rng.randf() < 0.08 else 0.0)
		var pat: int = _pick(rng, fam[1])
		b.add(Kit.fold(Vector3(ww, th * 0.96, d)), Kit.cloth(pat), Transform3D(Basis.from_euler(Vector3(0, rng.randf_range(-0.012, 0.012), rng.randf_range(-0.006, 0.006))), Vector3(rng.randf_range(-0.01, 0.01), y + th * 0.5, d * 0.5 + 0.03 + fwd)),
			dye(_pick(rng, fam[0])).lightened(rng.randf_range(0.0, 0.05)), false)
		if rng.randf() < 0.3:         # the mill's ticket
			b.add(Kit.rbox(Vector3(0.05, 0.0012, 0.055), 0.0004), Kit.paper(), Transform3D(Basis.from_euler(Vector3(1.35, rng.randf_range(-0.2, 0.2), 0)), Vector3(rng.randf_range(-0.22, 0.22), y + th * 0.5 - 0.006, d + 0.034 + fwd)), Color.WHITE, false)
		y += th


# Rolls end on, stacked like logs, each wound round a card tube.
static func _rolls(b: Kit.Batch, iw: float, ih: float, rng: RandomNumberGenerator) -> void:
	var fam: Array = _pick(rng, STOCK)
	var r := rng.randf_range(0.05, 0.068)
	var n0 := int(iw / (2.0 * r + 0.004))
	var y := r
	var row := 0
	while n0 - row > 0 and y + r < ih:
		var n := n0 - row
		for k in n:
			if row > 0 and rng.randf() < 0.12:
				continue
			var x := (float(k) - float(n - 1) * 0.5) * (2.0 * r + 0.004)
			var L := DEPTH - rng.randf_range(0.05, 0.1)
			var rr := r * rng.randf_range(0.9, 1.0)
			var c := dye(_pick(rng, fam[0]))
			b.add(Kit.bar(rr, L, 18), Kit.cloth(_pick(rng, fam[1])), Transform3D(Basis(Vector3.RIGHT, PI * 0.5), Vector3(x, y - r + rr, L * 0.5 + 0.03)), c, false)
			b.add(Kit.bar(0.017, L + 0.024, 12), Kit.paper(), Transform3D(Basis(Vector3.RIGHT, PI * 0.5), Vector3(x, y - r + rr, L * 0.5 + 0.03)), Color("#b99a6c"), false)
			b.add(Kit.bar(0.012, L + 0.0255, 12), Kit.enamel(), Transform3D(Basis(Vector3.RIGHT, PI * 0.5), Vector3(x, y - r + rr, L * 0.5 + 0.03)), Color("#1a120c"), false)
		y += r * 1.76
		row += 1


static func _boxes(b: Kit.Batch, iw: float, ih: float, rng: RandomNumberGenerator) -> void:
	var cols := ["#3b4a40", "#6a2a26", "#8a7a5a", "#2c3346", "#5a4632"]
	for c in 2:
		var y := 0.0
		for k in rng.randi_range(1, 2):
			var s := Vector3(iw * 0.47, ih * rng.randf_range(0.36, 0.46), 0.34)
			var col := Color(_pick(rng, cols))
			var x := (float(c) - 0.5) * iw * 0.5
			b.add(Kit.rbox(s, 0.004), Kit.enamel(), Transform3D(Basis(Vector3.UP, rng.randf_range(-0.03, 0.03)), Vector3(x, y + s.y * 0.5, 0.22)), col, false)
			b.add(Kit.rbox(Vector3(s.x + 0.008, 0.045, s.z + 0.008), 0.004), Kit.enamel(), Props.at(Vector3(x, y + s.y - 0.02, 0.22)), col.lightened(0.08), false)
			_label(b, rng.randi() % 32, 0.13, 0.05, Props.at(Vector3(x, y + s.y * 0.42, 0.396)))
			y += s.y + 0.002


# Glass jars of buttons.
static func _jars(b: Kit.Batch, iw: float, rng: RandomNumberGenerator) -> void:
	var cols := ["#d9ceb0", "#3a2418", "#8a6a3a", "#1c1c20", "#7a2622", "#c79a48", "#5a6a72"]
	for k in 4:
		jar(b, Vector3((float(k) - 1.5) * iw / 4.1, 0.0, 0.3 + rng.randf_range(-0.02, 0.02)), Color(cols[(k + rng.randi() % 3) % 7]), rng, rng.randf_range(0.5, 0.85))


static func jar(b: Kit.Batch, at: Vector3, col: Color, rng: RandomNumberGenerator, full := 0.7) -> void:
	b.add(Kit.lathe([Vector2(0.001, 0.0), Vector2(0.056, 0.0), Vector2(0.06, 0.008), Vector2(0.06, 0.15), Vector2(0.046, 0.175), Vector2(0.046, 0.19)], 18), Kit.glass(), Props.at(at), Color.WHITE, false)
	b.add(Kit.lathe([Vector2(0.052, 0.185), Vector2(0.052, 0.2), Vector2(0.02, 0.212), Vector2(0.012, 0.22), Vector2(0.019, 0.236), Vector2(0.001, 0.246)], 16), Kit.wood("mahogany"), Props.at(at), Color.WHITE, false)
	var btn := Kit.bar(0.011, 0.0035, 9)
	for i in int(70.0 * full):
		var a := rng.randf() * TAU
		var y := 0.008 + 0.14 * full * float(i) / (70.0 * full)
		var r := rng.randf_range(0.02, 0.046) if i % 6 else 0.01
		b.add(btn, Kit.enamel(), Transform3D(Basis.from_euler(Vector3(rng.randf_range(-0.9, 0.9), a, rng.randf_range(-0.9, 0.9))), at + Vector3(r * cos(a), y, r * sin(a))), col.lightened(rng.randf_range(0.0, 0.25)), false)


static func ladder(b: Kit.Batch, h: float, out: float) -> void:
	var lean := atan2(out, h)
	var up := Vector3(0, cos(lean), -sin(lean))
	var L := sqrt(h * h + out * out)
	for s in [-1.0, 1.0]:
		var foot := Vector3(s * 0.21, 0.05, out)
		Kit.board(b, "mahogany", Vector3(0.028, L, 0.07), foot + up * L * 0.5, Vector3(-lean, 0, 0), 0.006)
		b.add(Kit.bar(0.045, 0.022, 18), Kit.brass(), Transform3D(Basis(Vector3.BACK, PI * 0.5), Vector3(s * 0.235, 0.045, out)), Color.WHITE, false)
		b.add(Kit.tube([foot + up * L, foot + up * L + Vector3(0, 0.05, 0.0), foot + up * L + Vector3(0, 0.04, -0.05)], [0.008, 0.008, 0.008], 8), Kit.brass(), Transform3D.IDENTITY, Color.WHITE, false)
	for k in 9:
		Kit.board(b, "mahogany", Vector3(0.4, 0.022, 0.085), Vector3(0, 0.05, out) + up * (0.24 + 0.285 * float(k)), Vector3.ZERO, 0.006)


# ---------------------------------------------------------------- the cutting bench
const BENCH := Vector3(2.5, 0.92, 1.1)

# A coat half cut out: a length of cloth on the beech top with card patterns chalked round on it, and the cutter's tools.
static func bench(b: Kit.Batch, rng: RandomNumberGenerator) -> void:
	var L := BENCH.x
	var H := BENCH.y
	var W := BENCH.z
	for k in 5:
		Kit.board(b, "beech", Vector3(L, 0.06, W / 5.0 - 0.0015), Vector3(0, H - 0.03, (float(k) - 2.0) * W / 5.0), Vector3.ZERO, 0.003)
	Kit.board(b, "walnut", Vector3(L - 0.16, 0.11, W - 0.16), Vector3(0, H - 0.115, 0), Vector3.ZERO, 0.004)
	var leg := Kit.lathe([Vector2(0.03, 0.0), Vector2(0.036, 0.05), Vector2(0.03, 0.09), Vector2(0.044, 0.13), Vector2(0.052, 0.3), Vector2(0.046, 0.46), Vector2(0.032, 0.54), Vector2(0.05, 0.565), Vector2(0.05, 0.59), Vector2(0.036, 0.605)], 18)
	for sx in [-1.0, 1.0]:
		for sz in [-1.0, 1.0]:
			var p := Vector3(sx * (L * 0.5 - 0.12), 0, sz * (W * 0.5 - 0.12))
			b.add(leg, Kit.wood("walnut"), Props.at(p))
			Kit.board(b, "walnut", Vector3(0.1, 0.26, 0.1), p + Vector3(0, 0.735, 0), Vector3.ZERO, 0.006)
	Kit.board(b, "beech", Vector3(L - 0.24, 0.028, W - 0.24), Vector3(0, 0.2, 0), Vector3.ZERO, 0.004)
	for k in 2:       # drawers in the apron
		Kit.board(b, "walnut", Vector3(0.52, 0.085, 0.02), Vector3(-0.42 + 0.84 * float(k), H - 0.115, W * 0.5 - 0.075), Vector3.ZERO, 0.005, false)
		b.add(Kit.lathe([Vector2(0.007, 0), Vector2(0.006, 0.012), Vector2(0.014, 0.02), Vector2(0.001, 0.028)], 12), Kit.brass(), Transform3D(Basis(Vector3.RIGHT, PI * 0.5), Vector3(-0.42 + 0.84 * float(k), H - 0.115, W * 0.5 - 0.065)), Color.WHITE, false)
	# rolls of cloth and brown paper, and folded lengths on the lower shelf
	for k in 6:
		var fam: Array = STOCK[[0, 2, 1, 5, 3, 4][k]]
		var r := 0.055 + 0.012 * float(k % 3)
		b.add(Kit.bar(r, 0.92, 18), Kit.cloth(fam[1][0]), Transform3D(Basis(Vector3.RIGHT, PI * 0.5), Vector3(-0.95 + 0.15 * float(k), 0.216 + r, 0.0)), dye(fam[0][k % 4]))
		b.add(Kit.bar(0.018, 0.945, 12), Kit.paper(), Transform3D(Basis(Vector3.RIGHT, PI * 0.5), Vector3(-0.95 + 0.15 * float(k), 0.216 + r, 0.0)), Color("#b99a6c"), false)
	var y := 0.215
	for k in 6:
		b.add(Kit.fold(Vector3(0.62, 0.049, 0.6)), Kit.cloth([4, 5, 6][k % 3]), Transform3D(Basis(Vector3.UP, 0.02 * float(k % 3 - 1)), Vector3(0.6, y + 0.025, 0)), dye(STOCK[k % 4][0][k % 4]))
		y += 0.05

	# the cloth being cut: it runs off the front edge and falls in folds
	var cx := -0.42
	var cw := 1.3
	var zb := -W * 0.5 + 0.06
	var ze := W * 0.5
	var f := func(u: float, v: float) -> Vector3:
		var run := v * (ze - zb + 0.5)
		var x := cx + (u - 0.5) * cw + 0.012 * sin(v * 5.0)
		var rip := 0.0035 * sin(x * 13.0 + 2.0 * sin(run * 6.0)) + 0.003 * sin(run * 17.0 + x * 5.0)
		var over := run - (ze - zb)
		if over <= 0.0:
			return Vector3(x, H + 0.006 + maxf(rip, -0.003), zb + run)
		var turn := minf(over / 0.03, 1.0) * PI * 0.5
		var drop := maxf(over - 0.03, 0.0)
		var fold := smoothstep(0.0, 0.3, drop)
		return Vector3(x + 0.03 * fold * sin(u * 9.0), H + 0.006 - 0.02 * (1.0 - cos(turn)) - drop, ze + 0.02 * sin(turn) + fold * (0.028 + 0.028 * sin(u * TAU * 4.5 + 1.0)))
	b.add(Kit.sheet(72, 60, f, Vector3(0, 1, 0.6)), Kit.cloth(4), Transform3D.IDENTITY, Color("#2b3346"))
	# patterns laid on it, chalked round, held by weights
	var deck := H + 0.0135
	var lay := [[0, Vector3(-0.8, 0, -0.1), 0.05], [1, Vector3(-0.36, 0, -0.07), -0.06], [2, Vector3(0.03, 0, -0.17), 0.1]]
	for q in lay:
		var pos: Vector3 = q[1] + Vector3(0, deck, 0)
		var bs := Basis.from_euler(Vector3(-PI * 0.5, 0, q[2]))
		b.add(Kit.quad(0.42, 0.77, Rect2(float(int(q[0]) % 4) * 0.25, float(int(q[0]) / 4) * 0.5, 0.25, 0.5)), Kit.decor("patterns.png", {"cut_out": true}), Transform3D(bs, pos), Color(1.12, 1.08, 1.0), false)
		for s in [-1.0, 1.0]:
			b.add(Kit.lathe([Vector2(0.001, 0), Vector2(0.03, 0), Vector2(0.032, 0.004), Vector2(0.03, 0.016), Vector2(0.01, 0.02), Vector2(0.009, 0.03), Vector2(0.014, 0.036), Vector2(0.001, 0.042)], 18), Kit.brass(0.34),
				Props.at(pos + Vector3(0.03 * s, 0.001, 0.17 * s)), Color.WHITE)
	for k in 7:       # chalk lines
		var z := -0.42 + 0.115 * float(k)
		b.add(Kit.rbox(Vector3(0.12 + 0.05 * float(k % 3), 0.0008, 0.0035), 0.0003), Kit.enamel(), Transform3D(Basis(Vector3.UP, 0.5 * sin(float(k) * 2.0)), Vector3(-0.575 + 0.42 * float(k % 2), deck - 0.001, z)), Color("#e8e6df"), false)
	shears(b, Transform3D(Basis(Vector3.UP, 0.65), Vector3(0.06, deck + 0.004, 0.36)), 1.0)

	# the other end: work in hand
	var fx := 0.72
	y = H
	for k in 4:
		b.add(Kit.fold(Vector3(0.44, 0.029, 0.33)), Kit.cloth([5, 4, 6, 0][k]), Transform3D(Basis(Vector3.UP, [0.04, -0.05, 0.03, 0.09][k]), Vector3(fx + 0.2, y + 0.015, -0.32)), dye(["#4b3a28", "#5f6063", "#475539", "#c9b994"][k]))
		y += 0.03
	tape(b, Transform3D(Basis(Vector3.UP, 0.3), Vector3(fx + 0.12, H + 0.0015, 0.12)))
	pincushion(b, Vector3(fx - 0.12, H, 0.02), rng)
	for k in 9:
		spool(b, Vector3(fx + 0.36 + 0.055 * float(k % 3), H, 0.02 + 0.055 * float(k / 3)), Color.from_hsv(rng.randf(), rng.randf_range(0.25, 0.75), rng.randf_range(0.3, 0.75)), 1.0)
	for k in 5:
		b.add(Kit.rbox(Vector3(0.05, 0.007, 0.038), 0.003), Kit.enamel(), Transform3D(Basis(Vector3.UP, float(k) * 1.3), Vector3(fx - 0.06 + 0.05 * float(k % 3), H + 0.004 + 0.007 * float(k / 3), 0.42)), Color(["#e9e6de", "#c8574a", "#6d8fb0", "#e4c95a", "#e9e6de"][k]), false)
	# the long rule and the square, brass at their ends
	Kit.board(b, "beech", Vector3(1.0, 0.007, 0.05), Vector3(0.62, H + 0.0035, 0.5), Vector3(0, 0.02, 0), 0.002, false)
	for s in [-1.0, 1.0]:
		b.add(Kit.rbox(Vector3(0.02, 0.0085, 0.052), 0.001), Kit.brass(), Props.at(Vector3(0.62 + 0.49 * s, H + 0.004, 0.5 - 0.0098 * s)), Color.WHITE, false)
	for k in 48:
		b.add(Kit.rbox(Vector3(0.0012, 0.0004, 0.014 if k % 4 else 0.026), 0.0001), Kit.enamel(), Props.at(Vector3(0.14 + 0.02 * float(k), H + 0.0073, 0.518 - 0.0004 * float(k - 24))), Color("#1a120c"), false)
	swatch_book(b, Transform3D(Basis(Vector3.UP, -0.35), Vector3(fx + 0.02, H, -0.32)).translated_local(Vector3(-0.36, 0, 0.05)))
	mug(b, Vector3(1.13, H, -0.12), Color("#33483c"), rng)
	b.add(Kit.rbox(Vector3(0.3, 0.001, 0.21), 0.0003), Kit.paper(), Transform3D(Basis(Vector3.UP, 0.25), Vector3(fx + 0.27, H + 0.001, 0.34)), Color.WHITE, false)


static func shears(b: Kit.Batch, xf: Transform3D, k: float) -> void:
	var base := b.base
	b.base = base * xf * Transform3D(Basis().scaled(Vector3(k, k, k)), Vector3.ZERO)
	for s in [-1.0, 1.0]:
		var bs := Basis(Vector3.UP, s * 0.16)
		var y: float = 0.003 + 0.0045 * (s + 1.0) * 0.5
		b.add(Kit.tube([Vector3(-0.01, y, 0), Vector3(-0.07, y, s * 0.003), Vector3(-0.135, y, s * 0.002), Vector3(-0.19, y, -s * 0.004)], [Vector2(0.004, 0.011), Vector2(0.0032, 0.0125), Vector2(0.0026, 0.009), Vector2(0.001, 0.0015)], 8, Vector3.UP), Kit.steel(), Transform3D(bs, Vector3.ZERO), Color.WHITE, false)
		var bow: Array = []
		var rad: Array = []
		for i in 15:
			var a := TAU * float(i) / 14.0 + PI
			bow.append(Vector3(0.105 + 0.046 * cos(a), y + 0.003, -s * (0.012 + 0.0) + 0.0245 * sin(a) - s * 0.012))
			rad.append(0.0058)
		b.add(Kit.tube([Vector3(-0.012, y, 0), Vector3(0.03, y + 0.001, -s * 0.004), Vector3(0.064, y + 0.003, -s * 0.02)], [0.0075, 0.0065, 0.0065], 9, Vector3.UP), Kit.iron(), Transform3D(bs, Vector3.ZERO), Color.WHITE, false)
		b.add(Kit.tube(bow, rad, 9, Vector3.UP), Kit.iron(), Transform3D(bs, Vector3.ZERO), Color.WHITE, false)
	b.add(Kit.bar(0.0075, 0.013, 14), Kit.brass(), Props.at(Vector3(0, 0.007, 0)), Color.WHITE, false)
	b.base = base


# A tape measure let fall: it curls over itself, its inches marked.
static func tape(b: Kit.Batch, xf: Transform3D) -> void:
	var c := func(t: float) -> Vector3:
		var a := t * 8.5
		var r := 0.035 + 0.1 * t
		return Vector3(r * cos(a) + 0.18 * t * t, 0.008 + 0.012 * absf(sin(a * 0.5)) * (1.0 - t), r * sin(a) * 0.8)
	var f := func(u: float, v: float) -> Vector3:
		var p: Vector3 = c.call(v)
		var d: Vector3 = ((c.call(minf(v + 0.01, 1.0)) as Vector3) - (c.call(maxf(v - 0.01, 0.0)) as Vector3)).normalized()
		return p + d.cross(Vector3.UP).normalized() * (u - 0.5) * 0.017
	b.add(Kit.sheet(1, 90, f, Vector3.UP), Kit.enamel(), xf, Color("#e2c65a"), false)
	for k in 60:
		var v := (float(k) + 0.5) / 60.0
		var p: Vector3 = c.call(v)
		var d: Vector3 = ((c.call(v + 0.005) as Vector3) - (c.call(v - 0.005) as Vector3)).normalized()
		var side := d.cross(Vector3.UP).normalized()
		b.add(Kit.rbox(Vector3(0.0011, 0.0003, 0.007 if k % 5 else 0.013), 0.0001), Kit.enamel(), xf * Transform3D(Basis(d, side.cross(d).normalized(), side), p + side * 0.003 + Vector3(0, 0.0006, 0)), Color("#1c1610"), false)


static func pincushion(b: Kit.Batch, at: Vector3, rng: RandomNumberGenerator) -> void:
	b.add(Kit.puff(Vector3(0.095, 0.062, 0.095), 0.9, 20, 12), Kit.velvet(Color("#8a1f22")), Props.at(at + Vector3(0, 0.03, 0)))
	for k in 6:
		b.add(Kit.puff(Vector3(0.05, 0.004, 0.012), 0.9, 8, 4), Kit.enamel(), Transform3D(Basis(Vector3.UP, TAU * float(k) / 6.0), at + Vector3(0, 0.0605, 0)).translated_local(Vector3(0.018, 0, 0)), Color("#3f5a32"), false)
	for k in 22:
		var a := rng.randf() * TAU
		var t := rng.randf_range(0.15, 1.1)
		var d := Vector3(sin(t) * cos(a), cos(t), sin(t) * sin(a))
		var p := at + Vector3(0, 0.03, 0) + d * Vector3(0.046, 0.03, 0.046)
		var e := p + (d + Vector3(rng.randf_range(-0.2, 0.2), 0.3, rng.randf_range(-0.2, 0.2))).normalized() * 0.022
		b.add(Kit.bar(0.0005, p.distance_to(e), 4), Kit.steel(), Kit.along(p, e), Color.WHITE, false)
		b.add(Kit.puff(Vector3(0.0065, 0.0065, 0.0065), 1.0, 8, 5), Kit.enamel(), Props.at(e), Color(_pick(rng, ["#e8e4da", "#d02a2a", "#2a5ad0", "#e0b020", "#2f8a4a", "#1c1c20"])), false)


static func spool(b: Kit.Batch, at: Vector3, col: Color, k := 1.0, up := Basis()) -> void:
	var xf := Transform3D(up.scaled(Vector3(k, k, k)), at)
	b.add(Kit.lathe([Vector2(0.001, 0), Vector2(0.017, 0), Vector2(0.018, 0.003), Vector2(0.011, 0.007), Vector2(0.011, 0.041), Vector2(0.018, 0.045), Vector2(0.017, 0.048), Vector2(0.001, 0.048)], 12), Kit.wood("beech"), xf, Color.WHITE, false)
	b.add(Kit.lathe([Vector2(0.012, 0.007), Vector2(0.0155, 0.009), Vector2(0.016, 0.024), Vector2(0.0155, 0.039), Vector2(0.012, 0.041)], 12), Kit.cloth(0), xf, col, false)


static func swatch_book(b: Kit.Batch, xf: Transform3D) -> void:
	b.add(Kit.rbox(Vector3(0.3, 0.004, 0.21), 0.0015), Kit.leather(Color("#3a1c14")), xf * Props.at(Vector3(0, 0.002, 0)), Color.WHITE, false)
	for s in [-1.0, 1.0]:
		for k in 9:
			b.add(Kit.rbox(Vector3(0.135, 0.003, 0.19), 0.0012), Kit.cloth([4, 5, 6, 3][k % 4]), xf * Transform3D(Basis.from_euler(Vector3(0, 0.012 * float(k % 3 - 1), s * 0.012 * float(k))), Vector3(s * 0.072, 0.0055 + 0.0028 * float(k), 0)), dye(STOCK[(k + int(s) + 4) % 9][0][k % 4]), false)


static func mug(b: Kit.Batch, at: Vector3, col: Color, rng: RandomNumberGenerator) -> void:
	b.add(Kit.lathe([Vector2(0.001, 0.0), Vector2(0.036, 0.0), Vector2(0.04, 0.01), Vector2(0.041, 0.1), Vector2(0.038, 0.1), Vector2(0.036, 0.02)], 18), Kit.enamel(), Props.at(at), col)
	for k in 9:
		var a := TAU * float(k) / 9.0
		var e := at + Vector3(0.045 * cos(a), 0.155 + rng.randf_range(0.0, 0.05), 0.045 * sin(a))
		b.add(Kit.bar(0.0038, 0.17, 6), Kit.enamel(), Kit.along(at + Vector3(0.018 * cos(a), 0.02, 0.018 * sin(a)), e), Color(_pick(rng, ["#b5432e", "#2c3346", "#c79a48", "#33483c", "#1c1c20"])), false)


# ---------------------------------------------------------------- card patterns on their rail
static func pattern_rail(b: Kit.Batch, L: float, y: float, rng: RandomNumberGenerator) -> void:
	var iron := Kit.iron()
	for z in [0.1, 0.2]:
		b.add(Kit.bar(0.009, L, 10), iron, Kit.along(Vector3(-L * 0.5, y, z), Vector3(L * 0.5, y, z)))
	for k in 4:
		var x := lerpf(-L * 0.5 + 0.05, L * 0.5 - 0.05, float(k) / 3.0)
		b.add(Kit.tube([Vector3(x, y + 0.12, 0.0), Vector3(x, y + 0.02, 0.09), Vector3(x, y, 0.24)], [0.008, 0.008, 0.008], 8), iron, Transform3D.IDENTITY, Color.WHITE, false)
	var card := Kit.decor("patterns.png", {"cut_out": true})
	for row in 2:
		var n := int(L / 0.19)
		for k in n:
			var i := rng.randi() % 8
			var s := rng.randf_range(0.86, 1.05)
			var w := 0.4 * s
			var h := 0.75 * s
			var hole: float = {6: 0.27, 3: 0.2}.get(i, 0.11)
			var x := -L * 0.5 + 0.16 + (L - 0.32) * (float(k) + rng.randf_range(-0.2, 0.2)) / float(n - 1)
			var z := 0.1 + 0.1 * float(row) + 0.006 * float(k % 5)
			var hang := 0.09 + rng.randf_range(0.0, 0.05)
			var g := 0.8 + 0.3 * rng.randf()
			b.add(Kit.tube([Vector3(x, y + 0.006, z), Vector3(x, y - hang * 0.5, z + 0.004), Vector3(x, y - hang, z)], [0.0012, 0.0012, 0.0012], 5), Kit.enamel(), Transform3D.IDENTITY, Color("#d8ccb0"), false)
			b.add(Kit.quad(w, h, Rect2(float(i % 4) * 0.25, float(i / 4) * 0.5, 0.25, 0.5)), card, Transform3D(Basis.from_euler(Vector3(rng.randf_range(-0.03, 0.0), rng.randf_range(-0.14, 0.14), rng.randf_range(-0.05, 0.05))), Vector3(x, y - hang - h * (0.5 - hole), z)), Color(g, g, g))


# ---------------------------------------------------------------- the machinist's corner
# The wall of thread: a board of pegs, the spools sorted by colour as a machinist keeps them.
static func thread_wall(b: Kit.Batch, w: float, h: float, y: float, rng: RandomNumberGenerator) -> void:
	Kit.board(b, "walnut", Vector3(w, h, 0.02), Vector3(0, y + h * 0.5, 0.012), Vector3.ZERO, 0.004)
	for s in [-1.0, 1.0]:
		Kit.board(b, "walnut", Vector3(0.05, h + 0.06, 0.05), Vector3(s * w * 0.5, y + h * 0.5, 0.025), Vector3.ZERO, 0.01)
		Kit.board(b, "walnut", Vector3(w + 0.1, 0.05, 0.06), Vector3(0, y + h * 0.5 + s * h * 0.5, 0.03), Vector3.ZERO, 0.012)
	var nx := int((w - 0.08) / 0.066)
	var ny := int((h - 0.08) / 0.088)
	var body := Kit.lathe([Vector2(0.021, 0.006), Vector2(0.0235, 0.012), Vector2(0.022, 0.05), Vector2(0.017, 0.058)], 10)
	var core := Kit.lathe([Vector2(0.024, 0.0), Vector2(0.024, 0.004), Vector2(0.012, 0.006), Vector2(0.012, 0.062), Vector2(0.001, 0.066)], 10)
	var tilt := Basis(Vector3.RIGHT, PI * 0.5 - 0.45)
	for j in ny:
		for i in nx:
			if rng.randf() < 0.05:
				continue
			var t := (float(i) + 0.35 * rng.randf()) / float(nx)
			var v := float(j) / float(ny - 1)
			var col := Color.from_hsv(fposmod(0.97 + t * 0.92, 1.0), lerpf(0.78, 0.3, v) * rng.randf_range(0.8, 1.0), lerpf(0.3, 0.82, v) * rng.randf_range(0.9, 1.0))
			if i >= nx - 3:
				var g := lerpf(0.08, 0.9, v)
				col = Color(g, g * 0.98, g * 0.94)
			var p := Vector3((float(i) - float(nx - 1) * 0.5) * 0.066, y + 0.05 + 0.088 * float(j), 0.03)
			b.add(core, Kit.wood("beech"), Transform3D(tilt, p), Color.WHITE, false)
			b.add(body, Kit.cloth(0), Transform3D(tilt, p), col, false)


# A treadle sewing machine: an iron stand with a wide pedal, an oak top with drawers, a black japanned head with gilt lines, a sleeve
# under the needle.
static func treadle(b: Kit.Batch, rng: RandomNumberGenerator) -> void:
	var iron := Kit.iron()
	var gilt := Kit.brass(0.35)
	var L := 1.06
	var D := 0.46
	var H := 0.77
	Kit.board(b, "oak", Vector3(L, 0.034, D), Vector3(0, H - 0.017, 0), Vector3.ZERO, 0.01)
	for s in [-1.0, 1.0]:
		Kit.board(b, "oak", Vector3(0.17, 0.26, D - 0.06), Vector3(s * (L * 0.5 - 0.1), H - 0.165, 0), Vector3.ZERO, 0.005)
		for k in 2:
			Kit.board(b, "oak", Vector3(0.145, 0.108, 0.02), Vector3(s * (L * 0.5 - 0.1), H - 0.1 - 0.122 * float(k), D * 0.5 - 0.026), Vector3.ZERO, 0.008, false)
			b.add(Kit.lathe([Vector2(0.006, 0), Vector2(0.005, 0.01), Vector2(0.012, 0.017), Vector2(0.001, 0.024)], 10), gilt, Transform3D(Basis(Vector3.RIGHT, PI * 0.5), Vector3(s * (L * 0.5 - 0.1), H - 0.1 - 0.122 * float(k), D * 0.5 - 0.016)), Color.WHITE, false)
		# cast sides: two legs, a cross and scrolls between them
		var x: float = s * (L * 0.5 - 0.23)
		for e in [-1.0, 1.0]:
			b.add(Kit.tube([Vector3(x, H - 0.04, e * 0.13), Vector3(x, 0.45, e * 0.1), Vector3(x, 0.2, e * 0.17), Vector3(x, 0.04, e * 0.23), Vector3(x, 0.012, e * 0.25)], [0.016, 0.013, 0.014, 0.017, 0.02], 8), iron)
			var scroll: Array = []
			for i in 16:
				var a := float(i) * 0.55
				var r := 0.075 * (1.0 - float(i) / 19.0)
				scroll.append(Vector3(x, 0.36 + e * 0.13 + r * sin(a) * e, r * cos(a)))
			var rr: Array = []
			rr.resize(16)
			rr.fill(0.007)
			b.add(Kit.tube(scroll, rr, 7), iron, Transform3D.IDENTITY, Color.WHITE, false)
		b.add(Kit.tube([Vector3(x, 0.6, -0.12), Vector3(x, 0.36, 0.0), Vector3(x, 0.12, 0.19)], [0.008, 0.008, 0.008], 7), iron, Transform3D.IDENTITY, Color.WHITE, false)
		b.add(Kit.tube([Vector3(x, 0.6, 0.12), Vector3(x, 0.36, 0.0), Vector3(x, 0.12, -0.19)], [0.008, 0.008, 0.008], 7), iron, Transform3D.IDENTITY, Color.WHITE, false)
	b.add(Kit.bar(0.012, L - 0.46, 10), iron, Kit.along(Vector3(-L * 0.5 + 0.23, 0.13, 0), Vector3(L * 0.5 - 0.23, 0.13, 0)))
	for k in 7:      # the pedal's lattice
		b.add(Kit.rbox(Vector3(0.38, 0.008, 0.016), 0.003), iron, Transform3D(Basis(Vector3.RIGHT, 0.18), Vector3(0, 0.135 - 0.0072 * float(k - 3), 0.04 * float(k - 3))), Color.WHITE, false)
	for k in 6:
		b.add(Kit.rbox(Vector3(0.016, 0.008, 0.26), 0.003), iron, Transform3D(Basis(Vector3.RIGHT, 0.18), Vector3(-0.182 + 0.073 * float(k), 0.135, 0)), Color.WHITE, false)
	# the flywheel and its belt
	var wheel: Array = []
	for i in 25:
		wheel.append(Vector3(0.235, 0.34 + 0.155 * sin(TAU * float(i) / 24.0), 0.155 * cos(TAU * float(i) / 24.0)))
	var wr: Array = []
	wr.resize(25)
	wr.fill(0.011)
	b.add(Kit.tube(wheel, wr, 8), iron, Transform3D.IDENTITY, Color.WHITE, false)
	for k in 5:
		var a := TAU * float(k) / 5.0
		b.add(Kit.bar(0.006, 0.15, 7), iron, Kit.along(Vector3(0.235, 0.34, 0), Vector3(0.235, 0.34 + 0.15 * sin(a), 0.15 * cos(a))), Color.WHITE, false)
	for s in [-1.0, 1.0]:
		b.add(Kit.bar(0.0028, 0.6, 6), Kit.leather(Color("#5a3520")), Kit.along(Vector3(0.235, 0.36, s * 0.155), Vector3(0.235, H + 0.13, s * 0.045)), Color.WHITE, false)

	# the head
	var jap := Props.metal(Color("#0b0b0c"), 0.16, 0.0)
	var y := H
	b.add(Kit.rbox(Vector3(0.38, 0.045, 0.175), 0.014), jap, Props.at(Vector3(0.0, y + 0.0225, 0)))
	b.add(Kit.tube([Vector3(0.135, y + 0.04, 0), Vector3(0.137, y + 0.1, 0), Vector3(0.133, y + 0.19, 0), Vector3(0.115, y + 0.235, 0), Vector3(0.07, y + 0.255, 0), Vector3(0.0, y + 0.25, 0), Vector3(-0.09, y + 0.247, 0), Vector3(-0.135, y + 0.24, 0), Vector3(-0.155, y + 0.236, 0)],
		[Vector2(0.05, 0.055), Vector2(0.036, 0.04), Vector2(0.036, 0.036), Vector2(0.036, 0.036), Vector2(0.033, 0.034), Vector2(0.026, 0.03), Vector2(0.026, 0.028), Vector2(0.034, 0.028), Vector2(0.024, 0.02)], 16, Vector3.BACK), jap)
	b.add(Kit.rbox(Vector3(0.05, 0.13, 0.05), 0.014), jap, Props.at(Vector3(-0.14, y + 0.2, 0)))
	b.add(Kit.rbox(Vector3(0.003, 0.11, 0.04), 0.001), Kit.steel(), Props.at(Vector3(-0.166, y + 0.2, 0)), Color.WHITE, false)
	b.add(Kit.bar(0.0045, 0.14, 8), Kit.steel(), Props.at(Vector3(-0.14, y + 0.115, 0)), Color.WHITE, false)
	b.add(Kit.rbox(Vector3(0.022, 0.006, 0.03), 0.002), Kit.steel(), Props.at(Vector3(-0.14, y + 0.056, 0.006)), Color.WHITE, false)
	b.add(Kit.rbox(Vector3(0.12, 0.002, 0.13), 0.0008), Kit.steel(), Props.at(Vector3(-0.12, y + 0.046, 0)), Color.WHITE, false)
	b.add(Kit.lathe([Vector2(0.001, 0.0), Vector2(0.06, 0.0), Vector2(0.066, 0.006), Vector2(0.066, 0.018), Vector2(0.05, 0.022), Vector2(0.02, 0.026), Vector2(0.001, 0.03)], 26), Kit.steel(), Transform3D(Basis(Vector3.BACK, -PI * 0.5), Vector3(0.172, y + 0.2, 0)))
	for q in [[Vector3(-0.12, y + 0.262, 0.024), Vector3(0.06, y + 0.262, 0.027)], [Vector3(-0.1, y + 0.232, 0.028), Vector3(0.07, y + 0.232, 0.033)], [Vector3(-0.17, y + 0.04, 0.0885), Vector3(0.17, y + 0.04, 0.0885)], [Vector3(-0.17, y + 0.012, 0.0885), Vector3(0.17, y + 0.012, 0.0885)]]:
		b.add(Kit.bar(0.0011, (q[0] as Vector3).distance_to(q[1]), 5), gilt, Kit.along(q[0], q[1]), Color.WHITE, false)
	for k in 7:      # gilt leaves along the bed
		b.add(Kit.puff(Vector3(0.026, 0.009, 0.002), 1.0, 8, 4), gilt, Transform3D(Basis(Vector3.BACK, 0.5 if k % 2 else -0.5), Vector3(-0.13 + 0.043 * float(k), y + 0.026, 0.0878)), Color.WHITE, false)
	spool(b, Vector3(0.05, y + 0.283, 0), Color("#e3dcc8"), 0.9)
	b.add(Kit.tube([Vector3(0.05, y + 0.31, 0.012), Vector3(-0.05, y + 0.29, 0.02), Vector3(-0.13, y + 0.272, 0.03), Vector3(-0.142, y + 0.15, 0.032), Vector3(-0.14, y + 0.06, 0.002)], [0.0007, 0.0007, 0.0007, 0.0007, 0.0007], 4), Kit.enamel(), Transform3D.IDENTITY, Color("#e3dcc8"), false)
	# the work: a sleeve running off the front
	var f := func(u: float, v: float) -> Vector3:
		var run := v * 0.72
		var x := -0.2 + (u - 0.5) * (0.24 + 0.07 * v) + 0.02 * sin(v * 6.0)
		var over := run - 0.36
		var rip := 0.006 * absf(sin(u * 9.0 + v * 7.0)) + 0.004 * absf(sin(v * 19.0))
		if over < 0.0:
			return Vector3(x, y + 0.049 * smoothstep(0.32, 0.18, run) + 0.004 + rip, -0.13 + run)
		return Vector3(x, y - maxf(over - 0.02, 0.0) + 0.004, 0.235 + minf(over, 0.02) + 0.02 * sin(u * 13.0) * smoothstep(0.0, 0.2, over))
	b.add(Kit.sheet(26, 44, f, Vector3(0, 1, 0.5)), Kit.cloth(5), Transform3D.IDENTITY, dye("#7d6647"))
	shears(b, Transform3D(Basis(Vector3.UP, -0.5), Vector3(0.36, H + 0.003, 0.12)), 0.62)
	for k in 3:
		spool(b, Vector3(0.3 + 0.05 * float(k), H, -0.12), Color(["#1c2436", "#5c1f24", "#c9b994"][k]))


# A bentwood chair: a round seat, hooped back.
static func bentwood(b: Kit.Batch) -> void:
	var w := Kit.wood("walnut")
	b.add(Kit.lathe([Vector2(0.001, 0.45), Vector2(0.19, 0.45), Vector2(0.207, 0.458), Vector2(0.207, 0.476), Vector2(0.195, 0.484), Vector2(0.17, 0.478), Vector2(0.001, 0.474)], 28), w)
	for k in 4:
		var a := PI * 0.25 + PI * 0.5 * float(k)
		b.add(Kit.tube([Vector3(0.16 * cos(a), 0.46, 0.16 * sin(a)), Vector3(0.18 * cos(a), 0.22, 0.18 * sin(a)), Vector3(0.23 * cos(a), 0.0, 0.23 * sin(a))], [0.015, 0.0135, 0.012], 10), w)
	var ring: Array = []
	var rr: Array = []
	for i in 21:
		ring.append(Vector3(0.165 * cos(TAU * float(i) / 20.0), 0.27, 0.165 * sin(TAU * float(i) / 20.0)))
		rr.append(0.009)
	b.add(Kit.tube(ring, rr, 8, Vector3.UP), w, Transform3D.IDENTITY, Color.WHITE, false)
	for q in [[0.185, 0.46, 0.0135], [0.115, 0.36, 0.0095]]:
		var hoop: Array = []
		var hr: Array = []
		for i in 17:
			var a := PI * float(i) / 16.0
			var up := pow(sin(a), 0.6) * float(q[1])
			hoop.append(Vector3(float(q[0]) * cos(a), 0.47 + up, -0.14 - 0.17 * up))
			hr.append(q[2])
		b.add(Kit.tube(hoop, hr, 10, Vector3.UP), w)


# ---------------------------------------------------------------- the pressing bench
static func pressing(b: Kit.Batch, rng: RandomNumberGenerator) -> void:
	var L := 1.5
	var H := 0.86
	var D := 0.56
	Kit.board(b, "oak", Vector3(L, 0.05, D), Vector3(0, H - 0.025, 0), Vector3.ZERO, 0.006)
	Kit.board(b, "oak", Vector3(L - 0.1, 0.1, D - 0.1), Vector3(0, H - 0.1, 0), Vector3.ZERO, 0.004)
	for sx in [-1.0, 1.0]:
		for sz in [-1.0, 1.0]:
			Kit.board(b, "oak", Vector3(0.075, H - 0.05, 0.075), Vector3(sx * (L * 0.5 - 0.08), (H - 0.05) * 0.5, sz * (D * 0.5 - 0.08)), Vector3.ZERO, 0.006)
	Kit.board(b, "oak", Vector3(L - 0.12, 0.025, D - 0.1), Vector3(0, 0.24, 0), Vector3.ZERO, 0.004)
	b.add(Kit.rbox(Vector3(L * 0.7, 0.022, D + 0.02), 0.01), Kit.cloth(6), Props.at(Vector3(-0.17, H + 0.011, 0)), Color("#8d8a80"))
	# iron, ham, sleeve board, a coat front under the damp cloth, the water bowl
	var ix := Vector3(-0.52, H + 0.022, 0.08)
	b.add(Kit.tube([ix + Vector3(-0.1, 0.028, 0), ix + Vector3(-0.02, 0.028, 0), ix + Vector3(0.05, 0.028, 0), ix + Vector3(0.105, 0.026, 0)], [Vector2(0.028, 0.05), Vector2(0.028, 0.055), Vector2(0.027, 0.04), Vector2(0.02, 0.004)], 16, Vector3.UP), Kit.iron())
	b.add(Kit.tube([ix + Vector3(-0.075, 0.05, 0), ix + Vector3(-0.07, 0.115, 0), ix + Vector3(-0.03, 0.13, 0), ix + Vector3(0.03, 0.128, 0), ix + Vector3(0.055, 0.05, 0)], [0.006, 0.006, 0.006, 0.006, 0.006], 8), Kit.steel(), Transform3D.IDENTITY, Color.WHITE, false)
	b.add(Kit.bar(0.014, 0.1, 12), Kit.wood("mahogany", Vector3.UP), Kit.along(ix + Vector3(-0.07, 0.123, 0), ix + Vector3(0.035, 0.129, 0)), Color.WHITE, false)
	b.add(Kit.puff(Vector3(0.36, 0.15, 0.24), 0.85, 24, 14), Kit.cloth(5), Transform3D(Basis(Vector3.UP, 0.5), Vector3(0.12, H + 0.09, -0.03)), Color("#7d3a30"))
	Kit.board(b, "beech", Vector3(0.52, 0.02, 0.13), Vector3(0.53, H + 0.16, 0.05), Vector3(0, 0.1, 0), 0.009)
	Kit.board(b, "beech", Vector3(0.46, 0.018, 0.12), Vector3(0.53, H + 0.01, 0.05), Vector3(0, 0.1, 0), 0.006)
	Kit.board(b, "beech", Vector3(0.05, 0.14, 0.09), Vector3(0.62, H + 0.085, 0.04), Vector3.ZERO, 0.006)
	b.add(Kit.lathe([Vector2(0.001, 0), Vector2(0.045, 0), Vector2(0.09, 0.04), Vector2(0.1, 0.055), Vector2(0.095, 0.055), Vector2(0.05, 0.012)], 20), Kit.enamel(), Props.at(Vector3(-0.2, H + 0.022, -0.16)), Color("#dcd8cc"), false)
	# below: rolled brown paper and folded blankets
	var y := 0.255
	for k in 5:
		b.add(Kit.fold(Vector3(0.58, 0.049, 0.4)), Kit.cloth(6), Transform3D(Basis(Vector3.UP, 0.03 * sin(float(k) * 2.0)), Vector3(-0.38, y + 0.025, 0)), dye(["#8d8a80", "#6b553a", "#a8946c", "#5f6063", "#475539"][k]))
		y += 0.05
	for k in 7:
		var r := rng.randf_range(0.025, 0.04)
		b.add(Kit.bar(r, 0.62 + 0.1 * rng.randf(), 12), Kit.paper(), Transform3D(Basis(Vector3.BACK, PI * 0.5), Vector3(0.35, 0.255 + r + (0.07 if k > 3 else 0.0), -0.13 + 0.085 * float(k % 4) + (0.04 if k > 3 else 0.0))), Color("#c4a273").lightened(0.15 * rng.randf()))


# ---------------------------------------------------------------- finished work
# A tailored coat on a wooden hanger, shoulders across x, facing +z; the hook is at the origin.
static func coat(b: Kit.Batch, xf: Transform3D, col: Color, pat: int, len: float, rng: RandomNumberGenerator) -> void:
	var base := b.base
	b.base = base * xf
	var m := Kit.cloth(pat)
	var y0 := -0.13
	var path: Array = []
	var rad: Array = []
	for q in [[0.0, 0.062, 0.05], [-0.025, 0.1, 0.056], [-0.05, 0.155, 0.06], [-0.08, 0.2, 0.066], [-0.13, 0.216, 0.078], [-0.24, 0.21, 0.092], [-0.42, 0.195, 0.082], [-0.6, 0.215, 0.09], [-0.74, 0.23, 0.092]]:
		path.append(Vector3(0, y0 + float(q[0]), 0))
		rad.append(Vector2(q[1], q[2]))
	if len > 0.8:
		path.append(Vector3(0, y0 - len, 0))
		rad.append(Vector2(0.26, 0.105))
	b.add(Kit.tube(path, rad, 22), m, Transform3D.IDENTITY, col)
	for s in [-1.0, 1.0]:
		var sw := rng.randf_range(-0.02, 0.03)
		b.add(Kit.tube([Vector3(s * 0.165, y0 - 0.055, 0), Vector3(s * 0.212, y0 - 0.085, 0), Vector3(s * 0.24, y0 - 0.17, 0.004), Vector3(s * 0.252, y0 - 0.33, 0.012), Vector3(s * 0.255, y0 - 0.46, 0.03 + sw), Vector3(s * 0.248, y0 - 0.63, 0.055 + sw)],
			[Vector2(0.03, 0.05), Vector2(0.052, 0.068), Vector2(0.058, 0.076), Vector2(0.05, 0.066), Vector2(0.046, 0.06), Vector2(0.037, 0.048)], 14), m, Transform3D.IDENTITY, col)
		# lapel and collar, laid on the front
		b.add(Kit.rbox(Vector3(0.062, 0.3, 0.007), 0.003), m, Transform3D(Basis.from_euler(Vector3(-0.09, s * 0.35, -s * 0.27)), Vector3(s * 0.058, y0 - 0.175, 0.081)), col.lightened(0.05), false)
		b.add(Kit.rbox(Vector3(0.09, 0.04, 0.008), 0.003), m, Transform3D(Basis.from_euler(Vector3(-0.3, s * 0.7, -s * 0.75)), Vector3(s * 0.068, y0 - 0.032, 0.062)), col.lightened(0.05), false)
		b.add(Kit.rbox(Vector3(0.12, 0.035, 0.005), 0.002), m, Transform3D(Basis(Vector3.UP, s * 0.35), Vector3(s * 0.125, y0 - 0.5, 0.079)), col.lightened(0.04), false)
	b.add(Kit.sheet(6, 6, func(u: float, v: float) -> Vector3: return Vector3((u - 0.5) * 0.115 * (1.0 - v), y0 - 0.005 - 0.3 * v, 0.066 + 0.017 * sin(v * 2.4) - 0.6 * pow(absf(u - 0.5) * 0.115 * (1.0 - v), 1.5)), Vector3.BACK), Kit.cloth(0), Transform3D.IDENTITY, Color("#e4dfd2"), false)
	for k in 3:
		b.add(Kit.bar(0.009, 0.005, 10), Kit.enamel(), Transform3D(Basis(Vector3.RIGHT, PI * 0.5), Vector3(0.012, y0 - 0.33 - 0.095 * float(k), 0.09)), Color("#1c130d"), false)
	b.add(Kit.tube([Vector3(-0.2, y0 - 0.05, 0), Vector3(-0.1, y0 - 0.012, 0.0), Vector3(0, y0 + 0.012, 0), Vector3(0.1, y0 - 0.012, 0), Vector3(0.2, y0 - 0.05, 0)], [0.011, 0.013, 0.014, 0.013, 0.011], 8, Vector3.UP), Kit.wood("beech"), Transform3D.IDENTITY, Color.WHITE, false)
	b.add(Kit.tube([Vector3(0, y0 + 0.01, 0), Vector3(0, -0.035, 0), Vector3(0.0, -0.012, 0.02), Vector3(0, 0.012, 0.012), Vector3(0, 0.014, -0.008), Vector3(0, 0.0, -0.018)], [0.0025, 0.0025, 0.0025, 0.0025, 0.0025, 0.0025], 6), Kit.steel(), Transform3D.IDENTITY, Color.WHITE, false)
	b.base = base


# The rail of finished coats: mahogany posts, a brass rail, hat boxes on the shelf over it, shoes on the board under it.
static func coat_rail(b: Kit.Batch, L: float, rng: RandomNumberGenerator) -> void:
	var D := 0.58
	var H := 1.98
	for s in [-1.0, 1.0]:
		for e in [0.03, D - 0.03]:
			Kit.board(b, "mahogany", Vector3(0.055, H, 0.055), Vector3(s * (L * 0.5 - 0.03), H * 0.5, e), Vector3.ZERO, 0.007)
	Kit.board(b, "mahogany", Vector3(L + 0.06, 0.035, D + 0.04), Vector3(0, H + 0.0175, D * 0.5), Vector3.ZERO, 0.01)
	Kit.board(b, "mahogany", Vector3(L, 0.03, D), Vector3(0, 0.14, D * 0.5), Vector3.ZERO, 0.006)
	b.add(Kit.bar(0.015, L - 0.06, 14), Kit.brass(), Kit.along(Vector3(-L * 0.5 + 0.03, H - 0.12, D * 0.5), Vector3(L * 0.5 - 0.03, H - 0.12, D * 0.5)))
	var n := int((L - 0.2) / 0.105)
	for k in n:
		var fam: Array = STOCK[[0, 1, 2, 7, 3, 1, 0, 5, 2, 4][k % 10]]
		coat(b, Transform3D(Basis(Vector3.UP, PI * 0.5 + rng.randf_range(-0.12, 0.12)), Vector3(-L * 0.5 + 0.13 + (L - 0.26) * float(k) / float(n - 1), H - 0.12, D * 0.5)),
			dye(_pick(rng, fam[0])).lightened(0.02), _pick(rng, fam[1]), 0.76 if rng.randf() < 0.75 else 1.08, rng)
	for k in 3:
		hat_box(b, Vector3(-L * 0.5 + 0.32 + 0.52 * float(k), H + 0.035, D * 0.5), 0.19 - 0.02 * float(k % 2), 0.2, Color(["#6a2a26", "#2c3a33", "#a8946c"][k]))
	hat_box(b, Vector3(-L * 0.5 + 0.34, H + 0.255, D * 0.5), 0.15, 0.15, Color("#2c3346"))
	hat(b, Transform3D(Basis(Vector3.UP, 0.4), Vector3(-L * 0.5 + 0.84, H + 0.24, D * 0.5)), Color("#4a4038"))
	for k in 5:
		shoe(b, Transform3D(Basis(Vector3.UP, PI * 0.5 - PI * 0.5 + 0.05 * float(k % 2)), Vector3(-L * 0.5 + 0.2 + 0.31 * float(k), 0.155, D * 0.62)), Color(["#0f0b0a", "#2c170e", "#0f0b0a", "#3d2214", "#1b0e0c"][k]))
		shoe(b, Transform3D(Basis(Vector3.UP, -0.04), Vector3(-L * 0.5 + 0.31 + 0.31 * float(k), 0.155, D * 0.62)), Color(["#0f0b0a", "#2c170e", "#0f0b0a", "#3d2214", "#1b0e0c"][k]))


static func hat_box(b: Kit.Batch, at: Vector3, r: float, h: float, col: Color) -> void:
	b.add(Kit.lathe([Vector2(r, 0.0), Vector2(r, h * 0.72), Vector2(r + 0.006, h * 0.72), Vector2(r + 0.006, h), Vector2(r - 0.004, h + 0.004), Vector2(0.001, h + 0.005)], 30), Kit.enamel(), Props.at(at), col)
	b.add(Kit.bar(r + 0.0068, 0.012, 30), Kit.enamel(), Props.at(at + Vector3(0, h * 0.8, 0)), Color("#c9b98a"), false)


static func hat(b: Kit.Batch, xf: Transform3D, col: Color) -> void:
	b.add(Kit.lathe([Vector2(0.095, 0.0), Vector2(0.16, 0.004), Vector2(0.172, 0.016), Vector2(0.168, 0.018), Vector2(0.12, 0.01), Vector2(0.092, 0.014), Vector2(0.088, 0.06), Vector2(0.082, 0.105), Vector2(0.06, 0.122), Vector2(0.02, 0.112), Vector2(0.001, 0.108)], 28, 0.86, 1.0), Kit.cloth(6), xf, col)
	b.add(Kit.lathe([Vector2(0.0935, 0.014), Vector2(0.0905, 0.044)], 28, 0.86, 1.0), Kit.cloth(0), xf, Color("#1c1a18"), false)


static func shoe(b: Kit.Batch, xf: Transform3D, col: Color) -> void:
	var m := Kit.enamel()
	b.add(Kit.tube([Vector3(0, 0.036, -0.125), Vector3(0, 0.05, -0.1), Vector3(0, 0.05, -0.04), Vector3(0, 0.044, 0.02), Vector3(0, 0.034, 0.08), Vector3(0, 0.028, 0.13), Vector3(0, 0.024, 0.155)], [Vector2(0.02, 0.024), Vector2(0.031, 0.044), Vector2(0.032, 0.046), Vector2(0.036, 0.036), Vector2(0.042, 0.026), Vector2(0.034, 0.02), Vector2(0.012, 0.01)], 14), m, xf, col)
	b.add(Kit.rbox(Vector3(0.056, 0.02, 0.065), 0.006), m, xf * Props.at(Vector3(0, 0.008, -0.095)), Color("#17100c"), false)


# ---------------------------------------------------------------- for the customers
# A leather club chair facing +z.
static func armchair(b: Kit.Batch) -> void:
	var m := Kit.leather(Color("#5c2a17"))
	b.add(Kit.puff(Vector3(0.8, 0.3, 0.78), 0.2, 32, 12), m, Props.at(Vector3(0, 0.25, 0)))
	b.add(Kit.puff(Vector3(0.52, 0.19, 0.6), 0.4, 28, 12), m, Props.at(Vector3(0, 0.41, 0.07)), Color(1.1, 1.08, 1.05))
	b.add(Kit.puff(Vector3(0.78, 0.66, 0.24), 0.36, 32, 16), m, Transform3D(Basis(Vector3.RIGHT, -0.16), Vector3(0, 0.56, -0.29)))
	for s in [-1.0, 1.0]:
		b.add(Kit.puff(Vector3(0.18, 0.36, 0.74), 0.3, 24, 12), m, Props.at(Vector3(s * 0.335, 0.4, 0.03)))
		b.add(Kit.tube([Vector3(s * 0.345, 0.575, -0.27), Vector3(s * 0.345, 0.58, 0.0), Vector3(s * 0.345, 0.57, 0.36), Vector3(s * 0.345, 0.568, 0.39)], [0.085, 0.092, 0.095, 0.075], 18), m)
		for k in 9:        # brass nails round the scroll of the arm
			var a := TAU * float(k) / 9.0
			b.add(Kit.puff(Vector3(0.011, 0.011, 0.007), 1.0, 8, 5), Kit.brass(), Props.at(Vector3(s * 0.345 + 0.066 * cos(a), 0.568 + 0.066 * sin(a), 0.391)), Color.WHITE, false)
		for e in [-1.0, 1.0]:
			b.add(Kit.lathe([Vector2(0.018, 0.0), Vector2(0.03, 0.03), Vector2(0.034, 0.08), Vector2(0.03, 0.12)], 14), Kit.wood("mahogany"), Props.at(Vector3(s * 0.32, 0, 0.02 + e * 0.29)), Color.WHITE, false)
	for r in 3:
		for k in 5 - r % 2:
			b.add(Kit.puff(Vector3(0.022, 0.022, 0.012), 1.0, 10, 6), m, Transform3D(Basis(Vector3.RIGHT, -0.16), Vector3((float(k) - float(4 - r % 2) * 0.5) * 0.12, 0.6 + 0.1 * float(r), -0.182 - 0.017 * float(r))), Color(0.7, 0.7, 0.7), false)


static func floor_lamp(b: Kit.Batch, h: float) -> void:
	b.add(Kit.lathe([Vector2(0.001, 0), Vector2(0.14, 0), Vector2(0.145, 0.012), Vector2(0.1, 0.03), Vector2(0.03, 0.045), Vector2(0.016, 0.07), Vector2(0.012, 0.3), Vector2(0.02, 0.33), Vector2(0.012, 0.36), Vector2(0.011, h - 0.12), Vector2(0.02, h - 0.1), Vector2(0.008, h)], 20), Kit.brass())
	b.add(Kit.lathe([Vector2(0.22, h - 0.12), Vector2(0.12, h + 0.16)], 32), Props.glow(Color(1.0, 0.62, 0.30), 1.15), Transform3D.IDENTITY, Color.WHITE, false)
	b.add(Kit.lathe([Vector2(0.119, h + 0.159), Vector2(0.219, h - 0.119)], 32), Props.glow(Color(1.0, 0.72, 0.42), 1.9), Transform3D.IDENTITY, Color.WHITE, false)
	for q in [[0.22, h - 0.12], [0.121, h + 0.16]]:
		b.add(Kit.bar(q[0] + 0.001, 0.008, 32), Kit.cloth(0), Props.at(Vector3(0, q[1], 0)), Color("#8a6a3a"), false)


static func coat_stand(b: Kit.Batch, rng: RandomNumberGenerator) -> void:
	var w := Kit.wood("walnut")
	b.add(Kit.lathe([Vector2(0.024, 0.06), Vector2(0.03, 0.2), Vector2(0.02, 0.4), Vector2(0.022, 1.0), Vector2(0.018, 1.7), Vector2(0.03, 1.74), Vector2(0.018, 1.8), Vector2(0.026, 1.84), Vector2(0.001, 1.88)], 16), w)
	for k in 4:
		var a := TAU * float(k) / 4.0 + 0.4
		var d := Vector3(cos(a), 0, sin(a))
		b.add(Kit.tube([Vector3(0, 0.26, 0), d * 0.12 + Vector3(0, 0.17, 0), d * 0.25 + Vector3(0, 0.03, 0), d * 0.29 + Vector3(0, 0.014, 0)], [0.015, 0.015, 0.014, 0.016], 9), w)
		b.add(Kit.tube([Vector3(0, 1.62, 0), d * 0.1 + Vector3(0, 1.6, 0), d * 0.17 + Vector3(0, 1.67, 0), d * 0.15 + Vector3(0, 1.74, 0)], [0.011, 0.011, 0.011, 0.013], 8), w)
	coat(b, Transform3D(Basis(Vector3.UP, -0.5), Vector3(0.12, 1.66, 0.13)), dye("#6b553a"), 6, 1.12, rng)
	hat(b, Transform3D(Basis.from_euler(Vector3(0.5, 0.3, 0.3)), Vector3(-0.12, 1.7, 0.1)), Color("#2f2d2b"))


# ---------------------------------------------------------------- walls and shelves
# A picture from plates.jpg (0..7) in a moulded frame, behind glass; centred on its hook.
static func framed(b: Kit.Batch, i: int, h: float, at: Vector3, gilt := false) -> void:
	var w := h * 0.75
	var m: Material = Props.metal(Color("#9a7636"), 0.42) if gilt else Kit.wood("ebony")
	var t := 0.042 if gilt else 0.028
	for s in [-1.0, 1.0]:
		b.add(Kit.rbox(Vector3(t, h + 2.0 * t, 0.03), 0.009), m, Props.at(at + Vector3(s * (w + t) * 0.5, 0, 0.018)), Color.WHITE, false)
		b.add(Kit.rbox(Vector3(w + 2.0 * t, t, 0.03), 0.009), m, Props.at(at + Vector3(0, s * (h + t) * 0.5, 0.0185)), Color.WHITE, false)
	b.add(Kit.quad(w, h, Rect2(float(i % 4) * 0.25, float(i / 4) * 0.5, 0.25, 0.5)), Kit.decor("plates.jpg", {"rough": 0.4, "spec": 0.35}), Props.at(at + Vector3(0, 0, 0.012)), Color.WHITE, false)


# A row of ledgers and pattern books standing on a shelf, one fallen against the rest.
static func books(b: Kit.Batch, L: float, at: Vector3, rng: RandomNumberGenerator) -> void:
	var x := -L * 0.5
	var m := Kit.decor("spines.jpg", {"rough": 0.6})
	while x < L * 0.5 - 0.05:
		var w := rng.randf_range(0.026, 0.056)
		var h := rng.randf_range(0.2, 0.29)
		var d := h * 0.68
		var lean := 0.0 if rng.randf() < 0.9 else 0.1
		var i := rng.randi() % 16
		var xf := Transform3D(Basis(Vector3.BACK, lean), at + Vector3(x + w * 0.5, h * 0.5, d * 0.5))
		b.add(Kit.rbox(Vector3(w, h, d), 0.004), Kit.enamel(), xf, Color(["#2c1a14", "#1f2d26", "#2a2f45", "#4a1a18"][i % 4]), false)
		b.add(Kit.rbox(Vector3(w - 0.006, h + 0.0008, d - 0.006), 0.001), Kit.paper(), xf * Props.at(Vector3(0, 0, -0.004)), Color.WHITE, false)
		b.add(Kit.quad(w - 0.002, h - 0.002, Rect2(float(i) / 16.0, 0, 1.0 / 16.0, 1)), m, xf * Props.at(Vector3(0, 0, d * 0.5 + 0.0006)), Color.WHITE, false)
		x += w + 0.001 + (0.03 if lean > 0.0 else 0.0)


static func shelf(b: Kit.Batch, L: float, y: float, d := 0.24) -> void:
	Kit.board(b, "mahogany", Vector3(L, 0.026, d), Vector3(0, y, d * 0.5), Vector3.ZERO, 0.007)
	for s in [-1.0, 1.0]:
		b.add(Kit.tube([Vector3(s * (L * 0.5 - 0.12), y - 0.2, 0.006), Vector3(s * (L * 0.5 - 0.12), y - 0.11, 0.05), Vector3(s * (L * 0.5 - 0.12), y - 0.014, d - 0.04)], [0.008, 0.008, 0.008], 8), Kit.iron(), Transform3D.IDENTITY, Color.WHITE, false)


# A wall lamp: a brass arm and a pleated shade; the light itself is placed by studio.gd.
static func sconce(b: Kit.Batch, at: Vector3) -> void:
	b.add(Kit.lathe([Vector2(0.001, 0), Vector2(0.045, 0), Vector2(0.04, 0.012), Vector2(0.015, 0.02), Vector2(0.001, 0.022)], 18), Kit.brass(), Transform3D(Basis(Vector3.RIGHT, PI * 0.5), at), Color.WHITE, false)
	b.add(Kit.tube([at, at + Vector3(0, -0.05, 0.06), at + Vector3(0, -0.03, 0.13), at + Vector3(0, 0.03, 0.14)], [0.006, 0.006, 0.006, 0.006], 8), Kit.brass(), Transform3D.IDENTITY, Color.WHITE, false)
	b.add(Kit.lathe([Vector2(0.085, 0.02), Vector2(0.05, 0.14)], 24), Props.glow(Color(1.0, 0.64, 0.32), 1.5), Props.at(at + Vector3(0, 0, 0.14)), Color.WHITE, false)


# The mantel's things: a clock that runs (its hands and pendulum come back as nodes for the house's Life), candlesticks, cards.
static func mantel(b: Kit.Batch, y: float, z: float, rng: RandomNumberGenerator) -> Dictionary:
	var w := Kit.wood("mahogany", Vector3.UP)
	var brass := Kit.brass()
	b.add(Kit.rbox(Vector3(0.32, 0.035, 0.16), 0.008), w, Props.at(Vector3(0, y + 0.0175, z)))
	b.add(Kit.rbox(Vector3(0.27, 0.27, 0.12), 0.012), w, Props.at(Vector3(0, y + 0.165, z)))
	b.add(Kit.rbox(Vector3(0.31, 0.03, 0.15), 0.01), w, Props.at(Vector3(0, y + 0.312, z)))
	b.add(Kit.puff(Vector3(0.24, 0.12, 0.11), 0.7, 24, 10), w, Props.at(Vector3(0, y + 0.325, z)))
	b.add(Kit.bar(0.098, 0.01, 30), brass, Transform3D(Basis(Vector3.RIGHT, PI * 0.5), Vector3(0, y + 0.195, z + 0.061)), Color.WHITE, false)
	b.add(_disc(0.088), Kit.decor("clock.jpg", {"rough": 0.2, "spec": 0.5}), Props.at(Vector3(0, y + 0.195, z + 0.0665)), Color.WHITE, false)
	b.add(Kit.rbox(Vector3(0.09, 0.05, 0.004), 0.001), Kit.enamel(), Props.at(Vector3(0, y + 0.066, z + 0.0605)), Color("#0d0a08"), false)
	for s in [-1.0, 1.0]:
		b.add(Kit.lathe([Vector2(0.001, 0), Vector2(0.05, 0), Vector2(0.05, 0.01), Vector2(0.016, 0.026), Vector2(0.01, 0.05), Vector2(0.019, 0.08), Vector2(0.009, 0.11), Vector2(0.012, 0.19), Vector2(0.026, 0.205), Vector2(0.015, 0.22)], 18), brass, Props.at(Vector3(s * 0.56, y, z)))
		b.add(Kit.bar(0.01, 0.11 + 0.03 * s, 12), Kit.enamel(), Props.at(Vector3(s * 0.56, y + 0.27 + 0.015 * s, z)), Color("#e8dfc6"), false)
		b.add(Kit.puff(Vector3(0.012, 0.032, 0.012), 1.0, 10, 8), Props.glow(Color(1.0, 0.6, 0.22), 9.0), Props.at(Vector3(s * 0.56, y + 0.35 + 0.03 * s, z)), Color.WHITE, false)
	for k in 3:
		b.add(Kit.rbox(Vector3(0.12, 0.085, 0.0015), 0.0004), Kit.paper(), Transform3D(Basis.from_euler(Vector3(-0.2, 0.25 * float(k - 1), 0)), Vector3(0.24 + 0.07 * float(k), y + 0.043, z + 0.035 * float(k % 2))), Color.WHITE, false)
	jar(b, Vector3(-0.32, y, z), Color("#c79a48"), rng, 0.6)
	var hub := Vector3(0, y + 0.195, z + 0.069)
	var out := {}
	for q in [["hour", 0.046, 0.0055], ["minute", 0.07, 0.0035]]:
		var n := Node3D.new()
		n.position = hub + Vector3(0, 0, 0.0015 if q[0] == "minute" else 0.0)
		n.add_child(Props.mi(Props.box(Vector3(q[2], q[1], 0.001)), Props.metal(Color("#141010"), 0.4, 0.3), Props.at(Vector3(0, float(q[1]) * 0.42, 0)), false))
		out[q[0]] = n
	var pn := Node3D.new()
	pn.position = Vector3(0, y + 0.15, z + 0.0635)
	pn.add_child(Props.mi(Props.cyl(0.013, 0.013, 0.002, 18), brass, Transform3D(Basis(Vector3.RIGHT, PI * 0.5), Vector3(0, -0.084, 0)), false))
	out["pendulum"] = pn
	return out


static func _disc(r: float) -> Array:
	var v := PackedVector3Array([Vector3.ZERO])
	var n := PackedVector3Array([Vector3.BACK])
	var uv := PackedVector2Array([Vector2(0.5, 0.5)])
	var ix := PackedInt32Array()
	for i in 33:
		var a := TAU * float(i) / 32.0
		v.append(Vector3(cos(a), sin(a), 0) * r)
		n.append(Vector3.BACK)
		uv.append(Vector2(0.5 + 0.49 * cos(a), 0.5 - 0.49 * sin(a)))
		if i < 32:
			ix.append_array([0, i + 1, i + 2])
	return [v, n, Kit.wind(v, n, ix), uv]


# Tall rolls of cloth standing in a coopered bin.
static func basket(b: Kit.Batch, rng: RandomNumberGenerator) -> void:
	b.add(Kit.lathe([Vector2(0.001, 0.01), Vector2(0.165, 0.01), Vector2(0.188, 0.1), Vector2(0.196, 0.24), Vector2(0.19, 0.38), Vector2(0.178, 0.46), Vector2(0.165, 0.46), Vector2(0.172, 0.38), Vector2(0.15, 0.03)], 28), Kit.wood("mahogany"))
	for q in [[0.187, 0.085], [0.193, 0.37]]:
		b.add(Kit.lathe([Vector2(q[0] + 0.002, float(q[1]) - 0.014), Vector2(q[0] + 0.005, q[1]), Vector2(q[0] + 0.001, float(q[1]) + 0.014)], 28), Kit.brass(), Transform3D.IDENTITY, Color.WHITE, false)
	for k in 7:
		var a := TAU * float(k) / 7.0
		var fam: Array = STOCK[(k * 3 + 1) % 10]
		var L := rng.randf_range(0.9, 1.25)
		var foot := Vector3(0.07 * cos(a), 0.03, 0.07 * sin(a))
		var tip := foot + Vector3(0.17 * cos(a), L, 0.17 * sin(a))
		b.add(Kit.bar(0.036, L, 14), Kit.cloth(fam[1][0]), Kit.along(foot, tip), dye(fam[0][k % 4]))
		b.add(Kit.bar(0.014, L + 0.02, 10), Kit.paper(), Kit.along(foot, tip), Color("#b99a6c"), false)


# Offcuts and threads on the floor round the bench.
static func scraps(b: Kit.Batch, area: Vector2, n: int, rng: RandomNumberGenerator) -> void:
	for k in n:
		var fam: Array = STOCK[[0, 0, 2, 4][k % 4]]
		var p := Vector3(rng.randf_range(-area.x, area.x), 0.0025, rng.randf_range(-area.y, area.y))
		var s := rng.randf_range(0.02, 0.07)
		b.add(Kit.rbox(Vector3(s * rng.randf_range(0.8, 3.0), 0.0025, s), 0.001), Kit.cloth(4), Transform3D(Basis.from_euler(Vector3(rng.randf_range(-0.06, 0.06), rng.randf() * TAU, 0)), p), dye(fam[0][k % 4]), false)
