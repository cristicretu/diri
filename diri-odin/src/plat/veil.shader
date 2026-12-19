// The blur under the model names, the permission names and the waiting agents on Linux (GLES 3) and
// Windows (Direct3D 11): composer_blur.metal's veil, in the words both languages share. One program,
// three uses: halve the page, blur it along one axis, and lay it over the sheet.

#ifdef HLSL
#define fract frac
cbuffer B : register(b1) { float4 b_rect; float4 b_view; float4 b_sheet; float4 b_bg; float4 b_step; };
Texture2D src : register(t2);
SamplerState src_s : register(s2);
#define TEX(uv) src.SampleLevel(src_s, uv, 0)
struct V { float4 pos : SV_Position; float4 at : TEXCOORD0; }; // logical point, and 0..1 in the rect, down
#else
precision highp float;
precision highp int;
#define float2 vec2
#define float3 vec3
#define float4 vec4
#define lerp mix
uniform vec4 b_rect;  // what is covered, in the view's units: x y w h
uniform vec4 b_view;  // w h; corner radius of the sheet; 0 halve, 1 blur, 2 lay over
uniform vec4 b_sheet; // x y w h
uniform vec4 b_bg;    // the sheet's colour; how far in it is, 0 to 1
uniform vec4 b_step;  // one texel of src, x and y (blur: along one axis only); sigma in texels
#ifndef VERTEX
uniform sampler2D src;
in vec4 v_at;
out vec4 o_color;
#define TEX(uv) textureLod(src, uv, 0.0)
#else
out vec4 v_at;
#endif
#endif

#ifdef HLSL
V blur_vs(uint vid : SV_VertexID) {
    float2 c = float2(vid & 1, vid >> 1);
    V o;
    float2 p = b_rect.xy + c * b_rect.zw;
    o.pos = float4(p.x / b_view.x * 2.0 - 1.0, 1.0 - p.y / b_view.y * 2.0, 0.0, 1.0);
    o.at = float4(p, c);
    return o;
}
#elif defined(VERTEX)
void main() {
    vec2 c = vec2(gl_VertexID & 1, gl_VertexID >> 1);
    vec2 p = b_rect.xy + c * b_rect.zw;
    gl_Position = vec4(p.x / b_view.x * 2.0 - 1.0, 1.0 - p.y / b_view.y * 2.0, 0.0, 1.0);
    v_at = vec4(p, c.x, 1.0 - c.y); // GL's textures count up
}
#endif

#if defined(HLSL) || !defined(VERTEX)
float4 page(float2 uv) { // nothing outside it, as Metal's clamp_to_zero
    if (uv.x < 0.0 || uv.y < 0.0 || uv.x > 1.0 || uv.y > 1.0) return float4(0.0, 0.0, 0.0, 0.0);
    return TEX(uv);
}
float sheet_edge(float2 p, float2 b, float r) {
    float rr = min(r, min(b.x, b.y));
    float2 q = abs(p) - b + float2(rr, rr);
    return min(max(q.x, q.y), 0.0) + length(max(q, float2(0.0, 0.0))) - rr;
}
float4 blur_shade(float2 p, float2 uv, float2 pixel) {
    if (b_view.w < 0.5) {
        float2 o = b_step.xy * 0.5;
        return 0.25 * (page(uv + float2(-o.x, -o.y)) + page(uv + float2(o.x, -o.y)) + page(uv + float2(-o.x, o.y)) + page(uv + float2(o.x, o.y)));
    }
    if (b_view.w < 1.5) { // every texel out to 3 sigma, two to a fetch
        float k = -0.5 / (b_step.z * b_step.z), total = 1.0;
        float4 sum = page(uv);
        int reach = int(min(ceil(b_step.z * 3.0), 48.0));
        for (int i = 1; i <= reach; i += 2) {
            float f = float(i), a = exp(k * f * f), b = exp(k * (f + 1.0) * (f + 1.0));
            float2 off = b_step.xy * (f + b / (a + b));
            sum += (page(uv + off) + page(uv - off)) * (a + b);
            total += 2.0 * (a + b);
        }
        return sum / total;
    }
    float d = sheet_edge(p - b_sheet.xy - b_sheet.zw * 0.5, b_sheet.zw * 0.5, b_view.z);
    float cov = 1.0 - smoothstep(-0.5, 0.5, d);
    float4 b = page(uv);
    float dither = fract(52.9829189 * fract(dot(pixel, float2(0.06711056, 0.00583715)))) - 0.5;
    float3 rgb = lerp(b.rgb + b_bg.rgb * (1.0 - b.a), b_bg.rgb, 0.5 * b_bg.a) + dither / 255.0;
    return float4(max(rgb, float3(0.0, 0.0, 0.0)), 1.0) * (cov * smoothstep(0.0, 0.2, b_bg.a));
}
#ifdef HLSL
float4 blur_ps(V v) : SV_Target { return blur_shade(v.at.xy, v.at.zw, v.pos.xy); }
#else
void main() { o_color = blur_shade(v_at.xy, v_at.zw, gl_FragCoord.xy); }
#endif
#endif
