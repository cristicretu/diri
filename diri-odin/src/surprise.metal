// What a send can turn into now and then (surprise.odin moves everything, surprise_bridge.m runs it).
//
// Each one is a few programs over the chat's sheet. A program that paints a ground does it on the
// sheet's own colour and hands the result to lift(), which keeps only what differs: so the real sheet,
// glass or skin, shows wherever nothing happens. `day` is 1 over a light sheet.
//
// Coordinates are window points, y down, z towards the viewer.
#include <metal_stdlib>
using namespace metal;

// Matches Sur_Common and Sur_Draw.k in surprise.odin.
struct U {
    float4 box_rect;  // where the composer's picture lies
    float4 box;       // the composer's box in it
    float4 mail;      // the message's bubble, where it lands
    float4 mail_rect; // its picture
    float4 sheet;
    float4 ground;    // the sheet's colour, solid
    float4 fill;      // the composer box's
    float2 res;
    float2 eye;       // the middle of the box
    float dpr, time;
    float day;        // 0 dark, 1 light
    float veil;       // how much of it all is there
    float sheet_r, box_r, mail_r;
    float top;        // the header's lower edge
    float4 hit[10];   // where something touched: x, y, age, strength
    float wl[132];    // heights across the sheet (Flood) or the box (Snow)
    float paper;      // 0 light words on dark boxes, 1 dark words on light ones, whatever the sheet is
    float bare;       // the row under the box is only words, not buttons of its own
    float2 pad;
    float4 drop;      // the composer on its way down from the home: how far off it still is, how much wider and higher
};
struct D { float4 k[8]; };

struct V {
    float4 pos [[position]];
    float2 p;
    float4 v;
    float3 n;
    float4 f [[flat]];
};

constant float CAM = 1100.0;
constexpr sampler smp(filter::linear, mip_filter::linear, address::clamp_to_zero);
constexpr sampler rep(filter::linear, address::repeat);

static float3 h3(float n) { return fract(sin(float3(n * 127.1, n * 311.7 + 1.7, n * 74.7 + 5.3)) * 43758.5453); }
static float h2(float2 p) { float3 q = fract(float3(p.xyx) * 0.1031); q += dot(q, q.yzx + 33.33); return fract((q.x + q.y) * q.z); }
static float vn(float2 p) {
    float2 i = floor(p), f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    return mix(mix(h2(i), h2(i + float2(1, 0)), f.x), mix(h2(i + float2(0, 1)), h2(i + 1.0), f.x), f.y);
}
static float fbm(float2 p) {
    float a = 0.5, s = 0.0;
    for (int i = 0; i < 4; i++) { s += a * vn(p); p = float2x2(float2(1.6, 1.2), float2(-1.2, 1.6)) * p + 3.1; a *= 0.5; }
    return s;
}
static float gauss(float x) { return exp(-x * x); }
static float plate(float2 p, float4 b, float r) { // how far from a rounded box's edge
    float2 d = abs(p - b.xy - b.zw * 0.5) - b.zw * 0.5 + r;
    return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - r;
}
// A room with a softbox overhead and a tall strip each side: what wet and shiny things mirror.
static float3 studio(float3 r) {
    float up = -r.y;
    float2 q = r.xz / max(up, 0.05);
    float key = step(0.0, up) * smoothstep(1.02, 0.92, abs(q.x)) * smoothstep(0.62, 0.54, abs(q.y - 0.75));
    float side = smoothstep(0.07, 0.0, abs(abs(r.x) - 0.80) - 0.05) * smoothstep(0.75, 0.2, abs(r.y));
    float low = smoothstep(0.0, -0.9, up) * 0.16, sky = smoothstep(-0.1, 1.0, up) * 0.13;
    return float3(1.0, 0.985, 0.96) * key * 1.2 + float3(0.72, 0.84, 1.0) * side * 0.8 + float3(0.5, 0.56, 0.66) * low + float3(0.55, 0.62, 0.75) * sky + 0.012;
}
static float2 corner6(uint k) { return float2((k == 1 || k == 2 || k == 4) ? 1.0 : 0.0, (k == 2 || k == 4 || k == 5) ? 1.0 : 0.0); }

#define ARGS constant U &u [[buffer(0)]], constant D &d [[buffer(1)]], \
    texture2d<float> box_t [[texture(0)]], texture2d<float> note_t [[texture(1)]], texture2d<float> word_t [[texture(2)]], \
    texture2d<float> low_t [[texture(3)]], texture3d<float> vol [[texture(4)]], texture2d<float> leaf_t [[texture(5)]]
#define FS(name) fragment float4 name(V in [[stage_in]], ARGS)
#define VS(name) vertex V name(uint vid [[vertex_id]], uint iid [[instance_id]], constant U &u [[buffer(0)]], constant D &d [[buffer(1)]], const device float4 *inst [[buffer(2)]])

static float4 proj(constant U &u, float3 p) {
    float w = (CAM - p.z) / CAM;
    float2 n = u.eye * w + p.xy - u.eye;
    return float4((n / u.res * 2.0 - w) * float2(1, -1), 0.5 * w, w);
}
static float4 at_box(constant U &u, texture2d<float> t, float2 p) { return t.sample(smp, (p - u.box_rect.xy) / u.box_rect.zw); }
static float4 at_note(constant U &u, texture2d<float> t, float2 p) { return t.sample(smp, (p - u.mail_rect.xy) / u.mail_rect.zw); }
// How much of a picture's spot is ink on the box, rather than the box itself.
static float ink_of(constant U &u, float4 c) { return smoothstep(0.10, 0.55, distance(c.rgb, u.fill.rgb * c.a)) * smoothstep(0.5, 1.0, c.a); }

// Inside the sheet, and only as much as `veil` says.
static float4 inside(constant U &u, V in, float4 o) { return o * smoothstep(0.5, -0.5, plate(in.pos.xy / u.dpr, u.sheet, u.sheet_r)); }
static float4 fin(constant U &u, V in, float4 o) { return inside(u, in, o) * u.veil; }
// A colour painted on the sheet's own: the thinnest layer that gives it back over that sheet.
static float4 lift(constant U &u, float3 c) {
    float3 g = u.ground.rgb;
    c = saturate(c);
    float3 up = (c - g) / max(1.0 - g, 0.004), dn = (g - c) / max(g, 0.004);
    float3 m = max(up, dn);
    float a = saturate(max(m.x, max(m.y, m.z)));
    return float4(max(c - g * (1.0 - a), 0.0), a);
}
static float3 pick(constant U &u, float3 night, float3 day) { return mix(night, day, u.day); }

// ── Shared programs ──────────────────────────────────────────────────────────

VS(screen_vs) {
    float2 q = float2(vid & 1, vid >> 1);
    V o = {};
    o.p = q * u.res;
    o.pos = float4(q.x * 2.0 - 1.0, 1.0 - q.y * 2.0, 0.0, 1.0);
    return o;
}

// A picture as a card in space. k0: offset, scale; k1: turn; k1.w: 0 the composer, 1 the message.
static float3x3 turned(float3 r) {
    float a = cos(r.x), b = cos(r.y), c = cos(r.z), d = sin(r.x), e = sin(r.y), f = sin(r.z);
    return float3x3(float3(c * b, f * b, -e), float3(c * e * d - f * a, f * e * d + c * a, b * d), float3(c * e * a + f * d, f * e * a - c * d, b * a));
}
VS(card_vs) {
    bool note = d.k[1].w > 0.5;
    float4 B = note ? u.mail : u.box, r = note ? u.mail_rect : u.box_rect;
    float3x3 R = turned(d.k[1].xyz);
    V o = {};
    o.p = r.xy + float2(vid & 1, vid >> 1) * r.zw;
    float2 c = B.xy + B.zw * 0.5;
    float4 fall = note ? float4(0) : u.drop;
    float3 w = float3(c + fall.xy, 0) + d.k[0].xyz + R * float3((o.p - c) * d.k[0].w * (1.0 + fall.zw), 0);
    o.v = float4(w, 0);
    o.n = R * float3(0, 0, 1);
    o.pos = proj(u, w);
    return o;
}
static float4 paint(constant U &u, constant D &d, texture2d<float> b, texture2d<float> n, float2 p) { return d.k[1].w > 0.5 ? at_note(u, n, p) : at_box(u, b, p); }
FS(card_fs) { // k2: how much, from where down, how white what stands under the box is (its dark ink is lost on leaves)
    float4 c = paint(u, d, box_t, note_t, in.p);
    c.rgb = mix(c.rgb, float3(c.a), d.k[2].z * u.day * u.bare * step(u.box.y + u.box.w + 1.0, in.p.y) * smoothstep(0.15, 0.45, c.a));
    return inside(u, in, c * d.k[2].x * step(d.k[2].y, in.p.y));
}

// Soft round spots. a: place, radius; b: colour. k0.x: 0 light, 1 mist
VS(spots_vs) {
    float4 a = inst[iid * 2], b = inst[iid * 2 + 1];
    V o = {};
    o.p = float2(vid & 1, vid >> 1) * 2.0 - 1.0;
    o.v = b;
    o.pos = proj(u, float3(a.xy + o.p * a.w, a.z));
    return o;
}
FS(spots_fs) {
    float r = length(in.p), k = exp(-r * r * 4.0) * smoothstep(1.0, 0.8, r);
    float a = in.v.a * k;
    return fin(u, in, float4(in.v.rgb * a, a * mix(d.k[0].x, 1.0, u.day)));
}

FS(low_fs) { // laid over: it was drawn small, and with grain, which goes here
    float2 at = in.pos.xy / (u.res * u.dpr), e = 0.8 / float2(low_t.get_width(), low_t.get_height());
    return (low_t.sample(smp, at + e) + low_t.sample(smp, at - e) + low_t.sample(smp, at + float2(e.x, -e.y)) + low_t.sample(smp, at + float2(-e.x, e.y))) * 0.25;
}

// ── Flood ────────────────────────────────────────────────────────────────────
// The sheet is a tank. wl: the water's height across it.

static float surf(constant U &u, float x) {
    float i = clamp((x - u.sheet.x) / u.sheet.z, 0.0, 1.0) * 128.0;
    int k = int(min(i, 127.0));
    return mix(u.wl[k], u.wl[k + 1], i - float(k));
}
static float3 water(constant U &u, float2 p, float s) {
    float t = u.time, dd = max(p.y - s, 0.0), mid = 0.35 + 0.65 * gauss((p.x - u.eye.x) / (u.sheet.z * 0.46));
    float3 c = mix(pick(u, float3(0.006, 0.050, 0.075), float3(0.36, 0.70, 0.78)), pick(u, float3(0.035, 0.30, 0.38), float3(0.62, 0.88, 0.91)) * mix(0.30 + 0.85 * mid, 1.0, u.day), exp(-dd / 150.0));
    float2 v = p - float2(u.eye.x, s - 330.0);
    float a = atan2(v.x, v.y);
    float ray = pow(vn(float2(a * 17.0 + t * 0.12, t * 0.2)) * 0.55 + vn(float2(a * 41.0 - t * 0.16, 3.0)) * 0.45, 2.6);
    c += pick(u, float3(0.16, 0.55, 0.60), float3(0.40, 0.30, 0.26)) * ray * exp(-dd / 260.0) * 0.75 * exp(-a * a * 1.5);
    float2 q = float2(p.x * 0.030, dd * 0.06);
    q += float2(vn(q * 1.7 + t * 0.4), vn(q * 1.7 - t * 0.35)) * 1.3;
    float cau = pow(1.0 - abs(vn(q * 1.6 + t * 0.2) * 2.0 - 1.0), 6.0);
    return c + pick(u, float3(0.30, 0.80, 0.82), float3(0.55, 0.42, 0.36)) * cau * exp(-dd / 30.0) * 0.28 * mid;
}
FS(flood_tank) {
    float2 p = in.p;
    float s = surf(u, p.x), rim = s - 13.0 - 4.0 * sin(p.x * 0.013 + u.time * 0.9);
    if (p.y < rim - 6.0) return float4(0);
    float3 c = u.ground.rgb;
    float mid = 0.35 + 0.65 * gauss((p.x - u.eye.x) / (u.sheet.z * 0.42)), a = 1.0;
    if (p.y >= s) c = water(u, p, s);
    else { // the top of the water, seen over the near edge
        float k = saturate((p.y - rim) / max(s - rim, 1.0)), n = fbm(float2(p.x * 0.012 + u.time * 0.3, k * 3.0 - u.time * 0.6));
        c = mix(pick(u, float3(0.03, 0.10, 0.13), float3(0.60, 0.85, 0.89)), pick(u, float3(0.20, 0.46, 0.52), float3(0.88, 0.97, 0.98)), n * n * 1.6) * mix(0.25 + mid, 1.0, u.day);
        c += float3(0.75, 0.95, 1.0) * smoothstep(0.62, 0.80, n) * 0.5 * mid;
        a = smoothstep(rim - 1.0, rim + 1.0, p.y);
    }
    float e = p.y - s, m = 0.25 + mid * 0.9;
    c += float3(0.70, 0.95, 1.0) * (exp(-pow(e + 0.6, 2.0) * 1.1) * 0.62 + exp(-max(e, 0.0) * 0.28) * step(0.0, e) * 0.16) * m;
    c += (h2(p * 3.0) - 0.5) / 255.0;
    a *= mix(1.0, 0.94, smoothstep(0.0, 90.0, e));
    return inside(u, in, float4(saturate(c) * a, a));
}
FS(flood_card) { // the composer or the message, half under water
    float3 w = in.v.xyz;
    float2 p = in.p, s = u.eye + (w.xy - u.eye) * CAM / (CAM - w.z);
    float e = s.y - surf(u, s.x), un = smoothstep(-0.7, 0.7, e);
    float2 q = p;
    q.x += un * (sin(p.y * 0.25 + u.time * 2.3) * 1.0 + sin(p.y * 0.12 - u.time * 1.5 + p.x * 0.02) * 0.9) * min(e * 0.07, 1.0);
    float4 c = paint(u, d, box_t, note_t, q);
    float deep = smoothstep(40.0, 190.0, e);
    c.rgb = mix(c.rgb, c.rgb * float3(0.70, 0.95, 1.0) + float3(0.008, 0.050, 0.062) * c.a, un * 0.8);
    c.rgb = mix(c.rgb, pick(u, float3(0.02, 0.17, 0.22), float3(0.45, 0.76, 0.82)) * c.a, deep * 0.75);
    float g = exp(-pow(e + 1.1, 2.0) * 1.2) * 0.42 * step(0.02, c.a);
    c.rgb = c.rgb * (1.0 - exp(-e * e * 0.6) * 0.3 * step(0.02, c.a)) + float3(0.70, 0.93, 1.0) * g * c.a;
    return inside(u, in, c);
}
FS(flood_bub) { // over spots_vs
    float2 q = in.p;
    float r = length(q);
    if (r > 1.0) return float4(0);
    float e = smoothstep(0.55, 0.95, r) * smoothstep(1.0, 0.92, r), h = exp(-dot(q + float2(0.36, 0.42), q + float2(0.36, 0.42)) * 16.0);
    return fin(u, in, float4(in.v.rgb * (e * 0.62 + h * 1.1 + 0.05) * in.v.a, (e * 0.35 + h * 0.5) * in.v.a));
}
FS(flood_jet) { // k0: x at its foot, x at its top, how high, half its width; k1.x: how torn
    float2 p = in.p;
    float4 jet = d.k[0];
    float torn = d.k[1].x, t = u.time, s = surf(u, p.x), up = s - p.y, k = saturate(up / max(s - jet.z, 1.0));
    if (up < -3.0 || p.y < jet.z - 40.0) return float4(0);
    float x = p.x - mix(jet.x, jet.y, smoothstep(0.0, 1.0, k)), n = fbm(float2(p.x * 0.050, (p.y + t * 760.0) * 0.0085)), m = fbm(float2(p.x * 0.15 + 4.0, (p.y + t * 1150.0) * 0.016));
    float w = jet.w * (1.0 + 2.2 * exp(-max(up, 0.0) / 15.0) + 0.35 * smoothstep(0.6, 1.0, k)), e = w * (0.62 + 0.80 * n) - abs(x), z = sqrt(max(1.0 - pow(x / max(w * 1.1, 1.0), 2.0), 0.0));
    float a = smoothstep(-1.0, 5.0, e) * smoothstep(jet.z - 4.0 - 34.0 * m, jet.z + 10.0, p.y) * smoothstep(-3.0, 1.0, up) * smoothstep(torn - 0.10, torn + 0.10, n * 0.65 + m * 0.35 + 0.10);
    float3 c = mix(pick(u, float3(0.012, 0.11, 0.15), float3(0.46, 0.76, 0.83)), pick(u, float3(0.10, 0.50, 0.57), float3(0.74, 0.93, 0.95)), smoothstep(0.2, 0.8, n) * (0.35 + 0.65 * z));
    c += float3(0.70, 0.95, 1.0) * smoothstep(0.50, 0.78, m) * (0.45 + 0.4 * k) + float3(0.6, 0.9, 0.95) * exp(-e * e * 0.05) * 0.35;
    return fin(u, in, float4(min(c, 1.0) * a, a * 0.94));
}

// ── Zero ─────────────────────────────────────────────────────────────────────
// No gravity: the box hangs in a drop of water, and the words pull a drop of their own out of it.
// k0: the message's drop: place, size of its words, wobble; k1: 0 round 1 the bubble's shape, skin, neck, calm;
// k2: the box's drop: offset, turn, size; k3.x: how far the message's skin has drawn back

static float zsqueeze(constant U &u, constant D &d) { return mix(clamp(94.0 / (u.mail.z * 0.5 + 26.0), 0.3, 1.0), 1.0, d.k[1].x); }
static float zdrop(constant U &u, constant D &d, float2 q) {
    float t = u.time, budk = d.k[1].x, w = d.k[0].w;
    float2 l = (q - d.k[0].xy) / d.k[0].z, H = u.mail.zw * 0.5 + float2(26.0, 22.0) * d.k[1].y;
    H = mix(float2(min(H.x, 96.0 + H.y * 0.3), max(H.y, 58.0)), H, budk);
    float r = min(H.x, H.y) * 0.98, a = atan2(l.y, l.x);
    float2 e = abs(l) - H + r;
    return length(max(e, 0.0)) + min(max(e.x, e.y), 0.0) - r + (sin(a * 2.0 + t * 7.0) * 4.0 + sin(a * 3.0 - t * 9.0 + 1.0) * 2.6 + sin(l.x * 0.05 + t * 6.0) * 2.0) * w;
}
static float3 wetlight(constant U &u, float3 N, float3 r, float3 e, float z, float sl, float fr, float a, float dd, float2 p) {
    float ca = pow(1.0 - abs(vn(p * 0.022 + N.xy * 2.0 + u.time * 0.25) * 2.0 - 1.0), 5.0);
    float3 night = float3(0.010, 0.030, 0.042) * (0.6 + z) + float3(0.05, 0.26, 0.34) * pow(max(N.y, 0.0), 1.6) * sl * 0.95 + float3(0.02, 0.09, 0.13) * pow(1.0 - N.z, 1.5) + float3(0.10, 0.34, 0.40) * ca * 0.20 * smoothstep(-0.3, 0.7, N.y);
    float3 day = float3(0.80, 0.93, 0.96) - float3(0.42, 0.24, 0.18) * pow(1.0 - N.z, 1.3) + float3(0.16, 0.10, 0.08) * ca * smoothstep(-0.3, 0.7, N.y);
    night += max(u.ground.rgb - 0.12, 0.0) * 0.62 * (0.55 + 0.45 * z); // a coloured sheet shows through
    float3 depth = pick(u, night, day * 0.96);
    return depth * (1.0 - a * mix(0.82, 1.0, u.day)) + e * (fr * 1.25 + 0.05) * mix(1.0, 0.5, u.day) + float3(1.0) * pow(max(dot(r, normalize(float3(-0.45, -0.75, 0.55))), 0.0), 240.0) * 1.6
        + float3(0.55, 0.80, 0.9) * pow(max(dot(r, normalize(float3(0.6, 0.65, 0.35))), 0.0), 40.0) * 0.32 + float3(0.45, 0.75, 0.85) * smoothstep(0.0, -2.6, dd) * smoothstep(-6.0, -2.6, dd) * 0.22;
}
static float2 zlocal(constant U &u, constant D &d, float2 q) {
    q -= u.eye + d.k[2].xy;
    float c = cos(d.k[2].z), s = sin(d.k[2].z);
    return float2(c * q.x + s * q.y, -s * q.x + c * q.y);
}
static float zbody(constant U &u, constant D &d, float2 q) {
    float2 l = zlocal(u, d, q);
    float t = u.time, a = atan2(l.y * 3.0, l.x), calm = d.k[1].w, big = d.k[2].w, drop_h = min(62.0, max(u.sheet.y + u.sheet.w - u.eye.y - 26.0, 30.0));
    float2 H = u.box.zw * 0.5 + (float2(min(54.0, max(u.box.x - u.sheet.x - 7.0, 8.0)), drop_h - u.box.w * 0.5 + 8.0) + float2(sin(t * 0.9), cos(t * 1.1)) * 4.0) * big;
    float r = min(H.x, H.y) * 0.98;
    float2 e = abs(l - float2(0.0, 8.0 * big)) - H + r;
    float dd = length(max(e, 0.0)) + min(max(e.x, e.y), 0.0) - r;
    return dd + (sin(l.x * 0.016 + t * 1.3) * 4.0 * calm + sin(l.x * 0.031 - t * 1.7 + 1.0) * 2.6 * calm + sin(a * 3.0 + t) * 2.0) * big;
}
static float zfield(constant U &u, constant D &d, float2 q) {
    float b0 = zbody(u, d, q), neck = d.k[1].z;
    if (neck <= 0.0) return b0;
    float b = zdrop(u, d, q), k = 130.0 * neck, h = max(k - abs(b0 - b), 0.0) / k;
    return min(b0, b) - h * h * k * 0.25;
}
static float2 zwaves(constant U &u, float2 q) {
    float2 g = float2(0);
    for (int i = 0; i < 10; i++) {
        if (u.hit[i].w <= 0.0) continue;
        float2 e = q - u.hit[i].xy;
        float r = length(e) + 0.01, a = u.hit[i].z, f = r - a * 250.0;
        g += e / r * cos(f * 0.105) * exp(-f * f / 1500.0) * u.hit[i].w * exp(-a * 2.1);
    }
    return g / (1.0 + length(g) * 0.9);
}
FS(zero_blob) {
    float2 p = in.p - u.drop.xy;
    float neck = d.k[1].z, dd = zfield(u, d, p);
    if (dd > 2.0) return float4(0);
    float own = neck > 0.0 ? smoothstep(-14.0, 14.0, zbody(u, d, p) - zdrop(u, d, p)) : 0.0, R = mix(clamp(u.box.x - u.sheet.x + 7.0, 20.0, 50.0), 46.0, own);
    float2 E = float2(1.2, 0.0), g = float2(zfield(u, d, p + E.xy) - zfield(u, d, p - E.xy), zfield(u, d, p + E.yx) - zfield(u, d, p - E.yx)) / 2.4;
    float t = saturate(-dd / R), z = sqrt(1.0 - (1.0 - t) * (1.0 - t)), sl = 1.0 - t;
    sl *= smoothstep(0.0, 0.12, sl);
    float3 N = normalize(float3(g * sl, max(z, 0.02)));
    float2 wv = zwaves(u, p);
    N = normalize(N + float3(wv * 0.42 * min(-dd / 20.0, 1.0), 0));
    float in_ = smoothstep(0.8, -0.8, dd);
    // Light from inside bends on its way out: what is seen lies further in, and a little apart for each colour
    float2 off = (g * pow(sl, 2.4) * -R * mix(0.85, 0.35, u.day) + wv * 7.0) * u.veil, D2 = N.xy * N.xy * sign(N.xy) * 1.2 * u.veil, q = zlocal(u, d, p) + u.eye + off;
    float4 n0 = at_box(u, box_t, q), n1 = at_box(u, box_t, q + D2), n2 = at_box(u, box_t, q - D2);
    float3 col = float3(n1.r, n0.g, n2.b);
    float row = 1.0 - smoothstep(1.0, 4.0, q.y - u.box.y - u.box.w) * d.k[2].w; // so far down it bends too much to be read
    col *= row;
    float a = n0.a * row;
    if (own > 0.0) {
        float2 v = u.mail.xy + u.mail.zw * 0.5 + (p - d.k[0].xy) / d.k[0].z / zsqueeze(u, d) + off;
        float4 m0 = at_note(u, note_t, v), m1 = at_note(u, note_t, v + D2), m2 = at_note(u, note_t, v - D2);
        col = mix(col, float3(m1.r, m0.g, m2.b), own);
        a = mix(a, m0.a, own);
    }
    float3 r = reflect(float3(0, 0, -1), N), e = studio(r);
    float3 c = wetlight(u, N, r, e, z, sl, 0.03 + 0.97 * pow(1.0 - max(N.z, 0.0), 4.0), a, dd, p) + col * mix(float3(0.93, 1.0, 1.02), float3(1.0), u.day) + float3(0.5, 0.8, 0.9) * length(wv) * 0.05;
    float k = in_ * u.veil;
    float body = mix(mix(0.90, 0.62, u.day), 1.0, a);
    float4 o = float4(min(c, 1.0) * (u.day > 0.5 ? mix(0.62, 1.0, a) : 1.0) * k, body * k);
    return inside(u, in, o + (own < 0.5 ? n0 * row * (1.0 - u.veil) : float4(0)));
}
FS(zero_drop) {
    float2 p = in.p;
    float dd = zdrop(u, d, p), open = d.k[3].x, budk = d.k[1].x;
    if (dd > 2.0) return float4(0);
    float2 g = float2(zdrop(u, d, p + float2(1.2, 0)) - zdrop(u, d, p - float2(1.2, 0)), zdrop(u, d, p + float2(0, 1.2)) - zdrop(u, d, p - float2(0, 1.2))) / 2.4;
    float R = mix(46.0, 24.0, budk), sl = 1.0 - saturate(-dd / R), z = sqrt(1.0 - sl * sl);
    float3 N = normalize(float3(g * sl, max(z, 0.02)));
    float2 q = u.mail.xy + u.mail.zw * 0.5 + (p - d.k[0].xy) / d.k[0].z / zsqueeze(u, d) - g * pow(sl, 2.2) * R * 0.8, D2 = N.xy * N.xy * sign(N.xy) * 3.0;
    float4 n0 = at_note(u, note_t, q), n1 = at_note(u, note_t, q + D2), n2 = at_note(u, note_t, q - D2);
    float3 r = reflect(float3(0, 0, -1), N), e = studio(r);
    float3 c = wetlight(u, N, r, e, z, sl, 0.03 + 0.97 * pow(1.0 - max(N.z, 0.0), 4.0), n0.a, dd, p) + float3(n1.r, n0.g, n2.b) * mix(float3(0.93, 1.0, 1.02), float3(1.0), u.day);
    float in_ = smoothstep(0.8, -0.8, dd);
    float4 w = float4(min(c, 1.0) * (u.day > 0.5 ? mix(0.62, 1.0, n0.a) : 1.0) * in_, in_ * mix(mix(0.90, 0.62, u.day), 1.0, n0.a));
    float h = length((p - u.mail.xy - float2(u.mail.z * 0.18, 0.0)) * float2(1.0, 1.4)) - open + (vn(p * 0.07) - 0.5) * 22.0, on = step(0.001, open), gone = smoothstep(-1.0, 1.0, -h) * on;
    w = mix(w, at_note(u, note_t, p), gone);
    w.rgb += float3(0.7, 0.92, 1.0) * exp(-h * h * 0.06) * in_ * (1.0 - gone * 0.5) * on * 0.7;
    w.a = max(w.a, max(w.r, max(w.g, w.b)));
    return inside(u, in, w);
}

// ── Snow ─────────────────────────────────────────────────────────────────────

FS(snow_bank) { // what lies on the box; wl: how deep, left to right
    float2 p = in.p - u.drop.xy;
    float x = p.x - u.box.x;
    if (x < 0.0 || x > u.box.z || abs(p.y - u.box.y) > 24.0) return float4(0);
    float i = clamp(x / u.box.z, 0.0, 1.0) * 128.0;
    int k = int(min(i, 127.0));
    float h = mix(u.wl[k], u.wl[k + 1], i - float(k)), e = min(x, u.box.z - x), dr = u.box_r - e;
    float top = u.box.y + (dr > 0.0 ? u.box_r - sqrt(max(u.box_r * u.box_r - dr * dr, 0.0)) : 0.0);
    float lip = min(h * 0.4, 0.4 + 2.5 * vn(float2(x * 0.07, 7.0)));
    float a = smoothstep(top - h - 0.5, top - h + 0.5, p.y) * smoothstep(top + lip + 0.5, top + lip - 0.5, p.y) * smoothstep(0.3, 1.2, h);
    float y = (p.y - (u.box.y - 9.0)) / 12.0;
    float3 c = mix(float3(1.0), float3(0.93, 0.957, 0.99), smoothstep(0.0, 0.4, y));
    c = mix(c, float3(0.765, 0.824, 0.918), smoothstep(0.4, 0.75, y));
    c = mix(c, float3(0.557, 0.647, 0.796), smoothstep(0.75, 1.0, y));
    c = mix(c, float3(0.42, 0.53, 0.70), u.day * 0.35 * smoothstep(top - h + 2.2, top - h, p.y)); // an edge on a light sheet
    float g = h2(floor(p * 1.6));
    c += (step(0.93, g) - step(g, 0.07)) * 0.10;
    return fin(u, in, float4(saturate(c) * a, a));
}
VS(spin_vs) { // k0: place, radius, turn
    V o = {};
    o.p = (float2(vid & 1, vid >> 1) * 2.0 - 1.0) * 1.2;
    o.pos = proj(u, float3(d.k[0].xy + o.p * d.k[0].z, 0));
    return o;
}
FS(snow_ball) { // one light: the shade stays, the lumps turn
    float2 p = in.p;
    float t = d.k[0].w, l = length(p), ca = cos(t), sa = sin(t), D2 = max(l, 0.001);
    float2 q = float2(p.x * ca + p.y * sa, p.y * ca - p.x * sa);
    float rim = 0.98 + 0.2 * (vn(q / D2 * 1.6 + 7.0) - 0.5) + 0.1 * (vn(q / D2 * 4.0 + 20.0) - 0.5), z = sqrt(max(1.0 - l * l / (rim * rim), 0.0));
    float g = -p.x * 0.42 - p.y * 0.7 + z * 0.58 + (vn(q * 2.4 + 30.0) - 0.5) * 0.55 + (vn(q * 5.5 + 50.0) - 0.5) * 0.35, s = (1.0 - smoothstep(-0.35, 0.75, g)) * 0.9;
    float a = saturate((rim - l) * d.k[0].z * u.dpr + 0.5) * d.k[1].x;
    return inside(u, in, float4(mix(float3(0.957, 0.973, 1.0), float3(0.50, 0.588, 0.75), s) * a, a));
}
VS(disc_vs) { // a: place, radius, how much
    float4 a = inst[iid];
    V o = {};
    o.p = (float2(vid & 1, vid >> 1) * 2.0 - 1.0) * (a.z + 1.0);
    o.v = float4(a.xy, a.z, a.w);
    o.pos = proj(u, float3(a.xy + o.p, 0));
    return o;
}
FS(snow_clump) { // k0: colour; it stays off the words
    float a = smoothstep(0.6, -0.6, length(in.p) - in.v.z) * in.v.w * smoothstep(-0.5, 0.5, plate(in.v.xy + in.p, u.mail, u.mail_r));
    return inside(u, in, float4(d.k[0].rgb * a, a));
}

// ── Cloud ────────────────────────────────────────────────────────────────────
// k0: the message's cloud: place, size, how much; k1: how high the sea stands, its stalk's thinning, nearer than the box, -

static float n3(texture3d<float> vol, float3 p) {
    float3 i = floor(p), f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    return vol.sample(rep, (i + f + 0.5) / 32.0, level(0.0)).r;
}
static float cform(constant U &u, constant D &d, texture3d<float> vol, float3 q) { // where there is cloud at all, before it is torn up
    float4 puff = d.k[0];
    float S = d.k[1].x, stalk = d.k[1].y, t = u.time;
    float s = (q.y - S) / 58.0 + (n3(vol, float3(q.x * 0.0052 + t * 0.03, 3.5, q.z * 0.0052 + t * 0.02)) - 0.5) * 1.5;
    s -= smoothstep(-6.0, 26.0, q.z) * (0.25 + 1.5 * (1.0 - puff.w) * exp(-max(plate(q.xy, float4(u.box.x, u.box.y, u.box.z, u.box.w + 30.0), 18.0), 0.0) / 24.0));
    if (puff.w > 0.0) {
        float3 R = float3(u.mail.z * 0.5 + 58.0, u.mail.w * 0.5 + 50.0, 74.0) * puff.z, e = (q - float3(puff.xy, 0.0)) / R;
        float b = (1.0 - length(e)) * 1.9 * puff.w - (1.0 - puff.w) * 1.2;
        float k = saturate((q.y - puff.y) / max(S - puff.y, 1.0));
        float c = q.y < puff.y ? -9.0 : (1.0 - length(float2(q.x - puff.x, q.z * 1.6) / (R.x * mix(0.78, 1.25, k * k)))) * 1.5 - stalk * 3.0;
        s = max(s, max(b, c));
    }
    return s;
}
FS(cloud_sky) {
    float2 p = in.p;
    float t = u.time, S = d.k[1].x;
    bool front = d.k[1].z > 0.5;
    if (p.y < min(S - 190.0, d.k[0].w > 0.0 ? d.k[0].y - (u.mail.w * 0.5 + 130.0) * d.k[0].z : 9e3)) return float4(0);
    float za = front ? 110.0 : -14.0, zb = front ? 14.0 : -900.0;
    int M = front ? 9 : 26;
    float T = 1.0, j = h2(p + fract(t) * 7.0);
    float3 col = float3(0);
    float3 dusk = pick(u, float3(0.62, 0.34, 0.22), float3(0.16, 0.10, 0.05));
    float3 step_ = float3(t * 0.05, t * 0.03, -t * 0.04);
    for (int i = 0; i < M; i++) {
        if (T < 0.02) break;
        float v = (float(i) + j) / float(M), z = front ? mix(za, zb, v) : mix(za, zb, v * v * 0.75 + v * 0.25), ds = (za - zb) / float(M) * (front ? 1.0 : (1.5 * v + 0.25));
        float3 q = float3(u.eye + (p - u.eye) * (CAM - z) / CAM, z);
        float s = cform(u, d, vol, q);
        if (s < -1.1) continue;
        float dn = saturate(s);
        if (s < 2.2) {
            float3 w = q * 0.0125 + step_;
            float n = n3(vol, w) * 0.52 + n3(vol, w * 2.13 + 7.0) * 0.27 + n3(vol, w * 4.4 + t * 0.05) * 0.14 + n3(vol, w * 9.1) * 0.07;
            dn = saturate((s + (n - 0.52) * 2.7) * 1.7);
        }
        if (dn < 0.01) continue;
        float3 l = q + float3(-14.0, -34.0, -20.0), lw = l * 0.0125 + step_;
        float up = saturate((cform(u, d, vol, l) + (n3(vol, lw) * 0.68 + n3(vol, lw * 2.13 + 7.0) * 0.32 - 0.52) * 2.7) * 1.7), far = smoothstep(-120.0, -900.0, z);
        float lit = exp(-up * 2.1) * (1.0 - 0.35 * dn);
        float3 c = mix(pick(u, float3(0.125, 0.145, 0.200), float3(0.62, 0.70, 0.82)), pick(u, float3(0.80, 0.85, 0.96), float3(1.0)), lit * mix(0.82, 1.0, u.day));
        c += dusk * lit * (0.16 + 0.6 * far);
        for (int k = 0; k < 6; k++) { // lit from inside where something touched it
            if (u.hit[k].w <= 0.0) continue;
            float3 e = q - float3(u.hit[k].xy, -26.0);
            c += float3(1.0, 0.80, 0.56) * u.hit[k].w * exp(-u.hit[k].z * 3.4) * smoothstep(0.0, 0.035, u.hit[k].z) * exp(-length(e * float3(0.8, 1.0, 0.8)) / 46.0) * mix(0.78, 0.3, u.day) * (1.2 - dn * 0.6);
        }
        c *= 1.0 - mix(0.55, 0.12, u.day) * exp(-max(plate(q.xy, float4(u.box.x, u.box.y, u.box.z, u.box.w + 34.0), 18.0), 0.0) / 22.0) * smoothstep(-330.0, -20.0, z) * step(z, 0.0); // the box's shadow
        float a = 1.0 - exp(-dn * ds * (front ? 0.017 : 0.050));
        col += T * a * min(c, 1.0);
        T *= 1.0 - a;
    }
    float side = mix(0.25, 1.0, exp(-pow((p.x - u.eye.x) / (u.sheet.z * 0.56), 4.0)));
    return fin(u, in, float4(col, 1.0 - T) * side);
}

// ── Balloon ──────────────────────────────────────────────────────────────────
// k0: place, turn, -; k1: how full, 0 plain 1 foil, 0 the box 1 the message

static float2 foil(constant U &u, constant D &d, float2 l) { // distance to the edge, height
    float inf = d.k[1].x, real = d.k[1].y, old = d.k[1].z;
    float2 H = (old > 0.5 ? u.mail.zw : u.box.zw) * 0.5;
    float g = inf * (old > 0.5 ? 9.0 : 13.0), rr = (old > 0.5 ? u.mail_r : u.box_r) + g;
    rr = min(rr, min(H.x, H.y) + g);
    float2 e = abs(l) - H - g + rr;
    float v = e.x > 0.0 ? (H.x + atan2(e.x, max(e.y, 0.01)) * rr) : abs(l.x);
    v = v * sign(l.x) + step(0.0, l.y) * 37.0;
    float dd = length(max(e, 0.0)) + min(max(e.x, e.y), 0.0) - rr + inf * real * ((vn(float2(v * 0.17, 1.0)) - 0.5) * 3.6 + (vn(float2(v * 0.37, 4.0)) - 0.5) * 1.6);
    float R = min(H.y + g, 40.0), t = saturate(-dd / R), k = 1.0 - t;
    float h = inf * R * 0.78 * sqrt(max(1.0 - k * k, 0.0));
    h += real * inf * k * k * ((vn(float2(v * 0.17, 1.0)) - 0.5) * 9.0 + (vn(float2(v * 0.37, 4.0)) - 0.5) * 5.0); // the seam gathers the foil
    float slack = real * pow(1.0 - min(inf, 1.0), 3.0) * 1.25 * (old > 0.5 ? 0.30 : 1.0);
    float2 c = l * 0.030;
    c += float2(vn(c * 1.7), vn(c * 1.7 + 5.0)) * 1.4;
    h += slack * (abs(vn(c) * 2.0 - 1.0) * 8.0 + abs(vn(c * 2.3 + 3.0) * 2.0 - 1.0) * 3.5) * smoothstep(0.0, 0.5, t);
    return float2(dd, h);
}
FS(foil_skin) {
    float2 q = in.p - d.k[0].xy - (d.k[1].z > 0.5 ? float2(0) : u.drop.xy);
    float cs = cos(d.k[0].z), sn = sin(d.k[0].z), real = d.k[1].y, old = d.k[1].z;
    float2 l = float2(cs * q.x + sn * q.y, -sn * q.x + cs * q.y);
    float4 R0 = old > 0.5 ? u.mail : u.box;
    float2 H = R0.zw * 0.5 + 22.0;
    if (abs(l.x) > H.x || abs(l.y) > H.y) return float4(0);
    float2 at = l + R0.xy + R0.zw * 0.5;
    float4 plain = old > 0.5 ? at_note(u, note_t, at) : at_box(u, box_t, at) * step(at.y, u.box.y + u.box.w + 1.0);
    float2 f = foil(u, d, l);
    if (f.x > 1.0) return inside(u, in, plain * (1.0 - real));
    const float E = 0.9;
    float2 g = float2(foil(u, d, l + float2(E, 0)).y - foil(u, d, l - float2(E, 0)).y, foil(u, d, l + float2(0, E)).y - foil(u, d, l - float2(0, E)).y) / (2.0 * E);
    g = float2(cs * g.x - sn * g.y, sn * g.x + cs * g.y);
    float3 N = normalize(float3(-g, 1.0)), r = reflect(float3(0, 0, -1), N), e = studio(r);
    float fr = 0.55 + 0.45 * pow(1.0 - N.z, 3.0);
    at -= N.xy * f.y * 0.10;
    float in_ = smoothstep(-2.0, -4.0, plate(at, R0, old > 0.5 ? u.mail_r : u.box_r));
    float4 ink; // the print: what is written on it
    if (old > 0.5) ink = at_note(u, word_t, at) * in_;
    else { float4 c = at_box(u, box_t, at); ink = float4(c.rgb, 1.0) * ink_of(u, c) * in_; }
    float hz = r.y * 0.5 + 0.5;
    float3 room = mix(float3(0.30, 0.33, 0.40), float3(0.035, 0.037, 0.045), smoothstep(0.0, 0.42, hz));
    room = mix(room, float3(0.17, 0.155, 0.15), smoothstep(0.56, 1.0, hz));
    room = mix(room, 0.52 + room * 1.25, u.paper);
    float3 metal = room * 1.15 + e * float3(1.0, 1.0, 1.03) * fr * 1.15 + float3(0.62, 0.67, 0.78) * pow(max(dot(r, normalize(float3(0.3, 0.8, 0.35))), 0.0), 5.0) * 0.30 + pow(max(dot(r, normalize(float3(-0.5, -0.62, 0.6))), 0.0), 160.0) * 1.3;
    metal *= smoothstep(0.5, -3.5, f.x) * 0.7 + 0.3;
    float near = old > 0.5 ? note_t.sample(smp, (at - u.mail_rect.xy) / u.mail_rect.zw, level(0.0)).a * smoothstep(0.02, 0.10, word_t.sample(smp, (at - u.mail_rect.xy) / u.mail_rect.zw, level(3.2)).a)
                          : smoothstep(0.03, 0.12, distance(box_t.sample(smp, (at - u.box_rect.xy) / u.box_rect.zw, level(3.2)).rgb, u.fill.rgb));
    metal = mix(metal, mix(metal * 0.20, 0.80 + metal * 0.14, u.paper), near * in_); // the print is matt, so words stay readable
    float3 c = min(metal, 1.0) * (1.0 - ink.a) + ink.rgb;
    float a = smoothstep(0.7, -0.7, f.x);
    return inside(u, in, mix(plain, float4(c * a, a), real));
}
VS(cord_vs) { // a: from, to; b: half its width there and there, how much
    float4 a = inst[iid * 2], b = inst[iid * 2 + 1];
    float2 g = a.zw - a.xy, n = normalize(float2(g.y, -g.x) + 0.0001);
    float s = (vid & 1) ? 1.0 : -1.0, t = float(vid >> 1);
    V o = {};
    o.v = float4(s, b.z, 0, 0);
    o.pos = proj(u, float3(mix(a.xy, a.zw, t * 1.04 - 0.02) + n * s * mix(b.x, b.y, t), 0));
    return o;
}
FS(cord_fs) {
    float x = in.v.x, z = sqrt(max(1.0 - x * x, 0.0)), a = smoothstep(1.0, 0.8, abs(x)) * in.v.y;
    float3 c = mix(pick(u, float3(0.10, 0.10, 0.115), float3(0.42, 0.44, 0.50)), pick(u, float3(0.62, 0.64, 0.70), float3(0.90, 0.91, 0.95)), pow(max(z * 0.72 - x * 0.62, 0.0), 2.2)) + float3(0.9) * pow(max(z * 0.8 - x * 0.6, 0.0), 24.0) * 0.6;
    return fin(u, in, float4(min(c, 1.0) * a, a));
}

// ── Meadow ───────────────────────────────────────────────────────────────────
// k0: the gust's front, its strength, where the wind is, how far the grass has grown; k1: the first blade, how many there are

static float wind(constant U &u, constant D &d, float x, float v) {
    float t = u.time + d.k[0].z, g = vn(float2(x * 0.0042 - t * 0.85, v * 2.2 - t * 0.12)), f = vn(float2(x * 0.017 - t * 2.1, v * 7.0));
    float w = (g * g * 1.9 - 0.35) + (f - 0.5) * 0.45, e = (x - d.k[0].x + v * 120.0) / 210.0;
    return w + d.k[0].y * exp(-e * e) * 2.6;
}
VS(grass_vs) {
    float id = d.k[1].x + float(vid / 24), N = d.k[1].y;
    int k = int(vid % 24);
    float3 r = h3(id * 0.731 + 1.7), s = h3(id * 1.317 + 9.1);
    float v = (id + 0.5) / N; // 0 the far edge, 1 at our feet
    float end = u.box.y + u.box.w, far = end - 30.0, base = mix(far, u.sheet.y + u.sheet.w + 60.0, pow(v, 1.25)), size = mix(0.42, 1.25, pow(v, 0.9)), x = mix(u.sheet.x - 40.0, u.sheet.x + u.sheet.z + 40.0, r.x);
    float H = (46.0 + 58.0 * r.y * r.y) * size * (0.7 + 0.75 * vn(float2(x * 0.011, v * 5.0)));
    float in_ = smoothstep(16.0, -6.0, abs(x - u.box.x - u.box.z * 0.5) - u.box.z * 0.5), room = (base - end - 3.0) * (0.55 + 0.6 * r.z), held = room < 5.0 ? 0.0 : min(room, H);
    H = mix(H, base > end - 14.0 ? held : min(H, 30.0), in_); // the box presses its own bed, and its words stay clear
    if (base > end - 14.0) // those beside it lean over its foot, not over its send button
        H = mix(H, min(H, base - end + u.box.w * 0.30), smoothstep(70.0, 24.0, abs(x - u.box.x - u.box.z * 0.5) - u.box.z * 0.5) * (1.0 - in_));
    H *= smoothstep(0.0, 1.0, d.k[0].w * 1.5 - r.z * 0.5);
    base += (1.0 - d.k[0].w) * 26.0;
    int seg = k / 6, c = k % 6;
    float a = (float(seg) + ((c == 1 || c == 2 || c == 4) ? 1.0 : 0.0)) / 4.0, side = (c == 0 || c == 1 || c == 3) ? -1.0 : 1.0;
    float W = wind(u, d, x, v), bend = clamp(W * 0.62 + (s.x - 0.5) * 0.55, -1.5, 1.75), th = bend * a, L = H * a;
    float2 P = float2(x, base) + float2(sin(th * 0.9) * L, -cos(th * 0.9) * L);
    P += float2(cos(th), sin(th)) * side * (1.25 + 1.5 * s.y) * size * (1.0 - a * a * 0.96);
    V o = {};
    o.v = float4(a, v, W, s.z);
    o.p = float2(side, x);
    o.n = float3(in_ * smoothstep(26.0, 4.0, abs(P.y - end - 18.0)), 0, 0);
    o.pos = proj(u, float3(P, 0));
    return o;
}
FS(grass_fs) {
    float a = in.v.x, mid = 0.30 + 0.70 * gauss((in.p.y - u.eye.x) / (u.sheet.z * 0.46)), shine = smoothstep(0.1, 1.4, in.v.z);
    float3 tip = mix(pick(u, float3(0.16, 0.30, 0.13), float3(0.36, 0.60, 0.22)), pick(u, float3(0.34, 0.44, 0.17), float3(0.62, 0.74, 0.28)), in.v.w);
    float3 c = mix(pick(u, float3(0.004, 0.010, 0.008), float3(0.16, 0.34, 0.13)), tip * mix(1.75 * (0.40 + 0.95 * shine + 0.25 * (1.0 - in.v.y)), 0.86 + 0.42 * shine, u.day), pow(a, 1.5));
    c += pick(u, float3(0.55, 0.68, 0.60), float3(0.35, 0.30, 0.18)) * pow(a, 5.0) * (0.10 + 0.42 * shine) * step(0.35, in.v.w);
    c *= (0.82 + 0.18 * in.p.x) * (1.0 - mix(0.62, -0.05, u.day) * in.n.x);
    c *= mix(mid, 1.0, u.day);
    return fin(u, in, float4(saturate(c), 1.0));
}
VS(sheet_vs) { // the message as a sheet of paper. k0: place, size; k1: tilt, swing, how loose
    int c = int(vid / 6);
    float2 f = (float2(c % 48, c / 48) + corner6(vid % 6)) / float2(48.0, 6.0);
    float loose = d.k[1].w, ph0 = d.k[1].z;
    float ca = cos(d.k[1].x), sa = sin(d.k[1].x), cz = cos(d.k[1].y), sz = sin(d.k[1].y);
    float3x3 R = float3x3(float3(cz, sz * ca, sz * sa), float3(-sz, cz * ca, cz * sa), float3(0.0, -sa, ca));
    V o = {};
    o.p = u.mail_rect.xy + f * u.mail_rect.zw;
    float2 l0 = o.p - u.mail.xy - u.mail.zw * 0.5;
    float3 q[3];
    for (int i = 0; i < 3; i++) {
        float2 l = l0 + (i == 1 ? float2(2, 0) : i == 2 ? float2(0, 2) : float2(0));
        float A = loose * (0.35 + 0.65 * (l.x / u.mail.z + 0.5)), ph = l.x * 0.021 + l.y * 0.012 - ph0;
        q[i] = R * float3(l.x, l.y + sin(ph * 0.9 + 0.6) * 9.0 * A, sin(ph) * 17.0 * A + sin(ph * 1.9 + 1.0) * 6.0 * A);
    }
    o.n = normalize(cross(q[1] - q[0], q[2] - q[0]));
    o.pos = proj(u, d.k[0].xyz + q[0] * d.k[0].w);
    return o;
}
FS(sheet_fs) {
    float3 N = normalize(in.n) * sign(in.n.z + 0.0001);
    float4 c = at_note(u, note_t, in.p);
    float l = max(dot(N, normalize(float3(-0.4, -0.7, 0.6))), 0.0);
    c.rgb = mix(c.rgb, min(c.rgb * mix(0.80 + 0.62 * l, 0.96 + 0.06 * l, u.day) + float3(0.30, 0.36, 0.36) * pow(l, 10.0) * 0.5 * c.a * (1.0 - u.day), c.a), d.k[1].w);
    return inside(u, in, c);
}

// ── Falls ────────────────────────────────────────────────────────────────────
// k0: flow, which way, the box's dip, how loose the column; k1: the message's own column: x, top, half its width, how much;
// k2: down to here, from here; k3..k5: what already lies in the chat

static float fallen(constant U &u, float y) { return sqrt(max(y - u.top + 150.0, 0.0) / 250.0); } // seconds since the lip, so it stretches as it speeds up
static float sheet_of(float x, float v) {
    x += (vn(float2(x * 0.013, v * 1.1)) - 0.5) * 30.0;
    float a = vn(float2(x * 0.024, v * 1.7)), b = vn(float2(x * 0.085 + 7.0, v * 4.2)), f = vn(float2(x * 0.26, v * 9.0)) * 0.55 + vn(float2(x * 0.62 + 9.0, v * 17.0)) * 0.45;
    float body = smoothstep(0.20, 0.80, a * 0.55 + b * 0.45), lace = smoothstep(0.34, 0.80, f * 0.70 + b * 0.34);
    return body * 0.42 + lace * (0.16 + 0.72 * body);
}
FS(falls_water) {
    float2 p = in.p;
    float flow = d.k[0].x, dir = d.k[0].y, loose = d.k[0].w, reach = min(u.box.z * 0.5 + 60.0, u.sheet.z * 0.5), m = abs(p.x - u.eye.x) / reach;
    float4 b = u.box, jet = d.k[1];
    b.y += d.k[0].z;
    if (m > 1.12) return float4(0);
    float v = fallen(u, p.y) - flow, x = p.x, push = 0.0;
    for (int i = 0; i < 6; i++) {
        if (u.hit[i].w <= 0.0) continue;
        float e = p.x - u.hit[i].x, q = u.hit[i].w * exp(-u.hit[i].z * 6.0) * sin(min(u.hit[i].z * 16.0, 1.57));
        push += q * 26.0 * exp(-e * e / 420.0);
        x -= sign(e) * q * 18.0 * exp(-e * e / 1800.0) * smoothstep(b.y - 150.0, b.y, p.y);
    }
    float ragged = (vn(float2(p.x * 0.045, v * 1.6)) - 0.5) * 0.26, edge = smoothstep(1.0, 0.70, m + ragged);
    edge *= smoothstep(0.0, -60.0, p.y - d.k[2].x + 90.0 * vn(float2(p.x * 0.05, 2.0))) * smoothstep(-60.0, 0.0, p.y - d.k[2].y - 90.0 * vn(float2(p.x * 0.05, 5.0))); // its first and last of the water
    float veil = sheet_of(x * 0.8 + 300.0, v * 0.8 + 3.0), near = sheet_of(x, v);
    float dx = abs(p.x - b.x - b.z * 0.5) - b.z * 0.5, dark = smoothstep(10.0, -26.0, dx) * step(b.y, p.y) * exp(-max(p.y - b.y - b.w - 34.0, 0.0) / 46.0);
    float dd = (veil * 0.30 + near * 0.80) * edge * (1.0 - 0.90 * dark), above = smoothstep(b.y - 30.0, b.y - 150.0, p.y);
    dd *= mix(1.0, 0.62, above); // the chat stays readable in front of it
    if (jet.w > 0.01) {
        float ty = jet.y - loose * (46.0 * vn(float2(p.x * 0.045, flow * 2.0)) + 20.0 * vn(float2(p.x * 0.17, flow * 4.0)) - 20.0), k = saturate((p.y - jet.y) / max(b.y - jet.y, 1.0));
        float w = jet.z * (1.0 - 0.10 * sin(3.14 * k)), e = abs(p.x - jet.x) / w + (vn(float2(p.x * 0.05, v * 1.5)) - 0.5) * 0.16;
        float jd = smoothstep(1.0, 0.62, e) * smoothstep(ty - 6.0 - 14.0 * loose, ty - 6.0 + 22.0 * loose + 0.01, p.y) * step(p.y, b.y + 4.0) * jet.w, s = sheet_of(x * 1.25 + 90.0, v * 1.5);
        dd = max(dd * (1.0 - 0.4 * jd), jd * (0.42 + s * 0.85 + 0.5 * (1.0 - loose) * exp(-max(p.y - jet.y, 0.0) / 16.0)));
    }
    float3 g = u.ground.rgb;
    float3 c = g + pick(u, float3(0.020, 0.042, 0.055), float3(-0.10, -0.045, -0.02)) * edge * (1.0 - 0.7 * dark);
    c = u.day > 0.5 ? mix(c, mix(float3(0.62, 0.80, 0.90), float3(0.36, 0.62, 0.78), smoothstep(0.15, 1.0, dd)), saturate(dd * 0.95)) : c + mix(float3(0.13, 0.26, 0.33), float3(0.80, 0.92, 0.98), smoothstep(0.15, 1.15, dd)) * dd;
    float f = 0.0, uu = b.y + max(dx + 10.0, 0.0) * max(dx + 10.0, 0.0) * 0.05 - p.y;
    if (dx < 4.0 && uu > -3.0 && uu < 90.0) {
        float h = (4.0 + 13.0 * vn(float2(p.x * 0.055, flow * 4.0)) + 9.0 * vn(float2(p.x * 0.19, flow * 7.0 + 3.0))) * (0.8 + 0.5 * max(dir, 0.0)) + push;
        float gr = vn(float2(p.x * 0.42, p.y * 0.30 + flow * 13.0)) * 0.6 + vn(float2(p.x * 0.95, p.y * 0.8 + flow * 17.0)) * 0.4;
        f = smoothstep(-3.0, 1.0, uu) * smoothstep(h, h * 0.15, uu) * (0.35 + 0.95 * gr) * smoothstep(4.0, -8.0, dx);
    }
    float on = smoothstep(-20.0, 40.0, d.k[2].x - b.y) * smoothstep(40.0, -20.0, d.k[2].y - b.y);
    f *= (0.35 + 0.65 * saturate(dir)) * on;
    float mist = gauss((p.y - b.y + 8.0) / 46.0) * smoothstep(b.z * 0.5 + 90.0, b.z * 0.5 - 60.0, abs(p.x - b.x - b.z * 0.5)) * fbm(float2(p.x * 0.013, p.y * 0.02 + flow * 0.7)) * 0.34 * (0.4 + 0.6 * max(dir, 0.0)) * on;
    c = mix(c, pick(u, float3(0.90, 0.97, 1.0), float3(0.98, 1.0, 1.0)), saturate(f * 0.92)) + pick(u, float3(0.50, 0.64, 0.72), float3(-0.10, -0.03, 0.0)) * mist;
    return fin(u, in, lift(u, min(c, float3(0.97 + 0.03 * u.day))));
}
FS(falls_card) { // k2.x: how wet, k2.y: flow
    float wet = d.k[2].x, flow = d.k[2].y;
    float2 p = in.p;
    if (d.k[1].w > 0.5) {
        float2 q = p + float2(sin(p.y * 0.13 + flow * 15.0) * 1.2, sin(p.x * 0.04 + flow * 11.0) * 1.7) * wet;
        float4 c = at_note(u, note_t, q);
        float s = sheet_of(p.x * 1.3, p.y * 0.012 - flow * 2.2);
        c.rgb = min(c.rgb + float3(0.62, 0.80, 0.90) * c.a * wet * (s * 0.20 + exp(-max(u.mail.y + u.mail.w - p.y, 0.0) * 0.16) * 0.45) * mix(1.0, 0.5, u.day), c.a);
        return inside(u, in, c);
    }
    float4 c = at_box(u, box_t, p);
    float t = p.y - u.box.y;
    c.rgb = min(c.rgb + step(plate(p, u.box, u.box_r), 0.0) * wet * float3(0.75, 0.88, 0.95) * (exp(-max(t, 0.0) * 1.1) * 0.30 + exp(-max(t, 0.0) * 0.16) * 0.09 * vn(float2(p.x * 0.07, flow * 5.0))), max(c.a, 0.0));
    return inside(u, in, c);
}
VS(spray_vs) { // a: place, the way it goes; b: size, how much
    float4 a = inst[iid * 2], b = inst[iid * 2 + 1];
    float2 q = float2(vid & 1, vid >> 1) * 2.0 - 1.0;
    float l = length(a.zw);
    float2 e = l > 0.01 ? a.zw / l : float2(0, 1);
    V o = {};
    o.p = q;
    o.v = b;
    o.pos = proj(u, float3(a.xy + e * q.y * (l * 0.5 + b.x) + float2(-e.y, e.x) * q.x * b.x, 0));
    return o;
}
FS(spray_fs) {
    float k = smoothstep(1.0, 0.2, length(in.p)) * in.v.y;
    return fin(u, in, float4(pick(u, float3(0.86, 0.95, 1.0), float3(0.50, 0.72, 0.85)) * k, k * mix(0.7, 1.0, u.day)));
}

// ── Seeds ────────────────────────────────────────────────────────────────────

VS(stem_vs) { // k0: the clock, its size, bend; k1: the foot
    float t = float(vid >> 1) / 20.0, s = (vid & 1) ? 1.0 : -1.0;
    float2 a = d.k[0].xy, b = d.k[1].xy, m = float2(mix(a.x, b.x, 0.55) + d.k[0].w, mix(a.y, b.y, 0.45));
    float2 P = mix(mix(a, m, t), mix(m, b, t), t), T = normalize(mix(m - a, b - m, t) + 0.001);
    V o = {};
    o.v = float4(s, t, 0, 0);
    o.pos = proj(u, float3(P + float2(-T.y, T.x) * s * (1.7 + 1.2 * t) * d.k[0].z, 0));
    return o;
}
FS(stem_fs) {
    float x = in.v.x, a = smoothstep(1.0, 0.6, abs(x));
    float3 c = mix(pick(u, float3(0.10, 0.13, 0.10), float3(0.34, 0.46, 0.30)), pick(u, float3(0.50, 0.58, 0.46), float3(0.66, 0.77, 0.56)), pow(max(0.5 - x * 0.5, 0.0), 2.0));
    return fin(u, in, float4(c * a, a));
}
// A seed: a shaft standing on its place and a tuft of hairs at its end. a: place, length; b: the way it points, how much and how open
VS(seed_vs) {
    float4 a = inst[iid * 2], b = inst[iid * 2 + 1];
    float lum = floor(b.w) / 64.0, open = fract(b.w) / 0.985;
    float3 D3 = normalize(b.xyz), S = normalize(cross(D3, float3(0.13, 0.2, 1.0)));
    float3 F = cross(D3, S);
    V o = {};
    float3 P;
    if (vid < 6) {
        float2 g = corner6(vid);
        float2 n = normalize(float2(-D3.y, D3.x) + 0.0001);
        P = a.xyz + D3 * a.w * g.y + float3(n * (g.x * 2.0 - 1.0) * 1.15, 0);
        o.v = float4(g.x * 2.0 - 1.0, g.y, 0, 0);
    } else { // twelve wedges
        uint k = vid - 6, w = k / 3, c = k % 3;
        float th = (float(w) + (c == 2 ? 1.0 : 0.0)) / 12.0 * 6.28318, r = c == 0 ? 0.0 : 1.0, R = a.w * 0.62;
        P = a.xyz + D3 * a.w * (1.0 + 0.32 * r * open) + (S * cos(th) + F * sin(th)) * R * r * (0.25 + 0.75 * open) * 1.03;
        o.v = float4(r, c == 0 ? (float(w) + 0.5) / 12.0 * 6.28318 : th, 1, 0);
    }
    o.f = float4(lum, 0, 0, 0);
    o.pos = proj(u, P);
    return o;
}
FS(seed_fs) {
    float4 v = in.v;
    float a;
    float3 c;
    if (v.z < 0.5) {
        float wide = mix(1.0, 0.34, smoothstep(0.10, 0.20, v.y));
        a = smoothstep(wide, wide * 0.35, abs(v.x)) * mix(0.95, 0.42, smoothstep(0.08, 0.24, v.y));
        c = mix(float3(0.42, 0.36, 0.28), pick(u, float3(0.86, 0.93, 0.97), float3(0.46, 0.50, 0.52)), smoothstep(0.06, 0.22, v.y));
    } else {
        float r = v.x, x = v.y / 6.28318 * 26.0, h = abs(fract(x) - 0.5) * 2.0, px = max(fwidth(x) * 2.0, 0.0001), wide = mix(0.9, 0.10, smoothstep(0.0, 0.30, r));
        a = (1.0 - smoothstep(wide, wide + px * 1.1, h)) * smoothstep(1.02, 0.74, r) * 0.62 / (1.0 + px * 0.55) + 0.075 * smoothstep(1.0, 0.4, r) + 0.5 * smoothstep(0.12, 0.0, r);
        c = pick(u, float3(0.88, 0.95, 1.0), float3(0.44, 0.50, 0.54));
    }
    a *= in.f.x;
    return fin(u, in, float4(c * a, a * mix(0.55, 1.0, u.day)));
}
VS(core_vs) { // k0: place, size
    V o = {};
    o.p = float2(vid & 1, vid >> 1) * 2.0 - 1.0;
    o.pos = proj(u, float3(d.k[0].xy + o.p * d.k[0].z * 1.2, 0));
    return o;
}
FS(core_fs) {
    float2 q = in.p, g = fract(q * 6.0) - 0.5;
    float a = smoothstep(1.0, 0.86, length(q));
    float3 c = mix(pick(u, float3(0.20, 0.21, 0.15), float3(0.48, 0.50, 0.34)), pick(u, float3(0.56, 0.56, 0.42), float3(0.78, 0.78, 0.60)), max(0.55 - q.y * 0.5 - q.x * 0.2, 0.0)) * (0.72 + 0.5 * smoothstep(0.34, 0.1, length(g)) * d.k[0].w);
    return fin(u, in, float4(c * a, a));
}
FS(plate_fs) { // the bubble without its words. k2.x: how much
    float4 n = at_note(u, note_t, in.p), w = at_note(u, word_t, in.p), f = at_note(u, note_t, float2(in.p.x, u.mail.y + 4.0));
    return inside(u, in, mix(n, f, smoothstep(0.0, 0.02, w.a) * step(plate(in.p, u.mail, u.mail_r), -3.0)) * d.k[2].x);
}
VS(word_vs) { // a piece of the words. a: its place in the message, size; b: where it is now, turn, scale
    float4 a = inst[iid * 2], b = inst[iid * 2 + 1];
    float2 q = float2(vid & 1, vid >> 1), l = (q - 0.5) * a.zw * b.w;
    float c = cos(b.z), s = sin(b.z);
    V o = {};
    o.p = a.xy + q * a.zw;
    o.pos = proj(u, float3(b.xy + float2(c * l.x - s * l.y, s * l.x + c * l.y), 2));
    return o;
}
FS(word_fs) { return inside(u, in, at_note(u, word_t, in.p)); }

// ── Leaves ───────────────────────────────────────────────────────────────────

// Four kinds of leaf, pressed once into a picture: red is light and shade, green the veins, alpha the shape.
constant float2 MAPLE[23] = { float2(0, 0.98), float2(0.11, 0.70), float2(0.25, 0.77), float2(0.20, 0.36), float2(0.42, 0.60), float2(0.48, 0.47), float2(0.80, 0.52), float2(0.70, 0.30), float2(0.84, 0.20), float2(0.46, -0.10), float2(0.50, -0.26), float2(0.05, -0.20),
    float2(-0.05, -0.20), float2(-0.50, -0.26), float2(-0.46, -0.10), float2(-0.84, 0.20), float2(-0.70, 0.30), float2(-0.80, 0.52), float2(-0.48, 0.47), float2(-0.42, 0.60), float2(-0.20, 0.36), float2(-0.25, 0.77), float2(-0.11, 0.70) };
static float seg(float2 p, float2 a, float2 b) { float2 g = b - a; return length(p - a - g * saturate(dot(p - a, g) / dot(g, g))); }
FS(leaf_press) {
    float2 uv = in.pos.xy / 256.0;
    int kind = int(uv.x);
    float2 p = (float2(fract(uv.x), uv.y) * 2.0 - 1.0) * float2(1.0, -1.0) * 1.085;
    float e = -9.0, vein = 9.0; // e: inside > 0
    if (kind == 0) {
        float w = 1.0, dd = 9.0;
        for (int i = 0, j = 22; i < 23; j = i++) {
            float2 a = MAPLE[i], b = MAPLE[j];
            dd = min(dd, seg(p, a, b));
            bool3 c = bool3(p.y >= a.y, p.y < b.y, (b.x - a.x) * (p.y - a.y) > (b.y - a.y) * (p.x - a.x));
            if (all(c) || !any(c)) w = -w;
        }
        e = -w * dd;
        const float2 t[5] = { float2(0, 0.9), float2(0.62, 0.45), float2(-0.62, 0.45), float2(0.42, -0.16), float2(-0.42, -0.16) };
        for (int i = 0; i < 5; i++) vein = min(vein, seg(p, float2(0, -0.18), t[i]));
    } else if (kind == 1) { // seven narrow fingers
        const float ang[7] = { -2.35, -1.65, -0.82, 0.0, 0.82, 1.65, 2.35 }, len[7] = { 0.55, 0.82, 0.95, 1.0, 0.95, 0.82, 0.55 };
        for (int i = 0; i < 7; i++) {
            float2 a = float2(sin(ang[i]), cos(ang[i])), q = p - float2(0, -0.08);
            float t = dot(q, a) / (len[i] * 0.94), x = abs(dot(q, float2(a.y, -a.x)));
            e = max(e, 0.15 * sin(3.1416 * pow(saturate(t), 0.8)) - x - (t < 0.0 || t > 1.0 ? 1.0 : 0.0));
            vein = min(vein, seg(p, float2(0, -0.08), a * len[i] * 0.85));
        }
    } else { // beech, oak
        float t = (p.y + 0.68) / 1.66, w = kind == 2 ? 0.47 * pow(sin(3.1416 * pow(saturate(t), 0.85)), 0.8) : 0.40 * pow(sin(3.1416 * pow(saturate(t), 1.2)), 0.6) * (1.0 + 0.30 * sin(t * 25.0 + 1.0));
        e = (w - abs(p.x)) * 0.8 - (t < 0.0 || t > 1.0 ? 1.0 : 0.0);
        vein = seg(p, float2(0, -0.68), float2(0, 0.9));
        for (int i = 0; i < 8; i++) { float y = -0.55 + float(i) * 0.16; vein = min(vein, seg(float2(abs(p.x), p.y), float2(0, y), float2(0.42 * sin(3.1416 * (0.18 + 0.09 * float(i))), y + 0.22))); }
    }
    float stalk = seg(p, float2(0, -0.16), float2(-0.04, -0.98)), a = max(smoothstep(-0.012, 0.012, e), smoothstep(0.034, 0.016, stalk)), body = smoothstep(-0.01, 0.02, e);
    float r = mix(0.43, 0.58 + (vn(p * 7.0 + float(kind) * 9.0) - 0.5) * 0.34 + 0.16 * (1.0 - 1.5 * length(p)), body), v = smoothstep(0.022, 0.006, vein) * body;
    r = mix(r, 0.30, smoothstep(0.045, 0.02, vein) * body * 0.45);
    return float4(mix(r, 0.75, v), max(v * 0.92, 0.45 * (1.0 - body) * a), 0, a);
}
// a: place and size; b: turn; c: colour and kind; e: curl, shadow
VS(leaf_vs) {
    float4 a = inst[iid * 4], b = inst[iid * 4 + 1], c = inst[iid * 4 + 2], e = inst[iid * 4 + 3];
    bool under = vid < 6;
    float2 g;
    if (under) g = corner6(vid);
    else { uint k = vid - 6, s = k / 6; g = (float2(s % 4, s / 4) + corner6(k % 6)) / 4.0; }
    float2 q = g * 2.0 - 1.0;
    float3 l = float3(q, e.x * (0.55 * q.x * q.x + 0.28 * q.y * q.y - 0.16 * q.y) - 0.20 * abs(q.x));
    float3 N = normalize(float3(-(e.x * 1.1 * q.x - 0.20 * sign(q.x)), -(e.x * (0.56 * q.y - 0.16)), 1.0));
    V o = {};
    o.n = N + 2.0 * cross(b.xyz, cross(b.xyz, N) + b.w * N);
    float3 P = (l + 2.0 * cross(b.xyz, cross(b.xyz, l) + b.w * l)) * a.w;
    if (under) { P *= 1.10; P.xy += float2(0.10, 0.17) * a.w; }
    o.p = float2((g.x + c.w) / 4.0, g.y);
    o.v = float4(c.rgb, under ? e.y : 0.0);
    o.f.x = under ? 1.0 : 0.0;
    o.pos = under && e.y <= 0.0 ? float4(0, 0, 0, 0) : proj(u, a.xyz + P);
    return o;
}
FS(leaf_fs) {
    if (in.f.x > 0.5) return fin(u, in, float4(0, 0, 0, leaf_t.sample(smp, in.p, level(3.3)).a * in.v.w * mix(1.0, 0.45, u.day)));
    float4 t = leaf_t.sample(smp, in.p);
    float a = smoothstep(0.35, 0.65, t.a);
    if (a < 0.01) return float4(0);
    float3 N = normalize(in.n), L = normalize(float3(-0.52, -0.66, 0.54));
    float f = N.z < 0.0 ? -1.0 : 1.0;
    N *= f;
    float l = max(dot(N, L), 0.0), thru = max(dot(-N, L), 0.0);
    float3 tint = in.v.rgb, c = tint * (mix(0.16, 0.62, u.day) + mix(1.05, 0.85, u.day) * l) + tint * tint * float3(1.6, 1.0, 0.6) * thru * 1.1;
    c *= 0.55 + 0.75 * t.r;
    c += float3(1.0, 0.72, 0.46) * pow(max(dot(reflect(-L, N), float3(0, 0, 1)), 0.0), 18.0) * 0.13;
    c = mix(c, c * 1.45 + 0.02, t.g * 0.55);
    if (f < 0.0) c = mix(c, float3(dot(c, float3(0.33))), 0.25) * 0.9;
    return fin(u, in, float4(min(c * mix(1.0, 1.25, u.day), 1.0) * a, a));
}
FS(leaf_note) { // the message turning in the wind
    float4 c = at_note(u, note_t, in.p);
    float l = dot(in.n, normalize(float3(-0.5, -0.7, 0.5))), l0 = 0.5 / length(float3(-0.5, -0.7, 0.5));
    c.rgb = min(c.rgb * (1.0 + 0.28 * (l - l0)) + float3(0.55, 0.26, 0.09) * c.a * 0.30 * (1.0 - abs(in.n.z)), c.a);
    return inside(u, in, c);
}

// ── Lantern ──────────────────────────────────────────────────────────────────

static float3 warm(float t) { return mix(float3(0.58, 0.17, 0.035), float3(1.0, 0.70, 0.33), t); }
static float fibre(float2 q) { return vn(q * float2(0.11, 0.5)) * 0.5 + vn(q * float2(0.62, 0.09) + 7.0) * 0.5; }
VS(lamp_vs) { // a: place, size, light; b: blur, turn, fold
    float4 a = inst[iid * 2], b = inst[iid * 2 + 1];
    float2 q = (float2(vid & 1, vid >> 1) * 2.0 - 1.0) * 3.4;
    float c = cos(b.y), s = sin(b.y);
    V o = {};
    o.p = q;
    o.f = float4(b.x, b.z, a.z, a.w);
    o.pos = proj(u, float3(a.xy + float2(c * q.x - s * q.y, s * q.x + c * q.y) * a.z, 0));
    return o;
}
FS(lamp_fs) {
    float2 q = in.p;
    float4 k = in.f;
    float y = (q.y + 1.18) / 2.2, w = 0.80 * (1.0 - 0.24 * smoothstep(0.25, 1.0, y)) * sqrt(saturate(1.0 - pow(saturate(1.0 - y * 2.6), 2.6))), px = 1.4 / k.z + k.x;
    float body = smoothstep(px, -px, abs(q.x) - w) * smoothstep(-px, px, y * 2.2) * smoothstep(px, -px, (y - 1.0) * 2.2);
    float t = exp(-(1.0 - y) * 1.75), v = clamp(q.x / max(w, 0.05), -1.0, 1.0), fold = 0.90 + 0.10 * cos(asin(v) * 7.0 + k.y);
    float3 c = warm(t * t * 0.9 + 0.1 * t) * (mix(0.20, 0.62, u.day) + mix(1.05, 0.62, u.day) * t) * fold * (0.80 + 0.20 * sqrt(1.0 - v * v));
    c = mix(c, c + float3(0.30, 0.34, 0.30) * (1.0 - t * 0.6), u.day);
    c += float3(1.0, 0.90, 0.66) * exp(-pow((y - 0.97) * 13.0, 2.0) - v * v * 2.5) * 0.95;
    float halo = exp(-length(q * float2(1.0, 0.85) - float2(0.0, 0.35)) * 1.55) * 0.20 * smoothstep(3.4, 1.8, length(q));
    float ha = halo * (1.0 - body * 0.6);
    return fin(u, in, float4((min(c, 1.0) * body + float3(1.0, mix(0.46, 0.62, u.day), mix(0.14, 0.26, u.day)) * ha) * k.w, body * min(k.w * 1.6, 1.0) + u.day * ha * k.w));
}
FS(lamp_box) { // k2: the flame: x, how much, how wide
    float2 p = in.p, l = p - u.box.xy;
    float4 c = at_box(u, box_t, p), fire = d.k[2];
    float e = plate(p, u.box, u.box_r), in_ = smoothstep(1.0, -1.0, e), dx = (p.x - fire.x) / fire.z, up = (u.box.w - l.y) / u.box.w;
    float g = fire.y * (exp(-dx * dx) * 0.80 + 0.16) * exp(-up * 1.05), f = 0.80 + 0.40 * fibre(l), ink = ink_of(u, c);
    float3 paper = warm(min(g * g * 1.1, 1.0)) * g * 0.72 * f;
    if (u.paper > 0.5) c.rgb = mix(c.rgb, c.rgb * mix(float3(1.0), float3(1.0, 0.78, 0.48), saturate(g * 1.1 * f)), in_ * (1.0 - ink));
    else c.rgb += paper * in_ * (1.0 - ink) * u.veil;
    c.rgb += float3(1.0, 0.52, 0.18) * smoothstep(1.3, 0.2, abs(e + 0.6)) * (0.10 + 0.55 * g) * u.veil * c.a * step(0.001, fire.y);
    c.rgb = min(c.rgb, max(c.a, 0.0));
    return inside(u, in, c);
}
FS(lamp_halo) {
    float e = max(plate(in.p - u.drop.xy, u.box, u.box_r), 0.0), dx = (in.p.x - u.drop.x - d.k[2].x) / (d.k[2].z * 1.5);
    float a = d.k[2].y * (exp(-e / 16.0) * 0.16 + exp(-e / 70.0) * 0.11) * (0.30 + 0.70 * exp(-dx * dx));
    return fin(u, in, float4(float3(1.0, mix(0.44, 0.60, u.day), mix(0.13, 0.22, u.day)) * a, u.day * a));
}
FS(lamp_note) { // k0: place, turn, how much of the bubble is there; k2: flame, how far the paper has filled out, flicker
    float2 l = in.p - d.k[0].xy, H = u.mail.zw * 0.5;
    float c0 = cos(d.k[0].z), s0 = sin(d.k[0].z);
    l = float2(c0 * l.x + s0 * l.y, -s0 * l.x + c0 * l.y);
    if (abs(l.x) > H.x + 190.0 || abs(l.y) > H.y + 200.0) return float4(0);
    float g = d.k[2].y, top = -H.y - 7.0 * g, foot = H.y + 38.0 * g, y = saturate((l.y - top) / (foot - top)), w = 1.0 + g * (0.030 * sin(y * 2.6 + 0.3) - 0.115 * y * y);
    float2 q = float2(l.x / w, l.y - (top + foot) * 0.5), E = float2(H.x, (foot - top) * 0.5);
    float r = min(mix(u.mail_r, mix(20.0, 6.0, smoothstep(0.55, 1.0, y)), g), min(E.x, E.y));
    float2 e = abs(q) - E + r;
    float dd = length(max(e, 0.0)) + min(max(e.x, e.y), 0.0) - r, in_ = smoothstep(0.7, -0.7, dd);
    float2 at = float2(l.x / mix(1.0, w, 0.5), l.y) + u.mail.xy + H;
    float4 word = at_note(u, word_t, at), plain = at_note(u, note_t, l + u.mail.xy + H);
    float v = q.x / E.x, t = exp(-(1.0 - y) * mix(1.4, 2.1, g)), fire = d.k[2].x * d.k[2].z;
    float3 col = u.fill.rgb;
    float k = fire * (0.20 + 0.86 * t) * (0.72 + 0.28 * exp(-v * v * 2.0));
    float3 lit = warm(t * t * 0.95) * 1.02;
    lit = mix(lit, lit * 0.55 + float3(0.45, 0.40, 0.30), u.paper);
    col = mix(col, lit, saturate(k)) * (1.0 + 0.28 * (fibre(l * 0.8) - 0.5) * g);
    col *= 1.0 - 0.10 * g * (0.5 + 0.5 * cos(asin(clamp(v, -1.0, 1.0)) * 13.0));
    col += float3(1.0, 0.88, 0.60) * fire * g * exp(-pow((l.y - foot + 3.0) / 5.0, 2.0)) * (0.35 + 0.65 * exp(-v * v * 9.0)) * 0.9;
    col += float3(1.0, 0.62, 0.26) * fire * g * exp(-pow((l.y - foot + 2.0) / 20.0, 2.0) - v * v * 16.0) * 0.55;
    col = min(col, 1.0) * (1.0 - word.a) + word.rgb;
    float D2 = max(dd, 0.0);
    float ha = fire * (exp(-D2 / 15.0) * 0.20 + exp(-D2 / 62.0) * 0.15) * (0.55 + 0.45 * y) * (1.0 - in_) * smoothstep(190.0, 110.0, D2);
    float4 o = float4(col * in_ + float3(1.0, 0.44, 0.13) * ha, in_ + u.day * ha);
    return inside(u, in, mix(plain, o, saturate(max(fire, g) * 3.0)));
}
