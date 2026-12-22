# Garment recipes: making garments with `./garment`

A garment is a JSON **recipe** in `garments/`: flat pattern pieces, where each one starts on the body, and seams that
join their edges. `./garment` expands the recipe on a body, simulates the cloth, photographs it and puts it in the
editor. You never need to read the Godot code to make a garment.

## The loop

```sh
./garment body                      # body sizes for expressions (girths, heights above the floor, metres)
$EDITOR garments/my-dress.json      # write the recipe
./garment check garments/my-dress.json   # pieces, edges with names and lengths, seams, ERROR lines with the fix
./garment drape garments/my-dress.json   # quick check (coarse mesh, 20 s): seams close, nothing falls off, OK or ERROR
./garment shots garments/my-dress.json   # the real drape (1.5 cm mesh, GPU, ~80 s): where each piece hangs + photos
./garment wear garments/my-dress.json    # into the library and onto the mannequin in the running editor
./garment order garments/my-dress.json   # what to buy: metres of each fabric colourway, article, price, link
```

Every command prints `ERROR ...` lines that say what to change, and exits 1 when there is one. Fix, run again.
`check` takes a second; `drape` about 20 s; `shots` about 80 s (opens a window; `--quality fine` is faster and coarser). `--body average|petite|tall|curvy|plus|athletic`
picks a preset body; the default is the user's own measurements.

## Recipe format

```json
{
  "format": "failoring-garment/1",
  "name": "Sun dress",
  "category": "dresses",
  "fabric": "cotton_poplin",
  "notes": "One line for the user.",
  "include": [ {"draft": "tank", "opt": {"hemY": "y_waist"}} ],
  "pieces": [
    {"id": "skirt", "shape": {"kind": "trapezoid", "top": "waist * 0.55", "bottom": "hip * 0.9", "h": 0.45},
     "around": 2, "wrap": {"theta": 0, "y": "y_waist - 0.45"}}
  ],
  "seams": [
    {"a": ["front", "hem"], "b": ["skirt_front", "top"]},
    {"a": ["back", "hem"],  "b": ["skirt_back", "top"]}
  ]
}
```

**Units are metres.** 0.45 = 45 cm. Any number can be an expression in quotes over the body variables
(`./garment body` lists them): girths `bust waist hip thigh knee ankle`, heights above the floor `y_neck y_shoulder
y_bust y_waist y_hip y_crotch y_knee y_ankle`, and `height`. So `"waist * 0.55"` or `"y_knee - 0.05"`; the garment then
fits any body.

**category**: tops, dresses, skirts, bottoms, custom. **fabric**: cotton_poplin, cotton_crepe, linen_medium,
silk_charmeuse, polyester_chiffon (very light, floaty), cotton_jersey (knit, stretchy), wool_suiting, denim_12oz,
canvas_heavy, lambskin_leather, wellness_fleece (thick velour fleece for robes and loungewear: one you can order).

**color**: a colourway of the fabric you can order, or a `"#rrggbb"` hex. A fabric with a `"buy"` block in
`materials/fabrics.json` (supplier, bolt width, price, colourways with article numbers) has named colourways:
`wellness_fleece` is Stoffe Werning's Wellness Fleece uni in `pink`, `petrol` and `tuerkis`. The garment then shows
in that colour, and `./garment order` lists what to buy. A piece can have its own `"fabric"` and `"color"` (a collar,
cuffs or a belt in a contrast colourway); pieces without them take the garment's, which the editor's colour picker
changes.

### Pieces

| key | meaning |
|---|---|
| `id` | unique name, used by seams |
| `shape` | `{"kind": "rect", "w", "h"}`, `{"kind": "trapezoid", "top", "bottom", "h"}` (wide bottom = flare), `{"kind": "triangle", "b", "h"}`. Edges are named: rect and trapezoid `bottom right top left`, triangle `bottom right left`. |
| `outline` | instead of `shape`: `[[x, y], ...]` counter-clockwise, y up. Edge `i` runs from point `i` to point `i+1`. Name them with `"edges": ["hem", "side", ...]` (one name per edge). |
| `around` | `N`: N copies round the body, each side seam sewn for you (copy i `right` to copy i+1 `left`). With 2 the ids are `skirt_front` and `skirt_back`; otherwise `skirt_1`..`skirt_N`, `skirt_1` at `theta`. Use 2 (front/back) to 6 (gores). `./garment check` lists the ids. |
| `wrap.y` | height of the piece's **lowest point** above the floor where it starts. Its top is at `y + h`. Put each piece where it will hang: the top of a skirt at the waist means `y = y_waist - h`. |
| `wrap.theta` | where round the body its centre starts, degrees: 0 front, 180 back, 90 and 270 the sides. With `around`, the first copy's angle. |
| `wrap.ring` | set by `around`; for a single piece that goes all the way round, 1. |
| `wrap.clear` | gap to the body (default 0.012). Outer layers (a frill over a skirt): 0.03. |
| `fabric`, `color` | this piece in another fabric or colourway than the garment (contrast trim). An `include` takes them too. |

### Drafted parts: `include`

Fitted parts drafted from the body, with all their own seams. Their piece ids and edge names show in `./garment check`.

| draft | pieces | edges to sew to | options (`opt`) |
|---|---|---|---|
| `tank` | `front`, `back` | `hem`, `neck*` (neckline), `arm*`/`armL*` (armholes, the two sides) | `hemY` hem height (default `y_hip`), `scoop` neckline depth (0.11), `armholeDepth` (0.17), `straightBelow` |
| `crop` | `front`, `back` | as tank | as tank; the hem is just above the waist |
| `shirt` | `front`, `back`, `sleeveL`, `sleeveR` | `hem`, `neck*`, sleeve `hem` (armholes are sewn to the sleeves) | as tank and `sleeveLen` (0.20), `sleeveHem` |
| `pants` | `frontL`, `frontR`, `backL`, `backR` | `hem` (leg hems), `waist` | `hemY` leg hem height (0.04: full length; `y_knee` for shorts), `ease` |

`"prefix": "b_"` renames the included pieces (`b_front`) when you include two drafts.

### Seams

`{"a": [piece, edge], "b": [piece, edge]}`. An edge is:

- a name (`"top"`, `"hem"`) or an index (`2`);
- a family `"neck*"`: all of a drafted piece's numbered edges with that name, in order. The other side must be one
  edge; it is shared out along them (a frill round a neckline: `{"a": ["frill1", "top"], "b": ["front", "neck*"]}`);
- part of an edge: `{"edge": "bottom", "from": 0.0, "to": 0.5}`.

A piece id made with `around` (`"skirt"`) stands for all its copies: `{"a": ["skirt", "bottom"], "b": ["frill", "top"]}`
sews skirt_front to frill_front and skirt_back to frill_back (both need the same `around`). To sew one copy, use its
own id (`skirt_front`).

`reverse` defaults to true, which is right for two pieces side by side or one above the other. Leave it out, except
for a piece laid over another one and sewn along the same edge running the same way (a lapel on a front edge):
`"reverse": false`.

**Gathers and frills**: sew a long edge to a short one; the longer side gathers. 1.3x to 2.5x looks like a ruffle;
over 3.5x is an ERROR. Every edge can be sewn once; leave hems and necklines open.

## What makes a garment hang right

- Something must hold it up: a bodice over the shoulders (`tank`/`crop`/`shirt` include), or a waistband that is no
  wider than the waist (top edges summing to about `waist * 1.05`). A skirt whose top is much wider than the waist
  slides to the floor (`drape` says SLID DOWN / ON THE FLOOR).
- Start each piece where it will hang, next to the pieces it is sewn to (sewn edges at the same height). Seams pull
  the edges together; edges that start far apart tangle.
- Flare comes from a wider bottom (trapezoid) or more panels; frills from gathering (long edge to short edge).
- Fabric: cotton_poplin, cotton_crepe and linen_medium hold a shape and make crisp frills; silk_charmeuse falls in soft
  folds; cotton_jersey clings. polyester_chiffon is so light that it crumples into small creases all over in the
  simulation: avoid it for frills.
- Tiers: each tier's top sewn to the hem of the tier above, 1.3x to 1.6x wider. Very wide lower tiers (2x and more,
  or over 1.5 m round) puff up and hide the tiers above. Gathered tiers ride up a few cm while they settle: make the
  skirt a little longer than the hem you want and read the `hangs` lines.
- Keep pieces at least 3 cm in each direction and under 2 m; a hem tier 10 to 25 cm deep reads as a frill.

## Reading `drape`

```
PIECE skirt_front  hangs 0.62..1.09 m (knee+15cm .. waist+0cm), top moved -0.4 cm
SEAMS widest gap 6.0 mm  (closed)
SETTLE fastest point moves 0.3 mm/frame at the end
OK drapes
```

- `hangs` is where the piece ended up, also named by the nearest body height. Check the hem is where you meant; for
  gathered tiers trust the `hangs` lines of `./garment shots` (the coarse mesh of `drape` lets them ride up).
- `top moved` large and negative, `SLID DOWN`, `ON THE FLOOR`: nothing holds it up (see above).
- `SEAMS ... open` over 15 mm: a seam joins edges that start far apart, or the wrong edges.
- `--walk` simulates a few steps of walking too.

Then `./garment shots`: it prints the same `PIECE ... hangs` lines from the fine drape and the photos. **Look at the
sheet**: the numbers cannot tell you whether it looks like the garment asked for.

## Reading `order`

```
FABRIC wellness_fleece pink: 8 pieces, need 2.22 m of 155 cm wide -> order 3 m
  pieces: frontL 26x36, ... skirt_back 86x76
  BUY Stoffe Werning Wellness Fleece uni pink, article WF1010-518, 3 m x 9.95 EUR/m = 29.85 EUR  https://...
```

The pieces of each colourway are laid out on the bolt (bounding box plus 1.5 cm seam allowance, grain along the
length, all one way up for the pile) and the length is rounded up to what the shop sells. Bounding boxes waste the
corners of trapezoids, so `need` is an upper bound. Shop data and the colourways' hex values live in
`materials/fabrics.json` (copy it to `godot/materials/fabrics.json`, which the editor reads).

Gathers: a piece sewn by its top edge to a shorter edge starts already gathered (`check` says `starts gathered 1.6x`),
folded onto the ring of the shorter edge, so the gathers hang as folds. Nothing to set.

## Examples

`garments/` holds working recipes to copy from: `tiered-skirt.json` (around, gathered tiers),
`peplum-top.json` (tank include, a frill sewn to the hem), `frilly-dress.json` (tank bodice and four gathered tiers).
