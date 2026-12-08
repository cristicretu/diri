#include <metal_stdlib>
using namespace metal;

struct DiriQuad {
    float x, y, w, h;
    float r, g, b, a;
    float border_r, border_g, border_b, border_a;
    float corner_radius;
    float border_width;
    float shadow_blur;
    float kind; // 0 = sdf rect, 1 = r8 glyph, 2 = analytical sdf shadow
    float u0, v0, u1, v1;
    float clip_x, clip_y, clip_w, clip_h;
    float fade_y0, fade_y1, fade_size, fade_ab; // scroll-edge alpha mask (scroll_fade.odin)
};

struct Uniforms {
    float2 viewport;
    float scale;
    float _pad;
};

struct VSOut {
    float4 position [[position]];
    float2 local_pos;
    float2 half_size;
    float2 screen_pos;
    float2 uv;
    float4 color;
    float4 border_color;
    float4 clip_rect;
    float4 fade [[flat]]; // y0, y1, size (0 = off), unused
    float2 fade_k [[flat]]; // top / bottom edge strength 0..1
    float radius;
    float border_width;
    float shadow_blur;
    float kind;
};

// Analytical SDF for a rounded box (Inigo Quilez)
static inline float sd_rounded_box(float2 p, float2 b, float r) {
    float rr = min(r, min(b.x, b.y));
    float2 q = abs(p) - b + float2(rr);
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - rr;
}

// High-precision error function (Abramowitz & Stegun) for exact CSS/Figma Gaussian box shadows
static inline float fast_erf(float x) {
    float s = sign(x);
    float a = abs(x);
    float t = 1.0 / (1.0 + 0.3275911 * a);
    float y = 1.0 - (((((1.061405429 * t - 1.453152027) * t) + 1.421413741) * t - 0.284496736) * t + 0.254829592) * t * exp(-a * a);
    return s * y;
}

vertex VSOut diri_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant DiriQuad *quads [[buffer(0)]],
    constant Uniforms &u [[buffer(1)]]
) {
    DiriQuad q = quads[iid];
    float2 corners[4] = {
        float2(0.0, 0.0),
        float2(1.0, 0.0),
        float2(0.0, 1.0),
        float2(1.0, 1.0)
    };
    float2 c = corners[vid];

    // Kind 0 (SDF rect): +1pt pad for crisp AA edge
    // Kind 1 (Glyph): ZERO pad + exact Retina pixel snap for 1:1 razor-sharp text!
    // Kind 2 (Shadow): expand by shadow_blur * 2.5
    // Kind 3 (RGBA Image): ZERO pad so UV [0..1] maps cleanly to image bounds with rounded SDF clip!
    float2 pos;
    if ((q.kind > 0.5 && q.kind < 1.5) || q.kind > 2.5) {
        float2 base = round(float2(q.x, q.y) * u.scale) / u.scale;
        pos = base + c * float2(q.w, q.h);
    } else {
        float pad = (q.kind > 1.5) ? (q.shadow_blur * 2.5 + 2.0) : 1.0;
        pos = float2(q.x - pad, q.y - pad) + c * float2(q.w + pad * 2.0, q.h + pad * 2.0);
    }
    float2 center = float2(q.x + q.w * 0.5, q.y + q.h * 0.5);

    float2 ndc;
    ndc.x = (pos.x / u.viewport.x) * 2.0 - 1.0;
    ndc.y = 1.0 - (pos.y / u.viewport.y) * 2.0;

    VSOut out;
    out.position = float4(ndc, 0.0, 1.0);
    out.local_pos = pos - center;
    out.half_size = float2(q.w * 0.5, q.h * 0.5);
    out.screen_pos = pos;
    out.uv = mix(float2(q.u0, q.v0), float2(q.u1, q.v1), c);
    out.color = float4(q.r, q.g, q.b, q.a);
    out.border_color = float4(q.border_r, q.border_g, q.border_b, q.border_a);
    out.clip_rect = float4(q.clip_x, q.clip_y, q.clip_w, q.clip_h);
    out.fade = float4(q.fade_y0, q.fade_y1, q.fade_size, 0.0);
    float ab = q.fade_ab;
    out.fade_k = float2(floor(ab / 256.0), fmod(ab, 256.0)) / 255.0;
    out.radius = q.corner_radius;
    out.border_width = q.border_width;
    out.shadow_blur = q.shadow_blur;
    out.kind = q.kind;
    return out;
}

static inline float4 diri_shade(
    VSOut in,
    texture2d<float> atlas,
    sampler samp,
    texture2d<float> img_atlas,
    sampler img_samp,
    texture2d<float> snap_tex
) {
    // Per-quad hardware clip rect
    if (in.clip_rect.z > 0.0 && in.clip_rect.w > 0.0) {
        if (in.screen_pos.x < in.clip_rect.x ||
            in.screen_pos.y < in.clip_rect.y ||
            in.screen_pos.x > in.clip_rect.x + in.clip_rect.z ||
            in.screen_pos.y > in.clip_rect.y + in.clip_rect.w) {
            discard_fragment();
        }
    }

    // Kind 4: Browser snapshot (premultiplied RGBA), shown while an overlay covers a WKWebView
    if (in.kind > 3.5) {
        float d = sd_rounded_box(in.local_pos, in.half_size, in.radius);
        float aa = max(fwidth(d), 0.5);
        float cov = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
        if (cov < 0.002) discard_fragment();
        float4 tex = snap_tex.sample(img_samp, in.uv);
        return tex * (cov * in.color.a);
    }

    // Kind 3: Rounded-corner RGBA Image Preview (async-decoded into 2048x2048 RGBA atlas!)
    if (in.kind > 2.5) {
        float d = sd_rounded_box(in.local_pos, in.half_size, in.radius);
        float aa = max(fwidth(d), 0.5);
        float cov = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
        if (cov < 0.002) discard_fragment();
        float4 tex = img_atlas.sample(img_samp, in.uv);
        float a = tex.a * in.color.a * cov;
        float3 pm = tex.rgb * a;
        if (in.border_width > 0.0 && in.border_color.a > 0.0) {
            float inner_d = d + in.border_width;
            float bmask = smoothstep(-aa * 0.5, aa * 0.5, inner_d) * cov;
            float ba = in.border_color.a * bmask;
            return float4(in.border_color.rgb * ba + pm * (1.0 - ba), ba + a * (1.0 - ba));
        }
        return float4(pm, a);
    }

    // Kind 1: Native Apple CoreGraphics smoothed R8 glyph (4-phase subpixel positioned)
    if (in.kind > 0.5 && in.kind < 1.5) {
        float cov = atlas.sample(samp, in.uv).r;
        if (cov < 0.002) discard_fragment();
        // Light mode: pure CoreGraphics coverage (gamma 1.0);
        // Dark mode: smooth optical lift down to 0.80 to match CoreGraphics light-on-dark stem dilation
        // and counteract sRGB-space BGRA8Unorm blending without bloating light-mode dark ink.
        float lum = dot(in.color.rgb, float3(0.2126, 0.7152, 0.0722));
        float dark_t = smoothstep(0.20, 0.82, lum);
        float gamma = mix(1.0, 0.80, dark_t);
        float a = pow(cov, gamma) * in.color.a;
        return float4(in.color.rgb * a, a);
    }

    // Kind 2: True analytical Gaussian box shadow (0.5 * erfc(d / (sigma * sqrt(2))))
    if (in.kind > 1.5 && in.kind < 2.5) {
        float d = sd_rounded_box(in.local_pos, in.half_size, in.radius);
        float sigma = max(in.shadow_blur * 0.5, 0.5);
        float alpha = in.color.a * 0.5 * (1.0 - fast_erf(d / (sigma * 1.41421356)));
        if (alpha < 0.0015) discard_fragment();
        return float4(in.color.rgb * alpha, alpha);
    }

    // Kind 0: Crisp anti-aliased SDF rounded rect + optional hairline border
    float d = sd_rounded_box(in.local_pos, in.half_size, in.radius);
    float aa = max(fwidth(d), 0.5);
    float fill_cov = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
    if (fill_cov < 0.002) discard_fragment();

    float4 col = float4(in.color.rgb, in.color.a * fill_cov);
    if (in.border_width > 0.0 && in.border_color.a > 0.0) {
        float inner_d = d + in.border_width;
        float border_mask = smoothstep(-aa * 0.5, aa * 0.5, inner_d) * fill_cov;
        float ba = in.border_color.a * border_mask;
        // Premultiplied alpha-over blend of border onto fill
        float3 fill_pm = col.rgb * col.a;
        float3 border_pm = in.border_color.rgb * ba;
        float out_a = ba + col.a * (1.0 - ba);
        return float4(border_pm + fill_pm * (1.0 - ba), out_a);
    }
    return float4(col.rgb * col.a, col.a);
}

// Scroll-edge mask (Fluid Functionalism scroll-fade): content dissolves linearly toward an edge
// with more to scroll, edge alpha = 1 - strength, reaching full opacity `size` points in.
// Premultiplied output, so scaling all four channels fades over any backdrop, glass included.
fragment float4 diri_fs(
    VSOut in [[stage_in]],
    texture2d<float> atlas [[texture(0)]],
    sampler samp [[sampler(0)]],
    texture2d<float> img_atlas [[texture(1)]],
    sampler img_samp [[sampler(1)]],
    texture2d<float> snap_tex [[texture(2)]]
) {
    float4 c = diri_shade(in, atlas, samp, img_atlas, img_samp, snap_tex);
    if (in.fade.z > 0.0) {
        float y = in.screen_pos.y;
        float t0 = saturate((y - in.fade.x) / in.fade.z);
        float t1 = saturate((in.fade.y - y) / in.fade.z);
        c *= (1.0 - in.fade_k.x * (1.0 - t0)) * (1.0 - in.fade_k.y * (1.0 - t1));
    }
    return c;
}
