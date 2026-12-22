// The screensaver's moments (screensaver_moments.odin, ribbon_fx_bridge.m): the window is drawn from
// the ribbon's own picture, bent, folded or set in letters. Nothing here adds a colour of its own.
#include <metal_stdlib>
using namespace metal;

// Matches Ribbon_Fx in screensaver_moments.odin and DiriRibbonFx in ribbon_fx_bridge.h; 4-byte members only.
struct FxU {
    int kind;
    float amt;             // 0 .. 1 .. 0
    float front_in, front_out; // points from (x, y): it has spread this far, and left again this far
    float t;               // seconds since it began
    float x, y;            // where it comes from; the black hole's middle
    float turn;            // the folds' axis: toward the ribbon's head
    packed_float2 size;    // the window, points
};

struct FxOut { float4 position [[position]]; float2 uv; };

vertex FxOut fx_vs(uint vid [[vertex_id]]) {
    float2 c = float2(vid & 1, vid >> 1);
    FxOut o;
    o.position = float4(c.x * 2.0 - 1.0, 1.0 - c.y * 2.0, 0.0, 1.0);
    o.uv = c;
    return o;
}

constexpr sampler smp(filter::linear, address::clamp_to_zero);
constexpr sampler mirror(filter::linear, address::mirrored_repeat);

static inline float3 at(texture2d<float> tex, constant FxU &u, float2 p) {
    return tex.sample(smp, p / float2(u.size)).rgb;
}

static inline float seg(float2 p, float2 a, float2 b) {
    float2 d = b - a;
    return length(p - a - d * clamp(dot(p - a, d) / dot(d, d), 0.0, 1.0));
}

#define CELL float2(12.0, 21.333)

// The ribbon typed out: every cell of a terminal grid gets the character that lies the way the
// strands run through it.
static float3 letters(texture2d<float> tex, constant FxU &u, float2 p, float px) {
    float2 cell = CELL;
    float2 id = floor(p / cell), mid = (id + 0.5) * cell, q = (p - mid) * 9.0 / cell.x; // strokes are drawn on a 9 x 16 grid
    float l[5][5];
    float3 col = 0.0;
    float best = 0.0, cover = 0.0;
    for (int j = 0; j < 5; j++) for (int i = 0; i < 5; i++) {
        float3 c = at(tex, u, mid + (float2(i, j) - 2.0) * cell / 4.6);
        float m = max(c.r, max(c.g, c.b));
        l[j][i] = m;
        cover += m;
        if (m > best) { best = m; col = c; }
    }
    cover /= 25.0;
    if (best < 0.10) return 0.0;
    // Which way the light runs through the cell (structure tensor).
    float xx = 0.0, yy = 0.0, xy = 0.0;
    for (int j = 1; j < 4; j++) for (int i = 1; i < 4; i++) {
        float gx = (l[j][i + 1] - l[j][i - 1]) / cell.x, gy = (l[j + 1][i] - l[j - 1][i]) / cell.y;
        xx += gx * gx; yy += gy * gy; xy += gx * gy;
    }
    float ang = 0.5 * atan2(2.0 * xy, xx - yy) + 1.5707963; // along, not across
    float s = sin(ang), c = cos(ang);
    if (s < 0.0) { s = -s; c = -c; }
    float d; // to the character's stroke
    if (cover < 0.05) d = length(q - float2(0.0, 4.0)) - 0.4;                     // .
    else if (cover > 0.62) {                                                      // #
        d = min(min(seg(q, float2(-1.2, -5.0), float2(-2.4, 5.0)), seg(q, float2(2.4, -5.0), float2(1.2, 5.0))),
                min(seg(q, float2(-3.6, -1.8), float2(3.6, -1.8)), seg(q, float2(-3.6, 1.8), float2(3.6, 1.8))));
    } else if (s < 0.38) d = seg(q, float2(-3.2, 0.0), float2(3.2, 0.0));         // -
    else if (s > 0.93) d = seg(q, float2(0.0, -5.6), float2(0.0, 5.6));           // |
    else d = c > 0.0 ? seg(q, float2(-3.0, -5.2), float2(3.0, 5.2))               // backslash
                     : seg(q, float2(3.0, -5.2), float2(-3.0, 5.2));              // /
    float ink = saturate((0.72 - d) / (px * 9.0 / cell.x) + 0.5);
    return col / max(best, 1e-3) * min(best * 1.2, 1.0) * ink;
}

fragment float4 fx_fs(FxOut in [[stage_in]], texture2d<float> tex [[texture(0)]], constant FxU &u [[buffer(0)]]) {
    float2 size = float2(u.size), p = in.uv * size, o = float2(u.x, u.y);
    float px = size.x / float(tex.get_width()); // points in a pixel
    // How far it has taken hold here: it spreads from (x, y), and leaves from there too.
    float d = length(p - o);
    float k = smoothstep(0.0, 1.0, (u.front_in - d) / 160.0) * (1.0 - smoothstep(0.0, 1.0, (u.front_out - d) / 160.0));

    if (u.kind == 0) { // letters: cell by cell, each at its own instant
        float2 id = floor(p / CELL);
        float r = fract(sin(dot(id, float2(12.9898, 78.233))) * 43758.5453);
        return float4(k > r * 0.98 + 0.01 ? letters(tex, u, p, px) : at(tex, u, p), 1.0);
    }
    if (u.kind == 1) { // folds: the window folded round its middle like paper, eight ways
        float2 c = size * 0.5, v = p - c;
        float r = length(v), w = 6.2831853 / 8.0;
        float a = atan2(v.y, v.x) - u.t * 0.12;
        a = abs(a - w * floor(a / w + 0.5)); // 0 .. w/2
        float to = u.turn - w * 0.25 + a;
        float2 f = c + float2(cos(to), sin(to)) * r * 0.86;
        return float4(tex.sample(mirror, mix(p, f, k) / size).rgb, 1.0); // past the edge the picture turns back
    }
    if (u.kind == 2) { // reeded glass: upright flutes, each a lens of its own
        float w = max(34.0, size.x / 30.0);
        float x = fract(p.x / w) - 0.5;
        float bend = -x * (1.0 + 2.2 * x * x) * w * 2.3 * k;
        float3 c;
        for (int i = 0; i < 3; i++) c[i] = at(tex, u, p + float2(bend * (0.93 + 0.07 * float(i)), 0.0))[i];
        return float4(c * (1.0 - 0.45 * k * smoothstep(0.30, 0.5, abs(x))), 1.0);
    }
    if (u.kind == 3) { // a black hole: light from behind it comes round both sides
        float2 v = p - o;
        float r = max(length(v), 1e-3), e = u.amt * min(size.x, size.y) * 0.24; // e: its ring
        float2 n = v / r;
        float3 c;
        for (int i = 0; i < 3; i++) {
            float ei = e * (0.985 + 0.015 * float(i));
            c[i] = at(tex, u, o + n * (r - ei * ei / r))[i];
        }
        float hole = e * 0.52;
        return float4(c * smoothstep(hole - px, hole + e * 0.10 + px, r), 1.0);
    }
    // long exposure: every light smears outward from where the ribbon is going
    float3 c = at(tex, u, p), trail = 0.0;
    float j = fract(52.9829189 * fract(dot(in.position.xy, float2(0.06711056, 0.00583715))));
    float sum = 0.0;
    for (int i = 0; i < 28; i++) {
        float s = (float(i) + j) / 28.0, w = 1.0 - s;
        trail += at(tex, u, o + (p - o) * (1.0 - 0.55 * u.amt * s)) * w;
        sum += w;
    }
    trail *= 1.7 / sum;
    trail /= max(1.0, max(trail.r, max(trail.g, trail.b))); // brighter, never whiter
    return float4(max(c * (1.0 - 0.35 * u.amt), trail * smoothstep(0.0, 0.25, u.amt)), 1.0);
}
