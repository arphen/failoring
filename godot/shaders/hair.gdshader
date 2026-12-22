// Hair (hair.gd): sculpted parted crown, face-framing waves, and layered wavy/curled locks.
// COLOR: r per-lock variation (0..1), g 1 on locks / 0 on the scalp cap, b depth layer (0 inner .. 1 outer), a cap hairline mask.
// UV: x across a lock (0..1), y along it (0 root .. 1 tip); on the cap, x round the head, y down from the crown.
// TANGENT: smooth strand direction (root -> tip) for Kajiya-Kay / Marschner dual-lobe specular sheen.
shader_type spatial;
render_mode cull_disabled, depth_draw_opaque;

uniform vec3 hair_col : source_color = vec3(0.16, 0.11, 0.085);

varying vec3 v_strand_dir;
varying vec3 v_hair_tint;
varying float v_layer;
varying float v_shift;

float hash1(float x) {
	return fract(sin(x * 127.1) * 43758.5453);
}

float noise1(float x) {
	float i = floor(x);
	float f = fract(x);
	f = f * f * (3.0 - 2.0 * f);
	return mix(hash1(i), hash1(i + 1.0), f);
}

void vertex() {
	v_strand_dir = normalize((MODELVIEW_MATRIX * vec4(TANGENT, 0.0)).xyz);
}

void fragment() {
	bool lock = COLOR.g > 0.5;
	float seed = COLOR.r * 97.3;
	float x = lock ? UV.x : UV.x * 9.0;

	// Silky multi-scale strand luminance streaks along the length of each lock
	float s_broad = noise1(x * 18.0 + seed);
	float s_med = noise1(x * 52.0 + seed * 1.9 + UV.y * 1.0);
	float s_fine = noise1(x * 128.0 + seed * 3.1 + UV.y * 2.0);
	float strands = 0.40 * s_broad + 0.36 * s_med + 0.24 * s_fine;

	// Rich natural dark-brown variation with cross-strand shading so cards read as cylindrical locks
	float cross_ao = lock ? mix(0.76, 1.06, sin(clamp(UV.x, 0.0, 1.0) * 3.14159265)) : 1.0;
	vec3 base_c = hair_col * mix(0.80, 1.18, COLOR.r) * mix(0.68, 1.16, strands) * cross_ao;
	base_c = mix(base_c, base_c * vec3(1.10, 1.01, 0.92), smoothstep(0.58, 0.95, strands) * 0.28);

	float ao = 1.0;
	if (lock) {
		float root_ao = mix(0.58, 1.0, smoothstep(0.0, 0.26, UV.y));
		float tip_lift = mix(1.0, 1.08, smoothstep(0.70, 1.0, UV.y));
		float layer_ao = mix(0.52, 1.0, COLOR.b);
		base_c *= root_ao * tip_lift * layer_ao;
		ao = root_ao * layer_ao;
	} else {
		base_c *= 0.62;
		ao = 0.62;
	}

	v_hair_tint = base_c;
	v_layer = lock ? COLOR.b : 0.0;
	v_shift = (s_med - 0.5) * 0.16;

	ALBEDO = base_c;
	// Built-in specular/SSR off (prevents grey window squares on cards); silky hair highlights are computed in light().
	ROUGHNESS = 0.96;
	SPECULAR = 0.0;
	AO = ao;

	// Smooth grouped fine-strand alpha silhouette with alpha-to-coverage antialiasing (no jagged static, no blunt ribbon tops)
	float a;
	if (lock) {
		// 9 smooth fine strand bundles across the card so edges dissolve into real hair fibers
		float bx = UV.x * 9.0 + 0.25 * sin(UV.y * 4.0 + seed);
		float fiber = 0.5 + 0.5 * cos((fract(bx) - 0.5) * 6.2831853);
		float fiber_len = 1.0 - 0.18 * noise1(floor(bx) * 23.7 + seed);
		float edge_d = abs(UV.x - 0.5) * 2.0; // 0 centre .. 1 edge
		// Gently rounded taper at both root and tip so no rectangular card edge is ever visible
		float root_w = mix(0.55, 0.96, smoothstep(0.0, 0.14, UV.y));
		float tip_w = mix(root_w, 0.24, smoothstep(0.42, 1.0, UV.y));
		float edge = 1.0 - smoothstep(tip_w - 0.36, tip_w + 0.04, edge_d - 0.22 * (fiber - 0.45));
		float tip = 1.0 - smoothstep(fiber_len - 0.15, fiber_len, UV.y);
		float root = smoothstep(0.0, 0.13 + 0.05 * s_med, UV.y);
		a = edge * tip * root;
	} else {
		a = smoothstep(0.20, 0.72, COLOR.a + (s_med - 0.5) * 0.26);
	}
	ALPHA = clamp(a, 0.0, 1.0);
	ALPHA_SCISSOR_THRESHOLD = 0.38;
	ALPHA_ANTIALIASING_EDGE = 0.34;
}

// Energy-balanced Kajiya-Kay / Marschner dual-lobe hair shading (divided by PI for Godot's LIGHT_COLOR convention)
void light() {
	vec3 N = normalize(NORMAL);
	vec3 T = normalize(v_strand_dir);
	vec3 L = normalize(LIGHT);
	vec3 V = normalize(VIEW);
	vec3 HV = L + V;
	vec3 H = HV / max(length(HV), 1e-6);

	float facing = dot(N, V) >= 0.0 ? 1.0 : -1.0;
	N *= facing;

	// Energy-conserving wrapped diffuse for rich dark hair
	float ndl = dot(N, L);
	float wrap_diff = clamp((ndl + 0.38) / (1.38 * 1.25), 0.0, 1.0);
	// Subtle translucent warm rim when strongly backlit (Godot multiplies DIFFUSE_LIGHT by ALBEDO afterwards)
	float back = pow(max(clamp(dot(V, -L) * 0.5 + 0.5, 0.0, 1.0), 1e-6), 3.5) * pow(max(1.0 - clamp(dot(N, V), 0.0, 1.0), 1e-6), 2.5);
	vec3 back_col = vec3(1.15, 0.92, 0.72) * back * 0.45 * mix(0.3, 1.0, v_layer);
	DIFFUSE_LIGHT += LIGHT_COLOR * ATTENUATION * (vec3(wrap_diff) + back_col) / 3.14159265;

	// Tight, silky dual-lobe Kajiya-Kay highlight along strand tangent T (properly scaled by 1/PI)
	float lit_mask = smoothstep(-0.05, 0.42, ndl) * mix(0.25, 1.0, v_layer);
	if (lit_mask > 0.001) {
		// Primary lobe (R): crisp-silky subtle highlight band
		vec3 T1 = normalize(T + N * (-0.08 + v_shift));
		float tdh1 = dot(T1, H);
		float sin1 = sqrt(max(1.0 - tdh1 * tdh1, 1e-6));
		float spec1 = pow(sin1, 120.0) * 0.14;

		// Secondary lobe (TRT): warm chestnut-tinted glossy band shifted toward the tips
		vec3 T2 = normalize(T + N * (0.14 + v_shift));
		float tdh2 = dot(T2, H);
		float sin2 = sqrt(max(1.0 - tdh2 * tdh2, 1e-6));
		float spec2 = pow(sin2, 38.0) * 0.24;

		vec3 s1_col = vec3(0.95, 0.90, 0.84) * spec1;
		vec3 s2_col = (v_hair_tint * 2.2) * spec2;
		SPECULAR_LIGHT += LIGHT_COLOR * ATTENUATION * (s1_col + s2_col) * lit_mask / 3.14159265;
	}
}
