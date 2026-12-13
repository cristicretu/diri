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


// ── Screensaver rim (kind 13) ───────────────────────────────────────────────
// The welcome wave's rim (wave.metal): its "colorful" palette in Oklab, flowing along the window's
// edge in a soft band with a white hairline on the very edge.
constant float3 ss_pal[7] = {
    float3(0.8597, 0.0043, 0.1727), float3(0.7967, -0.0461, -0.0999), float3(0.5886, 0.1866, -0.1896),
    float3(0.6875, 0.1765, -0.0154), float3(0.8215, 0.0669, 0.0947), float3(0.7398, 0.0231, -0.1346),
    float3(0.8365, -0.0750, -0.0515),
};
static inline float3 ss_palette(float v) {
    float x = fract(v) * 7.0;
    int i = min(int(x), 6);
    int j = i == 6 ? 0 : i + 1;
    float m = fract(x);
    return mix(ss_pal[i], ss_pal[j], m * m * (3.0 - 2.0 * m));
}
static inline float3 ss_oklab_srgb(float3 c) {
    float l = c.x + 0.3963377774 * c.y + 0.2158037573 * c.z;
    float m = c.x - 0.1055613458 * c.y - 0.0638541728 * c.z;
    float s = c.x - 0.0894841775 * c.y - 1.2914855480 * c.z;
    l = l * l * l; m = m * m * m; s = s * s * s;
    float3 lin = saturate(float3(
         4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
        -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
        -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s));
    return select(1.055 * pow(lin, float3(1.0 / 2.4)) - 0.055, 12.92 * lin, lin <= float3(0.0031308));
}
// How deep p (from the centre) is inside a rounded window, and how far along its edge, as
// wave.metal's edge_at measures them for points near the edge.
static inline float2 ss_edge(float2 p, float2 hs, float r) {
    float ex = max(hs.x - r, 0.0), ey = max(hs.y - r, 0.0), arc = 0.5 * 3.14159265 * r;
    float quarter = ex + arc + ey;
    float2 from = hs - abs(p);
    float depth, s;
    float2 q = r - from;
    if (q.x > 0.0 && q.y > 0.0) { // in a corner's arc
        depth = r - length(q);
        s = ex + atan2(q.x, q.y) / (0.5 * 3.14159265) * arc;
    } else if (from.x < from.y) { // a side
        depth = from.x;
        s = quarter - abs(p.y);
    } else { // the top or bottom
        depth = from.y;
        s = abs(p.x);
    }
    float along;
    if (p.x >= 0.0) along = p.y < 0.0 ? s : 2.0 * quarter - s;
    else along = p.y >= 0.0 ? 2.0 * quarter + s : 4.0 * quarter - s;
    return float2(depth, along);
}

// ── Theme editor (themes.odin / theme_editor.odin) ──────────────────────────
// OKLCH -> sRGB with chroma reduced (bisection) until it fits sRGB, matching oklch_color on the CPU.
static inline float3 diri_oklab_to_lin(float L, float a, float b) {
    float l_ = L + 0.3963377774 * a + 0.2158037573 * b;
    float m_ = L - 0.1055613458 * a - 0.0638541728 * b;
    float s_ = L - 0.0894841775 * a - 1.2914855480 * b;
    float l = l_ * l_ * l_, m = m_ * m_ * m_, s = s_ * s_ * s_;
    return float3(
         4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
        -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
        -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s);
}
static inline bool diri_in_gamut(float3 v) {
    return all(v >= float3(-0.0005)) && all(v <= float3(1.0005));
}
static inline float3 diri_oklch_srgb(float L, float C, float h) {
    float ca = cos(h), sa = sin(h);
    float3 lin = diri_oklab_to_lin(L, C * ca, C * sa);
    if (!diri_in_gamut(lin)) {
        float lo = 0.0, hi = C;
        for (int i = 0; i < 10; i++) {
            float mid = (lo + hi) * 0.5;
            if (diri_in_gamut(diri_oklab_to_lin(L, mid * ca, mid * sa))) lo = mid; else hi = mid;
        }
        lin = diri_oklab_to_lin(L, lo * ca, lo * sa);
    }
    lin = saturate(lin);
    return select(1.055 * pow(lin, float3(1.0 / 2.4)) - 0.055, 12.92 * lin, lin <= float3(0.0031308));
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
        // A hair past the half pixel, so letters of one word never round to different sides of it.
        float2 base = floor(float2(q.x, q.y) * u.scale + 0.502) / u.scale;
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
    texture2d<float> snap_tex,
    texture2d<float> video_tex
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

    // Kind 12: Hardware-decoded AVPlayer video frame (BGRA8Unorm) with rounded SDF clip + border
    if (in.kind > 11.5 && in.kind < 12.5) {
        float d = sd_rounded_box(in.local_pos, in.half_size, in.radius);
        float aa = max(fwidth(d), 0.5);
        float cov = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
        if (cov < 0.002) discard_fragment();
        float4 tex = video_tex.sample(img_samp, in.uv);
        float a = in.color.a * cov;
        float3 pm = tex.rgb * a;
        if (in.border_width > 0.0 && in.border_color.a > 0.0) {
            float inner_d = d + in.border_width;
            float bmask = smoothstep(-aa * 0.5, aa * 0.5, inner_d) * cov;
            float ba = in.border_color.a * bmask;
            return float4(in.border_color.rgb * ba + pm * (1.0 - ba), ba + a * (1.0 - ba));
        }
        return float4(pm, a);
    }

    // Kind 9: theme canvas field. x = hue 0..360, y = chroma (uv.y at the top) .. 0, lightness uv.x.
    if (in.kind > 8.5 && in.kind < 9.5) {
        float d = sd_rounded_box(in.local_pos, in.half_size, in.radius);
        float aa = max(fwidth(d), 0.5);
        float cov = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
        if (cov < 0.002) discard_fragment();
        float2 t = saturate((in.local_pos + in.half_size) / max(in.half_size * 2.0, float2(1.0)));
        float3 rgb = diri_oklch_srgb(in.uv.x, (1.0 - t.y) * in.uv.y, t.x * 6.28318531);
        float a = in.color.a * cov;
        return float4(rgb * a, a);
    }

    // Kind 10: sine stroke (intensity slider). uv.x = amplitude, uv.y = wavelength, border_width =
    // stroke; the wave is anchored at the quad's right edge so it always meets the thumb at zero.
    if (in.kind > 9.5 && in.kind < 10.5) {
        float k = 6.28318531 / max(in.uv.y, 1.0);
        float xr = in.local_pos.x - in.half_size.x;
        float y = in.uv.x * sin(k * xr);
        float slope = in.uv.x * k * cos(k * xr);
        float d = abs(in.local_pos.y - y) / sqrt(1.0 + slope * slope) - in.border_width * 0.5;
        float aa = max(fwidth(in.local_pos.y), 0.5);
        float cov = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
        if (cov < 0.002) discard_fragment();
        float a = in.color.a * cov;
        return float4(in.color.rgb * a, a);
    }

    // Kind 11: film grain (theme_harmony.odin). Static integer-hash noise, triangular -1..1.
    // uv.x = strength, uv.y = cell size in points (0 = one device pixel, retina-exact).
    // shadow_blur > 0 = overlay: light and dark specks over whatever is below; else the fill colour
    // itself is speckled (the grain slider's track).
    if (in.kind > 10.5 && in.kind < 11.5) {
        float d = sd_rounded_box(in.local_pos, in.half_size, in.radius);
        float aa = max(fwidth(d), 0.5);
        float cov = in.radius > 0.0 ? 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d) : 1.0;
        if (cov < 0.002) discard_fragment();
        float2 cell = in.uv.y > 0.0 ? floor(in.screen_pos / in.uv.y) : floor(in.position.xy);
        uint2 q = uint2(int2(cell) + int2(32768));
        uint h = q.x * 1597334677u ^ q.y * 3812015801u;
        h = (h ^ (h >> 16)) * 0x45d9f3bu;
        h ^= h >> 16;
        uint h2 = h * 0x2c1b3c6du;
        h2 ^= h2 >> 15;
        float n = float(h & 0xffffu) * (1.0 / 65535.0) + float(h2 >> 16) * (1.0 / 65535.0) - 1.0;
        if (in.shadow_blur > 0.0) {
            float a = abs(n) * in.uv.x * cov * in.color.a;
            float c = n > 0.0 ? 1.0 : 0.0;
            return float4(c * a, c * a, c * a, a);
        }
        float3 rgb = saturate(in.color.rgb + n * in.uv.x);
        float a = in.color.a * cov;
        return float4(rgb * a, a);
    }

    // Kind 13: one bounce of the screensaver (screensaver.odin) lighting the window's edge. The rim
    // runs out both ways from where the mark hit and fades; a corner hit runs it all the way round.
    // uv.x = where it hit, along the edge; uv.y = seconds since; border_width = window corner radius;
    // shadow_blur = seconds since the screensaver came on (the colours' flow); border_color.r = 1
    // for a corner.
    if (in.kind > 12.5 && in.kind < 13.5) {
        float2 hs = in.half_size;
        float2 e = ss_edge(in.local_pos, hs, in.border_width);
        float inset = max(e.x, 0.0);
        if (inset > 44.0) discard_fragment();
        float around = 4.0 * (max(hs.x - in.border_width, 0.0) + max(hs.y - in.border_width, 0.0) + 0.5 * 3.14159265 * in.border_width);
        float age = in.uv.y, t = in.shadow_blur;
        bool ring = in.border_color.r > 0.5;
        float ds = e.y - in.uv.x;
        ds = abs(ds - around * floor(ds / around + 0.5));
        float front = age * (ring ? 1400.0 : 700.0);
        float reached = 1.0 - smoothstep(front - 60.0, front + 60.0, ds);
        float life = ring ? 2.6 : 1.8;
        float fade = exp(-age / (life * 0.45)) * (1.0 - smoothstep(life * 0.8, life, age));
        float spot = exp(-ds * ds / (140.0 * 140.0)) * exp(-age / 0.35); // brightest where it hit
        float strength = saturate(reached * fade * (ring ? 0.9 : 0.75) + spot * 0.5) * in.color.a;
        // Uneven like the wave's rim: a few slow swells along the edge, drifting.
        // Whole numbers of swells around, so there is no seam where `along` wraps.
        float turn = e.y / around * 6.28318531;
        float n1 = round(around * 0.011 / 6.28318531), n2 = round(around * 0.0047 / 6.28318531);
        float swell = 0.5 + 0.5 * sin(turn * n1 + t * 0.7) * cos(turn * n2 - t * 0.45 + 1.3);
        float width = 16.0 * (0.7 + 0.9 * swell) * (1.0 + 0.5 * spot);
        float hk = inset / width;
        float rim = exp(-hk * hk) * strength;
        float line = (1.0 - smoothstep(0.75, 1.5, inset)) * strength;
        float shimmer = 0.5 + 0.5 * sin(t * 3.4 - e.y / around * 4.0 * 3.14159265);
        float cycles = max(1.0, round(around / 1400.0)); // about a colour every 200 pt, seamless all the way round
        float3 lab = ss_palette(e.y / around * cycles + t * 0.12 + inset * 0.0012);
        lab.yz *= 1.1;
        float3 rgb = ss_oklab_srgb(lab);
        float3 hc = mix(rgb, float3(1.0), 0.95 * (0.5 + 0.5 * shimmer));
        float a = 1.0 - (1.0 - rim) * (1.0 - line);
        if (a < 0.002) discard_fragment();
        float3 pm = rgb * rim * (1.0 - line) + hc * line;
        return float4(pm, a);
    }

    // Kind 14: an alpha mask from the image atlas, tinted with color (the screensaver's mark).
    if (in.kind > 13.5 && in.kind < 14.5) {
        float m = img_atlas.sample(img_samp, in.uv).a;
        float a = m * in.color.a;
        if (a < 0.002) discard_fragment();
        return float4(in.color.rgb * a, a);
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
    texture2d<float> snap_tex [[texture(2)]],
    texture2d<float> video_tex [[texture(3)]]
) {
    float4 c = diri_shade(in, atlas, samp, img_atlas, img_samp, snap_tex, video_tex);
    if (in.fade.z > 0.0) {
        float y = in.screen_pos.y;
        float t0 = saturate((y - in.fade.x) / in.fade.z);
        float t1 = saturate((in.fade.y - y) / in.fade.z);
        c *= (1.0 - in.fade_k.x * (1.0 - t0)) * (1.0 - in.fade_k.y * (1.0 - t1));
    }
    return c;
}
