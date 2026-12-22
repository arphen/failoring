// Eyeball (eyes.gd): sclera, layered iris with radial fibres, collarette, limbal ring, pupil and a wet cornea,
// all procedural from the model-space position of a unit sphere whose +z is the gaze.
shader_type spatial;
render_mode cull_back, diffuse_burley, specular_schlick_ggx;

uniform vec3 iris_out : source_color = vec3(0.24, 0.13, 0.06);   // outer iris
uniform vec3 iris_in : source_color = vec3(0.45, 0.30, 0.13);    // collarette, round the pupil
uniform vec3 sclera : source_color = vec3(0.86, 0.83, 0.80);
uniform float iris_r = 0.63;      // iris radius over the eyeball radius (the limbus, where the cornea meets the eye)
uniform float pupil_r = 0.21;

varying vec3 v_loc;
varying float v_in_iris;

float h2(vec2 p) {
	return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453);
}

float n2(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	vec2 u = f * f * (3.0 - 2.0 * f);
	return mix(mix(h2(i), h2(i + vec2(1.0, 0.0)), u.x), mix(h2(i + vec2(0.0, 1.0)), h2(i + vec2(1.0, 1.0)), u.x), u.y);
}

void vertex() {
	v_loc = VERTEX;
}

void fragment() {
	vec3 d = normalize(v_loc);
	float rr = d.z > 0.0 ? length(d.xy) : 1.0;     // distance from the gaze axis (sine of the angle)
	float ang = atan(d.y, d.x) / 6.2831853 + 0.5;
	// sclera: soft natural warm-white near the limbus, gently rosy/warm towards the corners
	vec3 col = mix(sclera, sclera * vec3(1.0, 0.84, 0.80), smoothstep(0.56, 0.94, rr));
	float vein = n2(vec2(ang * 54.0, rr * 8.0)) * n2(vec2(ang * 21.0, rr * 26.0));
	col = mix(col, vec3(0.76, 0.40, 0.38), smoothstep(0.40, 0.65, vein) * smoothstep(0.65, 0.92, rr) * 0.24);
	// the iris sits behind the cornea: refract view ray at cornea surface (IOR 1.376) to the iris plane
	vec2 ip = d.xy;
	if (d.z > 0.0 && rr < iris_r + 0.08) {
		vec3 vm = normalize((inverse(MODEL_MATRIX) * (INV_VIEW_MATRIX * vec4(VIEW, 0.0))).xyz);
		vec3 cn = normalize(v_loc - vec3(0.0, 0.0, 0.31));
		vec3 rf = refract(-vm, cn, 1.0 / 1.376);
		float tt = max(v_loc.z - 0.52, 0.0) / max(-rf.z, 0.25);
		ip = (v_loc + rf * tt).xy;
	}
	float rri = length(ip);
	float angi = atan(ip.y, ip.x) / 6.2831853 + 0.5;
	// layered iris: fine radial fibres, mid-scale crypts, luminous collarette ring, and soft dark limbal ring
	float fib_fine = n2(vec2(angi * 140.0, rri * 5.0));
	float fib_mid = n2(vec2(angi * 52.0, rri * 14.0 + 3.1));
	float crypt = n2(vec2(angi * 26.0 + 1.7, rri * 22.0));
	float fib = fib_fine * 0.52 + fib_mid * 0.33 + crypt * 0.15;
	float rad_t = clamp((rri - pupil_r) / max(iris_r - pupil_r, 0.01), 0.0, 1.0);
	// collarette peak ~30% out from pupil edge, slightly lighter and subtly warmer
	float col_t = (rad_t - 0.26) / 0.16;
	float collarette = exp(-(col_t * col_t));
	vec3 ir = mix(iris_in, iris_out, smoothstep(0.15, 0.85, rad_t));
	ir = mix(ir, iris_in * vec3(1.18, 1.14, 1.06), collarette * 0.42);
	ir *= 0.72 + 0.58 * fib;
	// soft dark slate limbal ring around the outer edge of the iris
	float limbal = smoothstep(iris_r - 0.10, iris_r - 0.005, rri);
	ir *= 1.0 - 0.68 * limbal;
	// gentle transition across the limbus into the sclera (natural semi-translucent limbus)
	float in_iris = 1.0 - smoothstep(iris_r - 0.025, iris_r + 0.018, rr);
	col = mix(col, ir, in_iris);
	// deep velvet-black pupil with soft anti-aliased edge
	float in_pupil = (1.0 - smoothstep(pupil_r - 0.015, pupil_r + 0.014, rri)) * in_iris;
	col = mix(col, vec3(0.006, 0.006, 0.008), in_pupil);
	// realistic upper-lid cast shadow across the top of the eye and subtle socket-corner shadow
	float upper_shadow = 0.58 * smoothstep(-0.04, 0.44, d.y);
	float lower_shadow = 0.16 * smoothstep(0.22, 0.58, -d.y);
	float corner_shadow = 0.34 * smoothstep(0.48, 0.86, abs(d.x));
	float shade = clamp(1.0 - upper_shadow - lower_shadow - corner_shadow, 0.22, 1.0);
	v_in_iris = in_iris * (1.0 - in_pupil);
	ALBEDO = col * shade;
	ROUGHNESS = 0.045;
	SPECULAR = 0.55;
	AO = shade;
}

// Lamps as crisp corneal catchlights plus subtle concave-iris subsurface caustic glow on the lower iris.
void light() {
	float ndl = clamp(dot(NORMAL, LIGHT), 0.0, 1.0);
	// Concave iris scatter: light entering from above/front softly illuminates the lower iris stroma
	vec3 inv_n = normalize(vec3(NORMAL.x * 0.65, -NORMAL.y, NORMAL.z * 0.65) + vec3(0.0, 0.0, 1e-5));
	float caustic = v_in_iris * ndl * clamp(dot(inv_n, LIGHT) * 0.7 + 0.3, 0.0, 1.0) * 0.32;
	DIFFUSE_LIGHT += LIGHT_COLOR * ATTENUATION * (ndl + caustic) / 3.14159265;
	vec3 HV = LIGHT + VIEW;
	vec3 H = HV / max(length(HV), 1e-6);
	float ndh = clamp(dot(NORMAL, H), 0.0, 1.0);
	float a2 = 0.0014;   // crisp studio catchlight on the wet cornea
	float d = ndh * ndh * (a2 - 1.0) + 1.0;
	float D = a2 / (3.14159265 * d * d);
	float onem = max(1.0 - clamp(dot(LIGHT, H), 0.0, 1.0), 0.0);
	float F = 0.03 + 0.97 * (onem * onem * onem * onem * onem);
	SPECULAR_LIGHT += LIGHT_COLOR * ATTENUATION * min(D * F * ndl * 0.28, 45.0);
}
