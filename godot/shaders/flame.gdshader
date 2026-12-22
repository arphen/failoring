// Flames in the grate (studio_house.gd): rising noise on an upright card that turns to the camera about its vertical axis.
shader_type spatial;
render_mode unshaded, blend_add, cull_disabled, depth_draw_never, shadows_disabled, fog_disabled;

uniform float seed = 0.0;
uniform float power = 3.0;

void vertex() {
	vec3 c = MODEL_MATRIX[3].xyz;
	vec3 to = CAMERA_POSITION_WORLD - c;
	to.y = 0.0;
	to = normalize(to + vec3(1e-5, 0.0, 0.0));
	vec3 rt = normalize(cross(vec3(0.0, 1.0, 0.0), to));
	vec3 w = c + rt * VERTEX.x + vec3(0.0, VERTEX.y, 0.0);
	VERTEX = (VIEW_MATRIX * vec4(w, 1.0)).xyz;
	MODELVIEW_MATRIX = mat4(1.0);
	MODELVIEW_NORMAL_MATRIX = mat3(1.0);
}

float h21(vec2 p) {
	vec3 p3 = fract(vec3(p.xyx) * 0.1031);
	p3 += dot(p3, p3.yzx + 33.33);
	return fract((p3.x + p3.y) * p3.z);
}

float vn(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	f = f * f * (3.0 - 2.0 * f);
	return mix(mix(h21(i), h21(i + vec2(1.0, 0.0)), f.x), mix(h21(i + vec2(0.0, 1.0)), h21(i + vec2(1.0, 1.0)), f.x), f.y);
}

void fragment() {
	vec2 u = vec2(UV.x * 2.0 - 1.0, 1.0 - UV.y);
	float t = TIME * 1.5 + seed * 7.0;
	float n = vn(vec2(u.x * 3.2 + seed, u.y * 2.4 - t * 1.7)) * 0.6 + vn(vec2(u.x * 7.0, u.y * 5.5 - t * 3.1) + seed) * 0.4;
	float x = u.x + (n - 0.5) * 0.9 * u.y;
	float tongues = 0.55 + 0.45 * vn(vec2(u.x * 4.5 + seed * 3.0, t * 0.8));
	float body = (1.0 - smoothstep(0.1, 0.95 * (1.0 - u.y * 0.75), abs(x))) * (1.0 - smoothstep(0.15, 1.0, u.y / tongues));
	float f = clamp(body * (0.35 + 1.1 * n), 0.0, 1.0) * smoothstep(0.0, 0.05, u.y);
	vec3 col = mix(vec3(1.0, 0.16, 0.02), vec3(1.0, 0.62, 0.18), smoothstep(0.15, 0.75, f));
	ALBEDO = col * f * f * power;
	ALPHA = 1.0;
}
