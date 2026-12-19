// Progressive bottom blur behind the floating chat composer (composer_blur.odin, composer_blur_bridge.m).
//
// Only the bottom strip of a scrolled chat pane is captured into a small 1x-logical premultiplied
// texture (transparent where no message drew, so it blends seamlessly over the translucent window
// sheet without ever painting a mismatched opaque band). A 2x tent downsample and a separable
// 17-texel Gaussian (9 bilinear fetches per axis) produce a smooth frosted blur on a tiny half-res
// texture (~1 MB total VRAM), then cblur_comp_fs crossfades progressively from sharp chat into
// frosted blur and fades smoothly into the sheet background down to the bottom edge.
#include <metal_stdlib>
using namespace metal;

struct CBlurDownU {
    float2 src_texel; // 1 / (src_w, src_h)
    float2 uv_scale;  // used_src_size / alloc_src_size
};

struct CBlurAxisU {
    float2 step;     // (1/w, 0) for H, (0, 1/h) for V
    float2 uv_max;   // used_size / alloc_size (clamp taps to valid region)
    float  scale;    // blur spread multiplier (1.0 = default)
    float  sigma;    // > 0: a true Gaussian of this many texels instead
};

// Matches CBlurCompU in composer_blur_bridge.m: 4-byte float members only, logical points.
struct CBlurCompU {
    float vp_w, vp_h;
    float draw_x, draw_y, draw_w, draw_h;         // screen rect
    float strip_x, strip_y, strip_w, strip_h;     // capture rect in tex_a
    float sheet_x, sheet_y, sheet_w, sheet_h;     // sheet bounds for rounded-corner clip
    float tex_a_w, tex_a_h;                       // allocated tex_a size in logical points
    float tex_h_w, tex_h_h;                       // allocated tex_half size in logical points (*2)
    float sheet_radius;
    float stack_y0;      // bottom: top of floating stack; top: header bottom (vp.y)
    float box_y0;        // bottom: top of composer box; top: pane top (sheet.y)
    float box_y1;        // bottom: bottom of composer box; top: header midpoint y
    float crossfade_h;   // overlap height where sharp chat fades out and blur fades in
    float bg_r, bg_g, bg_b; // effective sheet color for the progressive color-gradient blend
    float dark_mode;
    float top_strength;  // 0 = bottom composer blur; (0..1] = top header progressive blur
    float veil;          // > 0: even blur and wash over the whole rect, at this opacity
};

struct PassOut {
    float4 position [[position]];
    float2 uv;
};

// Full-region triangle strip for offscreen passes (downsample, H blur, V blur).
vertex PassOut cblur_pass_vs(uint vid [[vertex_id]]) {
    float2 c = float2(vid & 1, vid >> 1);
    PassOut o;
    o.position = float4(c.x * 2.0 - 1.0, 1.0 - c.y * 2.0, 0.0, 1.0);
    o.uv = c;
    return o;
}

constexpr sampler cblur_smp(filter::linear, address::clamp_to_zero);

// 2x tent/box downsample (4 bilinear fetches = smooth 4x4 pre-filter, kills 1px text shimmer).
fragment float4 cblur_down_fs(
    PassOut in [[stage_in]],
    constant CBlurDownU &u [[buffer(0)]],
    texture2d<float> src [[texture(0)]]
) {
    float2 uv = in.uv * u.uv_scale;
    float2 o = u.src_texel * 0.5;
    float4 c = src.sample(cblur_smp, uv + float2(-o.x, -o.y))
             + src.sample(cblur_smp, uv + float2( o.x, -o.y))
             + src.sample(cblur_smp, uv + float2(-o.x,  o.y))
             + src.sample(cblur_smp, uv + float2( o.x,  o.y));
    return c * 0.25;
}

// Smooth 11-texel Gaussian (sigma = 2.0 texels on 0.5x-logical = ~4.2pt + 2x prefilter)
// collapsed into 7 bilinear fetches: soft, legible progressive blur like Granola/iOS without
// obliterating content into featureless fog.
constant float G_W0 = 0.199471;
constant float G_W[3] = { 0.297461, 0.088229, 0.014574 };
constant float G_O[3] = { 1.407484, 3.310676, 5.219420 };

fragment float4 cblur_axis_fs(
    PassOut in [[stage_in]],
    constant CBlurAxisU &u [[buffer(0)]],
    texture2d<float> src [[texture(0)]]
) {
    float2 uv = in.uv * u.uv_max;
    if (u.sigma > 0.0) {
        // Every texel out to 3 sigma, two to a fetch.
        float k = -0.5 / (u.sigma * u.sigma);
        float4 sum = src.sample(cblur_smp, uv);
        float total = 1.0;
        int reach = min(int(ceil(u.sigma * 3.0)), 48);
        for (int i = 1; i <= reach; i += 2) {
            float a = exp(k * float(i * i)), b = exp(k * float((i + 1) * (i + 1)));
            float2 off = u.step * (float(i) + b / (a + b));
            sum += (src.sample(cblur_smp, uv + off) + src.sample(cblur_smp, uv - off)) * (a + b);
            total += 2.0 * (a + b);
        }
        return sum / total;
    }
    float4 acc = src.sample(cblur_smp, uv) * G_W0;
    float2 d = u.step * u.scale;
    for (int i = 0; i < 3; i++) {
        float2 off = d * G_O[i];
        acc += (src.sample(cblur_smp, uv + off) + src.sample(cblur_smp, uv - off)) * G_W[i];
    }
    return acc;
}

struct CompOut {
    float4 position [[position]];
    float2 screen_pos;
};

vertex CompOut cblur_comp_vs(uint vid [[vertex_id]], constant CBlurCompU &u [[buffer(0)]]) {
    float2 c = float2(vid & 1, vid >> 1);
    float2 pos = float2(u.draw_x, u.draw_y) + c * float2(u.draw_w, u.draw_h);
    CompOut o;
    o.position = float4((pos.x / u.vp_w) * 2.0 - 1.0, 1.0 - (pos.y / u.vp_h) * 2.0, 0.0, 1.0);
    o.screen_pos = pos;
    return o;
}

static inline float cblur_sd_rbox(float2 p, float2 b, float r) {
    float rr = min(r, min(b.x, b.y));
    float2 q = abs(p) - b + float2(rr);
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - rr;
}

static inline float cblur_dither(float2 p) {
    return fract(52.9829189 * fract(dot(p, float2(0.06711056, 0.00583715)))) - 0.5;
}

// Progressive blur + vertical gradient fade composited in-place inside the main render pass.
fragment float4 cblur_comp_fs(
    CompOut in [[stage_in]],
    constant CBlurCompU &u [[buffer(0)]],
    texture2d<float> tex_a [[texture(0)]],
    texture2d<float> tex_h [[texture(1)]]
) {
    float2 p = in.screen_pos;

    // Respect the sheet's rounded bottom corners so blurred chat never pokes outside.
    float cov = 1.0;
    if (u.sheet_radius > 0.0 && u.sheet_w > 0.0 && u.sheet_h > 0.0) {
        float2 ssz = float2(u.sheet_w, u.sheet_h);
        float2 sc = float2(u.sheet_x, u.sheet_y) + ssz * 0.5;
        float d = cblur_sd_rbox(p - sc, ssz * 0.5, u.sheet_radius);
        cov = 1.0 - smoothstep(-0.5, 0.5, d);
        if (cov < 0.002) discard_fragment();
    }

    float y = p.y;
    float blur_top = u.draw_y;
    float pane_bot = u.draw_y + u.draw_h;

    float2 rel = p - float2(u.strip_x, u.strip_y);
    float2 ta_sz = max(float2(u.tex_a_w, u.tex_a_h), float2(1.0));
    float2 th_sz = max(float2(u.tex_h_w, u.tex_h_h), float2(1.0));
    float2 uv_a = rel / ta_sz;
    float2 uv_h = rel / th_sz;

    // Behind the model and permission names (model_line.odin): opaque, so the sharp page is gone, from
    // early on, while the blur is still slight.
    if (u.veil > 0.0) {
        float4 b = tex_h.sample(cblur_smp, uv_h);
        float3 base = float3(u.bg_r, u.bg_g, u.bg_b);
        float3 rgb = mix(b.rgb + base * (1.0 - b.a), base, 0.5 * u.veil) + cblur_dither(in.position.xy) / 255.0;
        return float4(max(rgb, 0.0), 1.0) * (cov * smoothstep(0.0, 0.2, u.veil));
    }

    // True progressive blur across the whole dock (bottom composer or mirrored top header):
    //   sharp boundary -> light 1.2pt blur -> gentle 2.5pt blur -> ~4.5pt creamy optical blur.
    bool is_top = (u.top_strength > 0.001);
    float prog_span = max(pane_bot - blur_top, 1.0);
    float py = is_top ? saturate((pane_bot - y) / prog_span)
                      : saturate((y - blur_top) / prog_span);
    float prog = smoothstep(0.0, is_top ? 0.68 : 0.72, py);

    float4 deep = tex_h.sample(cblur_smp, uv_h);
    float4 col = deep;
    if (prog < 0.995) {
        // Light blur from tex_a whose radius itself grows smoothly with py.
        float r_pt = mix(0.55, 1.55, saturate(py * 2.2));
        float2 r = float2(r_pt, r_pt) / ta_sz;
        float4 light = (tex_a.sample(cblur_smp, uv_a) * 2.0
                      + tex_a.sample(cblur_smp, uv_a + float2( r.x,  r.y))
                      + tex_a.sample(cblur_smp, uv_a + float2(-r.x,  r.y))
                      + tex_a.sample(cblur_smp, uv_a + float2( r.x, -r.y))
                      + tex_a.sample(cblur_smp, uv_a + float2(-r.x, -r.y))) * (1.0 / 6.0);
        col = mix(light, deep, prog);
    }

    // Smooth crossfade-in over the transition band (leads sharp fade-out slightly to avoid dip).
    float dist_in = is_top ? (pane_bot - y) : (y - blur_top);
    float enter = u.crossfade_h > 0.01 ? smoothstep(0.0, u.crossfade_h, dist_in * 1.4) : 1.0;
    col *= enter;

    // Progressive color-gradient blend with the sheet background color:
    float scrim_a;
    if (is_top) {
        // Top header mirror:
        //   pane_bot .. hdr_bot  : 0.00 -> 0.34 smooth sheet-color wash approaching the header
        //   hdr_bot  .. hdr_mid  : 0.34 -> 0.76 creamy frosted veil behind the header baseline
        //   hdr_mid  .. blur_top : 0.76 -> 0.94 calm title legibility, melts into top sheet corners
        float s = saturate(u.top_strength);
        float hdr_bot = u.stack_y0;
        float hdr_mid = u.box_y1;
        if (y >= hdr_bot) {
            float t = saturate((pane_bot - y) / max(pane_bot - hdr_bot, 1.0));
            scrim_a = 0.34 * (t * t * (3.0 - 2.0 * t)) * s;
        } else if (y >= hdr_mid) {
            float t = saturate((hdr_bot - y) / max(hdr_bot - hdr_mid, 1.0));
            scrim_a = mix(0.34, 0.76, t) * s;
        } else {
            float t = saturate((hdr_mid - y) / max(hdr_mid - blur_top, 1.0));
            scrim_a = mix(0.76, 0.94, t * t * (3.0 - 2.0 * t)) * s;
        }
    } else {
        // Bottom composer dock:
        //   blur_top .. box_y0  : 0.00 -> 0.42 (smooth background color wash approaching the composer)
        //   box_y0   .. box_y1  : 0.42 -> 0.78 (calm, richer sheet tint behind the solid composer)
        //   box_y1   .. bottom  : 0.78 -> 0.98 (whisper-soft peek under the pill, melts cleanly into bg)
        if (y <= u.box_y0) {
            float t = saturate((y - blur_top) / max(u.box_y0 - blur_top, 1.0));
            scrim_a = 0.42 * (t * t * (3.0 - 2.0 * t));
        } else if (y <= u.box_y1) {
            float t = saturate((y - u.box_y0) / max(u.box_y1 - u.box_y0, 1.0));
            scrim_a = mix(0.42, 0.78, t);
        } else {
            float t = saturate((y - u.box_y1) / max(pane_bot - u.box_y1, 1.0));
            scrim_a = mix(0.78, 0.98, t * t * (3.0 - 2.0 * t));
        }
    }

    // Composite the background color gradient over the blurred chat (premultiplied source-over).
    // Empty sheet stays seamless because bg_rgb matches the sheet's effective color.
    float3 bg = float3(u.bg_r, u.bg_g, u.bg_b);
    float4 out_col;
    out_col.rgb = bg * scrim_a + col.rgb * (1.0 - scrim_a);
    out_col.a   = scrim_a      + col.a   * (1.0 - scrim_a);
    out_col *= cov;

    if (out_col.a < 0.0015) discard_fragment();
    out_col.rgb = max(out_col.rgb + cblur_dither(in.position.xy) / 255.0 * step(0.004, out_col.a), 0.0);
    return out_col;
}
