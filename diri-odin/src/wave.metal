// The distortion wave that carries the welcome into the app (wave.odin, wave_bridge.m).
//
// Ported from distortion-waves 0.1.0 (https://github.com/Jakubantalik/Libraries.dev, WaveRenderer):
// the same field, lens, spectral split, progressive blur, band, rim, hairline and dots. Changes for
// Diri: the two screens keep their alpha (the window can be translucent over glass), and a plain
// cross-fade shares the pass.
//
// MIT License. Copyright (c) 2026 Jakub Antalik. Full text: docs/third-party/distortion-waves.txt
#include <metal_stdlib>
using namespace metal;

#define LUMPS 7
#define COVER_ZONE 60.0
#define PI 3.14159265

// Matches DiriWaveU in platform.h and Wave_U in wave.odin: 4-byte members only.
struct WaveU {
    packed_float2 size; // the window in wave points
    packed_float2 px;   // the window in pixels
    // field (waveFront)
    float ox, oy, spine, radius, squash, time, energy, swell;
    float gravity, glow, clear_radius, rim, tilt, hold, hair_clear_radius;
    int ring, launched;
    int content;  // the first screen is still in view somewhere
    int live;     // 1 = the two screens are drawn; 0 = the colour alone, over the app
    float fade;   // >= 0: a plain cross-fade, no wave (Reduce Motion)
    // style
    float amplitude, lens_width, aberration, blur, blur_ahead, blur_behind, near_blur;
    float lead, tail, strength;
    float rim_width, rim_softness, corner, uneven, pulse;
    float hair_w, hair_o, hair_white;
    int pal_count;
    packed_float3 pal[9]; // Oklab
    packed_float3 ahead, behind;
    packed_float3 lumps[LUMPS];
    float dot_size;  // point sprite, pixels
    float dot_scale; // pixels per wave point
};

struct QuadOut { float4 position [[position]]; float2 uv; };

vertex QuadOut wave_vs(uint vid [[vertex_id]]) {
    float2 c = float2(vid & 1, vid >> 1);
    QuadOut o;
    o.position = float4(c.x * 2.0 - 1.0, 1.0 - c.y * 2.0, 0.0, 1.0);
    o.uv = c;
    return o;
}

constexpr sampler smp(filter::linear, mip_filter::linear, address::clamp_to_edge);

fragment float4 wave_copy_fs(QuadOut in [[stage_in]], texture2d<float> tex [[texture(0)]], constant float &lod [[buffer(0)]]) {
    return tex.sample(smp, in.uv, level(lod));
}

struct BlurU { packed_float2 step; float sigma; };

fragment float4 wave_blur_fs(QuadOut in [[stage_in]], texture2d<float> tex [[texture(0)]], constant BlurU &u [[buffer(0)]]) {
    int r = min(int(ceil(u.sigma * 3.0)), 48);
    float4 acc = 0.0;
    float wsum = 0.0;
    for (int i = -r; i <= r; i++) {
        float w = exp(-0.5 * float(i * i) / (u.sigma * u.sigma));
        acc += tex.sample(smp, in.uv + float2(u.step) * float(i), level(0.0)) * w;
        wsum += w;
    }
    return acc / wsum;
}

struct Field { float d; float2 n; float2 q; float2 raw; float g; };

static inline float held_at(constant WaveU &u, float2 p) {
    if (u.hold <= 0.0) return 1.0;
    return smoothstep(u.hold * 0.9, u.hold * 1.8, length(p - float2(u.ox, u.oy)));
}

static Field field_at(constant WaveU &u, float2 p) {
    float2 raw = p - float2(u.ox, u.oy);
    float cs = cos(u.tilt), sn = sin(u.tilt);
    float2 q = float2(cs * raw.x + sn * raw.y, -sn * raw.x + cs * raw.y);
    float mx = q.x * u.squash;
    float2 v = float2(max(abs(mx) - u.spine, 0.0), q.y);
    float l = max(length(v), 1e-3);
    float2 grad = float2(v.x * sign(q.x) * u.squash, v.y) / l;
    float g = max(length(grad), 1e-3);
    float bend;
    if (u.ring != 0) {
        float a = atan2(q.y, q.x);
        bend = 0.62 * sin(2.0 * a + u.time * 1.1) + 0.38 * sin(3.0 * a - u.time * 1.5 + 1.7);
    } else {
        float s = mx * 0.0058;
        bend = 0.62 * sin(s + u.time * 1.1) + 0.38 * sin(s * 2.1 - u.time * 1.5 + 1.7);
    }
    float2 n = grad / g;
    Field o;
    o.d = (l - u.radius) / g + u.swell * bend;
    o.n = float2(cs * n.x - sn * n.y, sn * n.x + cs * n.y);
    o.q = q;
    o.raw = raw;
    o.g = g;
    return o;
}

// One of the two pictures with its near and far blurred copies.
struct Screen { texture2d<float> sharp, near, far; };

static float4 side(constant WaveU &u, Screen t, float2 s, float tn, float tf) {
    // Half a pixel in, not half a point as in the original: a pixel the wave leaves alone then
    // reads back exactly as it was drawn, so the last wave frame and the first plain one agree.
    float2 half_px = 0.5 * float2(u.size) / float2(u.px);
    float2 uv = clamp(s, half_px, float2(u.size) - half_px) / float2(u.size);
    float4 col = t.sharp.sample(smp, uv, level(0.0));
    if (tn > 0.0) col = mix(col, t.near.sample(smp, uv, level(0.0)), tn);
    if (tf > 0.0) col = mix(col, t.far.sample(smp, uv, level(0.0)), tf);
    return col;
}

constant float3 spectrum[5] = {
    float3(0.571, 0.0, 0.0), float3(0.343, 0.206, 0.0), float3(0.086, 0.588, 0.086), float3(0.0, 0.206, 0.343), float3(0.0, 0.0, 0.571)
};

static float4 lensed(constant WaveU &u, Screen t, float2 s, float2 split, float tn, float tf) {
    if (dot(split, split) < 0.0625) return side(u, t, s, tn, tf);
    float4 o = 0.0;
    for (int i = 0; i < 5; i++) {
        float along = float(i) / 4.0 * 2.0 - 1.0;
        float4 c = side(u, t, s + split * along, tn, tf);
        float3 w = spectrum[i];
        o += c * float4(w, (w.x + w.y + w.z) / 3.0);
    }
    o.rgb = min(o.rgb, o.a); // premultiplied: the channels were gathered from different places
    return o;
}

// How deep `p` (from the centre) is inside the window, and where along its edge that is.
// Not the library's: it measures to the nearest side, so the top's colour met the side's in a hard
// diagonal at every corner, plain to see on a whole window. Here the line at depth d is a rounded
// rectangle whose corners open up with it (radius r + GROW * d), so both values turn the corner
// smoothly. On the edge itself the two are the same.
struct Edge { float depth, along, around; };

constant float GROW = 1.5;

static Edge edge_at(float2 p, float2 half_size, float r) {
    float ex = max(half_size.x - r, 0.0), ey = max(half_size.y - r, 0.0);
    float arc = 0.5 * PI * r;
    Edge e;
    e.around = 4.0 * (ex + ey + arc);
    float2 from = half_size - abs(p); // to the nearest vertical and horizontal side
    float k = 1.0 + GROW;
    float near = min(from.x, from.y);
    float turn = from.x < from.y ? 1.0 : 0.0; // 0 on the top or bottom, 1 on a side
    float far = turn > 0.0 ? half_size.y - from.y : half_size.x - from.x; // along that side, from its middle
    e.depth = near;
    if (max(from.x, from.y) < r + k * near) { // in the corner: the line that passes through p
        float2 q = r - from;
        float a = 2.0 * k * k - GROW * GROW;
        float b = k * (q.x + q.y) - GROW * r;
        float c = dot(q, q) - r * r;
        e.depth = (sqrt(max(b * b - a * c, 0.0)) - b) / a;
        float2 v = max(q + k * e.depth, 1e-4);
        turn = atan2(v.x, v.y) / (0.5 * PI);
    }
    // Where the line leaves the top and where it joins the side, as lengths from the middle of each.
    float reach = r + k * max(e.depth, 0.0);
    float top = half_size.x - reach, flank = half_size.y - reach;
    float s; // from the middle of the top to the middle of the side
    if (turn <= 0.0) s = far;
    else if (turn >= 1.0) s = ex + arc + ey - far;
    else s = mix(top, ex + arc + ey - flank, turn);
    float quarter = ex + arc + ey;
    if (p.x >= 0.0) e.along = p.y < 0.0 ? s : 2.0 * quarter - s;
    else e.along = p.y >= 0.0 ? 2.0 * quarter + s : 4.0 * quarter - s;
    return e;
}

static float rim_thickness(constant WaveU &u, float s, float P) {
    float t = 0.08;
    for (int i = 0; i < LUMPS; i++) {
        float ds = s - u.lumps[i][0];
        ds -= P * floor(ds / P + 0.5);
        float k = ds / u.lumps[i][1];
        t += u.lumps[i][2] * exp(-k * k);
    }
    return t / 1.0498;
}

static inline float dither(float2 p) { return fract(52.9829189 * fract(dot(p, float2(0.06711056, 0.00583715)))) - 0.5; }

static float3 palette_at(constant WaveU &u, float v) {
    float x = fract(v) * float(u.pal_count);
    int i = min(int(x), u.pal_count - 1);
    int j = i + 1 == u.pal_count ? 0 : i + 1;
    float m = fract(x);
    m = m * m * (3.0 - 2.0 * m);
    return mix(float3(u.pal[i]), float3(u.pal[j]), m);
}

static float3 oklab_to_srgb(float3 c) {
    float l = c.x + 0.3963377774 * c.y + 0.2158037573 * c.z;
    float m = c.x - 0.1055613458 * c.y - 0.0638541728 * c.z;
    float s = c.x - 0.0894841775 * c.y - 1.2914855480 * c.z;
    l = l * l * l; m = m * m * m; s = s * s * s;
    float3 lin = clamp(float3(
        4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
        -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
        -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s), 0.0, 1.0);
    return mix(12.92 * lin, 1.055 * pow(lin, float3(1.0 / 2.4)) - 0.055, step(float3(0.0031308), lin));
}

// Premultiplied. live: the whole picture, replacing the drawable. Otherwise the colour alone,
// blended over the app's own frame.
fragment float4 wave_fs(
    QuadOut in [[stage_in]],
    constant WaveU &u [[buffer(0)]],
    texture2d<float> c0 [[texture(0)]],
    texture2d<float> c1 [[texture(1)]],
    texture2d<float> c2 [[texture(2)]],
    texture2d<float> r0 [[texture(3)]],
    texture2d<float> r1 [[texture(4)]],
    texture2d<float> r2 [[texture(5)]]
) {
    float2 frag = in.position.xy;
    float2 size = u.size;
    float2 p = frag * (size.x / u.px[0]);
    if (u.fade >= 0.0) {
        float2 uv = frag / float2(u.px);
        return mix(c0.sample(smp, uv, level(0.0)), r0.sample(smp, uv, level(0.0)), u.fade);
    }

    Field w = field_at(u, p);
    float held = held_at(u, p);

    // The two screens, through the swell.
    float4 col = 0.0;
    if (u.live != 0) {
        float2 s = p;
        float2 split = 0.0;
        if (u.energy > 0.0 || u.gravity > 0.0) {
            float uu = w.d / (u.lens_width * (w.d > 0.0 ? 0.85 : 1.5));
            float lift = exp(-uu * uu);
            float r = max(length(w.raw), 1.0);
            float2 swollen = w.n * u.energy * u.amplitude * lift * held;
            float2 inward = w.raw / r;
            s = p - swollen + inward * u.gravity * exp(-r / 900.0) * held;
            split = (swollen - inward * u.gravity * exp(-r / 240.0) * held) * u.aberration;
        }
        float bu = w.d / (w.d > 0.0 ? u.blur_ahead : u.blur_behind);
        float radius = u.energy * u.blur * exp(-bu * bu) * held;
        float tn = clamp(radius / max(u.near_blur, 1e-3), 0.0, 1.0);
        tn = tn * tn * (3.0 - 2.0 * tn);
        float tf = clamp((radius - u.near_blur) / max(u.blur - u.near_blur, 1e-3), 0.0, 1.0);
        tf = tf * tf * (3.0 - 2.0 * tf);

        float cover = 1.0;
        if (u.content != 0 && u.launched != 0) cover = smoothstep(-COVER_ZONE, COVER_ZONE, w.d);
        if (u.content == 0) cover = 0.0;
        if (u.launched != 0 && w.d <= COVER_ZONE + 6.0 && cover < 1.0) col = lensed(u, Screen{r0, r1, r2}, s, split, tn, tf);
        if (cover > 0.0) col = mix(col, lensed(u, Screen{c0, c1, c2}, s, split, tn, tf), cover);
        col.rgb += dither(frag) / 255.0;
    }

    // The colour: the band along the front, the rim and hairline on the window's edges.
    float d = w.d, time = u.time;
    float2 c = p - size * 0.5;
    Edge edge = edge_at(c, size * 0.5, u.corner);
    float inset = max(edge.depth, 0.0);
    bool near_edge = u.rim > 0.0 && inset < max(u.rim_width * 2.2 * (1.0 + 1.9 * u.uneven), u.hair_w * 0.5 + 0.75);
    if (u.glow <= 0.0 && !near_edge) return col;
    bool ring = u.ring != 0;
    float turn = atan2(w.q.y, w.q.x);
    float along = w.q.x * 0.0068;
    float lobes = ring
        ? 0.5 + 0.5 * sin(2.0 * turn + time * 1.4) * cos(turn - time * 0.7 + 1.2)
        : 0.5 + 0.5 * sin(along * 1.3 + time * 1.4) * cos(along * 0.6 - time * 0.7 + 1.2);
    float band = 0.0;
    if (u.glow > 0.0 && d < u.lead) {
        if (d >= 0.0) {
            float k = 1.0 - d / u.lead;
            band = k * k * k * (k * (k * 6.0 - 15.0) + 10.0);
        } else {
            band = pow(1.0 - clamp(-d / (u.tail * mix(0.6, 1.3, lobes)), 0.0, 1.0), 2.3);
        }
        band *= u.glow * u.strength * mix(0.6, 1.0, exp(-inset / 140.0)) * held;
    }
    float around = atan2(c.y / size.y, c.x / size.x);
    float rim = 0.0;
    float hair = 0.0;
    float shimmer = 0.5;
    if (near_edge) {
        float thickness = 1.0;
        if (u.uneven > 0.0) thickness = max(1.0 + (rim_thickness(u, edge.along, edge.around) - 1.0) * u.uneven, 0.04);
        float hk = inset / (u.rim_width * thickness);
        float hug = exp(-hk * hk);
        float reached = 1.0 - smoothstep(-u.lead * 0.7, u.lead * 0.5, d);
        float kept = smoothstep(-u.rim_softness, u.rim_softness, d + (u.radius - u.clear_radius) / w.g);
        shimmer = 0.5 + 0.5 * sin(time * 3.4 - edge.along / edge.around * 4.0 * PI);
        rim = hug * reached * kept * u.rim * mix(1.0, 0.7 + 0.3 * shimmer, u.pulse);
        if (u.hair_w > 0.0) {
            float line = 1.0 - smoothstep(u.hair_w * 0.5, u.hair_w * 0.5 + 0.75, inset);
            float hair_kept = smoothstep(-u.rim_softness, u.rim_softness, d + (u.radius - u.hair_clear_radius) / w.g);
            hair = line * reached * hair_kept * u.rim * u.hair_o
                * mix(0.5, 1.0, smoothstep(0.1, 1.5, thickness))
                * mix(1.0, 0.55 + 0.45 * shimmer, u.pulse);
        }
    }
    float a = 1.0 - (1.0 - band) * (1.0 - rim);
    float total = 1.0 - (1.0 - a) * (1.0 - hair);
    if (total <= 0.0005) return col;
    float flow = 0.62 + (ring ? turn / (2.0 * PI) : along * 0.2) + time * 0.13 + d * 0.0015 + (ring ? 0.0 : 0.05 * sin(w.q.y * 0.009 + time));
    float3 lab = palette_at(u, flow);
    float e1 = (d - 30.0) / 50.0, e2 = (d + 84.0) / 72.0, e3 = (d + 8.0) / 26.0;
    lab = mix(lab, float3(u.ahead), 0.5 * exp(-e1 * e1));
    lab = mix(lab, float3(u.behind), 0.5 * exp(-e2 * e2));
    lab.yz *= 1.22;
    lab = mix(lab, float3(0.99, 0.0, 0.0), 0.7 * exp(-e3 * e3));
    float3 rim_lab = palette_at(u, around / (2.0 * PI) + time * (0.12 + 0.25 * u.pulse) + inset * 0.0012);
    rim_lab.yz *= 1.1;
    lab = mix(lab, rim_lab, rim / (rim + band + 1e-4));
    float3 rgb = oklab_to_srgb(lab);
    if (hair > 0.0) {
        float3 hc = mix(oklab_to_srgb(rim_lab), float3(1.0), u.hair_white * (0.5 + 0.5 * shimmer));
        rgb = (rgb * a * (1.0 - hair) + hc * hair) / total;
    }
    float noise = dither(frag) * 2.0 / 255.0;
    float over = clamp(total + noise, 0.0, 1.0);
    return float4(col.rgb * (1.0 - over) + clamp(rgb + noise, 0.0, 1.0) * over, over + col.a * (1.0 - over));
}

struct DotOut { float4 position [[position]]; float size [[point_size]]; float a [[flat]]; float edge [[flat]]; float point [[flat]]; };

// x, y in wave points, opacity, size in wave points
vertex DotOut wave_dot_vs(uint vid [[vertex_id]], constant packed_float4 *dots [[buffer(0)]], constant WaveU &u [[buffer(1)]]) {
    packed_float4 d = dots[vid];
    DotOut o;
    o.position = float4(d[0] / u.size[0] * 2.0 - 1.0, 1.0 - d[1] / u.size[1] * 2.0, 0.0, 1.0);
    o.size = u.dot_size;
    o.point = u.dot_size;
    o.a = d[2];
    o.edge = d[3] * u.dot_scale * 0.5;
    return o;
}

fragment float4 wave_dot_fs(DotOut in [[stage_in]], float2 pc [[point_coord]]) {
    float r = length(pc - 0.5) * in.point;
    float cov = clamp(in.edge - r + 0.5, 0.0, 1.0);
    return float4(in.a * cov);
}
