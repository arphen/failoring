// The street outside the atelier's windows (studio_house.gd): a row of old town houses opposite, seen through old glass on a
// late winter afternoon. Drawn from the position on a plane (metres along the street, metres up), softened with distance:
// the room is the subject. Unshaded: it lights nothing, the sun and the daylight are lamps of their own.
shader_type spatial;
render_mode unshaded, cull_back, shadows_disabled, fog_disabled;

uniform float seed = 0.0;
uniform float bright = 1.0;
uniform vec3 sky_low : source_color = vec3(1.0, 0.86, 0.68);
uniform vec3 sky_high : source_color = vec3(0.56, 0.70, 0.90);
uniform float sun_x = -6.0;            // where along the street the low sun stands behind the roofs

varying vec2 v_p;

void vertex() {
	v_p = VERTEX.xy;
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

float bx(vec2 p, vec2 c, vec2 hs, float s) {          // a soft-edged rectangle
	vec2 d = abs(p - c) - hs;
	return (1.0 - smoothstep(-s, s, d.x)) * (1.0 - smoothstep(-s, s, d.y));
}

void fragment() {
	vec2 p = v_p;
	p += 0.035 * vec2(vn(p * 1.6), vn(p * 1.6 + 9.0));                          // old glass is never quite flat
	float s = 0.02 + fwidth(p.x);
	// sky: a warm band over the roofs, cooler above, thin cloud
	float t = clamp((p.y - 3.5) / 9.0, 0.0, 1.0);
	vec3 sky = mix(sky_low, sky_high, t);
	sky += vec3(0.9, 0.62, 0.34) * exp(-length((p - vec2(sun_x, 6.4)) * vec2(0.11, 0.2)));
	sky *= 0.9 + 0.25 * vn(p * vec2(0.16, 0.5) + 3.0);
	vec3 col = sky * 1.7;
	// roofs further off, blue with distance, and one spire
	float far = 6.6 + 1.1 * h21(vec2(floor(p.x / 4.3), 2.0)) + 0.9 * abs(fract(p.x / 4.3) - 0.5);
	float spire = 1.0 - smoothstep(-s, s, abs(p.x - 3.1) - clamp((11.5 - p.y) * 0.13, 0.0, 0.55));
	col = mix(col, sky * vec3(0.78, 0.84, 0.95) * 1.15, max(1.0 - smoothstep(-s, s, p.y - far), spire));
	// the houses: each with its own width, height, paint and storeys
	float W = 7.4;
	float b = floor(p.x / W + seed);
	float fx = (fract(p.x / W + seed) - 0.5) * W;
	float hb = h21(vec2(b, seed));
	float roof = 4.6 + 2.4 * hb;
	vec3 paint = mix(vec3(0.62, 0.47, 0.30), vec3(0.66, 0.60, 0.50), h21(vec2(b, 3.0)));
	paint = mix(paint, vec3(0.42, 0.22, 0.16), step(0.72, h21(vec2(b, 5.0))));
	paint = mix(paint, vec3(0.40, 0.46, 0.44), step(0.78, h21(vec2(b, 8.0))));
	float wall = 1.0 - smoothstep(-s, s, p.y - roof);
	vec3 f = paint * (0.78 + 0.12 * vn(p * vec2(1.4, 0.6)) + 0.1 * vn(p * 5.0));
	f *= 1.0 - 0.35 * bx(vec2(fx, 0.0), vec2(W * 0.5, 0.0), vec2(0.09, 9.0), s) - 0.35 * bx(vec2(fx, 0.0), vec2(-W * 0.5, 0.0), vec2(0.09, 9.0), s);
	float SH = 3.1;                                                              // a storey
	float st = floor((p.y + 5.0) / SH);
	float fy = p.y + 5.0 - st * SH;
	float n = 3.0;
	float cw = (W - 1.0) / n;
	float ci = floor((fx + (W - 1.0) * 0.5) / cw);
	float wx = fx + (W - 1.0) * 0.5 - (ci + 0.5) * cw;
	float in_row = step(0.0, ci) * step(ci, n - 1.0);
	float frame = bx(vec2(wx, fy), vec2(0.0, 1.62), vec2(0.72, 1.12), s) * in_row;
	float pane = bx(vec2(wx, fy), vec2(0.0, 1.62), vec2(0.54, 0.96), s) * in_row;
	float bars = max(1.0 - smoothstep(0.02, 0.05 + s, abs(wx)), 1.0 - smoothstep(0.02, 0.05 + s, abs(fy - 1.95)));
	float lit = step(0.62, h21(vec2(b * 7.0 + ci, st + seed)));
	vec3 glass = mix(vec3(0.10, 0.13, 0.17) + 0.22 * sky * vn(vec2(wx, fy) * 1.3 + b), vec3(1.5, 0.86, 0.36) * (0.55 + 0.6 * vn(vec2(wx, fy) * 2.4 + st)), lit);
	f = mix(f, vec3(0.78, 0.75, 0.68) * 0.62, frame);
	f = mix(f, mix(glass, vec3(0.62, 0.58, 0.5) * 0.6, bars * 0.85), pane);
	// cornices and sills, each with a line of snow on it
	float corn = bx(vec2(0.0, fy), vec2(0.0, 0.05), vec2(9.0, 0.09), s);
	f = mix(f, vec3(0.6, 0.56, 0.48) * 0.62, corn);
	float snow = bx(vec2(0.0, fy), vec2(0.0, 0.2), vec2(9.0, 0.05), s) + bx(vec2(wx, fy), vec2(0.0, 0.46), vec2(0.78, 0.045), s) * in_row;
	f = mix(f, vec3(0.86, 0.92, 1.0) * 1.05, clamp(snow, 0.0, 1.0));
	col = mix(col, f, wall);
	// the roof edge, its snow, and a chimney against the light
	col = mix(col, vec3(0.9, 0.93, 1.0) * 1.35, bx(vec2(0.0, p.y), vec2(0.0, roof + 0.12), vec2(9.0, 0.13), s));
	col = mix(col, vec3(0.30, 0.18, 0.14), bx(vec2(fx, p.y), vec2(1.6 - 3.0 * hb, roof + 0.85), vec2(0.42, 0.65), s));
	// winter haze between the houses and the glass
	col = mix(col, sky * 1.2, 0.1);
	ALBEDO = col * bright;
}
