#!/usr/bin/env python3
"""Expressions and hand poses for the mannequin -> godot/assets/life_shapes.json (used by godot/life_shapes.gd).

    python3 tools/make_life_shapes.py <makehuman checkout>

Input: MakeHuman's CC0 assets, the commit the body comes from (THIRD_PARTY.md, section 1):
  data/targets/expression/units/caucasian/*.target   offsets of the base mesh's vertices, decimetres
  data/rigs/default.mhskel, default_weights.mhw       finger bones and their skin weights
  data/3dobjs/base.obj
Output: per shape a sparse list of body vertices and offsets in metres on the rest mesh. The rig has no finger bones, so a hand
pose is baked here: the fingers are bent on MakeHuman's own rig and the difference to the open hand is kept.
"""
import json, sys
import numpy as np

NB = 13380   # the body's vertices, the first ones of base.obj
root = sys.argv[1].rstrip("/") + "/makehuman/data"
V = np.array([[float(x) for x in l.split()[1:4]] for l in open(root + "/3dobjs/base.obj") if l.startswith("v ")])

# our expressions: sums of MakeHuman's units
FACE = {
    "smile": {"mouth-corner-puller": 1.0, "eye-left-slit": 0.16, "eye-right-slit": 0.16},
    "open": {"mouth-open": 1.0},
    "part": {"mouth-parling": 1.0},
    "teeth": {"mouth-upward-retraction": 1.0},
    "brows": {"eyebrows-left-up": 1.0, "eyebrows-right-up": 1.0},
    "brows_in": {"eyebrows-left-inner-up": 1.0, "eyebrows-right-inner-up": 1.0},
    "wide": {"eye-left-opened-up": 1.0, "eye-right-opened-up": 1.0},
    "purse": {"mouth-pursing": 1.0},
}


def target(name):
    d = np.zeros((NB, 3))
    for l in open(f"{root}/targets/expression/units/caucasian/{name}.target"):
        if l.startswith("#") or not l.strip():
            continue
        i, x, y, z = l.split()
        if int(i) < NB:
            d[int(i)] = [float(x), float(y), float(z)]
    return d


sk = json.load(open(root + "/rigs/default.mhskel"))
wt = json.load(open(root + "/rigs/default_weights.mhw"))["weights"]


def jp(name):
    return V[sk["joints"][name]].mean(0)


def rot(axis, deg):
    a = axis / np.linalg.norm(axis)
    t = np.radians(deg)
    K = np.array([[0, -a[2], a[1]], [a[2], 0, -a[0]], [-a[1], a[0], 0]])
    return np.eye(3) + np.sin(t) * K + (1 - np.cos(t)) * K @ K


def unit(v):
    return v / np.linalg.norm(v)


def hand(side, curl, thumb, together):
    """curl: per finger (index..little) degrees at its three joints; thumb: its three; together: 0 splayed .. 1 parallel."""
    head = {(f, k): jp(f"finger{f}-{k}.{side}____head") for f in range(1, 6) for k in (1, 2, 3)}
    tail = {f: jp(f"finger{f}-3.{side}____tail") for f in range(1, 6)}
    wrist = jp(f"wrist.{side}____head")
    n = unit(np.cross(head[2, 1] - head[5, 1], head[3, 1] - wrist))            # normal of the palm's plane
    bend = sum(np.dot(unit(tail[f] - head[f, 3]) - unit(head[f, 2] - head[f, 1]), n) for f in range(2, 6))
    n = n * np.sign(bend)                                                      # the side the fingers already bend to: the palm
    mid = unit(head[3, 2] - head[3, 1])
    xf = {}
    for f in range(1, 6):
        A, t = np.eye(3), np.zeros(3)
        d = unit(head[f, 2] - head[f, 1])
        for k in (1, 2, 3):
            p = head[f, k]
            if f == 1:
                ax = unit(np.cross(d, unit(0.55 * n + 0.85 * unit(head[5, 1] - head[2, 1]))))   # the thumb closes across the palm
                R = rot(ax, thumb[k - 1])
            else:
                ax = unit(np.cross(d, n))
                R = rot(ax, curl[f - 2][k - 1])
                if k == 1:
                    flat = unit(d - n * np.dot(d, n))
                    m = unit(mid - n * np.dot(mid, n))
                    a = np.degrees(np.arctan2(np.dot(np.cross(flat, m), n), np.dot(flat, m)))
                    R = R @ rot(n, a * together)
            A2 = A @ R
            t = A @ (p - R @ p) + t
            A = A2
            xf[f"finger{f}-{k}.{side}"] = (A.copy(), t.copy())
    out = np.zeros((NB, 3))
    for b, (A, t) in xf.items():
        for i, w in wt.get(b, []):
            if i < NB:
                out[i] += w * (A @ V[i] + t - V[i])
    return out


HANDS = {
    "relax": dict(curl=[(16, 24, 12), (20, 30, 14), (24, 34, 16), (28, 36, 18)], thumb=(8, 12, 14), together=0.65),
    "grip": dict(curl=[(48, 68, 34), (54, 72, 36), (58, 74, 38), (62, 74, 38)], thumb=(24, 26, 34), together=0.85),
    "reach": dict(curl=[(4, 8, 4), (4, 9, 5), (6, 11, 6), (8, 14, 8)], thumb=(4, 8, 6), together=0.9),
}

shapes = {}


def put(name, d):
    keep = np.where(np.linalg.norm(d, axis=1) > 1e-4)[0]                       # 0.01 mm
    shapes[name] = {"idx": keep.tolist(), "d": [round(float(x) * 0.1, 6) for x in d[keep].reshape(-1)]}
    print(f"{name:10s} {len(keep):5d} vertices, largest {np.linalg.norm(d, axis=1).max() * 100:.1f} mm")


for name, units in FACE.items():
    put(name, sum(target(u) * k for u, k in units.items()))
for name, a in HANDS.items():
    for s, l in (("L", "l"), ("R", "r")):
        put(f"{name}_{l}", hand(s, **a))
json.dump({"format": "failoring-life-shapes/1", "nb": NB, "source": "MakeHuman CC0 assets a8bc2d54ff0ac92e78ff71431b1023eda42bf482", "shapes": shapes},
          open("godot/assets/life_shapes.json", "w"), separators=(",", ":"))
