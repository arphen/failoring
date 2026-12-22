#!/usr/bin/env python3
"""Draws the printed matter of the tailor's atelier (godot/assets/room/): the Persian rug, the brown-paper patterns that hang
from the rail, the framed drafting plates, book spines, drawer labels, the clock face and the gilt shop sign.
Everything is drawn here from scratch (no third-party art); needs numpy, opencv-python and cairocffi.
Usage: tools/make_room_textures.py [out_dir]"""
import math, os, random, sys
import cairocffi as cairo
import cv2
import numpy as np

OUT = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), "..", "godot", "assets", "room")
random.seed(7)
np.random.seed(7)


def hexc(h, a=1.0):
    h = h.lstrip("#")
    return tuple(int(h[i:i + 2], 16) / 255 for i in (0, 2, 4)) + (a,)


def surface(w, h, bg=None):
    s = cairo.ImageSurface(cairo.FORMAT_ARGB32, w, h)
    c = cairo.Context(s)
    if bg:
        c.set_source_rgba(*hexc(bg))
        c.paint()
    return s, c


def to_np(s):
    a = np.frombuffer(s.get_data(), np.uint8).reshape(s.get_height(), s.get_width(), 4).copy()
    al = a[..., 3:4].astype(np.float32) / 255
    a[..., :3] = np.clip(a[..., :3] / np.maximum(al, 1e-3), 0, 255)
    return a                                                   # BGRA, straight alpha


def noise(w, h, cell, amp):
    n = np.random.rand(max(2, h // cell + 2), max(2, w // cell + 2)).astype(np.float32) - 0.5
    return cv2.resize(n, (w, h), interpolation=cv2.INTER_CUBIC) * 2 * amp


def petal(c, x, y, ang, ln, wd, col, edge=None):
    c.save(); c.translate(x, y); c.rotate(ang)
    c.move_to(0, 0); c.curve_to(ln * .3, -wd, ln * .8, -wd * .7, ln, 0); c.curve_to(ln * .8, wd * .7, ln * .3, wd, 0, 0)
    c.set_source_rgba(*hexc(col)); c.fill_preserve()
    if edge:
        c.set_source_rgba(*hexc(edge)); c.set_line_width(2.2); c.stroke()
    else:
        c.new_path()
    c.restore()


def rosette(c, x, y, r, cols, n=8, rot=0.0):
    for k, (rr, col) in enumerate(zip((1.0, .72, .44), cols)):
        for i in range(n):
            petal(c, x, y, rot + (i + .5 * (k % 2)) * 2 * math.pi / n, r * rr, r * rr * .34, col, "#1c1512" if k == 0 else None)
    c.arc(x, y, r * .16, 0, 7); c.set_source_rgba(*hexc(cols[0])); c.fill()


def palmette(c, x, y, ang, s, cols):
    c.save(); c.translate(x, y); c.rotate(ang)
    for i, a in enumerate((-1.25, -.85, -.45, 0, .45, .85, 1.25)):
        petal(c, 0, 0, a - math.pi / 2, s * (1.0 - .32 * abs(a) / 1.25), s * .17, cols[i % 2], "#1c1512")
    petal(c, 0, 0, -math.pi / 2, s * .55, s * .13, cols[2])
    c.arc(0, 0, s * .15, 0, 7); c.set_source_rgba(*hexc(cols[3])); c.fill()
    c.restore()


def vine(c, pts, col, wd, leaves, leaf=15, step=30):
    c.set_line_width(wd); c.set_source_rgba(*hexc(col)); c.move_to(*pts[0])
    for p in pts[1:]:
        c.line_to(*p)
    c.stroke()
    acc = 0; side = 1
    for a, b in zip(pts, pts[1:]):
        acc += math.dist(a, b)
        if acc > step:
            acc = 0; side = -side
            an = math.atan2(b[1] - a[1], b[0] - a[0]) + side * .95
            petal(c, b[0], b[1], an, leaf, leaf * .33, leaves[side > 0])


def rug():
    """One quarter is drawn and mirrored twice, as a loom's cartoon is."""
    W, H = 1024, 740
    MAD, NAVY, IVO, GOLD, TEAL, ROSE, INK = "#6d1c1a", "#18213a", "#cdb98c", "#a87a35", "#2f5552", "#a4594a", "#1c1512"
    s, c = surface(W, H, MAD)
    B = 168                                                      # border width; the centre of the rug is at (W, H)
    # field: scrolling vines with palmettes and rosettes, on madder
    for k in range(15):
        cx, cy = random.uniform(B + 30, W + 40), random.uniform(B + 30, H + 40)
        d = random.choice((-1, 1)); r0 = random.uniform(60, 125)
        pts = [(cx + r0 * (1 - t / 46) * math.cos(d * t * .19 + k), cy + r0 * (1 - t / 46) * math.sin(d * t * .19 + k)) for t in range(42)]
        vine(c, pts, "#b89a63", 2.6, (TEAL, GOLD), 15, 24)
    grid = [(x, y) for i, y in enumerate(range(B + 44, H + 60, 88)) for x in range(B + 50 + (i % 2) * 58, W + 60, 116)]
    for i, (x, y) in enumerate(grid):
        if i % 3 == 0:
            palmette(c, x, y, random.choice((0, math.pi, math.pi / 2)), 40, (IVO, ROSE, NAVY, GOLD))
        else:
            rosette(c, x, y, 25, ((IVO, ROSE, NAVY), (GOLD, NAVY, IVO), (ROSE, IVO, TEAL))[i % 3], 8, i)
    # corner spandrel (navy, lobed) and the centre medallion (three lobed rings)
    def lobed(cx, cy, rx, ry, n, amp, col, edge, lw=6):
        c.new_path()
        for i in range(241):
            a = 2 * math.pi * i / 240
            m = 1 + amp * abs(math.sin(n * a / 2)) - amp * .5
            c.line_to(cx + rx * m * math.cos(a), cy + ry * m * math.sin(a))
        c.close_path(); c.set_source_rgba(*hexc(col)); c.fill_preserve()
        c.set_source_rgba(*hexc(edge)); c.set_line_width(lw); c.stroke()
    lobed(B, B, 300, 225, 16, .16, NAVY, GOLD)
    c.save(); c.rectangle(B, B, W, H); c.clip()
    for i in range(7):
        a = math.pi / 2 * (i + .5) / 7
        for r in (.42, .74):
            x, y = B + 300 * r * math.cos(a), B + 225 * r * math.sin(a)
            (rosette(c, x, y, 21, (IVO, MAD, GOLD), 8, i) if (i + (r > .5)) % 2 else palmette(c, x, y, a + math.pi / 2, 32, (ROSE, IVO, TEAL, GOLD)))
    c.restore()
    for rx, ry, n, col, edge in ((400, 312, 24, NAVY, IVO), (318, 246, 20, TEAL, GOLD), (232, 178, 16, MAD, IVO), (120, 92, 12, NAVY, GOLD)):
        lobed(W, H, rx, ry, n, .13, col, edge, 5)
    for r, rr, n, cols in ((.9, 24, 26, (IVO, ROSE, GOLD)), (.69, 19, 22, (GOLD, IVO, MAD)), (.44, 22, 14, (IVO, NAVY, ROSE)), (.17, 18, 8, (GOLD, IVO, MAD))):
        for i in range(n):
            a = 2 * math.pi * (i + .5) / n
            x, y = W + 400 * r * math.cos(a), H + 312 * r * math.sin(a)
            (palmette(c, x, y, a + math.pi / 2, rr * 1.35, cols + (GOLD,)) if i % 2 else rosette(c, x, y, rr, cols, 8, a))
    # borders: ivory edge, guard stripes with small flowers, the wide navy main border with palmettes on a running vine
    def band(a, b, col):
        c.set_source_rgba(*hexc(col)); c.rectangle(a, a, W, b - a); c.rectangle(a, a, b - a, H); c.fill()
    band(0, B, NAVY); band(0, 9, INK); band(9, 34, MAD); band(34, 39, IVO); band(129, 134, IVO); band(134, 160, "#8a3a2c"); band(160, B, INK)
    for a0, st, r in ((21.5, 26, 9), (147, 28, 9)):
        for i in range(1 + int(W / st)):
            for x, y in (((i + .5) * st, a0), (a0, (i + .5) * st)):
                if max(x, y) > a0:
                    rosette(c, x, y, r, (IVO, GOLD, NAVY), 6, i)
    m = 84
    for horiz in (True, False):
        L = W if horiz else H
        pts = [(t, m + 26 * math.sin((t - m) * 2 * math.pi / 188)) for t in range(m, L + 40, 5)]
        if not horiz:
            pts = [(y, x) for x, y in pts]
        vine(c, pts, "#b89a63", 3.2, (TEAL, ROSE), 19, 22)
        for i in range(1, 12):
            t = m + i * 94
            p = (t, m) if horiz else (m, t)
            if i % 2:
                palmette(c, *p, (0 if horiz else -math.pi / 2), 42, (IVO, ROSE, MAD, GOLD))
            else:
                rosette(c, *p, 29, (ROSE, IVO, NAVY), 8, i)
    rosette(c, m, m, 40, (IVO, MAD, GOLD), 10)
    q = to_np(s)[..., :3]
    top = np.hstack([q, q[:, ::-1]])
    im = np.vstack([top, top[::-1]]).astype(np.float32)
    h, w = im.shape[:2]
    # knots, abrash (bands of slightly different dye across the weft), wear, a century of light
    ab = cv2.resize((np.random.rand(40, 1).astype(np.float32) - .5) * .22, (w, h), interpolation=cv2.INTER_CUBIC)
    wear = np.clip(noise(w, h, 220, .5) + noise(w, h, 60, .25), 0, 1)[..., None]
    kn = cv2.resize(np.random.rand(h // 3, w // 3).astype(np.float32) - .5, (w, h), interpolation=cv2.INTER_NEAREST) * .24
    im *= (1 + ab + kn + noise(w, h, 90, .05))[..., None]
    grey = im.mean(axis=2, keepdims=True)
    im = im * .86 + grey * .14
    im = im * (1 - .28 * wear) + np.array([96, 122, 142], np.float32) * .28 * wear
    cv2.imwrite(f"{OUT}/rug.jpg", np.clip(im, 0, 255).astype(np.uint8), [1, 84])


def damask():
    """One drop of the wallpaper as a grey mask (tiles both ways): an ogee trellis of leaves round a palmette, half-dropped."""
    W, H = 512, 704
    s, c = surface(W, H, "#000000")
    def motif(cx, cy):
        k = "#ffffff"; g = "#7a7a7a"
        for sx in (-1, 1):                                       # the ogee: two leafy stems that part and meet
            pts = [(cx + sx * 118 * math.sin(math.pi * t / 40) ** .8, cy - 176 + 352 * t / 40) for t in range(41)]
            vine(c, pts, "#d0d0d0", 6, (k, "#b0b0b0"), 40, 26)
            for q, a in ((.2, -.4), (.36, .1), (.64, -.1 + math.pi * 0), (.8, .5)):
                x = cx + sx * 118 * math.sin(math.pi * q) ** .8; y = cy - 176 + 352 * q
                petal(c, x, y, (a if sx > 0 else math.pi - a), 44, 13, k)
            petal(c, cx, cy + 84, math.pi / 2 - sx * 1.05, 70, 17, "#c0c0c0"); petal(c, cx, cy + 84, math.pi / 2 - sx * 1.75, 58, 14, k)
        for a, l, w in ((0, 104, 22), (.42, 92, 18), (-.42, 92, 18), (.84, 74, 15), (-.84, 74, 15), (1.24, 54, 12), (-1.24, 54, 12)):
            petal(c, cx, cy + 38, a - math.pi / 2, l, w, k); petal(c, cx, cy + 30, a - math.pi / 2, l * .62, w * .42, "#303030")
        rosette(c, cx, cy + 44, 24, (k, "#202020", k), 8)
        rosette(c, cx, cy - 128, 19, ("#c8c8c8", "#202020", k), 6); rosette(c, cx, cy + 176, 15, (k, g, k), 6)
    for cx, cy in ((W / 4, H / 4), (3 * W / 4, 3 * H / 4)):
        for ox in (-W, 0, W):
            for oy in (-H, 0, H):
                motif(cx + ox, cy + oy)
    cv2.imwrite(f"{OUT}/damask.png", cv2.GaussianBlur(to_np(s)[..., 0], (0, 0), .8))


def text(c, x, y, s, size, col, font="Liberation Serif", bold=False, ital=False, center=False, rot=0.0):
    c.save(); c.translate(x, y); c.rotate(rot)
    c.select_font_face(font, cairo.FONT_SLANT_ITALIC if ital else cairo.FONT_SLANT_NORMAL, cairo.FONT_WEIGHT_BOLD if bold else cairo.FONT_WEIGHT_NORMAL)
    c.set_font_size(size)
    if center:
        e = c.text_extents(s); c.translate(-e[2] / 2 - e[0], 0)
    c.set_source_rgba(*hexc(col)); c.move_to(0, 0); c.show_text(s); c.new_path(); c.restore()


# pattern pieces: outlines in a 0..1 box, y down, the hanging hole near the top. "c" entries are cubic curves.
PIECES = {
    "BACK": [(.16, .06), ("c", .3, .0, .42, .03, .5, .06), (.86, .12), ("c", .78, .22, .77, .28, .84, .36), ("c", .76, .55, .8, .7, .88, .96), (.12, .96), ("c", .2, .6, .13, .4, .16, .06)],
    "FOREPART": [(.3, .05), (.62, .07), ("c", .6, .2, .66, .28, .84, .33), ("c", .77, .55, .8, .7, .9, .92), ("c", .6, .99, .3, .99, .1, .9), ("c", .12, .6, .1, .5, .1, .42), ("c", .2, .3, .3, .2, .3, .05)],
    "TOP SLEEVE": [(.18, .24), ("c", .25, .08, .5, .0, .66, .07), ("c", .82, .14, .86, .2, .9, .27), ("c", .8, .5, .86, .7, .74, .96), (.3, .94), ("c", .28, .7, .14, .5, .18, .24)],
    "UNDER SLEEVE": [(.2, .1), ("c", .35, .3, .6, .3, .82, .14), ("c", .76, .5, .8, .7, .7, .95), (.32, .93), ("c", .3, .7, .16, .4, .2, .1)],
    "TROUSER F": [(.3, .04), (.72, .05), ("c", .74, .2, .75, .3, .9, .36), ("c", .74, .5, .7, .8, .68, .97), (.32, .97), ("c", .26, .7, .2, .4, .3, .04)],
    "TROUSER B": [(.2, .08), (.6, .02), ("c", .66, .2, .72, .3, .95, .38), ("c", .78, .5, .72, .8, .72, .97), (.28, .97), ("c", .2, .7, .1, .4, .2, .08)],
    "COLLAR": [(.1, .3), ("c", .35, .12, .65, .12, .9, .3), (.96, .62), ("c", .7, .44, .3, .44, .04, .62), (.1, .3)],
    "WAISTCOAT": [(.42, .04), (.66, .08), ("c", .6, .22, .68, .34, .86, .4), (.84, .82), (.5, .96), (.2, .8), (.18, .5), ("c", .3, .35, .4, .2, .42, .04)],
}


def outline(c, pts, w, h, k=1.0):
    X = lambda x: w * (.5 + (x - .5) * k)
    Y = lambda y: h * (.5 + (y - .5) * k)
    c.new_path(); c.move_to(X(pts[0][0]), Y(pts[0][1]))
    for p in pts[1:]:
        if p[0] == "c":
            c.curve_to(X(p[1]), Y(p[2]), X(p[3]), Y(p[4]), X(p[5]), Y(p[6]))
        else:
            c.line_to(X(p[0]), Y(p[1]))
    c.close_path()


def patterns():
    """8 cut-out card patterns in a 4 x 2 atlas with alpha."""
    cw, ch = 384, 720
    s, c = surface(cw * 4, ch * 2)
    cards = ["#a5814f", "#b08f5e", "#977244", "#b79a6b", "#a07b4a", "#ae8a56", "#94703f", "#bda276"]
    names = ["Mr. Aldous", "Mme. Verne", "Hr. Lindqvist", "Miss Okoro", "Mr. Tanaka", "Frau Brandt", "Sig. Moretti", "Ms. Ferreira"]
    for i, (nm, pts) in enumerate(PIECES.items()):
        c.save(); c.translate((i % 4) * cw, (i // 4) * ch); c.rectangle(0, 0, cw, ch); c.clip()
        outline(c, pts, cw, ch, .96); c.set_source_rgba(*hexc(cards[i])); c.fill_preserve()
        c.set_source_rgba(*hexc("#6f5229")); c.set_line_width(5); c.stroke()
        c.save(); outline(c, pts, cw, ch, .96); c.clip()
        outline(c, pts, cw, ch, .87); c.set_dash([14, 9]); c.set_line_width(2.4); c.set_source_rgba(*hexc("#33261a", .75)); c.stroke(); c.set_dash([])
        c.move_to(cw * .5, ch * .3); c.line_to(cw * .5, ch * .82); c.stroke()                     # the grain line with its arrows
        for y, d in ((.3, 1), (.82, -1)):
            c.move_to(cw * .5 - 9, ch * y + 16 * d); c.line_to(cw * .5, ch * y); c.line_to(cw * .5 + 9, ch * y + 16 * d); c.stroke()
        ty = ch * (.36 if nm == "COLLAR" else .5)
        text(c, cw * .5, ty, nm, 25, "#2b2016", bold=True, center=True)
        text(c, cw * .5, ty + 34, names[i], 30, "#2a2f45", ital=True, center=True)
        text(c, cw * .5, ty + 64, f"{random.randint(34, 46)} - {random.randint(28, 40)}   No. {random.randint(108, 979)}", 21, "#2a2f45", ital=True, center=True)
        for _ in range(26):                                                                        # creases and stains
            c.set_source_rgba(.2, .13, .05, random.uniform(.03, .09)); c.set_line_width(random.uniform(1, 9))
            x = random.uniform(0, cw); y = random.uniform(0, ch); c.move_to(x, y); c.line_to(x + random.uniform(-160, 160), y + random.uniform(-160, 160)); c.stroke()
        c.restore()
        # the hole
        c.set_operator(cairo.OPERATOR_CLEAR); c.arc(cw * .5, ch * (.27 if nm == "COLLAR" else .2 if "UNDER" in nm else .11), 9, 0, 7); c.fill(); c.set_operator(cairo.OPERATOR_OVER)
        c.restore()
    a = to_np(s)
    n = (1 + noise(a.shape[1], a.shape[0], 40, .06) + noise(a.shape[1], a.shape[0], 3, .035))[..., None]
    rgb = np.clip(a[..., :3] * n, 0, 255)
    solid = a[..., 3] > 127                                      # grow the card's colour outwards: no dark fringe in the mipmaps
    far = cv2.blur(np.where(solid[..., None], rgb, 0).astype(np.float32), (31, 31)) / np.maximum(cv2.blur(solid.astype(np.float32), (31, 31)), 1e-3)[..., None]
    a[..., :3] = np.where(solid[..., None], rgb, np.clip(far, 0, 255))
    cv2.imwrite(f"{OUT}/patterns.png", cv2.resize(a, None, fx=.75, fy=.75, interpolation=cv2.INTER_AREA))


def figure(c, x, y, s, style, ink="#2b2420", wash="#6d7a86"):
    """A fashion-plate figure of 8.5 heads built from a few curves (invented costume)."""
    H = s / 8.5
    P = lambda a, b: (x + a * H, y + b * H)
    c.set_line_width(max(1.6, s / 260)); c.set_line_join(cairo.LINE_JOIN_ROUND)
    def shape(pts, fill, op=1.0):
        c.new_path(); c.move_to(*P(*pts[0]))
        for p in pts[1:]:
            c.curve_to(*P(p[0], p[1]), *P(p[2], p[3]), *P(p[4], p[5])) if len(p) == 6 else c.line_to(*P(*p))
        c.close_path(); c.set_source_rgba(*hexc(fill, op)); c.fill_preserve(); c.set_source_rgba(*hexc(ink)); c.stroke()
    if style == "gown":
        shape([(-.5, 3.2), (-1.0, 5.5, -1.9, 7.2, -2.2, 8.4), (-.8, 8.75, .8, 8.75, 2.2, 8.4), (1.9, 7.2, 1.0, 5.5, .5, 3.2)], wash, .85)
        for k in range(-4, 5):
            c.move_to(*P(k * .1, 3.4)); c.curve_to(*P(k * .2, 5), *P(k * .4, 7), *P(k * .47, 8.5)); c.set_source_rgba(*hexc(ink, .4)); c.stroke()
        shape([(-.62, 1.75), (-.7, 2.3, -.45, 2.8, -.5, 3.25), (.5, 3.25), (.45, 2.8, .7, 2.3, .62, 1.75), (.3, 2.0, -.3, 2.0, -.62, 1.75)], wash)
    else:
        shape([(-.55, 4.1), (-.6, 6, -.5, 7.5, -.52, 8.2), (-.12, 8.2), (-.1, 6.5, -.04, 5.3, 0, 4.7), (.04, 5.3, .1, 6.5, .14, 8.2), (.54, 8.2), (.5, 7.5, .6, 6, .55, 4.1)], "#8a857c" if style == "suit" else wash)
        L = 4.35 if style == "suit" else 6.2
        shape([(-.3, 1.42), (-1.05, 1.65), (-.95, 2.4, -.66, 2.9, -.72, L), (-.3, L + .1, .3, L + .1, .72, L), (.66, 2.9, .95, 2.4, 1.05, 1.65), (.3, 1.42)], wash)
        shape([(-.26, 1.4), (-.52, 1.95), (-.05, 3.05), (0, 1.75)], "#d9cfba"); shape([(.26, 1.4), (.52, 1.95), (.05, 3.05), (0, 1.75)], "#d9cfba")
        for k in (3.2, 3.6):
            c.arc(*P(.08, k), H * .05, 0, 7); c.set_source_rgba(*hexc(ink)); c.fill()
        shape([(-.7, 8.2), (-.5, 8.05, -.2, 8.1, -.12, 8.45), (-.9, 8.45)], ink); shape([(.7, 8.2), (.5, 8.05, .2, 8.1, .12, 8.45), (.9, 8.45)], ink)
    for sx in (-1, 1):
        shape([(sx * .98, 1.62), (sx * 1.25, 2.4, sx * 1.2, 3.1, sx * 1.12, 4.1), (sx * .86, 4.1), (sx * .9, 3.2, sx * .86, 2.6, sx * .78, 2.1)], wash if style != "gown" else "#d8b99c")
        c.save(); c.translate(*P(sx * 1.0, 4.3)); c.scale(.13 * H, .24 * H); c.arc(0, 0, 1, 0, 7); c.restore(); c.set_source_rgba(*hexc("#d8b99c")); c.fill()
    shape([(-.14, .95), (-.16, 1.5), (.16, 1.5), (.14, .95)], "#d8b99c")
    c.save(); c.translate(*P(0, .55)); c.scale(.33 * H, .46 * H); c.arc(0, 0, 1, 0, 7); c.restore(); c.set_source_rgba(*hexc("#d8b99c")); c.fill_preserve(); c.set_source_rgba(*hexc(ink)); c.stroke()
    shape([(-.36, .5), (-.4, -.05, .4, -.05, .36, .5), (.2, .18, -.2, .18, -.36, .5)], ink)


def plates():
    """Eight framed pictures, 4 x 2: two drafts, three fashion plates, a certificate, a measuring chart, a swatch card."""
    cw, ch = 420, 560
    s, c = surface(cw * 4, ch * 2, "#d9cba8")
    INK = "#2b2420"
    def cell(i):
        c.restore(); c.save(); c.translate((i % 4) * cw, (i // 4) * ch); c.rectangle(0, 0, cw, ch); c.clip()
        c.set_source_rgba(*hexc(("#e0d5b8", "#d6c9a4", "#dfd2b2")[i % 3])); c.paint()
        c.set_source_rgba(*hexc("#5b4a35", .6)); c.set_line_width(2); c.rectangle(22, 22, cw - 44, ch - 44); c.stroke()
    c.save()
    for i, (key, title) in ((0, ("FOREPART", "PLATE IV.   The Lounge Coat")), (5, ("TROUSER B", "PLATE IX.   Trousers, Hind Part"))):
        cell(i)
        c.translate(62, 60); w, h = cw - 124, ch - 170
        c.set_source_rgba(*hexc("#3b4a63", .28)); c.set_line_width(1)
        for k in range(9):
            c.move_to(0, h * k / 8); c.line_to(w, h * k / 8); c.move_to(w * k / 8, 0); c.line_to(w * k / 8, h); c.stroke()
        outline(c, PIECES[key], w, h); c.set_source_rgba(*hexc("#8d6b3d", .25)); c.fill_preserve(); c.set_source_rgba(*hexc(INK)); c.set_line_width(2.8); c.stroke()
        for k, L in enumerate("ABCDEFGHK"):
            p = PIECES[key][k % len(PIECES[key])]; px, py = p[-2] * w, p[-1] * h
            c.set_source_rgba(*hexc("#8a1f1a")); c.set_line_width(1.2); c.move_to(px, py); c.line_to(w * (k % 3) / 2, h * ((k * 3) % 8) / 8); c.stroke()
            text(c, px + 6, py - 5, L, 17, "#8a1f1a", ital=True)
        c.translate(-62, -60); text(c, cw / 2, ch - 62, title, 20, INK, ital=True, center=True)
    for i, (st, wash, t) in ((1, ("suit", "#55636f", "Costume de Ville")), (3, ("gown", "#7d2f36", "Robe du Soir")), (6, ("coat", "#7a6a4c", "The Ulster, Winter"))):
        cell(i)
        c.set_source_rgba(*hexc("#b8a987", .5)); c.save(); c.translate(cw / 2, ch - 92); c.scale(150, 16); c.arc(0, 0, 1, 0, 7); c.restore(); c.fill()
        figure(c, cw / 2, 52, ch - 160, st, INK, wash); text(c, cw / 2, ch - 46, t, 21, INK, ital=True, center=True)
    cell(2)
    text(c, cw / 2, 92, "Guild of Master Cutters", 27, INK, bold=True, center=True); text(c, cw / 2, 134, "be it known that the house of", 18, INK, ital=True, center=True)
    text(c, cw / 2, 190, "FAILORING", 44, "#7a1c1a", bold=True, center=True)
    for k, t in enumerate(("has shown before the assembled masters", "a coat of its own cut and making,", "set in every seam by hand,", "and is admitted to the trade.")):
        text(c, cw / 2, 236 + 28 * k, t, 18, INK, ital=True, center=True)
    c.set_source_rgba(*hexc("#8a1f1a")); [petal(c, cw / 2, 418, a * math.pi / 8, 44, 11, "#8a1f1a") for a in range(16)]; c.arc(cw / 2, 418, 26, 0, 7); c.set_source_rgba(*hexc("#a8322a")); c.fill()
    for x in (96, cw - 176):
        c.move_to(x, 498); c.curve_to(x + 25, 470, x + 40, 520, x + 80, 492); c.set_source_rgba(*hexc("#2a2f45")); c.set_line_width(2); c.stroke()
    cell(4)
    text(c, cw / 2, 62, "THE MEASURES", 22, INK, bold=True, center=True); figure(c, cw / 2, 82, ch - 150, "suit", INK, "#b7a988")
    H = (ch - 150) / 8.5
    for yy, t in ((1.65, "Shoulder"), (2.3, "Chest"), (3.0, "Waist"), (4.2, "Seat"), (6.2, "Knee")):
        c.set_source_rgba(*hexc("#8a1f1a")); c.set_line_width(1.6); c.move_to(cw / 2 - 1.5 * H, 82 + yy * H); c.line_to(cw / 2 + 1.9 * H, 82 + yy * H); c.stroke(); text(c, cw / 2 + 2.0 * H, 87 + yy * H, t, 15, "#8a1f1a", ital=True)
    cell(7)
    text(c, cw / 2, 62, "Autumn Cloths", 25, INK, ital=True, center=True)
    for k in range(20):
        x, y = 50 + (k % 4) * 82, 86 + (k // 4) * 84; col = random.choice(("#2b3142", "#4a4741", "#6b5a42", "#3a4638", "#5b2a2c", "#79746a", "#222326", "#50617a"))
        c.set_source_rgba(*hexc(col)); c.rectangle(x, y, 72, 72); c.fill(); c.save(); c.rectangle(x, y, 72, 72); c.clip(); c.set_source_rgba(1, 1, 1, .22); c.set_line_width(1.2)
        for j in range(0, 150, 9):
            if k % 3 == 0: c.move_to(x + j, y); c.line_to(x + j, y + 72)
            elif k % 3 == 1: c.move_to(x + j, y); c.line_to(x + j - 72, y + 72)
            else: c.move_to(x + j * 2, y); c.line_to(x + j * 2, y + 72); c.move_to(x, y + j * 2); c.line_to(x + 72, y + j * 2)
        c.stroke(); c.restore()
    c.restore()
    a = to_np(s)[..., :3].astype(np.float32)
    h, w = a.shape[:2]
    a *= (1 + noise(w, h, 130, .07) + noise(w, h, 24, .035) + noise(w, h, 2, .02))[..., None]
    cv2.imwrite(f"{OUT}/plates.jpg", np.clip(a, 0, 255).astype(np.uint8), [1, 86])


def spines():
    """16 book and swatch-book spines side by side."""
    n, cw, ch = 16, 80, 512
    s, c = surface(n * cw, ch, "#33241a")
    cols = ["#4a1a18", "#1f2d26", "#2a2f45", "#5b4322", "#3a2a20", "#6b5a3a", "#24201e", "#5e2c22"]
    names = ["THE CUTTER'S GUIDE", "ORDERS", "TWEEDS", "MEASURES A-K", "MEASURES L-Z", "LININGS", "WORSTEDS", "THE ART OF THE COAT", "FLANNELS", "LEDGER", "SILKS", "BUTTONS", "DRAFTING", "LINENS", "PATTERNS", "CUSTOMERS"]
    for i in range(n):
        c.set_source_rgba(*hexc(cols[(i * 5 + 1) % 8])); c.rectangle(i * cw, 0, cw, ch); c.fill()
        for e in range(7):
            c.set_source_rgba(0, 0, 0, .07); c.rectangle(i * cw, 0, 2 + 3 * e, ch); c.rectangle((i + 1) * cw - 2 - 3 * e, 0, 2 + 3 * e, ch); c.fill()
        gold = "#c4a052"
        c.set_source_rgba(*hexc(gold, .85)); c.set_line_width(2.5)
        for y in (34, 44, 120, 392, 468, 478):
            c.move_to(i * cw + 6, y); c.line_to((i + 1) * cw - 6, y); c.stroke()
        c.save(); c.translate(i * cw + cw / 2 - 8, 256); c.rotate(math.pi / 2); text(c, 0, 0, names[i], 27 if len(names[i]) < 13 else 21, gold, bold=True, center=True); c.restore()
        rosette(c, i * cw + cw / 2, 82, 17, (gold, cols[(i * 5 + 1) % 8], gold), 8)
    a = to_np(s)[..., :3].astype(np.float32)
    a *= (1 + noise(a.shape[1], ch, 26, .16) + noise(a.shape[1], ch, 3, .07))[..., None]
    cv2.imwrite(f"{OUT}/spines.jpg", np.clip(a, 0, 255).astype(np.uint8), [1, 86])


def labels():
    """32 drawer labels, 4 x 8."""
    cw, ch = 256, 100
    s, c = surface(cw * 4, ch * 8, "#e0d3ae")
    names = ["Horn Buttons", "Corozo 20L", "Mother of Pearl", "Brass 24L", "Silk Thread", "Basting", "Bee's Wax", "Chalk", "Canvas", "Horsehair", "Shoulder Pads", "Melton", "Bemberg", "Sleeve Lining",
             "Silesia", "Zips", "Hooks & Bars", "Buckles", "Petersham", "Twill Tape", "Bias", "Cord", "Needles 7-9", "Betweens", "Glass Pins", "Thimbles", "Braid", "Velvet Collar", "Trimmings", "Repairs", "Alterations", "Odd Buttons"]
    for i, t in enumerate(names):
        x, y = (i % 4) * cw, (i // 4) * ch
        c.set_source_rgba(*hexc(random.choice(("#e3d7b5", "#d9cba3", "#e6dcc0")))); c.rectangle(x, y, cw, ch); c.fill()
        c.set_source_rgba(*hexc("#7a1c1a", .8)); c.set_line_width(2.5); c.rectangle(x + 9, y + 9, cw - 18, ch - 18); c.stroke()
        text(c, x + cw / 2, y + 62, t, 35 if len(t) < 13 else 28, "#231d1a", ital=True, center=True)
    a = to_np(s)[..., :3].astype(np.float32) * (1 + noise(cw * 4, ch * 8, 30, .07))[..., None]
    cv2.imwrite(f"{OUT}/labels.jpg", np.clip(a, 0, 255).astype(np.uint8), [1, 86])


def clock():
    s, c = surface(512, 512, "#e9dfc6")
    c.translate(256, 256)
    for r, w in ((244, 5), (198, 2), (206, 2)):
        c.set_source_rgba(*hexc("#2a221c")); c.set_line_width(w); c.arc(0, 0, r, 0, 7); c.stroke()
    for m in range(60):
        a = m * math.pi / 30; c.set_line_width(7 if m % 5 == 0 else 2); c.move_to(198 * math.cos(a), 198 * math.sin(a)); c.line_to(206 * math.cos(a), 206 * math.sin(a)); c.stroke()
    for h, t in enumerate(("XII", "I", "II", "III", "IIII", "V", "VI", "VII", "VIII", "IX", "X", "XI")):
        c.save(); c.rotate(h * math.pi / 6); text(c, 0, -152, t, 50, "#2a221c", bold=True, center=True); c.restore()
    text(c, 0, -62, "Failoring", 30, "#2a221c", ital=True, center=True)
    a = to_np(s)[..., :3].astype(np.float32) * (1 + noise(512, 512, 90, .06))[..., None]
    cv2.imwrite(f"{OUT}/clock.jpg", np.clip(a, 0, 255).astype(np.uint8), [1, 88])


def sign():
    """Gilt lettering for the glass of the shop door and window (alpha)."""
    s, c = surface(1024, 512)
    def gilt(x, y, t, size, **k):
        text(c, x + 4, y + 4, t, size, "#1a1208", center=True, **k); text(c, x, y, t, size, "#d6ac4e", center=True, **k)
    gilt(512, 210, "FAILORING", 168, bold=True)
    c.set_source_rgba(*hexc("#d6ac4e")); c.set_line_width(6)
    for sx in (-1, 1):
        c.move_to(512 + sx * 60, 262); c.curve_to(512 + sx * 200, 238, 512 + sx * 300, 292, 512 + sx * 430, 258); c.stroke()
    rosette(c, 512, 262, 30, ("#d6ac4e", "#8a6420", "#d6ac4e"), 8)
    gilt(512, 356, "Bespoke Tailors & Dressmakers", 66, ital=True)
    gilt(512, 440, "FITTINGS BY APPOINTMENT", 42)
    a = to_np(s)
    a[..., :3] = np.where(a[..., 3:4] > 8, a[..., :3], np.array([78, 172, 214], np.uint8))
    cv2.imwrite(f"{OUT}/sign.png", a)


if __name__ == "__main__":
    os.makedirs(OUT, exist_ok=True)
    for f in (rug, damask, patterns, plates, spines, labels, clock, sign):
        f()
    for f in sorted(os.listdir(OUT)):
        print(f, os.path.getsize(os.path.join(OUT, f)))
