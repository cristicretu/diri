// The one shader of the Linux (GLES 3) and Windows (Direct3D 11) windows: shader.metal's quads,
// kind for kind, in the words both languages share. HLSL is defined when fxc reads it; VERTEX picks
// the stage for GLSL.

#ifdef HLSL
#define STATIC static
#define TEX(t, uv) t.SampleLevel(t##_s, uv, 0)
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
#define TEX(t, uv) texture(t, uv)
#endif

#ifdef HLSL
cbuffer U : register(b0) { float2 viewport; float scale; float pad_; };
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
};
#else
uniform vec4 u_view; // width, height, scale
#define viewport u_view.xy
#define scale u_view.z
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
out vec4 o_color;
#endif
VARY vec4 v_at;
VARY vec4 v_uv;
flat VARY vec4 v_color;
flat VARY vec4 v_border;
flat VARY vec4 v_shape;
flat VARY vec4 v_clip;
flat VARY vec4 v_fade;
#endif

#if defined(HLSL) || defined(VERTEX)
// shape: corner radius, border width, blur, kind. Glyphs and images sit on whole pixels; the rest
// gets room for its soft edge.
STATIC float2 corner_at(float4 rect, float4 shape, float2 c) {
    if ((shape.w > 0.5 && shape.w < 1.5) || shape.w > 2.5)
        return floor(rect.xy * scale + 0.502) / scale + c * rect.zw;
    float pad = shape.w > 1.5 ? shape.z * 2.5 + 2.0 : 1.0;
    return rect.xy - pad + c * (rect.zw + pad * 2.0);
}
#ifdef HLSL
V vs_main(Quad q) {
    float2 c = float2(q.vid & 1, q.vid >> 1);
    float2 p = corner_at(q.rect, q.shape, c);
    V o;
    o.pos = float4(p.x / viewport.x * 2.0 - 1.0, 1.0 - p.y / viewport.y * 2.0, 0.0, 1.0);
    o.at = float4(p - q.rect.xy - q.rect.zw * 0.5, p);
    o.uv = float4(lerp(q.uv.xy, q.uv.zw, c), q.rect.zw * 0.5);
    o.color = q.color; o.border = q.border; o.shape = q.shape; o.clip = q.clip; o.fade = q.fade;
    return o;
}
#else
void main() {
    vec2 c = vec2(gl_VertexID & 1, gl_VertexID >> 1);
    vec2 p = corner_at(a_rect, a_shape, c);
    gl_Position = vec4(p.x / viewport.x * 2.0 - 1.0, 1.0 - p.y / viewport.y * 2.0, 0.0, 1.0);
    v_at = vec4(p - a_rect.xy - a_rect.zw * 0.5, p);
    v_uv = vec4(mix(a_uv.xy, a_uv.zw, c), a_rect.zw * 0.5);
    v_color = a_color; v_border = a_border; v_shape = a_shape; v_clip = a_clip; v_fade = a_fade;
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

STATIC float4 shade(float2 local, float2 screen, float2 uv, float2 half_size, float4 color, float4 border, float4 shape, float2 pixel) {
    float kind = shape.w;
    float4 none = float4(0.0, 0.0, 0.0, 0.0);
    float d = box(local, half_size, shape.x);
    float aa = max(fwidth(d), 0.5);
    float wave_aa = max(fwidth(local.y), 0.5);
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
        float4 tex = TEX(images, uv);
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
    return c;
}

#ifdef HLSL
float4 ps_main(V v) : SV_Target {
    float4 c = shade(v.at.xy, v.at.zw, v.uv.xy, v.uv.zw, v.color, v.border, v.shape, v.pos.xy);
    return masked(c, v.at.zw, v.clip, v.fade);
}
#else
void main() {
    vec4 c = shade(v_at.xy, v_at.zw, v_uv.xy, v_uv.zw, v_color, v_border, v_shape, gl_FragCoord.xy);
    o_color = masked(c, v_at.zw, v_clip, v_fade);
}
#endif
#endif
