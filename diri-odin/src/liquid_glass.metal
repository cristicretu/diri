// Pure single-pass Metal Liquid Glass shader (glass_bridge.m, glass_experiment.odin).
//
// Zero AppKit views, zero CATransactions, zero CPU-GPU sync barriers.
// Captures the real scene behind each glass surface into a tiny 0.5x-logical private texture
// (~1 MB), builds a smooth 0.25x-logical Gaussian blur (~0.26 MB), and renders Liquid Glass
// directly in-place inside the single main Metal render pass in exact painter's order:
//   - Continuous SDF perimeter lens refraction + subtle chromatic rim dispersion
//   - Directional Fresnel specular bevel + soft top catchlight
//   - Mode-calibrated Regular / Clear / Frosted (VEV) / Sidebar body tint + optional custom tint
//   - Analytical Gaussian contact shadow seamlessly fused outside the rounded shape
#include <metal_stdlib>
using namespace metal;

struct LGlassDownU {
    float2 src_texel; // 1 / (snap_w, snap_h)
    float2 uv_scale;  // used_snap_size / alloc_snap_size
};

struct LGlassAxisU {
    float2 step;     // (1/w, 0) for H, (0, 1/h) for V
    float2 uv_min;   // active scissor min UV (prevents reading outside scissored region)
    float2 uv_max;   // active scissor max UV
    float  scale;    // blur spread multiplier
    float  pad_;
};

// Matches LGlassSurfU in glass_bridge.m (all 4-byte floats, logical points).
struct LGlassSurfU {
    float vp_w, vp_h;
    float rect_x, rect_y, rect_w, rect_h;
    float snap_w, snap_h;       // logical dimensions covered by snap_tex (tex_w * 2, tex_h * 2)
    float blur_w, blur_h;       // logical dimensions covered by blur_tex (tex_w * 4, tex_h * 4)
    float used_w, used_h;       // active logical window bounds for UV clamping
    float radius;
    float alpha;
    float tint_r, tint_g, tint_b, tint_a;
    float kind;                 // 0 = Regular, 1 = Clear, 2 = Frosted (VEV), 3 = Sidebar
    float dark_mode;
    float shadow_pad;           // outer quad expansion in logical points for contact shadow
    float interactive;          // 1.0 when surface reacts to pointer proximity
    float mouse_x, mouse_y;     // live logical pointer position
    float mouse_active;         // 1.0 when pointer is active inside window
    float pad_;
};

struct LGlassPassOut {
    float4 position [[position]];
    float2 uv;
};

vertex LGlassPassOut lglass_pass_vs(uint vid [[vertex_id]]) {
    float2 c = float2(vid & 1, vid >> 1);
    LGlassPassOut o;
    o.position = float4(c.x * 2.0 - 1.0, 1.0 - c.y * 2.0, 0.0, 1.0);
    o.uv = c;
    return o;
}

constexpr sampler lglass_smp(filter::linear, address::clamp_to_edge);

// 2x tent/box downsample (4 bilinear fetches = smooth 4x4 pre-filter, kills 1px text shimmer).
fragment float4 lglass_down_fs(
    LGlassPassOut in [[stage_in]],
    constant LGlassDownU &u [[buffer(0)]],
    texture2d<float> src [[texture(0)]]
) {
    float2 uv = min(in.uv * u.uv_scale, u.uv_scale - u.src_texel * 0.5);
    float2 o = u.src_texel * 0.5;
    float4 c = src.sample(lglass_smp, uv + float2(-o.x, -o.y))
             + src.sample(lglass_smp, uv + float2( o.x, -o.y))
             + src.sample(lglass_smp, uv + float2(-o.x,  o.y))
             + src.sample(lglass_smp, uv + float2( o.x,  o.y));
    return c * 0.25;
}

// Separable 13-texel Gaussian (7 bilinear taps per axis) on 0.25x-logical texture -> creamy ~12pt
// Apple optical blur in ~0.04 ms GPU.
constant float LG_W0 = 0.1964825;
constant float LG_W[3] = { 0.2969069, 0.0944704, 0.0103814 };
constant float LG_O[3] = { 1.4117647, 3.2941176, 5.1764706 };

fragment float4 lglass_blur_fs(
    LGlassPassOut in [[stage_in]],
    constant LGlassAxisU &u [[buffer(0)]],
    texture2d<float> src [[texture(0)]]
) {
    float2 half_t = abs(u.step) * 0.5;
    float2 min_uv = u.uv_min + half_t;
    float2 max_uv = max(u.uv_max - half_t, min_uv);
    float2 uv = clamp(in.position.xy / float2(src.get_width(), src.get_height()), min_uv, max_uv);
    float4 acc = src.sample(lglass_smp, uv) * LG_W0;
    float2 d = u.step * u.scale;
    for (int i = 0; i < 3; i++) {
        float2 off = d * LG_O[i];
        float2 p1 = clamp(uv + off, min_uv, max_uv);
        float2 p2 = clamp(uv - off, min_uv, max_uv);
        acc += (src.sample(lglass_smp, p1) + src.sample(lglass_smp, p2)) * LG_W[i];
    }
    return acc;
}

struct LGlassSurfOut {
    float4 position [[position]];
    float2 screen_pos;
    float2 local_pos;
};

vertex LGlassSurfOut lglass_surface_vs(uint vid [[vertex_id]], constant LGlassSurfU &u [[buffer(0)]]) {
    float2 c = float2(vid & 1, vid >> 1);
    float pad = u.shadow_pad;
    float2 r0 = float2(u.rect_x - pad, u.rect_y - pad);
    float2 rsz = float2(u.rect_w + pad * 2.0, u.rect_h + pad * 2.0);
    float2 pos = r0 + c * rsz;
    float2 center = float2(u.rect_x + u.rect_w * 0.5, u.rect_y + u.rect_h * 0.5);
    LGlassSurfOut o;
    o.position = float4((pos.x / u.vp_w) * 2.0 - 1.0, 1.0 - (pos.y / u.vp_h) * 2.0, 0.0, 1.0);
    o.screen_pos = pos;
    o.local_pos = pos - center;
    return o;
}

static inline float lg_sd_rbox(float2 p, float2 b, float r) {
    float rr = min(r, min(b.x, b.y));
    float2 q = abs(p) - b + float2(rr);
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - rr;
}

// Analytical outward unit normal of sd_rounded_box (exact everywhere, zero finite-diff noise).
static inline float2 lg_rbox_normal(float2 p, float2 b, float r) {
    float rr = min(r, min(b.x, b.y));
    float2 s = float2(p.x >= 0.0 ? 1.0 : -1.0, p.y >= 0.0 ? 1.0 : -1.0);
    float2 q = abs(p) - b + float2(rr);
    if (q.x > 0.0 && q.y > 0.0) {
        return s * normalize(q);
    }
    // Smooth blend near the corner-edge diagonal so lens refraction never shows a hard crease.
    float2 g = (q.x > q.y) ? float2(s.x, 0.0) : float2(0.0, s.y);
    float2 corner_dir = normalize(max(q, float2(0.0)) + float2(1e-4));
    float diag_blend = smoothstep(4.0, 0.0, abs(q.x - q.y));
    return normalize(mix(g, s * corner_dir, diag_blend * 0.35));
}

static inline float3 lg_saturate_rgb(float3 rgb, float sat) {
    float lum = dot(rgb, float3(0.2126, 0.7152, 0.0722));
    return saturate(mix(float3(lum), rgb, sat));
}

static inline float lg_dither(float2 p) {
    return (fract(52.9829189 * fract(dot(p, float2(0.06711056, 0.00583715)))) - 0.5) / 255.0;
}

fragment float4 lglass_surface_fs(
    LGlassSurfOut in [[stage_in]],
    constant LGlassSurfU &u [[buffer(0)]],
    texture2d<float> snap_tex [[texture(0)]],
    texture2d<float> blur_tex [[texture(1)]]
) {
    float2 hs = float2(u.rect_w * 0.5, u.rect_h * 0.5);
    float rad = min(u.radius, min(hs.x, hs.y));
    float d = lg_sd_rbox(in.local_pos, hs, rad);
    float aa = max(fwidth(d), 0.5);
    float cov = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);

    bool is_clear = (u.kind > 0.5 && u.kind < 1.5);
    bool is_vev   = (u.kind > 1.5 && u.kind < 2.5);
    bool is_sb    = (u.kind > 2.5);
    bool dark     = (u.dark_mode > 0.5);

    // 1. Crisp two-layer Gaussian shadow (tight contact + subtle lift) matching Diri's native
    // elevation without spilling a heavy smudge over the bar below the composer.
    float sh_a = 0.0;
    if (u.shadow_pad > 1.0 && d > -1.0) {
        float2 c_p = in.local_pos - float2(0.0, 1.0);
        float  c_d = max(lg_sd_rbox(c_p, hs, rad), 0.0);
        float  c_t = c_d / 3.5;
        float  c_a = (dark ? 0.14 : 0.045) * exp(-c_t * c_t);

        float2 l_p = in.local_pos - float2(0.0, is_sb ? 2.0 : 3.0);
        float  l_d = max(lg_sd_rbox(l_p, hs, rad), 0.0);
        float  l_r = is_sb ? 6.5 : 8.5;
        float  l_t = l_d / l_r;
        float  l_base = dark ? (is_clear ? 0.12 : 0.16) : (is_clear ? 0.045 : 0.065);
        float  l_a = l_base * exp(-l_t * l_t) * smoothstep(u.shadow_pad, l_r * 0.5, l_d);

        sh_a = saturate(c_a + l_a) * (1.0 - cov) * u.alpha;
    }

    if (cov < 0.002) {
        if (sh_a < 0.0015) discard_fragment();
        return float4(0.0, 0.0, 0.0, sh_a);
    }

    // 2. Backdrop sampling with monotonic convex-bezel refraction (bounded slope -> zero streaking).
    float2 n = lg_rbox_normal(in.local_pos, hs, rad);
    float edge_depth = max(-d, 0.0);
    float rim_w = clamp(min(hs.x, hs.y) * 0.34, 6.5, 15.0);
    float rim_t = smoothstep(rim_w, 0.0, edge_depth); // 0 in interior, 1 right at perimeter
    float lens_curve = rim_t * rim_t;

    // Cap displacement relative to rim_w so d(p_ref)/d(edge_depth) stays strictly positive everywhere.
    float max_refract = rim_w * 0.24;
    float refract_pt = is_vev ? 0.0 : min(is_clear ? 4.4 : 3.2, max_refract);
    float2 disp_pt = -n * (refract_pt * lens_curve);

    float2 snap_sz = max(float2(u.snap_w, u.snap_h), float2(1.0));
    float2 blur_sz = max(float2(u.blur_w, u.blur_h), float2(1.0));
    float2 max_pt  = max(float2(u.used_w - 1.0, u.used_h - 1.0), float2(1.0));

    float2 p_ref = clamp(in.screen_pos + disp_pt, float2(1.0), max_pt);
    float2 uv_blur = p_ref / blur_sz;
    float4 blurred = blur_tex.sample(lglass_smp, uv_blur);

    float3 back_rgb;
    float  back_a;
    if (!is_vev) {
        // Subtle optical dispersion + soft lens edge right at the curved glass bevel.
        float disp_px = (is_clear ? 0.85 : 0.50) * lens_curve;
        float2 p_r = clamp(p_ref - n * disp_px, float2(1.0), max_pt);
        float2 p_b = clamp(p_ref + n * disp_px, float2(1.0), max_pt);
        float4 s_r = snap_tex.sample(lglass_smp, p_r / snap_sz);
        float4 s_g = snap_tex.sample(lglass_smp, p_ref / snap_sz);
        float4 s_b = snap_tex.sample(lglass_smp, p_b / snap_sz);
        float3 sharp_ref = float3(s_r.r, s_g.g, s_b.b);
        float  sharp_a   = s_g.a;

        // Interior stays creamy frosted (legible text on top); outermost bezel bends ambient color.
        float edge_sharp = (is_clear ? 0.36 : 0.20) * lens_curve;
        float3 blur_rgb = blurred.rgb / max(blurred.a, 0.001);
        float3 ref_rgb  = sharp_ref / max(sharp_a, 0.001);
        back_rgb = mix(blur_rgb, ref_rgb, edge_sharp);
        back_a   = mix(blurred.a, sharp_a, edge_sharp);
    } else {
        back_rgb = blurred.rgb / max(blurred.a, 0.001);
        back_a   = blurred.a;
    }

    // Gentle optical saturation lift so colors refracting behind glass stay vivid, never muddy.
    float sat = is_vev ? 1.06 : (dark ? 1.24 : 1.16);
    back_rgb = lg_saturate_rgb(back_rgb, sat);

    // Coarse content-aware backdrop luminance from 0.25x blur_tex (2 wide bilinear taps + center,
    // guaranteed inside the 64pt-padded blur scissor, zero extra passes).
    float2 lum_p1 = clamp(in.screen_pos + float2(-16.0, -10.0), float2(1.0), max_pt);
    float2 lum_p2 = clamp(in.screen_pos + float2( 16.0,  10.0), float2(1.0), max_pt);
    float4 lb1 = blur_tex.sample(lglass_smp, lum_p1 / blur_sz);
    float4 lb2 = blur_tex.sample(lglass_smp, lum_p2 / blur_sz);
    float3 b0_rgb = blurred.rgb / max(blurred.a, 0.001);
    float3 b1_rgb = lb1.rgb / max(lb1.a, 0.001);
    float3 b2_rgb = lb2.rgb / max(lb2.a, 0.001);
    float3 lum_rgb = b0_rgb * 0.5 + (b1_rgb + b2_rgb) * 0.25;
    float backdrop_lum = dot(lum_rgb, float3(0.2126, 0.7152, 0.0722));

    // 3. Mode-calibrated Liquid Glass body tint (dark smoked vs. light frosted milk-glass).
    float3 base_tint;
    float  base_tint_a;
    if (dark) {
        if (is_clear) {
            base_tint   = float3(0.105, 0.11, 0.125);
            base_tint_a = 0.22;
        } else if (is_vev) {
            base_tint   = float3(0.11, 0.115, 0.125);
            base_tint_a = 0.56;
        } else if (is_sb) {
            base_tint   = float3(0.095, 0.10, 0.112);
            base_tint_a = 0.46;
        } else {
            // Regular Liquid Glass (dark)
            base_tint   = float3(0.105, 0.11, 0.122);
            base_tint_a = 0.46;
        }
        // Boost smoked tint over bright content behind dark glass; 0 change over empty dark canvas.
        float dark_adapt = smoothstep(0.18, 0.72, backdrop_lum);
        base_tint_a = saturate(base_tint_a + 0.14 * dark_adapt);
    } else {
        if (is_clear) {
            base_tint   = float3(0.98, 0.985, 1.0);
            base_tint_a = 0.28;
        } else if (is_vev) {
            base_tint   = float3(0.96, 0.965, 0.975);
            base_tint_a = 0.64;
        } else if (is_sb) {
            base_tint   = float3(0.965, 0.97, 0.98);
            base_tint_a = 0.54;
        } else {
            // Regular Liquid Glass (light)
            base_tint   = float3(0.975, 0.98, 0.99);
            base_tint_a = 0.54;
        }
        // Boost frosted milk-glass over dark content behind light glass; 0 change over clean canvas.
        float light_adapt = smoothstep(0.75, 0.20, backdrop_lum);
        base_tint_a = saturate(base_tint_a + 0.10 * light_adapt);
    }

    float3 rgb = mix(back_rgb, base_tint, base_tint_a);

    // Optional caller tint (e.g., high-contrast smoked/frosted selection action pill).
    if (u.tint_a > 0.001) {
        rgb = mix(rgb, float3(u.tint_r, u.tint_g, u.tint_b), saturate(u.tint_a * 0.72));
    }

    // 4. Directional Fresnel specular bevel + soft top optical sheen + pointer-reactive catchlight.
    float2 light_dir = normalize(float2(-0.50, -0.86));
    float ndl = dot(n, light_dir);
    // Primary top-left specular + subtle opposite bottom-right catchlight.
    float spec_dir = saturate(ndl * 0.75 + 0.35) * 0.78 + saturate(-ndl * 0.65 + 0.15) * 0.30;

    float outer_rim = smoothstep(1.6, 0.0, edge_depth) * cov;
    float inner_sheen = smoothstep(6.0, 0.0, edge_depth) * saturate(-n.y * 0.75 + 0.25) * cov;

    // Pointer-reactive grazing bevel catchlight (interactive surfaces only, strictly on the rim).
    float catchlight = 0.0;
    if (!is_vev && u.interactive > 0.5 && u.mouse_active > 0.5) {
        float2 center = float2(u.rect_x + hs.x, u.rect_y + hs.y);
        float2 m_local = float2(u.mouse_x, u.mouse_y) - center;
        float m_sd = lg_sd_rbox(m_local, hs, rad);
        float dist_to_rect = max(m_sd, 0.0);
        if (dist_to_rect < 120.0) {
            float prox = smoothstep(120.0, 0.0, dist_to_rect);
            float2 to_m = m_local - in.local_pos;
            float to_m_len = length(to_m);
            float excess_d = max(to_m_len - dist_to_rect, 0.0);
            float sigma = clamp(min(u.rect_w, u.rect_h) * 0.85, 36.0, 68.0);
            float edge_falloff = exp(-0.5 * (excess_d / sigma) * (excess_d / sigma));
            float facing = (to_m_len > 1e-3) ? saturate(dot(n, to_m / to_m_len) * 0.5 + 0.5) : 1.0;
            float dir_w = mix(1.0, 0.35 + 0.65 * facing, smoothstep(0.0, 12.0, m_sd));
            catchlight = prox * edge_falloff * dir_w;
        }
    }

    if (!is_vev) {
        float rim_str   = dark ? (is_clear ? 0.34 : 0.26) : (is_clear ? 0.72 : 0.62);
        float sheen_str = dark ? (is_clear ? 0.09 : 0.065) : (is_clear ? 0.18 : 0.14);
        float catch_sheen = smoothstep(5.5, 0.0, edge_depth) * cov;
        float catch_rim_str   = dark ? (is_clear ? 0.22 : 0.19) : (is_clear ? 0.30 : 0.28);
        float catch_sheen_str = dark ? (is_clear ? 0.048 : 0.040) : (is_clear ? 0.18 : 0.16);
        float spec_lift = outer_rim * (rim_str * spec_dir + catch_rim_str * catchlight)
                        + inner_sheen * sheen_str
                        + catch_sheen * catch_sheen_str * catchlight;
        rgb = mix(rgb, float3(1.0), saturate(spec_lift));

        // Crisp 1px outer contact edge in light mode so glass reads cleanly over white backgrounds,
        // framing the pure-white inner bevel glint just inside the hairline.
        if (!dark) {
            float contact = smoothstep(1.1, 0.0, edge_depth) * cov;
            rgb = mix(rgb, float3(0.0), contact * 0.085);
        }
    } else {
        float b_str = dark ? 0.12 : 0.09;
        rgb = mix(rgb, dark ? float3(1.0) : float3(0.0), outer_rim * b_str);
    }

    rgb = saturate(rgb + lg_dither(in.screen_pos));

    // Preserve behind-window macOS translucency on the floating sidebar; opaque glass elsewhere so
    // it cleanly replaces unblurred pixels behind it without double-blending text.
    float body_a = is_sb ? clamp(mix(back_a, 1.0, 0.35), 0.76, 0.95) : 1.0;
    float out_a = cov * u.alpha * body_a;

    // Composite glass body over the soft outer shadow at the anti-aliased edge.
    float3 pm = rgb * out_a;
    float final_a = out_a + sh_a * (1.0 - out_a);
    return float4(pm, final_a);
}
