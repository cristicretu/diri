// The one shader of the Linux (GLES 3) and Windows (Direct3D 11) windows: shader.metal's quads,
// kind for kind, in the words both languages share. HLSL is defined when fxc reads it; VERTEX picks
// the stage for GLSL.

#ifdef HLSL
#define HAS_SKINS // fxc builds it once, ahead of time; GL builds the skins only when one is on (plat_gl.c)
#define STATIC static
#define TEX(t, uv) t.SampleLevel(t##_s, uv, 0)
#define fract frac
#define OUT(T, n, i) T n : TEXCOORD##i
#else
precision highp float;
precision highp int;
#define float2 vec2
#define float3 vec3
#define float4 vec4
#define STATIC
#define lerp mix
#define saturate(x) clamp(x, 0.0, 1.0)
#define fmod mod
#define atan2 atan
#define TEX(t, uv) texture(t, uv)
#endif

#ifdef HLSL
cbuffer U : register(b0) {
    float2 viewport; float scale; float img_k; // img_k: image uvs are of a 4096 atlas; the texture starts smaller
    float4 cut; // where a blur takes over (plat_blur.h): from y down, over a height; from y up, over a height
    float2 origin; // the point at the top left
};
struct Quad {
    float4 rect : TEXCOORD0; float4 color : TEXCOORD1; float4 border : TEXCOORD2; float4 shape : TEXCOORD3;
    float4 uv : TEXCOORD4; float4 clip : TEXCOORD5; float4 fade : TEXCOORD6; uint vid : SV_VertexID;
};
struct V {
    float4 pos : SV_Position;
    float4 at : TEXCOORD0;     // from the quad's centre, on screen
    float4 uv : TEXCOORD1;     // uv, half size
    nointerpolation float4 color : TEXCOORD2;
    nointerpolation float4 border : TEXCOORD3;
    nointerpolation float4 shape : TEXCOORD4;
    nointerpolation float4 clip : TEXCOORD5;
    nointerpolation float4 fade : TEXCOORD6;
    nointerpolation float4 uv_bounds : TEXCOORD7;
};
#else
uniform vec4 u_view; // width, height, scale, and img_k: image uvs are of a 4096 atlas; the texture starts smaller
#define viewport u_view.xy
#define scale u_view.z
#define img_k u_view.w
uniform vec4 u_cut; // where a blur takes over (plat_blur.h): from y down, over a height; from y up, over a height
uniform vec4 u_origin; // xy: the point at the top left
#define cut u_cut
#define origin u_origin.xy
#ifdef VERTEX
#define VARY out
layout(location = 0) in vec4 a_rect;
layout(location = 1) in vec4 a_color;
layout(location = 2) in vec4 a_border;
layout(location = 3) in vec4 a_shape;
layout(location = 4) in vec4 a_uv;
layout(location = 5) in vec4 a_clip;
layout(location = 6) in vec4 a_fade;
#else
#define VARY in
uniform sampler2D atlas;
uniform sampler2D images;
#ifdef HAS_MEDIA
uniform sampler2D video; // gfx_picture
uniform sampler2D whole;
#endif
out vec4 o_color;
#endif
VARY vec4 v_at;
VARY vec4 v_uv;
flat VARY vec4 v_color;
flat VARY vec4 v_border;
flat VARY vec4 v_shape;
flat VARY vec4 v_clip;
flat VARY vec4 v_fade;
flat VARY vec4 v_uv_bounds;
#endif

#if defined(HLSL) || defined(VERTEX)
// shape: corner radius, border width, blur, kind. Glyphs and images sit on whole pixels; the rest
// gets room for its soft edge.
STATIC float2 corner_at(float4 rect, float4 shape, float2 c) {
    bool beam = shape.w > 12.5 && shape.w < 13.5; // padded by its glow like a shadow
    bool seg = shape.w > 21.5 && shape.w < 22.5; // a piece of a line, padded like a rect
    bool soft_mask = shape.w > 24.5 && shape.w < 25.5; // streaming Soft Mask glyph
    bool ring_sdf = shape.w > 26.5 && shape.w < 27.5; // analytical radial launch ring
    bool skin_quad = shape.w > 32.5 && shape.w < 37.5; // OS skin materials (skin.odin)
    if (skin_quad) {
        float pad = (shape.w > 35.5 && shape.w < 36.5) ? max(shape.z + 1.5, 1.5) : 1.5;
        return rect.xy - pad + c * (rect.zw + pad * 2.0);
    }
    if (soft_mask) {
        float2 base = floor(rect.xy * scale + 0.502) / scale;
        float pad = shape.z > 0.05 ? ceil(shape.z * 1.15) : 0.0;
        return base - pad + c * (rect.zw + pad * 2.0);
    }
    if (shape.w > 25.5 && shape.w < 26.5) { // a glyph at a message's moving cut: room for its smear
        float2 pad = float2(3.0, ceil(shape.z) + 1.0);
        return floor(rect.xy * scale + 0.502) / scale - pad + c * (rect.zw + pad * 2.0);
    }
    if (shape.w > 1.2 && shape.w < 1.3) { // a glyph turned by shape.x radians around its middle
        float2 o = (c - 0.5) * rect.zw;
        float sn = sin(shape.x), cs = cos(shape.x);
        return rect.xy + rect.zw * 0.5 + float2(o.x * cs - o.y * sn, o.x * sn + o.y * cs);
    }
    if (((shape.w > 0.5 && shape.w < 1.5) || shape.w > 2.5) && !beam && !seg && !ring_sdf)
        return floor(rect.xy * scale + 0.502) / scale + c * rect.zw;
    float pad = (shape.w > 1.5 && !seg && !ring_sdf) ? shape.z * 2.5 + 2.0 : 1.0;
    return rect.xy - pad + c * (rect.zw + pad * 2.0);
}
STATIC float2 uv_at(float4 rect, float4 shape, float4 uvq, float2 c) {
    if (shape.w > 24.5 && shape.w < 25.5) {
        float pad = shape.z > 0.05 ? ceil(shape.z * 1.15) : 0.0;
        float2 duv = (uvq.zw - uvq.xy) / max(rect.zw, float2(1e-3, 1e-3));
        return lerp(uvq.xy - pad * duv, uvq.zw + pad * duv, c);
    }
    if (shape.w > 25.5 && shape.w < 26.5) {
        float2 pad = float2(3.0, ceil(shape.z) + 1.0);
        float2 duv = (uvq.zw - uvq.xy) / max(rect.zw, float2(1e-3, 1e-3));
        return lerp(uvq.xy - pad * duv, uvq.zw + pad * duv, c);
    }
    return lerp(uvq.xy, uvq.zw, c);
}
#ifdef HLSL
V vs_main(Quad q) {
    float2 c = float2(q.vid & 1, q.vid >> 1);
    float2 p = corner_at(q.rect, q.shape, c);
    V o;
    float2 v = (p - origin) / viewport;
    o.pos = float4(v.x * 2.0 - 1.0, 1.0 - v.y * 2.0, 0.0, 1.0);
    o.at = float4(p - q.rect.xy - q.rect.zw * 0.5, p);
    o.uv = float4(uv_at(q.rect, q.shape, q.uv, c), q.rect.zw * 0.5);
    o.color = q.color; o.border = q.border; o.shape = q.shape; o.clip = q.clip; o.fade = q.fade;
    o.uv_bounds = float4(min(q.uv.xy, q.uv.zw), max(q.uv.xy, q.uv.zw));
    return o;
}
#else
void main() {
    vec2 c = vec2(gl_VertexID & 1, gl_VertexID >> 1);
    vec2 p = corner_at(a_rect, a_shape, c);
    vec2 v = (p - origin) / viewport;
    gl_Position = vec4(v.x * 2.0 - 1.0, 1.0 - v.y * 2.0, 0.0, 1.0);
    v_at = vec4(p - a_rect.xy - a_rect.zw * 0.5, p);
    v_uv = vec4(uv_at(a_rect, a_shape, a_uv, c), a_rect.zw * 0.5);
    v_color = a_color; v_border = a_border; v_shape = a_shape; v_clip = a_clip; v_fade = a_fade;
    v_uv_bounds = vec4(min(a_uv.xy, a_uv.zw), max(a_uv.xy, a_uv.zw));
}
#endif
#endif

#if defined(HLSL) || !defined(VERTEX)
#ifdef HLSL
Texture2D atlas : register(t0);
Texture2D images : register(t1);
SamplerState atlas_s : register(s0);
SamplerState images_s : register(s1);
#endif

STATIC float box(float2 p, float2 b, float r) { // Inigo Quilez's rounded box distance
    float rr = min(r, min(b.x, b.y));
    float2 q = abs(p) - b + float2(rr, rr);
    return min(max(q.x, q.y), 0.0) + length(max(q, float2(0.0, 0.0))) - rr;
}
STATIC float erf1(float x) { // Abramowitz & Stegun
    float a = abs(x), t = 1.0 / (1.0 + 0.3275911 * a);
    float y = 1.0 - (((((1.061405429 * t - 1.453152027) * t) + 1.421413741) * t - 0.284496736) * t + 0.254829592) * t * exp(-a * a);
    return x < 0.0 ? -y : y;
}
STATIC float3 oklab_lin(float L, float a, float b) {
    float l = L + 0.3963377774 * a + 0.2158037573 * b, m = L - 0.1055613458 * a - 0.0638541728 * b, s = L - 0.0894841775 * a - 1.2914855480 * b;
    l = l * l * l; m = m * m * m; s = s * s * s;
    return float3(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s, -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s, -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s);
}
STATIC bool in_srgb(float3 v) { return min(v.x, min(v.y, v.z)) >= -0.0005 && max(v.x, max(v.y, v.z)) <= 1.0005; }
STATIC float gamma1(float v) { return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1.0 / 2.4) - 0.055; }
STATIC float3 oklch(float L, float C, float h) { // less chroma until sRGB can show it
    float ca = cos(h), sa = sin(h), lo = 0.0, hi = C;
    float3 v = oklab_lin(L, C * ca, C * sa);
    if (!in_srgb(v)) {
        for (int i = 0; i < 10; i++) {
            float mid = (lo + hi) * 0.5;
            if (in_srgb(oklab_lin(L, mid * ca, mid * sa))) lo = mid; else hi = mid;
        }
        v = oklab_lin(L, lo * ca, lo * sa);
    }
    v = saturate(v);
    return float3(gamma1(v.x), gamma1(v.y), gamma1(v.z));
}

#define BEAM_ERF erf1
// ── Goal beam (goal_beam.odin) ─────────────────────────────────────────────
// border-beam 1.6.0 (https://github.com/Jakubantalik/Libraries.dev, MIT, Copyright (c) 2026 Jakub
// Antalik; docs/third-party/border-beam.txt): the rotate family's "colorful" md and sm beams, from
// BorderBeamKit's beamRotateLayer and beam-spec.json. Colour blobs fixed to the box, seen through a
// conic window that turns; a white (dark theme) or black (light) conic highlight on the stroke; the
// CSS filter hue-rotate -> brightness -> saturate as W3C feColorMatrix maths.
STATIC float beam_mask_md(float t, float dark) {
    float v = 0.0;
    if (t > 0.0) v = lerp(0.0, 0.0, saturate((t - 0.0) / 0.3));
    if (t > 0.3) v = lerp(0.0, 0.1, saturate((t - 0.3) / 0.06));
    if (t > 0.36) v = lerp(0.1, 0.35, saturate((t - 0.36) / 0.08));
    if (t > 0.44) v = lerp(0.35, 1.0, saturate((t - 0.44) / 0.08));
    if (t > 0.52) v = lerp(1.0, 1.0, saturate((t - 0.52) / 0.28));
    if (t > 0.8) v = lerp(1.0, 0.35, saturate((t - 0.8) / 0.06));
    if (t > 0.86) v = lerp(0.35, 0.1, saturate((t - 0.86) / 0.06));
    if (t > 0.92) v = lerp(0.1, 0.0, saturate((t - 0.92) / 0.03));
    if (t > 0.95) v = lerp(0.0, 0.0, saturate((t - 0.95) / 0.05));
    return v;
}
STATIC float beam_mask_sm(float t, float dark) {
    float v = 0.0;
    if (t > 0.0) v = lerp(0.0, 0.0, saturate((t - 0.0) / 0.22));
    if (t > 0.22) v = lerp(0.0, 0.12, saturate((t - 0.22) / 0.06));
    if (t > 0.28) v = lerp(0.12, 0.4, saturate((t - 0.28) / 0.08));
    if (t > 0.36) v = lerp(0.4, 1.0, saturate((t - 0.36) / 0.1));
    if (t > 0.46) v = lerp(1.0, 1.0, saturate((t - 0.46) / 0.36));
    if (t > 0.82) v = lerp(1.0, 0.4, saturate((t - 0.82) / 0.06));
    if (t > 0.88) v = lerp(0.4, 0.12, saturate((t - 0.88) / 0.06));
    if (t > 0.94) v = lerp(0.12, 0.0, saturate((t - 0.94) / 0.03));
    if (t > 0.97) v = lerp(0.0, 0.0, saturate((t - 0.97) / 0.03));
    return v;
}
STATIC float beam_white(float t, float dark) {
    float v = 0.0;
    if (t > 0.54) v = lerp(0.0, lerp(0.08, 0.1, dark), saturate((t - 0.54) / 0.03));
    if (t > 0.57) v = lerp(lerp(0.08, 0.1, dark), lerp(0.2, 0.3, dark), saturate((t - 0.57) / 0.03));
    if (t > 0.6) v = lerp(lerp(0.2, 0.3, dark), lerp(0.4, 0.6, dark), saturate((t - 0.6) / 0.03));
    if (t > 0.63) v = lerp(lerp(0.4, 0.6, dark), lerp(0.55, 0.75, dark), saturate((t - 0.63) / 0.03));
    if (t > 0.66) v = lerp(lerp(0.55, 0.75, dark), lerp(0.4, 0.6, dark), saturate((t - 0.66) / 0.03));
    if (t > 0.69) v = lerp(lerp(0.4, 0.6, dark), lerp(0.2, 0.3, dark), saturate((t - 0.69) / 0.03));
    if (t > 0.72) v = lerp(lerp(0.2, 0.3, dark), lerp(0.08, 0.1, dark), saturate((t - 0.72) / 0.03));
    if (t > 0.75) v = lerp(lerp(0.08, 0.1, dark), 0.0, saturate((t - 0.75) / 0.03));
    return v;
}
STATIC float beam_bloom(float t, float dark) {
    float v = 0.0;
    if (t > 0.58) v = lerp(0.0, lerp(0.02, 0.03, dark), saturate((t - 0.58) / 0.04));
    if (t > 0.62) v = lerp(lerp(0.02, 0.03, dark), 0.08, saturate((t - 0.62) / 0.03));
    if (t > 0.65) v = lerp(0.08, 0.2, saturate((t - 0.65) / 0.02));
    if (t > 0.67) v = lerp(0.2, lerp(0.4, 0.45, dark), saturate((t - 0.67) / 0.02));
    if (t > 0.69) v = lerp(lerp(0.4, 0.45, dark), lerp(0.6, 0.85, dark), saturate((t - 0.69) / 0.01));
    if (t > 0.7) v = lerp(lerp(0.6, 0.85, dark), lerp(0.6, 0.85, dark), saturate((t - 0.7) / 0.005));
    if (t > 0.705) v = lerp(lerp(0.6, 0.85, dark), lerp(0.4, 0.45, dark), saturate((t - 0.705) / 0.01));
    if (t > 0.715) v = lerp(lerp(0.4, 0.45, dark), 0.2, saturate((t - 0.715) / 0.015));
    if (t > 0.73) v = lerp(0.2, 0.08, saturate((t - 0.73) / 0.02));
    if (t > 0.75) v = lerp(0.08, lerp(0.02, 0.03, dark), saturate((t - 0.75) / 0.03));
    if (t > 0.78) v = lerp(lerp(0.02, 0.03, dark), 0.0, saturate((t - 0.78) / 0.04));
    return v;
}
STATIC float4 beam_blob(float4 acc, float2 p, float2 size, float rx, float ry, float cx, float cy, float3 c, float a) {
    float al = a * saturate(1.0 - length((p - float2(cx, cy) * size) / float2(max(rx, 0.001), max(ry, 0.001))));
    return float4(c * al, al) + acc * (1.0 - al);
}
STATIC float3 beam_filter(float3 rgb, float hue_deg, float bright, float sat) {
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
STATIC float beam_sdf(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + float2(r, r);
    return length(max(q, float2(0.0, 0.0))) + min(max(q.x, q.y), 0.0) - r;
}
// One layer, premultiplied, before its opacity. layer: 0 stroke ring, 1 inner glow, 2 bloom.
// local = from the box centre; angle = turn 0..1; hue in degrees.
STATIC float4 beam_layer(float2 local, float2 half_size, float radius, float bw, float layer, float dark, float sm,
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

// The breath (approval_breath.odin): shader.metal's kind 20, line for line.
STATIC float3 breath_hue(int i) { // the welcome wave's "colorful" palette
    if (i == 0) return float3(1.0, 0.788, 0.082);
    if (i == 1) return float3(0.494, 0.769, 1.0);
    if (i == 2) return float3(0.706, 0.157, 0.902);
    if (i == 3) return float3(0.922, 0.392, 0.627);
    if (i == 4) return float3(1.0, 0.690, 0.478);
    if (i == 5) return float3(0.604, 0.627, 1.0);
    return float3(0.498, 0.851, 0.933);
}
STATIC float4 breath(float2 p, float2 half_size, float2 uv, float4 color, float4 border, float4 shape, float2 pixel) {
    float m = shape.z;
    float2 hb = max(half_size - float2(m, m), float2(1.0, 1.0));
    float d = box(p, hb, shape.x);
    if (d > m || d < -shape.y * 4.0) return float4(0.0, 0.0, 0.0, 0.0);
    float t = uv.x, dark = uv.y;
#ifdef HLSL
    float ang = atan2(p.y / hb.y, p.x / hb.x);
#else
    float ang = atan(p.y / hb.y, p.x / hb.x);
#endif
    float lump = 0.5 + 0.5 * sin(ang * 2.0 + t * 0.31) * cos(ang * 3.0 - t * 0.19 + 1.3);
    float thick = shape.y * (0.55 + 0.9 * lump);
    float split = 0.35 + 0.9 * lump;
    float3 dd = float3(d + split, d, d - split);
    float3 inside = float3(1.0, 1.0, 1.0) - smoothstep(float3(-0.6, -0.6, -0.6), float3(0.6, 0.6, 0.6), dd);
    float3 k = max(-dd, float3(0.0, 0.0, 0.0)) / thick;
    float3 band = exp(-k * k) * inside * (0.55 + 0.45 * lump);
    float3 ho = max(dd, float3(0.0, 0.0, 0.0)) / (m * 0.45);
    float3 halo = exp(-ho * ho) * (float3(1.0, 1.0, 1.0) - inside) * 0.2;
    float hair = (1.0 - smoothstep(0.4, 1.3, abs(d + 0.6))) * (0.3 + 0.35 * lump);
    float3 light = (band + halo + float3(hair, hair, hair)) * color.a;
    float q = length(p - border.xy) / max(border.z, 1.0);
    light = light * (0.03 + 0.97 * exp(-q * q));
    float xa = ang * 0.15915494 + 0.5 + t * 0.025;
    float x = (xa - floor(xa)) * 7.0;
    int i = int(min(floor(x), 6.0));
    float f = x - floor(x);
    float3 hue = lerp(breath_hue(i), breath_hue(i == 6 ? 0 : i + 1), f * f * (3.0 - 2.0 * f));
    float3 col = lerp(color.rgb, hue, 0.35);
    col = lerp(col, float3(1.0, 1.0, 1.0), hair / max(band.y + halo.y + hair, 1e-3) * 0.5 * dark);
    float peak = lerp(0.22, 0.3, dark);
    float3 rgb = col * light * peak;
    float lum = (light.x + light.y + light.z) * (1.0 / 3.0) * peak;
    float a = saturate(lum * lerp(1.0, 0.3, dark));
    float nd = dot(pixel, float2(0.06711056, 0.00583715));
    float n1 = 52.9829189 * (nd - floor(nd));
    float n = (n1 - floor(n1)) - 0.5;
    rgb = max(rgb + float3(n, n, n) * (1.5 / 255.0) * step(0.002, lum), float3(0.0, 0.0, 0.0));
    return float4(rgb, a);
}

// A state edge (state_edge.odin): shader.metal's kind 21, line for line.
STATIC float edge_s(float2 p, float2 b, float r) {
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
STATIC float edge_dot_level(float k, float n, float head) {
    float lit = 0.0;
    for (int j = 0; j < 2; j++) {
        float x = head + float(j) * n * 0.5 - k;
        x -= n * floor(x / n);
        if (x > n - 1.0) lit = max(lit, x - (n - 1.0));
        else if (x < 7.0) { float u = 1.0 - x / 7.0; lit = max(lit, u * u); }
    }
    return 0.22 + 0.78 * lit;
}
STATIC float4 state_edge(float2 p, float2 half_size, float2 uv, float4 color, float4 border, float4 shape, float2 pixel) {
    float4 none = float4(0.0, 0.0, 0.0, 0.0);
    float m = shape.z;
    float2 hb = max(half_size - float2(m, m), float2(1.0, 1.0));
    float rr = min(shape.x, min(hb.x, hb.y));
    float d = box(p, hb, rr);
    if (d > m || d < -m) return none;
    float per = 4.0 * (hb.x - rr) + 4.0 * (hb.y - rr) + 6.28318531 * rr;
    float s = edge_s(p, hb, rr);
    float dark = uv.x;
    if (border.x < 0.5) {
        float n = max(floor(per / max(border.z, 1.0) + 0.5), 6.0);
        float gap = per / n;
        float kf = floor(s / gap + 0.5);
        float dist = length(float2(s - kf * gap, d + shape.y));
        float rad = border.w;
        float cov = 1.0 - smoothstep(rad - 0.55, rad + 0.55, dist);
        float k = kf - n * floor(kf / n);
        float lit = uv.y > 0.5 ? 0.62 : edge_dot_level(k, n, border.y);
        float a = cov * lit * color.a;
        return float4(color.rgb * a, a);
    }
    float ring = 1.0 - smoothstep(0.25, 1.0, abs(d + 0.6));
    float ho = max(d, 0.0) / (m * 0.45);
    float halo = exp(-ho * ho) * 0.3 * smoothstep(-0.5, 0.5, d);
    float hi = max(-d, 0.0) / (m * 0.25);
    float inner = exp(-hi * hi) * 0.1;
    float rest = ring * 0.65 + halo + inner;
    float pr = saturate(border.y);
    float lit = rest;
    float spot = 0.0;
    if (pr < 1.0) {
        float ex = hb.x - rr, ey = hb.y - rr, qa = 1.57079633 * rr;
        float dl = abs(s - (3.0 * ex + 3.0 * qa + 3.0 * ey));
        dl = min(dl, per - dl);
        float e = pr * pr * (3.0 - 2.0 * pr);
        float behind = e * (per * 0.5 + 48.0) - dl;
        spot = exp(-(behind / 16.0) * (behind / 16.0));
        lit = rest * smoothstep(-6.0, 28.0, behind) + spot * (ring * 0.9 + halo * 1.8 + inner * 2.5);
    }
    lit = lit * color.a;
    if (lit < 0.002) return none;
    float3 col = lerp(color.rgb, float3(1.0, 1.0, 1.0), spot * 0.55 * dark);
    float a = saturate(lit * lerp(1.0, 0.45, dark));
    float nd = dot(pixel, float2(0.06711056, 0.00583715));
    float n1 = 52.9829189 * (nd - floor(nd));
    float nz = (n1 - floor(n1)) - 0.5;
    float3 rgb = max(col * lit * lerp(0.9, 0.75, dark) + float3(nz, nz, nz) * (1.5 / 255.0), float3(0.0, 0.0, 0.0));
    return float4(rgb, a);
}

// Built only with HAS_VOICE (platform.odin): GL compiles all of this at startup, 0.8 MB for what never shows without it.
#ifdef HAS_VOICE
// Kind 31, line for line: the composer's edge while you dictate (composer_voice_rim.odin). border = the last 16 levels
// of the voice, newest first, five bits each, four to a number; uv.x = where it comes in, as a fraction of
// the way round (edge_s), plus 2 for the fill of what swells out of the box; uv.y = how far into the next
// level, in 255ths, plus how far the edge has closed on the text; border_width = the swell in points at
// full level; shadow_blur = the quad's room outside the box; color = the text's ink, or the box's fill.
STATIC float voice_level(float4 h, float k) {
    k = clamp(k, 0.0, 15.0);
    float v = k < 4.0 ? h.x : k < 8.0 ? h.y : k < 12.0 ? h.z : h.w;
    float j = k - 4.0 * floor(k / 4.0);
    v = floor(floor(v + 0.5) / (j < 0.5 ? 1.0 : j < 1.5 ? 32.0 : j < 2.5 ? 1024.0 : 32768.0));
    return (v - 32.0 * floor(v / 32.0)) / 31.0;
}
STATIC float4 voice_rim(float2 p, float2 half_size, float2 uv, float4 color, float4 h, float radius, float swell, float m) {
    float4 none = float4(0.0, 0.0, 0.0, 0.0);
    float2 hb = max(half_size - float2(m, m), float2(1.0, 1.0));
    float rr = min(radius, min(hb.x, hb.y));
    float d = box(p, hb, rr);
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
#endif

// OS skins (kinds 33 to 37) are built only with HAS_SKINS: llvmpipe keeps ~3 MB for them, so the
// default GL program leaves them out and plat_gl.c builds a second one the first time a skin draws.
#ifdef HAS_SKINS
// ── Blades (skin_blades.odin, kind 37) ───────────────────────────────────────
// The console dashboard look: a coloured panel between silver blades. The same text is in shader.metal
// and quad.shader. Every colour comes from the skin's palette through `color` and `border`.
//   uv.x = 0 panel, 1 blades on the left, 2 blade on the right, 3 selected row, 4 framed box,
//          5 button, 6 text field, 7 progress, 8 round button. px = one pixel, in points.
STATIC float blades_box(float2 p, float2 b, float r) {
    r = min(r, min(b.x, b.y));
    float2 q = abs(p) - b + float2(r, r);
    return min(max(q.x, q.y), 0.0) + length(max(q, float2(0.0, 0.0))) - r;
}
// Inside a corner of radius r: x and y are how far past the corner's centre the point is.
STATIC float blades_corner(float x, float y, float r) {
    return length(max(float2(x, y), float2(0.0, 0.0))) + min(max(x, y), 0.0) - r;
}
STATIC float blades_in(float d, float px) { return saturate(0.5 - d / px); }
STATIC float blades_band(float d, float a, float b, float px) { return blades_in(a - d, px) * blades_in(d - b, px); }
// How far a blade's edge bows out at height y: furthest a little above the middle.
STATIC float blades_bow(float y, float h, float bulge) {
    float t = (y / max(h, 1.0) - 0.47) / 0.53;
    return bulge * (1.0 - t * t);
}
STATIC float3 blades_dull(float3 c) {
    float l = dot(c, float3(0.299, 0.587, 0.114));
    return lerp(c, float3(l, l, l), 0.36);
}
STATIC float blades_arc(float r, float at, float w) { return smoothstep(at - w, at, r) * (1.0 - smoothstep(at, at + w * 0.10, r)); }

STATIC float4 blades(float2 local, float2 hs, float2 uv, float4 color, float4 border, float3 shape, float px) {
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
        float3 c = lerp(color.rgb, dull, saturate(1.0 - smoothstep(0.0, 0.42, v) + smoothstep(0.68, 1.0, v)));
        float2 a = float2((n.x - 0.12) / 0.17, (v - 0.44) / 0.27);
        float2 b = float2((n.x - 0.56) / 0.21, (v - 0.40) / 0.23);
        float2 d = float2((n.x - 0.92) / 0.15, (v - 0.27) / 0.20);
        float glow = saturate(exp(-dot(a, a)) + 0.8 * exp(-dot(b, b)) + 0.8 * exp(-dot(d, d)));
        c = lerp(c * 0.95, color.rgb * 1.06, 0.75 * glow); // no brighter: white words lie on it, and need 3 to 1
        // Wide light sweeps, sharp on their outer side.
        float r1 = length(float2(p.x - 0.62 * sz.x, p.y - 1.30 * sz.y)) / max(sz.y, 1.0);
        float r2 = length(float2(p.x - 0.18 * sz.x, p.y + 0.55 * sz.y)) / max(sz.y, 1.0);
        float sweep = 0.09 * blades_arc(r1, 1.34, 0.20) + 0.06 * blades_arc(r1, 1.52, 0.14) + 0.05 * blades_arc(r1, 0.96, 0.30)
                    - 0.07 * blades_arc(r2, 1.28, 0.26) - 0.05 * blades_arc(r2, 0.98, 0.22);
        c *= 1.0 + sweep;
        float side = n.x * 2.0 - 1.0;
        if (hh > 0.5) {
            float hd = blades_corner(14.0 - e, p.y - (hh - 14.0), 14.0);
            float3 top = lerp(dull, border.rgb, 0.12) * (1.0 - 0.16 * side * side);
            float3 hc = lerp(top, border.rgb, saturate(p.y / hh)) * (1.0 + sweep * 1.6);
            c = lerp(c, lerp(color.rgb, white, 0.20), 0.75 * blades_band(hd, 0.0, 1.25, px));
            c = lerp(c, hc, blades_in(hd, px));
            c = lerp(c, border.rgb * 0.88, 0.85 * blades_band(hd, -1.0, 0.0, px));
        }
        if (fh > 0.5) {
            float fd = blades_corner(20.0 - e, (sz.y - fh + 20.0) - p.y, 20.0);
            float t = saturate((p.y - (sz.y - fh)) / fh);
            float3 fc = lerp(border.rgb * 1.10, lerp(border.rgb, dull, 0.55), t);
            fc = lerp(fc, border.rgb * 0.62, 0.85 * exp(min(fd, 0.0) / 2.6));
            c = lerp(c, lerp(color.rgb, white, 0.26), 0.7 * blades_band(fd, 0.0, 1.25, px));
            c = lerp(c, fc, blades_in(fd, px));
        }
        c = lerp(c, border.rgb * 0.42, 0.78 * exp(-max(e, 0.0) / 4.5));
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
        float3 silver = lerp(color.rgb, color.rgb * float3(0.985, 0.915, 0.980), low);
        if (s < 0.0) {
            float3 o = silver * (0.80 + 0.10 * saturate(1.0 + s / 60.0));
            return float4(o * (1.0 - 0.70 * exp(s / 6.0)), 1.0) * color.a;
        }
        float k = min(floor(s / w), count - 1.0), f = s - k * w, j = count - 1.0 - k;
        float strip = w - 7.0, y0 = shape.z + j * 11.0, y2 = sz.y * 0.60, y3 = sz.y * 0.755;
        float side = strip - f; // the dark edge every blade has on its right
        float left = lerp(4.0, strip, smoothstep(y2, y3, p.y));
        float d = side;
        if (j < uv.y - 0.5) {
            float tab = blades_corner(left + 7.0 - f, y0 + 7.0 - p.y, 7.0);
            d = max(7.0, min(side, tab)) - length(max(float2(7.0 - side, 7.0 - tab), float2(0.0, 0.0)));
        }
        float3 lit = silver * (1.0 - 0.05 * j) * lerp(0.60, 1.0, smoothstep(0.0, 3.5, f));
        float3 back;
        float fall = exp(-(w - f) / 4.6);
        if (j < 0.5) {
            back = lerp(blades_dull(border.rgb), border.rgb, smoothstep(0.0, 0.35, n.y) * (1.0 - 0.6 * low));
            float gloss = 0.52 * exp(-max(p.y - y0, 0.0) / 38.0) * saturate(1.0 - f / w);
            float lobe = smoothstep(y2 - 34.0, y2 + 6.0, p.y) * (1.0 - smoothstep(y3 - 12.0, y3 + 12.0, p.y)) * (1.0 - smoothstep(7.0, 9.5, f - left));
            back = lerp(back, white, max(gloss, 0.42 * lobe));
            back *= 1.0 - 0.72 * fall;
        } else {
            float g = lerp(0.70, 0.90, smoothstep(y0, y0 + 0.24 * sz.y, p.y));
            back = silver * g * (1.0 - 0.05 * j) * (1.0 - 0.74 * fall);
        }
        float3 c = lerp(lit, back, blades_in(d, px));
        c = lerp(c, lerp(color.rgb, white, 0.75), 0.85 * blades_band(d, 0.0, 1.4, px));
        c = lerp(c, back * 0.42, 0.75 * blades_band(d, -0.9, 0.0, px));
        return float4(saturate(c), 1.0) * (cover * color.a);
    }
    if (mode < 2.5) {
        // The blade on the right, seen from its edge. color = silver, shape.y = bow.
        float s = p.x - (shape.y - blades_bow(p.y, sz.y, shape.y));
        float cover = blades_in(-s, px);
        float3 c = color.rgb * lerp(float3(0.97, 0.97, 0.97), float3(0.955, 0.895, 0.95), smoothstep(0.55, 0.95, n.y));
        c *= lerp(0.80, 1.0, smoothstep(6.0, 16.0, s));
        c = lerp(c, color.rgb * 0.86, blades_band(s, 1.6, 4.6, px));
        c = lerp(c, color.rgb * 0.36, blades_band(s, 4.6, 5.8, px));
        c = lerp(c, color.rgb * 0.22, blades_in(s - 1.6, px));
        return float4(c, 1.0) * (cover * color.a);
    }
    if (mode < 3.5) {
        // Selected row: light across the row with a brighter centre gleam, a dark line and shadow under it.
        // shape.z = the shadow's room below the row; uv.y = strength.
        float h = sz.y - shape.z;
        float peak = saturate(1.0 - abs(n.x - 0.45) / (n.x < 0.45 ? 0.45 : 0.57));
        peak = peak * peak * (3.0 - 2.0 * peak);
        float edge_fade = smoothstep(0.0, 0.04, n.x) * (1.0 - smoothstep(0.92, 1.0, n.x));
        float a = edge_fade * lerp(0.76, 0.98, peak);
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
            c.rgb = lerp(c.rgb, blades_dull(c.rgb), saturate(1.0 - smoothstep(0.0, 0.42, n.y) + smoothstep(0.68, 1.0, n.y)));
            c.rgb = lerp(c.rgb, color.rgb * 1.12, 0.60 * glow);
            float r1 = length(float2(p.x - 0.62 * sz.x, p.y - 1.30 * sz.y)) / max(sz.y, 1.0);
            c.rgb *= 1.0 + 0.08 * blades_arc(r1, 1.34, 0.20) + 0.05 * blades_arc(r1, 0.96, 0.30);
        }
        if (uv.y > 0.5 && p.y < uv.y) c = float4(lerp(c.rgb, blades_dull(border.rgb), 0.16), c.a);
        if (uv.y > 0.5) c.rgb = lerp(c.rgb, border.rgb, 0.30 * blades_band(p.y, uv.y - 1.0, uv.y, px));
        float sh = 0.42 * exp((d + 1.0) / 2.4) * border.a;
        c = float4(lerp(c.rgb, border.rgb, sh), max(c.a, sh));
        c = lerp(c, float4(border.rgb, border.a), blades_in(-1.9 - d, px) * border.a);
        c = lerp(c, float4(lerp(color.rgb, white, 0.35), 0.55 * border.a), blades_in(-0.9 - d, px));
        return float4(c.rgb * c.a, c.a) * cover;
    }
    if (mode < 5.5) {
        // Button: light from above, a light line inside a dark one. uv.y = 0 rest, 1 hover, 2 pressed.
        float t = uv.y > 1.5 ? 1.0 - n.y : n.y;
        float lum = dot(color.rgb, float3(0.299, 0.587, 0.114));
        float light_k = smoothstep(0.20, 0.55, lum);
        float3 c = lerp(lerp(color.rgb, white, lerp(0.16, 0.42, light_k)), color.rgb * lerp(0.88, 0.93, light_k), smoothstep(0.0, 0.95, t));
        c = lerp(c, white, uv.y > 0.5 && uv.y < 1.5 ? lerp(0.10, 0.18, light_k) : 0.0);
        c = lerp(c, white, lerp(0.28, 0.55, light_k) * blades_band(d, -2.1, -1.0, px));
        c = lerp(c, border.rgb, 0.85 * blades_in(-1.0 - d, px));
        return float4(c, 1.0) * (cover * color.a);
    }
    if (mode < 6.5) {
        // Text field: sunk a little. uv.y = 1 when it has the keyboard.
        float lum = dot(color.rgb, float3(0.299, 0.587, 0.114));
        float light_k = smoothstep(0.20, 0.55, lum);
        float3 c = lerp(color.rgb, white, lerp(0.08, 0.55, light_k) * n.y);
        c = lerp(c, border.rgb, 0.34 * exp((d + 1.0) / 2.2) * (1.0 - 0.6 * n.y));
        c = lerp(c, border.rgb, 0.92 * blades_in(-1.9 - d, px));
        c = lerp(c, lerp(color.rgb, white, uv.y > 0.5 ? 1.0 : 0.30), (uv.y > 0.5 ? 1.0 : 0.45) * blades_in(-0.9 - d, px));
        return float4(c, 1.0) * (cover * color.a);
    }
    if (mode < 7.5) {
        // Progress: a rounded tube with a pale part running through it. uv.y = seconds.
        float at = fract(uv.y * 0.55) * 1.5 - 0.25;
        float run = 1.0 - smoothstep(0.0, 0.24, abs(n.x - at));
        float3 c = lerp(border.rgb * 1.35, color.rgb, run * 0.92);
        c = lerp(c, white, 0.30 * (1.0 - smoothstep(0.12, 0.55, n.y)));
        c = lerp(c, border.rgb * 0.8, blades_in(-1.0 - d, px));
        return float4(c, 1.0) * (cover * color.a);
    }
    // Round button: brightest low in the middle, dark rim, a white cap of light. uv.y = 1 when off.
    float2 q = local / max(hs, float2(1.0, 1.0));
    float r = length(q);
    float3 c = lerp(color.rgb * 1.12, color.rgb * 0.62, smoothstep(0.25, 1.0, length(q - float2(0.0, 0.28))));
    float2 cap = float2(q.x / 0.80, (q.y + 0.52) / 0.42);
    c = lerp(c, white, 0.72 * (1.0 - smoothstep(0.35, 1.05, length(cap))));
    c = lerp(c, color.rgb * 0.38, 0.75 * smoothstep(0.86, 1.0, r));
    float grey = dot(c, float3(0.3333, 0.3333, 0.3333));
    c = lerp(c, float3(grey, grey, grey) * 0.4 + 0.42, uv.y);
    return float4(saturate(c), 1.0) * (cover * color.a);
}
// ── end of blades ──
#endif
// A subagent's face: shader.metal's kind 23, line for line.
// hash_u32 and hash_unit of pseudo_random.odin, bit for bit.
STATIC uint hash_u32(uint h) {
    h ^= h >> 16; h *= 0x7feb352du;
    h ^= h >> 15; h *= 0x846ca68bu;
    return h ^ (h >> 16);
}
STATIC float face_hash(float2 p) { // p: a whole-number grid point
    return float(hash_u32(uint(int(p.x)) + hash_u32(uint(int(p.y)))) >> 8) / 16777216.0;
}
STATIC float face_noise(float2 p) {
    float2 i = floor(p), f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    float a = face_hash(i), b = face_hash(i + float2(1.0, 0.0));
    float c = face_hash(i + float2(0.0, 1.0)), d = face_hash(i + float2(1.0, 1.0));
    return lerp(lerp(a, b, u.x), lerp(c, d, u.x), u.y);
}
STATIC float4 face_shade(float2 local, float2 hs, float4 color, float2 uv, float4 border, float dark) {
    // Flat: two tones in a few big warped bands or blobs (picked by the seed), a crisp edge,
    // no lighting. A = color.rgb, B = border.rgb (failed: the crack), state = border.a.
    float r = max(min(hs.x, hs.y), 1.0);
    float2 p = local / r;
    float len = length(p);
    float aa = 1.0 / r;
    float cov = 1.0 - smoothstep(1.0 - aa, 1.0, len);
    if (cov <= 0.0) return float4(0.0, 0.0, 0.0, 0.0);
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
    float3 c = lerp(a3, b3, m);
    if (border.a > 1.5) {
        // Failed: frozen grey with a jagged crack in the error colour, at least a pixel wide.
        float zig = abs(fract(p.x * 4.5 + s * 3.0) - 0.5) * 2.0 - 0.5;
        float y = p.y - p.x * 0.85 - zig * 0.09; // falls left to right: broken, not a chart
        float cw = max(1.1 / r, 0.07);
        float crack = (1.0 - smoothstep(cw, cw + aa, abs(y))) ;
        c = lerp(c, border.rgb, crack);
    }
    float al = color.a * cov;
    return float4(c * al, al);
}

// What was just copied catches the light (copy_sheen.odin): shader.metal's kind 32, line for line.
STATIC float4 copy_sheen(float2 p, float2 hs, float2 uv, float level, float radius, float tail) {
    float s = dot(p, float2(0.9, 0.43589)) - uv.x; // > 0 ahead of its middle
    float u = s / (s > 0.0 ? tail * 0.45 : tail * 0.6);
    float d = box(p, hs, radius);
    float k = exp(-u * u) * level * (radius > 0.0 ? 1.0 - smoothstep(-0.5, 0.5, d) : 1.0);
    if (uv.y > 0.5) return float4(1.0, 1.0, 1.0, 0.2) * 0.07 * k;
    return float4(float3(0.20, 0.27, 0.42), 1.0) * 0.055 * k;
}

#ifdef HAS_SKINS
// ── iOS 6 materials (skin.odin, kinds 33, 34 and 36, uv.x from 20) ──────────
// The same words as the other shader file (shader.metal / plat/quad.shader): change both.
STATIC float ios6_hash(float2 p) {
    float2 q = fract(p * float2(0.1031, 0.1030));
    q += dot(q, q.yx + 33.33);
    return fract((q.x + q.y) * q.x * 7.13);
}
// One set of threads: each `row` is a thread, lighter and darker along its length.
STATIC float ios6_thread(float along, float row) {
    float x = along + ios6_hash(float2(row, 7.0)) * 91.0;
    float i = floor(x), f = x - i;
    f = f * f * (3.0 - 2.0 * f);
    return lerp(ios6_hash(float2(i, row)), ios6_hash(float2(i + 1.0, row)), f) - 0.5;
}
STATIC float ios6_linen(float2 p) {
    float2 c = floor(p);
    float w = ios6_thread(p.x / 34.0, c.y) + ios6_thread(p.y / 34.0, c.x + 4096.0);
    w += 0.55 * (ios6_thread(p.x / 9.0, c.y + 811.0) + ios6_thread(p.y / 9.0, c.x + 9001.0));
    return w;
}
STATIC float ios6_box(float2 p, float2 b, float r) {
    r = min(r, min(b.x, b.y));
    float2 q = abs(p) - b + r;
    return length(max(q, float2(0.0, 0.0))) + min(max(q.x, q.y), 0.0) - r;
}
// A balloon with its tail at the bottom right (tail > 0.5): the body, and the sliver between two circles.
STATIC float ios6_balloon(float2 p, float2 b, float r, float tail) {
    float d = ios6_box(p, b, r);
    if (tail < 0.5) return d;
    float2 q = p - b; // from the body's bottom right corner
    float lower = length(q - float2(1.0, -14.5)) - 14.2;
    float upper = 10.2 - length(q - float2(10.0, -11.2));
    return min(d, max(max(lower, upper), max(-12.0 - q.y, -11.0 - q.x)));
}
STATIC float4 ios6_shade(float mode, float param, float2 local, float2 hs, float2 screen, float4 color, float4 border, float radius, float amount) {
    float2 white2 = float2(1.0, 1.0);
    float3 white = float3(1.0, 1.0, 1.0);
    float3 black = float3(0.0, 0.0, 0.0);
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
        rgb = lerp(rgb, border.rgb, smoothstep(0.15, 1.05, n.y));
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
        if (gloss > 0.5) rgb = n.y < 0.5 ? lerp(rgb, lerp(rgb, lo, 0.72), n.y * 2.0) : lo;
        else rgb = lerp(rgb, lo, n.y);
        if (down) rgb *= 0.78 - 0.16 * exp(-top * 0.35);
        else rgb = lerp(rgb, white, exp(-max(top - 1.0, 0.0) * 1.6) * 0.30);
        float3 rim = lo * lerp(0.56, 0.66, n.y);
        rgb = lerp(rgb, rim, edge);
        float a = color.a * cov;
        float b = 0.55 * color.a * below;
        return float4(rgb * a + white * b, a + b);
    }
    if (mode < 23.5) { // a switch's track, or a recessed field (param 1)
        bool field = param > 0.5;
        if (!field) { // the lower half catches the light, inside a capsule of its own
            float inner = ios6_box(local - float2(0.0, hs.y * 0.5), float2(hs.x - 2.5, hs.y * 0.5), hs.y * 0.5);
            float lit = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, inner);
            rgb = lerp(rgb, white, lit * lerp(0.10, 0.42, saturate(n.y * 2.0 - 1.0)));
        }
        rgb *= 1.0 - (field ? 0.26 : 0.42) * exp(-max(top - 1.0, 0.0) * (field ? 0.62 : 0.48));
        float3 rim = lerp(border.rgb * 0.78, border.rgb, n.y);
        rgb = lerp(rgb, rim, edge);
        float a = color.a * cov;
        float b = 0.60 * color.a * below;
        return float4(rgb * a + white * b, a + b);
    }
    if (mode < 24.5) { // a balloon: a gloss cap under its top edge, and light pooled along the bottom
        float cap_h = min(12.5, hs.y * 0.95);
        float cap = ios6_box(local - float2(0.0, -hs.y + 1.5 + cap_h * 0.5), float2(hs.x - 3.5, cap_h * 0.5), min(max(radius - 3.0, 2.0), cap_h * 0.5));
        float in_cap = 1.0 - smoothstep(-1.1, 0.6, cap);
        rgb = lerp(rgb, white, in_cap * lerp(0.74, 0.26, saturate((top - 1.5) / cap_h)) * amount);
        float pool = saturate(1.0 - (bot - 1.0) / 6.5);
        rgb = lerp(rgb, white, pool * pool * 0.62 * amount);
        rgb = lerp(rgb, border.rgb * lerp(1.0, 0.76, smoothstep(0.0, 1.0, n.y)), edge);
        float a = color.a * cov;
        float b = 0.20 * color.a * below;
        return float4(rgb * a, a + b);
    }
    // An alert: deep blue glass, light over its top where a wide arc ends, and a pale rim.
    float arc = length((local - float2(0.0, -hs.y - hs.x * 2.2 + min(46.0, hs.y * 0.62))) / float2(1.0, 1.0)) - hs.x * 2.2;
    float sheen = 1.0 - smoothstep(-0.7, 0.7, arc);
    rgb = lerp(rgb, white, sheen * lerp(0.52, 0.16, saturate(top / 46.0)));
    float rim_in = smoothstep(-aa * 0.5, aa * 0.5, d + 2.0);
    rgb = lerp(rgb, border.rgb, rim_in);
    float a = lerp(color.a, 1.0, rim_in * 0.9) * cov;
    return float4(rgb * a, a);
}
// ── Luna materials (skin_luna.odin, kinds 33 and 34, uv.x from 30) ──────────
// The same words as the other shader file (shader.metal / plat/quad.shader): change both.
STATIC float luna_near(float2 p, float2 a, float2 b) { // how far p is from the line a to b
    float2 v = b - a;
    return length(p - a - v * saturate(dot(p - a, v) / dot(v, v)));
}
// The face of a caption tile, 19 across: 0 blue, 1 red, 2 green. A plane of colour, dimmed at its four
// edges, lit at the top left, with a glow low on the right.
STATIC float3 luna_tile(float which, float2 p) {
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
STATIC float luna_glyph(float g, float2 p) {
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
STATIC float4 luna_shade(float mode, float param, float2 local, float2 hs, float4 color, float4 border, float radius, float amount) {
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
        float a = lerp(color.a, border.a, t) * cov;
        return float4(lerp(color.rgb, border.rgb, t) * a, a);
    }
    if (mode < 31.5) { // a caption tile. param: its colour + 10 * what it shows; amount: 1 pointed at, 2 pressed; border.r: how far it fades
        float glyph = floor(param * 0.1 + 0.001);
        float k = sz.x / 21.0;
        float2 p = (local + hs) / k;
        float3 rgb = saturate(luna_tile(param - glyph * 10.0, clamp(p - float2(1.0, 1.0), float2(0.0, 0.0), float2(19.0, 19.0))));
        if (amount > 1.5) rgb *= 0.74;
        else if (amount > 0.5) rgb = saturate(rgb * 1.12 + float3(0.07, 0.07, 0.07));
        float3 pale = float3(0.478, 0.588, 0.875);
        rgb = lerp(rgb, pale, border.r);
        rgb = lerp(rgb, lerp(white, pale, border.r), saturate(0.5 + (d + k) / aa));
        rgb = lerp(rgb, white, saturate(0.5 - luna_glyph(glyph, p) * k / aa));
        float a = color.a * cov;
        return float4(rgb * a, a);
    }
    if (mode < 32.5) { // Back and Forward. param: 0 green, 1 grey; border.r: which way it points; amount as above
        float2 p = local / hs.x;
        float r = length(p);
        float fall = p.x * 0.5 + p.y * 0.85;
        float shine = saturate((-0.52 - p.x * 0.65 - p.y * 0.76) / 0.5) * (1.0 - smoothstep(0.86, 0.95, r));
        bool grey = param > 0.5;
        float3 rgb = lerp(grey ? float3(0.765, 0.765, 0.757) : float3(0.424, 0.761, 0.184), grey ? float3(0.635, 0.635, 0.627) : float3(0.071, 0.686, 0.020), smoothstep(-0.05, 0.95, fall));
        rgb = lerp(rgb, grey ? float3(0.930, 0.930, 0.925) : float3(0.875, 0.949, 0.863), shine);
        float3 rim = lerp(grey ? float3(0.690, 0.690, 0.680) : float3(0.004, 0.706, 0.004), grey ? float3(0.470, 0.470, 0.460) : float3(0.012, 0.271, 0.004), smoothstep(-0.6, 0.8, fall));
        rgb = lerp(rgb, rim, smoothstep(0.86, 0.97, r));
        if (amount > 1.5) rgb *= 0.78;
        else if (amount > 0.5) rgb = saturate(rgb * 1.10 + float3(0.05, 0.05, 0.05));
        float2 q = float2(p.x * border.r, p.y) * 11.0;
        float arrow = min(min(luna_near(q, float2(6.6, 0.0), float2(0.8, -5.6)), luna_near(q, float2(6.6, 0.0), float2(0.8, 5.6))) - 1.5, ios6_box(q, float2(6.6, 1.25), 0.0));
        rgb = lerp(rgb, white, saturate(0.5 - arrow * hs.x / 11.0 / aa));
        float a = color.a * cov;
        return float4(rgb * a, a);
    }
    // A push button. param: 0 plain, 1 pointed at, 2 pressed, 3 the default one, 4 off.
    bool down = param > 1.5 && param < 2.5;
    bool off = param > 3.5;
    float3 rgb = n.y < 0.42 ? lerp(float3(0.996, 0.996, 0.996), float3(0.965, 0.965, 0.953), n.y / 0.42) : lerp(float3(0.965, 0.965, 0.953), float3(0.941, 0.941, 0.918), (n.y - 0.42) / 0.58);
    rgb = lerp(rgb, float3(0.839, 0.816, 0.773), 0.95 * saturate(1.0 - (bot - 1.5) / 3.0));
    if (down) rgb = lerp(float3(0.894, 0.890, 0.855), float3(0.949, 0.949, 0.945), n.y) - float3(0.10, 0.09, 0.08) * saturate(1.0 - (top - 1.5) / 2.0);
    if ((param > 0.5 && param < 1.5) || (param > 2.5 && param < 3.5)) {
        bool hot = param < 1.5;
        float3 hi = hot ? float3(1.0, 0.941, 0.812) : float3(0.808, 0.906, 1.0);
        float3 mid = hot ? float3(0.984, 0.780, 0.380) : float3(0.664, 0.765, 0.930);
        float3 lo = hot ? float3(0.898, 0.592, 0.0) : float3(0.412, 0.510, 0.933);
        rgb = lerp(rgb, n.y < 0.5 ? lerp(hi, mid, n.y * 2.0) : lerp(mid, lo, n.y * 2.0 - 1.0), saturate(0.5 + (d + 3.0) / aa));
    }
    if (off) rgb = float3(0.961, 0.957, 0.918);
    rgb = lerp(rgb, off ? float3(0.788, 0.780, 0.729) : float3(0.0, 0.235, 0.455), saturate(0.5 + (d + 1.0) / aa));
    float a = color.a * cov;
    float away = (1.0 - cov) * saturate(1.5 - d) * color.a; // etched into what it is on: a shade above it, light below
    float light = ((abs(local.x) - hs.x > abs(local.y) - hs.y) ? local.x : local.y) > 0.0 ? 0.40 * away : 0.0;
    float shade = light > 0.0 ? 0.0 : 0.07 * away;
    return float4(rgb * a + white * light, a + light + shade);
}
#endif

STATIC float4 shade(float2 local, float2 screen, float2 uv, float2 half_size, float4 color, float4 border, float4 shape, float2 pixel, float4 uv_bounds) {
    float kind = shape.w;
    float4 none = float4(0.0, 0.0, 0.0, 0.0);
    float d = box(local, half_size, shape.x);
    float aa = max(fwidth(d), 0.5);
    float wave_aa = max(fwidth(local.y), 0.5);
    float2 uv_fw = fwidth(uv);
    float cov = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);

    if (kind > 8.5 && kind < 9.5) { // the theme editor's colour field
        float2 t = saturate((local + half_size) / max(half_size * 2.0, float2(1.0, 1.0)));
        float a = color.a * cov;
        return float4(oklch(uv.x, (1.0 - t.y) * uv.y, t.x * 6.28318531) * a, a);
    }
    if (kind > 9.5 && kind < 10.5) { // a sine stroke
        float k = 6.28318531 / max(uv.y, 1.0), xr = local.x - half_size.x;
        float slope = uv.x * k * cos(k * xr);
        float dist = abs(local.y - uv.x * sin(k * xr)) / sqrt(1.0 + slope * slope) - shape.y * 0.5;
        float a = color.a * (1.0 - smoothstep(-wave_aa * 0.5, wave_aa * 0.5, dist));
        return float4(color.rgb * a, a);
    }
    if (kind > 12.5 && kind < 13.5) { // a goal-beam layer (shader.metal, kind 13)
        float4 c = beam_layer(local, half_size, shape.x, shape.y, color.r, color.g, color.b, uv.x, uv.y, border.r, border.g, border.b, border.a, shape.z);
        return c * saturate(color.a);
    }
    if (kind > 19.5 && kind < 20.5) return breath(local, half_size, uv, color, border, shape, pixel);
    if (kind > 31.5 && kind < 32.5) return copy_sheen(local, half_size, uv, color.a, shape.x, shape.y);
#ifdef HAS_SKINS
    if (kind > 32.5 && kind < 36.5 && uv.x > 29.5) return luna_shade(uv.x, uv.y, local, half_size, color, border, shape.x, shape.y);
    if (kind > 32.5 && kind < 36.5 && uv.x > 19.5) return ios6_shade(uv.x, uv.y, local, half_size, screen, color, border, shape.x, shape.y);
    if (kind > 36.5 && kind < 37.5) return blades(local, half_size, uv, color, border, shape.xyz, max(fwidth(local.y), 0.01));
    if (kind > 32.5 && kind < 33.5) { // OS skin surface pattern (skin.odin, kind 33)
        float2 sz = max(half_size * 2.0, float2(1.0, 1.0));
        float2 n = saturate((local + half_size) / sz);
        float mode = uv.x;
        float3 rgb = color.rgb;
        if (mode < 0.5) {
            float stripe = smoothstep(0.22, 0.78, 0.5 + 0.5 * cos(screen.y * 1.57079633));
            rgb = lerp(border.rgb, color.rgb, stripe);
        } else if (mode < 1.5) {
            float stripe = smoothstep(0.22, 0.78, 0.5 + 0.5 * cos(screen.y * 1.57079633));
            rgb = saturate(lerp(border.rgb, color.rgb, stripe) * lerp(1.025, 0.965, n.y));
            if (n.y * sz.y < 1.5) rgb = lerp(rgb, float3(1.0, 1.0, 1.0), 0.65);
            if ((1.0 - n.y) * sz.y < 1.2) rgb = float3(0.61, 0.61, 0.61);
        } else if (mode < 2.5) {
            float t = uv.y > 0.5 ? n.x : n.y;
            float tm = (t - 0.55) / 0.35;
            rgb = saturate(float3(0.955, 0.955, 0.958) - exp(-t * 5.0) * 0.12 - exp(-(1.0 - t) * 7.0) * 0.07 + exp(-(tm * tm)) * 0.04);
            if ((uv.y > 0.5 ? n.x * sz.x : n.y * sz.y) < 1.0) rgb = float3(0.72, 0.72, 0.74);
        } else if (mode < 3.5) {
            rgb = lerp(color.rgb, border.rgb, n.y);
            if (n.y * sz.y < 1.0) rgb = rgb * 0.92;
            if ((1.0 - n.y) * sz.y < 1.0) rgb = rgb * 0.88;
        } else if (mode < 4.5) {
            // Mode 4: Refined Frosted Windows 7 Aero Glass Header (Settings dialog header & non-macOS fallback)
            float3 base = lerp(color.rgb, border.rgb, smoothstep(0.0, 1.0, n.y) * 0.55);
            float top_px = n.y * sz.y;
            float hy = top_px / 54.0;
            float h_sheen = (1.0 - smoothstep(0.0, 0.48, hy)) * 0.28;
            rgb = lerp(base, float3(1.0, 1.0, 1.0), h_sheen);
            float diag = screen.x * 0.5877 + screen.y * 0.8090;
            float d1 = diag + 960.0; d1 = d1 - 560.0 * floor(d1 / 560.0);
            float s1 = smoothstep(0.0, 28.0, d1) * (1.0 - smoothstep(48.0, 96.0, d1));
            rgb = lerp(rgb, float3(1.0, 1.0, 1.0), s1 * 0.11);
            float ag = saturate(color.a * cov);
            if (shape.y > 0.5) {
                float inner_ring = smoothstep(-aa * 0.5, aa * 0.5, d + 2.0) * (1.0 - smoothstep(-aa * 0.5, aa * 0.5, d + 1.0));
                float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + 1.0) * cov;
                rgb = lerp(rgb, float3(1.0, 1.0, 1.0), inner_ring * 0.80);
                ag = lerp(ag, 0.88, inner_ring);
                rgb = lerp(rgb, float3(0.08, 0.14, 0.22), bmask * 0.85);
                ag = lerp(ag, 0.84, bmask);
            }
            return float4(saturate(rgb) * ag, ag);
        } else if (mode < 5.5) {
            // Mode 5: Exact 7.css #menubar periwinkle-silver sheen
            float y = n.y;
            if (y < 0.22) {
                rgb = lerp(float3(1.0, 1.0, 1.0), float3(0.945, 0.957, 0.980), smoothstep(0.18, 0.25, y));
            } else if (y < 0.46) {
                rgb = float3(0.945, 0.957, 0.980);
            } else {
                rgb = lerp(float3(0.831, 0.859, 0.933), float3(0.902, 0.918, 0.965), saturate((y - 0.46) / 0.54));
            }
            if ((1.0 - n.y) * sz.y < 1.1) rgb = float3(0.71, 0.74, 0.80);
        } else if (mode < 6.5) {
            bool is_hov = uv.y >= 0.5;
            rgb = lerp(color.rgb, border.rgb, smoothstep(0.0, 1.0, n.y));
            rgb = lerp(rgb, float3(1.0, 1.0, 1.0), (1.0 - smoothstep(0.0, 0.45, n.y)) * 0.30);
            float inner_ring = smoothstep(-aa * 0.5, aa * 0.5, d + 2.0) * (1.0 - smoothstep(-aa * 0.5, aa * 0.5, d + 1.0));
            rgb = lerp(rgb, float3(1.0, 1.0, 1.0), inner_ring * (is_hov ? 0.80 : 0.90));
            float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + 1.0) * cov;
            float3 bcol = is_hov ? float3(0.667, 0.867, 0.980) : float3(0.490, 0.635, 0.808);
            rgb = lerp(rgb, bcol, bmask * 0.96);
        } else if (mode < 7.5) {
            // Mode 7: Windows 7 Aero Recessed Light-Silver Scrollbar Track
            float t = uv.y > 0.5 ? n.x : n.y;
            rgb = lerp(float3(0.898, 0.898, 0.898), float3(0.945, 0.945, 0.949), smoothstep(0.0, 0.28, t));
            rgb = lerp(rgb, float3(0.961, 0.961, 0.965), smoothstep(0.55, 1.0, t));
            if ((uv.y > 0.5 ? n.x * sz.x : n.y * sz.y) < 1.0) rgb = float3(0.82, 0.83, 0.85);
        } else if (mode < 8.5) {
            // Mode 8: Windows 7 Aero Sidebar / Dialog Backdrop
            rgb = lerp(color.rgb, border.rgb, smoothstep(0.0, 1.0, n.y));
            if (uv.y > 0.5 && shape.y > 0.0) {
                float inner_ring = smoothstep(-aa * 0.5, aa * 0.5, d + 2.0) * (1.0 - smoothstep(-aa * 0.5, aa * 0.5, d + 1.0));
                rgb = lerp(rgb, float3(1.0, 1.0, 1.0), inner_ring * 0.88);
                float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + shape.y) * cov;
                rgb = lerp(rgb, float3(0.36, 0.46, 0.57), bmask * 0.92);
            }
        } else {
            // Mode 9: Classic horizontal OS titlebar gradient
            rgb = lerp(color.rgb, border.rgb, n.x);
        }
        float a = color.a * cov;
        if (shape.y > 0.0 && mode < 0.5 && border.a > 0.0) {
            float inner_d = d + shape.y;
            float bmask = smoothstep(-aa * 0.5, aa * 0.5, inner_d) * cov;
            float ba = border.a * bmask;
            return float4(float3(0.68, 0.68, 0.70) * ba + rgb * a * (1.0 - ba), ba + a * (1.0 - ba));
        }
        return float4(rgb * a, a);
    }
    if (kind > 33.5 && kind < 34.5) { // OS skin Aqua gel & Win7 Aero controls (skin.odin, kind 34)
        float variant = uv.x;
        float2 sz = max(half_size * 2.0, float2(1.0, 1.0));
        float2 n = saturate((local + half_size) / sz);
        if (variant > 7.5) {
            float cm = (local.y < 0.0) ? (local.x < 0.0 ? border.r : border.g) : (local.x < 0.0 ? border.a : border.b);
            float dc = box(local, half_size, shape.x * cm);
            float aac = max(fwidth(dc), 0.5);
            float covc = 1.0 - smoothstep(-aac * 0.5, aac * 0.5, dc);
            if (covc < 0.002) return none;
            bool is_close = uv.y >= 9.5;
            float st = is_close ? (uv.y - 10.0) : uv.y;
            float y = n.y;
            float split = smoothstep(0.45, 0.49, y);
            float3 top_c, bot_c, bcol;
            if (is_close) {
                if (st > 2.5) {
                    top_c = lerp(float3(0.84, 0.74, 0.74), float3(0.78, 0.65, 0.65), saturate(y / 0.48));
                    bot_c = lerp(float3(0.72, 0.56, 0.56), float3(0.76, 0.62, 0.62), saturate((y - 0.48) / 0.52));
                    bcol  = float3(0.45, 0.45, 0.48);
                } else if (st > 1.5) {
                    top_c = lerp(float3(0.82, 0.66, 0.58), float3(0.71, 0.46, 0.38), saturate(y / 0.48));
                    bot_c = lerp(float3(0.49, 0.05, 0.01), float3(0.60, 0.14, 0.05), saturate((y - 0.48) / 0.52));
                    bcol  = float3(0.32, 0.10, 0.08);
                } else if (st > 0.5) {
                    top_c = lerp(float3(0.99, 0.66, 0.59), float3(0.93, 0.44, 0.34), saturate(y / 0.48));
                    bot_c = lerp(float3(0.83, 0.16, 0.04), float3(0.92, 0.32, 0.14), saturate((y - 0.48) / 0.52));
                    bcol  = float3(0.40, 0.14, 0.10);
                } else {
                    top_c = lerp(float3(0.90, 0.66, 0.61), float3(0.81, 0.48, 0.42), saturate(y / 0.48));
                    bot_c = lerp(float3(0.74, 0.24, 0.15), float3(0.82, 0.34, 0.23), saturate((y - 0.48) / 0.52));
                    bcol  = float3(0.34, 0.18, 0.16);
                }
            } else {
                if (st > 2.5) {
                    top_c = lerp(float3(0.86, 0.90, 0.95), float3(0.80, 0.85, 0.91), saturate(y / 0.48));
                    bot_c = lerp(float3(0.74, 0.80, 0.87), float3(0.79, 0.85, 0.91), saturate((y - 0.48) / 0.52));
                    bcol  = float3(0.46, 0.52, 0.58);
                } else if (st > 1.5) {
                    top_c = lerp(float3(0.55, 0.68, 0.77), float3(0.44, 0.58, 0.69), saturate(y / 0.48));
                    bot_c = lerp(float3(0.04, 0.16, 0.30), float3(0.08, 0.29, 0.48), saturate((y - 0.48) / 0.52));
                    bcol  = float3(0.14, 0.25, 0.36);
                } else if (st > 0.5) {
                    top_c = lerp(float3(0.78, 0.91, 0.98), float3(0.64, 0.84, 0.96), saturate(y / 0.48));
                    bot_c = lerp(float3(0.10, 0.42, 0.64), float3(0.16, 0.55, 0.78), saturate((y - 0.48) / 0.52));
                    bcol  = float3(0.18, 0.36, 0.50);
                } else {
                    top_c = lerp(float3(0.88, 0.93, 0.98), float3(0.78, 0.86, 0.94), saturate(y / 0.48));
                    bot_c = lerp(float3(0.60, 0.72, 0.84), float3(0.73, 0.82, 0.91), saturate((y - 0.48) / 0.52));
                    bcol  = float3(0.30, 0.40, 0.50);
                }
            }
            float3 rgb = lerp(top_c, bot_c, split);
            float side_v = smoothstep(0.65, 1.0, abs(n.x * 2.0 - 1.0));
            rgb = lerp(rgb, rgb * (is_close ? 0.74 : 0.86), side_v * 0.45);
            if (st > 0.5 && st < 2.5) {
                float2 gp = float2((n.x - 0.5) * 1.4, (n.y - 1.08) * 1.25);
                float glow = saturate(1.0 - length(gp));
                glow = glow * glow;
                float3 gcol = is_close
                    ? (st > 1.5 ? float3(0.86, 0.75, 0.25) : float3(0.98, 0.92, 0.50))
                    : (st > 1.5 ? float3(0.08, 0.96, 0.98) : float3(0.22, 0.86, 0.92));
                rgb = lerp(rgb, gcol, glow * (is_close ? 0.65 : 0.78));
            }
            float inner_ring = smoothstep(-aac * 0.5, aac * 0.5, dc + 2.0) * (1.0 - smoothstep(-aac * 0.5, aac * 0.5, dc + 1.0));
            rgb = lerp(rgb, float3(1.0, 1.0, 1.0), inner_ring * (st > 2.5 ? 0.45 : 0.74));
            float bmask = smoothstep(-aac * 0.5, aac * 0.5, dc + max(shape.y, 1.0)) * covc;
            rgb = lerp(rgb, bcol, bmask * 0.94);
            float a = color.a * covc;
            return float4(rgb * a, a);
        }
        if (variant > 6.5) {
            float st = uv.y;
            float h = st > 1.5 ? 0.0 : saturate(st);
            bool pressed = st > 1.5;
            float x = n.x;
            float split = smoothstep(0.45, 0.49, x);
            float3 rest_l = lerp(float3(0.949, 0.949, 0.949), float3(0.922, 0.922, 0.922), saturate(x / 0.47));
            float3 rest_r = lerp(float3(0.867, 0.867, 0.867), float3(0.812, 0.812, 0.812), saturate((x - 0.47) / 0.53));
            float3 hov_l  = lerp(float3(0.918, 0.965, 0.992), float3(0.851, 0.941, 0.988), saturate(x / 0.47));
            float3 hov_r  = lerp(float3(0.745, 0.902, 0.992), float3(0.655, 0.851, 0.961), saturate((x - 0.47) / 0.53));
            float3 prs_l  = lerp(float3(0.898, 0.957, 0.988), float3(0.769, 0.898, 0.965), saturate(x / 0.47));
            float3 prs_r  = lerp(float3(0.596, 0.820, 0.937), float3(0.408, 0.702, 0.859), saturate((x - 0.47) / 0.53));
            float3 rgb = lerp(pressed ? prs_l : lerp(rest_l, hov_l, h), pressed ? prs_r : lerp(rest_r, hov_r, h), split);
            if (half_size.y >= 12.0 && abs(local.x) <= max(1.5, half_size.x - 3.5)) {
                float ay = abs(local.y);
                float gd = max(1.0 - smoothstep(0.0, 0.65, ay), 1.0 - smoothstep(0.0, 0.65, abs(ay - 3.0)));
                float gw = max(1.0 - smoothstep(0.0, 0.65, abs(local.y - 1.0)), max(1.0 - smoothstep(0.0, 0.65, abs(local.y + 2.0)), 1.0 - smoothstep(0.0, 0.65, abs(local.y - 4.0))));
                rgb = lerp(rgb, float3(0.46, 0.52, 0.58), gd * 0.65);
                rgb = lerp(rgb, float3(1.0, 1.0, 1.0), gw * 0.60);
            }
            float inner_ring = smoothstep(-aa * 0.5, aa * 0.5, d + 2.0) * (1.0 - smoothstep(-aa * 0.5, aa * 0.5, d + 1.0));
            rgb = lerp(rgb, float3(1.0, 1.0, 1.0), inner_ring * 0.82);
            float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + 1.0) * cov;
            float3 bcol = pressed ? float3(0.173, 0.384, 0.545) : lerp(float3(0.557, 0.561, 0.561), float3(0.235, 0.498, 0.694), h);
            rgb = lerp(rgb, bcol, bmask * 0.95);
            float a = color.a * cov;
            return float4(rgb * a, a);
        }
        if (variant > 4.5) {
            bool is_drop = variant > 5.5;
            float st = uv.y;
            float y = n.y;
            float split = smoothstep(0.442, 0.458, y);
            float3 top_c, bot_c, bcol;
            float pulse = 0.0;
            bool is_pri = st >= 2.5;
            bool is_pressed = (st >= 1.5 && st < 2.5);
            bool is_hov = (st >= 0.5 && st < 1.5) || st >= 4.5;
            if (is_pressed) {
                top_c = lerp(float3(0.898, 0.957, 0.988), float3(0.769, 0.898, 0.965), saturate(y / 0.45));
                bot_c = lerp(float3(0.596, 0.820, 0.937), float3(0.408, 0.702, 0.859), saturate((y - 0.45) / 0.55));
                bcol  = float3(0.427, 0.569, 0.671);
            } else if (is_hov || is_pri) {
                if (is_pri) pulse = saturate(is_hov ? st - 5.0 : st - 3.0);
                top_c = float3(0.918, 0.965, 0.992);
                bot_c = lerp(float3(0.745, 0.902, 0.992), float3(0.655, 0.851, 0.961), saturate((y - 0.45) / 0.55));
                bcol  = is_hov ? float3(0.235, 0.498, 0.694) : float3(0.333, 0.525, 0.639);
            } else {
                top_c = float3(0.949, 0.949, 0.949);
                bot_c = lerp(float3(0.922, 0.922, 0.922), float3(0.812, 0.812, 0.812), saturate((y - 0.45) / 0.55));
                bcol  = float3(0.557, 0.561, 0.561);
            }
            float3 rgb = lerp(top_c, bot_c, split);
            if (is_pressed) {
                rgb = rgb * (1.0 - exp(-(n.y * sz.y) * 1.1) * 0.18 - exp(-(n.x * sz.x) * 1.2) * 0.08);
            } else {
                float inner_ring = smoothstep(-aa * 0.5, aa * 0.5, d + 2.0) * (1.0 - smoothstep(-aa * 0.5, aa * 0.5, d + 1.0));
                rgb = lerp(rgb, float3(1.0, 1.0, 1.0), inner_ring * 0.88);
            }
            if (is_pri) {
                float glow_reach = lerp(1.4, 2.6, pulse);
                float edge_in = max(0.0, -(d + 1.0));
                float glow = exp(-edge_in / glow_reach) * lerp(0.45, 0.72, pulse);
                rgb = lerp(rgb, float3(0.204, 0.871, 1.0), glow * 0.65);
            }
            if (is_drop && (is_hov || is_pressed) && abs(local.x - (half_size.x - 20.0)) < 0.6) {
                rgb = lerp(rgb, float3(0.235, 0.498, 0.694), 0.55);
            }
            float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + max(shape.y, 1.0)) * cov;
            rgb = lerp(rgb, bcol, bmask * 0.96);
            float a = color.a * cov;
            return float4(rgb * a, a);
        }
        if (variant > 2.5 && variant < 3.5) {
            float R = max(min(half_size.x, half_size.y), 1.0);
            float2 p = local / R;
            float r = length(p);
            float orb_cov = 1.0 - smoothstep(1.0 - aa / R, 1.0, r);
            if (orb_cov < 0.002) return none;
            float inactive = uv.y;
            float3 base = lerp(color.rgb, float3(0.84, 0.84, 0.85), inactive);
            float3 rgb = lerp(base * lerp(0.62, 0.88, inactive), base * lerp(0.95, 0.96, inactive), smoothstep(-0.85, 0.05, p.y));
            float cm = smoothstep(0.05, 0.72, p.y) * (1.0 - smoothstep(0.55, 0.98, abs(p.x)));
            rgb = lerp(rgb, lerp(base, float3(1.0, 1.0, 0.97), lerp(0.66, 0.80, inactive)), cm * 0.85);
            rgb = lerp(rgb, lerp(base * 0.38, float3(0.42, 0.42, 0.44), max(inactive, 0.35)), smoothstep(0.70, 0.96, r) * 0.85);
            float2 sp_p = float2(p.x / 0.52, (p.y + 0.44) / 0.30);
            float spec = (1.0 - smoothstep(0.55, 1.05, length(sp_p))) * smoothstep(0.05, -0.55, p.y);
            rgb = lerp(rgb, float3(1.0, 1.0, 1.0), spec * lerp(0.90, 0.95, inactive));
            rgb = lerp(rgb, lerp(border.rgb, float3(0.50, 0.50, 0.52), inactive), smoothstep(0.84, 0.94, r));
            float a = color.a * orb_cov;
            return float4(rgb * a, a);
        }
        if (variant > 1.5 && variant < 2.5) {
            float x = n.x;
            float end_d = max(0.0, abs(local.y) - max(0.0, half_size.y - half_size.x)) / max(half_size.x, 1.0);
            float3 rgb;
            if (x < 0.46) {
                rgb = lerp(float3(0.24, 0.49, 0.84), float3(0.44, 0.70, 0.95), smoothstep(0.0, 0.46, x));
            } else {
                float u = (x - 0.46) / 0.54;
                rgb = lerp(float3(0.36, 0.65, 0.93), float3(0.69, 0.91, 1.0), smoothstep(0.0, 0.82, u));
                rgb = lerp(rgb, float3(0.54, 0.80, 0.97), smoothstep(0.82, 1.0, u));
            }
            rgb = lerp(rgb, float3(0.19, 0.42, 0.80), smoothstep(0.35, 1.0, end_d) * 0.55);
            float2 shb = max(float2(half_size.x * 0.42, half_size.y - 2.0), float2(1.0, 1.0));
            float sm = 1.0 - smoothstep(-0.6, 0.6, box(local - float2(-half_size.x * 0.34, 0.0), shb, min(shb.x, shb.y)));
            rgb = lerp(rgb, float3(1.0, 1.0, 1.0), sm * lerp(0.76, 0.22, saturate(x / 0.46)));
            float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + 1.0) * cov;
            rgb = lerp(rgb, lerp(float3(0.18, 0.39, 0.74), float3(0.35, 0.54, 0.78), x), bmask * 0.92);
            float a = color.a * cov;
            return float4(rgb * a, a);
        }
        bool is_split = (variant > 3.5);
        float cap_x = half_size.x - 22.0;
        bool is_blue = (variant < 0.5) || (is_split && local.x >= cap_x);
        float y = n.y;
        float pulse = (is_blue && !is_split) ? saturate(uv.y) : 0.0;
        float state = !is_blue ? uv.y : 0.0;
        float3 rgb;
        if (is_blue) {
            float3 top_deep = lerp(float3(0.11, 0.36, 0.80), float3(0.07, 0.30, 0.76), pulse * 0.40);
            float3 waist = lerp(float3(0.24, 0.56, 0.90), float3(0.18, 0.52, 0.94), pulse * 0.40);
            float3 caustic = lerp(float3(0.66, 0.90, 1.0), float3(0.78, 0.96, 1.0), pulse * 0.45);
            if (y < 0.47) {
                rgb = lerp(top_deep, waist, smoothstep(0.0, 0.47, y));
            } else {
                float u = (y - 0.47) / 0.53;
                rgb = lerp(waist * 0.94, caustic, smoothstep(0.0, 0.84, u));
                rgb = lerp(rgb, float3(0.52, 0.80, 0.97), smoothstep(0.84, 1.0, u));
            }
            float side_d = is_split
                ? max(0.0, (local.x - (half_size.x - half_size.y)) / max(half_size.y, 1.0))
                : max(0.0, abs(local.x) - max(0.0, half_size.x - half_size.y)) / max(half_size.y, 1.0);
            rgb = lerp(rgb, float3(0.11, 0.33, 0.75), smoothstep(0.22, 1.0, side_d) * 0.56);
        } else {
            float3 top_c = state > 1.5 ? float3(0.70, 0.81, 0.94) : (state > 0.5 ? float3(0.80, 0.88, 0.97) : float3(0.83, 0.83, 0.85));
            float3 waist_c = state > 1.5 ? float3(0.66, 0.79, 0.94) : (state > 0.5 ? float3(0.84, 0.91, 0.98) : float3(0.88, 0.88, 0.90));
            float3 bot_c = state > 1.5 ? float3(0.85, 0.93, 1.0) : (state > 0.5 ? float3(0.95, 0.98, 1.0) : float3(0.99, 0.99, 1.0));
            if (y < 0.47) {
                rgb = lerp(top_c, waist_c, smoothstep(0.0, 0.47, y));
            } else {
                float u = (y - 0.47) / 0.53;
                rgb = lerp(waist_c, bot_c, smoothstep(0.0, 0.82, u));
                rgb = lerp(rgb, state > 0.5 ? float3(0.80, 0.88, 0.96) : float3(0.85, 0.85, 0.87), smoothstep(0.84, 1.0, u));
            }
        }
        float inset_x = min(half_size.y * 0.30, 3.8);
        float2 cap_hb = max(float2(half_size.x - inset_x, half_size.y * 0.42), float2(1.0, 1.0));
        float cap_m = (1.0 - smoothstep(-0.6, 0.6, box(local - float2(0.0, -half_size.y * 0.46), cap_hb, min(max(shape.x - 2.0, 1.0), min(cap_hb.x, cap_hb.y))))) * (1.0 - smoothstep(0.40, 0.46, y));
        rgb = lerp(rgb, float3(1.0, 1.0, 1.0), cap_m * lerp(is_blue ? 0.90 : 0.96, is_blue ? 0.24 : 0.36, saturate(y / 0.43)));
        if (is_split && abs(local.x - cap_x) < 0.6) {
            rgb = lerp(rgb, float3(0.42, 0.54, 0.74), 0.88);
        }
        float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + max(shape.y, 1.0)) * cov;
        float3 bcol = is_blue ? lerp(float3(0.18, 0.34, 0.64), float3(0.38, 0.49, 0.60), y) : (state > 0.5 ? lerp(float3(0.34, 0.50, 0.72), float3(0.46, 0.60, 0.78), y) : lerp(float3(0.48, 0.48, 0.50), float3(0.60, 0.60, 0.62), y));
        rgb = lerp(rgb, bcol, bmask * 0.94);
        float a = color.a * cov;
        return float4(rgb * a, a);
    }
    if (kind > 34.5 && kind < 35.5) { // OS skin progress bar: Aqua barber-pole / Win7 Aero green sweep (skin.odin, kind 35)
        float2 sz = max(half_size * 2.0, float2(1.0, 1.0));
        float2 n = saturate((local + half_size) / sz);
        float y = n.y;
        if (uv.y < 0.0) {
            float split = smoothstep(0.39, 0.43, y);
            float3 tr_top = lerp(float3(0.953, 0.953, 0.953), float3(0.859, 0.859, 0.859), smoothstep(0.15, 0.40, y));
            float3 tr_bot = lerp(float3(0.792, 0.792, 0.792), float3(0.835, 0.835, 0.835), saturate((y - 0.40) / 0.60));
            float3 trough = lerp(tr_top, tr_bot, split);
            float edge_px = min(n.x * sz.x, (1.0 - n.x) * sz.x);
            trough = trough * (1.0 - exp(-edge_px * 0.14) * 0.16);
            float sweep_c = fract(uv.x * 0.38) * 1.6 - 0.30;
            float fill_m = 1.0 - smoothstep(0.30, 0.44, abs(n.x - sweep_c));
            float3 gr_top = lerp(float3(0.76, 0.98, 0.80), float3(0.42, 0.91, 0.50), saturate(y / 0.42));
            float3 gr_bot = lerp(float3(0.043, 0.847, 0.173), float3(0.32, 0.94, 0.42), smoothstep(0.55, 1.0, y));
            float3 green = lerp(gr_top, gr_bot, split);
            float core_dx = (n.x - sweep_c) / 0.14;
            float core = exp(-(core_dx * core_dx));
            green = lerp(green, float3(0.95, 1.0, 0.96), core * 0.60);
            float3 rgb = lerp(trough, green, fill_m);
            float inner_ring = smoothstep(-aa * 0.5, aa * 0.5, d + 2.0) * (1.0 - smoothstep(-aa * 0.5, aa * 0.5, d + 1.0));
            rgb = lerp(rgb, float3(0.953, 0.953, 0.953), inner_ring * 0.55);
            float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + 1.0) * cov;
            rgb = lerp(rgb, float3(0.557, 0.561, 0.561), bmask * 0.96);
            float a = color.a * cov;
            return float4(rgb * a, a);
        }
        float s = (local.x + local.y * 0.95) / max(uv.y, 8.0) + uv.x * 1.45;
        float stripe = smoothstep(0.24, 0.76, 0.5 + 0.5 * sin(s * 6.28318531));
        float3 rgb = lerp(lerp(float3(0.89, 0.95, 1.0), float3(0.97, 0.99, 1.0), y), lerp(float3(0.22, 0.54, 0.92), float3(0.44, 0.76, 0.98), y), stripe);
        rgb = lerp(rgb, float3(1.0, 1.0, 1.0), (1.0 - smoothstep(0.05, 0.48, y)) * smoothstep(0.0, 0.14, y) * 0.62);
        float wy = (y - 0.50) / 0.12;
        float waist = exp(-(wy * wy));
        rgb = rgb * (1.0 - waist * 0.10);
        rgb = lerp(rgb, float3(0.74, 0.93, 1.0), smoothstep(0.58, 0.90, y) * (1.0 - smoothstep(0.90, 1.0, y)) * 0.42);
        rgb = rgb * (1.0 - exp(-y * sz.y * 0.9) * 0.18);
        float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + 1.0) * cov;
        rgb = lerp(rgb, lerp(float3(0.48, 0.52, 0.58), float3(0.64, 0.66, 0.70), y), bmask * 0.92);
        float a = color.a * cov;
        return float4(rgb * a, a);
    }
    if (kind > 35.5 && kind < 36.5) { // OS skin inset well: Aqua / Win7 Aero recessed box (skin.odin, kind 36)
        if (uv.x >= 0.5) {
            if (cov < 0.002) return none;
            float top_px = local.y + half_size.y;
            float bot_px = half_size.y - local.y;
            float st = uv.y;
            float3 rgb = color.rgb * (1.0 - exp(-top_px * 1.4) * 0.045);
            float3 top_b = st > 1.5 ? float3(0.239, 0.482, 0.678) : (st > 0.5 ? float3(0.341, 0.580, 0.749) : float3(0.671, 0.678, 0.702));
            float3 mid_b = st > 1.5 ? float3(0.643, 0.788, 0.890) : (st > 0.5 ? float3(0.773, 0.855, 0.929) : float3(0.886, 0.890, 0.918));
            float3 bot_b = st > 1.5 ? float3(0.718, 0.851, 0.929) : (st > 0.5 ? float3(0.780, 0.886, 0.945) : float3(0.890, 0.914, 0.937));
            float3 bcol = top_px < 1.8 ? top_b : (bot_px < 1.8 ? bot_b : mid_b);
            float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + 1.0) * cov;
            rgb = lerp(rgb, bcol, bmask);
            float a = color.a * cov;
            return float4(rgb * a, a);
        }
        float focused = shape.y > 0.5 ? 1.0 : 0.0;
        if (d > 0.0) {
            if (focused < 0.5 || shape.z <= 0.1) return none;
            float k = d / max(shape.z * 0.55, 1.0);
            float halo = exp(-k * k) * 0.72 * border.a * (1.0 - cov);
            if (halo < 0.003) return none;
            return float4(border.rgb * halo, halo);
        }
        float2 sz = max(half_size * 2.0, float2(1.0, 1.0));
        float top_px = local.y + half_size.y;
        float side_px = half_size.x - abs(local.x);
        float3 rgb = color.rgb * (1.0 - exp(-top_px * 0.95) * 0.24 - exp(-side_px * 1.25) * 0.10);
        float bmask = smoothstep(-aa * 0.5, aa * 0.5, d + 1.0) * cov;
        float3 rest_b = lerp(float3(0.54, 0.54, 0.56), float3(0.72, 0.72, 0.74), saturate(top_px / sz.y));
        float3 foc_b = lerp(float3(0.36, 0.60, 0.87), float3(0.52, 0.74, 0.94), saturate(top_px / sz.y));
        rgb = lerp(rgb, lerp(rest_b, foc_b, focused), bmask);
        float a = color.a * cov;
        return float4(rgb * a, a);
    }
#endif
#ifdef HAS_VOICE
    if (kind > 30.5 && kind < 31.5) return voice_rim(local, half_size, uv, color, border, shape.x, shape.y, shape.z);
#endif
    if (kind > 20.5 && kind < 21.5) return state_edge(local, half_size, uv, color, border, shape, pixel);
    if (kind > 21.5 && kind < 22.5) { // a piece of a line (shader.metal, kind 22)
        float2 a = border.xy, ab = border.zw - border.xy;
        float l2 = max(dot(ab, ab), 1e-6);
        float t = dot(local - a, ab) / l2;
        if (t < 0.0 || t >= 1.0) return none;
        float len = sqrt(l2);
        float dist = abs((local.x - a.x) * ab.y - (local.y - a.y) * ab.x) / len;
        float w = lerp(shape.x, shape.y, t);
        float k = min(w, 1.0);
        w = max(w, 1.0);
        float sc = saturate(w * 0.5 - dist + 0.5) * k;
        if (uv.x > 0.0) {
            float s = shape.z + t * len;
            float q = s - floor(s / uv.x) * uv.x;
            float on = uv.x * uv.y;
            sc *= saturate(max(min(q, on - q), q - uv.x) + 0.5);
        }
        float a2 = color.a * sc;
        return float4(color.rgb * a2, a2);
    }
    // a thrown message, and where it hits (shader.metal, kind 30)
    if (kind > 29.5 && kind < 30.5) {
        bool ball = uv.x < 5.0;
        float dark = ball ? uv.x : uv.x - 10.0;
        float3 lit = lerp(float3(1.0, 1.0, 1.0), float3(0.955, 0.972, 1.0), dark);
        float3 low = lerp(float3(0.60, 0.69, 0.83), float3(0.50, 0.59, 0.75), dark);
        float px = max(fwidth(local.y), 0.25);
        float sc = 0.0, k = 0.0;
        float2 g = local;
        if (ball) {
            float R = half_size.y * 0.8;
            float cs = cos(uv.y), sn = sin(uv.y);
            float2 p = local / R, s = float2(p.x * cs + p.y * sn, p.y * cs - p.x * sn); // s turns with it
            float len = length(p);
            float2 dir = s / max(len, 0.001);
            float rim = 0.98 + 0.20 * (face_noise(dir * 1.6 + float2(7.0, 7.0)) - 0.5) + 0.10 * (face_noise(dir * 4.0 + float2(20.0, 20.0)) - 0.5);
            float up = sqrt(max(1.0 - len * len / (rim * rim), 0.0));
            float light = dot(float3(p, up), float3(-0.42, -0.70, 0.58));
            light += (face_noise(s * 2.4 + float2(30.0, 30.0)) - 0.5) * 0.55 + (face_noise(s * 5.5 + float2(50.0, 50.0)) - 0.5) * 0.35;
            k = 1.0 - smoothstep(-0.35, 0.75, light);
            k = max(k, (1.0 - dark) * 0.8 * smoothstep(rim - 0.16, rim, len));
            sc = saturate((rim - len) * R / px + 0.5);
            g = s * R;
        } else {
            float2 h = max(half_size - float2(26.0, 26.0), float2(1.0, 1.0));
            float rad = min(color.b * 64.0, min(h.x, h.y));
            float2 q = abs(local) - h + float2(rad, rad), o = max(q, float2(0.0, 0.0));
            float d = length(o) + min(max(q.x, q.y), 0.0) - rad;
            float2 way = o / max(length(o), 0.001) * float2(local.x < 0.0 ? -1.0 : 1.0, local.y < 0.0 ? -1.0 : 1.0);
            float2 e = local - way * d + float2(400.0, 400.0) + uv.y * 91.0; // the nearest place on the bubble's edge
            float big = smoothstep(0.22, 0.95, face_noise(e * 0.062)), thin = face_noise(e * 0.21); // clumps, and bare places between
            float reach = color.r * (19.0 * big + 5.0 * thin - 1.0) * (1.0 - 0.6 * color.g);
            reach += color.g * 6.0 * big * max(way.y, 0.0); // it sags as it goes
            k = smoothstep(0.1, 1.0, d / max(reach, 0.5)) * 0.8 + 0.12 * step(0.0, local.y);
            sc = saturate((reach - d) / px + 0.5) * saturate(d / px + 0.5);
        }
        if (sc < 0.004) return none;
        float3 c = lerp(lit, low, k * 0.9);
        c = saturate(c + (face_noise(g * 1.7 + float2(200.0, 200.0)) - 0.5) * 0.10);
        float a = color.a * sc;
        return float4(c * a, a);
    }
    // what a mention wears (shader.metal, kind 29)
    if (kind > 28.5 && kind < 29.5) {
        float2 e = local / half_size * 11.0;
        float cs = cos(uv.y), sn = sin(uv.y);
        float2 p = float2(e.x * cs + e.y * sn, e.y * cs - e.x * sn);
        float px = max(fwidth(e.y), 0.05);
        float3 white = float3(0.97, 0.975, 0.985);
        float3 c = color.rgb;
        float sc = 0.0;
        if (uv.x < 5.0) {
            float v = saturate((1.4 - p.y) / 7.6); // 0 at the brim, 1 at the tip
            float mid = -(3.2 + uv.x * 2.0) * v * v; // it hangs over to the left
            float wide = 4.3 * pow(max(1.0 - v, 0.0), 0.8) + 0.35;
            float cone = max(abs(p.x - mid) - wide, max(p.y - 1.8, -6.2 - p.y)) * 0.85;
            float2 q = abs(p - float2(0.0, 2.0)) - float2(4.1, 0.35);
            float brim = length(max(q, float2(0.0, 0.0))) + min(max(q.x, q.y), 0.0) - 1.35;
            float pom = length(p - float2(-(3.2 + uv.x * 2.0) - 0.3, -6.0)) - 1.75;
            float a_cone = saturate(0.5 - cone / px), a_brim = saturate(0.5 - brim / px), a_pom = saturate(0.5 - pom / px);
            float side = saturate((p.x - mid) / max(wide, 0.5) * 0.5 + 0.5);
            c = c * (1.08 - 0.40 * side);
            c = lerp(c, white * (1.0 - 0.13 * saturate((p.y - 2.0) / 1.5)), a_brim);
            c = lerp(c, white * (1.0 - 0.13 * saturate((p.y + 6.0) / 1.7)), a_pom);
            sc = max(a_cone, max(a_brim, a_pom));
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
            c = lerp(c * (1.05 - 0.10 * saturate(p.y * 0.3)), c * 0.62, a_hole);
            c = lerp(c, color.rgb * 1.14, a_knot);
            sc = max(saturate(0.5 - min(loop, tail) / px), a_knot);
        }
        if (sc < 0.004) return none;
        float a = color.a * sc;
        return float4(saturate(c) * a, a);
    }
    if (kind > 27.5 && kind < 28.5) { // snow on the composer (shader.metal, kind 28)
        float k0 = max(half_size.y * 2.0 - shape.x, 0.5) / 12.0, rad = shape.x / k0, wide = shape.z / k0;
        float xl = local.x + half_size.x, t = xl / (half_size.x * 2.0);
        float X = (shape.y + xl) / k0, y = (local.y + half_size.y) / k0 - 12.0;
        float4 q = border;
        float h = max(0.5 * (2.0 * q.y + (q.z - q.x) * t + (2.0 * q.x - 5.0 * q.y + 4.0 * q.z - q.w) * t * t + (3.0 * q.y - q.x - 3.0 * q.z + q.w) * t * t * t), 0.0);
        float edge = rad - min(min(X, wide - X), rad);
        float base = rad - sqrt(max(rad * rad - edge * edge, 0.0)); // the box's own top edge
        float some = saturate(h * 0.5);
        float top = h + ((face_noise(float2(X * 0.55, 3.0)) - 0.5) * 1.5 + (face_noise(float2(X * 0.16, 9.0)) - 0.5) * 1.8) * some;
        float hang = (0.7 + 2.2 * face_noise(float2(X * 0.13, 21.0))) * some; // over the edge, unevenly
        float px = max(fwidth(local.y) / k0, 0.25);
        float sc = saturate((y - base + top) / px + 0.5) * saturate((base + hang - y) / px + 0.5) * saturate(h * 2.0);
        if (sc < 0.004) return none;
        float k = saturate((y - base + top) / max(top + hang, 1.0)); // 0 its top, 1 its underside
        float dark = uv.x;
        float3 lit = lerp(float3(1.0, 1.0, 1.0), float3(0.955, 0.972, 1.0), dark);
        float3 low = lerp(float3(0.66, 0.74, 0.86), float3(0.56, 0.65, 0.80), dark);
        float3 c = lerp(lit, low, smoothstep(0.15, 1.0, k) * 0.85);
        c = lerp(c, low, (1.0 - dark) * 0.75 * (1.0 - smoothstep(0.0, 1.3, y - base + top))); // white on white: a thin edge
        float speck = face_noise(float2(X, y) * 1.9) - 0.5;
        c = saturate(c + speck * 0.10);
        float a = color.a * sc;
        return float4(c * a, a);
    }
    if (kind > 26.5 && kind < 27.5) { // analytical radial launch ring (shader.metal, kind 27)
        float r = length(local);
        float raa = max(fwidth(r), 0.5);
        float r_out = max(shape.x, 4.0);
        float outer_cov = 1.0 - smoothstep(-raa * 0.5, raa * 0.5, r - r_out);
        if (outer_cov < 0.002) return none;

        float r_hub = shape.y;
        float rim_w = max(uv.y, 1.0);
        float r_track = max(r_out - rim_w, r_hub + 2.0);
        float glass = shape.z >= 1.5 ? 1.0 : 0.0;
        float dark = (shape.z - glass * 2.0) > 0.5 ? 1.0 : 0.0;
        float count = max(border.x, 1.0);
        float sel_turn = border.y;
        float sel_a = saturate(border.z);
        float rim_turn = border.w;

        float turn = fract(atan2(local.x, -local.y) / 6.28318531 + 1.0);
        float da_sel = abs(fract(turn - sel_turn + 0.5) - 0.5);
        float da_rim = abs(fract(turn - rim_turn + 0.5) - 0.5);

        float in_hub = 1.0 - smoothstep(-raa * 0.5, raa * 0.5, r - r_hub);
        float in_bezel = smoothstep(-raa * 0.5, raa * 0.5, r - r_track);
        float in_track = saturate((1.0 - in_hub) * (1.0 - in_bezel));

        float3 track_rgb = color.rgb;
        float3 bezel_rgb = dark > 0.5 ? track_rgb * 0.68 : track_rgb * 0.935;
        float3 hub_rgb = dark > 0.5 ? track_rgb * 0.78 : track_rgb * 0.972;

        float3 rgb = track_rgb * in_track + bezel_rgb * in_bezel + hub_rgb * in_hub;
        float base_a = glass > 0.5
            ? (0.10 * in_track + 0.24 * in_bezel + 0.28 * in_hub)
            : 0.985;
        float4 col = float4(rgb * base_a, base_a);

        float half_w = 0.5 / count;
        float wedge_edge = (da_sel - half_w) * 6.28318531 * r;
        float wedge_cov = (1.0 - smoothstep(-raa * 0.5, raa * 0.5, wedge_edge)) * in_track * sel_a;
        if (wedge_cov > 0.001) {
            float3 w_rgb = dark > 0.5 ? float3(1.0, 1.0, 1.0) : float3(0.0, 0.0, 0.0);
            float w_a = wedge_cov * (glass > 0.5 ? (dark > 0.5 ? 0.17 : 0.12) : (dark > 0.5 ? 0.085 : 0.065));
            col = float4(w_rgb * w_a, w_a) + col * (1.0 - w_a);

            float rim_hi = (1.0 - smoothstep(0.0, 1.05, abs(r - (r_track - 0.55)))) * wedge_cov;
            float hi_a = rim_hi * (dark > 0.5 ? 0.24 : 0.14);
            col = float4(w_rgb * hi_a, hi_a) + col * (1.0 - hi_a);
        }

        float3 ink = dark > 0.5 ? float3(1.0, 1.0, 1.0) : float3(0.0, 0.0, 0.0);
        if (count > 1.5 && in_track > 0.001) {
            float div_t = abs(fract(turn * count) - 0.5) / count;
            float div_dist = div_t * 6.28318531 * r;
            float div_cov = (1.0 - smoothstep(0.45 - raa * 0.5, 0.45 + raa * 0.5, div_dist)) * in_track;
            float da = div_cov * (glass > 0.5 ? (dark > 0.5 ? 0.13 : 0.11) : (dark > 0.5 ? 0.08 : 0.075));
            col = float4(ink * da, da) + col * (1.0 - da);
        }

        float b_out = 1.0 - smoothstep(0.45 - raa * 0.5, 0.45 + raa * 0.5, abs(r - (r_out - 0.5)));
        float b_seam = 1.0 - smoothstep(0.45 - raa * 0.5, 0.45 + raa * 0.5, abs(r - r_track));
        float b_hub = 1.0 - smoothstep(0.45 - raa * 0.5, 0.45 + raa * 0.5, abs(r - r_hub));
        float b_groove = 1.0 - smoothstep(0.45 - raa * 0.5, 0.45 + raa * 0.5, abs(r - (r_hub - 2.6)));
        float hair_a = saturate(
            b_out * (dark > 0.5 ? 0.15 : 0.11) +
            b_seam * (dark > 0.5 ? 0.075 : 0.065) +
            b_hub * (dark > 0.5 ? 0.15 : 0.11) +
            b_groove * (dark > 0.5 ? 0.05 : 0.04)
        );
        if (hair_a > 0.001) {
            col = float4(ink * hair_a, hair_a) + col * (1.0 - hair_a);
        }

        if (sel_a > 0.002) {
            float r_arc = r_track + rim_w * 0.50;
            float arc_hr = max(rim_w * 0.29, 1.0);
            float arc_half = (0.5 / count) * 0.80;
            float d_ang = max(da_rim - arc_half, 0.0) * 6.28318531 * r_arc;
            float d_rad = abs(r - r_arc);
            float d_arc = length(float2(d_ang, d_rad)) - arc_hr;
            float arc_cov = (1.0 - smoothstep(-raa * 0.5, raa * 0.5, d_arc)) * sel_a;
            if (arc_cov > 0.001) {
                float3 arc_rgb = dark > 0.5 ? float3(0.92, 0.92, 0.94) : float3(0.11, 0.11, 0.13);
                float aa_arc = arc_cov * (dark > 0.5 ? 0.80 : 0.72);
                col = float4(arc_rgb * aa_arc, aa_arc) + col * (1.0 - aa_arc);
            }
        }

        return col * (outer_cov * color.a);
    }
    if (kind > 25.5 && kind < 26.5) { // a glyph at a message's moving cut (user_fold.odin)
        float near_cut = 1.0 - saturate((border.x - screen.y) / max(border.y, 1.0));
        float s = border.z * near_cut * near_cut;
        float2 lo = uv_bounds.xy, hi = uv_bounds.zw;
        float2 duv = (hi - lo) / max(half_size * 2.0, float2(1e-3, 1e-3));
        float side = min(abs(s) * 0.16, 1.4);
        float j = fract(52.9829189 * fract(dot(pixel, float2(0.06711056, 0.00583715))));
        float3 ch = float3(0.0, 0.0, 0.0);
        float wsum = 0.0;
        for (int i = 0; i < 16; i++) {
            float f = (float(i) + j) / 16.0;
            float w = 1.0 - f * 0.75;
            float x = uv.x + ((i & 1) == 0 ? side * f : -side * f) * duv.x;
            float yr = uv.y + s * f * duv.y, yg = uv.y + s * f * 0.8 * duv.y, yb = uv.y + s * (f * 0.75 - 0.15) * duv.y;
            if (x >= lo.x && x <= hi.x) {
                if (yr >= lo.y && yr <= hi.y) ch.x += w * TEX(atlas, float2(x, yr)).r;
                if (yg >= lo.y && yg <= hi.y) ch.y += w * TEX(atlas, float2(x, yg)).r;
                if (yb >= lo.y && yb <= hi.y) ch.z += w * TEX(atlas, float2(x, yb)).r;
            }
            wsum += w;
        }
        ch = ch / wsum;
        float m = max(ch.x, max(ch.y, ch.z));
        if (m < 0.002) return none;
        float lum = dot(color.rgb, float3(0.2126, 0.7152, 0.0722));
        float a = pow(m, lerp(1.0, 0.80, smoothstep(0.20, 0.82, lum))) * color.a;
        float d = (ch.x - ch.z) / m; // > 0 the tail, < 0 the lead
        float3 tint = d > 0.0 ? float3(1.0, 0.30, 0.34) : float3(0.28, 0.52, 1.0);
        float3 rgb = lerp(color.rgb, tint, saturate(abs(d) * 1.2) * saturate(abs(s) * 0.3));
        return float4(rgb * a, a);
    }
    if (kind > 24.5 && kind < 25.5) { // streaming Soft Mask glyph (stream_soft_mask.odin)
        float dist_behind = (border.y < 0.0) ? (screen.x - border.x) : (border.x - screen.x);
        if (dist_behind <= 0.0) return none;
        float p = saturate(dist_behind / max(abs(border.y), 1.0));
        float u = 1.0 - p;
        float opacity = 1.0 - u * u * u;
        float blur_pt = shape.z * pow(u, 2.8);
        float2 lo = uv_bounds.xy, hi = uv_bounds.zw;
        float g = 0.0;
        if (blur_pt > 0.04) {
            float2 r = float2(blur_pt, blur_pt) * ((hi - lo) / max(half_size * 2.0, float2(1e-3, 1e-3)));
            float2 ri = r * 0.52, rd = r * 0.72;
            float2 p0 = uv;
            g += (p0.x >= lo.x && p0.x <= hi.x && p0.y >= lo.y && p0.y <= hi.y) ? TEX(atlas, p0).r * 0.20 : 0.0;
            float2 o1 = uv + float2( ri.x, 0.0); g += (o1.x >= lo.x && o1.x <= hi.x && o1.y >= lo.y && o1.y <= hi.y) ? TEX(atlas, o1).r * 0.11 : 0.0;
            float2 o2 = uv + float2(-ri.x, 0.0); g += (o2.x >= lo.x && o2.x <= hi.x && o2.y >= lo.y && o2.y <= hi.y) ? TEX(atlas, o2).r * 0.11 : 0.0;
            float2 o3 = uv + float2(0.0,  ri.y); g += (o3.x >= lo.x && o3.x <= hi.x && o3.y >= lo.y && o3.y <= hi.y) ? TEX(atlas, o3).r * 0.11 : 0.0;
            float2 o4 = uv + float2(0.0, -ri.y); g += (o4.x >= lo.x && o4.x <= hi.x && o4.y >= lo.y && o4.y <= hi.y) ? TEX(atlas, o4).r * 0.11 : 0.0;
            float2 o5 = uv + float2( r.x,  0.0); g += (o5.x >= lo.x && o5.x <= hi.x && o5.y >= lo.y && o5.y <= hi.y) ? TEX(atlas, o5).r * 0.05 : 0.0;
            float2 o6 = uv + float2(-r.x,  0.0); g += (o6.x >= lo.x && o6.x <= hi.x && o6.y >= lo.y && o6.y <= hi.y) ? TEX(atlas, o6).r * 0.05 : 0.0;
            float2 o7 = uv + float2(0.0,   r.y); g += (o7.x >= lo.x && o7.x <= hi.x && o7.y >= lo.y && o7.y <= hi.y) ? TEX(atlas, o7).r * 0.05 : 0.0;
            float2 o8 = uv + float2(0.0,  -r.y); g += (o8.x >= lo.x && o8.x <= hi.x && o8.y >= lo.y && o8.y <= hi.y) ? TEX(atlas, o8).r * 0.05 : 0.0;
            float2 o9 = uv + float2( rd.x,  rd.y); g += (o9.x >= lo.x && o9.x <= hi.x && o9.y >= lo.y && o9.y <= hi.y) ? TEX(atlas, o9).r * 0.04 : 0.0;
            float2 o10 = uv + float2(-rd.x,  rd.y); g += (o10.x >= lo.x && o10.x <= hi.x && o10.y >= lo.y && o10.y <= hi.y) ? TEX(atlas, o10).r * 0.04 : 0.0;
            float2 o11 = uv + float2( rd.x, -rd.y); g += (o11.x >= lo.x && o11.x <= hi.x && o11.y >= lo.y && o11.y <= hi.y) ? TEX(atlas, o11).r * 0.04 : 0.0;
            float2 o12 = uv + float2(-rd.x, -rd.y); g += (o12.x >= lo.x && o12.x <= hi.x && o12.y >= lo.y && o12.y <= hi.y) ? TEX(atlas, o12).r * 0.04 : 0.0;
        } else if (uv.x >= lo.x && uv.x <= hi.x && uv.y >= lo.y && uv.y <= hi.y) {
            g = TEX(atlas, uv).r;
        }
        float lum = dot(color.rgb, float3(0.2126, 0.7152, 0.0722));
        float a = (g <= 0.0 ? 0.0 : pow(g, lerp(1.0, 0.80, smoothstep(0.20, 0.82, lum)))) * color.a * opacity;
        return float4(color.rgb * a, a);
    }
    if (kind > 22.5 && kind < 23.5) return face_shade(local, half_size, color, uv, border, shape.z);
    if ((kind > 11.5 && kind < 12.5) || (kind > 13.5 && kind < 14.5)) { // a video's frame; a picture at full size
#ifdef HAS_MEDIA // Linux (plat_gl.c)
        bool vid = kind < 13.0;
        vec2 fp = uv_fw * vec2(vid ? textureSize(video, 0) : textureSize(whole, 0));
        float lod = log2(max(max(fp.x, fp.y), 1.0));
        vec4 pic = (vid ? textureLod(video, uv, lod) : textureLod(whole, uv, lod)) * (color.a * cov);
        if (shape.y > 0.0 && border.a > 0.0) {
            float ba = border.a * smoothstep(-aa * 0.5, aa * 0.5, d + shape.y) * cov;
            return vec4(border.rgb * ba, ba) + pic * (1.0 - ba);
        }
        return pic;
#else
        return none;
#endif
    }
    if (kind > 10.5) { // film grain
        if (shape.x <= 0.0) cov = 1.0;
        float2 cell = uv.y > 0.0 ? floor(screen / uv.y) : floor(pixel);
        uint qx = uint(int(cell.x) + 32768), qy = uint(int(cell.y) + 32768);
        uint h = qx * 1597334677u ^ qy * 3812015801u;
        h = (h ^ (h >> 16u)) * 0x45d9f3bu;
        h ^= h >> 16u;
        uint h2 = h * 0x2c1b3c6du;
        h2 ^= h2 >> 15u;
        float n = float(h & 0xffffu) / 65535.0 + float(h2 >> 16u) / 65535.0 - 1.0;
        if (shape.z > 0.0) {
            float a = abs(n) * uv.x * cov * color.a, c = n > 0.0 ? a : 0.0;
            return float4(c, c, c, a);
        }
        float a = color.a * cov;
        return float4(saturate(color.rgb + n * uv.x) * a, a);
    }
    if (kind > 2.5) { // an image
        if (kind > 3.5) return none;
        float2 atlas_sz = float2(4096.0, 4096.0) / img_k;
        uv = uv * img_k;
        uv_fw = uv_fw * img_k;
        uv_bounds = uv_bounds * img_k;
        float2 fp = uv_fw * atlas_sz;
        float4 tex;
        if (max(fp.x, fp.y) > 1.25) {
            float2 half_px = float2(0.5, 0.5) / atlas_sz;
            float2 uv_min = uv_bounds.xy + half_px;
            float2 uv_max = max(uv_min, uv_bounds.zw - half_px);
            float2 o = uv_fw * 0.25;
            tex = 0.25 * (
                TEX(images, clamp(uv + float2(-o.x, -o.y), uv_min, uv_max)) +
                TEX(images, clamp(uv + float2( o.x, -o.y), uv_min, uv_max)) +
                TEX(images, clamp(uv + float2(-o.x,  o.y), uv_min, uv_max)) +
                TEX(images, clamp(uv + float2( o.x,  o.y), uv_min, uv_max))
            );
        } else {
            tex = TEX(images, uv);
        }
        float a = tex.a * color.a * cov;
        float3 pm = tex.rgb * a;
        if (shape.y > 0.0 && border.a > 0.0) {
            float ba = border.a * smoothstep(-aa * 0.5, aa * 0.5, d + shape.y) * cov;
            return float4(border.rgb * ba + pm * (1.0 - ba), ba + a * (1.0 - ba));
        }
        return float4(pm, a);
    }
    if (kind > 1.5) { // a soft shadow
        float sigma = max(shape.z * 0.5, 0.5);
        float a = color.a * 0.5 * (1.0 - erf1(d / (sigma * 1.41421356)));
        return float4(color.rgb * a, a);
    }
    if (kind > 0.5) { // a glyph: light ink on dark gets a little more weight
        float g = TEX(atlas, uv).r;
        if (kind > 1.2 && kind < 1.3) { // a logo that turns lies between the texels: the average of those under the pixel
            g = 0.0;
            for (int i = 0; i < 16; i++) g += TEX(atlas, uv + uv_fw * (float2(fmod(float(i), 4.0), floor(float(i) / 4.0)) * 0.25 - 0.375)).r / 16.0;
        }
        float lum = dot(color.rgb, float3(0.2126, 0.7152, 0.0722));
        float a = (g <= 0.0 ? 0.0 : pow(g, lerp(1.0, 0.80, smoothstep(0.20, 0.82, lum)))) * color.a;
        return float4(color.rgb * a, a);
    }
    float fa = color.a * cov;
    float4 col = float4(color.rgb * fa, fa);
    if (shape.y > 0.0 && border.a > 0.0) {
        float ba = border.a * smoothstep(-aa * 0.5, aa * 0.5, d + shape.y) * cov;
        return float4(border.rgb * ba, ba) + col * (1.0 - ba);
    }
    return col;
}

// Clips to the quad's own rectangle, and fades toward an edge with more to scroll.
STATIC float4 masked(float4 c, float2 p, float4 clip, float4 fade) {
    if (clip.z > 0.0 && clip.w > 0.0 && (p.x < clip.x || p.y < clip.y || p.x > clip.x + clip.z || p.y > clip.y + clip.w)) return float4(0.0, 0.0, 0.0, 0.0);
    if (fade.z > 0.0) {
        float t0 = saturate((p.y - fade.x) / fade.z), t1 = saturate((fade.y - p.y) / fade.z);
        c = c * ((1.0 - floor(fade.w / 256.0) / 255.0 * (1.0 - t0)) * (1.0 - fmod(fade.w, 256.0) / 255.0 * (1.0 - t1)));
    }
    if (cut.y > 0.0) c = c * saturate((cut.x + cut.y - p.y) / cut.y);
    if (cut.w > 0.0) c = c * saturate((p.y - cut.z + cut.w) / cut.w);
    return c;
}

#ifdef HLSL
float4 ps_main(V v) : SV_Target {
    float4 c = shade(v.at.xy, v.at.zw, v.uv.xy, v.uv.zw, v.color, v.border, v.shape, v.pos.xy, v.uv_bounds);
    return masked(c, v.at.zw, v.clip, v.fade);
}
#else
void main() {
    vec4 c = shade(v_at.xy, v_at.zw, v_uv.xy, v_uv.zw, v_color, v_border, v_shape, gl_FragCoord.xy, v_uv_bounds);
    o_color = masked(c, v_at.zw, v_clip, v_fade);
}
#endif
#endif
