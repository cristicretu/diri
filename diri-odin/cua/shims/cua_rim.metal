// The light on the edge of a window an agent is driving (macos_cua_overlay.m).
//
// Borrows the rim of Diri's welcome wave (diri-odin/src/wave.metal, itself a port of
// distortion-waves 0.1.0, MIT, Copyright (c) 2026 Jakub Antalik, see NOTICE): the same edge
// measure (edge_at), the same drifting lumps that swell the rim, the hairline that bends with
// them, and a faint spectral split where it bends. Here it takes one colour, the agent's, and
// moves slowly.
//
// The panel draws it in four strips along the window's edges (one CAMetalLayer each), so only
// the band near the edge is ever shaded or stored.
#include <metal_stdlib>
using namespace metal;

#define LUMPS 7
#define PI 3.14159265

// Matches CuaRimU in macos_cua_overlay.m: 4-byte members only.
struct RimU {
    packed_float2 size;   // the window, points
    packed_float2 origin; // this strip's top-left in the window, points (y down)
    packed_float2 px;     // this strip, pixels
    float scale;          // pixels per point
    float corner;         // window corner radius, points
    float time;           // seconds of motion (stops while the agent is thinking)
    float alive;          // 0..1, fade in and out
    float reveal;         // 0..1, the light spreading around from where the agent first acted
    float reveal_from;    // 0..1 of the way around, where it starts
    float seed;           // per agent, so two agents never breathe together
    float width;          // glow width, points
    float strength;       // glow opacity
    float hair;           // hairline opacity
    float split;          // spectral split, pixels at a full lump
    float dark;           // 1 on dark windows: less glow, more hairline
    packed_float3 lab[3]; // the agent's colour and two neighbours, Oklab
};

struct QuadOut { float4 position [[position]]; };

vertex QuadOut rim_vs(uint vid [[vertex_id]]) {
    float2 c = float2(vid & 1, vid >> 1);
    QuadOut o;
    o.position = float4(c.x * 2.0 - 1.0, 1.0 - c.y * 2.0, 0.0, 1.0);
    return o;
}

// From wave.metal: how deep p (from the centre) is inside the rounded window and how far around.
struct Edge { float depth, along, around; };

constant float GROW = 1.5;

static Edge edge_at(float2 p, float2 half_size, float r) {
    float ex = max(half_size.x - r, 0.0), ey = max(half_size.y - r, 0.0);
    float arc = 0.5 * PI * r;
    Edge e;
    e.around = 4.0 * (ex + ey + arc);
    float2 from = half_size - abs(p);
    float k = 1.0 + GROW;
    float near = min(from.x, from.y);
    float turn = from.x < from.y ? 1.0 : 0.0;
    float far = turn > 0.0 ? half_size.y - from.y : half_size.x - from.x;
    e.depth = near;
    if (max(from.x, from.y) < r + k * near) {
        float2 q = r - from;
        float a = 2.0 * k * k - GROW * GROW;
        float b = k * (q.x + q.y) - GROW * r;
        float c = dot(q, q) - r * r;
        e.depth = (sqrt(max(b * b - a * c, 0.0)) - b) / a;
        float2 v = max(q + k * e.depth, 1e-4);
        turn = atan2(v.x, v.y) / (0.5 * PI);
    }
    float reach = r + k * max(e.depth, 0.0);
    float top = half_size.x - reach, flank = half_size.y - reach;
    float s;
    if (turn <= 0.0) s = far;
    else if (turn >= 1.0) s = ex + arc + ey - far;
    else s = mix(top, ex + arc + ey - flank, turn);
    float quarter = ex + arc + ey;
    if (p.x >= 0.0) e.along = p.y < 0.0 ? s : 2.0 * quarter - s;
    else e.along = p.y >= 0.0 ? 2.0 * quarter + s : 4.0 * quarter - s;
    return e;
}

static inline float hash(float i, float a, float b) { return fract(sin(i * a + b) * 43758.5453); }

// wave.odin's wave_lumps, evaluated here: how much the rim swells at `s` points around.
static float swell_at(constant RimU &u, float s, float P) {
    float t = u.time;
    float sum = 0.0;
    for (int i = 0; i < LUMPS; i++) {
        float fi = float(i);
        float a = hash(fi + u.seed, 12.9898, 1.3), b = hash(fi + u.seed, 78.233, 4.1), f = hash(fi + u.seed, 39.425, 2.7);
        float breath = 0.35 * sin(t * (0.45 + 0.5 * a) + fi * 2.4 + u.seed);
        float at = P * (fi + 0.35 * a) / float(LUMPS) + t * (-14.0 + 28.0 * b);
        float w = P / float(LUMPS) * (0.22 + 0.25 * f);
        float amp = (0.15 + 1.1 * b) * (1.0 + breath);
        float ds = s - at;
        ds -= P * floor(ds / P + 0.5);
        float k = ds / w;
        sum += amp * exp(-k * k);
    }
    return sum;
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

static inline float dither(float2 p) { return fract(52.9829189 * fract(dot(p, float2(0.06711056, 0.00583715)))) - 0.5; }

// Premultiplied, over the window.
fragment float4 rim_fs(QuadOut in [[stage_in]], constant RimU &u [[buffer(0)]]) {
    float2 frag = in.position.xy;
    float2 p = float2(u.origin) + frag / u.scale; // window points, y down
    float2 size = float2(u.size);
    float2 c = p - size * 0.5;
    if (any(abs(c) > size * 0.5)) return 0.0;
    Edge e = edge_at(c, size * 0.5, u.corner);
    // Clip cleanly along the rounded window corner so the rim never paints square ears outside it.
    float corner_mask = smoothstep(-0.75 / u.scale, 0.5 / u.scale, e.depth);
    if (corner_mask <= 0.001) return 0.0;
    float inset = max(e.depth, 0.0);
    float lump = swell_at(u, e.along, e.around);
    float thick = 0.55 + 0.75 * lump;

    // Spreading in from where the agent first acted, both ways around.
    float pos = e.along / e.around;
    float gap = abs(pos - u.reveal_from);
    gap = min(gap, 1.0 - gap) * 2.0; // 0 at the start, 1 opposite
    float reached = 1.0 - smoothstep(u.reveal * 1.15 - 0.15, u.reveal * 1.15, gap);
    float alive = u.alive * reached * corner_mask;
    if (alive <= 0.001) return 0.0;

    // The lumps bend the edge in a little; the colours part where they do.
    float bend = 0.9 * lump;                     // points
    float sp = u.split * clamp(lump, 0.0, 1.0) / u.scale; // points
    float3 x = inset - bend + float3(-sp, 0.0, sp);
    float w = u.width * thick;
    float3 k = x / w;
    float3 glow = exp(-k * k) * step(-0.5, x) + exp(-k * k * 6.0) * (1.0 - step(-0.5, x));
    float hw = 0.6 / u.scale + 0.35;              // a touch over a pixel
    float3 hair = 1.0 - smoothstep(hw, hw + 1.0 / u.scale, abs(x));
    // ... and the edge itself always keeps a thin line, so the window reads as held where no lump is.
    float edge_line = 1.0 - smoothstep(0.5 / u.scale, 1.5 / u.scale, inset);

    float shimmer = 0.5 + 0.5 * sin(u.time * 0.7 - pos * 4.0 * PI + u.seed);
    float flow = fract(pos + u.time * 0.012 + u.seed * 0.1) * 3.0;
    int i = min(int(flow), 2);
    int j = i == 2 ? 0 : i + 1;
    float m = fract(flow);
    m = m * m * (3.0 - 2.0 * m);
    float3 lab = mix(float3(u.lab[i]), float3(u.lab[j]), m);
    float3 rim_rgb = oklab_to_srgb(lab);
    float3 hair_rgb = mix(rim_rgb, float3(1.0), (0.35 + 0.4 * shimmer) * u.dark); // white on dark windows only: on light ones it would vanish

    float3 ga = glow * u.strength * (0.75 + 0.25 * shimmer) * clamp(0.35 + 0.65 * thick, 0.0, 1.0);
    float3 ha = hair * u.hair * smoothstep(0.05, 0.6, lump) * (0.6 + 0.4 * shimmer);
    float ea = edge_line * u.hair * 0.55;
    ga *= alive; ha *= alive; ea *= alive;
    float3 a3 = 1.0 - (1.0 - ga) * (1.0 - ha) * (1.0 - ea);
    float3 col = rim_rgb * ga * (1.0 - ha) * (1.0 - ea) + hair_rgb * (ha + ea * (1.0 - ha));
    float a = max(a3.x, max(a3.y, a3.z));
    if (a <= 0.0005) return 0.0;
    float n = dither(frag) * 1.5 / 255.0;
    return float4(clamp(col + n, 0.0, 1.0), clamp(a + n, 0.0, 1.0));
}
