// Fabric shading for the cloth display mesh (look.gd cloth_material sets the uniforms per fabric).
// Inputs from cloth_shade.gd: UV = pattern (u, v) in metres, UV2 = (strain, curvature) in [-1, 1],
// COLOR.rgb = garment albedo (linear), COLOR.a = contact and fold occlusion.
// CUSTOM0 = distance to and length along the nearest hem, then the nearest seam (m, in the flat pattern);
// CUSTOM1 = the cloth's strain in the pattern (uu, vv, uv; negative = compressed).
// Hems are turned and stitched, seams sunk in, and where the solver's cloth is compressed, more than its triangles can
// buckle, fine creases run across the compression (the wrinkles a finer mesh would make).
// Weave: a procedural height field in pattern space, turned into a normal perturbation with a
// cotangent frame, faded out where it is finer than a pixel. Sheen and backlight are custom light terms.
shader_type spatial;
render_mode cull_disabled, diffuse_lambert, specular_schlick_ggx;

uniform int weave_kind = 0;      // 0 plain, 1 twill, 2 satin, 3 knit, 4 nap, 5 smooth (leather)
uniform float freq = 300.0;      // weave cycles per metre of pattern
uniform float amp = 0.0001;      // weave height, metres
uniform float rough = 0.7;
uniform float spec = 0.2;
uniform float sheen = 0.3;
uniform float back = 0.15;
uniform float weave_on = 1.0;    // 0 turns the weave normals off (low quality)

uniform float hem_w = 0.02;      // width of the turned hem, metres (0: none)
uniform float stitch = 0.9;      // brightness of the thread against the cloth
uniform vec4 thread : source_color = vec4(0.0);   // contrast thread; alpha = how much it covers
uniform float fell = 0.0;        // stitch line beside the seams at this distance, metres (0: none)
uniform float crease_w = 0.014;  // width of the fine creases, metres
uniform float crease_k = 1.0;
uniform float slub = 0.0;        // uneven yarns
uniform float weft = 0.0;        // pale cross yarns showing between the ribs of a twill
uniform float detail_on = 1.0;   // 0 turns hems, seams and creases off (low quality)

varying vec2 v_sc;
varying vec4 v_edge;
varying vec3 v_strain;

const float TWO_PI = 6.2831853;

// Height field of the weave in cycle units q, with its derivative d/dq (vec3: h, dh/dq.x, dh/dq.y).
vec3 weave(vec2 q) {
	if (weave_kind == 0) {          // plain: over-under checker
		float a = sin(TWO_PI * q.x);
		float b = sin(TWO_PI * q.y);
		return vec3(a * b, TWO_PI * cos(TWO_PI * q.x) * b, TWO_PI * a * cos(TWO_PI * q.y));
	} else if (weave_kind == 1) {   // twill: diagonal ribs
		float s = sin(TWO_PI * (q.x + q.y));
		float d = TWO_PI * cos(TWO_PI * (q.x + q.y));
		return vec3(s, d, d);
	} else if (weave_kind == 2) {   // satin: long floats, very low relief
		return vec3(0.5 * sin(TWO_PI * q.x), 0.5 * TWO_PI * cos(TWO_PI * q.x), 0.0);
	} else if (weave_kind == 3) {   // knit: wales as triangle waves along y, stitches along x
		float t = 2.0 * abs(fract(q.y) - 0.5) - 1.0;
		float dt = 2.0 * sign(fract(q.y) - 0.5);
		float c = 0.6 + 0.4 * cos(TWO_PI * q.x);
		return vec3(t * c, t * -0.4 * TWO_PI * sin(TWO_PI * q.x), dt * c);
	} else if (weave_kind == 4) {   // nap: twill with a second, irregular component (wool)
		float s1 = sin(TWO_PI * (q.x + q.y));
		float s2 = sin(TWO_PI * (2.3 * q.x - 1.7 * q.y));
		float d1 = TWO_PI * cos(TWO_PI * (q.x + q.y));
		float d2 = TWO_PI * cos(TWO_PI * (2.3 * q.x - 1.7 * q.y));
		return vec3(0.6 * s1 + 0.4 * s2, 0.6 * d1 + 0.92 * d2, 0.6 * d1 - 0.68 * d2);
	}
	// smooth (leather grain)
	float g1 = sin(TWO_PI * 3.1 * q.x) * sin(TWO_PI * 2.7 * q.y);
	return vec3(g1, TWO_PI * 3.1 * cos(TWO_PI * 3.1 * q.x) * sin(TWO_PI * 2.7 * q.y), TWO_PI * 2.7 * sin(TWO_PI * 3.1 * q.x) * cos(TWO_PI * 2.7 * q.y));
}

float hash21(vec2 p) {
	p = fract(p * vec2(123.34, 456.21));
	p += dot(p, p + 45.32);
	return fract(p.x * p.y);
}

float vnoise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	f = f * f * (3.0 - 2.0 * f);
	return mix(mix(hash21(i), hash21(i + vec2(1.0, 0.0)), f.x), mix(hash21(i + vec2(0.0, 1.0)), hash21(i + vec2(1.0, 1.0)), f.x), f.y);
}

// Fine creases, as a height in metres. For each of six directions, the compression along it raises waves across it: long
// ridges, broken up and uneven (value noise stretched along the ridge). Fixed directions keep the pattern still on the cloth
// while the strain changes; only its strength follows.
float creases(vec2 uv, vec3 e, float px) {
	float h = 0.0;
	for (int k = 0; k < 6; k++) {
		float a = PI * float(k) / 6.0;
		vec2 d = vec2(cos(a), sin(a));
		float c = -(e.x * d.x * d.x + e.y * d.y * d.y + 2.0 * e.z * d.x * d.y);   // compression along d
		c = clamp(c - 0.004, 0.0, 0.10);
		if (c <= 0.0) continue;
		vec2 q = vec2(dot(uv, d), dot(uv, vec2(-d.y, d.x)));
		float w = crease_w * (0.8 + 0.25 * float(k % 3));
		float n = vnoise(vec2(q.x / w, q.y / (w * 5.0)) + float(k) * 17.3);
		float broken = smoothstep(0.25, 0.7, vnoise(q / (w * 6.0) + float(k) * 5.1));
		// a wave of width w that takes up a shortening c is about w sqrt(c) / pi high
		h += (n - 0.5) * w * sqrt(c) * 0.55 * broken;
	}
	return h * crease_k * clamp(1.0 - (px * 3.0 / crease_w - 0.5), 0.0, 1.0);
}

// A row of stitches at distance 0 of d: x = how much thread covers here, y = its height (m).
vec2 stitches(float d, float s, float px) {
	const float PITCH = 0.0034;
	float sw = max(fwidth(s), 1e-7);
	if (sw > px * 3.0) return vec2(0.0);   // the length jumps where the nearest edge changes (corners)
	float r = 0.00045;                     // thread radius
	float u = abs(fract(s / PITCH) - 0.5) * PITCH;            // 0 in the middle of a stitch
	float along = 1.0 - smoothstep(0.0012 - px, 0.0014 + px, u);
	float across = 1.0 - smoothstep(r - px * 0.5, r + px, abs(d));
	float near = clamp(1.6 - px / 0.0008, 0.0, 1.0);          // single stitches fade into a line with distance
	float line = across * mix(0.62, along, near);
	return vec2(line, line * 0.00035 * near) * clamp(2.2 - px / 0.0012, 0.0, 1.0);
}

void vertex() {
	v_sc = UV2;
	v_edge = CUSTOM0;
	v_strain = CUSTOM1.xyz;
}

void fragment() {
	// weave in cycle units, faded when a cycle is under about two pixels
	vec2 qf = UV * freq;
	float px = max(length(fwidth(qf)), 1e-6);
	float fade = clamp(1.0 - (px - 0.25) * 4.0, 0.0, 1.0) * weave_on;
	vec3 w = weave(qf);

	// cotangent frame from screen derivatives of view-space position and pattern uv
	vec3 N = NORMAL / max(length(NORMAL), 1e-6);
	vec3 dp1 = dFdx(VERTEX);
	vec3 dp2 = dFdy(VERTEX);
	vec2 duv1 = dFdx(UV);
	vec2 duv2 = dFdy(UV);
	vec3 dp2p = cross(dp2, N);
	vec3 dp1p = cross(N, dp1);
	vec3 T = dp2p * duv1.x + dp1p * duv2.x;
	vec3 B = dp2p * duv1.y + dp1p * duv2.y;
	float inv = inversesqrt(max(max(dot(T, T), dot(B, B)), 1e-14));
	T *= inv;
	B *= inv;
	// slope of the weave along u and v (dimensionless): amplitude times d/du = freq * d/dq
	float su = amp * freq * w.y * fade;
	float sv = amp * freq * w.z * fade;
	vec3 Np = N - su * T - sv * B;

	vec3 col = COLOR.rgb;
	float occ = COLOR.a;
	float ppx = max(length(vec2(length(dFdx(UV)), length(dFdy(UV)))), 1e-6);   // metres of pattern per pixel
	if (detail_on > 0.5) {
		float h = creases(UV, v_strain, ppx);
		// hem: the edge is turned under and stitched, so the band is one layer thicker, with a soft fold at the edge, a step at
		// its inner side and a slight pucker along the stitching
		float hd = v_edge.x;
		if (hem_w > 0.0 && hd < hem_w * 2.0 + 0.004) {
			float vis = clamp(1.8 - ppx / 0.0016, 0.0, 1.0);
			float at = hem_w - 0.0018;
			float band = 1.0 - smoothstep(hem_w - 0.0008, hem_w + 0.0008, hd);
			h += band * 0.0005 * vis;
			h -= 0.0009 * (1.0 - smoothstep(0.0, 0.0022, hd)) * vis;
			float puck = (vnoise(vec2(v_edge.y / 0.0065, 3.7)) - 0.5) * exp(-pow((hd - at) / 0.007, 2.0));
			if (fwidth(v_edge.y) < ppx * 3.0) h += puck * 0.0011 * vis;
			vec2 st = stitches(hd - at, v_edge.y, ppx);
			h += st.y;
			h -= 0.0003 * (1.0 - smoothstep(0.0, 0.0012, abs(hd - at))) * vis;
			col = mix(col, mix(col * stitch, thread.rgb, thread.a), st.x);
			occ *= 1.0 - 0.18 * (1.0 - smoothstep(0.0, 0.0014, abs(hd - hem_w))) * vis;
			col *= 1.0 - 0.06 * band;   // two layers let less light through
		}
		// seam: the two pieces roll into the seam line
		float sd = v_edge.z;
		if (sd < 0.016) {
			float vis = clamp(1.8 - ppx / 0.0016, 0.0, 1.0);
			float g = exp(-sd / 0.0022);
			h -= 0.0011 * g * vis;
			if (fwidth(v_edge.w) < ppx * 3.0) h += (vnoise(vec2(v_edge.w / 0.008, 8.1)) - 0.5) * 0.0010 * exp(-sd / 0.005) * vis;
			float line = 1.0 - smoothstep(0.0006, 0.0024 + ppx * 0.5, sd);
			col *= 1.0 - 0.24 * line * clamp(2.0 - ppx / 0.002, 0.25, 1.0);
			occ *= 1.0 - 0.35 * g * vis;
			if (fell > 0.0) {
				vec2 st = stitches(sd - fell, v_edge.w, ppx);
				h += st.y;
				col = mix(col, mix(col * stitch, thread.rgb, thread.a), st.x);
			}
		}
		// yarn: threads are not all the same thickness and shade (slubs), in both directions of the weave
		if (slub > 0.0) {
			float f1 = vnoise(vec2(UV.x * 1100.0, UV.y * 28.0));
			float f2 = vnoise(vec2(UV.x * 28.0, UV.y * 1100.0) + 31.0);
			float fd = clamp(1.4 - ppx * 900.0, 0.0, 1.0);
			float broad = vnoise(UV * 90.0) - 0.5;
			col *= 1.0 + slub * (0.30 * (f1 + f2 - 1.0) * fd + 0.10 * broad);
		}
		if (weft > 0.0) {   // twill: the pale weft shows in the furrows between the ribs
			float rib = 0.5 - 0.5 * w.x;
			vec3 pale = vec3(dot(col, vec3(0.3, 0.6, 0.1))) * 2.2 + 0.05;
			col = mix(col, pale, weft * 0.45 * mix(0.5, rib * rib * 1.5, fade) * (0.7 + 0.6 * vnoise(UV * vec2(260.0, 900.0))));
			// worn paler on the ridges: folds and hems
			col = mix(col, pale, 0.10 * clamp(v_sc.y, 0.0, 1.0) + 0.16 * exp(-hd / 0.0015));
		}
		// the height as a tilt of the normal (Mikkelsen 2010), from its screen derivatives
		float hx = dFdx(h);
		float hy = dFdy(h);
		float det = dot(dp1, dp2p);
		vec3 grad = sign(det) * (hx * dp2p + hy * dp1p) / max(abs(det), 1e-14);
		float gl = length(grad);
		if (gl > 1.2) grad *= 1.2 / gl;
		Np -= grad;
	}
	NORMAL = Np / max(length(Np), 1e-6);

	ALBEDO = col;
	// contact and fold occlusion from the vertex alpha; stretched areas a little lighter
	AO = occ;                   // ambient, and a little of the direct light: a fold valley is dark whatever lights it
	AO_LIGHT_AFFECT = 0.25;
	ALBEDO *= 1.0 + 0.10 * clamp(v_sc.x, 0.0, 1.0) + 0.04 * clamp(v_sc.y, 0.0, 1.0);
	ROUGHNESS = rough;
	SPECULAR = spec;
	if (!FRONT_FACING) {
		// the inside of a garment reads slightly darker than the outside
		ALBEDO *= 0.8;
	}
}

// Godot multiplies DIFFUSE_LIGHT by ALBEDO after this function, so the diffuse terms here are albedo-free.
// SPECULAR_LIGHT is not albedo-scaled. LIGHT_COLOR carries a factor pi (Godot's convention for physically based light
// functions): the terms are divided by pi so the cloth sits in the same light as the skin and the studio.
void light() {
	float ndl = dot(NORMAL, LIGHT);
	// wrapped diffuse: a soft terminator, as a woven surface scatters light
	float wrap = clamp((ndl + 0.3) / 1.3, 0.0, 1.0);
	// light from behind passes through the thin cloth
	float through = clamp(-ndl, 0.0, 1.0) * back;
	// sheen: fibre fuzz brightens grazing views, scattered like diffuse light
	float graze = pow(1.0 - clamp(dot(NORMAL, VIEW), 0.0, 1.0), 3.0);
	float fuzz = sheen * graze * 0.5;
	DIFFUSE_LIGHT += LIGHT_COLOR * ATTENUATION * (wrap + through + fuzz) / PI;
	// broad specular lobe, width from the roughness
	vec3 HV = LIGHT + VIEW;
	vec3 H = HV / max(length(HV), 1e-6);
	float shine = mix(60.0, 6.0, rough);
	float lobe = pow(max(dot(NORMAL, H), 0.0), shine);
	// normalised Blinn-Phong ((n + 8) / 8 pi): a narrow lobe is brighter at its peak, as on a satin
	SPECULAR_LIGHT += LIGHT_COLOR * ATTENUATION * spec * lobe * max(ndl, 0.0) * (shine + 8.0) / (8.0 * PI);
}
