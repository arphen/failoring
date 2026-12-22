// Glowing coals and charred logs: cracks that pulse slowly under grey ash.
shader_type spatial;
varying vec3 v_p;
uniform float heat = 1.0;
void vertex() { v_p = VERTEX; }
float h31(vec3 p) { p = fract(p * 0.1031); p += dot(p, p.zyx + 31.32); return fract((p.x + p.y) * p.z); }
float vn(vec3 p) {
	vec3 i = floor(p); vec3 f = fract(p); f = f * f * (3.0 - 2.0 * f);
	float a = mix(mix(h31(i), h31(i + vec3(1, 0, 0)), f.x), mix(h31(i + vec3(0, 1, 0)), h31(i + vec3(1, 1, 0)), f.x), f.y);
	float b = mix(mix(h31(i + vec3(0, 0, 1)), h31(i + vec3(1, 0, 1)), f.x), mix(h31(i + vec3(0, 1, 1)), h31(i + vec3(1, 1, 1)), f.x), f.y);
	return mix(a, b, f.z);
}
void fragment() {
	float n = vn(v_p * 42.0) * 0.6 + vn(v_p * 95.0) * 0.4;
	float pulse = 0.75 + 0.25 * sin(TIME * 0.9 + vn(v_p * 9.0) * 12.0);
	float g = smoothstep(0.42, 0.72, n) * heat * pulse;
	ALBEDO = mix(vec3(0.05, 0.045, 0.042), vec3(0.32, 0.3, 0.28), smoothstep(0.55, 0.3, n) * 0.5);
	EMISSION = mix(vec3(1.0, 0.09, 0.01), vec3(1.0, 0.42, 0.08), g) * g * 1.5;
	ROUGHNESS = 0.95;
}
