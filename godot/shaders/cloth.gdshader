// Physically-based multi-scale fabric shader for Failoring garments (look.gd cloth_material sets uniforms per fabric).
// Inputs from cloth_shade.gd:
//   UV      = flat pattern (u, v) in metres
//   UV2     = (strain, curvature) in [-1, 1]
//   COLOR   = (linear garment albedo rgb, dynamic body + fold-valley + cloth-layer occlusion a)
//   CUSTOM0 = (seam_prox [0..1], hem_prox [0..1], face_kind [0=outer, 0.5=bevel rim, 1=inner], grain_angle rad)
//
// Features:
//   - Three-scale anti-aliased fabric structure (macro slub/twill/melange/crepe/pile visible at full-body framing,
//     meso weave/wale texture at medium distance, micro yarn relief close up) rotated to each panel's true grain angle.
//   - Tailored seam micro-crease and distance-faded seam/hem topstitching (tonal or contrast gold on denim).
//   - Energy-conserving cloth BRDF: soft fabric diffuse, multi-scattering fold color richness, calibrated Charlie
//     microfiber sheen (Estevez & Kulla 2017), anisotropic GGX yarn-tangent specular for satin/silk/twills, and
//     albedo-tinted backlit translucency.
shader_type spatial;
render_mode cull_back, diffuse_lambert, specular_schlick_ggx;

uniform int weave_kind = 0;      // 0 plain, 1 twill, 2 satin, 3 knit, 4 wool/nap, 5 leather, 6 crepe, 7 linen, 8 fleece
uniform float freq = 300.0;      // micro weave cycles per metre of pattern
uniform float amp = 0.0001;      // micro weave relief height, metres
uniform float rough = 0.80;      // base specular roughness
uniform float spec = 0.12;       // specular reflectance scale (multiplied by dielectric F0 = 0.04)
uniform float aniso = 0.0;       // 0 isotropic .. 0.85 strong anisotropic yarn specular (satin/silk/twill)
uniform float sheen = 0.30;      // fibre sheen strength (Charlie BRDF)
uniform float sheen_rough = 0.55;// 0.28 tight velvety .. 0.80 broad soft
uniform float sheen_tint = 0.70; // 0 white .. 1 garment hue
uniform float back = 0.12;       // backlit warm translucency
uniform float macro_str = 0.45;  // strength of macro fabric grain/slub/heather visible at full-body distance
uniform float stitch_vis = 0.25; // seam & hem stitch visibility
uniform vec3 stitch_col = vec3(-1.0); // >= 0: explicit linear stitch colour (denim gold); < 0: tonal from garment albedo
uniform float weave_on = 1.0;    // 0 turns off procedural weave detail (low quality)

varying vec2 v_sc;
varying vec4 v_c0;
varying vec3 v_yarn_t;
varying vec3 v_yarn_b;
varying float v_direct_ao;
varying float v_spec_mul;
varying float v_sheen_mul;
varying float v_rough_eff;

const float TWO_PI = 6.2831853;

float hash21(vec2 p) {
	vec3 p3 = fract(vec3(p.xyx) * 0.1031);
	p3 += dot(p3, p3.yzx + 33.33);
	return fract((p3.x + p3.y) * p3.z);
}

float vnoise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	f = f * f * (3.0 - 2.0 * f);
	return mix(mix(hash21(i), hash21(i + vec2(1.0, 0.0)), f.x),
	           mix(hash21(i + vec2(0.0, 1.0)), hash21(i + vec2(1.0, 1.0)), f.x), f.y);
}

// Smooth value noise with analytical 2D gradient (returns vec3(val, dval/dx, dval/dy))
vec3 vnoise_grad(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	vec2 u = f * f * (3.0 - 2.0 * f);
	vec2 du = 6.0 * f * (1.0 - f);
	float a = hash21(i);
	float b = hash21(i + vec2(1.0, 0.0));
	float c = hash21(i + vec2(0.0, 1.0));
	float d = hash21(i + vec2(1.0, 1.0));
	float k0 = a;
	float k1 = b - a;
	float k2 = c - a;
	float k3 = a - b - c + d;
	return vec3(k0 + k1 * u.x + k2 * u.y + k3 * u.x * u.y,
	            du.x * (k1 + k3 * u.y),
	            du.y * (k2 + k3 * u.x));
}

// Micro weave height field in cycle units q: returns vec3(height in [-1,1], dh/dq.x, dh/dq.y).
vec3 weave_micro(vec2 q) {
	if (weave_kind == 0) {          // plain weave: crisp over-under lattice
		float a = sin(TWO_PI * q.x);
		float b = sin(TWO_PI * q.y);
		return vec3(a * b, TWO_PI * cos(TWO_PI * q.x) * b, TWO_PI * a * cos(TWO_PI * q.y));
	} else if (weave_kind == 1) {   // 3x1 twill: pronounced diagonal wale with cross-yarn step
		float diag = TWO_PI * (q.x + q.y);
		float s = sin(diag) + 0.25 * sin(2.0 * diag);
		float d = TWO_PI * (cos(diag) + 0.50 * cos(2.0 * diag));
		float ystep = 0.22 * sin(TWO_PI * q.x);
		return vec3(0.78 * s + ystep, 0.78 * d + 0.22 * TWO_PI * cos(TWO_PI * q.x), 0.78 * d);
	} else if (weave_kind == 2) {   // satin: ultra-fine smooth warp floats
		return vec3(0.35 * sin(TWO_PI * q.x), 0.35 * TWO_PI * cos(TWO_PI * q.x), 0.0);
	} else if (weave_kind == 3) {   // jersey knit: interlocking V-shaped vertical wales
		float col = fract(q.x) - 0.5;
		float vshift = abs(col) * 0.9;
		float ph = TWO_PI * (q.y - vshift);
		float rib = cos(TWO_PI * q.x);
		float loop = 0.65 + 0.35 * sin(ph);
		float dx = -TWO_PI * sin(TWO_PI * q.x) * loop - 0.35 * TWO_PI * 0.9 * sign(col) * cos(ph) * rib;
		float dy = 0.35 * TWO_PI * cos(ph) * rib;
		return vec3(rib * loop, dx, dy);
	} else if (weave_kind == 4) {   // wool suiting: fine worsted twill + brushed irregular nap
		float d1 = TWO_PI * (q.x + q.y);
		vec3 n = vnoise_grad(q * 1.45);
		float h = 0.55 * sin(d1) + 0.45 * (n.x * 2.0 - 1.0);
		return vec3(h, 0.55 * TWO_PI * cos(d1) + 0.90 * 1.45 * n.y, 0.55 * TWO_PI * cos(d1) + 0.90 * 1.45 * n.z);
	} else if (weave_kind == 5) {   // lambskin leather: subtle organic pebble grain
		vec3 g1 = vnoise_grad(q * 1.6);
		vec3 g2 = vnoise_grad(q * 3.5 + vec2(7.3, 13.1));
		float h = 0.65 * (g1.x * 2.0 - 1.0) + 0.35 * (g2.x * 2.0 - 1.0);
		return vec3(h, 1.3 * 1.6 * g1.y + 0.7 * 3.5 * g2.y, 1.3 * 1.6 * g1.z + 0.7 * 3.5 * g2.z);
	} else if (weave_kind == 6) {   // cotton crepe: crisp high-twist irregular pebbly crinkle
		vec3 c1 = vnoise_grad(q * 0.85);
		vec3 c2 = vnoise_grad(q * 1.95 + vec2(4.7, 9.2));
		float h = 0.55 * (c1.x * 2.0 - 1.0) + 0.45 * (c2.x * 2.0 - 1.0);
		return vec3(h, 1.1 * 0.85 * c1.y + 0.9 * 1.95 * c2.y, 1.1 * 0.85 * c1.z + 0.9 * 1.95 * c2.z);
	} else if (weave_kind == 7) {   // linen: irregular plain weave with varying yarn thickness
		float slub_x = 0.75 + 0.5 * vnoise(vec2(q.x * 0.14, q.y * 0.03));
		float slub_y = 0.75 + 0.5 * vnoise(vec2(q.x * 0.03, q.y * 0.14));
		float a = sin(TWO_PI * q.x) * slub_x;
		float b = sin(TWO_PI * q.y) * slub_y;
		return vec3(a * b, TWO_PI * cos(TWO_PI * q.x) * slub_x * b, TWO_PI * a * cos(TWO_PI * q.y) * slub_y);
	}
	// 8: plush velour / wellness fleece: soft dense isotropic micro-tufts
	vec3 f1 = vnoise_grad(q * 0.75);
	vec3 f2 = vnoise_grad(q * 1.80 + vec2(11.4, 3.8));
	float h = 0.6 * (f1.x * 2.0 - 1.0) + 0.4 * (f2.x * 2.0 - 1.0);
	return vec3(h, 1.2 * 0.75 * f1.y + 0.8 * 1.80 * f2.y, 1.2 * 0.75 * f1.z + 0.8 * 1.80 * f2.z);
}

void vertex() {
	v_sc = UV2;
	v_c0 = CUSTOM0;
}

void fragment() {
	// Rotate pattern UV into grain-aligned (weft = x, warp = y) coordinates
	float ga = v_c0.a;
	float cg = cos(ga);
	float sg = sin(ga);
	vec2 uv_g = vec2(UV.x * cg + UV.y * sg, -UV.x * sg + UV.y * cg);

	// Screen-space cotangent frame (T = weft, B = warp, N = view-space normal)
	vec3 N = normalize(NORMAL);
	vec3 dp1 = dFdx(VERTEX);
	vec3 dp2 = dFdy(VERTEX);
	vec2 duv1 = dFdx(uv_g);
	vec2 duv2 = dFdy(uv_g);
	vec3 dp2p = cross(dp2, N);
	vec3 dp1p = cross(N, dp1);
	vec3 T = dp2p * duv1.x + dp1p * duv2.x;
	vec3 B = dp2p * duv1.y + dp1p * duv2.y;
	float tlen2 = max(dot(T, T), dot(B, B));
	if (tlen2 > 1e-14) {
		float inv = inversesqrt(tlen2);
		T = normalize(T * inv - N * dot(T * inv, N));
		B = normalize(cross(N, T));
	} else {
		vec3 up = abs(N.y) < 0.95 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
		T = normalize(cross(up, N));
		B = normalize(cross(N, T));
	}

	float pw = max(length(fwidth(uv_g)), 1e-5);   // pattern metres per pixel
	vec3 alb = COLOR.rgb;
	float cavity = clamp(COLOR.a, 0.28, 1.0);
	float seam_prox = clamp(v_c0.r, 0.0, 1.0);
	float hem_prox = clamp(v_c0.g, 0.0, 1.0);
	float face_kind = v_c0.b;                     // 0 outer, 0.5 beveled rim, 1 inner wrong-side
	float is_inner = smoothstep(0.65, 0.95, face_kind);
	float is_rim = clamp(1.0 - abs(face_kind - 0.5) * 3.5, 0.0, 1.0);

	float su = 0.0;
	float sv = 0.0;
	float rough_eff = rough;
	float spec_mul = 1.0;
	float sheen_mul = 1.0;
	float micro_ao = 1.0;

	if (weave_on > 0.5) {
		// --- Scale 1: Macro fabric grain / slub / heather / twill / crepe / pile (visible at full-body framing!)
		float m_fade = 1.0 - smoothstep(0.0045, 0.012, pw);
		if (m_fade > 0.001 && macro_str > 0.001) {
			float ms = macro_str * m_fade;
			if (weave_kind == 7) {
				// Linen: delicate organic elongated warp & weft slub threads
				float slub_u = vnoise(vec2(uv_g.x * 28.0, uv_g.y * 165.0));
				float slub_v = vnoise(vec2(uv_g.x * 165.0, uv_g.y * 28.0));
				float slub = 0.5 * (slub_u + slub_v) - 0.5;
				alb *= 1.0 + slub * 0.17 * ms;
				vec3 mg = vnoise_grad(uv_g * 95.0);
				su += mg.y * 0.032 * ms;
				sv += mg.z * 0.032 * ms;
			} else if (weave_kind == 1) {
				// Denim twill: authentic indigo warp slub + diagonal twill tone
				float warp_slub = vnoise(vec2(uv_g.x * 145.0, uv_g.y * 22.0)) - 0.5;
				float diag_m = vnoise(vec2((uv_g.x + uv_g.y) * 110.0, (uv_g.x - uv_g.y) * 28.0)) - 0.5;
				alb *= 1.0 + (warp_slub * 0.14 + diag_m * 0.08) * ms;
				float weft_mix = (0.04 + 0.16 * is_inner) * ms;
				alb = mix(alb, mix(alb, vec3(0.55, 0.58, 0.62), 0.35), weft_mix * clamp(diag_m + 0.5, 0.0, 1.0));
				vec3 dg = vnoise_grad(vec2((uv_g.x + uv_g.y) * 125.0, (uv_g.x - uv_g.y) * 32.0));
				su += dg.y * 0.042 * ms;
				sv += dg.y * 0.042 * ms;
			} else if (weave_kind == 6) {
				// Cotton crepe: fine organic crinkled high-twist pebble grain
				vec3 cg1 = vnoise_grad(uv_g * 125.0);
				vec3 cg2 = vnoise_grad(uv_g * 240.0 + vec2(3.1, 7.7));
				float crinkle = (cg1.x * 0.6 + cg2.x * 0.4) - 0.5;
				alb *= 1.0 + crinkle * 0.09 * ms;
				su += (cg1.y * 0.038 + cg2.y * 0.022) * ms;
				sv += (cg1.z * 0.038 + cg2.z * 0.022) * ms;
			} else if (weave_kind == 8) {
				// Wellness fleece / plush velour: cloud-soft fine pile nap mottling
				vec3 fg1 = vnoise_grad(uv_g * 68.0);
				vec3 fg2 = vnoise_grad(uv_g * 155.0 + vec2(5.2, 11.9));
				float nap = (fg1.x * 0.65 + fg2.x * 0.35) - 0.5;
				alb *= 1.0 + nap * 0.10 * ms;
				su += (fg1.y * 0.038 + fg2.y * 0.024) * ms;
				sv += (fg1.z * 0.038 + fg2.z * 0.024) * ms;
				sheen_mul *= 1.0 + nap * 0.22 * ms;
			} else if (weave_kind == 4) {
				// Wool suiting: refined Italian worsted heather melange
				float h1 = vnoise(uv_g * 135.0) - 0.5;
				float h2 = vnoise(vec2((uv_g.x + uv_g.y) * 165.0, (uv_g.x - uv_g.y) * 52.0)) - 0.5;
				alb *= 1.0 + (h1 * 0.09 + h2 * 0.06) * ms;
				vec3 wg = vnoise_grad(uv_g * 140.0);
				su += wg.y * 0.024 * ms;
				sv += wg.z * 0.024 * ms;
			} else if (weave_kind == 3) {
				// Cotton jersey: fine smooth vertical knit wales & subtle heather
				float k1 = vnoise(vec2(uv_g.x * 175.0, uv_g.y * 42.0)) - 0.5;
				float k2 = vnoise(uv_g * 95.0) - 0.5;
				alb *= 1.0 + (k1 * 0.065 + k2 * 0.045) * ms;
				vec3 kg = vnoise_grad(vec2(uv_g.x * 185.0, uv_g.y * 52.0));
				su += kg.y * 0.022 * ms;
				sv += kg.z * 0.012 * ms;
			} else if (weave_kind == 5) {
				// Lambskin leather: supple hide grain & subtle gloss variation
				vec3 lg = vnoise_grad(uv_g * 52.0);
				float hide = lg.x - 0.5;
				alb *= 1.0 + hide * 0.065 * ms;
				rough_eff = clamp(rough_eff + hide * 0.10 * ms, 0.20, 0.85);
				su += lg.y * 0.032 * ms;
				sv += lg.z * 0.032 * ms;
			} else if (weave_kind == 2) {
				// Silk charmeuse: delicate warp sheen modulation (subtle liquid silk nuance)
				float silk_v = vnoise(vec2(uv_g.x * 85.0, uv_g.y * 24.0)) - 0.5;
				alb *= 1.0 + silk_v * 0.035 * ms;
				rough_eff = clamp(rough_eff + silk_v * 0.035 * ms, 0.20, 0.65);
			} else {
				// Plain weave (poplin, canvas, chiffon): crisp fine cross-grain yarn nuance
				float p1 = vnoise(vec2(uv_g.x * 135.0, uv_g.y * 32.0)) - 0.5;
				float p2 = vnoise(vec2(uv_g.x * 32.0, uv_g.y * 135.0)) - 0.5;
				alb *= 1.0 + (p1 + p2) * 0.05 * ms;
				vec3 pg = vnoise_grad(uv_g * 120.0);
				su += pg.y * 0.022 * ms;
				sv += pg.z * 0.022 * ms;
			}
		}

		// --- Scale 2 & 3: Micro weave normal relief + weave-cavity micro-AO (fades cleanly before Nyquist, no shimmer)
		vec2 qf = uv_g * freq;
		float px = max(length(fwidth(qf)), 1e-6);
		float micro_fade = (1.0 - smoothstep(0.18, 0.58, px)) * weave_on;
		if (micro_fade > 0.001) {
			vec3 w = weave_micro(qf);
			su += amp * freq * w.y * micro_fade;
			sv += amp * freq * w.z * micro_fade;
			// Micro weave cavity shading (valleys between crossing threads read slightly deeper)
			micro_ao = 1.0 - 0.10 * (1.0 - clamp(w.x * 0.5 + 0.5, 0.0, 1.0)) * micro_fade;
		}
		// Analytical roughness AA: as micro-relief sub-pixelates, its variance slightly broadens surface roughness
		float sub_aa = smoothstep(0.25, 0.75, px);
		rough_eff = clamp(rough_eff + clamp(amp * freq * 0.25, 0.0, 0.08) * sub_aa, 0.18, 0.99);
	}

	// --- Tailoring craft: subtle seam-line micro-dimple + distance-faded seam/hem topstitching
	float seam_dist = (1.0 - seam_prox) * 0.015;  // metres from sewn seam
	float hem_dist = (1.0 - hem_prox) * 0.025;    // metres from free hem/neckline/cuff border
	if (seam_prox > 0.01 && is_rim < 0.5) {
		// Soft recessed crease right at the stitched join (fades out cleanly over 5 mm)
		float crease = 1.0 - smoothstep(0.0, 0.0055, seam_dist);
		float pucker = sin(uv_g.y * 120.0 + uv_g.x * 120.0) * crease * 0.035 * weave_on;
		micro_ao *= 1.0 - 0.11 * crease * (1.0 - 0.4 * is_inner);
		sv += pucker * (1.0 - smoothstep(0.002, 0.006, pw));
	}
	if (stitch_vis > 0.01 && is_rim < 0.5 && is_inner < 0.5) {
		// Contrast topstitch (denim gold) reads at medium distance; tonal lockstitch appears softly on close inspection
		bool contrast_st = stitch_col.r >= 0.0;
		float st_fade = (1.0 - smoothstep(contrast_st ? 0.0008 : 0.0004, contrast_st ? 0.0019 : 0.0011, pw)) * stitch_vis;
		if (st_fade > 0.001) {
			// Seam topstitch ~3 mm from seam line; hem stitch ~10 mm from free hem edge
			float bs = (seam_dist - 0.0030) / 0.00050;
			float bh = (hem_dist - 0.0105) / 0.00055;
			float band_s = exp(-(bs * bs)) * step(0.02, seam_prox);
			float band_h = exp(-(bh * bh)) * step(0.02, hem_prox);
			float band = max(band_s, band_h);
			if (band > 0.01) {
				float along = uv_g.x * 260.0 + uv_g.y * 173.0;  // ~3.8 mm lockstitch pitch across 0/45/90 deg seams
				float dash = smoothstep(0.22, 0.48, fract(along)) * (1.0 - smoothstep(0.76, 0.96, fract(along)));
				float st = band * dash * st_fade;
				// Tonal stitches use pure multiplicative matching thread (never bright linear offset on dark fabrics)
				vec3 scol = contrast_st ? stitch_col : alb * 0.72;
				alb = mix(alb, scol, clamp(st * 0.80, 0.0, 0.80));
				micro_ao *= 1.0 - 0.14 * band * (1.0 - dash) * st_fade;
			}
		}
	}

	// --- Outer vs inner wrong-side vs rounded border rim material behavior
	if (is_inner > 0.01) {
		if (weave_kind == 2) {
			// Silk charmeuse has a matte crepe back side
			rough_eff = mix(rough_eff, 0.82, is_inner);
			spec_mul *= mix(1.0, 0.18, is_inner);
		} else if (weave_kind == 1) {
			// Denim's wrong side shows lighter natural weft threads
			alb = mix(alb, mix(alb, vec3(0.45, 0.48, 0.54), 0.32), is_inner);
		}
		alb *= mix(1.0, 0.80, is_inner);
		sheen_mul *= mix(1.0, 0.65, is_inner);
	}
	if (is_rim > 0.01) {
		// Soft fabric thickness rim at hems, cuffs, necklines and lapels
		alb *= mix(1.0, 0.94, is_rim);
		sheen_mul *= mix(1.0, 1.25, is_rim);
	}

	// Perturb normal safely (clamped slope prevents grazing normal inversion)
	float s2 = su * su + sv * sv;
	if (s2 > 0.36) {
		float sc = 0.60 * inversesqrt(s2);
		su *= sc;
		sv *= sc;
	}
	vec3 Np = normalize(N - su * T - sv * B);
	NORMAL = Np;

	// Re-orthogonalize grain tangent frame to perturbed normal for anisotropic yarn specular in light()
	v_yarn_t = normalize(T - Np * dot(T, Np));
	v_yarn_b = normalize(cross(Np, v_yarn_t));

	// --- Multi-scattering fold richness: deep cloth folds bounce light internally and become slightly more saturated
	float fold_depth = clamp(1.0 - cavity, 0.0, 0.72);
	vec3 rich_alb = pow(max(alb, vec3(0.0005)), vec3(1.0 + fold_depth * 0.18));
	alb = mix(alb, rich_alb, 0.55);
	// Subtle taut-stretch highlight on ridges, kept very gentle so colors stay true
	alb *= (1.0 + 0.05 * clamp(v_sc.x, 0.0, 1.0) + 0.03 * clamp(v_sc.y, 0.0, 1.0)) * micro_ao;

	ALBEDO = alb;
	// Ambient occlusion (affects sky/GI bounce) + controlled direct-light cavity contrast in light()
	AO = cavity * micro_ao;
	v_direct_ao = mix(1.0, cavity, 0.34);
	v_spec_mul = spec_mul;
	v_sheen_mul = sheen_mul;
	v_rough_eff = rough_eff;

	// Built-in IBL/SSR reflections: suppress dielectric grazing glare on matte fabrics (only silk & leather catch crisp studio reflections)
	ROUGHNESS = mix(0.96, rough_eff, clamp(spec * spec_mul * 1.4, 0.0, 1.0));
	SPECULAR = clamp(spec * spec_mul * 0.45, 0.0, 0.45);
}

// Anisotropic GGX microfacet distribution (Burley / Filament) aligned with yarn weft (T) and warp (B)
float d_ggx_aniso(float ndh, float tdh, float bdh, float ax, float ay) {
	float a2 = ax * ay;
	vec3 v = vec3(ay * tdh, ax * bdh, a2 * ndh);
	float v2 = dot(v, v);
	float w2 = a2 / max(v2, 1e-6);
	return a2 * w2 * w2 / PI;
}

float v_smith_ggx(float ndl, float ndv, float r) {
	float a = r * r;
	float a2 = a * a;
	float gv = ndl * sqrt(ndv * ndv * (1.0 - a2) + a2);
	float gl = ndv * sqrt(ndl * ndl * (1.0 - a2) + a2);
	return 0.5 / max(gv + gl, 1e-4);
}

// Energy-conserving cloth BRDF (photometrically matched to skin.gdshader: LIGHT_COLOR carries PI).
void light() {
	vec3 N = normalize(NORMAL);
	vec3 L = normalize(LIGHT);
	vec3 V = normalize(VIEW);
	vec3 HV = L + V;
	vec3 H = HV / max(length(HV), 1e-6);

	float ndl = dot(N, L);
	float ndlc = clamp(ndl, 0.0, 1.0);
	float ndv = clamp(dot(N, V), 1e-3, 1.0);
	float ndh = clamp(dot(N, H), 0.0, 1.0);
	float ldh = clamp(dot(L, H), 0.0, 1.0);

	// 1. Soft wrapped cloth diffuse (velvety fabrics wrap softer than crisp/smooth fabrics), energy-normalized
	float wrap_k = mix(0.14, 0.30, clamp(sheen, 0.0, 1.0));
	float diff_wrap = clamp((ndl + wrap_k) / ((1.0 + wrap_k) * (1.0 + wrap_k * 0.25)), 0.0, 1.0);
	// Subtle grazing Oren-Nayar retro-reflection on rough woven textiles
	float retro = (1.0 - ndv) * 0.08 * v_rough_eff * ndlc;

	// 2. Warm backlit translucency for thin fabrics (chiffon, silk, linen, poplin)
	float view_back = 0.45 + 0.55 * pow(max(clamp(dot(V, -L), 0.0, 1.0), 1e-6), 2.2);
	float through = pow(max(clamp(-ndl, 0.0, 1.0), 1e-6), 1.35) * back * view_back;
	// Godot multiplies DIFFUSE_LIGHT by ALBEDO afterwards; keep trans_tint neutral/lightly warm-shifted to avoid squaring ALBEDO
	vec3 trans_tint = mix(vec3(1.0), vec3(1.08, 1.02, 0.94), 0.55);

	// 3. Estevez & Kulla Charlie microfiber sheen (calibrated, bounded visibility so dark colours stay rich, never chalky)
	float sheen_e = 0.0;
	if (ndlc > 0.0 && sheen * v_sheen_mul > 0.001) {
		float al = max(sheen_rough * sheen_rough, 0.06);
		float sin2h = max(1.0 - ndh * ndh, 1e-4);
		float inv_al = 1.0 / al;
		float dcharlie = (2.0 + inv_al) * pow(sin2h, 0.5 * inv_al) / (2.0 * PI);
		// Bounded Neubelt-Pettineo visibility avoids grazing spikes under bright rim lights
		float vis = 1.0 / (4.0 * max(ndlc + ndv - ndlc * ndv, 0.18));
		float s_w = sheen * v_sheen_mul * 0.42 * dcharlie * vis * ndlc;
		sheen_e = clamp(s_w, 0.0, 0.45);
		float lum_max = max(max(ALBEDO.r, max(ALBEDO.g, ALBEDO.b)), 0.02);
		vec3 hue = ALBEDO / lum_max;
		vec3 sheen_col = mix(vec3(1.0), mix(ALBEDO * 1.35 + vec3(0.04), hue, 0.45), sheen_tint);
		SPECULAR_LIGHT += LIGHT_COLOR * ATTENUATION * sheen_col * s_w * v_direct_ao;
	}

	// Energy-conserving diffuse output (Godot multiplies DIFFUSE_LIGHT by ALBEDO afterwards)
	float diff_scale = (1.0 - sheen_e * 0.40) * v_direct_ao * 1.04;
	DIFFUSE_LIGHT += LIGHT_COLOR * ATTENUATION * ((diff_wrap + retro) * diff_scale + through * trans_tint) / PI;

	// 4. Anisotropic yarn-tangent GGX specular (subtle physical F0 = 0.04; flows along warp/weft grain on silk & twill)
	float s_amt = spec * v_spec_mul;
	if (ndlc > 0.0 && s_amt > 0.005) {
		float r = clamp(v_rough_eff, 0.16, 0.98);
		float a = r * r;
		float an = clamp(aniso, 0.0, 0.85);
		// Silk/satin: tight roughness across yarn, broader along yarn float
		float ax = max(a * (1.0 + an), 0.025);
		float ay = max(a * (1.0 - an * 0.72), 0.015);
		float tdh = dot(v_yarn_t, H);
		float bdh = dot(v_yarn_b, H);
		float D = d_ggx_aniso(ndh, tdh, bdh, ax, ay);
		float Vg = v_smith_ggx(ndlc, ndv, r);
		float f0 = 0.04 * s_amt;
		float F = f0 + (0.04 * s_amt + 0.18 * s_amt * (1.0 - r)) * pow(max(1.0 - ldh, 0.0), 5.0);
		// Satin/silk specular picks up a touch of silk fibroin tint; leather/poplin stays clean neutral
		vec3 spec_tint = mix(vec3(1.0), mix(vec3(1.0), ALBEDO * 1.5 + vec3(0.25), 0.45), an);
		SPECULAR_LIGHT += LIGHT_COLOR * ATTENUATION * spec_tint * (F * D * Vg * ndlc) * v_direct_ao;
	}
}
