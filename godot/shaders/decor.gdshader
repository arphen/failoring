// A drawn picture on a surface (assets/room/, studio_kit.gd): the rug, paper patterns, framed plates, book spines, labels, gilt
// lettering. The vertex colour tints it; anything under half alpha is cut away.
shader_type spatial;
render_mode cull_disabled, diffuse_burley, specular_schlick_ggx;

uniform sampler2D tex : source_color, filter_linear_mipmap_anisotropic, repeat_disable;
uniform float rough = 0.85;
uniform float spec = 0.3;
uniform float metal = 0.0;
uniform float pile = 0.0;              // a rug's pile: grazing light and a woolly bump
uniform float fade = 0.0;              // 0 the picture's own colours .. 1 grey
uniform float shade = 1.0;
uniform bool cut_out = false;

varying vec3 v_tint;
varying vec3 v_p;

void vertex() {
	v_tint = pow(COLOR.rgb, vec3(2.2));
	v_p = VERTEX;
}

void fragment() {
	vec4 t = texture(tex, UV);
	vec3 c = mix(t.rgb, vec3(dot(t.rgb, vec3(0.3, 0.55, 0.15))), fade);
	ALBEDO = c * v_tint * shade;
	ROUGHNESS = rough;
	SPECULAR = spec;
	METALLIC = metal;
	RIM = pile;
	RIM_TINT = 0.6;
	if (cut_out && t.a < 0.5) {
		discard;
	}
}
