// The screensaver's moments (screensaver_moments.odin, ribbon_fx_bridge.m): the window is drawn from
// the ribbon's own picture, bent, folded or set in letters.
// Nothing here adds a colour of its own, but for the ice at Christmas.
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

// ── The ice (screensaver_christmas.odin) ──
// Kobayashi's model of a freezing liquid on a grid of cells: x = how frozen (0 .. 1), y = warmth (0 the
// cold water, 1 where ice no longer grows), z = how warm it was as it froze. Freezing gives off heat,
// so a flat front breaks up into needles, and needles into ferns. z keeps the ferns' veins visible in
// solid ice: the spines froze first and coldest.
struct IceU {
    uint2 cells;
    uint step;     // steps since it began
    float thaw;    // 0 .. 1
    float salt;    // whole, another each time: no two winters are the same
    float pad[3];
};

static inline float hash2(float2 p) { return fract(sin(dot(p, float2(127.1, 311.7))) * 43758.5453); }

static float noise2(float2 p) {
    float2 i = floor(p), f = p - i;
    f = f * f * (3.0 - 2.0 * f);
    return mix(mix(hash2(i), hash2(i + float2(1, 0)), f.x), mix(hash2(i + float2(0, 1)), hash2(i + 1.0), f.x), f.y);
}

// The ribbon's picture brought down to the cells: what warms the ice, and lights it.
kernel void fx_light(texture2d<float> pic [[texture(0)]], texture2d<float, access::write> out [[texture(1)]], uint2 id [[thread_position_in_grid]]) {
    float2 n = float2(out.get_width(), out.get_height());
    float3 c = 0.0;
    for (int j = 0; j < 3; j++) for (int i = 0; i < 3; i++) c += pic.sample(smp, (float2(id) + (float2(i, j) + 0.5) / 3.0) / n).rgb;
    out.write(float4(c / 9.0, 1.0), id);
}

#define ICE_DX 0.03
#define ICE_DT 0.0002
#define ICE_TAU 0.0002
#define ICE_EPS 0.006
#define ICE_ANISO 0.06
#define ICE_HEAT 1.95
#define ICE_COOL 2.4
#define ICE_COLD 0.15
#define ICE_FLAKE 110.0

kernel void fx_freeze(texture2d<float, access::read> was [[texture(0)]], texture2d<float, access::write> now [[texture(1)]],
                      texture2d<float> light [[texture(2)]], constant IceU &u [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
    int2 hi = int2(u.cells) - 1, at = int2(id);
    float2 edge2 = float2(min(at, hi - at));
    float edge = min(edge2.x, edge2.y);
    // Seeds along the window's edges, and again now and then where the ribbon has been by and melted them.
    float seed = 0.0;
    if (u.step % 150 == 0) seed = edge < 1.0 + 2.0 * noise2(float2(at) * 0.4 + u.salt) && hash2(floor(float2(at) / 3.0) + u.salt) > 0.6 ? 1.0 : 0.0;
    if (u.step == 0) {
        now.write(float4(seed, -ICE_COLD, 0.6, 0.0), id);
        return;
    }
    #define S(dx, dy) was.read(uint2(clamp(at + int2(dx, dy), int2(0), hi))).xyz
    float3 c = S(0, 0), e = S(1, 0), w = S(-1, 0), n = S(0, 1), s = S(0, -1);
    float ne = S(1, 1).x, nw = S(-1, 1).x, se = S(1, -1).x, sw = S(-1, -1).x;
    float p = c.x, T = c.y;
    float still = abs(e.x - p) + abs(w.x - p) + abs(n.x - p) + abs(s.x - p);
    float grow = 0.0;
    if (still > 1e-4) {
        // Growth favours six directions, turned a little from place to place so the ferns curve.
        float lean = 2.2 * noise2(float2(at) * 0.011 + u.salt) + 0.5 * noise2(float2(at) * 0.05);
        float c6 = cos(6.0 * lean), s6 = sin(6.0 * lean);
        float ee = S(2, 0).x, ww = S(-2, 0).x, nn = S(0, 2).x, ss = S(0, -2).x;
        float2 g[5] = { float2(e.x - w.x, n.x - s.x), float2(ee - p, ne - se), float2(p - ww, nw - sw), float2(ne - nw, nn - p), float2(se - sw, p - ss) };
        float a[5], b[5]; // epsilon, and its change with the angle
        for (int i = 0; i < 5; i++) {
            g[i] /= 2.0 * ICE_DX;
            float l = length(g[i]);
            if (l < 1e-3) { a[i] = ICE_EPS; b[i] = 0.0; continue; }
            float2 z = g[i] / l;
            float2 z2 = float2(z.x * z.x - z.y * z.y, 2.0 * z.x * z.y);
            float2 z3 = float2(z2.x * z.x - z2.y * z.y, z2.x * z.y + z2.y * z.x);
            float2 z6 = float2(z3.x * z3.x - z3.y * z3.y, 2.0 * z3.x * z3.y);
            a[i] = ICE_EPS * (1.0 + ICE_ANISO * (z6.x * c6 + z6.y * s6));
            b[i] = -6.0 * ICE_EPS * ICE_ANISO * (z6.y * c6 - z6.x * s6);
        }
        float lap = (2.0 * (e.x + w.x + n.x + s.x) + ne + nw + se + sw - 12.0 * p) / (3.0 * ICE_DX * ICE_DX);
        float2 da2 = float2(a[1] * a[1] - a[2] * a[2], a[3] * a[3] - a[4] * a[4]) / (2.0 * ICE_DX);
        float curl = (a[3] * b[3] * g[3].x - a[4] * b[4] * g[4].x - a[1] * b[1] * g[1].y + a[2] * b[2] * g[2].y) / (2.0 * ICE_DX);
        float m = 0.9 / 3.14159265 * atan(10.0 * (1.0 - T));
        float jit = hash2(float2(at) + float(u.step % 977) * 1.37) - 0.5;
        grow = (curl + a[0] * a[0] * lap + dot(da2, g[0]) + p * (1.0 - p) * (p - 0.5 + m + 0.02 * jit)) / ICE_TAU;
    }
    float np = saturate(p + grow * ICE_DT);
    // Here and there a crystal of its own starts in open glass.
    float2 plot = floor(float2(at) / ICE_FLAKE), key = plot + u.salt;
    float2 mid = (plot + 0.25 + 0.5 * float2(hash2(key + 5.1), hash2(key + 9.7))) * ICE_FLAKE;
    if (seed > 0.0 && T < 0.1 && u.thaw == 0.0) np = 1.0;
    uint born = 60 + uint(hash2(key) * 1800.0);
    if ((u.step == born || u.step == born + 1500) && T < 0.1 && hash2(key + 2.3) > 0.35 && length(float2(at) - mid) < 2.2) np = 1.0;
    float lapT = (e.y + w.y + n.y + s.y - 4.0 * T) / (ICE_DX * ICE_DX);
    float nT = T + ICE_DT * lapT + ICE_HEAT * (np - p) - (T + ICE_COLD) * ICE_COOL * ICE_DT; // the window is cold behind it all
    // The ribbon melts what it passes over, a little wider than itself.
    float3 hot = light.sample(smp, (float2(id) + 0.5) / float2(u.cells), level(1.0)).rgb;
    float heat = smoothstep(0.05, 0.35, max(hot.r, max(hot.g, hot.b)));
    nT = max(nT, heat * 1.25);
    float melt = heat * 0.05;
    if (u.thaw > 0.0) { // from the middle out to the edges
        float far = edge / float(min(u.cells.x, u.cells.y)) * 2.0 + 0.25 * noise2(float2(at) * 0.04);
        float k = smoothstep(0.0, 0.25, u.thaw * 1.6 + far - 1.2);
        nT = max(nT, k * 1.3);
        melt = max(melt, k * 0.02);
    }
    np = max(np - melt, 0.0);
    float z = np - p > 0.002 ? (c.z * p + max(T, 0.45) * (np - p)) / np : c.z; // not for the last jitter: it would wash the veins out
    now.write(float4(np, nT, np > 0.001 ? z : 0.0, 0.0), id);
}

// The ice at a point, smooth between cells (cubic B-spline in four samples).
static float3 ice_at(texture2d<float> ice, float2 g) {
    float2 n = float2(ice.get_width(), ice.get_height());
    float2 q = g - 0.5, i = floor(q), f = q - i;
    float2 w0 = (1.0 - f) * (1.0 - f) * (1.0 - f) / 6.0, w1 = (4.0 - 6.0 * f * f + 3.0 * f * f * f) / 6.0;
    float2 w3 = f * f * f / 6.0, w2 = 1.0 - w0 - w1 - w3;
    float2 a = w0 + w1, b = w2 + w3, x0 = (i - 0.5 + w1 / a) / n, x1 = (i + 1.5 + w3 / b) / n;
    constexpr sampler near(filter::linear, address::clamp_to_edge);
    return a.y * (a.x * ice.sample(near, x0).xyz + b.x * ice.sample(near, float2(x1.x, x0.y)).xyz)
         + b.y * (a.x * ice.sample(near, float2(x0.x, x1.y)).xyz + b.x * ice.sample(near, x1).xyz);
}

static inline float ice_height(float3 s) { return smoothstep(0.15, 0.95, s.x) * (1.4 - saturate(s.z)); }

static float3 frozen(texture2d<float> tex, texture2d<float> ice, texture2d<float> light, constant FxU &u, float2 uv) {
    constexpr sampler wide(filter::linear, mip_filter::linear, address::clamp_to_edge);
    float2 n = float2(ice.get_width(), ice.get_height()), g = uv * n;
    float3 s = ice_at(ice, g);
    float h = ice_height(s), body = smoothstep(0.25, 0.75, s.x);
    float2 slope = float2(ice_height(ice_at(ice, g + float2(0.8, 0))) - ice_height(ice_at(ice, g - float2(0.8, 0))),
                          ice_height(ice_at(ice, g + float2(0, 0.8))) - ice_height(ice_at(ice, g - float2(0, 0.8))));
    // The ribbon through it, bent by its surface, and its light caught inside.
    float3 seen = tex.sample(smp, uv + slope * 14.0 / float2(u.size)).rgb;
    float3 glow = light.sample(wide, uv, level(2.5)).rgb * 0.5 + light.sample(wide, uv, level(4.0)).rgb * 0.9 + light.sample(wide, uv, level(5.5)).rgb * 1.2;
    float3 nrm = normalize(float3(-slope * 2.2, 1.0));
    float lit = saturate(dot(nrm, normalize(float3(-0.35, -0.75, 0.55))));
    float rim = saturate(length(slope) * 1.6);
    float vein = smoothstep(1.0, 0.5, s.z);
    float3 cold = float3(0.66, 0.77, 0.92);
    float3 col = cold * (0.06 + 0.42 * vein * vein + 0.9 * pow(lit, 3.0) * rim) + glow * (0.3 + 0.9 * rim + 0.9 * vein);
    return mix(tex.sample(smp, uv).rgb, seen * 0.55 + col, body * u.amt);
}

fragment float4 fx_fs(FxOut in [[stage_in]], texture2d<float> tex [[texture(0)]],
                      texture2d<float> ice [[texture(1)]], texture2d<float> light [[texture(2)]], constant FxU &u [[buffer(0)]]) {
    if (u.kind == 5) return float4(frozen(tex, ice, light, u, in.uv), 1.0);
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
