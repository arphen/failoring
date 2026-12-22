// 3D curved eyelashes (lashes.gd): delicate feathered lashes along the upper lid and subtle outer lower lid.
// UV.x: 0..1 across the lash arch (0 inner corner .. 1 outer corner); UV.y: 0 root .. 1 tip.
// COLOR.r: opacity weight (fuller on upper lash, subtle on lower); COLOR.g: 1 upper / 0 lower.
shader_type spatial;
render_mode cull_disabled, depth_draw_opaque;

uniform vec3 lash_col : source_color = vec3(0.032, 0.022, 0.018);

void fragment() {
	// Soft natural lash clusters: denser near the root (blends into upper eyeliner), separating into fine wispy tips.
	float n_lashes = COLOR.g > 0.5 ? 28.0 : 18.0;
	float x = UV.x * n_lashes;
	float cell = fract(x);
	float id = floor(x);
	float rnd = fract(sin(id * 127.1 + 31.7) * 43758.5453);
	// Individual lash taper: thick at root, feathery fine at tip, slight length variation per lash
	float max_len = mix(0.76, 1.0, rnd);
	float t = UV.y / max_len;
	float root_band = 1.0 - smoothstep(0.0, 0.22, UV.y);
	float half_w = mix(0.46, 0.08, smoothstep(0.08, 1.0, t));
	float strand = 1.0 - smoothstep(half_w * 0.45, half_w, abs(cell - 0.5));
	float tip_fade = 1.0 - smoothstep(0.82, 1.0, t);
	// Taper smoothly at the very inner and outer corners of the eye
	float ends = smoothstep(0.0, 0.14, UV.x) * (1.0 - smoothstep(0.88, 1.0, UV.x));
	float cov = max(root_band * 0.92, strand * tip_fade) * ends * COLOR.r;
	// Subtle darkening at root, warm dark espresso at tips
	ALBEDO = lash_col * mix(0.75, 1.15, UV.y);
	ROUGHNESS = 0.55;
	SPECULAR = 0.08;
	ALPHA = clamp(cov, 0.0, 1.0);
	ALPHA_SCISSOR_THRESHOLD = 0.28;
	ALPHA_ANTIALIASING_EDGE = 0.22;
}
