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

// Archived rows crumbling (archive_dissolve.odin). Quads iid in [q0, q1) belong to one row; its
// mask eats it from the right. rect = the row (points); p = q0, q1, progress 0..1, seed.
#define DIRI_DISSOLVE_MAX 16
struct Dissolve {
    float4 rect;
    float4 p;
};

struct Uniforms {
    float2 viewport;
    float scale;
    float dissolve_n; // rows dissolving this frame; 0 = one compare per vertex
    float2 origin;    // logical-point offset for offscreen strip renders (0,0 on main target)
    float2 sharp_fade; // (y_start, ramp_h): main-pass sharp-chat cutoff into bottom blur (<= 0 = off)
    float4 sharp_fade_top; // (y_end, ramp_h, retina, 0): main-pass sharp-chat cutoff into top header blur (<= 0 = off);
                           // retina = 1 when the glyph atlas backing scale >= 1.5, for glyph_ink
    float4 ember;     // the colour at the dissolve's front, straight alpha
    Dissolve dissolve[DIRI_DISSOLVE_MAX];
};

struct VSOut {
    float4 position [[position]];
    float2 local_pos;
    float2 half_size;
    float2 screen_pos;
    float2 uv;
    float4 uv_bounds [[flat]];
    float4 color;
    float4 border_color;
    float4 clip_rect;
    float4 fade [[flat]]; // y0, y1, size (0 = off), unused
    float2 fade_k [[flat]]; // top / bottom edge strength 0..1
    float radius;
    float border_width;
    float shadow_blur;
    float kind;
    float4 dis_rect [[flat]]; // archive dissolve: the row (z = 0: none)
    float4 dis_p [[flat]];    // progress, seed, light-ink share (glyph_ink), 0
    float4 dis_ember [[flat]];
    float2 sharp_fade [[flat]]; // composer blur sharp-chat cutoff: (y_start, ramp_h)
    float2 sharp_fade_top [[flat]]; // top header blur sharp-chat cutoff: (y_end, ramp_h)
};

// The glyph atlas keeps two rasters of every glyph (platform_macos.m rasterize_glyph): r is
// dark ink drawn on white, g is light ink drawn on black. CoreGraphics selects its font-smoothing
// stroke dilation from the foreground colour's linear sRGB luminance (independent of background),
// stepping at 1/8, 3/8, 5/8 and 7/8: five tiers at 1x (0, 0.25, 0.50, 0.75, 1.0) and capped at
// 2x Retina where the upper tiers merge (0, 0.48, 0.94, 1.0). Blending between r and g matches
// CoreGraphics across light themes, dark themes, syntax/link colours, and mixed surfaces such as
// dark terminals inside a light window (#1603).
static inline float srgb_to_lin_ch(float c) {
    return c <= 0.04045 ? c * (1.0 / 12.92) : pow((c + 0.055) * (1.0 / 1.055), 2.4);
}
static inline float glyph_ink(float3 rgb, float retina) {
    float lum = 0.2126 * srgb_to_lin_ch(rgb.r)
              + 0.7152 * srgb_to_lin_ch(rgb.g)
              + 0.0722 * srgb_to_lin_ch(rgb.b);
    float s1 = smoothstep(0.120, 0.126, lum);
    float s2 = smoothstep(0.370, 0.378, lum);
    float s3 = smoothstep(0.620, 0.628, lum);
    float s4 = smoothstep(0.870, 0.878, lum);
    return retina > 0.5 ? (0.48 * s1 + 0.46 * s2 + 0.06 * s3) : 0.25 * (s1 + s2 + s3 + s4);
}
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

// Arc length along a rounded box's edge (half size b, radius r) to the point nearest p, from the
// top middle, clockwise on screen (y down). Kind 21 spaces its dots and runs its light along it.
static inline float edge_s(float2 p, float2 b, float r) {
    float ex = b.x - r, ey = b.y - r, qa = 1.57079633 * r;
    float ax = abs(p.x), ay = abs(p.y);
    if (ax > ex && ay > ey) {
        float a = atan2(p.y - (p.y > 0.0 ? ey : -ey), p.x - (p.x > 0.0 ? ex : -ex));
        if (p.x > 0.0 && p.y < 0.0) return ex + (a + 1.57079633) * r;
        if (p.x > 0.0) return ex + qa + 2.0 * ey + a * r;
        if (p.y > 0.0) return 3.0 * ex + 2.0 * qa + 2.0 * ey + (a - 1.57079633) * r;
        if (a > 0.0) a -= 6.28318531;
        return 3.0 * ex + 3.0 * qa + 4.0 * ey + (a + 3.14159265) * r;
    }
    if (ax <= ex && (ay > ey || b.y - ay < b.x - ax)) {
        if (p.y < 0.0) return p.x >= 0.0 ? p.x : 4.0 * ex + 4.0 * qa + 4.0 * ey + p.x;
        return ex + 2.0 * qa + 2.0 * ey + (ex - p.x);
    }
    if (p.x > 0.0) return ex + qa + (p.y + ey);
    return 3.0 * ex + 3.0 * qa + 2.0 * ey + (ey - p.y);
}

// Kind 31: the composer's edge while you dictate (composer_voice_rim.odin). border = the last 16 levels
// of the voice, newest first, five bits each, four to a number; uv.x = where it comes in, as a fraction of
// the way round (edge_s), plus 2 for the fill of what swells out of the box; uv.y = how far into the next
// level, in 255ths, plus how far the edge has closed on the text; border_width = the swell in points at
// full level; shadow_blur = the quad's room outside the box; color = the text's ink, or the box's fill.
static inline float voice_level(float4 h, float k) {
    k = clamp(k, 0.0, 15.0);
    float v = k < 4.0 ? h.x : k < 8.0 ? h.y : k < 12.0 ? h.z : h.w;
    float j = k - 4.0 * floor(k / 4.0);
    v = floor(floor(v + 0.5) / (j < 0.5 ? 1.0 : j < 1.5 ? 32.0 : j < 2.5 ? 1024.0 : 32768.0));
    return (v - 32.0 * floor(v / 32.0)) / 31.0;
}
static inline float4 voice_rim(float2 p, float2 half_size, float2 uv, float4 color, float4 h, float radius, float swell, float m) {
    float4 none = float4(0.0, 0.0, 0.0, 0.0);
    float2 hb = max(half_size - float2(m, m), float2(1.0, 1.0));
    float rr = min(radius, min(hb.x, hb.y));
    float d = sd_rounded_box(p, hb, rr);
    float aa = max(fwidth(d), 0.25);
    bool fill = uv.x > 1.5;
    float lag = floor(uv.y) / 255.0;
    float shut = saturate((uv.y - floor(uv.y) - 0.01) / 0.98);
    float inset = min(hb.y, 11.0) * (1.0 - (1.0 - shut) * (1.0 - shut)); // stops short of the text
    if (d > m || d < -inset - 4.0 || (fill && d < -2.0)) return none;
    float per = 4.0 * (hb.x - rr) + 4.0 * (hb.y - rr) + 6.28318531 * rr;
    float away = abs(edge_s(p, hb, rr) - (uv.x - (fill ? 2.0 : 0.0)) * per); // from the mic, either way round
    away = min(away, per - away);
    away = sqrt(away * away + 400.0) - 20.0; // no crease where the two ways part
    float at = away / 46.0; // points a level travels before the next one leaves
    float u = at + 1.0 - lag, i = floor(u), f = u - i;
    float v = 0.5 * (1.0 - f) * (1.0 - f) * voice_level(h, i) + (0.5 + f * (1.0 - f)) * voice_level(h, i + 1.0) + 0.5 * f * f * voice_level(h, i + 2.0);
    v *= exp(-at * 0.05) * (1.0 - smoothstep(8.0, 13.0, at)) * (1.0 - shut) * (1.0 - shut);
    float e = swell * v - inset; // where the line's outer side is
    if (fill) {
        float a = color.a * saturate((e - 0.5 - d) / aa + 0.5) * saturate((d + 0.5) / aa + 0.5);
        return float4(color.rgb * a, a);
    }
    float w = 1.0 + 0.5 * v; // thickness
    float x = d - e + w * 0.5;
    float3 split = float3(0.24, 0.0, -0.24) * v; // the wave's lens: red outermost, blue innermost
    float3 line_c = saturate((float3(w, w, w) * 0.5 - abs(float3(x, x, x) - split)) / aa + float3(0.5, 0.5, 0.5));
    float3 light = line_c * ((0.26 + 0.64 * v) * color.a * (1.0 - shut));
    float a = max(light.x, max(light.y, light.z));
    if (a < 0.002) return none;
    float under = dot(color.rgb, float3(0.2126, 0.7152, 0.0722)) > 0.5 ? 0.0 : 1.0; // dark ink sits on a light box
    return float4(color.rgb * light + (float3(a, a, a) - light) * under, a);
}

// How bright dot k of n is with the marching runs `head` dots along (state_edge_dot_level).
// Kind 23: a subagent's face (subagent_dock.odin). A small lit sphere of slowly flowing value
// noise, one quad per face, no texture. color = the model's tint and level; uv = (flow phase, seed),
// the same at every corner; border.rgb = the error colour, border.a = state (0 working, 1 done:
// greyed, 2 failed: a fine crack of the error colour); shadow_blur = 1 in dark themes.
// quad.shader carries the same function for Linux and Windows.
// hash_u32 and hash_unit of pseudo_random.odin, bit for bit.
static inline uint hash_u32(uint h) {
    h ^= h >> 16; h *= 0x7feb352du;
    h ^= h >> 15; h *= 0x846ca68bu;
    return h ^ (h >> 16);
}
static inline float face_hash(float2 p) { // p: a whole-number grid point
    return float(hash_u32(uint(int(p.x)) + hash_u32(uint(int(p.y)))) >> 8) / 16777216.0;
}
static inline float face_noise(float2 p) {
    float2 i = floor(p), f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    float a = face_hash(i), b = face_hash(i + float2(1.0, 0.0));
    float c = face_hash(i + float2(0.0, 1.0)), d = face_hash(i + float2(1.0, 1.0));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}
static inline float4 face_shade(float2 local, float2 hs, float4 color, float2 uv, float4 border, float dark) {
    // Flat: two tones in a few big warped bands or blobs (picked by the seed), a crisp edge,
    // no lighting. A = color.rgb, B = border.rgb (failed: the crack), state = border.a.
    float r = max(min(hs.x, hs.y), 1.0);
    float2 p = local / r;
    float len = length(p);
    float aa = 1.0 / r;
    float cov = 1.0 - smoothstep(1.0 - aa, 1.0, len);
    if (cov <= 0.0) return float4(0.0);
    float t = uv.x, s = uv.y;
    float s2 = fract(s * 7.31);
    float ang = s * 6.2831;
    float2 q = p * 0.8 + float2(s * 31.0, s * 17.0);
    float w = face_noise(q + float2(t * 0.55, -t * 0.35));
    float e = 1.3 / r;
    float m;
    if (s2 < 0.45) {
        float v = dot(p, float2(cos(ang), sin(ang))) * 1.05 + (w - 0.5) * 2.4 + t * 0.3;
        m = smoothstep(0.5 - e, 0.5 + e, abs(fract(v * 0.7) - 0.5) * 2.0);
    } else {
        float n = face_noise(q * 1.35 + float2(w * 1.6 - t * 0.3, w * 1.1 + t * 0.4));
        m = smoothstep(0.5 - e * 0.3, 0.5 + e * 0.3, n);
    }
    float3 a3 = color.rgb;
    float3 b3 = border.rgb;
    if (border.a > 1.5) b3 = a3 * 0.8;
    float3 c = mix(a3, b3, m);
    if (border.a > 1.5) {
        // Failed: frozen grey with a jagged crack in the error colour, at least a pixel wide.
        float zig = abs(fract(p.x * 4.5 + s * 3.0) - 0.5) * 2.0 - 0.5;
        float y = p.y - p.x * 0.85 - zig * 0.09; // falls left to right: broken, not a chart
        float cw = max(1.1 / r, 0.07);
        float crack = (1.0 - smoothstep(cw, cw + aa, abs(y))) ;
        c = mix(c, border.rgb, crack);
    }
    float al = color.a * cov;
    return float4(c * al, al);
}

static inline float edge_dot_level(float k, float n, float head) {
    float lit = 0.0;
    for (int j = 0; j < 2; j++) {
        float x = head + float(j) * n * 0.5 - k;
        x -= n * floor(x / n);
        if (x > n - 1.0) lit = max(lit, x - (n - 1.0));
        else if (x < 7.0) { float u = 1.0 - x / 7.0; lit = max(lit, u * u); }
    }
    return 0.22 + 0.78 * lit;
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

#define BEAM_ERF fast_erf
// ── Goal beam (goal_beam.odin) ─────────────────────────────────────────────
// border-beam 1.6.0 (https://github.com/Jakubantalik/Libraries.dev, MIT, Copyright (c) 2026 Jakub
// Antalik; docs/third-party/border-beam.txt): the rotate family's "colorful" md and sm beams, from
// BorderBeamKit's beamRotateLayer and beam-spec.json. Colour blobs fixed to the box, seen through a
// conic window that turns; a white (dark theme) or black (light) conic highlight on the stroke; the
// CSS filter hue-rotate -> brightness -> saturate as W3C feColorMatrix maths.
static inline float beam_mask_md(float t, float dark) {
    float v = 0.0;
    if (t > 0.0) v = mix(0.0, 0.0, saturate((t - 0.0) / 0.3));
    if (t > 0.3) v = mix(0.0, 0.1, saturate((t - 0.3) / 0.06));
    if (t > 0.36) v = mix(0.1, 0.35, saturate((t - 0.36) / 0.08));
    if (t > 0.44) v = mix(0.35, 1.0, saturate((t - 0.44) / 0.08));
    if (t > 0.52) v = mix(1.0, 1.0, saturate((t - 0.52) / 0.28));
    if (t > 0.8) v = mix(1.0, 0.35, saturate((t - 0.8) / 0.06));
    if (t > 0.86) v = mix(0.35, 0.1, saturate((t - 0.86) / 0.06));
    if (t > 0.92) v = mix(0.1, 0.0, saturate((t - 0.92) / 0.03));
    if (t > 0.95) v = mix(0.0, 0.0, saturate((t - 0.95) / 0.05));
    return v;
}
static inline float beam_mask_sm(float t, float dark) {
    float v = 0.0;
    if (t > 0.0) v = mix(0.0, 0.0, saturate((t - 0.0) / 0.22));
    if (t > 0.22) v = mix(0.0, 0.12, saturate((t - 0.22) / 0.06));
    if (t > 0.28) v = mix(0.12, 0.4, saturate((t - 0.28) / 0.08));
    if (t > 0.36) v = mix(0.4, 1.0, saturate((t - 0.36) / 0.1));
    if (t > 0.46) v = mix(1.0, 1.0, saturate((t - 0.46) / 0.36));
    if (t > 0.82) v = mix(1.0, 0.4, saturate((t - 0.82) / 0.06));
    if (t > 0.88) v = mix(0.4, 0.12, saturate((t - 0.88) / 0.06));
    if (t > 0.94) v = mix(0.12, 0.0, saturate((t - 0.94) / 0.03));
    if (t > 0.97) v = mix(0.0, 0.0, saturate((t - 0.97) / 0.03));
    return v;
}
static inline float beam_white(float t, float dark) {
    float v = 0.0;
    if (t > 0.54) v = mix(0.0, mix(0.08, 0.1, dark), saturate((t - 0.54) / 0.03));
    if (t > 0.57) v = mix(mix(0.08, 0.1, dark), mix(0.2, 0.3, dark), saturate((t - 0.57) / 0.03));
    if (t > 0.6) v = mix(mix(0.2, 0.3, dark), mix(0.4, 0.6, dark), saturate((t - 0.6) / 0.03));
    if (t > 0.63) v = mix(mix(0.4, 0.6, dark), mix(0.55, 0.75, dark), saturate((t - 0.63) / 0.03));
    if (t > 0.66) v = mix(mix(0.55, 0.75, dark), mix(0.4, 0.6, dark), saturate((t - 0.66) / 0.03));
    if (t > 0.69) v = mix(mix(0.4, 0.6, dark), mix(0.2, 0.3, dark), saturate((t - 0.69) / 0.03));
    if (t > 0.72) v = mix(mix(0.2, 0.3, dark), mix(0.08, 0.1, dark), saturate((t - 0.72) / 0.03));
    if (t > 0.75) v = mix(mix(0.08, 0.1, dark), 0.0, saturate((t - 0.75) / 0.03));
    return v;
}
static inline float beam_bloom(float t, float dark) {
    float v = 0.0;
    if (t > 0.58) v = mix(0.0, mix(0.02, 0.03, dark), saturate((t - 0.58) / 0.04));
    if (t > 0.62) v = mix(mix(0.02, 0.03, dark), 0.08, saturate((t - 0.62) / 0.03));
    if (t > 0.65) v = mix(0.08, 0.2, saturate((t - 0.65) / 0.02));
    if (t > 0.67) v = mix(0.2, mix(0.4, 0.45, dark), saturate((t - 0.67) / 0.02));
    if (t > 0.69) v = mix(mix(0.4, 0.45, dark), mix(0.6, 0.85, dark), saturate((t - 0.69) / 0.01));
    if (t > 0.7) v = mix(mix(0.6, 0.85, dark), mix(0.6, 0.85, dark), saturate((t - 0.7) / 0.005));
    if (t > 0.705) v = mix(mix(0.6, 0.85, dark), mix(0.4, 0.45, dark), saturate((t - 0.705) / 0.01));
    if (t > 0.715) v = mix(mix(0.4, 0.45, dark), 0.2, saturate((t - 0.715) / 0.015));
    if (t > 0.73) v = mix(0.2, 0.08, saturate((t - 0.73) / 0.02));
    if (t > 0.75) v = mix(0.08, mix(0.02, 0.03, dark), saturate((t - 0.75) / 0.03));
    if (t > 0.78) v = mix(mix(0.02, 0.03, dark), 0.0, saturate((t - 0.78) / 0.04));
    return v;
}
static inline float4 beam_blob(float4 acc, float2 p, float2 size, float rx, float ry, float cx, float cy, float3 c, float a) {
    float al = a * saturate(1.0 - length((p - float2(cx, cy) * size) / float2(max(rx, 0.001), max(ry, 0.001))));
    return float4(c * al, al) + acc * (1.0 - al);
}
static inline float3 beam_filter(float3 rgb, float hue_deg, float bright, float sat) {
    float h = hue_deg * 0.01745329, c = cos(h), s = sin(h);
    float3 r = float3(
        dot(float3(0.213 + c * 0.787 - s * 0.213, 0.715 - c * 0.715 - s * 0.715, 0.072 - c * 0.072 + s * 0.928), rgb),
        dot(float3(0.213 - c * 0.213 + s * 0.143, 0.715 + c * 0.285 + s * 0.140, 0.072 - c * 0.072 - s * 0.283), rgb),
        dot(float3(0.213 - c * 0.213 - s * 0.787, 0.715 - c * 0.715 + s * 0.715, 0.072 + c * 0.928 + s * 0.072), rgb)) * bright;
    return saturate(float3(
        dot(float3(0.213 + 0.787 * sat, 0.715 - 0.715 * sat, 0.072 - 0.072 * sat), r),
        dot(float3(0.213 - 0.213 * sat, 0.715 + 0.285 * sat, 0.072 - 0.072 * sat), r),
        dot(float3(0.213 - 0.213 * sat, 0.715 - 0.715 * sat, 0.072 + 0.928 * sat), r)));
}
static inline float beam_sdf(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + float2(r, r);
    return length(max(q, float2(0.0, 0.0))) + min(max(q.x, q.y), 0.0) - r;
}
// One layer, premultiplied, before its opacity. layer: 0 stroke ring, 1 inner glow, 2 bloom.
// local = from the box centre; angle = turn 0..1; hue in degrees.
static inline float4 beam_layer(float2 local, float2 half_size, float radius, float bw, float layer, float dark, float sm,
                         float angle, float hue, float bright, float sat, float shadow_a, float edge_px, float blur) {
    float2 size = half_size * 2.0;
    float2 p = local + half_size;
    float outer = beam_sdf(local, half_size, radius);
    float outer_cov = 1.0 - smoothstep(-1.0, 0.0, outer);
    float inner_cov = 1.0 - smoothstep(-1.0, 0.0, beam_sdf(local, half_size - float2(bw, bw), max(radius - bw, 0.0)));
    float conic = fract(atan2(local.x, -local.y) / 6.28318531 + 1.0);
    float t = fract(conic - angle);
    if (layer > 1.5) { // bloom: the ring under blur(blur px), no window, no hue drift
        float sg = max(blur, 0.5) * 1.41421356;
        float band = 0.5 * (BEAM_ERF((outer + bw) / sg) - BEAM_ERF(outer / sg));
        float a = beam_bloom(t, dark) * saturate(band);
        float3 rgb = beam_filter(float3(dark, dark, dark), 0.0, bright, sat);
        return float4(rgb * a, a);
    }
    bool inner = layer > 0.5;
    float geom = inner ? outer_cov : outer_cov - inner_cov;
    float mask = (inner && sm > 0.5) ? beam_mask_sm(t, dark) : beam_mask_md(t, dark);
    if (inner && edge_px > 0.0) {
        float ev = max(1.0 - p.y / edge_px, 1.0 - (size.y - p.y) / edge_px);
        float eh = max(1.0 - p.x / edge_px, 1.0 - (size.x - p.x) / edge_px);
        mask *= saturate(max(ev, 0.0) + max(eh, 0.0));
    }
    if (geom <= 0.0 || mask <= 0.001) return float4(0.0, 0.0, 0.0, 0.0);
    float k = (inner && sm < 0.5) ? 0.9 : 1.0;
    float4 acc = float4(0.0, 0.0, 0.0, 0.0);
    if (sm < 0.5) {
        acc = beam_blob(acc, p, size, floor(52.0 * k + 0.5), floor(48.0 * k + 0.5), 1.0, 0.271, float3(0.7059, 0.1569, 0.9412), inner ? 0.45 : 1.0);
        acc = beam_blob(acc, p, size, floor(26.0 * k + 0.5), floor(42.0 * k + 0.5), 1.0, 0.271, float3(0.9412, 0.1961, 0.7059), inner ? 0.45 : 1.0);
        acc = beam_blob(acc, p, size, floor(74.0 * k + 0.5), floor(32.0 * k + 0.5), 0.939, 0.0, float3(1.0, 0.4706, 0.1569), inner ? 0.45 : 1.0);
        acc = beam_blob(acc, p, size, floor(85.0 * k + 0.5), floor(26.0 * k + 0.5), 0.55, 1.0, float3(0.1569, 0.549, 1.0), inner ? 0.45 : 1.0);
        acc = beam_blob(acc, p, size, floor(180.0 * k + 0.5), floor(32.0 * k + 0.5), 0.744, 1.0, float3(0.3922, 0.2745, 1.0), inner ? 0.45 : 1.0);
        acc = beam_blob(acc, p, size, floor(20.0 * k + 0.5), floor(35.0 * k + 0.5), 0.021, 0.683, float3(0.1176, 0.7255, 0.6667), inner ? 0.45 : 1.0);
        acc = beam_blob(acc, p, size, floor(40.0 * k + 0.5), floor(70.0 * k + 0.5), 0.021, 0.683, float3(0.1961, 0.7843, 0.3137), inner ? 0.45 : 1.0);
        acc = beam_blob(acc, p, size, floor(60.0 * k + 0.5), floor(35.0 * k + 0.5), 0.12, -0.05, float3(0.1569, 0.549, 1.0), inner ? 0.45 : 1.0);
        acc = beam_blob(acc, p, size, floor(70.0 * k + 0.5), floor(40.0 * k + 0.5), 0.33, -0.074, float3(1.0, 0.1961, 0.3922), inner ? 0.45 : 1.0);
    } else {
        acc = beam_blob(acc, p, size, 11.0, 12.0, 1.0, 0.27, float3(1.0, 0.1961, 0.3922), inner ? 0.3 : 1.0);
        acc = beam_blob(acc, p, size, 5.0, 10.0, 1.0, 0.27, float3(0.1569, 0.549, 1.0), inner ? 0.3 : 1.0);
        acc = beam_blob(acc, p, size, 10.0, 18.0, 1.0, 0.27, float3(0.7059, 0.1569, 0.9412), inner ? 0.4 : 1.0);
        acc = beam_blob(acc, p, size, 10.0, 17.0, 1.0, 0.27, float3(0.9412, 0.1961, 0.7059), inner ? 0.3 : 1.0);
        acc = beam_blob(acc, p, size, 42.0, 7.0, 0.74, 1.0, float3(0.3922, 0.2745, 1.0), inner ? 0.35 : 1.0);
        acc = beam_blob(acc, p, size, 59.0, 9.0, 0.72, -0.03, float3(1.0, 0.4706, 0.1569), inner ? 0.35 : 1.0);
        acc = beam_blob(acc, p, size, 4.0, 8.0, 0.02, 0.68, float3(0.1176, 0.7255, 0.6667), inner ? 0.45 : 1.0);
        acc = beam_blob(acc, p, size, 9.0, 18.0, 0.02, 0.68, float3(0.1961, 0.7843, 0.3137), inner ? 0.5 : 1.0);
    }
    if (!inner) {
        float w = beam_white(t, dark);
        acc = float4(float3(dark, dark, dark) * w, w) + acc * (1.0 - w);
    } else if (shadow_a > 0.0 && blur > 0.0) { // inset shadow, strongest at the edge
        float fall = saturate(1.0 + outer / (blur + 1.0));
        float a = shadow_a * fall * fall;
        acc = float4(float3(dark, dark, dark) * a, a) + acc * (1.0 - a);
    }
    if (acc.a <= 0.0001) return float4(0.0, 0.0, 0.0, 0.0);
    float3 rgb = beam_filter(acc.rgb / acc.a, hue, bright, sat);
    float a = acc.a * geom * mask;
    return float4(rgb * a, a);
}

// Kind 32: the light that crosses what was just copied (copy_sheen.odin): a soft diagonal glow with no
// edge of its own. uv.x = where its middle is, from the quad's centre along the way it travels; uv.y = 1
// in dark themes; border_width = its length. Dark themes add light; light ones shade a little instead.
static inline float4 copy_sheen(float2 p, float2 hs, float2 uv, float level, float radius, float tail) {
    float s = dot(p, float2(0.9, 0.43589)) - uv.x; // > 0 ahead of its middle
    float u = s / (s > 0.0 ? tail * 0.45 : tail * 0.6);
    float d = sd_rounded_box(p, hs, radius);
    float k = exp(-u * u) * level * (radius > 0.0 ? 1.0 - smoothstep(-0.5, 0.5, d) : 1.0);
    if (uv.y > 0.5) return float4(1.0, 1.0, 1.0, 0.2) * 0.07 * k;
    return float4(float3(0.20, 0.27, 0.42), 1.0) * 0.055 * k;
}

// ── Blades (skin_blades.odin, kind 37) ───────────────────────────────────────
// The console dashboard look: a coloured panel between silver blades. The same text is in shader.metal
// and quad.shader. Every colour comes from the skin's palette through `color` and `border`.
//   uv.x = 0 panel, 1 blades on the left, 2 blade on the right, 3 selected row, 4 framed box,
//          5 button, 6 text field, 7 progress, 8 round button. px = one pixel, in points.
static inline float blades_box(float2 p, float2 b, float r) {
    r = min(r, min(b.x, b.y));
    float2 q = abs(p) - b + float2(r, r);
    return min(max(q.x, q.y), 0.0) + length(max(q, float2(0.0, 0.0))) - r;
}
// Inside a corner of radius r: x and y are how far past the corner's centre the point is.
static inline float blades_corner(float x, float y, float r) {
    return length(max(float2(x, y), float2(0.0, 0.0))) + min(max(x, y), 0.0) - r;
}
static inline float blades_in(float d, float px) { return saturate(0.5 - d / px); }
static inline float blades_band(float d, float a, float b, float px) { return blades_in(a - d, px) * blades_in(d - b, px); }
// How far a blade's edge bows out at height y: furthest a little above the middle.
static inline float blades_bow(float y, float h, float bulge) {
    float t = (y / max(h, 1.0) - 0.47) / 0.53;
    return bulge * (1.0 - t * t);
}
static inline float3 blades_dull(float3 c) {
    float l = dot(c, float3(0.299, 0.587, 0.114));
    return mix(c, float3(l, l, l), 0.36);
}
static inline float blades_arc(float r, float at, float w) { return smoothstep(at - w, at, r) * (1.0 - smoothstep(at, at + w * 0.10, r)); }

static inline float4 blades(float2 local, float2 hs, float2 uv, float4 color, float4 border, float3 shape, float px) {
    float3 white = float3(1.0, 1.0, 1.0);
    float2 sz = hs * 2.0, p = local + hs;
    float2 n = p / max(sz, float2(1.0, 1.0));
    float mode = uv.x;
    if (mode < 0.5) {
        // Panel. border = header colour, a = header height; shape = footer height, bow left, bow right.
        float hh = border.a, fh = shape.x;
        float e = min(p.x - blades_bow(p.y, sz.y, shape.y), sz.x - p.x - blades_bow(p.y, sz.y, shape.z));
        float3 dull = blades_dull(color.rgb);
        float v = saturate((p.y - hh) / max(sz.y - hh - fh, 1.0));
        float3 c = mix(color.rgb, dull, saturate(1.0 - smoothstep(0.0, 0.42, v) + smoothstep(0.68, 1.0, v)));
        float2 a = float2((n.x - 0.12) / 0.17, (v - 0.44) / 0.27);
        float2 b = float2((n.x - 0.56) / 0.21, (v - 0.40) / 0.23);
        float2 d = float2((n.x - 0.92) / 0.15, (v - 0.27) / 0.20);
        float glow = saturate(exp(-dot(a, a)) + 0.8 * exp(-dot(b, b)) + 0.8 * exp(-dot(d, d)));
        c = mix(c * 0.95, color.rgb * 1.06, 0.75 * glow); // no brighter: white words lie on it, and need 3 to 1
        // Wide light sweeps, sharp on their outer side.
        float r1 = length(float2(p.x - 0.62 * sz.x, p.y - 1.30 * sz.y)) / max(sz.y, 1.0);
        float r2 = length(float2(p.x - 0.18 * sz.x, p.y + 0.55 * sz.y)) / max(sz.y, 1.0);
        float sweep = 0.09 * blades_arc(r1, 1.34, 0.20) + 0.06 * blades_arc(r1, 1.52, 0.14) + 0.05 * blades_arc(r1, 0.96, 0.30)
                    - 0.07 * blades_arc(r2, 1.28, 0.26) - 0.05 * blades_arc(r2, 0.98, 0.22);
        c *= 1.0 + sweep;
        float side = n.x * 2.0 - 1.0;
        if (hh > 0.5) {
            float hd = blades_corner(14.0 - e, p.y - (hh - 14.0), 14.0);
            float3 top = mix(dull, border.rgb, 0.12) * (1.0 - 0.16 * side * side);
            float3 hc = mix(top, border.rgb, saturate(p.y / hh)) * (1.0 + sweep * 1.6);
            c = mix(c, mix(color.rgb, white, 0.20), 0.75 * blades_band(hd, 0.0, 1.25, px));
            c = mix(c, hc, blades_in(hd, px));
            c = mix(c, border.rgb * 0.88, 0.85 * blades_band(hd, -1.0, 0.0, px));
        }
        if (fh > 0.5) {
            float fd = blades_corner(20.0 - e, (sz.y - fh + 20.0) - p.y, 20.0);
            float t = saturate((p.y - (sz.y - fh)) / fh);
            float3 fc = mix(border.rgb * 1.10, mix(border.rgb, dull, 0.55), t);
            fc = mix(fc, border.rgb * 0.62, 0.85 * exp(min(fd, 0.0) / 2.6));
            c = mix(c, mix(color.rgb, white, 0.26), 0.7 * blades_band(fd, 0.0, 1.25, px));
            c = mix(c, fc, blades_in(fd, px));
        }
        c = mix(c, border.rgb * 0.42, 0.78 * exp(-max(e, 0.0) / 4.5));
        return float4(saturate(c), 1.0) * color.a;
    }
    if (mode < 1.5) {
        // Blades on the left. color = silver, border = panel colour, a = how many; shape = one blade's
        // width, bow, where the first tab starts; uv.y = how many have a tab, counted from the panel.
        float w = shape.x, count = border.a;
        float s = p.x - blades_bow(p.y, sz.y, shape.y) - (sz.x - shape.y - count * w);
        float cover = blades_in(s - count * w, px);
        if (cover <= 0.0) return float4(0.0, 0.0, 0.0, 0.0);
        float low = smoothstep(0.52, 0.94, n.y);
        float3 silver = mix(color.rgb, color.rgb * float3(0.985, 0.915, 0.980), low);
        if (s < 0.0) {
            float3 o = silver * (0.80 + 0.10 * saturate(1.0 + s / 60.0));
            return float4(o * (1.0 - 0.70 * exp(s / 6.0)), 1.0) * color.a;
        }
        float k = min(floor(s / w), count - 1.0), f = s - k * w, j = count - 1.0 - k;
        float strip = w - 7.0, y0 = shape.z + j * 11.0, y2 = sz.y * 0.60, y3 = sz.y * 0.755;
        float side = strip - f; // the dark edge every blade has on its right
        float left = mix(4.0, strip, smoothstep(y2, y3, p.y));
        float d = side;
        if (j < uv.y - 0.5) {
            float tab = blades_corner(left + 7.0 - f, y0 + 7.0 - p.y, 7.0);
            d = max(7.0, min(side, tab)) - length(max(float2(7.0 - side, 7.0 - tab), float2(0.0, 0.0)));
        }
        float3 lit = silver * (1.0 - 0.05 * j) * mix(0.60, 1.0, smoothstep(0.0, 3.5, f));
        float3 back;
        float fall = exp(-(w - f) / 4.6);
        if (j < 0.5) {
            back = mix(blades_dull(border.rgb), border.rgb, smoothstep(0.0, 0.35, n.y) * (1.0 - 0.6 * low));
            float gloss = 0.52 * exp(-max(p.y - y0, 0.0) / 38.0) * saturate(1.0 - f / w);
            float lobe = smoothstep(y2 - 34.0, y2 + 6.0, p.y) * (1.0 - smoothstep(y3 - 12.0, y3 + 12.0, p.y)) * (1.0 - smoothstep(7.0, 9.5, f - left));
            back = mix(back, white, max(gloss, 0.42 * lobe));
            back *= 1.0 - 0.72 * fall;
        } else {
            float g = mix(0.70, 0.90, smoothstep(y0, y0 + 0.24 * sz.y, p.y));
            back = silver * g * (1.0 - 0.05 * j) * (1.0 - 0.74 * fall);
        }
        float3 c = mix(lit, back, blades_in(d, px));
        c = mix(c, mix(color.rgb, white, 0.75), 0.85 * blades_band(d, 0.0, 1.4, px));
        c = mix(c, back * 0.42, 0.75 * blades_band(d, -0.9, 0.0, px));
        return float4(saturate(c), 1.0) * (cover * color.a);
    }
    if (mode < 2.5) {
        // The blade on the right, seen from its edge. color = silver, shape.y = bow.
        float s = p.x - (shape.y - blades_bow(p.y, sz.y, shape.y));
        float cover = blades_in(-s, px);
        float3 c = color.rgb * mix(float3(0.97, 0.97, 0.97), float3(0.955, 0.895, 0.95), smoothstep(0.55, 0.95, n.y));
        c *= mix(0.80, 1.0, smoothstep(6.0, 16.0, s));
        c = mix(c, color.rgb * 0.86, blades_band(s, 1.6, 4.6, px));
        c = mix(c, color.rgb * 0.36, blades_band(s, 4.6, 5.8, px));
        c = mix(c, color.rgb * 0.22, blades_in(s - 1.6, px));
        return float4(c, 1.0) * (cover * color.a);
    }
    if (mode < 3.5) {
        // Selected row: light across the row with a brighter centre gleam, a dark line and shadow under it.
        // shape.z = the shadow's room below the row; uv.y = strength.
        float h = sz.y - shape.z;
        float peak = saturate(1.0 - abs(n.x - 0.45) / (n.x < 0.45 ? 0.45 : 0.57));
        peak = peak * peak * (3.0 - 2.0 * peak);
        float edge_fade = smoothstep(0.0, 0.04, n.x) * (1.0 - smoothstep(0.92, 1.0, n.x));
        float a = edge_fade * mix(0.76, 0.98, peak);
        float ends = smoothstep(0.0, 0.04, n.x);
        float in_row = blades_in(p.y - h, px);
        float al = (0.86 + 0.08 * n.y) * a * in_row;
        al = max(al, (0.30 + 0.66 * a) * ends * (blades_band(p.y, 1.0, 2.0, px) + blades_band(p.y, h - 1.2, h, px)));
        float dark = ends * max(0.70 * blades_in(p.y - 1.0, px), (1.0 - in_row) * max(0.95 * blades_in(p.y - h - 1.0, px), 0.62 * exp(-(p.y - h) / 2.6)));
        dark *= p.y > h ? 1.0 - smoothstep(sz.y - 3.0, sz.y, p.y) : 1.0;
        al *= 1.0 - dark;
        return float4(color.rgb * al + border.rgb * 0.45 * dark, al + dark) * (uv.y * color.a);
    }
    float rad = shape.x;
    float d = blades_box(local, hs, rad);
    float cover = blades_in(d, px);
    if (cover <= 0.0) return float4(0.0, 0.0, 0.0, 0.0);
    if (mode < 4.5) {
        // Framed box: dark line, soft shadow inside it, a light line round the outside.
        // uv.y = height of the strip its title sits on.
        // shape.y = 1 shades it as the panel is shaded: a dialog.
        float4 c = color;
        if (shape.y > 0.5) {
            float glow = exp(-dot(float2((n.x - 0.46) / 0.42, (n.y - 0.50) / 0.30), float2((n.x - 0.46) / 0.42, (n.y - 0.50) / 0.30)));
            c.rgb = mix(c.rgb, blades_dull(c.rgb), saturate(1.0 - smoothstep(0.0, 0.42, n.y) + smoothstep(0.68, 1.0, n.y)));
            c.rgb = mix(c.rgb, color.rgb * 1.12, 0.60 * glow);
            float r1 = length(float2(p.x - 0.62 * sz.x, p.y - 1.30 * sz.y)) / max(sz.y, 1.0);
            c.rgb *= 1.0 + 0.08 * blades_arc(r1, 1.34, 0.20) + 0.05 * blades_arc(r1, 0.96, 0.30);
        }
        if (uv.y > 0.5 && p.y < uv.y) c = float4(mix(c.rgb, blades_dull(border.rgb), 0.16), c.a);
        if (uv.y > 0.5) c.rgb = mix(c.rgb, border.rgb, 0.30 * blades_band(p.y, uv.y - 1.0, uv.y, px));
        float sh = 0.42 * exp((d + 1.0) / 2.4) * border.a;
        c = float4(mix(c.rgb, border.rgb, sh), max(c.a, sh));
        c = mix(c, float4(border.rgb, border.a), blades_in(-1.9 - d, px) * border.a);
        c = mix(c, float4(mix(color.rgb, white, 0.35), 0.55 * border.a), blades_in(-0.9 - d, px));
        return float4(c.rgb * c.a, c.a) * cover;
    }
    if (mode < 5.5) {
        // Button: light from above, a light line inside a dark one. uv.y = 0 rest, 1 hover, 2 pressed.
        float t = uv.y > 1.5 ? 1.0 - n.y : n.y;
        float lum = dot(color.rgb, float3(0.299, 0.587, 0.114));
        float light_k = smoothstep(0.20, 0.55, lum);
        float3 c = mix(mix(color.rgb, white, mix(0.16, 0.42, light_k)), color.rgb * mix(0.88, 0.93, light_k), smoothstep(0.0, 0.95, t));
        c = mix(c, white, uv.y > 0.5 && uv.y < 1.5 ? mix(0.10, 0.18, light_k) : 0.0);
        c = mix(c, white, mix(0.28, 0.55, light_k) * blades_band(d, -2.1, -1.0, px));
        c = mix(c, border.rgb, 0.85 * blades_in(-1.0 - d, px));
        return float4(c, 1.0) * (cover * color.a);
    }
    if (mode < 6.5) {
        // Text field: sunk a little. uv.y = 1 when it has the keyboard.
        float lum = dot(color.rgb, float3(0.299, 0.587, 0.114));
        float light_k = smoothstep(0.20, 0.55, lum);
        float3 c = mix(color.rgb, white, mix(0.08, 0.55, light_k) * n.y);
        c = mix(c, border.rgb, 0.34 * exp((d + 1.0) / 2.2) * (1.0 - 0.6 * n.y));
        c = mix(c, border.rgb, 0.92 * blades_in(-1.9 - d, px));
        c = mix(c, mix(color.rgb, white, uv.y > 0.5 ? 1.0 : 0.30), (uv.y > 0.5 ? 1.0 : 0.45) * blades_in(-0.9 - d, px));
        return float4(c, 1.0) * (cover * color.a);
    }
    if (mode < 7.5) {
        // Progress: a rounded tube with a pale part running through it. uv.y = seconds.
        float at = fract(uv.y * 0.55) * 1.5 - 0.25;
        float run = 1.0 - smoothstep(0.0, 0.24, abs(n.x - at));
        float3 c = mix(border.rgb * 1.35, color.rgb, run * 0.92);
        c = mix(c, white, 0.30 * (1.0 - smoothstep(0.12, 0.55, n.y)));
        c = mix(c, border.rgb * 0.8, blades_in(-1.0 - d, px));
        return float4(c, 1.0) * (cover * color.a);
    }
    // Round button: brightest low in the middle, dark rim, a white cap of light. uv.y = 1 when off.
    float2 q = local / max(hs, float2(1.0, 1.0));
    float r = length(q);
    float3 c = mix(color.rgb * 1.12, color.rgb * 0.62, smoothstep(0.25, 1.0, length(q - float2(0.0, 0.28))));
    float2 cap = float2(q.x / 0.80, (q.y + 0.52) / 0.42);
    c = mix(c, white, 0.72 * (1.0 - smoothstep(0.35, 1.05, length(cap))));
    c = mix(c, color.rgb * 0.38, 0.75 * smoothstep(0.86, 1.0, r));
    float grey = dot(c, float3(0.3333, 0.3333, 0.3333));
    c = mix(c, float3(grey, grey, grey) * 0.4 + 0.42, uv.y);
    return float4(saturate(c), 1.0) * (cover * color.a);
}
// ── end of blades ──
// cut: the part of the window (x0, y0, x1, y1, in points) this draw may touch.
static inline VSOut quad_vertex(uint vid, uint iid, constant DiriQuad *quads, constant Uniforms &u, float4 cut) {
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
    bool beam = q.kind > 12.5 && q.kind < 13.5; // Kind 13: padded by its glow like a shadow
    bool streak = q.kind > 14.5 && q.kind < 15.5;
    bool seg = q.kind > 21.5 && q.kind < 22.5; // Kind 22: a piece of a line, padded like a rect
    bool soft_mask = q.kind > 24.5 && q.kind < 25.5; // Kind 25: streaming Soft Mask glyph
    bool fold_lens = q.kind > 25.5 && q.kind < 26.5; // Kind 26: glyph at a message's moving cut
    bool ring_sdf = q.kind > 26.5 && q.kind < 27.5;  // Kind 27: analytical radial launch ring
    bool skin_quad = q.kind > 32.5 && q.kind < 37.5; // Kinds 33-37: OS skin materials (skin.odin)
    float2 orig_uv0 = float2(q.u0, q.v0), orig_uv1 = float2(q.u1, q.v1);
    float2 uv0 = orig_uv0, uv1 = orig_uv1;
    if (streak) {
        // Kind 15: the glyph grown to hold its smear behind it and a little lead ahead, not
        // snapped (it is moving); uv runs on past the glyph's own at the same rate.
        float2 s = float2(q.corner_radius, q.border_width);
        float2 o = float2(q.x, q.y), sz = float2(q.w, q.h);
        float2 lo = o + min(min(-s, s * 0.15), float2(0.0)) - 1.0;
        float2 hi = o + sz + max(max(-s, s * 0.15), float2(0.0)) + 1.0;
        pos = mix(lo, hi, c);
        float2 duv = (uv1 - uv0) / max(sz, float2(1e-3));
        uv0 = orig_uv0 + (lo - o) * duv;
        uv1 = orig_uv0 + (hi - o) * duv;
    } else if (soft_mask) {
        // Kind 25: Retina-snapped identically to Kind 1 so settled pixels match bit-for-bit,
        // expanded symmetrically by blur_pad so the 13-tap optical blur never clips at glyph edges.
        float2 base = floor(float2(q.x, q.y) * u.scale + 0.502) / u.scale;
        float2 sz = float2(q.w, q.h);
        float pad = q.shadow_blur > 0.05 ? ceil(q.shadow_blur * 1.15) : 0.0;
        float2 lo = base - float2(pad);
        float2 hi = base + sz + float2(pad);
        pos = mix(lo, hi, c);
        float2 duv = (uv1 - uv0) / max(sz, float2(1e-3));
        uv0 = orig_uv0 - float2(pad) * duv;
        uv1 = orig_uv1 + float2(pad) * duv;
    } else if (fold_lens) {
        // Kind 26: on Kind 1's pixels, with room for the smear above and below and a little beside.
        float2 lo = floor(float2(q.x, q.y) * u.scale + 0.502) / u.scale;
        float2 sz = float2(q.w, q.h), pad = float2(3.0, ceil(q.shadow_blur) + 1.0);
        pos = mix(lo - pad, lo + sz + pad, c);
        float2 duv = (uv1 - uv0) / max(sz, float2(1e-3));
        uv0 = orig_uv0 - pad * duv;
        uv1 = orig_uv1 + pad * duv;
    } else if (skin_quad) {
        float pad = (q.kind > 35.5 && q.kind < 36.5) ? max(q.shadow_blur + 1.5, 1.5) : 1.5;
        pos = float2(q.x - pad, q.y - pad) + c * float2(q.w + pad * 2.0, q.h + pad * 2.0);
    } else if (((q.kind > 0.5 && q.kind < 1.5) || q.kind > 2.5) && !beam && !seg && !ring_sdf) {
        // A hair past the half pixel, so letters of one word never round to different sides of it.
        float2 base = floor(float2(q.x, q.y) * u.scale + 0.502) / u.scale;
        pos = base + c * float2(q.w, q.h);
        // Kind 1.25: a glyph turned by corner_radius radians around its middle (the agent's logo while
        // it works, turn_pages.odin). Not snapped to pixels while it turns.
        if (q.kind > 1.2 && q.kind < 1.3) {
            float2 o = (c - 0.5) * float2(q.w, q.h);
            float sn = sin(q.corner_radius), cs = cos(q.corner_radius);
            pos = float2(q.x + q.w * 0.5, q.y + q.h * 0.5) + float2(o.x * cs - o.y * sn, o.x * sn + o.y * cs);
        }
    } else {
        float pad = (q.kind > 1.5 && !seg && !ring_sdf) ? (q.shadow_blur * 2.5 + 2.0) : 1.0;
        pos = float2(q.x - pad, q.y - pad) + c * float2(q.w + pad * 2.0, q.h + pad * 2.0);
    }
    float2 center = float2(q.x + q.w * 0.5, q.y + q.h * 0.5);
    pos = clamp(pos, cut.xy, cut.zw);

    float2 ndc;
    ndc.x = ((pos.x - u.origin.x) / u.viewport.x) * 2.0 - 1.0;
    ndc.y = 1.0 - ((pos.y - u.origin.y) / u.viewport.y) * 2.0;

    VSOut out;
    out.position = float4(ndc, 0.0, 1.0);
    out.local_pos = pos - center;
    out.half_size = float2(q.w * 0.5, q.h * 0.5);
    out.screen_pos = pos;
    out.uv = mix(uv0, uv1, c);
    out.uv_bounds = float4(min(orig_uv0, orig_uv1), max(orig_uv0, orig_uv1));
    out.color = float4(q.r, q.g, q.b, q.a);
    out.border_color = streak ? float4(q.u0, q.v0, q.u1, q.v1) : float4(q.border_r, q.border_g, q.border_b, q.border_a);
    out.clip_rect = float4(q.clip_x, q.clip_y, q.clip_w, q.clip_h);
    out.fade = float4(q.fade_y0, q.fade_y1, q.fade_size, 0.0);
    float ab = q.fade_ab;
    out.fade_k = float2(floor(ab / 256.0), fmod(ab, 256.0)) / 255.0;
    out.radius = q.corner_radius;
    out.border_width = q.border_width;
    out.shadow_blur = q.shadow_blur;
    out.kind = q.kind;
    out.dis_rect = float4(0.0);
    out.dis_p = float4(0.0, 0.0, glyph_ink(out.color.rgb, u.sharp_fade_top.z), 0.0);
    out.dis_ember = float4(0.0);
    out.sharp_fade = u.sharp_fade;
    out.sharp_fade_top = u.sharp_fade_top.xy;
    if (u.dissolve_n > 0.5) {
        float fi = float(iid);
        for (int k = 0; k < DIRI_DISSOLVE_MAX && float(k) < u.dissolve_n; k++) {
            Dissolve d = u.dissolve[k];
            if (fi >= d.p.x && fi < d.p.y) {
                out.dis_rect = d.rect;
                out.dis_p.xy = d.p.zw;
                out.dis_ember = u.ember;
                break;
            }
        }
    }
    return out;
}

vertex VSOut diri_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant DiriQuad *quads [[buffer(0)]],
    constant Uniforms &u [[buffer(1)]]
) {
    return quad_vertex(vid, iid, quads, u, float4(-1e9, -1e9, 1e9, 1e9));
}

// One part of a large quad (big_quads.inc.m).
vertex VSOut diri_vs_cut(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant DiriQuad *quads [[buffer(0)]],
    constant Uniforms &u [[buffer(1)]],
    constant float4 &cut [[buffer(2)]]
) {
    return quad_vertex(vid, iid, quads, u, cut);
}

// The inside of a large plain rect: one colour, nothing to work out per pixel.
struct SolidOut {
    float4 position [[position]];
    float4 color [[flat]];
};
vertex SolidOut diri_vs_solid(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant DiriQuad *quads [[buffer(0)]],
    constant Uniforms &u [[buffer(1)]],
    constant float4 &cut [[buffer(2)]]
) {
    float2 pos = mix(cut.xy, cut.zw, float2(float(vid & 1), float(vid >> 1)));
    float2 n = (pos - u.origin) / u.viewport;
    SolidOut out;
    out.position = float4(n.x * 2.0 - 1.0, 1.0 - n.y * 2.0, 0.0, 1.0);
    float a = quads[iid].a;
    out.color = float4(quads[iid].r * a, quads[iid].g * a, quads[iid].b * a, a);
    return out;
}
fragment float4 diri_fs_solid(SolidOut in [[stage_in]]) { return in.color; }

// ink = light-ink share from the vertex shader in dis_p.z.
static inline float ink_cov(float4 t, float ink) { return mix(t.r, t.g, ink); }

// Glyph coverage at uv, nothing outside the glyph's own box in the atlas (kinds 15 & 25).
static inline float streak_cov(texture2d<float> atlas, sampler samp, float ink, float2 uv, float4 box) {
    float2 lo = min(box.xy, box.zw), hi = max(box.xy, box.zw);
    if (any(uv < lo) || any(uv > hi)) return 0.0;
    return ink_cov(atlas.sample(samp, uv), ink);
}

// Tile-clamped 13-tap smooth optical Gaussian blur for Kind 25 (streaming Soft Mask).
static inline float soft_mask_blur(
    texture2d<float> atlas,
    sampler samp,
    float ink,
    float2 uv,
    float4 box,
    float2 r_uv
) {
    float2 ri = r_uv * 0.52;
    float2 rd = r_uv * 0.72;
    float sum = streak_cov(atlas, samp, ink, uv, box) * 0.20;
    sum += (streak_cov(atlas, samp, ink, uv + float2( ri.x, 0.0), box) +
            streak_cov(atlas, samp, ink, uv + float2(-ri.x, 0.0), box) +
            streak_cov(atlas, samp, ink, uv + float2(0.0,  ri.y), box) +
            streak_cov(atlas, samp, ink, uv + float2(0.0, -ri.y), box)) * 0.11;
    sum += (streak_cov(atlas, samp, ink, uv + float2( r_uv.x, 0.0), box) +
            streak_cov(atlas, samp, ink, uv + float2(-r_uv.x, 0.0), box) +
            streak_cov(atlas, samp, ink, uv + float2(0.0,  r_uv.y), box) +
            streak_cov(atlas, samp, ink, uv + float2(0.0, -r_uv.y), box)) * 0.05;
    sum += (streak_cov(atlas, samp, ink, uv + float2( rd.x,  rd.y), box) +
            streak_cov(atlas, samp, ink, uv + float2(-rd.x,  rd.y), box) +
            streak_cov(atlas, samp, ink, uv + float2( rd.x, -rd.y), box) +
            streak_cov(atlas, samp, ink, uv + float2(-rd.x, -rd.y), box)) * 0.04;
    return sum;
}

// ── Archive dissolve (archive_dissolve.odin) ────────────────────────────────
// A settled row crumbles from its right end, where its Settle button is: each point of it goes when a
// threshold sweeping right to left passes its own value, which is its distance from the right end
// mixed with grainy noise (fine sand on soft clumps), so the front is ragged and grains go a little
// ahead of it. A thin ember line rides the front on whatever the row drew there. The particles that
// lift off are ordinary quads (archive_dissolve.odin); this only takes the row away.
static inline float dis_hash(float2 cell) {
    uint2 q = uint2(int2(cell) + int2(32768));
    uint h = q.x * 1597334677u ^ q.y * 3812015801u;
    h = (h ^ (h >> 16)) * 0x45d9f3bu;
    h ^= h >> 16;
    return float(h & 0xffffu) * (1.0 / 65535.0);
}
static inline float dis_vnoise(float2 p) {
    float2 i = floor(p), f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    return mix(mix(dis_hash(i), dis_hash(i + float2(1, 0)), f.x), mix(dis_hash(i + float2(0, 1)), dis_hash(i + float2(1, 1)), f.x), f.y);
}
// The point's value; the CPU's particles use the same mix (AD_JAGGED).
// `fill`: a plain rect (the row's backing): the line shows on it even where it is nearly clear.
static inline float4 dis_mask(float4 c, float2 sp, float4 rect, float progress, float seed, float4 ember, bool fill) {
    const float J = 0.26;
    float u = saturate((rect.x + rect.z - sp.x) / max(rect.z, 1.0));
    float2 o = float2(seed * 97.0, seed * 31.0);
    float n = 0.62 * dis_vnoise((sp + o) / 4.5) + 0.38 * dis_hash(floor((sp + o) / 0.75));
    float f = u * (1.0 - J) + n * J;
    float d = f - mix(-0.02, 1.02, progress);
    if (d < 0.0) return float4(0.0);
    float heat = 1.0 - smoothstep(0.0, 2.6 / max(rect.z, 1.0), d);
    float h = heat * heat * ember.a;
    float a = fill && c.a > 0.0 ? mix(c.a, max(c.a, 0.8), h) : c.a;
    return float4(mix(c.rgb * (a / max(c.a, 1e-4)), ember.rgb * a, h), a);
}

// ── iOS 6 materials (skin.odin, kinds 33, 34 and 36, uv.x from 20) ──────────
// The same words as the other shader file (shader.metal / plat/quad.shader): change both.
static inline float ios6_hash(float2 p) {
    float2 q = fract(p * float2(0.1031, 0.1030));
    q += dot(q, q.yx + 33.33);
    return fract((q.x + q.y) * q.x * 7.13);
}
// One set of threads: each `row` is a thread, lighter and darker along its length.
static inline float ios6_thread(float along, float row) {
    float x = along + ios6_hash(float2(row, 7.0)) * 91.0;
    float i = floor(x), f = x - i;
    f = f * f * (3.0 - 2.0 * f);
    return mix(ios6_hash(float2(i, row)), ios6_hash(float2(i + 1.0, row)), f) - 0.5;
}
static inline float ios6_linen(float2 p) {
    float2 c = floor(p);
    float w = ios6_thread(p.x / 34.0, c.y) + ios6_thread(p.y / 34.0, c.x + 4096.0);
    w += 0.55 * (ios6_thread(p.x / 9.0, c.y + 811.0) + ios6_thread(p.y / 9.0, c.x + 9001.0));
    return w;
}
static inline float ios6_box(float2 p, float2 b, float r) {
    r = min(r, min(b.x, b.y));
    float2 q = abs(p) - b + r;
    return length(max(q, float2(0.0, 0.0))) + min(max(q.x, q.y), 0.0) - r;
}
// A balloon with its tail at the bottom right (tail > 0.5): the body, and the sliver between two circles.
static inline float ios6_balloon(float2 p, float2 b, float r, float tail) {
    float d = ios6_box(p, b, r);
    if (tail < 0.5) return d;
    float2 q = p - b; // from the body's bottom right corner
    float lower = length(q - float2(1.0, -14.5)) - 14.2;
    float upper = 10.2 - length(q - float2(10.0, -11.2));
    return min(d, max(max(lower, upper), max(-12.0 - q.y, -11.0 - q.x)));
}
static inline float4 ios6_shade(float mode, float param, float2 local, float2 hs, float2 screen, float4 color, float4 border, float radius, float amount) {
    float2 white2 = float2(1.0, 1.0);
    float3 white = float3(1.0, 1.0, 1.0);
    float2 sz = max(hs * 2.0, white2);
    float2 n = saturate((local + hs) / sz);
    float top = local.y + hs.y, bot = hs.y - local.y;
    bool balloon = mode > 23.5 && mode < 24.5;
    float2 at = float2((balloon && param > 0.5 && param < 1.5) ? -local.x : local.x, local.y);
    float tail = (balloon && param < 1.5) ? 1.0 : 0.0;
    float d = balloon ? ios6_balloon(at, hs, radius, tail) : ios6_box(local, hs, radius);
    float aa = max(fwidth(d), 0.35);
    float cov = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
    float3 rgb = color.rgb;

    if (mode < 20.5) { // linen, woven in screen space so it stays still under a scrolling chat
        rgb = saturate(rgb + ios6_linen(screen) * amount);
        float a = color.a * cov;
        return float4(rgb * a, a);
    }
    if (mode < 21.5) { // a bar: pale for its first fifth, then down to its lower colour
        rgb = mix(rgb, border.rgb, smoothstep(0.15, 1.05, n.y));
        float a = color.a * cov;
        return float4(rgb * a, a);
    }

    // The rest stand out from what is under them: a hairline of light (or of shadow) below the edge.
    float under = balloon ? ios6_balloon(at - float2(0.0, 1.0), hs, radius, tail) : ios6_box(local - float2(0.0, 1.0), hs, radius);
    float below = (1.0 - smoothstep(-aa * 0.5, aa * 0.5, under)) * (1.0 - cov);
    float edge = smoothstep(-aa * 0.5, aa * 0.5, d + 1.0);

    if (mode < 22.5) { // a button. param: 0 plain gradient, 1 split gloss, + 10 while pressed
        bool down = param > 9.5;
        float gloss = down ? param - 10.0 : param;
        float3 lo = border.rgb;
        if (gloss > 0.5) rgb = n.y < 0.5 ? mix(rgb, mix(rgb, lo, 0.72), n.y * 2.0) : lo;
        else rgb = mix(rgb, lo, n.y);
        if (down) rgb *= 0.78 - 0.16 * exp(-top * 0.35);
        else rgb = mix(rgb, white, exp(-max(top - 1.0, 0.0) * 1.6) * 0.30);
        float3 rim = lo * mix(0.56, 0.66, n.y);
        rgb = mix(rgb, rim, edge);
        float a = color.a * cov;
        float b = 0.55 * color.a * below;
        return float4(rgb * a + white * b, a + b);
    }
    if (mode < 23.5) { // a switch's track, or a recessed field (param 1)
        bool field = param > 0.5;
        if (!field) { // the lower half catches the light, inside a capsule of its own
            float inner = ios6_box(local - float2(0.0, hs.y * 0.5), float2(hs.x - 2.5, hs.y * 0.5), hs.y * 0.5);
            float lit = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, inner);
            rgb = mix(rgb, white, lit * mix(0.10, 0.42, saturate(n.y * 2.0 - 1.0)));
        }
        rgb *= 1.0 - (field ? 0.26 : 0.42) * exp(-max(top - 1.0, 0.0) * (field ? 0.62 : 0.48));
        float3 rim = mix(border.rgb * 0.78, border.rgb, n.y);
        rgb = mix(rgb, rim, edge);
        float a = color.a * cov;
        float b = 0.60 * color.a * below;
        return float4(rgb * a + white * b, a + b);
    }
    if (mode < 24.5) { // a balloon: a gloss cap under its top edge, and light pooled along the bottom
        float cap_h = min(12.5, hs.y * 0.95);
        float cap = ios6_box(local - float2(0.0, -hs.y + 1.5 + cap_h * 0.5), float2(hs.x - 3.5, cap_h * 0.5), min(max(radius - 3.0, 2.0), cap_h * 0.5));
        float in_cap = 1.0 - smoothstep(-1.1, 0.6, cap);
        rgb = mix(rgb, white, in_cap * mix(0.74, 0.26, saturate((top - 1.5) / cap_h)) * amount);
        float pool = saturate(1.0 - (bot - 1.0) / 6.5);
        rgb = mix(rgb, white, pool * pool * 0.62 * amount);
        rgb = mix(rgb, border.rgb * mix(1.0, 0.76, smoothstep(0.0, 1.0, n.y)), edge);
        float a = color.a * cov;
        float b = 0.20 * color.a * below;
        return float4(rgb * a, a + b);
    }
    // An alert: deep blue glass, light over its top where a wide arc ends, and a pale rim.
    float arc = length((local - float2(0.0, -hs.y - hs.x * 2.2 + min(46.0, hs.y * 0.62))) / float2(1.0, 1.0)) - hs.x * 2.2;
    float sheen = 1.0 - smoothstep(-0.7, 0.7, arc);
    rgb = mix(rgb, white, sheen * mix(0.52, 0.16, saturate(top / 46.0)));
    float rim_in = smoothstep(-aa * 0.5, aa * 0.5, d + 2.0);
    rgb = mix(rgb, border.rgb, rim_in);
    float a = mix(color.a, 1.0, rim_in * 0.9) * cov;
    return float4(rgb * a, a);
}

// ── Luna materials (skin_luna.odin, kinds 33 and 34, uv.x from 30) ──────────
// The same words as the other shader file (shader.metal / plat/quad.shader): change both.
static inline float luna_near(float2 p, float2 a, float2 b) { // how far p is from the line a to b
    float2 v = b - a;
    return length(p - a - v * saturate(dot(p - a, v) / dot(v, v)));
}
// The face of a caption tile, 19 across: 0 blue, 1 red, 2 green. A plane of colour, dimmed at its four
// edges, lit at the top left, with a glow low on the right.
static inline float3 luna_tile(float which, float2 p) {
    float u = p.x / 19.0, v = p.y / 19.0;
    float l = exp(-p.x), t = exp(-p.y), r = exp(p.x - 19.0), b = exp(p.y - 19.0);
    float2 h = p - float2(2.0, 2.0), g = p - float2(13.7, 13.7);
    float hi = exp(-dot(h, h) / 9.0), lo = exp(-dot(g, g) / 32.5);
    if (which < 0.5) return float3(0.553, 0.689, 0.965) - float3(0.273, 0.260, 0.023) * u - float3(0.420, 0.353, 0.010) * v
        + float3(-0.081, 0.021, 0.026) * u * u + float3(0.158, 0.085, 0.050) * u * v + float3(0.087, 0.129, 0.009) * v * v
        - float3(0.248, 0.188, 0.007) * l - float3(0.211, 0.157, 0.0) * t - float3(0.007, 0.146, 0.383) * r - float3(0.116, 0.219, 0.377) * b
        + float3(0.140, 0.106, 0.018) * hi + float3(-0.038, 0.091, -0.010) * lo;
    if (which < 1.5) return float3(0.922, 0.598, 0.516) - float3(0.045, 0.155, 0.154) * u - float3(0.048, 0.307, 0.343) * v
        + float3(0.020, -0.104, -0.180) * u * u + float3(0.065, 0.104, 0.158) * u * v + float3(0.018, 0.060, 0.027) * v * v
        - float3(0.024, 0.190, 0.228) * l - float3(0.017, 0.175, 0.208) * t - float3(0.358, 0.093, 0.009) * r - float3(0.360, 0.185, 0.125) * b
        + float3(0.032, 0.139, 0.156) * hi + float3(0.011, 0.025, -0.060) * lo;
    return float3(0.451, 0.723, 0.450) + float3(0.086, -0.076, 0.081) * u - float3(0.296, 0.106, 0.292) * v
        - float3(0.376, 0.021, 0.371) * u * u + float3(0.135, 0.072, 0.137) * u * v + float3(0.007, -0.031, 0.003) * v * v
        - float3(0.192, 0.109, 0.193) * l - float3(0.201, 0.089, 0.200) * t - float3(0.0, 0.275, 0.0) * r - float3(0.105, 0.250, 0.106) * b
        + float3(0.199, 0.114, 0.200) * hi + float3(-0.076, 0.091, -0.077) * lo;
}
// What a tile shows, 21 across with its white line: how far p is outside it.
static inline float luna_glyph(float g, float2 p) {
    float2 mid = float2(10.5, 10.5);
    if (g < 0.5) return 9.0;
    if (g < 1.5) return ios6_box(p - float2(8.5, 15.5), float2(3.5, 1.5), 0.0); // minimise
    if (g < 2.5) return max(ios6_box(p - mid, float2(5.5, 5.5), 0.0), -ios6_box(p - float2(10.5, 11.5), float2(4.5, 3.5), 0.0)); // maximise
    if (g < 3.5) return min(luna_near(p, float2(6.2, 6.2), float2(14.8, 14.8)), luna_near(p, float2(14.8, 6.2), float2(6.2, 14.8))) - 1.15; // close
    if (g < 4.5) { // an arrow up
        float head = min(luna_near(p, float2(10.5, 5.6), float2(5.6, 10.5)), luna_near(p, float2(10.5, 5.6), float2(15.4, 10.5))) - 1.2;
        return min(head, ios6_box(p - float2(10.5, 11.0), float2(1.1, 5.4), 0.0));
    }
    if (g < 5.5) { // restore
        float back = max(ios6_box(p - float2(12.5, 8.5), float2(4.0, 3.5), 0.0), -ios6_box(p - float2(12.5, 9.5), float2(3.0, 1.5), 0.0));
        float front = max(ios6_box(p - float2(8.5, 12.5), float2(4.0, 3.5), 0.0), -ios6_box(p - float2(8.5, 13.5), float2(3.0, 1.5), 0.0));
        return min(max(back, -ios6_box(p - float2(8.5, 12.5), float2(4.0, 3.5), 0.0)), front);
    }
    return ios6_box(p - mid, float2(4.0, 4.0), 0.0); // stop
}
static inline float4 luna_shade(float mode, float param, float2 local, float2 hs, float4 color, float4 border, float radius, float amount) {
    float3 white = float3(1.0, 1.0, 1.0);
    float2 sz = max(hs * 2.0, float2(1.0, 1.0));
    float2 n = saturate((local + hs) / sz);
    float top = local.y + hs.y, bot = hs.y - local.y;
    bool square = mode < 30.5 && amount > 0.5 && local.y > 0.0; // only the top corners are round
    float d = ios6_box(local, hs, square ? 0.0 : radius);
    float aa = max(fwidth(local.y), 0.01);
    float cov = saturate(0.5 - d / aa);

    if (mode < 30.5) { // a gradient. param: 0 down, 1 across, 2 across from 45%
        float t = param < 0.5 ? n.y : (param < 1.5 ? n.x : saturate((n.x - 0.45) / 0.55));
        float a = mix(color.a, border.a, t) * cov;
        return float4(mix(color.rgb, border.rgb, t) * a, a);
    }
    if (mode < 31.5) { // a caption tile. param: its colour + 10 * what it shows; amount: 1 pointed at, 2 pressed; border.r: how far it fades
        float glyph = floor(param * 0.1 + 0.001);
        float k = sz.x / 21.0;
        float2 p = (local + hs) / k;
        float3 rgb = saturate(luna_tile(param - glyph * 10.0, clamp(p - float2(1.0, 1.0), float2(0.0, 0.0), float2(19.0, 19.0))));
        if (amount > 1.5) rgb *= 0.74;
        else if (amount > 0.5) rgb = saturate(rgb * 1.12 + float3(0.07, 0.07, 0.07));
        float3 pale = float3(0.478, 0.588, 0.875);
        rgb = mix(rgb, pale, border.r);
        rgb = mix(rgb, mix(white, pale, border.r), saturate(0.5 + (d + k) / aa));
        rgb = mix(rgb, white, saturate(0.5 - luna_glyph(glyph, p) * k / aa));
        float a = color.a * cov;
        return float4(rgb * a, a);
    }
    if (mode < 32.5) { // Back and Forward. param: 0 green, 1 grey; border.r: which way it points; amount as above
        float2 p = local / hs.x;
        float r = length(p);
        float fall = p.x * 0.5 + p.y * 0.85;
        float shine = saturate((-0.52 - p.x * 0.65 - p.y * 0.76) / 0.5) * (1.0 - smoothstep(0.86, 0.95, r));
        bool grey = param > 0.5;
        float3 rgb = mix(grey ? float3(0.765, 0.765, 0.757) : float3(0.424, 0.761, 0.184), grey ? float3(0.635, 0.635, 0.627) : float3(0.071, 0.686, 0.020), smoothstep(-0.05, 0.95, fall));
        rgb = mix(rgb, grey ? float3(0.930, 0.930, 0.925) : float3(0.875, 0.949, 0.863), shine);
        float3 rim = mix(grey ? float3(0.690, 0.690, 0.680) : float3(0.004, 0.706, 0.004), grey ? float3(0.470, 0.470, 0.460) : float3(0.012, 0.271, 0.004), smoothstep(-0.6, 0.8, fall));
        rgb = mix(rgb, rim, smoothstep(0.86, 0.97, r));
        if (amount > 1.5) rgb *= 0.78;
        else if (amount > 0.5) rgb = saturate(rgb * 1.10 + float3(0.05, 0.05, 0.05));
        float2 q = float2(p.x * border.r, p.y) * 11.0;
        float arrow = min(min(luna_near(q, float2(6.6, 0.0), float2(0.8, -5.6)), luna_near(q, float2(6.6, 0.0), float2(0.8, 5.6))) - 1.5, ios6_box(q, float2(6.6, 1.25), 0.0));
        rgb = mix(rgb, white, saturate(0.5 - arrow * hs.x / 11.0 / aa));
        float a = color.a * cov;
        return float4(rgb * a, a);
    }
    // A push button. param: 0 plain, 1 pointed at, 2 pressed, 3 the default one, 4 off.
    bool down = param > 1.5 && param < 2.5;
    bool off = param > 3.5;
    float3 rgb = n.y < 0.42 ? mix(float3(0.996, 0.996, 0.996), float3(0.965, 0.965, 0.953), n.y / 0.42) : mix(float3(0.965, 0.965, 0.953), float3(0.941, 0.941, 0.918), (n.y - 0.42) / 0.58);
    rgb = mix(rgb, float3(0.839, 0.816, 0.773), 0.95 * saturate(1.0 - (bot - 1.5) / 3.0));
    if (down) rgb = mix(float3(0.894, 0.890, 0.855), float3(0.949, 0.949, 0.945), n.y) - float3(0.10, 0.09, 0.08) * saturate(1.0 - (top - 1.5) / 2.0);
    if ((param > 0.5 && param < 1.5) || (param > 2.5 && param < 3.5)) {
        bool hot = param < 1.5;
        float3 hi = hot ? float3(1.0, 0.941, 0.812) : float3(0.808, 0.906, 1.0);
        float3 mid = hot ? float3(0.984, 0.780, 0.380) : float3(0.664, 0.765, 0.930);
        float3 lo = hot ? float3(0.898, 0.592, 0.0) : float3(0.412, 0.510, 0.933);
        rgb = mix(rgb, n.y < 0.5 ? mix(hi, mid, n.y * 2.0) : mix(mid, lo, n.y * 2.0 - 1.0), saturate(0.5 + (d + 3.0) / aa));
    }
    if (off) rgb = float3(0.961, 0.957, 0.918);
    rgb = mix(rgb, off ? float3(0.788, 0.780, 0.729) : float3(0.0, 0.235, 0.455), saturate(0.5 + (d + 1.0) / aa));
    float a = color.a * cov;
    float away = (1.0 - cov) * saturate(1.5 - d) * color.a; // etched into what it is on: a shade above it, light below
    float light = ((abs(local.x) - hs.x > abs(local.y) - hs.y) ? local.x : local.y) > 0.0 ? 0.40 * away : 0.0;
    float shade = light > 0.0 ? 0.0 : 0.07 * away;
    return float4(rgb * a + white * light, a + light + shade);
}

// A pipeline made for one kind of quad (big_quads.inc.m) has it here, and the compiler leaves out the rest.
constant float ONLY_KIND [[function_constant(0)]];
constant bool HAS_ONLY_KIND = is_function_constant_defined(ONLY_KIND);

static inline float4 diri_shade(
    VSOut in,
    texture2d<float> atlas,
    sampler samp,
    texture2d<float> img_atlas,
    sampler img_samp,
    texture2d<float> snap_tex,
    texture2d<float> video_tex,
    texture2d<float> zoom_tex,
    sampler zoom_samp
) {
    float ink = in.dis_p.z;
    // Per-quad hardware clip rect
    if (in.clip_rect.z > 0.0 && in.clip_rect.w > 0.0) {
        if (in.screen_pos.x < in.clip_rect.x ||
            in.screen_pos.y < in.clip_rect.y ||
            in.screen_pos.x > in.clip_rect.x + in.clip_rect.z ||
            in.screen_pos.y > in.clip_rect.y + in.clip_rect.w) {
            discard_fragment();
        }
    }

    // Kind 15: a glyph of the prompt carried from the home's composer (home_send.odin), with its
    // smear: the path it covered in the last instant, fading toward the tail. Red runs furthest
    // back and blue a little ahead, so the tail splits like light through the wave's lens. At rest
    // the smear is zero and it is kind 1 again. radius / border_width = smear in points (the way
    // it moves), border = the glyph's uv box, shadow_blur = how much of the split shows.
    if (in.kind > 14.5 && in.kind < 15.5) {
        float4 box = in.border_color;
        float2 duv = (box.zw - box.xy) / max(in.half_size * 2.0, float2(1e-3));
        float2 s = float2(in.radius, in.border_width) * duv;
        float c0 = streak_cov(atlas, samp, ink, in.uv, box);
        float3 acc = float3(0.0);
        float wsum = 0.0;
        // Taps start at a per-pixel offset, so a long smear reads as a blur and not a stack of copies.
        float j = fract(52.9829189 * fract(dot(in.position.xy, float2(0.06711056, 0.00583715))));
        for (int i = 0; i < 16; i++) {
            float f = (float(i) + j) / 16.0;
            float w = pow(1.0 - f * 0.92, 1.6);
            acc.r += w * streak_cov(atlas, samp, ink, in.uv + s * f, box);
            acc.g += w * streak_cov(atlas, samp, ink, in.uv + s * (f * 0.8), box);
            acc.b += w * streak_cov(atlas, samp, ink, in.uv + s * (f * 0.75 - 0.15), box);
            wsum += w;
        }
        float3 ch = max(float3(c0), acc / wsum * 0.7);
        float m = max(ch.r, max(ch.g, ch.b));
        if (m < 0.002) discard_fragment();
        float a = m * in.color.a;
        float d = (ch.r - ch.b) / m; // > 0 the tail, < 0 the lead
        float3 tint = d > 0.0 ? float3(1.0, 0.30, 0.34) : float3(0.28, 0.52, 1.0);
        float3 rgb = mix(in.color.rgb, tint, saturate(abs(d) * 1.4) * in.shadow_blur);
        return float4(rgb * a, a);
    }

    // Kind 22: one straight piece of a line (canvas_links.odin), ends cut square so the pieces of a
    // curve meet without overlapping. border = its two ends from the quad's centre; radius / border
    // width = thickness at either end; shadow_blur = distance along the whole line where it starts;
    // uv.x = dash period (0 = solid), uv.y = the part of a period that is drawn. Thinner than a
    // point it stays a point wide and gets fainter instead.
    if (in.kind > 21.5 && in.kind < 22.5) {
        float2 a = in.border_color.xy, b = in.border_color.zw, ab = b - a;
        float l2 = max(dot(ab, ab), 1e-6);
        float t = dot(in.local_pos - a, ab) / l2;
        if (t < 0.0 || t >= 1.0) discard_fragment();
        float len = sqrt(l2);
        float dist = abs((in.local_pos.x - a.x) * ab.y - (in.local_pos.y - a.y) * ab.x) / len;
        float w = mix(in.radius, in.border_width, t);
        float k = min(w, 1.0);
        w = max(w, 1.0);
        float cov = saturate(w * 0.5 - dist + 0.5) * k;
        if (in.uv.x > 0.0) {
            float s = in.shadow_blur + t * len;
            float q = s - floor(s / in.uv.x) * in.uv.x;
            float on = in.uv.x * in.uv.y;
            cov *= saturate(max(min(q, on - q), q - in.uv.x) + 0.5);
        }
        float a2 = in.color.a * cov;
        if (a2 < 0.002) discard_fragment();
        return float4(in.color.rgb * a2, a2);
    }

    if (in.kind > 31.5 && in.kind < 32.5) return copy_sheen(in.local_pos, in.half_size, in.uv, in.color.a, in.radius, in.border_width);

    if (in.kind > 36.5 && in.kind < 37.5) {
        float4 c = blades(in.local_pos, in.half_size, in.uv, in.color, in.border_color, float3(in.radius, in.border_width, in.shadow_blur), max(fwidth(in.local_pos.y), 0.01));
        if (c.a < 0.002) discard_fragment();
        return c;
    }

    // ── OS Skin Materials (skin.odin, Kinds 33..36) ──────────────────────────
    if (in.kind > 32.5 && in.kind < 36.5 && in.uv.x > 19.5) {
        float4 c = in.uv.x > 29.5
            ? luna_shade(in.uv.x, in.uv.y, in.local_pos, in.half_size, in.color, in.border_color, in.radius, in.border_width)
            : ios6_shade(in.uv.x, in.uv.y, in.local_pos, in.half_size, in.screen_pos, in.color, in.border_color, in.radius, in.border_width);
        if (c.a < 0.002) discard_fragment();
        return c;
    }
    // Kind 33: OS Chrome Surface Pattern
    //   uv.x: 0 = Aqua pinstripes, 1 = Aqua titlebar sheen + pinstripes,
    //         2 = Aqua recessed scrollbar track (uv.y > 0.5 = vertical), 3 = Aqua selection gloss,
    //         4 = Win7 DWM Aero Glass titlebar, 5 = Win7 Explorer Command Bar strip,
    //         6 = Win7 Aero Explorer selection (uv.y < 0.5) / hover (uv.y >= 0.5) pill,
    //         7 = Win7 Aero recessed scrollbar track, 8 = Win7 Aero pane/dialog backdrop.
    if (in.kind > 32.5 && in.kind < 33.5) {
        float d = sd_rounded_box(in.local_pos, in.half_size, in.radius);
        float aa = max(fwidth(d), 0.5);
        float cov = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
        if (cov < 0.002) discard_fragment();
        float2 sz = max(in.half_size * 2.0, float2(1.0));
        float2 n = saturate((in.local_pos + in.half_size) / sz);
        float mode = in.uv.x;
        float3 rgb = in.color.rgb;
        if (mode < 0.5) {
            // Luminous 4pt-period Jaguar pinstripes (balanced 50/50 airy milk-glass bands, screen-aligned).
            float wave = 0.5 + 0.5 * cos(in.screen_pos.y * 1.57079633);
            float stripe = smoothstep(0.22, 0.78, wave);
            rgb = mix(in.border_color.rgb, in.color.rgb, stripe);
        } else if (mode < 1.5) {
            // Aqua titlebar: luminous pinstripes + subtle vertical cylinder sheen + top highlight + bottom rule.
            float wave = 0.5 + 0.5 * cos(in.screen_pos.y * 1.57079633);
            float stripe = smoothstep(0.22, 0.78, wave);
            float3 base = mix(in.border_color.rgb, in.color.rgb, stripe);
            float sheen = mix(1.025, 0.965, smoothstep(0.0, 1.0, n.y));
            rgb = saturate(base * sheen);
            if (n.y * sz.y < 1.5) rgb = mix(rgb, float3(1.0), 0.65);
            if ((1.0 - n.y) * sz.y < 1.2) rgb = float3(0.61, 0.61, 0.61);
        } else if (mode < 2.5) {
            // Aqua recessed scrollbar track (vertical when uv.y > 0.5).
            float t = in.uv.y > 0.5 ? n.x : n.y;
            float left_sh = exp(-t * 5.0) * 0.12;
            float right_sh = exp(-(1.0 - t) * 7.0) * 0.07;
            float tm = (t - 0.55) / 0.35;
            float mid_hi = exp(-(tm * tm)) * 0.04;
            rgb = saturate(float3(0.955, 0.955, 0.958) - left_sh - right_sh + mid_hi);
            float edge_px = (in.uv.y > 0.5 ? n.x * sz.x : n.y * sz.y);
            if (edge_px < 1.0) rgb = float3(0.72, 0.72, 0.74);
        } else if (mode < 3.5) {
            // Aqua classic list selection highlight (#5290E3 -> #3875D7 with crisp top/bottom edges).
            float3 top_c = in.color.rgb;
            float3 bot_c = in.border_color.rgb;
            rgb = mix(top_c, bot_c, smoothstep(0.0, 1.0, n.y));
            if (n.y * sz.y < 1.0) rgb *= 0.92;
            if ((1.0 - n.y) * sz.y < 1.0) rgb *= 0.88;
        } else if (mode < 4.5) {
            // Mode 4: Refined Frosted Windows 7 Aero Glass Header (Settings dialog header & non-macOS fallback)
            float3 base = mix(in.color.rgb, in.border_color.rgb, smoothstep(0.0, 1.0, n.y) * 0.55);
            float top_px = n.y * sz.y;
            float hy = top_px / 54.0;
            float h_sheen = (1.0 - smoothstep(0.0, 0.48, hy)) * 0.28;
            rgb = mix(base, float3(1.0), h_sheen);
            // Subtle glass light catch (delicate whisper, never loud stripes)
            float diag = in.screen_pos.x * 0.5877 + in.screen_pos.y * 0.8090;
            float d1 = fmod(diag + 960.0, 560.0);
            float s1 = smoothstep(0.0, 28.0, d1) * (1.0 - smoothstep(48.0, 96.0, d1));
            rgb = mix(rgb, float3(1.0), s1 * 0.11);
            float a = saturate(in.color.a * cov);
            if (in.border_width > 0.5) {
                float inner_ring = smoothstep(-aa * 0.5, aa * 0.5, d + 2.0) * (1.0 - smoothstep(-aa * 0.5, aa * 0.5, d + 1.0));
                float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + 1.0) * cov;
                rgb = mix(rgb, float3(1.0), inner_ring * 0.80);
                a = mix(a, 0.88, inner_ring);
                rgb = mix(rgb, float3(0.08, 0.14, 0.22), bmask * 0.85);
                a = mix(a, 0.84, bmask);
            }
            return float4(saturate(rgb) * a, a);
        } else if (mode < 5.5) {
            // Mode 5: Exact 7.css #menubar periwinkle-silver sheen (#fff 20%, #f1f4fa 25..43%, #d4dbee 48%, #e6eaf6)
            float y = n.y;
            if (y < 0.22) {
                rgb = mix(float3(1.0, 1.0, 1.0), float3(0.945, 0.957, 0.980), smoothstep(0.18, 0.25, y));
            } else if (y < 0.46) {
                rgb = float3(0.945, 0.957, 0.980);
            } else {
                float u = saturate((y - 0.46) / 0.54);
                rgb = mix(float3(0.831, 0.859, 0.933), float3(0.902, 0.918, 0.965), smoothstep(0.0, 1.0, u));
            }
            if ((1.0 - n.y) * sz.y < 1.1) rgb = float3(0.71, 0.74, 0.80);
        } else if (mode < 6.5) {
            // Mode 6: Exact 7.css Aero Explorer Selection (uv.y < 0.5) & Hover (uv.y >= 0.5) Glass Pill
            bool is_hov = in.uv.y >= 0.5;
            rgb = mix(in.color.rgb, in.border_color.rgb, smoothstep(0.0, 1.0, n.y));
            float top_gl = (1.0 - smoothstep(0.0, 0.45, n.y)) * 0.30;
            rgb = mix(rgb, float3(1.0), top_gl);
            float inner_ring = smoothstep(-aa * 0.5, aa * 0.5, d + 2.0) * (1.0 - smoothstep(-aa * 0.5, aa * 0.5, d + 1.0));
            rgb = mix(rgb, float3(1.0), inner_ring * (is_hov ? 0.80 : 0.90));
            float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + 1.0) * cov;
            float3 bcol = is_hov ? float3(0.667, 0.867, 0.980) : float3(0.490, 0.635, 0.808);
            rgb = mix(rgb, bcol, bmask * 0.96);
        } else if (mode < 7.5) {
            // Mode 7: Windows 7 Aero Recessed Light-Silver Scrollbar Track (#E5E5E5 -> #F0F0F0)
            float t = in.uv.y > 0.5 ? n.x : n.y;
            rgb = mix(float3(0.898, 0.898, 0.898), float3(0.945, 0.945, 0.949), smoothstep(0.0, 0.28, t));
            rgb = mix(rgb, float3(0.961, 0.961, 0.965), smoothstep(0.55, 1.0, t));
            float edge_px = (in.uv.y > 0.5 ? n.x * sz.x : n.y * sz.y);
            if (edge_px < 1.0) rgb = float3(0.82, 0.83, 0.85);
        } else if (mode < 8.5) {
            // Mode 8: Windows 7 Aero Explorer Navigation Pane / Dialog Backdrop
            rgb = mix(in.color.rgb, in.border_color.rgb, smoothstep(0.0, 1.0, n.y));
            if (in.uv.y > 0.5 && in.border_width > 0.0) {
                // Classic Windows 7 Aero dialog frame: crisp inner white bevel + #5A7490 outer hairline
                float inner_ring = smoothstep(-aa * 0.5, aa * 0.5, d + 2.0) * (1.0 - smoothstep(-aa * 0.5, aa * 0.5, d + 1.0));
                rgb = mix(rgb, float3(1.0), inner_ring * 0.88);
                float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + in.border_width) * cov;
                rgb = mix(rgb, float3(0.36, 0.46, 0.57), bmask * 0.92);
            }
        } else {
            // Mode 9: Classic horizontal OS titlebar gradient (e.g. Win98 #000080 -> #1084D0).
            rgb = mix(in.color.rgb, in.border_color.rgb, n.x);
        }
        float a = in.color.a * cov;
        if (in.border_width > 0.0 && mode < 0.5 && in.border_color.a > 0.0) {
            float inner_d = d + in.border_width;
            float bmask = smoothstep(-aa * 0.5, aa * 0.5, inner_d) * cov;
            float ba = in.border_color.a * bmask;
            return float4(float3(0.68, 0.68, 0.70) * ba + rgb * a * (1.0 - ba), ba + a * (1.0 - ba));
        }
        return float4(rgb * a, a);
    }

    // Kind 34: OS Skin Glossy Controls (Aqua Gel & Windows 7 Aero Glass)
    //   uv.x: 0 = Aqua Blue Gel Pill, 1 = Aqua Clear Gel Pill, 2 = Aqua Scrollbar Thumb,
    //         3 = Aqua Traffic Light Orb, 4 = Aqua Popup Split-Cap,
    //         5 = Win7 Aero Split-Horizon Push Button, 6 = Win7 Aero Dropdown Button,
    //         7 = Win7 Aero Scrollbar Thumb with grip lines, 8 = Win7 Aero Window Caption Button.
    if (in.kind > 33.5 && in.kind < 34.5) {
        float variant = in.uv.x;
        float2 sz = max(in.half_size * 2.0, float2(1.0));
        float2 n = saturate((in.local_pos + in.half_size) / sz);
        // Variant 8 supports selective per-corner rounding via border_color = (tl, tr, br, bl)
        float eff_rad = in.radius;
        if (variant > 7.5) {
            float cm = (in.local_pos.y < 0.0)
                ? (in.local_pos.x < 0.0 ? in.border_color.r : in.border_color.g)
                : (in.local_pos.x < 0.0 ? in.border_color.a : in.border_color.b);
            eff_rad = in.radius * cm;
        }
        float d = sd_rounded_box(in.local_pos, in.half_size, eff_rad);
        float aa = max(fwidth(d), 0.5);
        float cov = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
        if (cov < 0.002) discard_fragment();

        if (variant > 7.5) {
            // Variant 8: Windows 7 Aero Window Caption Button (Min/Max glass or Ruby-Red Close)
            bool is_close = in.uv.y >= 9.5;
            float st = is_close ? (in.uv.y - 10.0) : in.uv.y; // 0 rest, 1 hover, 2 pressed, 3 inactive
            float y = n.y;
            float split = smoothstep(0.45, 0.49, y);
            float3 top_c, bot_c, bcol;
            if (is_close) {
                if (st > 2.5) {
                    top_c = mix(float3(0.84, 0.74, 0.74), float3(0.78, 0.65, 0.65), saturate(y / 0.48));
                    bot_c = mix(float3(0.72, 0.56, 0.56), float3(0.76, 0.62, 0.62), saturate((y - 0.48) / 0.52));
                    bcol  = float3(0.45, 0.45, 0.48);
                } else if (st > 1.5) {
                    top_c = mix(float3(0.82, 0.66, 0.58), float3(0.71, 0.46, 0.38), saturate(y / 0.48));
                    bot_c = mix(float3(0.49, 0.05, 0.01), float3(0.60, 0.14, 0.05), saturate((y - 0.48) / 0.52));
                    bcol  = float3(0.32, 0.10, 0.08);
                } else if (st > 0.5) {
                    top_c = mix(float3(0.99, 0.66, 0.59), float3(0.93, 0.44, 0.34), saturate(y / 0.48));
                    bot_c = mix(float3(0.83, 0.16, 0.04), float3(0.92, 0.32, 0.14), saturate((y - 0.48) / 0.52));
                    bcol  = float3(0.40, 0.14, 0.10);
                } else {
                    top_c = mix(float3(0.90, 0.66, 0.61), float3(0.81, 0.48, 0.42), saturate(y / 0.48));
                    bot_c = mix(float3(0.74, 0.24, 0.15), float3(0.82, 0.34, 0.23), saturate((y - 0.48) / 0.52));
                    bcol  = float3(0.34, 0.18, 0.16);
                }
            } else {
                if (st > 2.5) {
                    top_c = mix(float3(0.86, 0.90, 0.95), float3(0.80, 0.85, 0.91), saturate(y / 0.48));
                    bot_c = mix(float3(0.74, 0.80, 0.87), float3(0.79, 0.85, 0.91), saturate((y - 0.48) / 0.52));
                    bcol  = float3(0.46, 0.52, 0.58);
                } else if (st > 1.5) {
                    top_c = mix(float3(0.55, 0.68, 0.77), float3(0.44, 0.58, 0.69), saturate(y / 0.48));
                    bot_c = mix(float3(0.04, 0.16, 0.30), float3(0.08, 0.29, 0.48), saturate((y - 0.48) / 0.52));
                    bcol  = float3(0.14, 0.25, 0.36);
                } else if (st > 0.5) {
                    top_c = mix(float3(0.78, 0.91, 0.98), float3(0.64, 0.84, 0.96), saturate(y / 0.48));
                    bot_c = mix(float3(0.10, 0.42, 0.64), float3(0.16, 0.55, 0.78), saturate((y - 0.48) / 0.52));
                    bcol  = float3(0.18, 0.36, 0.50);
                } else {
                    top_c = mix(float3(0.88, 0.93, 0.98), float3(0.78, 0.86, 0.94), saturate(y / 0.48));
                    bot_c = mix(float3(0.60, 0.72, 0.84), float3(0.73, 0.82, 0.91), saturate((y - 0.48) / 0.52));
                    bcol  = float3(0.30, 0.40, 0.50);
                }
            }
            float3 rgb = mix(top_c, bot_c, split);
            // Side vignette depth for authentic beveled glass jewel feel
            float side_v = smoothstep(0.65, 1.0, abs(n.x * 2.0 - 1.0));
            rgb = mix(rgb, rgb * (is_close ? 0.74 : 0.86), side_v * 0.45);
            // Radiant bottom-center glow on hover/press (cyan for min/max, warm golden-peach for close!)
            if (st > 0.5 && st < 2.5) {
                float2 gp = float2((n.x - 0.5) * 1.4, (n.y - 1.08) * 1.25);
                float glow = saturate(1.0 - length(gp));
                glow = glow * glow;
                float3 gcol = is_close
                    ? (st > 1.5 ? float3(0.86, 0.75, 0.25) : float3(0.98, 0.92, 0.50))
                    : (st > 1.5 ? float3(0.08, 0.96, 0.98) : float3(0.22, 0.86, 0.92));
                rgb = mix(rgb, gcol, glow * (is_close ? 0.65 : 0.78));
            }
            // Crisp 1px inner white glass specular rim
            float inner_ring = smoothstep(-aa * 0.5, aa * 0.5, d + 2.0) * (1.0 - smoothstep(-aa * 0.5, aa * 0.5, d + 1.0));
            rgb = mix(rgb, float3(1.0), inner_ring * (st > 2.5 ? 0.45 : 0.74));
            // Crisp 1px dark outer hairline
            float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + max(in.border_width, 1.0)) * cov;
            rgb = mix(rgb, bcol, bmask * 0.94);
            float a = in.color.a * cov;
            return float4(rgb * a, a);
        }

        if (variant > 6.5) {
            // Variant 7: Windows 7 Aero Vertical Scrollbar Thumb with 3 etched center grip bars
            float st = in.uv.y; // 0..1 hover blend, 2.0 pressed
            float h = st > 1.5 ? 0.0 : saturate(st);
            bool pressed = st > 1.5;
            float x = n.x;
            float split = smoothstep(0.45, 0.49, x);
            float3 rest_l = mix(float3(0.949, 0.949, 0.949), float3(0.922, 0.922, 0.922), saturate(x / 0.47));
            float3 rest_r = mix(float3(0.867, 0.867, 0.867), float3(0.812, 0.812, 0.812), saturate((x - 0.47) / 0.53));
            float3 hov_l  = mix(float3(0.918, 0.965, 0.992), float3(0.851, 0.941, 0.988), saturate(x / 0.47));
            float3 hov_r  = mix(float3(0.745, 0.902, 0.992), float3(0.655, 0.851, 0.961), saturate((x - 0.47) / 0.53));
            float3 prs_l  = mix(float3(0.898, 0.957, 0.988), float3(0.769, 0.898, 0.965), saturate(x / 0.47));
            float3 prs_r  = mix(float3(0.596, 0.820, 0.937), float3(0.408, 0.702, 0.859), saturate((x - 0.47) / 0.53));
            float3 c_l = pressed ? prs_l : mix(rest_l, hov_l, h);
            float3 c_r = pressed ? prs_r : mix(rest_r, hov_r, h);
            float3 rgb = mix(c_l, c_r, split);
            // 3 crisp horizontal etched Aero grip lines centered inside thumb
            if (in.half_size.y >= 12.0 && abs(in.local_pos.x) <= max(1.5, in.half_size.x - 3.5)) {
                float ay = abs(in.local_pos.y);
                float g1 = 1.0 - smoothstep(0.0, 0.65, abs(ay - 0.0));
                float g2 = 1.0 - smoothstep(0.0, 0.65, abs(ay - 3.0));
                float gd = max(g1, g2);
                float gw1 = 1.0 - smoothstep(0.0, 0.65, abs(in.local_pos.y - 1.0));
                float gw2 = 1.0 - smoothstep(0.0, 0.65, abs(in.local_pos.y + 2.0));
                float gw3 = 1.0 - smoothstep(0.0, 0.65, abs(in.local_pos.y - 4.0));
                float gw = max(gw1, max(gw2, gw3));
                rgb = mix(rgb, float3(0.46, 0.52, 0.58), gd * 0.65);
                rgb = mix(rgb, float3(1.0), gw * 0.60);
            }
            // Crisp 1px inner white inset bevel + outer border
            float inner_ring = smoothstep(-aa * 0.5, aa * 0.5, d + 2.0) * (1.0 - smoothstep(-aa * 0.5, aa * 0.5, d + 1.0));
            rgb = mix(rgb, float3(1.0), inner_ring * 0.82);
            float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + 1.0) * cov;
            float3 bcol = pressed ? float3(0.173, 0.384, 0.545) : mix(float3(0.557, 0.561, 0.561), float3(0.235, 0.498, 0.694), h);
            rgb = mix(rgb, bcol, bmask * 0.95);
            float a = in.color.a * cov;
            return float4(rgb * a, a);
        }

        if (variant > 4.5) {
            // Variants 5 (Aero Push Button) & 6 (Aero Dropdown Trigger)
            // Exact 7.css razor-sharp 45% horizon split push button (_button.scss + _variables.scss)!
            bool is_drop = variant > 5.5;
            float st = in.uv.y; // 0 rest, 1 hover, 2 pressed, 3..4 primary pulsing, 5..6 primary hovered
            float y = n.y;
            float split = smoothstep(0.442, 0.458, y); // Razor-sharp 45% Windows 7 Aero horizon!
            float3 top_c, bot_c, bcol;
            float pulse = 0.0;
            bool is_pri = st >= 2.5;
            bool is_pressed = (st >= 1.5 && st < 2.5);
            bool is_hov = (st >= 0.5 && st < 1.5) || st >= 4.5;
            if (is_pressed) {
                top_c = mix(float3(0.898, 0.957, 0.988), float3(0.769, 0.898, 0.965), saturate(y / 0.45));
                bot_c = mix(float3(0.596, 0.820, 0.937), float3(0.408, 0.702, 0.859), saturate((y - 0.45) / 0.55));
                bcol  = float3(0.427, 0.569, 0.671); // #6d91ab
            } else if (is_hov || is_pri) {
                if (is_pri) pulse = saturate(is_hov ? st - 5.0 : st - 3.0);
                // Exact 7.css --w7-el-grad-h: #eaf6fd 45%, #bee6fd 45%, #a7d9f5
                top_c = float3(0.918, 0.965, 0.992);
                bot_c = mix(float3(0.745, 0.902, 0.992), float3(0.655, 0.851, 0.961), saturate((y - 0.45) / 0.55));
                bcol  = is_hov ? float3(0.235, 0.498, 0.694) : float3(0.333, 0.525, 0.639); // #3c7fb1 / #5586a3
            } else {
                // Exact 7.css --w7-el-grad: #f2f2f2 45%, #ebebeb 45%, #cfcfcf
                top_c = float3(0.949, 0.949, 0.949);
                bot_c = mix(float3(0.922, 0.922, 0.922), float3(0.812, 0.812, 0.812), saturate((y - 0.45) / 0.55));
                bcol  = float3(0.557, 0.561, 0.561); // #8e8f8f
            }
            float3 rgb = mix(top_c, bot_c, split);
            if (is_pressed) {
                float top_px = n.y * sz.y;
                float left_px = n.x * sz.x;
                rgb *= (1.0 - exp(-top_px * 1.1) * 0.18 - exp(-left_px * 1.2) * 0.08);
            } else {
                // Exact 7.css --w7-el-sd: inset 0 0 0 1px #fffc
                float inner_ring = smoothstep(-aa * 0.5, aa * 0.5, d + 2.0) * (1.0 - smoothstep(-aa * 0.5, aa * 0.5, d + 1.0));
                rgb = mix(rgb, float3(1.0), inner_ring * 0.88);
            }
            // Refined 7.css default button pulsing cyan inner border glow (`inset 0 0 2px 1px #34deffaa`)
            if (is_pri) {
                float glow_reach = mix(1.4, 2.6, pulse);
                float edge_in = max(0.0, -(d + 1.0));
                float glow = exp(-edge_in / glow_reach) * mix(0.45, 0.72, pulse);
                rgb = mix(rgb, float3(0.204, 0.871, 1.0), glow * 0.65);
            }
            if (is_drop && (is_hov || is_pressed)) {
                float sep_x = in.half_size.x - 20.0;
                if (abs(in.local_pos.x - sep_x) < 0.6) {
                    rgb = mix(rgb, float3(0.235, 0.498, 0.694), 0.55);
                }
            }
            float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + max(in.border_width, 1.0)) * cov;
            rgb = mix(rgb, bcol, bmask * 0.96);
            float a = in.color.a * cov;
            return float4(rgb * a, a);
        }

        if (variant > 2.5 && variant < 3.5) {
            // Variant 3: Authentic 2001 Jaguar Traffic Light Glass Orb
            float R = max(min(in.half_size.x, in.half_size.y), 1.0);
            float2 p = in.local_pos / R;
            float r = length(p);
            float orb_cov = 1.0 - smoothstep(1.0 - aa / R, 1.0, r);
            if (orb_cov < 0.002) discard_fragment();
            float inactive = in.uv.y;
            float3 base = mix(in.color.rgb, float3(0.84, 0.84, 0.85), inactive);
            // Deep spherical jewel shading from top meniscus to luminous bottom internal caustic
            float3 top_col = base * mix(0.62, 0.88, inactive);
            float3 mid_col = base * mix(0.95, 0.96, inactive);
            float3 bot_caustic = mix(base, float3(1.0, 1.0, 0.97), mix(0.66, 0.80, inactive));
            float3 rgb = mix(top_col, mid_col, smoothstep(-0.85, 0.05, p.y));
            float caustic_m = smoothstep(0.05, 0.72, p.y) * (1.0 - smoothstep(0.55, 0.98, abs(p.x)));
            rgb = mix(rgb, bot_caustic, caustic_m * 0.85);
            // Crisp dark rim shadow right inside the perimeter
            float rim_sh = smoothstep(0.70, 0.96, r);
            float3 rim_c = mix(base * 0.38, float3(0.42, 0.42, 0.44), max(inactive, 0.35));
            rgb = mix(rgb, rim_c, rim_sh * 0.85);
            // Crisp white top specular crescent drop
            float2 sp_p = float2(p.x / 0.52, (p.y + 0.44) / 0.30);
            float spec = (1.0 - smoothstep(0.55, 1.05, length(sp_p))) * smoothstep(0.05, -0.55, p.y);
            rgb = mix(rgb, float3(1.0), spec * mix(0.90, 0.95, inactive));
            // Crisp outer 1px metallic hairline
            float border_m = smoothstep(0.84, 0.94, r);
            float3 bcol = mix(in.border_color.rgb, float3(0.50, 0.50, 0.52), inactive);
            rgb = mix(rgb, bcol, border_m);
            float a = in.color.a * orb_cov;
            return float4(rgb * a, a);
        }

        if (variant > 1.5 && variant < 2.5) {
            // Variant 2: Vertical Aqua Blue Gel Scrollbar Thumb (90-degree rotated cylinder optics!)
            float x = n.x;
            float end_d = max(0.0, abs(in.local_pos.y) - max(0.0, in.half_size.y - in.half_size.x)) / max(in.half_size.x, 1.0);
            float3 rgb;
            if (x < 0.46) {
                rgb = mix(float3(0.24, 0.49, 0.84), float3(0.44, 0.70, 0.95), smoothstep(0.0, 0.46, x));
            } else {
                float u = (x - 0.46) / 0.54;
                rgb = mix(float3(0.36, 0.65, 0.93), float3(0.69, 0.91, 1.0), smoothstep(0.0, 0.82, u));
                rgb = mix(rgb, float3(0.54, 0.80, 0.97), smoothstep(0.82, 1.0, u));
            }
            // End-cap deeper cobalt refraction
            rgb = mix(rgb, float3(0.19, 0.42, 0.80), smoothstep(0.35, 1.0, end_d) * 0.55);
            // Left white glass specular strip inset from rounded ends
            float2 shb = max(float2(in.half_size.x * 0.42, in.half_size.y - 2.0), float2(1.0));
            float2 sp = in.local_pos - float2(-in.half_size.x * 0.34, 0.0);
            float sd = sd_rounded_box(sp, shb, min(shb.x, shb.y));
            float sm = 1.0 - smoothstep(-0.6, 0.6, sd);
            float gloss = sm * mix(0.76, 0.22, saturate(x / 0.46));
            rgb = mix(rgb, float3(1.0), gloss);
            // Crisp 1px Aqua blue border
            float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + 1.0) * cov;
            float3 bcol = mix(float3(0.18, 0.39, 0.74), float3(0.35, 0.54, 0.78), x);
            rgb = mix(rgb, bcol, bmask * 0.92);
            float a = in.color.a * cov;
            return float4(rgb * a, a);
        }

        // Variants 0 (Blue Gel), 1 (Clear White Gel), 4 (Popup Split-Cap: Clear left + Blue right)
        bool is_blue = (variant < 0.5);
        bool is_split = (variant > 3.5);
        float cap_x = in.half_size.x - 22.0;
        if (is_split && in.local_pos.x >= cap_x) is_blue = true;

        float y = n.y;
        float pulse = is_blue && !is_split ? saturate(in.uv.y) : 0.0;
        float state = !is_blue ? in.uv.y : 0.0; // 0 rest, 1 hover, 2 pressed
        float3 rgb;
        if (is_blue) {
            // Measured 10.2 Jaguar Blue Gel vertical profile:
            // Deep cobalt meniscus -> bright inset white specular cap -> mid-gel horizon -> luminous sky caustic
            float3 top_deep = mix(float3(0.11, 0.36, 0.80), float3(0.07, 0.30, 0.76), pulse * 0.40);
            float3 waist    = mix(float3(0.24, 0.56, 0.90), float3(0.18, 0.52, 0.94), pulse * 0.40);
            float3 caustic  = mix(float3(0.66, 0.90, 1.00), float3(0.78, 0.96, 1.00), pulse * 0.45);
            if (y < 0.47) {
                rgb = mix(top_deep, waist, smoothstep(0.0, 0.47, y));
            } else {
                float u = (y - 0.47) / 0.53;
                rgb = mix(waist * 0.94, caustic, smoothstep(0.0, 0.84, u));
                rgb = mix(rgb, float3(0.52, 0.80, 0.97), smoothstep(0.84, 1.0, u));
            }
            // Side capsule royal-blue meniscus refraction (classic Jaguar jelly look!)
            float side_d = max(0.0, abs(in.local_pos.x) - max(0.0, in.half_size.x - in.half_size.y)) / max(in.half_size.y, 1.0);
            if (is_split) side_d = max(0.0, (in.local_pos.x - (in.half_size.x - in.half_size.y)) / max(in.half_size.y, 1.0));
            rgb = mix(rgb, float3(0.11, 0.33, 0.75), smoothstep(0.22, 1.0, side_d) * 0.56);
        } else {
            // Measured 10.2 Jaguar Clear / White Gel button profile (Stop / Toolbar / Chips)
            float3 top_c   = state > 1.5 ? float3(0.70, 0.81, 0.94) : (state > 0.5 ? float3(0.80, 0.88, 0.97) : float3(0.83, 0.83, 0.85));
            float3 waist_c = state > 1.5 ? float3(0.66, 0.79, 0.94) : (state > 0.5 ? float3(0.84, 0.91, 0.98) : float3(0.88, 0.88, 0.90));
            float3 bot_c   = state > 1.5 ? float3(0.85, 0.93, 1.00) : (state > 0.5 ? float3(0.95, 0.98, 1.00) : float3(0.99, 0.99, 1.00));
            if (y < 0.47) {
                rgb = mix(top_c, waist_c, smoothstep(0.0, 0.47, y));
            } else {
                float u = (y - 0.47) / 0.53;
                rgb = mix(waist_c, bot_c, smoothstep(0.0, 0.82, u));
                rgb = mix(rgb, state > 0.5 ? float3(0.80, 0.88, 0.96) : float3(0.85, 0.85, 0.87), smoothstep(0.84, 1.0, u));
            }
        }

        // Sharp inset white glass specular reflection cap across upper ~43% of capsule
        float inset_x = min(in.half_size.y * 0.30, 3.8);
        float2 cap_hb = max(float2(in.half_size.x - inset_x, in.half_size.y * 0.42), float2(1.0));
        float2 cap_p  = in.local_pos - float2(0.0, -in.half_size.y * 0.46);
        float cap_r = min(max(in.radius - 2.0, 1.0), min(cap_hb.x, cap_hb.y));
        float cap_d = sd_rounded_box(cap_p, cap_hb, cap_r);
        float cap_m = (1.0 - smoothstep(-0.6, 0.6, cap_d)) * (1.0 - smoothstep(0.40, 0.46, y));
        float cap_k = cap_m * mix(is_blue ? 0.90 : 0.96, is_blue ? 0.24 : 0.36, saturate(y / 0.43));
        rgb = mix(rgb, float3(1.0), cap_k);

        // Split-cap seam divider for Aqua popup buttons
        if (is_split && abs(in.local_pos.x - cap_x) < 0.6) {
            rgb = mix(rgb, float3(0.42, 0.54, 0.74), 0.88);
        }

        // Crisp 1px outer Aqua hairline border (shifts cool Aqua blue on hover/press!)
        float bw = max(in.border_width, 1.0);
        float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + bw) * cov;
        float3 bcol = is_blue
            ? mix(float3(0.18, 0.34, 0.64), float3(0.38, 0.49, 0.60), y)
            : (state > 0.5
                ? mix(float3(0.34, 0.50, 0.72), float3(0.46, 0.60, 0.78), y)
                : mix(float3(0.48, 0.48, 0.50), float3(0.60, 0.60, 0.62), y));
        rgb = mix(rgb, bcol, bmask * 0.94);
        float a = in.color.a * cov;
        return float4(rgb * a, a);
    }

    // Kind 35: OS Skin Indeterminate Progress Bar
    //   uv.y >= 0: Mac OS X Aqua Barber-Pole (uv.x = phase sec, uv.y = stripe pitch).
    //   uv.y <  0: Windows 7 Aero Emerald-Green glossy progress bar with sweeping light highlight.
    if (in.kind > 34.5 && in.kind < 35.5) {
        float d = sd_rounded_box(in.local_pos, in.half_size, in.radius);
        float aa = max(fwidth(d), 0.5);
        float cov = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
        if (cov < 0.002) discard_fragment();
        float2 sz = max(in.half_size * 2.0, float2(1.0));
        float2 n = saturate((in.local_pos + in.half_size) / sz);
        float y = n.y;
        if (in.uv.y < 0.0) {
            // Exact 7.css Windows 7 Aero Progress Bar (_progressbar.scss):
            // Visible recessed silver-glass #D5D5D5 trough + glossy #0BD82C emerald-green marquee with sweeping highlight!
            float split = smoothstep(0.39, 0.43, y);
            // 1. Recessed silver-glass trough background
            float3 tr_top = mix(float3(0.953, 0.953, 0.953), float3(0.859, 0.859, 0.859), smoothstep(0.15, 0.40, y));
            float3 tr_bot = mix(float3(0.792, 0.792, 0.792), float3(0.835, 0.835, 0.835), saturate((y - 0.40) / 0.60));
            float3 trough = mix(tr_top, tr_bot, split);
            // Subtle end-cap inner shadows on the trough
            float edge_px = min(n.x * sz.x, (1.0 - n.x) * sz.x);
            trough *= (1.0 - exp(-edge_px * 0.14) * 0.16);
            // 2. Glossy #0BD82C emerald-green marquee fill gliding across the trough
            float sweep_c = fract(in.uv.x * 0.38) * 1.6 - 0.30;
            float fill_m = 1.0 - smoothstep(0.30, 0.44, abs(n.x - sweep_c));
            float3 gr_base = float3(0.043, 0.847, 0.173); // #0bd82c
            float3 gr_top = mix(float3(0.76, 0.98, 0.80), float3(0.42, 0.91, 0.50), saturate(y / 0.42));
            float3 gr_bot = mix(gr_base, float3(0.32, 0.94, 0.42), smoothstep(0.55, 1.0, y));
            float3 green = mix(gr_top, gr_bot, split);
            // Sweeping bright white highlight pulse inside the emerald green bar
            float core_dx = (n.x - sweep_c) / 0.14;
            float core = exp(-(core_dx * core_dx));
            green = mix(green, float3(0.95, 1.0, 0.96), core * 0.60);
            float3 rgb = mix(trough, green, fill_m);
            // Crisp inner #F3F3F3 rim + #8E8F8F outer border
            float inner_ring = smoothstep(-aa * 0.5, aa * 0.5, d + 2.0) * (1.0 - smoothstep(-aa * 0.5, aa * 0.5, d + 1.0));
            rgb = mix(rgb, float3(0.953, 0.953, 0.953), inner_ring * 0.55);
            float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + 1.0) * cov;
            rgb = mix(rgb, float3(0.557, 0.561, 0.561), bmask * 0.96);
            float a = in.color.a * cov;
            return float4(rgb * a, a);
        }
        float pitch = max(in.uv.y, 8.0);
        // 45-degree diagonal barber-pole stripes moving smoothly right-to-left
        float s = (in.local_pos.x + in.local_pos.y * 0.95) / pitch + in.uv.x * 1.45;
        float band = 0.5 + 0.5 * sin(s * 6.28318531);
        float stripe = smoothstep(0.24, 0.76, band);
        float3 blue_s  = mix(float3(0.22, 0.54, 0.92), float3(0.44, 0.76, 0.98), y);
        float3 white_s = mix(float3(0.89, 0.95, 1.00), float3(0.97, 0.99, 1.00), y);
        float3 rgb = mix(white_s, blue_s, stripe);
        // Cylindrical Aqua glass upper reflection + mid refractive waist + lower sky caustic
        float top_gloss = (1.0 - smoothstep(0.05, 0.48, y)) * smoothstep(0.0, 0.14, y);
        rgb = mix(rgb, float3(1.0), top_gloss * 0.62);
        float wy = (y - 0.50) / 0.12;
        float waist = exp(-(wy * wy));
        rgb *= (1.0 - waist * 0.10);
        float bot_glow = smoothstep(0.58, 0.90, y) * (1.0 - smoothstep(0.90, 1.0, y));
        rgb = mix(rgb, float3(0.74, 0.93, 1.00), bot_glow * 0.42);
        // Subtle recessed inner shadow along top edge + crisp 1px metallic border
        float inner_top = exp(-y * sz.y * 0.9) * 0.18;
        rgb *= (1.0 - inner_top);
        float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + 1.0) * cov;
        float3 bcol = mix(float3(0.48, 0.52, 0.58), float3(0.64, 0.66, 0.70), y);
        rgb = mix(rgb, bcol, bmask * 0.92);
        float a = in.color.a * cov;
        return float4(rgb * a, a);
    }

    // Kind 36: OS Skin Inset Text/Search Well
    //   uv.x < 0.5: Aqua Inset Well + Soft Translucent Aqua Focus Halo
    //   uv.x >= 0.5: Windows 7 Aero crisp 2px recessed white box (uv.y: 0 rest, 1 hover, 2 focus)
    if (in.kind > 35.5 && in.kind < 36.5) {
        float d = sd_rounded_box(in.local_pos, in.half_size, in.radius);
        float aa = max(fwidth(d), 0.5);
        float inside = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
        if (in.uv.x >= 0.5) {
            if (inside < 0.002) discard_fragment();
            float top_px = in.local_pos.y + in.half_size.y;
            float bot_px = in.half_size.y - in.local_pos.y;
            float st = in.uv.y; // 0 rest, 1 hover, 2 focused
            float3 rgb = in.color.rgb;
            // Subtle crisp 1px inner top recess shadow (#F2F4F8)
            rgb *= (1.0 - exp(-top_px * 1.4) * 0.045);
            // Authentic Windows 7 asymmetric 4-side border (#ABADB3 top / #E2E3EA sides / #E3E9EF bot)
            float3 top_b = st > 1.5 ? float3(0.239, 0.482, 0.678) : (st > 0.5 ? float3(0.341, 0.580, 0.749) : float3(0.671, 0.678, 0.702));
            float3 mid_b = st > 1.5 ? float3(0.643, 0.788, 0.890) : (st > 0.5 ? float3(0.773, 0.855, 0.929) : float3(0.886, 0.890, 0.918));
            float3 bot_b = st > 1.5 ? float3(0.718, 0.851, 0.929) : (st > 0.5 ? float3(0.780, 0.886, 0.945) : float3(0.890, 0.914, 0.937));
            float3 bcol = top_px < 1.8 ? top_b : (bot_px < 1.8 ? bot_b : mid_b);
            float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + 1.0) * inside;
            rgb = mix(rgb, bcol, bmask);
            float a = in.color.a * inside;
            return float4(rgb * a, a);
        }
        float focused = in.border_width > 0.5 ? 1.0 : 0.0;
        if (d > 0.0) {
            if (focused < 0.5 || in.shadow_blur <= 0.1) discard_fragment();
            float k = d / max(in.shadow_blur * 0.55, 1.0);
            float halo = exp(-k * k) * 0.72 * in.border_color.a * (1.0 - inside);
            if (halo < 0.003) discard_fragment();
            return float4(in.border_color.rgb * halo, halo);
        }
        float2 sz = max(in.half_size * 2.0, float2(1.0));
        float top_px  = in.local_pos.y + in.half_size.y;
        float side_px = in.half_size.x - abs(in.local_pos.x);
        float3 rgb = in.color.rgb;
        // Authentic 10.2 Jaguar top/left recessed inner shadow
        float top_sh  = exp(-top_px * 0.95) * 0.24;
        float side_sh = exp(-side_px * 1.25) * 0.10;
        rgb *= (1.0 - top_sh - side_sh);
        // Crisp 1px inset hairline border (tinted Aqua blue when focused)
        float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + 1.0) * inside;
        float3 rest_b = mix(float3(0.54, 0.54, 0.56), float3(0.72, 0.72, 0.74), saturate(top_px / sz.y));
        float3 foc_b  = mix(float3(0.36, 0.60, 0.87), float3(0.52, 0.74, 0.94), saturate(top_px / sz.y));
        rgb = mix(rgb, mix(rest_b, foc_b, focused), bmask);
        float a = in.color.a * inside;
        return float4(rgb * a, a);
    }

    if (in.kind > 30.5 && in.kind < 31.5) {
        float4 c = voice_rim(in.local_pos, in.half_size, in.uv, in.color, in.border_color, in.radius, in.border_width, in.shadow_blur);
        if (c.a < 0.002) discard_fragment();
        return c;
    }

    // Kind 30: a message thrown as a snowball (christmas.odin), and the snow round its bubble where it
    // hits. uv.x = 1 in dark themes, plus 10 for the splat. The ball: uv.y = how far it has turned. The
    // splat: the bubble is the quad less 26 points a side, and nothing is drawn over it; uv.y = which
    // splat, color.r = how far out it is, color.g = how much has slid off, color.b = the bubble's corners / 64.
    if (in.kind > 29.5 && in.kind < 30.5) {
        bool ball = in.uv.x < 5.0;
        float dark = ball ? in.uv.x : in.uv.x - 10.0;
        float3 lit = mix(float3(1.0, 1.0, 1.0), float3(0.955, 0.972, 1.0), dark);
        float3 low = mix(float3(0.60, 0.69, 0.83), float3(0.50, 0.59, 0.75), dark);
        float px = max(fwidth(in.local_pos.y), 0.25);
        float cov = 0.0, k = 0.0;
        float2 g = in.local_pos;
        if (ball) {
            float R = in.half_size.y * 0.8;
            float cs = cos(in.uv.y), sn = sin(in.uv.y);
            float2 p = in.local_pos / R, s = float2(p.x * cs + p.y * sn, p.y * cs - p.x * sn); // s turns with it
            float len = length(p);
            float2 dir = s / max(len, 0.001);
            float rim = 0.98 + 0.20 * (face_noise(dir * 1.6 + float2(7.0, 7.0)) - 0.5) + 0.10 * (face_noise(dir * 4.0 + float2(20.0, 20.0)) - 0.5);
            float up = sqrt(max(1.0 - len * len / (rim * rim), 0.0));
            float light = dot(float3(p, up), float3(-0.42, -0.70, 0.58));
            light += (face_noise(s * 2.4 + float2(30.0, 30.0)) - 0.5) * 0.55 + (face_noise(s * 5.5 + float2(50.0, 50.0)) - 0.5) * 0.35;
            k = 1.0 - smoothstep(-0.35, 0.75, light);
            k = max(k, (1.0 - dark) * 0.8 * smoothstep(rim - 0.16, rim, len));
            cov = saturate((rim - len) * R / px + 0.5);
            g = s * R;
        } else {
            float2 h = max(in.half_size - float2(26.0, 26.0), float2(1.0, 1.0));
            float rad = min(in.color.b * 64.0, min(h.x, h.y));
            float2 q = abs(in.local_pos) - h + float2(rad, rad), o = max(q, float2(0.0, 0.0));
            float d = length(o) + min(max(q.x, q.y), 0.0) - rad;
            float2 way = o / max(length(o), 0.001) * float2(in.local_pos.x < 0.0 ? -1.0 : 1.0, in.local_pos.y < 0.0 ? -1.0 : 1.0);
            float2 e = in.local_pos - way * d + float2(400.0, 400.0) + in.uv.y * 91.0; // the nearest place on the bubble's edge
            float big = smoothstep(0.22, 0.95, face_noise(e * 0.062)), thin = face_noise(e * 0.21); // clumps, and bare places between
            float reach = in.color.r * (19.0 * big + 5.0 * thin - 1.0) * (1.0 - 0.6 * in.color.g);
            reach += in.color.g * 6.0 * big * max(way.y, 0.0); // it sags as it goes
            k = smoothstep(0.1, 1.0, d / max(reach, 0.5)) * 0.8 + 0.12 * step(0.0, in.local_pos.y);
            cov = saturate((reach - d) / px + 0.5) * saturate(d / px + 0.5);
        }
        if (cov < 0.004) discard_fragment();
        float3 c = mix(lit, low, k * 0.9);
        c = saturate(c + (face_noise(g * 1.7 + float2(200.0, 200.0)) - 0.5) * 0.10);
        float a = in.color.a * cov;
        return float4(c * a, a);
    }

    // Kind 29: what a mention wears (christmas.odin). uv.x = 0 a Santa hat, 10 a bow,
    // plus how far the hat's tip is thrown over; uv.y = its tilt, radians. The quad is 22 by 22 units of
    // the drawing whatever its size, so it scales with it.
    if (in.kind > 28.5 && in.kind < 29.5) {
        float2 e = in.local_pos / in.half_size * 11.0;
        float cs = cos(in.uv.y), sn = sin(in.uv.y);
        float2 p = float2(e.x * cs + e.y * sn, e.y * cs - e.x * sn);
        float px = max(fwidth(e.y), 0.05);
        float3 white = float3(0.97, 0.975, 0.985);
        float3 c = in.color.rgb;
        float cov = 0.0;
        if (in.uv.x < 5.0) {
            float v = saturate((1.4 - p.y) / 7.6); // 0 at the brim, 1 at the tip
            float mid = -(3.2 + in.uv.x * 2.0) * v * v; // it hangs over to the left
            float wide = 4.3 * pow(max(1.0 - v, 0.0), 0.8) + 0.35;
            float cone = max(abs(p.x - mid) - wide, max(p.y - 1.8, -6.2 - p.y)) * 0.85;
            float2 q = abs(p - float2(0.0, 2.0)) - float2(4.1, 0.35);
            float brim = length(max(q, float2(0.0, 0.0))) + min(max(q.x, q.y), 0.0) - 1.35;
            float pom = length(p - float2(-(3.2 + in.uv.x * 2.0) - 0.3, -6.0)) - 1.75;
            float a_cone = saturate(0.5 - cone / px), a_brim = saturate(0.5 - brim / px), a_pom = saturate(0.5 - pom / px);
            float side = saturate((p.x - mid) / max(wide, 0.5) * 0.5 + 0.5);
            c = c * (1.08 - 0.40 * side);
            c = mix(c, white * (1.0 - 0.13 * saturate((p.y - 2.0) / 1.5)), a_brim);
            c = mix(c, white * (1.0 - 0.13 * saturate((p.y + 6.0) / 1.7)), a_pom);
            cov = max(a_cone, max(a_brim, a_pom));
        } else {
            float2 m = float2(abs(p.x), p.y); // both loops at once
            float2 l = m - float2(3.7, -1.5);
            l = float2(l.x * 0.92 - l.y * 0.39, l.y * 0.92 + l.x * 0.39);
            float loop = (length(l / float2(3.5, 2.3)) - 1.0) * 2.3;
            float hole = (length((l - float2(0.5, 0.1)) / float2(1.7, 0.85)) - 1.0) * 0.85;
            float2 t0 = m - float2(0.6, 0.6), t1 = float2(2.7, 4.6);
            float tail = length(t0 - t1 * saturate(dot(t0, t1) / dot(t1, t1))) - 0.95;
            float knot = length(p / float2(1.0, 0.9)) - 1.75;
            float a_hole = saturate(0.5 - hole / px), a_knot = saturate(0.5 - knot / px);
            c = mix(c * (1.05 - 0.10 * saturate(p.y * 0.3)), c * 0.62, a_hole);
            c = mix(c, in.color.rgb * 1.14, a_knot);
            cov = max(saturate(0.5 - min(loop, tail) / px), a_knot);
        }
        if (cov < 0.004) discard_fragment();
        float a = in.color.a * cov;
        return float4(saturate(c) * a, a);
    }

    // Kind 28: snow lying on the composer (christmas.odin), one column of it. border = how deep it is
    // before, at the start of, at the end of and after the column; radius = the box's corners;
    // border_width = where on the box the column starts; shadow_blur = the box's width; uv.x = 1 in dark
    // themes. The quad starts 12 points above the box; on the
    // canvas all of it is scaled, and sc says how much.
    if (in.kind > 27.5 && in.kind < 28.5) {
        float sc = max(in.half_size.y * 2.0 - in.radius, 0.5) / 12.0, rad = in.radius / sc, wide = in.shadow_blur / sc;
        float xl = in.local_pos.x + in.half_size.x, t = xl / (in.half_size.x * 2.0);
        float X = (in.border_width + xl) / sc, y = (in.local_pos.y + in.half_size.y) / sc - 12.0;
        float4 q = in.border_color;
        float h = max(0.5 * (2.0 * q.y + (q.z - q.x) * t + (2.0 * q.x - 5.0 * q.y + 4.0 * q.z - q.w) * t * t + (3.0 * q.y - q.x - 3.0 * q.z + q.w) * t * t * t), 0.0);
        float edge = rad - min(min(X, wide - X), rad);
        float base = rad - sqrt(max(rad * rad - edge * edge, 0.0)); // the box's own top edge
        float some = saturate(h * 0.5);
        float top = h + ((face_noise(float2(X * 0.55, 3.0)) - 0.5) * 1.5 + (face_noise(float2(X * 0.16, 9.0)) - 0.5) * 1.8) * some;
        float hang = (0.7 + 2.2 * face_noise(float2(X * 0.13, 21.0))) * some; // over the edge, unevenly
        float px = max(fwidth(y), 0.25);
        float cov = saturate((y - base + top) / px + 0.5) * saturate((base + hang - y) / px + 0.5) * saturate(h * 2.0);
        if (cov < 0.004) discard_fragment();
        float k = saturate((y - base + top) / max(top + hang, 1.0)); // 0 its top, 1 its underside
        float dark = in.uv.x;
        float3 lit = mix(float3(1.0, 1.0, 1.0), float3(0.955, 0.972, 1.0), dark);
        float3 low = mix(float3(0.66, 0.74, 0.86), float3(0.56, 0.65, 0.80), dark);
        float3 c = mix(lit, low, smoothstep(0.15, 1.0, k) * 0.85);
        c = mix(c, low, (1.0 - dark) * 0.75 * (1.0 - smoothstep(0.0, 1.3, y - base + top))); // white on white: a thin edge
        float speck = face_noise(float2(X, y) * 1.9) - 0.5;
        c = saturate(c + speck * 0.10);
        float a = in.color.a * cov;
        return float4(c * a, a);
    }

    // Kind 14: the open attachment at full size (attachment_zoom.odin). uv is the crop, which with
    // the rect and radius morphs per frame from the thumbnail's square to the whole image. Mipmapped,
    // so it doesn't shimmer while still small, and premultiplied as CoreGraphics decoded it.
    if (in.kind > 13.5 && in.kind < 14.5) {
        float d = sd_rounded_box(in.local_pos, in.half_size, in.radius);
        float aa = max(fwidth(d), 0.5);
        float cov = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
        if (cov < 0.002) discard_fragment();
        return zoom_tex.sample(zoom_samp, in.uv) * (in.color.a * cov);
    }

    // Kind 13: one goal-beam layer (goal_beam.odin). color = layer, dark, sm, opacity; uv = turn,
    // hue degrees; border = brightness, saturation, inset-shadow alpha, edge fade px; shadow_blur =
    // inset-shadow or bloom blur.
    if (in.kind > 12.5 && in.kind < 13.5) {
        float4 c = beam_layer(in.local_pos, in.half_size, in.radius, in.border_width, in.color.r, in.color.g, in.color.b,
                              in.uv.x, in.uv.y, in.border_color.r, in.border_color.g, in.border_color.b, in.border_color.a, in.shadow_blur);
        c *= saturate(in.color.a);
        if (c.a < 0.002) discard_fragment();
        return c;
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

    if (in.kind > 22.5 && in.kind < 23.5) {
        float4 f = face_shade(in.local_pos, in.half_size, in.color, in.uv, in.border_color, in.shadow_blur);
        if (f.a < 0.002) discard_fragment();
        return f;
    }

    // Kind 20: the breath (approval_breath.odin), the edge light of a sidebar row whose agent waits
    // for the person. The quad is the rounded rect grown by shadow_blur on every side. The
    // light is the welcome wave's rim (wave.metal): a band inside the edge that thickens and thins in
    // slow lumps travelling round it, a hairline on the edge and a faint halo outside, each colour
    // channel set a little apart (the spectral split, widest where the band is thickest).
    // color = tint and level, border_width = band width, uv.x = breath clock, uv.y = 1 in dark
    // themes. border.rg = the spot the light gathers round (from the quad's centre), border.b = its
    // reach.
    if (in.kind > 19.5 && in.kind < 20.5) {
        float2 p = in.local_pos;
        float m = in.shadow_blur;
        float2 hb = max(in.half_size - m, float2(1.0));
        float d = sd_rounded_box(p, hb, in.radius);
        // Deep inside nothing is lit: leave before the edge maths.
        if (d > m || d < -in.border_width * 4.0) discard_fragment();
        float t = in.uv.x;
        float dark = in.uv.y;
        float ang = atan2(p.y / hb.y, p.x / hb.x);
        float lump = 0.5 + 0.5 * sin(ang * 2.0 + t * 0.31) * cos(ang * 3.0 - t * 0.19 + 1.3);
        float thick = in.border_width * (0.55 + 0.9 * lump);
        float split = 0.35 + 0.9 * lump; // points between neighbouring channels
        float3 dd = float3(d + split, d, d - split); // red outermost, blue innermost
        float3 inside = 1.0 - smoothstep(-0.6, 0.6, dd);
        float3 k = max(-dd, 0.0) / thick;
        float3 band = exp(-k * k) * inside * (0.55 + 0.45 * lump);
        float3 ho = max(dd, 0.0) / (m * 0.45);
        float3 halo = exp(-ho * ho) * (1.0 - inside) * 0.2;
        float hair = (1.0 - smoothstep(0.4, 1.3, abs(d + 0.6))) * (0.3 + 0.35 * lump);
        float3 light = (band + halo + hair) * in.color.a;
        float q = length(p - float2(in.border_color.r, in.border_color.g)) / max(in.border_color.b, 1.0);
        light *= 0.03 + 0.97 * exp(-q * q);
        // The wave's "colorful" palette, slowly round the edge, under the waiting tint.
        const float3 pal[7] = {
            float3(1.0, 0.788, 0.082), float3(0.494, 0.769, 1.0), float3(0.706, 0.157, 0.902),
            float3(0.922, 0.392, 0.627), float3(1.0, 0.690, 0.478), float3(0.604, 0.627, 1.0),
            float3(0.498, 0.851, 0.933)};
        float x = fract(ang * 0.15915494 + 0.5 + t * 0.025) * 7.0;
        int i = min(int(x), 6);
        float f = fract(x);
        float3 hue = mix(pal[i], pal[i == 6 ? 0 : i + 1], f * f * (3.0 - 2.0 * f));
        float3 col = mix(in.color.rgb, hue, 0.35);
        col = mix(col, float3(1.0), hair / max(band.g + halo.g + hair, 1e-3) * 0.5 * dark);
        float peak = mix(0.22, 0.3, dark);
        float3 rgb = col * light * peak;
        float lum = (light.r + light.g + light.b) * (1.0 / 3.0) * peak;
        // Dark themes add the light; light themes lay it over, so it shows on white.
        float a = saturate(lum * mix(1.0, 0.3, dark));
        float n = fract(52.9829189 * fract(dot(in.position.xy, float2(0.06711056, 0.00583715)))) - 0.5;
        rgb = max(rgb + n * (1.5 / 255.0) * step(0.002, lum), 0.0);
        if (a < 0.001 && lum < 0.001) discard_fragment();
        return float4(rgb, a);
    }

    // Kind 21: a state edge (state_edge.odin), round a sidebar row or a canvas card. The quad is the
    // rounded rect grown by shadow_blur on every side. border.r = mode: 0 = working, a dotted line
    // round the edge whose dots light in two short runs that march (border.g = the runs' head, in
    // dots; border.b = dot spacing; border.a = dot radius; border_width = how far inside the edge the
    // dots sit); 1 = done, a still ring on the edge with a soft halo outside, which a single light
    // draws in from the left end to the right (border.g = how far, 0..1; 1 = at rest). color = tint
    // and level, uv.x = 1 in dark themes, uv.y = 1 under Reduce Motion (the dots hold still).
    if (in.kind > 20.5 && in.kind < 21.5) {
        float2 p = in.local_pos;
        float m = in.shadow_blur;
        float2 hb = max(in.half_size - m, float2(1.0));
        float rr = min(in.radius, min(hb.x, hb.y));
        float d = sd_rounded_box(p, hb, rr);
        if (d > m || d < -m) discard_fragment();
        float per = 4.0 * (hb.x - rr) + 4.0 * (hb.y - rr) + 6.28318531 * rr;
        float s = edge_s(p, hb, rr);
        float dark = in.uv.x;
        if (in.border_color.r < 0.5) {
            float n = max(floor(per / max(in.border_color.b, 1.0) + 0.5), 6.0);
            float gap = per / n;
            float kf = floor(s / gap + 0.5);
            float dist = length(float2(s - kf * gap, d + in.border_width));
            float rad = in.border_color.a;
            float cov = 1.0 - smoothstep(rad - 0.55, rad + 0.55, dist);
            if (cov < 0.002) discard_fragment();
            float k = kf - n * floor(kf / n);
            float lit = in.uv.y > 0.5 ? 0.62 : edge_dot_level(k, n, in.border_color.g);
            float a = cov * lit * in.color.a;
            return float4(in.color.rgb * a, a);
        }
        float ring = 1.0 - smoothstep(0.25, 1.0, abs(d + 0.6));
        float ho = max(d, 0.0) / (m * 0.45);
        float halo = exp(-ho * ho) * 0.3 * smoothstep(-0.5, 0.5, d);
        float hi = max(-d, 0.0) / (m * 0.25);
        float inner = exp(-hi * hi) * 0.1;
        float rest = ring * 0.65 + halo + inner;
        float pr = saturate(in.border_color.g);
        float lit = rest;
        float spot = 0.0;
        if (pr < 1.0) {
            float ex = hb.x - rr, ey = hb.y - rr, qa = 1.57079633 * rr;
            float dl = abs(s - (3.0 * ex + 3.0 * qa + 3.0 * ey)); // from the left end, either way round
            dl = min(dl, per - dl);
            float e = pr * pr * (3.0 - 2.0 * pr);
            float behind = e * (per * 0.5 + 48.0) - dl;
            spot = exp(-(behind / 16.0) * (behind / 16.0));
            lit = rest * smoothstep(-6.0, 28.0, behind) + spot * (ring * 0.9 + halo * 1.8 + inner * 2.5);
        }
        lit *= in.color.a;
        if (lit < 0.002) discard_fragment();
        float3 col = mix(in.color.rgb, float3(1.0), spot * 0.55 * dark);
        float a = saturate(lit * mix(1.0, 0.45, dark));
        float n = fract(52.9829189 * fract(dot(in.position.xy, float2(0.06711056, 0.00583715)))) - 0.5;
        float3 rgb = max(col * lit * mix(0.9, 0.75, dark) + n * (1.5 / 255.0), 0.0);
        return float4(rgb, a);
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

    // Kind 25: Streaming Soft Mask glyph (stream_soft_mask.odin). Continuous 120Hz gradient
    // feather + decoupled 13-tap optical blur (clears ahead of opacity so text never feels foggy).
    // border_color.r = line head X (pt), border_color.g = mask width (pt), shadow_blur = max blur (pt).
    if (in.kind > 24.5 && in.kind < 25.5) {
        float dist_behind = (in.border_color.g < 0.0) ? (in.screen_pos.x - in.border_color.r) : (in.border_color.r - in.screen_pos.x);
        if (dist_behind <= 0.0) discard_fragment();
        float mask_w = max(abs(in.border_color.g), 1.0);
        float p = saturate(dist_behind / mask_w);
        float u = 1.0 - p;
        float opacity = 1.0 - u * u * u;
        float blur_pt = in.shadow_blur * pow(u, 2.8);
        float4 box = in.uv_bounds;
        float cov;
        if (blur_pt > 0.04) {
            float2 duv = (box.zw - box.xy) / max(in.half_size * 2.0, float2(1e-3));
            cov = soft_mask_blur(atlas, img_samp, ink, in.uv, box, float2(blur_pt) * duv);
        } else {
            cov = streak_cov(atlas, samp, ink, in.uv, box);
        }
        if (cov < 0.002) discard_fragment();
        float a = cov * in.color.a * opacity;
        if (a < 0.002) discard_fragment();
        return float4(in.color.rgb * a, a);
    }

    // Kind 26: a glyph near the cut of a long sent message that is opening or closing
    // (user_fold.odin). border = the cut's y, the band above it, and the smear in points, signed the
    // Kind 27: Analytical radial launch ring (launch_ring.odin).
    // color = (track_rgb, overall_alpha); border = (slice_count, sel_turn, sel_alpha, rim_turn);
    // radius = r_outer, border_width = r_hub, shadow_blur = dark_mode + 2*glass_mode, uv.y = rim_w.
    if (in.kind > 26.5 && in.kind < 27.5) {
        float2 p = in.local_pos;
        float r = length(p);
        float aa = max(fwidth(r), 0.5);
        float r_out = max(in.radius, 4.0);
        float outer_cov = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, r - r_out);
        if (outer_cov < 0.002) discard_fragment();

        float r_hub = in.border_width;
        float rim_w = max(in.uv.y, 1.0);
        float r_track = max(r_out - rim_w, r_hub + 2.0);
        float glass = in.shadow_blur >= 1.5 ? 1.0 : 0.0;
        float dark = (in.shadow_blur - glass * 2.0) > 0.5 ? 1.0 : 0.0;
        float count = max(in.border_color.r, 1.0);
        float sel_turn = in.border_color.g;
        float sel_a = saturate(in.border_color.b);
        float rim_turn = in.border_color.a;

        float turn = fract(atan2(p.x, -p.y) / 6.28318531 + 1.0);
        float da_sel = abs(fract(turn - sel_turn + 0.5) - 0.5);
        float da_rim = abs(fract(turn - rim_turn + 0.5) - 0.5);

        float in_hub = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, r - r_hub);
        float in_bezel = smoothstep(-aa * 0.5, aa * 0.5, r - r_track);
        float in_track = saturate((1.0 - in_hub) * (1.0 - in_bezel));

        float3 track_rgb = in.color.rgb;
        float3 bezel_rgb = dark > 0.5 ? track_rgb * 0.68 : track_rgb * 0.935;
        float3 hub_rgb = dark > 0.5 ? track_rgb * 0.78 : track_rgb * 0.972;

        float3 rgb = track_rgb * in_track + bezel_rgb * in_bezel + hub_rgb * in_hub;
        float base_a = glass > 0.5
            ? (0.10 * in_track + 0.24 * in_bezel + 0.28 * in_hub)
            : 0.985;
        float4 col = float4(rgb * base_a, base_a);

        // Active wedge sector fill + outer-edge catchlight along the active wedge.
        float half_w = 0.5 / count;
        float wedge_edge = (da_sel - half_w) * 6.28318531 * r;
        float wedge_cov = (1.0 - smoothstep(-aa * 0.5, aa * 0.5, wedge_edge)) * in_track * sel_a;
        if (wedge_cov > 0.001) {
            float3 w_rgb = dark > 0.5 ? float3(1.0, 1.0, 1.0) : float3(0.0, 0.0, 0.0);
            float w_a = wedge_cov * (glass > 0.5 ? (dark > 0.5 ? 0.17 : 0.12) : (dark > 0.5 ? 0.085 : 0.065));
            col = float4(w_rgb * w_a, w_a) + col * (1.0 - w_a);

            float rim_hi = (1.0 - smoothstep(0.0, 1.05, abs(r - (r_track - 0.55)))) * wedge_cov;
            float hi_a = rim_hi * (dark > 0.5 ? 0.24 : 0.14);
            col = float4(w_rgb * hi_a, hi_a) + col * (1.0 - hi_a);
        }

        // Crisp 1pt radial slice dividers radiating from hub to bezel seam.
        float3 ink = dark > 0.5 ? float3(1.0, 1.0, 1.0) : float3(0.0, 0.0, 0.0);
        if (count > 1.5 && in_track > 0.001) {
            float div_t = abs(fract(turn * count) - 0.5) / count;
            float div_dist = div_t * 6.28318531 * r;
            float div_cov = (1.0 - smoothstep(0.45 - aa * 0.5, 0.45 + aa * 0.5, div_dist)) * in_track;
            float da = div_cov * (glass > 0.5 ? (dark > 0.5 ? 0.13 : 0.11) : (dark > 0.5 ? 0.08 : 0.075));
            col = float4(ink * da, da) + col * (1.0 - da);
        }

        // Concentric hairlines: outer bezel perimeter, bezel/track seam, hub border, inner hub groove.
        float b_out = 1.0 - smoothstep(0.45 - aa * 0.5, 0.45 + aa * 0.5, abs(r - (r_out - 0.5)));
        float b_seam = 1.0 - smoothstep(0.45 - aa * 0.5, 0.45 + aa * 0.5, abs(r - r_track));
        float b_hub = 1.0 - smoothstep(0.45 - aa * 0.5, 0.45 + aa * 0.5, abs(r - r_hub));
        float b_groove = 1.0 - smoothstep(0.45 - aa * 0.5, 0.45 + aa * 0.5, abs(r - (r_hub - 2.6)));
        float hair_a = saturate(
            b_out * (dark > 0.5 ? 0.15 : 0.11) +
            b_seam * (dark > 0.5 ? 0.075 : 0.065) +
            b_hub * (dark > 0.5 ? 0.15 : 0.11) +
            b_groove * (dark > 0.5 ? 0.05 : 0.04)
        );
        if (hair_a > 0.001) {
            col = float4(ink * hair_a, hair_a) + col * (1.0 - hair_a);
        }

        // Outer rim active arc indicator (Rauno-inspired precision dial arc with circular end caps).
        if (sel_a > 0.002) {
            float r_arc = r_track + rim_w * 0.50;
            float arc_hr = max(rim_w * 0.29, 1.0);
            float arc_half = (0.5 / count) * 0.80;
            float d_ang = max(da_rim - arc_half, 0.0) * 6.28318531 * r_arc;
            float d_rad = abs(r - r_arc);
            float d_arc = length(float2(d_ang, d_rad)) - arc_hr;
            float arc_cov = (1.0 - smoothstep(-aa * 0.5, aa * 0.5, d_arc)) * sel_a;
            if (arc_cov > 0.001) {
                float3 arc_rgb = dark > 0.5 ? float3(0.92, 0.92, 0.94) : float3(0.11, 0.11, 0.13);
                float aa_arc = arc_cov * (dark > 0.5 ? 0.80 : 0.72);
                col = float4(arc_rgb * aa_arc, aa_arc) + col * (1.0 - aa_arc);
            }
        }

        return col * (outer_cov * in.color.a);
    }

    // Kind 26: a glyph at a message's moving cut (user_fold.odin). border = cut y, fade band,
    // speed (px/s, signed); shape.z = smear padding (px). Below the cut the glyph is torn along the
    // way the cut moves. Toward the cut the glyph is drawn out along that way and softened, its red
    // furthest back and its blue a little ahead, as in kind 15; at the band's top it is kind 1.
    if (in.kind > 25.5 && in.kind < 26.5) {
        float near = 1.0 - saturate((in.border_color.r - in.screen_pos.y) / max(in.border_color.g, 1.0));
        float s = in.border_color.b * near * near;
        float4 box = in.uv_bounds;
        float2 duv = (box.zw - box.xy) / max(in.half_size * 2.0, float2(1e-3));
        float side = min(abs(s) * 0.16, 1.4);
        float j = fract(52.9829189 * fract(dot(in.position.xy, float2(0.06711056, 0.00583715))));
        float3 acc = float3(0.0);
        float wsum = 0.0;
        for (int i = 0; i < 16; i++) {
            float f = (float(i) + j) / 16.0;
            float w = 1.0 - f * 0.75;
            float2 x = float2((i & 1) == 0 ? side * f : -side * f, 0.0);
            acc.r += w * streak_cov(atlas, img_samp, ink, in.uv + (x + float2(0.0, s * f)) * duv, box);
            acc.g += w * streak_cov(atlas, img_samp, ink, in.uv + (x + float2(0.0, s * f * 0.8)) * duv, box);
            acc.b += w * streak_cov(atlas, img_samp, ink, in.uv + (x + float2(0.0, s * (f * 0.75 - 0.15))) * duv, box);
            wsum += w;
        }
        float3 ch = acc / wsum;
        float m = max(ch.r, max(ch.g, ch.b));
        if (m < 0.002) discard_fragment();
        float a = m * in.color.a;
        float d = (ch.r - ch.b) / m; // > 0 the tail, < 0 the lead
        float3 tint = d > 0.0 ? float3(1.0, 0.30, 0.34) : float3(0.28, 0.52, 1.0);
        float3 rgb = mix(in.color.rgb, tint, saturate(abs(d) * 1.2) * saturate(abs(s) * 0.3));
        return float4(rgb * a, a);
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

    // Kind 3: Rounded-corner RGBA Image Preview (async-decoded into the RGBA atlas)
    if (in.kind > 2.5) {
        float d = sd_rounded_box(in.local_pos, in.half_size, in.radius);
        float aa = max(fwidth(d), 0.5);
        float2 atlas_sz = float2(img_atlas.get_width(), img_atlas.get_height());
        // Places are fractions of the full 4096 (IMG_ATLAS_SIZE); the texture is smaller until it fills.
        float2 grown = 4096.0 / atlas_sz;
        float2 uv = in.uv * grown;
        float2 fw = fwidth(uv);
        float cov = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
        if (cov < 0.002) discard_fragment();
        float2 fp = fw * atlas_sz;
        float4 tex;
        if (max(fp.x, fp.y) > 1.25) {
            float2 half_px = 0.5 / atlas_sz;
            float2 uv_min = in.uv_bounds.xy * grown + half_px;
            float2 uv_max = max(uv_min, in.uv_bounds.zw * grown - half_px);
            float2 o = fw * 0.25;
            tex = 0.25 * (
                img_atlas.sample(img_samp, clamp(uv + float2(-o.x, -o.y), uv_min, uv_max)) +
                img_atlas.sample(img_samp, clamp(uv + float2( o.x, -o.y), uv_min, uv_max)) +
                img_atlas.sample(img_samp, clamp(uv + float2(-o.x,  o.y), uv_min, uv_max)) +
                img_atlas.sample(img_samp, clamp(uv + float2( o.x,  o.y), uv_min, uv_max))
            );
        } else {
            tex = img_atlas.sample(img_samp, uv);
        }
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

    // Kind 1: Native Apple CoreGraphics smoothed glyph, dark or light ink (4-phase subpixel positioned)
    if (in.kind > 0.5 && in.kind < 1.5) {
        float cov = ink_cov(atlas.sample(samp, in.uv), ink);
        // Drawn smaller than rasterised (canvas.odin miniatures): average the texels under the
        // pixel instead of picking one, so shrunken text stays smooth. Text at its own size has
        // one texel per pixel and never takes this branch.
        float2 fw = fwidth(in.uv);
        float2 fp = fw * float2(atlas.get_width(), atlas.get_height());
        if (max(fp.x, fp.y) > 1.25) {
            float2 d = fw * 0.25;
            cov = ink_cov(0.25 * (atlas.sample(img_samp, in.uv + float2(-d.x, -d.y)) + atlas.sample(img_samp, in.uv + float2(d.x, -d.y)) +
                                  atlas.sample(img_samp, in.uv + float2(-d.x, d.y)) + atlas.sample(img_samp, in.uv + float2(d.x, d.y))), ink);
        }
        // A logo that turns lies between the texels: picking one would leave its edges ragged.
        else if (in.kind > 1.2 && in.kind < 1.3) cov = ink_cov(atlas.sample(img_samp, in.uv), ink);
        if (cov < 0.002) discard_fragment();
        float a = cov * in.color.a;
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
    texture2d<float> video_tex [[texture(3)]],
    texture2d<float> zoom_tex [[texture(4)]],
    sampler zoom_samp [[sampler(2)]]
) {
    if (HAS_ONLY_KIND) in.kind = ONLY_KIND;
    float4 c = diri_shade(in, atlas, samp, img_atlas, img_samp, snap_tex, video_tex, zoom_tex, zoom_samp);
    if (in.fade.z > 0.0) {
        float y = in.screen_pos.y;
        float t0 = saturate((y - in.fade.x) / in.fade.z);
        float t1 = saturate((in.fade.y - y) / in.fade.z);
        c *= (1.0 - in.fade_k.x * (1.0 - t0)) * (1.0 - in.fade_k.y * (1.0 - t1));
    }
    if (in.sharp_fade.y > 0.0) {
        float sf = saturate((in.sharp_fade.x + in.sharp_fade.y - in.screen_pos.y) / in.sharp_fade.y);
        if (sf <= 0.001) discard_fragment();
        c *= sf;
    }
    if (in.sharp_fade_top.y > 0.0) {
        float sft = saturate((in.screen_pos.y - (in.sharp_fade_top.x - in.sharp_fade_top.y)) / in.sharp_fade_top.y);
        if (sft <= 0.001) discard_fragment();
        c *= sft;
    }
    if (in.dis_rect.z > 0.0) {
        c = dis_mask(c, in.screen_pos, in.dis_rect, in.dis_p.x, in.dis_p.y, in.dis_ember, in.kind < 0.5);
        if (c.a < 0.002) discard_fragment();
    }
    return c;
}
