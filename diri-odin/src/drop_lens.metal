// The file drop lens (drop_lens.odin, drop_lens_bridge.m): the window's picture, bent around the
// pointer while files are dragged over a pane that takes them, and rippled when they land.
//
// The spectral split is the closing wave's (wave.metal, from distortion-waves 0.1.0, MIT,
// Copyright (c) 2026 Jakub Antalik; docs/third-party/distortion-waves.txt): five taps along the
// bend, weighted from red to blue.
#include <metal_stdlib>
using namespace metal;

#define PI 3.14159265
#define K 6.0 // how sharp the lens's edge is

// Matches LensU in drop_lens_bridge.m: 4-byte members only. Points, except px_per_pt.
struct LensU {
    float px_per_pt;
    float x, y;
    float clip_x, clip_y, clip_w, clip_h;
    float radius, bulge, aberration, blur;
    float ring_r, ring_w, ring_amp;
    float rim_r, rim_g, rim_b, rim_a;
    float tex_w, tex_h;
};

struct QuadOut { float4 position [[position]]; };

vertex QuadOut lens_vs(uint vid [[vertex_id]]) {
    float2 c = float2(vid & 1, vid >> 1);
    QuadOut o;
    o.position = float4(c.x * 2.0 - 1.0, 1.0 - c.y * 2.0, 0.0, 1.0);
    return o;
}

constexpr sampler smp(filter::linear, address::clamp_to_edge);

constant float3 spectrum[5] = {
    float3(0.571, 0.0, 0.0), float3(0.343, 0.206, 0.0), float3(0.086, 0.588, 0.086), float3(0.0, 0.206, 0.343), float3(0.0, 0.0, 0.571)
};

static inline float4 at(constant LensU &u, texture2d<float> pic, float2 s, float2 lo, float2 hi) {
    float2 uv = clamp(s, lo, hi) * u.px_per_pt / float2(u.tex_w, u.tex_h);
    return pic.sample(smp, uv, level(0.0));
}

// A little blur, `r` points wide: the centre and four taps on a turned square. Only the lens's edge
// and the ripple ask for it, so the window's picture needs no smaller copies.
static float4 soft(constant LensU &u, texture2d<float> pic, float2 s, float2 lo, float2 hi, float r) {
    float4 c = at(u, pic, s, lo, hi);
    if (r < 0.05) return c;
    float2 a = float2(0.7071, 0.7071) * r, b = float2(-0.7071, 0.7071) * r;
    return (c * 2.0 + at(u, pic, s + a, lo, hi) + at(u, pic, s - a, lo, hi) + at(u, pic, s + b, lo, hi) + at(u, pic, s - b, lo, hi)) / 6.0;
}

static inline float dither(float2 p) { return fract(52.9829189 * fract(dot(p, float2(0.06711056, 0.00583715)))) - 0.5; }

// Premultiplied, replacing the drawable.
fragment float4 lens_fs(QuadOut in [[stage_in]], constant LensU &u [[buffer(0)]], texture2d<float> pic [[texture(0)]]) {
    float2 frag = in.position.xy;
    float2 p = frag / u.px_per_pt;
    float2 lo = float2(u.clip_x, u.clip_y), hi = lo + float2(u.clip_w, u.clip_h);
    float2 hp = 0.5 / u.px_per_pt; // half a pixel: an untouched pixel reads back exactly
    float2 v = p - float2(u.x, u.y);
    float d = length(v);
    bool inside = all(p >= lo) && all(p <= hi);
    bool ring_near = u.ring_amp > 0.01 && abs(d - u.ring_r) < 3.0 * u.ring_w;
    if (!inside || (d > u.radius * 2.2 && !ring_near)) return pic.read(uint2(frag), 0);

    float2 n = v / max(d, 1e-3);
    // The lens: the source radius for this one. Magnified in the middle, squeezed at the edge, the
    // same beyond it. f(d) = d (1 - A w), w = 1 / (1 + (d/R)^K); f' >= 1 - A, so it never folds.
    float A = u.bulge;
    float xk = pow(d / max(u.radius, 1.0), K);
    float w = 1.0 / (1.0 + xk);
    float f = d * (1.0 - A * w);
    float fp = 1.0 - A * (w - K * xk * w * w); // f'(d)
    float squeeze = max(fp - 1.0, 0.0) / 0.3; // f' - 1 peaks at A (K/4 - 1/2) = A near the edge: ~1 at full bulge

    // The ripple after a drop: one swell running out, pushing the pane outward then back.
    float ring = 0.0;
    if (u.ring_amp > 0.01) {
        float rd = (d - u.ring_r) / u.ring_w;
        ring = u.ring_amp * sin(rd * PI) * exp(-rd * rd * 1.5);
        f -= ring;
    }
    float2 s = float2(u.x, u.y) + n * f;
    float bend = squeeze + abs(ring) / 7.0;
    float r = u.blur * clamp(bend, 0.0, 1.0);
    float2 split = n * u.aberration * (squeeze * 2.6 + ring * 0.5);
    lo += hp;
    hi -= hp;

    float4 col;
    if (dot(split, split) < 0.01) {
        col = soft(u, pic, s, lo, hi, r);
    } else {
        col = 0.0;
        for (int i = 0; i < 5; i++) {
            float along = float(i) / 4.0 * 2.0 - 1.0;
            float4 c = soft(u, pic, s + split * along, lo, hi, r);
            float3 sw = spectrum[i];
            col += c * float4(sw, (sw.x + sw.y + sw.z) / 3.0);
        }
        col.rgb = min(col.rgb, col.a); // premultiplied: the channels came from different places
    }

    // A hairline on the edge, in the accent the overlay outlines the pane with.
    if (u.rim_a > 0.0) {
        float edge = abs(d - u.radius * 1.02) * u.px_per_pt;
        float line = (1.0 - smoothstep(0.35, 1.35, edge)) * u.rim_a;
        // lit from above: the top of the rim a little brighter than the bottom
        line *= 0.65 + 0.35 * max(-n.y, 0.0);
        col = float4(col.rgb * (1.0 - line) + float3(u.rim_r, u.rim_g, u.rim_b) * line, col.a + line * (1.0 - col.a));
    }
    col.rgb += dither(frag) / 255.0 * bend;
    return col;
}
