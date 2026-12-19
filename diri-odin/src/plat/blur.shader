// The blur of the Linux and Windows windows: composer_blur.metal's, pass for pass, in the words GLSL
// and HLSL share (quad.shader). plat_blur.h fills `u` and says what order the passes run in.
// Every position counts from the top left; GL's pictures stand on their heads, so AT turns them.

#ifdef HLSL
#define STATIC static
#define fract frac
cbuffer B : register(b0) { float4 u[6]; };
Texture2D sharp : register(t0);
Texture2D soft : register(t1);
SamplerState smp : register(s1); // linear, held at the edge: the pictures keep a clear rim, so past it is nothing
#define AT(t, p) t.SampleLevel(smp, p, 0)
struct B2P { float4 pos : SV_Position; float2 at : TEXCOORD0; };
#else
precision highp float;
precision highp int;
#define float2 vec2
#define float3 vec3
#define float4 vec4
#define STATIC
#define lerp mix
#define saturate(x) clamp(x, 0.0, 1.0)
uniform vec4 u[6];
#define AT(t, p) texture(t, vec2((p).x, 1.0 - (p).y))
#ifdef VERTEX
out vec2 v_at;
#else
in vec2 v_at;
uniform sampler2D sharp;
uniform sampler2D soft;
out vec4 o_color;
#endif
#endif

// u[0].xy the target's size, u[1] the rectangle to cover.
#ifdef HLSL
B2P blur_vs(uint vid : SV_VertexID) {
    B2P o;
    o.at = u[1].xy + float2(vid & 1, vid >> 1) * u[1].zw;
    o.pos = float4(o.at.x / u[0].x * 2.0 - 1.0, 1.0 - o.at.y / u[0].y * 2.0, 0.0, 1.0);
    return o;
}
#elif defined(VERTEX)
void main() {
    v_at = u[1].xy + vec2(gl_VertexID & 1, gl_VertexID >> 1) * u[1].zw;
    gl_Position = vec4(v_at.x / u[0].x * 2.0 - 1.0, 1.0 - v_at.y / u[0].y * 2.0, 0.0, 1.0);
}
#endif

// To half the size. u[2].xy one texel of the picture read.
#if defined(HLSL) || defined(DOWN)
STATIC float4 down(float2 at) {
    float2 o = u[2].xy * 0.5;
    return 0.25 * (AT(sharp, at + float2(-o.x, -o.y)) + AT(sharp, at + float2(o.x, -o.y)) + AT(sharp, at + float2(-o.x, o.y)) + AT(sharp, at + float2(o.x, o.y)));
}
#endif

// A Gaussian along one axis. u[2].xy one step, z its spread, w > 0: sigma in texels instead;
// u[3].xy the part of the picture that is used.
#if defined(HLSL) || defined(AXIS)
STATIC float4 axis(float2 at) {
    float2 p = at * u[3].xy;
    if (u[2].w > 0.0) { // every texel out to 3 sigma, two to a fetch
        float k = -0.5 / (u[2].w * u[2].w);
        float4 sum = AT(sharp, p);
        float total = 1.0;
        int reach = min(int(ceil(u[2].w * 3.0)), 48);
        for (int i = 1; i <= reach; i += 2) {
            float a = exp(k * float(i * i)), b = exp(k * float((i + 1) * (i + 1)));
            float2 off = u[2].xy * (float(i) + b / (a + b));
            sum += (AT(sharp, p + off) + AT(sharp, p - off)) * (a + b);
            total += 2.0 * (a + b);
        }
        return sum / total;
    }
    float2 d = u[2].xy * u[2].z;
    return AT(sharp, p) * 0.199471
        + (AT(sharp, p + d * 1.407484) + AT(sharp, p - d * 1.407484)) * 0.297461
        + (AT(sharp, p + d * 3.310676) + AT(sharp, p - d * 3.310676)) * 0.088229
        + (AT(sharp, p + d * 5.219420) + AT(sharp, p - d * 5.219420)) * 0.014574;
}
#endif

// Onto the window. u[0].z the sheet's corner radius, w the crossfade's height; u[2].xy where the
// pictures start, zw their size; u[3] the sheet; u[4] stack_y0, box_y0, box_y1, top strength;
// u[5] the sheet's colour, and the veil.
#if defined(HLSL) || defined(COMP)
STATIC float dither(float2 p) { return fract(52.9829189 * fract(dot(p, float2(0.06711056, 0.00583715)))) - 0.5; }
STATIC float ease(float t) { return t * t * (3.0 - 2.0 * t); }
STATIC float4 comp(float2 p, float2 pixel) {
    float cov = 1.0;
    if (u[0].z > 0.0 && u[3].z > 0.0 && u[3].w > 0.0) { // inside the sheet's round corners
        float2 b = u[3].zw * 0.5;
        float r = min(u[0].z, min(b.x, b.y));
        float2 q = abs(p - u[3].xy - b) - b + float2(r, r);
        cov = 1.0 - smoothstep(-0.5, 0.5, min(max(q.x, q.y), 0.0) + length(max(q, float2(0.0, 0.0))) - r);
    }
    float2 at = (p - u[2].xy) / u[2].zw;
    float3 bg = u[5].rgb;
    float veil = u[5].w;
    float4 deep = AT(soft, at);
    if (veil > 0.0) { // behind the model and permission names: opaque from early on, while the blur is still slight
        float3 c = lerp(deep.rgb + bg * (1.0 - deep.a), bg, 0.5 * veil) + dither(pixel) / 255.0;
        return float4(max(c, float3(0.0, 0.0, 0.0)), 1.0) * (cov * smoothstep(0.0, 0.2, veil));
    }

    float top = u[1].y, bottom = u[1].y + u[1].w, y = p.y;
    float hi = u[4].w;
    bool head = hi > 0.001;
    float in_by = head ? bottom - y : y - top; // from the edge where the page is still sharp
    float py = saturate(in_by / max(bottom - top, 1.0));
    float prog = smoothstep(0.0, head ? 0.68 : 0.72, py);
    float rp = lerp(0.55, 1.55, saturate(py * 2.2));
    float2 r = float2(rp, rp) / u[2].zw;
    float4 light = (AT(sharp, at) * 2.0 + AT(sharp, at + float2(r.x, r.y)) + AT(sharp, at + float2(-r.x, r.y))
        + AT(sharp, at + float2(r.x, -r.y)) + AT(sharp, at + float2(-r.x, -r.y))) / 6.0;
    float4 col = lerp(light, deep, prog);
    if (u[0].w > 0.01) col *= smoothstep(0.0, u[0].w, in_by * 1.4);

    float wash; // the sheet's colour over it
    if (head) {
        float hdr = u[4].x, mid = u[4].z;
        if (y >= hdr) wash = 0.34 * ease(saturate((bottom - y) / max(bottom - hdr, 1.0)));
        else if (y >= mid) wash = lerp(0.34, 0.76, saturate((hdr - y) / max(hdr - mid, 1.0)));
        else wash = lerp(0.76, 0.94, ease(saturate((mid - y) / max(mid - top, 1.0))));
        wash *= saturate(hi);
    } else {
        float b0 = u[4].y, b1 = u[4].z;
        if (y <= b0) wash = 0.42 * ease(saturate((y - top) / max(b0 - top, 1.0)));
        else if (y <= b1) wash = lerp(0.42, 0.78, saturate((y - b0) / max(b1 - b0, 1.0)));
        else wash = lerp(0.78, 0.98, ease(saturate((y - b1) / max(bottom - b1, 1.0))));
    }
    float4 c = (float4(bg * wash, wash) + col * (1.0 - wash)) * cov;
    return float4(max(c.rgb + dither(pixel) / 255.0 * step(0.004, c.a), float3(0.0, 0.0, 0.0)), c.a);
}
#endif

#ifdef HLSL
float4 down_ps(B2P v) : SV_Target { return down(v.at); }
float4 axis_ps(B2P v) : SV_Target { return axis(v.at); }
float4 comp_ps(B2P v) : SV_Target { return comp(v.at, v.pos.xy); }
#elif defined(DOWN)
void main() { o_color = down(v_at); }
#elif defined(AXIS)
void main() { o_color = axis(v_at); }
#elif defined(COMP)
void main() { o_color = comp(v_at, gl_FragCoord.xy); }
#endif
