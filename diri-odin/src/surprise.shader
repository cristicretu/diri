// What a send can turn into now and then (surprise.odin moves everything). One source for the three
// windows: Metal (surprise_bridge.m), and GLES 3 and Direct3D 11 (plat/plat_surprise.h), in the words
// they share. HLSL is defined when fxc reads it. GLSL is built a program at a time: MAIN names it, and
// VERTEX is its first half.
//
// Each one is a few programs over the chat's sheet. A program that paints a ground does it on the
// sheet's own colour and hands the result to lift(), which keeps only what differs: so the real sheet,
// glass or skin, shows wherever nothing happens. `day` is 1 over a light sheet.
//
// Coordinates are window points, y down, z towards the viewer.

// G_ and G: the uniforms, which Metal hands from function to function; VOL_ and VOL: the noise, too.
// F2, F3, F4: one number in every place. TEX: nothing outside the picture.
#if defined(__METAL_VERSION__)
#include <metal_stdlib>
using namespace metal;
#define STATIC static
#define F2(x) float2(x)
#define F3(x) float3(x)
#define F4(x) float4(x)
#define V0 {}
#define G_ constant float4 *u_c, constant float4 *d_k,
#define G u_c, d_k,
#define VOL_ texture3d<float> vol,
#define VOL vol,
#define MUL(m, v) ((m) * (v))
#define INST(n) inst[n]
constexpr sampler smp(filter::linear, mip_filter::linear, address::clamp_to_zero);
constexpr sampler rep(filter::linear, address::repeat);
#define TEX(t, q) t.sample(smp, q)
#define TEXL(t, q, l) t.sample(smp, q, level(l))
#define TEX3(q) vol.sample(rep, q, level(0.0))
#define SIZE(t) float2(t.get_width(), t.get_height())
struct V {
    float4 pos [[position]];
    float2 p;
    float4 v;
    float3 n;
    float4 f [[flat]];
};
#define VS(name) vertex V name(uint vid [[vertex_id]], uint iid [[instance_id]], constant float4 *u_c [[buffer(0)]], constant float4 *d_k [[buffer(1)]], const device float4 *inst [[buffer(2)]])
#define FS(name) fragment float4 name(V io [[stage_in]], constant float4 *u_c [[buffer(0)]], constant float4 *d_k [[buffer(1)]], \
    texture2d<float> box_t [[texture(0)]], texture2d<float> note_t [[texture(1)]], texture2d<float> word_t [[texture(2)]], \
    texture2d<float> low_t [[texture(3)]], texture3d<float> vol [[texture(4)]], texture2d<float> leaf_t [[texture(5)]])

#elif defined(HLSL)
#define STATIC static
#define F2(x) ((float2)(x))
#define F3(x) ((float3)(x))
#define F4(x) ((float4)(x))
#define V0 (V)0
#define G_
#define G
#define VOL_
#define VOL
#define mix lerp
#define fract frac
#define MUL(m, v) mul(v, m)
cbuffer U : register(b0) { float4 u_c[55]; };
cbuffer D : register(b1) { float4 d_k[8]; float4 d_x; };
Buffer<float4> inst : register(t6);
Texture2D box_t : register(t0);
Texture2D note_t : register(t1);
Texture2D word_t : register(t2);
Texture2D low_t : register(t3);
Texture3D vol : register(t4);
Texture2D leaf_t : register(t5);
SamplerState smp : register(s2);
SamplerState rep : register(s3);
#define INST(n) inst.Load(int(d_x.x) + int(n))
#define TEX(t, q) t.Sample(smp, q)
#define TEXL(t, q, l) t.SampleLevel(smp, q, l)
#define TEX3(q) vol.SampleLevel(rep, q, 0.0)
static float2 low_size() { float w, h; low_t.GetDimensions(w, h); return float2(w, h); }
#define SIZE(t) low_size()
struct V {
    float4 pos : SV_Position;
    float2 p : TEXCOORD0;
    float4 v : TEXCOORD1;
    float3 n : TEXCOORD2;
    nointerpolation float4 f : TEXCOORD3;
};
#define VS(name) V name(uint vid : SV_VertexID, uint iid : SV_InstanceID)
#define FS(name) float4 name(V io) : SV_Target

#else
precision highp float;
precision highp int;
precision highp sampler2D;
precision highp sampler3D;
#define float2 vec2
#define float3 vec3
#define float4 vec4
#define float3x3 mat3
#define STATIC
#define F2(x) vec2(x)
#define F3(x) vec3(x)
#define F4(x) vec4(x)
#define V0 V(vec4(0.0), vec2(0.0), vec4(0.0), vec3(0.0), vec4(0.0))
#define G_
#define G
#define VOL_
#define VOL
#define saturate(x) clamp(x, 0.0, 1.0)
#define atan2 atan
#define MUL(m, v) ((m) * (v))
uniform vec4 u_c[55];
uniform vec4 d_k[8];
uniform vec4 d_x;
uniform sampler2D inst;
uniform sampler2D box_t;
uniform sampler2D note_t;
uniform sampler2D word_t;
uniform sampler2D low_t;
uniform sampler3D vol;
uniform sampler2D leaf_t;
vec4 inst_at(int n) { return texelFetch(inst, ivec2(n & 1023, n >> 10), 0); } // ES 3.0 reads no buffers
#define INST(n) inst_at(int(d_x.x) + int(n))
// Its pictures stand on their heads, and it has no clear border.
float held(vec2 q) { vec2 a = step(vec2(0.0), q) * step(q, vec2(1.0)); return a.x * a.y; }
vec4 tex_(sampler2D t, vec2 q) { return texture(t, vec2(q.x, 1.0 - q.y)) * held(q); }
vec4 texl_(sampler2D t, vec2 q, float l) { return textureLod(t, vec2(q.x, 1.0 - q.y), l) * held(q); }
#define TEX(t, q) tex_(t, q)
#define TEXL(t, q, l) texl_(t, q, l)
#define TEX3(q) textureLod(vol, q, 0.0)
#define SIZE(t) vec2(textureSize(t, 0))
// Edges may come the wrong way round here, which GLSL's own leaves open.
float ease_(float t) { return t * t * (3.0 - 2.0 * t); }
#define smoothstep(a, b, x) ease_(clamp(((x) - (a)) / ((b) - (a)), 0.0, 1.0))
struct V { vec4 pos; vec2 p; vec4 v; vec3 n; vec4 f; };
#ifdef VERTEX
#define VARY out
#define fwidth(x) (x)
#else
#define VARY in
out vec4 o_color;
#endif
VARY vec2 v_p;
VARY vec4 v_v;
VARY vec3 v_n;
flat VARY vec4 v_f;
#define VS(name) V name(uint vid, uint iid)
#define FS(name) vec4 name(V io)
#endif

// Sur_Common in surprise.odin, four numbers at a time. d_k: Sur_Draw.k.
#define u_box_rect u_c[0]   // where the composer's picture lies
#define u_box u_c[1]        // the composer's box in it
#define u_mail u_c[2]       // the message's bubble, where it lands
#define u_mail_rect u_c[3]  // its picture
#define u_sheet u_c[4]
#define u_ground u_c[5]     // the sheet's colour, solid
#define u_fill u_c[6]       // the composer box's
#define u_res u_c[7].xy
#define u_eye u_c[7].zw     // the middle of the box
#define u_dpr u_c[8].x
#define u_time u_c[8].y
#define u_day u_c[8].z      // 0 dark, 1 light
#define u_veil u_c[8].w     // how much of it all is there
#define u_sheet_r u_c[9].x
#define u_box_r u_c[9].y
#define u_mail_r u_c[9].z
#define u_top u_c[9].w      // the header's lower edge
#define u_hit(i) u_c[10 + (i)] // where something touched: x, y, age, strength
#define u_wl(i) u_c[20 + (i) / 4][(i) % 4] // heights across the sheet (Flood) or the box (Snow)
#define u_paper u_c[53].x   // 0 light words on dark boxes, 1 dark words on light ones, whatever the sheet is
#define u_bare u_c[53].y    // the row under the box is only words, not buttons of its own
#define u_drop u_c[54]      // the composer on its way down from the home: how far off it still is, how much wider and higher

#define CAM 1100.0

STATIC float3 h3(int n, int k) { // in whole numbers: every card has its own idea of the sine of a large one
    uint a = uint(n) * 1664525u + 1013904223u, b = uint(k) * 1664525u + 1013904223u, c = uint(n + k) * 1664525u + 1013904223u;
    a += b * c; b += c * a; c += a * b;
    a ^= a >> 16u; b ^= b >> 16u; c ^= c >> 16u;
    a += b * c; b += c * a; c += a * b;
    return float3(float(a >> 8u), float(b >> 8u), float(c >> 8u)) / 16777216.0;
}
STATIC float h2(float2 p) { float3 q = fract(F3(p.xyx) * 0.1031); q += dot(q, q.yzx + 33.33); return fract((q.x + q.y) * q.z); }
STATIC float vn(float2 p) {
    float2 i = floor(p), f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    return mix(mix(h2(i), h2(i + float2(1, 0)), f.x), mix(h2(i + float2(0, 1)), h2(i + 1.0), f.x), f.y);
}
STATIC float fbm(float2 p) {
    float a = 0.5, s = 0.0;
    for (int i = 0; i < 4; i++) { s += a * vn(p); p = float2(1.6 * p.x - 1.2 * p.y, 1.2 * p.x + 1.6 * p.y) + 3.1; a *= 0.5; }
    return s;
}
STATIC float gauss(float x) { return exp(-x * x); }
STATIC float plate(float2 p, float4 b, float r) { // how far from a rounded box's edge
    float2 d = abs(p - b.xy - b.zw * 0.5) - b.zw * 0.5 + r;
    return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - r;
}
// A room with a softbox overhead and a tall strip each side: what wet and shiny things mirror.
STATIC float3 studio(float3 r) {
    float up = -r.y;
    float2 q = r.xz / max(up, 0.05);
    float key = step(0.0, up) * smoothstep(1.02, 0.92, abs(q.x)) * smoothstep(0.62, 0.54, abs(q.y - 0.75));
    float side = smoothstep(0.07, 0.0, abs(abs(r.x) - 0.80) - 0.05) * smoothstep(0.75, 0.2, abs(r.y));
    float low = smoothstep(0.0, -0.9, up) * 0.16, sky = smoothstep(-0.1, 1.0, up) * 0.13;
    return float3(1.0, 0.985, 0.96) * key * 1.2 + float3(0.72, 0.84, 1.0) * side * 0.8 + float3(0.5, 0.56, 0.66) * low + float3(0.55, 0.62, 0.75) * sky + 0.012;
}
STATIC float2 corner6(uint k) { return float2((k == 1u || k == 2u || k == 4u) ? 1.0 : 0.0, (k == 2u || k == 4u || k == 5u) ? 1.0 : 0.0); }

STATIC float4 proj(G_ float3 p) {
    float w = (CAM - p.z) / CAM;
    float2 n = u_eye * w + p.xy - u_eye;
    return float4((n / u_res * 2.0 - w) * float2(1, -1), 0.5 * w, w);
}
#define at_box(p) TEX(box_t, ((p) - u_box_rect.xy) / u_box_rect.zw)
#define at_note(p) TEX(note_t, ((p) - u_mail_rect.xy) / u_mail_rect.zw)
#define at_word(p) TEX(word_t, ((p) - u_mail_rect.xy) / u_mail_rect.zw)
// How much of a picture's spot is ink on the box, rather than the box itself.
STATIC float ink_of(G_ float4 c) { return smoothstep(0.10, 0.55, distance(c.rgb, u_fill.rgb * c.a)) * smoothstep(0.5, 1.0, c.a); }

// Inside the sheet, and only as much as `veil` says.
STATIC float4 inside(G_ V io, float4 o) { return o * smoothstep(0.5, -0.5, plate(io.pos.xy / u_dpr, u_sheet, u_sheet_r)); }
STATIC float4 fin(G_ V io, float4 o) { return inside(G io, o) * u_veil; }
// A colour painted on the sheet's own: the thinnest layer that gives it back over that sheet.
STATIC float4 lift(G_ float3 c) {
    float3 g = u_ground.rgb;
    c = saturate(c);
    float3 up = (c - g) / max(1.0 - g, 0.004), dn = (g - c) / max(g, 0.004);
    float3 m = max(up, dn);
    float a = saturate(max(m.x, max(m.y, m.z)));
    return float4(max(c - g * (1.0 - a), 0.0), a);
}
STATIC float3 pick(G_ float3 night, float3 day) { return mix(night, day, u_day); }

// ── Shared programs ──────────────────────────────────────────────────────────

VS(screen_vs) {
    float2 q = float2(vid & 1u, vid >> 1);
    V o = V0;
    o.p = q * u_res;
    o.pos = float4(q.x * 2.0 - 1.0, 1.0 - q.y * 2.0, 0.0, 1.0);
    return o;
}

// A picture as a card in space. k0: offset, scale; k1: turn; k1.w: 0 the composer, 1 the message.
STATIC float3x3 turned(float3 r) {
    float a = cos(r.x), b = cos(r.y), c = cos(r.z), d = sin(r.x), e = sin(r.y), f = sin(r.z);
    return float3x3(float3(c * b, f * b, -e), float3(c * e * d - f * a, f * e * d + c * a, b * d), float3(c * e * a + f * d, f * e * a - c * d, b * a));
}
VS(card_vs) {
    bool note = d_k[1].w > 0.5;
    float4 B = note ? u_mail : u_box, r = note ? u_mail_rect : u_box_rect;
    float3x3 R = turned(d_k[1].xyz);
    V o = V0;
    o.p = r.xy + float2(vid & 1u, vid >> 1) * r.zw;
    float2 c = B.xy + B.zw * 0.5;
    float4 fall = note ? F4(0.0) : u_drop;
    float3 w = float3(c + fall.xy, 0) + d_k[0].xyz + MUL(R, float3((o.p - c) * d_k[0].w * (1.0 + fall.zw), 0));
    o.v = float4(w, 0);
    o.n = MUL(R, float3(0, 0, 1));
    o.pos = proj(G w);
    return o;
}
#define paint(p) (d_k[1].w > 0.5 ? at_note(p) : at_box(p))
FS(card_fs) { // k2: how much, from where down, how white what stands under the box is (its dark ink is lost on leaves)
    float4 c = paint(io.p);
    c.rgb = mix(c.rgb, F3(c.a), d_k[2].z * u_day * u_bare * step(u_box.y + u_box.w + 1.0, io.p.y) * smoothstep(0.15, 0.45, c.a));
    return inside(G io, c * d_k[2].x * step(d_k[2].y, io.p.y));
}

// Soft round spots. a: place, radius; b: colour. k0.x: 0 light, 1 mist
VS(spots_vs) {
    float4 a = INST(iid * 2u), b = INST(iid * 2u + 1u);
    V o = V0;
    o.p = float2(vid & 1u, vid >> 1) * 2.0 - 1.0;
    o.v = b;
    o.pos = proj(G float3(a.xy + o.p * a.w, a.z));
    return o;
}
FS(spots_fs) {
    float r = length(io.p), k = exp(-r * r * 4.0) * smoothstep(1.0, 0.8, r);
    float a = io.v.a * k;
    return fin(G io, float4(io.v.rgb * a, a * mix(d_k[0].x, 1.0, u_day)));
}

FS(low_fs) { // laid over: it was drawn small, and with grain, which goes here
    float2 at = io.pos.xy / (u_res * u_dpr), e = 0.8 / SIZE(low_t);
    return (TEX(low_t, at + e) + TEX(low_t, at - e) + TEX(low_t, at + float2(e.x, -e.y)) + TEX(low_t, at + float2(-e.x, e.y))) * 0.25;
}

// ── Flood ────────────────────────────────────────────────────────────────────
// The sheet is a tank. wl: the water's height across it.

STATIC float surf(G_ float x) {
    float i = clamp((x - u_sheet.x) / u_sheet.z, 0.0, 1.0) * 128.0;
    int k = int(min(i, 127.0));
    return mix(u_wl(k), u_wl(k + 1), i - float(k));
}
STATIC float3 water(G_ float2 p, float s) {
    float t = u_time, dd = max(p.y - s, 0.0), mid = 0.35 + 0.65 * gauss((p.x - u_eye.x) / (u_sheet.z * 0.46));
    float3 c = mix(pick(G float3(0.006, 0.050, 0.075), float3(0.36, 0.70, 0.78)), pick(G float3(0.035, 0.30, 0.38), float3(0.62, 0.88, 0.91)) * mix(0.30 + 0.85 * mid, 1.0, u_day), exp(-dd / 150.0));
    float2 v = p - float2(u_eye.x, s - 330.0);
    float a = atan2(v.x, v.y);
    float ray = pow(vn(float2(a * 17.0 + t * 0.12, t * 0.2)) * 0.55 + vn(float2(a * 41.0 - t * 0.16, 3.0)) * 0.45, 2.6);
    c += pick(G float3(0.16, 0.55, 0.60), float3(0.40, 0.30, 0.26)) * ray * exp(-dd / 260.0) * 0.75 * exp(-a * a * 1.5);
    float2 q = float2(p.x * 0.030, dd * 0.06);
    q += float2(vn(q * 1.7 + t * 0.4), vn(q * 1.7 - t * 0.35)) * 1.3;
    float cau = pow(1.0 - abs(vn(q * 1.6 + t * 0.2) * 2.0 - 1.0), 6.0);
    return c + pick(G float3(0.30, 0.80, 0.82), float3(0.55, 0.42, 0.36)) * cau * exp(-dd / 30.0) * 0.28 * mid;
}
FS(flood_tank) {
    float2 p = io.p;
    float s = surf(G p.x), rim = s - 13.0 - 4.0 * sin(p.x * 0.013 + u_time * 0.9);
    if (p.y < rim - 6.0) return F4(0.0);
    float3 c = u_ground.rgb;
    float mid = 0.35 + 0.65 * gauss((p.x - u_eye.x) / (u_sheet.z * 0.42)), a = 1.0;
    if (p.y >= s) c = water(G p, s);
    else { // the top of the water, seen over the near edge
        float k = saturate((p.y - rim) / max(s - rim, 1.0)), n = fbm(float2(p.x * 0.012 + u_time * 0.3, k * 3.0 - u_time * 0.6));
        c = mix(pick(G float3(0.03, 0.10, 0.13), float3(0.60, 0.85, 0.89)), pick(G float3(0.20, 0.46, 0.52), float3(0.88, 0.97, 0.98)), n * n * 1.6) * mix(0.25 + mid, 1.0, u_day);
        c += float3(0.75, 0.95, 1.0) * smoothstep(0.62, 0.80, n) * 0.5 * mid;
        a = smoothstep(rim - 1.0, rim + 1.0, p.y);
    }
    float e = p.y - s, m = 0.25 + mid * 0.9;
    c += float3(0.70, 0.95, 1.0) * (exp(-pow(e + 0.6, 2.0) * 1.1) * 0.62 + exp(-max(e, 0.0) * 0.28) * step(0.0, e) * 0.16) * m;
    c += (h2(p * 3.0) - 0.5) / 255.0;
    a *= mix(1.0, 0.94, smoothstep(0.0, 90.0, e));
    return inside(G io, float4(saturate(c) * a, a));
}
FS(flood_card) { // the composer or the message, half under water
    float3 w = io.v.xyz;
    float2 p = io.p, s = u_eye + (w.xy - u_eye) * CAM / (CAM - w.z);
    float e = s.y - surf(G s.x), un = smoothstep(-0.7, 0.7, e);
    float2 q = p;
    q.x += un * (sin(p.y * 0.25 + u_time * 2.3) * 1.0 + sin(p.y * 0.12 - u_time * 1.5 + p.x * 0.02) * 0.9) * min(e * 0.07, 1.0);
    float4 c = paint(q);
    float deep = smoothstep(40.0, 190.0, e);
    c.rgb = mix(c.rgb, c.rgb * float3(0.70, 0.95, 1.0) + float3(0.008, 0.050, 0.062) * c.a, un * 0.8);
    c.rgb = mix(c.rgb, pick(G float3(0.02, 0.17, 0.22), float3(0.45, 0.76, 0.82)) * c.a, deep * 0.75);
    float g = exp(-pow(e + 1.1, 2.0) * 1.2) * 0.42 * step(0.02, c.a);
    c.rgb = c.rgb * (1.0 - exp(-e * e * 0.6) * 0.3 * step(0.02, c.a)) + float3(0.70, 0.93, 1.0) * g * c.a;
    return inside(G io, c);
}
FS(flood_bub) { // over spots_vs
    float2 q = io.p;
    float r = length(q);
    if (r > 1.0) return F4(0.0);
    float e = smoothstep(0.55, 0.95, r) * smoothstep(1.0, 0.92, r), h = exp(-dot(q + float2(0.36, 0.42), q + float2(0.36, 0.42)) * 16.0);
    return fin(G io, float4(io.v.rgb * (e * 0.62 + h * 1.1 + 0.05) * io.v.a, (e * 0.35 + h * 0.5) * io.v.a));
}
FS(flood_jet) { // k0: x at its foot, x at its top, how high, half its width; k1.x: how torn
    float2 p = io.p;
    float4 jet = d_k[0];
    float torn = d_k[1].x, t = u_time, s = surf(G p.x), up = s - p.y, k = saturate(up / max(s - jet.z, 1.0));
    if (up < -3.0 || p.y < jet.z - 40.0) return F4(0.0);
    float x = p.x - mix(jet.x, jet.y, smoothstep(0.0, 1.0, k)), n = fbm(float2(p.x * 0.050, (p.y + t * 760.0) * 0.0085)), m = fbm(float2(p.x * 0.15 + 4.0, (p.y + t * 1150.0) * 0.016));
    float w = jet.w * (1.0 + 2.2 * exp(-max(up, 0.0) / 15.0) + 0.35 * smoothstep(0.6, 1.0, k)), e = w * (0.62 + 0.80 * n) - abs(x), z = sqrt(max(1.0 - pow(x / max(w * 1.1, 1.0), 2.0), 0.0));
    float a = smoothstep(-1.0, 5.0, e) * smoothstep(jet.z - 4.0 - 34.0 * m, jet.z + 10.0, p.y) * smoothstep(-3.0, 1.0, up) * smoothstep(torn - 0.10, torn + 0.10, n * 0.65 + m * 0.35 + 0.10);
    float3 c = mix(pick(G float3(0.012, 0.11, 0.15), float3(0.46, 0.76, 0.83)), pick(G float3(0.10, 0.50, 0.57), float3(0.74, 0.93, 0.95)), smoothstep(0.2, 0.8, n) * (0.35 + 0.65 * z));
    c += float3(0.70, 0.95, 1.0) * smoothstep(0.50, 0.78, m) * (0.45 + 0.4 * k) + float3(0.6, 0.9, 0.95) * exp(-e * e * 0.05) * 0.35;
    return fin(G io, float4(min(c, 1.0) * a, a * 0.94));
}

// ── Zero ─────────────────────────────────────────────────────────────────────
// No gravity: the box hangs in a drop of water, and the words pull a drop of their own out of it.
// k0: the message's drop: place, size of its words, wobble; k1: 0 round 1 the bubble's shape, skin, neck, calm;
// k2: the box's drop: offset, turn, size; k3: how far the message's skin has drawn back; on the home

STATIC float zsqueeze(G_ float open) { return mix(clamp(94.0 / (u_mail.z * 0.5 + 26.0), 0.3, 1.0), 1.0, open); }
STATIC float zdrop(G_ float2 q) {
    float t = u_time, budk = d_k[1].x, w = d_k[0].w;
    float2 l = (q - d_k[0].xy) / d_k[0].z, H = u_mail.zw * 0.5 + float2(26.0, 22.0) * d_k[1].y;
    H = mix(float2(min(H.x, 96.0 + H.y * 0.3), max(H.y, 58.0)), H, budk);
    float r = min(H.x, H.y) * 0.98, a = atan2(l.y, l.x);
    float2 e = abs(l) - H + r;
    return length(max(e, 0.0)) + min(max(e.x, e.y), 0.0) - r + (sin(a * 2.0 + t * 7.0) * 4.0 + sin(a * 3.0 - t * 9.0 + 1.0) * 2.6 + sin(l.x * 0.05 + t * 6.0) * 2.0) * w;
}
STATIC float3 wetlight(G_ float3 N, float3 r, float3 e, float z, float sl, float fr, float a, float dd, float2 p) {
    float ca = pow(1.0 - abs(vn(p * 0.022 + N.xy * 2.0 + u_time * 0.25) * 2.0 - 1.0), 5.0);
    float3 night = float3(0.010, 0.030, 0.042) * (0.6 + z) + float3(0.05, 0.26, 0.34) * pow(max(N.y, 0.0), 1.6) * sl * 0.95 + float3(0.02, 0.09, 0.13) * pow(1.0 - N.z, 1.5) + float3(0.10, 0.34, 0.40) * ca * 0.20 * smoothstep(-0.3, 0.7, N.y);
    float3 day = float3(0.80, 0.93, 0.96) - float3(0.42, 0.24, 0.18) * pow(1.0 - N.z, 1.3) + float3(0.16, 0.10, 0.08) * ca * smoothstep(-0.3, 0.7, N.y);
    night += max(u_ground.rgb - 0.12, 0.0) * 0.62 * (0.55 + 0.45 * z); // a coloured sheet shows through
    float3 depth = pick(G night, day * 0.96);
    return depth * (1.0 - a * mix(0.82, 1.0, u_day)) + e * (fr * 1.25 + 0.05) * mix(1.0, 0.5, u_day) + F3(1.0) * pow(max(dot(r, normalize(float3(-0.45, -0.75, 0.55))), 0.0), 240.0) * 1.6
        + float3(0.55, 0.80, 0.9) * pow(max(dot(r, normalize(float3(0.6, 0.65, 0.35))), 0.0), 40.0) * 0.32 + float3(0.45, 0.75, 0.85) * smoothstep(0.0, -2.6, dd) * smoothstep(-6.0, -2.6, dd) * 0.22;
}
STATIC float2 zlocal(G_ float2 q) {
    q -= u_eye + d_k[2].xy;
    float c = cos(d_k[2].z), s = sin(d_k[2].z);
    return float2(c * q.x + s * q.y, -s * q.x + c * q.y);
}
STATIC float zbody(G_ float2 q) {
    float2 l = zlocal(G q);
    float t = u_time, a = atan2(l.y * 3.0, l.x), calm = d_k[1].w, big = d_k[2].w, drop_h = min(62.0, max(u_sheet.y + u_sheet.w - u_eye.y - 26.0, 30.0)), tall = max(u_box.w - 54.0, 0.0) * 0.5;
    drop_h += tall; // a draft of many lines
    float2 H = u_box.zw * 0.5 + (float2(min(54.0, max(u_box.x - u_sheet.x - 7.0, 8.0)), drop_h - u_box.w * 0.5 + 8.0) + float2(sin(t * 0.9), cos(t * 1.1)) * 4.0) * big;
    float r = max(min(H.x, H.y) * 0.98 - tall * 1.6, 40.0 * step(1.0, tall));
    float2 e = abs(l - float2(0.0, 8.0 * big)) - H + r;
    float dd = length(max(e, 0.0)) + min(max(e.x, e.y), 0.0) - r;
    return dd + (sin(l.x * 0.016 + t * 1.3) * 4.0 * calm + sin(l.x * 0.031 - t * 1.7 + 1.0) * 2.6 * calm + sin(a * 3.0 + t) * 2.0) * big;
}
STATIC float zfield(G_ float2 q) {
    float b0 = zbody(G q), neck = d_k[1].z;
    if (neck <= 0.0) return b0;
    float b = zdrop(G q), k = 130.0 * neck, h = max(k - abs(b0 - b), 0.0) / k;
    return min(b0, b) - h * h * k * 0.25;
}
STATIC float2 zwaves(G_ float2 q) {
    float2 g = F2(0.0);
    for (int i = 0; i < 10; i++) {
        if (u_hit(i).w <= 0.0) continue;
        float2 e = q - u_hit(i).xy;
        float r = length(e) + 0.01, a = u_hit(i).z, f = r - a * 250.0;
        g += e / r * cos(f * 0.105) * exp(-f * f / 1500.0) * u_hit(i).w * exp(-a * 2.1);
    }
    return g / (1.0 + length(g) * 0.9);
}
FS(zero_blob) {
    float2 p = io.p - u_drop.xy;
    float neck = d_k[1].z, dd = zfield(G p);
    if (dd > 2.0) return F4(0.0);
    float own = neck > 0.0 ? smoothstep(-14.0, 14.0, zbody(G p) - zdrop(G p)) : 0.0, R = mix(clamp(u_box.x - u_sheet.x + 7.0, 20.0, 50.0), 46.0, own);
    float2 E = float2(1.2, 0.0), g = float2(zfield(G p + E.xy) - zfield(G p - E.xy), zfield(G p + E.yx) - zfield(G p - E.yx)) / 2.4;
    float t = saturate(-dd / R), z = sqrt(1.0 - (1.0 - t) * (1.0 - t)), sl = 1.0 - t;
    sl *= smoothstep(0.0, 0.12, sl);
    float3 N = normalize(float3(g * sl, max(z, 0.02)));
    float2 wv = zwaves(G p);
    N = normalize(N + float3(wv * 0.42 * min(-dd / 20.0, 1.0), 0));
    float in_ = smoothstep(0.8, -0.8, dd);
    // Light from inside bends on its way out: what is seen lies further in, and a little apart for each colour
    float2 off = (g * pow(sl, 2.4) * -R * mix(0.85, 0.35, u_day) + wv * 7.0) * u_veil, D2 = N.xy * N.xy * sign(N.xy) * 1.2 * u_veil, q0 = zlocal(G p) + u_eye;
    off *= mix(1.0, 0.2, smoothstep(54.0, 90.0, u_box.w)); // pictures along the top of a tall box aren't stretched, or seen twice
    float2 q = q0 + off;
    float4 n0 = at_box(q), n1 = at_box(q + D2), n2 = at_box(q - D2);
    float3 col = float3(n1.r, n0.g, n2.b);
    float row = 1.0 - smoothstep(1.0, 4.0, q.y - u_box.y - u_box.w) * d_k[2].w; // so far down it bends too much to be read
    col *= row;
    float a = n0.a * row;
    if (d_k[3].y > 0.0) { // on the home it is there to be used: seen straight
        float2 s = zlocal(G p) + u_eye;
        float4 low = at_box(s) * smoothstep(3.0, 8.0, s.y - u_box.y - u_box.w) * d_k[3].y * d_k[2].w;
        col = col * (1.0 - low.a) + low.rgb;
        a = max(a, low.a);
    }
    if (own > 0.0) {
        float2 v = u_mail.xy + u_mail.zw * 0.5 + (p - d_k[0].xy) / d_k[0].z / zsqueeze(G d_k[1].x) + off;
        float4 m0 = at_note(v), m1 = at_note(v + D2), m2 = at_note(v - D2);
        col = mix(col, float3(m1.r, m0.g, m2.b), own);
        a = mix(a, m0.a, own);
    }
    float3 r = reflect(float3(0, 0, -1), N), e = studio(r);
    float3 c = wetlight(G N, r, e, z, sl, 0.03 + 0.97 * pow(1.0 - max(N.z, 0.0), 4.0), a, dd, p) + col * mix(float3(0.93, 1.0, 1.02), F3(1.0), u_day) + float3(0.5, 0.8, 0.9) * length(wv) * 0.05;
    float k = in_ * u_veil;
    float body = mix(mix(0.90, 0.62, u_day), 1.0, a);
    float4 o = float4(min(c, 1.0) * (u_day > 0.5 ? mix(0.62, 1.0, a) : 1.0) * k, body * k);
    return inside(G io, o + (own < 0.5 ? n0 * row * (1.0 - u_veil) : F4(0.0)));
}
FS(zero_drop) {
    float2 p = io.p;
    float dd = zdrop(G p), open = d_k[3].x, budk = d_k[1].x;
    if (dd > 2.0) return F4(0.0);
    float2 g = float2(zdrop(G p + float2(1.2, 0)) - zdrop(G p - float2(1.2, 0)), zdrop(G p + float2(0, 1.2)) - zdrop(G p - float2(0, 1.2))) / 2.4;
    float R = mix(46.0, 24.0, budk), sl = 1.0 - saturate(-dd / R), z = sqrt(1.0 - sl * sl);
    float3 N = normalize(float3(g * sl, max(z, 0.02)));
    float2 q = u_mail.xy + u_mail.zw * 0.5 + (p - d_k[0].xy) / d_k[0].z / zsqueeze(G d_k[1].x) - g * pow(sl, 2.2) * R * 0.8, D2 = N.xy * N.xy * sign(N.xy) * 3.0;
    float4 n0 = at_note(q), n1 = at_note(q + D2), n2 = at_note(q - D2);
    float3 r = reflect(float3(0, 0, -1), N), e = studio(r);
    float3 c = wetlight(G N, r, e, z, sl, 0.03 + 0.97 * pow(1.0 - max(N.z, 0.0), 4.0), n0.a, dd, p) + float3(n1.r, n0.g, n2.b) * mix(float3(0.93, 1.0, 1.02), F3(1.0), u_day);
    float in_ = smoothstep(0.8, -0.8, dd);
    float4 w = float4(min(c, 1.0) * (u_day > 0.5 ? mix(0.62, 1.0, n0.a) : 1.0) * in_, in_ * mix(mix(0.90, 0.62, u_day), 1.0, n0.a));
    float h = length((p - u_mail.xy - float2(u_mail.z * 0.18, 0.0)) * float2(1.0, 1.4)) - open + (vn(p * 0.07) - 0.5) * 22.0, on = step(0.001, open), gone = smoothstep(-1.0, 1.0, -h) * on;
    w = mix(w, at_note(p), gone);
    w.rgb += float3(0.7, 0.92, 1.0) * exp(-h * h * 0.06) * in_ * (1.0 - gone * 0.5) * on * 0.7;
    w.a = max(w.a, max(w.r, max(w.g, w.b)));
    return inside(G io, w);
}

// ── Snow ─────────────────────────────────────────────────────────────────────

FS(snow_bank) { // what lies on the box; wl: how deep, left to right
    float2 p = io.p - u_drop.xy;
    float x = p.x - u_box.x;
    if (x < 0.0 || x > u_box.z || abs(p.y - u_box.y) > 24.0) return F4(0.0);
    float i = clamp(x / u_box.z, 0.0, 1.0) * 128.0;
    int k = int(min(i, 127.0));
    float h = mix(u_wl(k), u_wl(k + 1), i - float(k)), e = min(x, u_box.z - x), dr = u_box_r - e;
    float top = u_box.y + (dr > 0.0 ? u_box_r - sqrt(max(u_box_r * u_box_r - dr * dr, 0.0)) : 0.0);
    float lip = min(h * 0.4, 0.4 + 2.5 * vn(float2(x * 0.07, 7.0)));
    float a = smoothstep(top - h - 0.5, top - h + 0.5, p.y) * smoothstep(top + lip + 0.5, top + lip - 0.5, p.y) * smoothstep(0.3, 1.2, h);
    float y = (p.y - (u_box.y - 9.0)) / 12.0;
    float3 c = mix(F3(1.0), float3(0.93, 0.957, 0.99), smoothstep(0.0, 0.4, y));
    c = mix(c, float3(0.765, 0.824, 0.918), smoothstep(0.4, 0.75, y));
    c = mix(c, float3(0.557, 0.647, 0.796), smoothstep(0.75, 1.0, y));
    c = mix(c, float3(0.42, 0.53, 0.70), u_day * 0.35 * smoothstep(top - h + 2.2, top - h, p.y)); // an edge on a light sheet
    float g = h2(floor(p * 1.6));
    c += (step(0.93, g) - step(g, 0.07)) * 0.10;
    return fin(G io, float4(saturate(c) * a, a));
}
VS(spin_vs) { // k0: place, radius, turn
    V o = V0;
    o.p = (float2(vid & 1u, vid >> 1) * 2.0 - 1.0) * 1.2;
    o.pos = proj(G float3(d_k[0].xy + o.p * d_k[0].z, 0));
    return o;
}
FS(snow_ball) { // one light: the shade stays, the lumps turn
    float2 p = io.p;
    float t = d_k[0].w, l = length(p), ca = cos(t), sa = sin(t), D2 = max(l, 0.001);
    float2 q = float2(p.x * ca + p.y * sa, p.y * ca - p.x * sa);
    float rim = 0.98 + 0.2 * (vn(q / D2 * 1.6 + 7.0) - 0.5) + 0.1 * (vn(q / D2 * 4.0 + 20.0) - 0.5), z = sqrt(max(1.0 - l * l / (rim * rim), 0.0));
    float g = -p.x * 0.42 - p.y * 0.7 + z * 0.58 + (vn(q * 2.4 + 30.0) - 0.5) * 0.55 + (vn(q * 5.5 + 50.0) - 0.5) * 0.35, s = (1.0 - smoothstep(-0.35, 0.75, g)) * 0.9;
    float a = saturate((rim - l) * d_k[0].z * u_dpr + 0.5) * d_k[1].x;
    return inside(G io, float4(mix(float3(0.957, 0.973, 1.0), float3(0.50, 0.588, 0.75), s) * a, a));
}
VS(disc_vs) { // a: place, radius, how much
    float4 a = INST(iid);
    V o = V0;
    o.p = (float2(vid & 1u, vid >> 1) * 2.0 - 1.0) * (a.z + 1.0);
    o.v = float4(a.xy, a.z, a.w);
    o.pos = proj(G float3(a.xy + o.p, 0));
    return o;
}
FS(snow_clump) { // k0: colour; it stays off the words
    float a = smoothstep(0.6, -0.6, length(io.p) - io.v.z) * io.v.w * smoothstep(-0.5, 0.5, plate(io.v.xy + io.p, u_mail, u_mail_r));
    return inside(G io, float4(d_k[0].rgb * a, a));
}

// ── Cloud ────────────────────────────────────────────────────────────────────
// k0: the message's cloud: place, size, how much; k1: how high the sea stands, its stalk's thinning, nearer than the box, -

STATIC float n3(VOL_ float3 p) {
    float3 i = floor(p), f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    return TEX3((i + f + 0.5) / 32.0).r;
}
STATIC float cform(G_ VOL_ float3 q) { // where there is cloud at all, before it is torn up
    float4 puff = d_k[0];
    float S = d_k[1].x, stalk = d_k[1].y, t = u_time;
    float s = (q.y - S) / 58.0 + (n3(VOL float3(q.x * 0.0052 + t * 0.03, 3.5, q.z * 0.0052 + t * 0.02)) - 0.5) * 1.5;
    s -= smoothstep(-6.0, 26.0, q.z) * (0.25 + 1.5 * (1.0 - puff.w) * exp(-max(plate(q.xy, float4(u_box.x, u_box.y, u_box.z, u_box.w + 30.0), 18.0), 0.0) / 24.0));
    if (puff.w > 0.0) {
        float3 R = float3(u_mail.z * 0.5 + 58.0, u_mail.w * 0.5 + 50.0, 74.0) * puff.z, e = (q - float3(puff.xy, 0.0)) / R;
        float b = (1.0 - length(e)) * 1.9 * puff.w - (1.0 - puff.w) * 1.2;
        float k = saturate((q.y - puff.y) / max(S - puff.y, 1.0));
        float c = q.y < puff.y ? -9.0 : (1.0 - length(float2(q.x - puff.x, q.z * 1.6) / (R.x * mix(0.78, 1.25, k * k)))) * 1.5 - stalk * 3.0;
        s = max(s, max(b, c));
    }
    return s;
}
FS(cloud_sky) {
    float2 p = io.p;
    float t = u_time, S = d_k[1].x;
    bool front = d_k[1].z > 0.5;
    if (p.y < min(S - 190.0, d_k[0].w > 0.0 ? d_k[0].y - (u_mail.w * 0.5 + 130.0) * d_k[0].z : 9e3)) return F4(0.0);
    float za = front ? 110.0 : -14.0, zb = front ? 14.0 : -900.0;
    int M = front ? 9 : 26;
    float T = 1.0, j = h2(p + fract(t) * 7.0);
    float3 col = F3(0.0);
    float3 dusk = pick(G float3(0.62, 0.34, 0.22), float3(0.16, 0.10, 0.05));
    float3 step_ = float3(t * 0.05, t * 0.03, -t * 0.04);
    for (int i = 0; i < M; i++) {
        if (T < 0.02) break;
        float v = (float(i) + j) / float(M), z = front ? mix(za, zb, v) : mix(za, zb, v * v * 0.75 + v * 0.25), ds = (za - zb) / float(M) * (front ? 1.0 : (1.5 * v + 0.25));
        float3 q = float3(u_eye + (p - u_eye) * (CAM - z) / CAM, z);
        float s = cform(G VOL q);
        if (s < -1.1) continue;
        float dn = saturate(s);
        if (s < 2.2) {
            float3 w = q * 0.0125 + step_;
            float n = n3(VOL w) * 0.52 + n3(VOL w * 2.13 + 7.0) * 0.27 + n3(VOL w * 4.4 + t * 0.05) * 0.14 + n3(VOL w * 9.1) * 0.07;
            dn = saturate((s + (n - 0.52) * 2.7) * 1.7);
        }
        if (dn < 0.01) continue;
        float3 l = q + float3(-14.0, -34.0, -20.0), lw = l * 0.0125 + step_;
        float up = saturate((cform(G VOL l) + (n3(VOL lw) * 0.68 + n3(VOL lw * 2.13 + 7.0) * 0.32 - 0.52) * 2.7) * 1.7), far = smoothstep(-120.0, -900.0, z);
        float lit = exp(-up * 2.1) * (1.0 - 0.35 * dn);
        float3 c = mix(pick(G float3(0.125, 0.145, 0.200), float3(0.62, 0.70, 0.82)), pick(G float3(0.80, 0.85, 0.96), F3(1.0)), lit * mix(0.82, 1.0, u_day));
        c += dusk * lit * (0.16 + 0.6 * far);
        for (int k = 0; k < 6; k++) { // lit from inside where something touched it
            if (u_hit(k).w <= 0.0) continue;
            float3 e = q - float3(u_hit(k).xy, -26.0);
            c += float3(1.0, 0.80, 0.56) * u_hit(k).w * exp(-u_hit(k).z * 3.4) * smoothstep(0.0, 0.035, u_hit(k).z) * exp(-length(e * float3(0.8, 1.0, 0.8)) / 46.0) * mix(0.78, 0.3, u_day) * (1.2 - dn * 0.6);
        }
        c *= 1.0 - mix(0.55, 0.12, u_day) * exp(-max(plate(q.xy, float4(u_box.x, u_box.y, u_box.z, u_box.w + 34.0), 18.0), 0.0) / 22.0) * smoothstep(-330.0, -20.0, z) * step(z, 0.0); // the box's shadow
        float a = 1.0 - exp(-dn * ds * (front ? 0.017 : 0.050));
        col += T * a * min(c, 1.0);
        T *= 1.0 - a;
    }
    float side = mix(0.25, 1.0, exp(-pow((p.x - u_eye.x) / (u_sheet.z * 0.56), 4.0)));
    side *= smoothstep(S + 330.0, S + 70.0, p.y); // deeper down there is nothing to see it by
    return fin(G io, float4(col, 1.0 - T) * side);
}

// ── Balloon ──────────────────────────────────────────────────────────────────
// k0: place, turn, -; k1: how full, 0 plain 1 foil, 0 the box 1 the message

STATIC float2 foil(G_ float2 l) { // distance to the edge, height
    float inf = d_k[1].x, real = d_k[1].y, old = d_k[1].z;
    float2 H = (old > 0.5 ? u_mail.zw : u_box.zw) * 0.5;
    float g = inf * (old > 0.5 ? 9.0 : 13.0), rr = (old > 0.5 ? u_mail_r : u_box_r) + g;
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
    float2 q = io.p - d_k[0].xy - (d_k[1].z > 0.5 ? F2(0.0) : u_drop.xy);
    float cs = cos(d_k[0].z), sn = sin(d_k[0].z), real = d_k[1].y, old = d_k[1].z;
    float2 l = float2(cs * q.x + sn * q.y, -sn * q.x + cs * q.y);
    float4 R0 = old > 0.5 ? u_mail : u_box;
    float2 H = R0.zw * 0.5 + 22.0;
    if (abs(l.x) > H.x || abs(l.y) > H.y) return F4(0.0);
    float2 at = l + R0.xy + R0.zw * 0.5;
    float4 plain = old > 0.5 ? at_note(at) : at_box(at) * step(at.y, u_box.y + u_box.w + 1.0);
    float2 f = foil(G l);
    if (f.x > 1.0) return inside(G io, plain * (1.0 - real));
    const float E = 0.9;
    float2 g = float2(foil(G l + float2(E, 0)).y - foil(G l - float2(E, 0)).y, foil(G l + float2(0, E)).y - foil(G l - float2(0, E)).y) / (2.0 * E);
    g = float2(cs * g.x - sn * g.y, sn * g.x + cs * g.y);
    float3 N = normalize(float3(-g, 1.0)), r = reflect(float3(0, 0, -1), N), e = studio(r);
    float fr = 0.55 + 0.45 * pow(1.0 - N.z, 3.0);
    at -= N.xy * f.y * 0.10;
    float in_ = smoothstep(-2.0, -4.0, plate(at, R0, old > 0.5 ? u_mail_r : u_box_r));
    float4 ink; // the print: what is written on it
    float pic = 0.0;
    if (old > 0.5) ink = at_word(at) * in_;
    else {
        float4 c = at_box(at);
        for (int i = 2; i < 8; i++) if (d_k[i].z > 0.0) pic = max(pic, smoothstep(0.5, -0.5, plate(at, d_k[i], 10.0) - 1.0)); // pictures are printed whole
        ink = float4(c.rgb, 1.0) * max(ink_of(G c), pic) * in_;
    }
    float hz = r.y * 0.5 + 0.5;
    float3 room = mix(float3(0.30, 0.33, 0.40), float3(0.035, 0.037, 0.045), smoothstep(0.0, 0.42, hz));
    room = mix(room, float3(0.17, 0.155, 0.15), smoothstep(0.56, 1.0, hz));
    room = mix(room, 0.52 + room * 1.25, u_paper);
    float3 metal = room * 1.15 + e * float3(1.0, 1.0, 1.03) * fr * 1.15 + float3(0.62, 0.67, 0.78) * pow(max(dot(r, normalize(float3(0.3, 0.8, 0.35))), 0.0), 5.0) * 0.30 + pow(max(dot(r, normalize(float3(-0.5, -0.62, 0.6))), 0.0), 160.0) * 1.3;
    metal *= smoothstep(0.5, -3.5, f.x) * 0.7 + 0.3;
    float near = old > 0.5 ? TEXL(note_t, (at - u_mail_rect.xy) / u_mail_rect.zw, 0.0).a * smoothstep(0.02, 0.10, TEXL(word_t, (at - u_mail_rect.xy) / u_mail_rect.zw, 3.2).a)
                          : smoothstep(0.03, 0.12, distance(TEXL(box_t, (at - u_box_rect.xy) / u_box_rect.zw, 3.2).rgb, u_fill.rgb));
    metal = mix(metal, mix(metal * 0.20, 0.80 + metal * 0.14, u_paper), near * in_); // the print is matt, so words stay readable
    float3 c = min(metal, 1.0) * (1.0 - ink.a) + ink.rgb;
    float a = smoothstep(0.7, -0.7, f.x);
    return inside(G io, mix(plain, float4(c * a, a), real));
}
VS(cord_vs) { // a: from, to; b: half its width there and there, how much
    float4 a = INST(iid * 2u), b = INST(iid * 2u + 1u);
    float2 g = a.zw - a.xy, n = normalize(float2(g.y, -g.x) + 0.0001);
    float s = (vid & 1u) == 1u ? 1.0 : -1.0, t = float(vid >> 1);
    V o = V0;
    o.v = float4(s, b.z, 0, 0);
    o.pos = proj(G float3(mix(a.xy, a.zw, t * 1.04 - 0.02) + n * s * mix(b.x, b.y, t), 0));
    return o;
}
FS(cord_fs) {
    float x = io.v.x, z = sqrt(max(1.0 - x * x, 0.0)), a = smoothstep(1.0, 0.8, abs(x)) * io.v.y;
    float3 c = mix(pick(G float3(0.10, 0.10, 0.115), float3(0.42, 0.44, 0.50)), pick(G float3(0.62, 0.64, 0.70), float3(0.90, 0.91, 0.95)), pow(max(z * 0.72 - x * 0.62, 0.0), 2.2)) + F3(0.9) * pow(max(z * 0.8 - x * 0.6, 0.0), 24.0) * 0.6;
    return fin(G io, float4(min(c, 1.0) * a, a));
}

// ── Meadow ───────────────────────────────────────────────────────────────────
// k0: the gust's front, its strength, where the wind is, how far the grass has grown; k1: the first blade, how many there are

STATIC float wind(G_ float x, float v) {
    float t = u_time + d_k[0].z, g = vn(float2(x * 0.0042 - t * 0.85, v * 2.2 - t * 0.12)), f = vn(float2(x * 0.017 - t * 2.1, v * 7.0));
    float w = (g * g * 1.9 - 0.35) + (f - 0.5) * 0.45, e = (x - d_k[0].x + v * 120.0) / 210.0;
    return w + d_k[0].y * exp(-e * e) * 2.6;
}
VS(grass_vs) {
    float id = d_k[1].x + float(vid / 24u), N = d_k[1].y;
    int k = int(vid % 24u);
    float3 r = h3(int(id), 1), s = h3(int(id), 2);
    float v = (id + 0.5) / N; // 0 the far edge, 1 at our feet
    float end = u_box.y + u_box.w, far = end - 30.0, base = mix(far, u_sheet.y + u_sheet.w + 60.0, pow(v, 1.25)), size = mix(0.42, 1.25, pow(v, 0.9)), x = mix(u_sheet.x - 40.0, u_sheet.x + u_sheet.z + 40.0, r.x);
    float H = (46.0 + 58.0 * r.y * r.y) * size * (0.7 + 0.75 * vn(float2(x * 0.011, v * 5.0)));
    float in_ = smoothstep(16.0, -6.0, abs(x - u_box.x - u_box.z * 0.5) - u_box.z * 0.5), room = (base - end - 3.0) * (0.55 + 0.6 * r.z), held = room < 5.0 ? 0.0 : min(room, H);
    H = mix(H, base > end - 14.0 ? held : min(H, 30.0), in_); // the box presses its own bed, and its words stay clear
    if (base > end - 14.0) // those beside it lean over its foot, not over its send button
        H = mix(H, min(H, base - end + u_box.w * 0.30), smoothstep(70.0, 24.0, abs(x - u_box.x - u_box.z * 0.5) - u_box.z * 0.5) * (1.0 - in_));
    H *= smoothstep(0.0, 1.0, d_k[0].w * 1.5 - r.z * 0.5);
    base += (1.0 - d_k[0].w) * 26.0;
    int seg = k / 6, c = k % 6;
    float a = (float(seg) + ((c == 1 || c == 2 || c == 4) ? 1.0 : 0.0)) / 4.0, side = (c == 0 || c == 1 || c == 3) ? -1.0 : 1.0;
    float W = wind(G x, v), bend = clamp(W * 0.62 + (s.x - 0.5) * 0.55, -1.5, 1.75), th = bend * a, L = H * a;
    float fat = mix(1.0, mix(2.7, 4.2, u_day), smoothstep(140.0, 420.0, u_sheet.y + u_sheet.w - end) * smoothstep(0.0, 0.04, v)); // on the home as many of them fill more than half the sheet
    float2 P = float2(x, base) + float2(sin(th * 0.9) * L, -cos(th * 0.9) * L);
    P += float2(cos(th), sin(th)) * side * (1.25 + 1.5 * s.y) * size * fat * (1.0 - a * a * 0.96);
    V o = V0;
    o.v = float4(a, v, W, s.z);
    o.p = float2(side, x);
    o.n = float3(in_ * smoothstep(26.0, 4.0, abs(P.y - end - 18.0)), 0, 0);
    o.pos = proj(G float3(P, 0));
    return o;
}
FS(grass_fs) {
    float a = io.v.x, mid = 0.30 + 0.70 * gauss((io.p.y - u_eye.x) / (u_sheet.z * 0.46)), shine = smoothstep(0.1, 1.4, io.v.z);
    float3 tip = mix(pick(G float3(0.16, 0.30, 0.13), float3(0.36, 0.60, 0.22)), pick(G float3(0.34, 0.44, 0.17), float3(0.62, 0.74, 0.28)), io.v.w);
    float3 c = mix(pick(G float3(0.004, 0.010, 0.008), float3(0.16, 0.34, 0.13)), tip * mix(1.75 * (0.40 + 0.95 * shine + 0.25 * (1.0 - io.v.y)), 0.86 + 0.42 * shine, u_day), pow(a, 1.5));
    c += pick(G float3(0.55, 0.68, 0.60), float3(0.35, 0.30, 0.18)) * pow(a, 5.0) * (0.10 + 0.42 * shine) * step(0.35, io.v.w);
    c *= (0.82 + 0.18 * io.p.x) * (1.0 - mix(0.62, -0.05, u_day) * io.n.x);
    c *= mix(mid, 1.0, u_day);
    return fin(G io, float4(saturate(c), 1.0));
}
VS(sheet_vs) { // the message as a sheet of paper. k0: place, size; k1: tilt, swing, how loose
    int c = int(vid / 6u);
    float2 f = (float2(c % 48, c / 48) + corner6(vid % 6u)) / float2(48.0, 6.0);
    float loose = d_k[1].w, ph0 = d_k[1].z;
    float ca = cos(d_k[1].x), sa = sin(d_k[1].x), cz = cos(d_k[1].y), sz = sin(d_k[1].y);
    float3x3 R = float3x3(float3(cz, sz * ca, sz * sa), float3(-sz, cz * ca, cz * sa), float3(0.0, -sa, ca));
    V o = V0;
    o.p = u_mail_rect.xy + f * u_mail_rect.zw;
    float2 l0 = o.p - u_mail.xy - u_mail.zw * 0.5;
    float3 q[3];
    for (int i = 0; i < 3; i++) {
        float2 l = l0 + (i == 1 ? float2(2, 0) : i == 2 ? float2(0, 2) : F2(0.0));
        float A = loose * (0.35 + 0.65 * (l.x / u_mail.z + 0.5)), ph = l.x * 0.021 + l.y * 0.012 - ph0;
        q[i] = MUL(R, float3(l.x, l.y + sin(ph * 0.9 + 0.6) * 9.0 * A, sin(ph) * 17.0 * A + sin(ph * 1.9 + 1.0) * 6.0 * A));
    }
    o.n = normalize(cross(q[1] - q[0], q[2] - q[0]));
    o.pos = proj(G d_k[0].xyz + q[0] * d_k[0].w);
    return o;
}
FS(sheet_fs) {
    float3 N = normalize(io.n) * sign(io.n.z + 0.0001);
    float4 c = at_note(io.p);
    float l = max(dot(N, normalize(float3(-0.4, -0.7, 0.6))), 0.0);
    c.rgb = mix(c.rgb, min(c.rgb * mix(0.80 + 0.62 * l, 0.96 + 0.06 * l, u_day) + float3(0.30, 0.36, 0.36) * pow(l, 10.0) * 0.5 * c.a * (1.0 - u_day), c.a), d_k[1].w);
    return inside(G io, c);
}

// ── Falls ────────────────────────────────────────────────────────────────────
// k0: flow, which way, the box's dip, how loose the column; k1: the message's own column: x, top, half its width, how much;
// k2: down to here, from here, how much it parts round the home's title; k3: that

STATIC float fallen(G_ float y) { return sqrt(max(y - u_top + 150.0, 0.0) / 250.0); } // seconds since the lip, so it stretches as it speeds up
STATIC float sheet_of(float x, float v) {
    x += (vn(float2(x * 0.013, v * 1.1)) - 0.5) * 30.0;
    float a = vn(float2(x * 0.024, v * 1.7)), b = vn(float2(x * 0.085 + 7.0, v * 4.2)), f = vn(float2(x * 0.26, v * 9.0)) * 0.55 + vn(float2(x * 0.62 + 9.0, v * 17.0)) * 0.45;
    float body = smoothstep(0.20, 0.80, a * 0.55 + b * 0.45), lace = smoothstep(0.34, 0.80, f * 0.70 + b * 0.34);
    return body * 0.42 + lace * (0.16 + 0.72 * body);
}
FS(falls_water) {
    float2 p = io.p;
    float flow = d_k[0].x, dir = d_k[0].y, loose = d_k[0].w, reach = min(u_box.z * 0.5 + 60.0, u_sheet.z * 0.5), m = abs(p.x - u_eye.x) / reach;
    float4 b = u_box, jet = d_k[1];
    b.y += d_k[0].z;
    if (m > 1.12) return F4(0.0);
    float v = fallen(G p.y) - flow, x = p.x, push = 0.0;
    for (int i = 0; i < 6; i++) {
        if (u_hit(i).w <= 0.0) continue;
        float e = p.x - u_hit(i).x, q = u_hit(i).w * exp(-u_hit(i).z * 6.0) * sin(min(u_hit(i).z * 16.0, 1.57));
        push += q * 26.0 * exp(-e * e / 420.0);
        x -= sign(e) * q * 18.0 * exp(-e * e / 1800.0) * smoothstep(b.y - 150.0, b.y, p.y);
    }
    float ragged = (vn(float2(p.x * 0.045, v * 1.6)) - 0.5) * 0.26, edge = smoothstep(1.0, 0.70, m + ragged);
    edge *= smoothstep(0.0, -60.0, p.y - d_k[2].x + 90.0 * vn(float2(p.x * 0.05, 2.0))) * smoothstep(-60.0, 0.0, p.y - d_k[2].y - 90.0 * vn(float2(p.x * 0.05, 5.0))); // its first and last of the water
    float veil = sheet_of(x * 0.8 + 300.0, v * 0.8 + 3.0), near = sheet_of(x, v);
    float dx = abs(p.x - b.x - b.z * 0.5) - b.z * 0.5, dark = smoothstep(10.0, -26.0, dx) * step(b.y, p.y) * exp(-max(p.y - b.y - b.w - 34.0, 0.0) / 46.0);
    float dd = (veil * 0.30 + near * 0.80) * edge * (1.0 - 0.90 * dark), above = smoothstep(b.y - 30.0, b.y - 150.0, p.y);
    dd *= mix(1.0, 0.62, above); // the chat stays readable in front of it
    dd *= 1.0 - 0.86 * d_k[2].z * exp(-pow(max(plate(p, d_k[3], 12.0), 0.0) / 20.0, 2.0)); // and so does the home's title
    if (jet.w > 0.01) {
        float ty = jet.y - loose * (46.0 * vn(float2(p.x * 0.045, flow * 2.0)) + 20.0 * vn(float2(p.x * 0.17, flow * 4.0)) - 20.0), k = saturate((p.y - jet.y) / max(b.y - jet.y, 1.0));
        float w = jet.z * (1.0 - 0.10 * sin(3.14 * k)), e = abs(p.x - jet.x) / w + (vn(float2(p.x * 0.05, v * 1.5)) - 0.5) * 0.16;
        float jd = smoothstep(1.0, 0.62, e) * smoothstep(ty - 6.0 - 14.0 * loose, ty - 6.0 + 22.0 * loose + 0.01, p.y) * step(p.y, b.y + 4.0) * jet.w, s = sheet_of(x * 1.25 + 90.0, v * 1.5);
        dd = max(dd * (1.0 - 0.4 * jd), jd * (0.42 + s * 0.85 + 0.5 * (1.0 - loose) * exp(-max(p.y - jet.y, 0.0) / 16.0)));
    }
    float3 g = u_ground.rgb;
    float3 c = g + pick(G float3(0.020, 0.042, 0.055), float3(-0.10, -0.045, -0.02)) * edge * (1.0 - 0.7 * dark);
    c = u_day > 0.5 ? mix(c, mix(float3(0.62, 0.80, 0.90), float3(0.36, 0.62, 0.78), smoothstep(0.15, 1.0, dd)), saturate(dd * 0.95)) : c + mix(float3(0.13, 0.26, 0.33), float3(0.80, 0.92, 0.98), smoothstep(0.15, 1.15, dd)) * dd;
    float f = 0.0, uu = b.y + max(dx + 10.0, 0.0) * max(dx + 10.0, 0.0) * 0.05 - p.y;
    if (dx < 4.0 && uu > -3.0 && uu < 90.0) {
        float h = (4.0 + 13.0 * vn(float2(p.x * 0.055, flow * 4.0)) + 9.0 * vn(float2(p.x * 0.19, flow * 7.0 + 3.0))) * (0.8 + 0.5 * max(dir, 0.0)) + push;
        float gr = vn(float2(p.x * 0.42, p.y * 0.30 + flow * 13.0)) * 0.6 + vn(float2(p.x * 0.95, p.y * 0.8 + flow * 17.0)) * 0.4;
        f = smoothstep(-3.0, 1.0, uu) * smoothstep(h, h * 0.15, uu) * (0.35 + 0.95 * gr) * smoothstep(4.0, -8.0, dx);
    }
    float on = smoothstep(-20.0, 40.0, d_k[2].x - b.y) * smoothstep(40.0, -20.0, d_k[2].y - b.y);
    f *= (0.35 + 0.65 * saturate(dir)) * on;
    float mist = gauss((p.y - b.y + 8.0) / 46.0) * smoothstep(b.z * 0.5 + 90.0, b.z * 0.5 - 60.0, abs(p.x - b.x - b.z * 0.5)) * fbm(float2(p.x * 0.013, p.y * 0.02 + flow * 0.7)) * 0.34 * (0.4 + 0.6 * max(dir, 0.0)) * on;
    c = mix(c, pick(G float3(0.90, 0.97, 1.0), float3(0.98, 1.0, 1.0)), saturate(f * 0.92)) + pick(G float3(0.50, 0.64, 0.72), float3(-0.10, -0.03, 0.0)) * mist;
    return fin(G io, lift(G min(c, F3(0.97 + 0.03 * u_day))));
}
FS(falls_card) { // k2.x: how wet, k2.y: flow
    float wet = d_k[2].x, flow = d_k[2].y;
    float2 p = io.p;
    if (d_k[1].w > 0.5) {
        float2 q = p + float2(sin(p.y * 0.13 + flow * 15.0) * 1.2, sin(p.x * 0.04 + flow * 11.0) * 1.7) * wet;
        float4 c = at_note(q);
        float s = sheet_of(p.x * 1.3, p.y * 0.012 - flow * 2.2);
        c.rgb = min(c.rgb + float3(0.62, 0.80, 0.90) * c.a * wet * (s * 0.20 + exp(-max(u_mail.y + u_mail.w - p.y, 0.0) * 0.16) * 0.45) * mix(1.0, 0.5, u_day), c.a);
        return inside(G io, c);
    }
    float4 c = at_box(p);
    float t = p.y - u_box.y;
    c.rgb = min(c.rgb + step(plate(p, u_box, u_box_r), 0.0) * wet * float3(0.75, 0.88, 0.95) * (exp(-max(t, 0.0) * 1.1) * 0.30 + exp(-max(t, 0.0) * 0.16) * 0.09 * vn(float2(p.x * 0.07, flow * 5.0))), max(c.a, 0.0));
    return inside(G io, c);
}
VS(spray_vs) { // a: place, the way it goes; b: size, how much
    float4 a = INST(iid * 2u), b = INST(iid * 2u + 1u);
    float2 q = float2(vid & 1u, vid >> 1) * 2.0 - 1.0;
    float l = length(a.zw);
    float2 e = l > 0.01 ? a.zw / l : float2(0, 1);
    V o = V0;
    o.p = q;
    o.v = b;
    o.pos = proj(G float3(a.xy + e * q.y * (l * 0.5 + b.x) + float2(-e.y, e.x) * q.x * b.x, 0));
    return o;
}
FS(spray_fs) {
    float k = smoothstep(1.0, 0.2, length(io.p)) * io.v.y;
    return fin(G io, float4(pick(G float3(0.86, 0.95, 1.0), float3(0.50, 0.72, 0.85)) * k, k * mix(0.7, 1.0, u_day)));
}

// ── Seeds ────────────────────────────────────────────────────────────────────

VS(stem_vs) { // k0: the clock, its size, bend; k1: the foot
    float t = float(vid >> 1) / 20.0, s = (vid & 1u) == 1u ? 1.0 : -1.0;
    float2 a = d_k[0].xy, b = d_k[1].xy, m = float2(mix(a.x, b.x, 0.55) + d_k[0].w, mix(a.y, b.y, 0.45));
    float2 P = mix(mix(a, m, t), mix(m, b, t), t), T = normalize(mix(m - a, b - m, t) + 0.001);
    V o = V0;
    o.v = float4(s, t, 0, 0);
    o.pos = proj(G float3(P + float2(-T.y, T.x) * s * (1.7 + 1.2 * t) * d_k[0].z, 0));
    return o;
}
FS(stem_fs) {
    float x = io.v.x, a = smoothstep(1.0, 0.6, abs(x));
    float3 c = mix(pick(G float3(0.10, 0.13, 0.10), float3(0.34, 0.46, 0.30)), pick(G float3(0.50, 0.58, 0.46), float3(0.66, 0.77, 0.56)), pow(max(0.5 - x * 0.5, 0.0), 2.0));
    return fin(G io, float4(c * a, a));
}
// A seed: a shaft standing on its place and a tuft of hairs at its end. a: place, length; b: the way it points, how much and how open
VS(seed_vs) {
    float4 a = INST(iid * 2u), b = INST(iid * 2u + 1u);
    float lum = floor(b.w) / 64.0, open = fract(b.w) / 0.985;
    float3 D3 = normalize(b.xyz), S = normalize(cross(D3, float3(0.13, 0.2, 1.0)));
    float3 F = cross(D3, S);
    V o = V0;
    float3 P;
    if (vid < 6u) {
        float2 g = corner6(vid);
        float2 n = normalize(float2(-D3.y, D3.x) + 0.0001);
        P = a.xyz + D3 * a.w * g.y + float3(n * (g.x * 2.0 - 1.0) * 1.15, 0);
        o.v = float4(g.x * 2.0 - 1.0, g.y, 0, 0);
    } else { // twelve wedges
        uint k = vid - 6u, w = k / 3u, c = k % 3u;
        float th = (float(w) + (c == 2u ? 1.0 : 0.0)) / 12.0 * 6.28318, r = c == 0u ? 0.0 : 1.0, R = a.w * 0.62;
        P = a.xyz + D3 * a.w * (1.0 + 0.32 * r * open) + (S * cos(th) + F * sin(th)) * R * r * (0.25 + 0.75 * open) * 1.03;
        o.v = float4(r, c == 0u ? (float(w) + 0.5) / 12.0 * 6.28318 : th, 1, 0);
    }
    o.f = float4(lum, 0, 0, 0);
    o.pos = proj(G P);
    return o;
}
FS(seed_fs) {
    float4 v = io.v;
    float a;
    float3 c;
    if (v.z < 0.5) {
        float wide = mix(1.0, 0.34, smoothstep(0.10, 0.20, v.y));
        a = smoothstep(wide, wide * 0.35, abs(v.x)) * mix(0.95, 0.42, smoothstep(0.08, 0.24, v.y));
        c = mix(float3(0.42, 0.36, 0.28), pick(G float3(0.86, 0.93, 0.97), float3(0.46, 0.50, 0.52)), smoothstep(0.06, 0.22, v.y));
    } else {
        float r = v.x, x = v.y / 6.28318 * 26.0, h = abs(fract(x) - 0.5) * 2.0, px = max(fwidth(x) * 2.0, 0.0001), wide = mix(0.9, 0.10, smoothstep(0.0, 0.30, r));
        a = (1.0 - smoothstep(wide, wide + px * 1.1, h)) * smoothstep(1.02, 0.74, r) * 0.62 / (1.0 + px * 0.55) + 0.075 * smoothstep(1.0, 0.4, r) + 0.5 * smoothstep(0.12, 0.0, r);
        c = pick(G float3(0.88, 0.95, 1.0), float3(0.44, 0.50, 0.54));
    }
    a *= io.f.x;
    return fin(G io, float4(c * a, a * mix(0.55, 1.0, u_day)));
}
VS(core_vs) { // k0: place, size
    V o = V0;
    o.p = float2(vid & 1u, vid >> 1) * 2.0 - 1.0;
    o.pos = proj(G float3(d_k[0].xy + o.p * d_k[0].z * 1.2, 0));
    return o;
}
FS(core_fs) {
    float2 q = io.p, g = fract(q * 6.0) - 0.5;
    float a = smoothstep(1.0, 0.86, length(q));
    float3 c = mix(pick(G float3(0.20, 0.21, 0.15), float3(0.48, 0.50, 0.34)), pick(G float3(0.56, 0.56, 0.42), float3(0.78, 0.78, 0.60)), max(0.55 - q.y * 0.5 - q.x * 0.2, 0.0)) * (0.72 + 0.5 * smoothstep(0.34, 0.1, length(g)) * d_k[0].w);
    return fin(G io, float4(c * a, a));
}
FS(plate_fs) { // the bubble without its words. k2.x: how much
    float4 n = at_note(io.p), w = at_word(io.p), f = at_note(float2(io.p.x, u_mail.y + 4.0));
    return inside(G io, mix(n, f, smoothstep(0.0, 0.02, w.a) * step(plate(io.p, u_mail, u_mail_r), -3.0)) * d_k[2].x);
}
VS(word_vs) { // a piece of the words. a: its place in the message, size; b: where it is now, turn, scale
    float4 a = INST(iid * 2u), b = INST(iid * 2u + 1u);
    float2 q = float2(vid & 1u, vid >> 1), l = (q - 0.5) * a.zw * b.w;
    float c = cos(b.z), s = sin(b.z);
    V o = V0;
    o.p = a.xy + q * a.zw;
    o.pos = proj(G float3(b.xy + float2(c * l.x - s * l.y, s * l.x + c * l.y), 2));
    return o;
}
FS(word_fs) { // dark words from a light box over a dark sheet (Blades): white while they are between the two
    float4 w = at_word(io.p);
    float2 p = io.pos.xy / u_dpr;
    float air = u_paper * (1.0 - u_day) * smoothstep(0.0, 8.0, plate(p, u_box, u_box_r)) * smoothstep(0.0, 8.0, plate(p, u_mail, u_mail_r));
    return inside(G io, float4(mix(w.rgb, F3(w.a), air), w.a));
}

// ── Leaves ───────────────────────────────────────────────────────────────────

// Four kinds of leaf, pressed once into a picture: red is light and shade, green the veins, alpha the shape.
// The maple's outline, 23 corners: the right half and its mirror. (GLSL has no lists in braces.)
STATIC float2 maple(int i) {
    int k = i < 12 ? i : 23 - i;
    float2 p = k == 0 ? float2(0, 0.98) : k == 1 ? float2(0.11, 0.70) : k == 2 ? float2(0.25, 0.77) : k == 3 ? float2(0.20, 0.36) : k == 4 ? float2(0.42, 0.60) : k == 5 ? float2(0.48, 0.47)
        : k == 6 ? float2(0.80, 0.52) : k == 7 ? float2(0.70, 0.30) : k == 8 ? float2(0.84, 0.20) : k == 9 ? float2(0.46, -0.10) : k == 10 ? float2(0.50, -0.26) : float2(0.05, -0.20);
    return i < 12 ? p : float2(-p.x, p.y);
}
STATIC float seg(float2 p, float2 a, float2 b) { float2 g = b - a; return length(p - a - g * saturate(dot(p - a, g) / dot(g, g))); }
FS(leaf_press) {
    float2 uv = io.pos.xy / 256.0;
    int kind = int(uv.x);
    float2 p = (float2(fract(uv.x), uv.y) * 2.0 - 1.0) * float2(1.0, -1.0) * 1.085;
    float e = -9.0, vein = 9.0; // e: inside > 0
    if (kind == 0) {
        float w = 1.0, dd = 9.0;
        for (int i = 0; i < 23; i++) {
            float2 a = maple(i), b = maple(i == 0 ? 22 : i - 1);
            dd = min(dd, seg(p, a, b));
            bool up = p.y >= a.y, low = p.y < b.y, side = (b.x - a.x) * (p.y - a.y) > (b.y - a.y) * (p.x - a.x);
            if ((up && low && side) || !(up || low || side)) w = -w;
        }
        e = -w * dd;
        float2 foot = float2(0, -0.18), m = float2(abs(p.x), p.y);
        vein = min(vein, min(seg(p, foot, float2(0, 0.9)), min(seg(m, foot, float2(0.62, 0.45)), seg(m, foot, float2(0.42, -0.16)))));
    } else if (kind == 1) { // seven narrow fingers
        for (int i = 0; i < 7; i++) {
            int k = i < 3 ? 3 - i : i - 3;
            float ang = (k == 0 ? 0.0 : k == 1 ? 0.82 : k == 2 ? 1.65 : 2.35) * (i < 3 ? -1.0 : 1.0), len = k == 0 ? 1.0 : k == 1 ? 0.95 : k == 2 ? 0.82 : 0.55;
            float2 a = float2(sin(ang), cos(ang)), q = p - float2(0, -0.08);
            float t = dot(q, a) / (len * 0.94), x = abs(dot(q, float2(a.y, -a.x)));
            e = max(e, 0.15 * sin(3.1416 * pow(saturate(t), 0.8)) - x - (t < 0.0 || t > 1.0 ? 1.0 : 0.0));
            vein = min(vein, seg(p, float2(0, -0.08), a * len * 0.85));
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
    float4 a = INST(iid * 4u), b = INST(iid * 4u + 1u), c = INST(iid * 4u + 2u), e = INST(iid * 4u + 3u);
    bool under = vid < 6u;
    float2 g;
    if (under) g = corner6(vid);
    else { uint k = vid - 6u, s = k / 6u; g = (float2(s % 4u, s / 4u) + corner6(k % 6u)) / 4.0; }
    float2 q = g * 2.0 - 1.0;
    float3 l = float3(q, e.x * (0.55 * q.x * q.x + 0.28 * q.y * q.y - 0.16 * q.y) - 0.20 * abs(q.x));
    float3 N = normalize(float3(-(e.x * 1.1 * q.x - 0.20 * sign(q.x)), -(e.x * (0.56 * q.y - 0.16)), 1.0));
    V o = V0;
    o.n = N + 2.0 * cross(b.xyz, cross(b.xyz, N) + b.w * N);
    float3 P = (l + 2.0 * cross(b.xyz, cross(b.xyz, l) + b.w * l)) * a.w;
    if (under) { P *= 1.10; P.xy += float2(0.10, 0.17) * a.w; }
    o.p = float2((g.x + c.w) / 4.0, g.y);
    o.v = float4(c.rgb, under ? e.y : 0.0);
    o.f.x = under ? 1.0 : 0.0;
    o.pos = under && e.y <= 0.0 ? float4(0, 0, 0, 0) : proj(G a.xyz + P);
    return o;
}
FS(leaf_fs) {
    if (io.f.x > 0.5) return fin(G io, float4(0, 0, 0, TEXL(leaf_t, io.p, 3.3).a * io.v.w * mix(1.0, 0.45, u_day)));
    float4 t = TEX(leaf_t, io.p);
    float a = smoothstep(0.35, 0.65, t.a);
    if (a < 0.01) return F4(0.0);
    float3 N = normalize(io.n), L = normalize(float3(-0.52, -0.66, 0.54));
    float f = N.z < 0.0 ? -1.0 : 1.0;
    N *= f;
    float l = max(dot(N, L), 0.0), thru = max(dot(-N, L), 0.0);
    float3 tint = io.v.rgb, c = tint * (mix(0.16, 0.62, u_day) + mix(1.05, 0.85, u_day) * l) + tint * tint * float3(1.6, 1.0, 0.6) * thru * 1.1;
    c *= 0.55 + 0.75 * t.r;
    c += float3(1.0, 0.72, 0.46) * pow(max(dot(reflect(-L, N), float3(0, 0, 1)), 0.0), 18.0) * 0.13;
    c = mix(c, c * 1.45 + 0.02, t.g * 0.55);
    if (f < 0.0) c = mix(c, F3(dot(c, F3(0.33))), 0.25) * 0.9;
    return fin(G io, float4(min(c * mix(1.0, 1.25, u_day), 1.0) * a, a));
}
FS(leaf_note) { // the message turning in the wind
    float4 c = at_note(io.p);
    float l = dot(io.n, normalize(float3(-0.5, -0.7, 0.5))), l0 = 0.5 / length(float3(-0.5, -0.7, 0.5));
    c.rgb = min(c.rgb * (1.0 + 0.28 * (l - l0)) + float3(0.55, 0.26, 0.09) * c.a * 0.30 * (1.0 - abs(io.n.z)), c.a);
    return inside(G io, c);
}

// ── Lantern ──────────────────────────────────────────────────────────────────

STATIC float3 warm(float t) { return mix(float3(0.58, 0.17, 0.035), float3(1.0, 0.70, 0.33), t); }
STATIC float fibre(float2 q) { return vn(q * float2(0.11, 0.5)) * 0.5 + vn(q * float2(0.62, 0.09) + 7.0) * 0.5; }
VS(lamp_vs) { // a: place, size, light; b: blur, turn, fold
    float4 a = INST(iid * 2u), b = INST(iid * 2u + 1u);
    float2 q = (float2(vid & 1u, vid >> 1) * 2.0 - 1.0) * 3.4;
    float c = cos(b.y), s = sin(b.y);
    V o = V0;
    o.p = q;
    o.f = float4(b.x, b.z, a.z, a.w);
    o.pos = proj(G float3(a.xy + float2(c * q.x - s * q.y, s * q.x + c * q.y) * a.z, 0));
    return o;
}
FS(lamp_fs) {
    float2 q = io.p;
    float4 k = io.f;
    float y = (q.y + 1.18) / 2.2, w = 0.80 * (1.0 - 0.24 * smoothstep(0.25, 1.0, y)) * sqrt(saturate(1.0 - pow(saturate(1.0 - y * 2.6), 2.6))), px = 1.4 / k.z + k.x;
    float body = smoothstep(px, -px, abs(q.x) - w) * smoothstep(-px, px, y * 2.2) * smoothstep(px, -px, (y - 1.0) * 2.2);
    float t = exp(-(1.0 - y) * 1.75), v = clamp(q.x / max(w, 0.05), -1.0, 1.0), fold = 0.90 + 0.10 * cos(asin(v) * 7.0 + k.y);
    float3 c = warm(t * t * 0.9 + 0.1 * t) * (mix(0.20, 0.62, u_day) + mix(1.05, 0.62, u_day) * t) * fold * (0.80 + 0.20 * sqrt(1.0 - v * v));
    c = mix(c, c + float3(0.30, 0.34, 0.30) * (1.0 - t * 0.6), u_day);
    c += float3(1.0, 0.90, 0.66) * exp(-pow((y - 0.97) * 13.0, 2.0) - v * v * 2.5) * 0.95;
    float halo = exp(-length(q * float2(1.0, 0.85) - float2(0.0, 0.35)) * 1.55) * 0.20 * smoothstep(3.4, 1.8, length(q));
    float ha = halo * (1.0 - body * 0.6);
    return fin(G io, float4((min(c, 1.0) * body + float3(1.0, mix(0.46, 0.62, u_day), mix(0.14, 0.26, u_day)) * ha) * k.w, body * min(k.w * 1.6, 1.0) + u_day * ha * k.w));
}
FS(lamp_box) { // k2: the flame: x, how much, how wide
    float2 p = io.p, l = p - u_box.xy;
    float4 c = at_box(p), fire = d_k[2];
    float e = plate(p, u_box, u_box_r), in_ = smoothstep(1.0, -1.0, e), dx = (p.x - fire.x) / fire.z, up = (u_box.w - l.y) / u_box.w;
    float g = fire.y * (exp(-dx * dx) * 0.80 + 0.16) * exp(-up * 1.05), f = 0.80 + 0.40 * fibre(l), ink = ink_of(G c);
    float3 paper = warm(min(g * g * 1.1, 1.0)) * g * 0.72 * f;
    if (u_paper > 0.5) c.rgb = mix(c.rgb, c.rgb * mix(F3(1.0), float3(1.0, 0.78, 0.48), saturate(g * 1.1 * f)), in_ * (1.0 - ink));
    else c.rgb += paper * in_ * (1.0 - ink) * u_veil;
    c.rgb += float3(1.0, 0.52, 0.18) * smoothstep(1.3, 0.2, abs(e + 0.6)) * (0.10 + 0.55 * g) * u_veil * c.a * step(0.001, fire.y);
    c.rgb = min(c.rgb, max(c.a, 0.0));
    return inside(G io, c);
}
FS(lamp_halo) {
    float e = max(plate(io.p - u_drop.xy, u_box, u_box_r), 0.0), dx = (io.p.x - u_drop.x - d_k[2].x) / (d_k[2].z * 1.5);
    float a = d_k[2].y * (exp(-e / 16.0) * 0.16 + exp(-e / 70.0) * 0.11) * (0.30 + 0.70 * exp(-dx * dx));
    return fin(G io, float4(float3(1.0, mix(0.44, 0.60, u_day), mix(0.13, 0.22, u_day)) * a, u_day * a));
}
FS(lamp_note) { // k0: place, turn, how much of the bubble is there; k2: flame, how far the paper has filled out, flicker
    float2 l = io.p - d_k[0].xy, H = u_mail.zw * 0.5;
    float c0 = cos(d_k[0].z), s0 = sin(d_k[0].z);
    l = float2(c0 * l.x + s0 * l.y, -s0 * l.x + c0 * l.y);
    if (abs(l.x) > H.x + 190.0 || abs(l.y) > H.y + 200.0) return F4(0.0);
    float g = d_k[2].y, top = -H.y - 7.0 * g, foot = H.y + 38.0 * g, y = saturate((l.y - top) / (foot - top)), w = 1.0 + g * (0.030 * sin(y * 2.6 + 0.3) - 0.115 * y * y);
    float2 q = float2(l.x / w, l.y - (top + foot) * 0.5), E = float2(H.x, (foot - top) * 0.5);
    float r = min(mix(u_mail_r, mix(20.0, 6.0, smoothstep(0.55, 1.0, y)), g), min(E.x, E.y));
    float2 e = abs(q) - E + r;
    float dd = length(max(e, 0.0)) + min(max(e.x, e.y), 0.0) - r, in_ = smoothstep(0.7, -0.7, dd);
    float2 at = float2(l.x / mix(1.0, w, 0.5), l.y) + u_mail.xy + H;
    float4 word = at_word(at), plain = at_note(l + u_mail.xy + H);
    float v = q.x / E.x, t = exp(-(1.0 - y) * mix(1.4, 2.1, g)), fire = d_k[2].x * d_k[2].z;
    float3 col = u_fill.rgb;
    float k = fire * (0.20 + 0.86 * t) * (0.72 + 0.28 * exp(-v * v * 2.0));
    float3 lit = warm(t * t * 0.95) * 1.02;
    lit = mix(lit, lit * 0.55 + float3(0.45, 0.40, 0.30), u_paper);
    col = mix(col, lit, saturate(k)) * (1.0 + 0.28 * (fibre(l * 0.8) - 0.5) * g);
    col *= 1.0 - 0.10 * g * (0.5 + 0.5 * cos(asin(clamp(v, -1.0, 1.0)) * 13.0));
    col += float3(1.0, 0.88, 0.60) * fire * g * exp(-pow((l.y - foot + 3.0) / 5.0, 2.0)) * (0.35 + 0.65 * exp(-v * v * 9.0)) * 0.9;
    col += float3(1.0, 0.62, 0.26) * fire * g * exp(-pow((l.y - foot + 2.0) / 20.0, 2.0) - v * v * 16.0) * 0.55;
    col = min(col, 1.0) * (1.0 - word.a) + word.rgb;
    float D2 = max(dd, 0.0);
    float ha = fire * (exp(-D2 / 15.0) * 0.20 + exp(-D2 / 62.0) * 0.15) * (0.55 + 0.45 * y) * (1.0 - in_) * smoothstep(190.0, 110.0, D2);
    float4 o = float4(col * in_ + float3(1.0, 0.44, 0.13) * ha, in_ + u_day * ha);
    return inside(G io, mix(plain, o, saturate(max(fire, g) * 3.0)));
}

#if !defined(__METAL_VERSION__) && !defined(HLSL)
void main() {
#ifdef VERTEX
    V o = MAIN(uint(gl_VertexID), uint(gl_InstanceID));
    v_p = o.p;
    v_v = o.v;
    v_n = o.n;
    v_f = o.f;
    gl_Position = o.pos;
#else
    o_color = MAIN(V(vec4(gl_FragCoord.x, d_x.y - gl_FragCoord.y, 0.0, 1.0), v_p, v_v, v_n, v_f)); // d_x.y: the target's height
#endif
}
#endif
