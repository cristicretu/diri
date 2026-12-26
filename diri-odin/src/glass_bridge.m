// Pure single-pass Metal Liquid Glass engine (liquid_glass.metal, glass_experiment.odin).
//
// Zero AppKit views, zero NSGlassEffectView, zero CATransaction, zero CVPixelBuffer/IOSurface
// rings, zero CPU-GPU sync barriers. Everything encodes into the single async MTLCommandBuffer
// right alongside Diri's main quad pass in 100% exact painter's order.
//
// Memory discipline:
//   - Snap texture at 0.5x logical (~1 MB private GPU memory for 1280x820) + 0.25x logical blur
//     targets (~0.26 MB each, allocated lazily only for depth batches actually used this frame).
//   - Dimensions quantized to 64 px multiples so window resizes never thrash textures.
//   - Automatically released after 60 frames with glass off -> 0 bytes when disabled.
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include "glass_bridge.h"
#include "../build/liquid_glass_src.h"

extern uint32_t diri_os_window_number(void);

#define LGLASS_IDLE_RELEASE_FRAMES 60
#define LGLASS_TEX_QUANT           64u

// Mirrors DiriQuad in platform_macos.m / shader.metal (used only for fast CPU rect overlap checks).
typedef struct {
    float x, y, w, h;
    float r, g, b, a;
    float border_r, border_g, border_b, border_a;
    float corner_radius;
    float border_width;
    float shadow_blur;
    float kind;
    float u0, v0, u1, v1;
    float clip_x, clip_y, clip_w, clip_h;
    float fade_y0, fade_y1, fade_size, fade_ab;
} LGlassQuad;

// Mirrors DiriUniforms in platform_macos.m / Uniforms in shader.metal.
typedef struct {
    float viewport[2];
    float scale;
    float dissolve_n;
    float origin[2];
    float sharp_fade[2];
    float sharp_fade_top[4]; // y_end, ramp_h, retina (glyph ink), 0
    float ember[4];
    float dissolve[16][8];
} LGlassQuadUniforms;

typedef struct {
    float src_texel[2];
    float uv_scale[2];
} LGlassDownU;

typedef struct {
    float step[2];
    float uv_min[2];
    float uv_max[2];
    float scale;
    float pad_;
} LGlassAxisU;

typedef struct {
    float vp_w, vp_h;
    float rect_x, rect_y, rect_w, rect_h;
    float snap_w, snap_h;
    float blur_w, blur_h;
    float used_w, used_h;
    float radius;
    float alpha;
    float tint_r, tint_g, tint_b, tint_a;
    float kind;
    float dark_mode;
    float shadow_pad;
    float interactive;
    float mouse_x, mouse_y;
    float mouse_active;
    float pad_;
} LGlassSurfU;

static DiriGlassSurface g_surfaces[DIRI_GLASS_MAX_SURFACES];
static int32_t          g_surface_count = 0;
static int32_t          g_surf_batch[DIRI_GLASS_MAX_SURFACES];
static int32_t          g_last_batch_count = 0;
static int32_t          g_idle_frames = 0;
static float            g_mouse_x = -1000.0f;
static float            g_mouse_y = -1000.0f;
static float            g_mouse_active = 0.0f;

static id<MTLRenderPipelineState> g_pipe_down = nil;
static id<MTLRenderPipelineState> g_pipe_blur = nil;
static id<MTLRenderPipelineState> g_pipe_surf = nil;
static os_unfair_lock g_pipe_lock = OS_UNFAIR_LOCK_INIT;
static _Atomic int g_pipes_state = 0; // 0 = uninitialized, 1 = ready, -1 = failed

static id<MTLTexture> g_snap_tex = nil;
static id<MTLTexture> g_blur_scratch = nil;
static id<MTLTexture> g_blur_tex[DIRI_GLASS_MAX_BATCHES];

static NSUInteger quant_up(NSUInteger v) {
    if (v < LGLASS_TEX_QUANT) return LGLASS_TEX_QUANT;
    return ((v + LGLASS_TEX_QUANT - 1u) / LGLASS_TEX_QUANT) * LGLASS_TEX_QUANT;
}

static id<MTLTexture> ensure_tex(id<MTLDevice> dev, id<MTLTexture> cur, NSUInteger req_w, NSUInteger req_h) {
    NSUInteger w = quant_up(req_w);
    NSUInteger h = quant_up(req_h);
    if (cur && cur.width >= req_w && cur.height >= req_h && cur.width <= w * 2u && cur.height <= h * 2u) {
        return cur;
    }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                  width:w
                                                                                 height:h
                                                                              mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:td];
}

void diri_glass_prepare_pipelines(id<MTLDevice> dev) {
    if (!dev || atomic_load_explicit(&g_pipes_state, memory_order_acquire) != 0) return;
    os_unfair_lock_lock(&g_pipe_lock);
    if (atomic_load_explicit(&g_pipes_state, memory_order_relaxed) != 0) {
        os_unfair_lock_unlock(&g_pipe_lock);
        return;
    }
    int final_state = -1;
    dispatch_data_t data = dispatch_data_create(DIRI_LGLASS_METALLIB, DIRI_LGLASS_METALLIB_LEN, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    id<MTLLibrary> lib = [dev newLibraryWithData:data error:NULL];
    if (lib) {
        id<MTLFunction> pass_vs = [lib newFunctionWithName:@"lglass_pass_vs"];
        id<MTLFunction> down_fs = [lib newFunctionWithName:@"lglass_down_fs"];
        id<MTLFunction> blur_fs = [lib newFunctionWithName:@"lglass_blur_fs"];
        id<MTLFunction> surf_vs = [lib newFunctionWithName:@"lglass_surface_vs"];
        id<MTLFunction> surf_fs = [lib newFunctionWithName:@"lglass_surface_fs"];
        if (pass_vs && down_fs && blur_fs && surf_vs && surf_fs) {
            MTLRenderPipelineDescriptor *pd_down = [[MTLRenderPipelineDescriptor alloc] init];
            pd_down.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            pd_down.vertexFunction = pass_vs;
            pd_down.fragmentFunction = down_fs;

            MTLRenderPipelineDescriptor *pd_blur = [[MTLRenderPipelineDescriptor alloc] init];
            pd_blur.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            pd_blur.vertexFunction = pass_vs;
            pd_blur.fragmentFunction = blur_fs;

            MTLRenderPipelineDescriptor *pd_surf = [[MTLRenderPipelineDescriptor alloc] init];
            pd_surf.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            pd_surf.vertexFunction = surf_vs;
            pd_surf.fragmentFunction = surf_fs;
            pd_surf.colorAttachments[0].blendingEnabled = YES;
            pd_surf.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
            pd_surf.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            pd_surf.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
            pd_surf.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;

            MTLRenderPipelineDescriptor *descs[3] = { pd_down, pd_blur, pd_surf };
            id<MTLRenderPipelineState> psos[3] = { nil, nil, nil };
            if (diri_metal_build_cached_psos(dev, "lglass", DIRI_LGLASS_METALLIB, DIRI_LGLASS_METALLIB_LEN, descs, psos, 3)) {
                g_pipe_down = psos[0];
                g_pipe_blur = psos[1];
                g_pipe_surf = psos[2];
                final_state = 1;
            }
        }
    }
    atomic_store_explicit(&g_pipes_state, final_state, memory_order_release);
    os_unfair_lock_unlock(&g_pipe_lock);
}

void diri_glass_release(void) {
    g_snap_tex = nil;
    g_blur_scratch = nil;
    for (int i = 0; i < DIRI_GLASS_MAX_BATCHES; i++) {
        g_blur_tex[i] = nil;
    }
}

// ── Odin FFI ─────────────────────────────────────────────────────────────────

void diri_os_glass_set(const DiriGlassSurface *surfaces, int32_t surface_count) {
    if (surface_count < 0) surface_count = 0;
    if (surface_count > DIRI_GLASS_MAX_SURFACES) surface_count = DIRI_GLASS_MAX_SURFACES;
    if (surface_count > 0 && surfaces) {
        memcpy(g_surfaces, surfaces, sizeof(DiriGlassSurface) * (size_t)surface_count);
        // Keep surfaces strictly sorted by painter's-order quad index q_at (n <= 16).
        for (int32_t i = 1; i < surface_count; i++) {
            DiriGlassSurface key = g_surfaces[i];
            int32_t j = i - 1;
            while (j >= 0 && g_surfaces[j].q_at > key.q_at) {
                g_surfaces[j + 1] = g_surfaces[j];
                j--;
            }
            g_surfaces[j + 1] = key;
        }
        g_surface_count = surface_count;
        g_idle_frames = 0;
    } else {
        g_surface_count = 0;
        if (g_idle_frames < LGLASS_IDLE_RELEASE_FRAMES) {
            g_idle_frames++;
            if (g_idle_frames >= LGLASS_IDLE_RELEASE_FRAMES) {
                diri_glass_release();
            }
        }
    }
}

void diri_os_glass_set_pointer(float x, float y, bool active) {
    g_mouse_x = x;
    g_mouse_y = y;
    g_mouse_active = active ? 1.0f : 0.0f;
}

void diri_os_glass_get_pointer(float *x, float *y, bool *active) {
    if (x) *x = g_mouse_x;
    if (y) *y = g_mouse_y;
    if (active) *active = (g_mouse_active > 0.5f);
}

bool diri_os_glass_available(void) { return true; }
bool diri_os_glass_interactive_avail(void) { return true; }

int32_t diri_os_glass_env_mode(void) {
    const char *env = getenv("DIRI_LIQUID_GLASS");
    if (!env || env[0] == '\0' || strcmp(env, "0") == 0 || strcasecmp(env, "off") == 0 || strcasecmp(env, "false") == 0) {
        return 0;
    }
    if (strcasecmp(env, "clear") == 0) return 2;
    if (strcasecmp(env, "vev") == 0 || strcasecmp(env, "vibrancy") == 0) return 3;
    if (strcasecmp(env, "sidebar") == 0 || strcasecmp(env, "all") == 0) return 4;
    return 1;
}

int32_t diri_os_glass_overlay_bytes(void) {
    NSUInteger n = 0;
    if (g_snap_tex) n += g_snap_tex.allocatedSize;
    if (g_blur_scratch) n += g_blur_scratch.allocatedSize;
    for (int i = 0; i < DIRI_GLASS_MAX_BATCHES; i++) {
        if (g_blur_tex[i]) n += g_blur_tex[i].allocatedSize;
    }
    return (int32_t)n;
}

bool diri_os_glass_capture_window(const char *path) {
    if (!path || path[0] == '\0') return false;
    uint32_t wid = diri_os_window_number();
    if (wid == 0) return false;
    @autoreleasepool {
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:@"/usr/sbin/screencapture"];
        task.arguments = @[
            @"-x", @"-o", @"-l",
            [NSString stringWithFormat:@"%u", wid],
            [NSString stringWithUTF8String:path],
        ];
        NSError *err = nil;
        if (![task launchAndReturnError:&err]) return false;
        [task waitUntilExit];
        return task.terminationStatus == 0;
    }
}

int32_t diri_glass_surface_count(void) {
    if (atomic_load_explicit(&g_pipes_state, memory_order_acquire) == -1) return 0;
    return g_surface_count;
}

const DiriGlassSurface *diri_glass_surface_at(int32_t idx) {
    if (idx < 0 || idx >= g_surface_count) return NULL;
    return &g_surfaces[idx];
}

// ── Single-Command-Buffer Metal Backdrop & Surface Encoding ──────────────────

static inline bool rects_overlap_pad(float ax, float ay, float aw, float ah,
                                     float bx, float by, float bw, float bh, float pad) {
    return (ax + aw + pad > bx) && (ax - pad < bx + bw) &&
           (ay + ah + pad > by) && (ay - pad < by + bh);
}

static LGlassSurfU make_surf_uniforms(const DiriGlassSurface *s, id<MTLTexture> tex0, id<MTLTexture> tex1,
                                      float tex0_scale, float vp_w, float vp_h,
                                      float used_w, float used_h, bool dark) {
    LGlassSurfU u = {0};
    u.vp_w = vp_w;
    u.vp_h = vp_h;
    u.rect_x = s->x;
    u.rect_y = s->y;
    u.rect_w = s->w;
    u.rect_h = s->h;
    u.snap_w = tex0 ? ((float)tex0.width * tex0_scale) : used_w;
    u.snap_h = tex0 ? ((float)tex0.height * tex0_scale) : used_h;
    u.blur_w = tex1 ? ((float)tex1.width * 4.0f) : used_w;
    u.blur_h = tex1 ? ((float)tex1.height * 4.0f) : used_h;
    u.used_w = used_w;
    u.used_h = used_h;
    u.radius = s->radius;
    u.alpha = s->alpha;
    u.tint_r = s->tint_r;
    u.tint_g = s->tint_g;
    u.tint_b = s->tint_b;
    u.tint_a = s->tint_a;
    u.kind = (float)s->kind;
    u.dark_mode = dark ? 1.0f : 0.0f;
    u.shadow_pad = (s->kind == DIRI_GLASS_KIND_VEV_BEHIND) ? 12.0f : 16.0f;
    u.interactive = (s->interactive != 0) ? 1.0f : 0.0f;
    u.mouse_x = g_mouse_x;
    u.mouse_y = g_mouse_y;
    u.mouse_active = g_mouse_active;
    return u;
}

static void encode_blur_into(id<MTLCommandBuffer> cb, id<MTLTexture> snap, id<MTLTexture> dst,
                             id<MTLTexture> scratch, NSUInteger used_sw, NSUInteger used_sh,
                             NSUInteger used_bw, NSUInteger used_bh, MTLScissorRect blur_sc) {
    // 1. 2x box downsample snap (0.5x logical) -> dst (0.25x logical), scissored to glass union.
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = dst;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        MTLViewport vp = { 0.0, 0.0, (double)used_bw, (double)used_bh, 0.0, 1.0 };
        [enc setViewport:vp];
        [enc setScissorRect:blur_sc];
        LGlassDownU du = {
            .src_texel = { 1.0f / (float)snap.width, 1.0f / (float)snap.height },
            .uv_scale  = { (float)used_sw / (float)snap.width, (float)used_sh / (float)snap.height },
        };
        [enc setRenderPipelineState:g_pipe_down];
        [enc setFragmentBytes:&du length:sizeof(du) atIndex:0];
        [enc setFragmentTexture:snap atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];
    }

    // Clamp Gaussian taps to the scissored active region so DontCare pixels outside are never read.
    float dst_umin_x = (float)blur_sc.x / (float)dst.width;
    float dst_umin_y = (float)blur_sc.y / (float)dst.height;
    float dst_umax_x = (float)(blur_sc.x + blur_sc.width) / (float)dst.width;
    float dst_umax_y = (float)(blur_sc.y + blur_sc.height) / (float)dst.height;
    float sc_umin_x  = (float)blur_sc.x / (float)scratch.width;
    float sc_umin_y  = (float)blur_sc.y / (float)scratch.height;
    float sc_umax_x  = (float)(blur_sc.x + blur_sc.width) / (float)scratch.width;
    float sc_umax_y  = (float)(blur_sc.y + blur_sc.height) / (float)scratch.height;
    const float scales[2] = { 1.0f, 1.50f };

    // 2. Two-pass separable Gaussian on 0.25x-logical scissored to glass union -> silky Apple blur.
    for (int p = 0; p < 2; p++) {
        // Horizontal Gaussian dst -> scratch.
        {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = scratch;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            MTLViewport vp = { 0.0, 0.0, (double)used_bw, (double)used_bh, 0.0, 1.0 };
            [enc setViewport:vp];
            [enc setScissorRect:blur_sc];
            LGlassAxisU au = {
                .step   = { 1.0f / (float)dst.width, 0.0f },
                .uv_min = { dst_umin_x, dst_umin_y },
                .uv_max = { dst_umax_x, dst_umax_y },
                .scale  = scales[p],
            };
            [enc setRenderPipelineState:g_pipe_blur];
            [enc setFragmentBytes:&au length:sizeof(au) atIndex:0];
            [enc setFragmentTexture:dst atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];
        }

        // Vertical Gaussian scratch -> dst.
        {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = dst;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            MTLViewport vp = { 0.0, 0.0, (double)used_bw, (double)used_bh, 0.0, 1.0 };
            [enc setViewport:vp];
            [enc setScissorRect:blur_sc];
            LGlassAxisU au = {
                .step   = { 0.0f, 1.0f / (float)scratch.height },
                .uv_min = { sc_umin_x, sc_umin_y },
                .uv_max = { sc_umax_x, sc_umax_y },
                .scale  = scales[p],
            };
            [enc setRenderPipelineState:g_pipe_blur];
            [enc setFragmentBytes:&au length:sizeof(au) atIndex:0];
            [enc setFragmentTexture:scratch atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];
        }
    }
}

int32_t diri_glass_encode_backdrops(
    id<MTLCommandBuffer> cb,
    id<MTLDevice> dev,
    id<MTLRenderPipelineState> quad_pipe,
    id<MTLBuffer> quad_buf,
    const void *quads_raw,
    int32_t quad_count,
    id<MTLTexture> atlas_tex,
    id<MTLSamplerState> atlas_samp,
    id<MTLTexture> img_tex,
    id<MTLSamplerState> img_samp,
    id<MTLTexture> snap_tex,
    id<MTLTexture> video_tex,
    id<MTLTexture> zoom_tex,
    id<MTLSamplerState> zoom_samp,
    MTLClearColor clear,
    float logical_w,
    float logical_h,
    float backing_scale,
    bool dark
) {
    const LGlassQuad *quads = (const LGlassQuad *)quads_raw;
    if (g_surface_count <= 0 || !dev || !quad_pipe || !quad_buf || logical_w < 2.0f || logical_h < 2.0f) {
        return 0;
    }
    if (atomic_load_explicit(&g_pipes_state, memory_order_acquire) == 0) diri_glass_prepare_pipelines(dev);
    if (!g_pipe_down || !g_pipe_blur || !g_pipe_surf) return 0;

    // Partition sorted glass surfaces into the minimum number of backdrop depth batches (typically
    // 1; 2 only when a later glass surface overlaps quads/surfaces emitted after an earlier batch).
    int32_t batch_q[DIRI_GLASS_MAX_BATCHES];
    int32_t batch_s0[DIRI_GLASS_MAX_BATCHES];
    int32_t batch_s1[DIRI_GLASS_MAX_BATCHES];
    int32_t batch_count = 0;

    for (int32_t i = 0; i < g_surface_count; i++) {
        int32_t q_at = g_surfaces[i].q_at;
        if (q_at < 0) q_at = 0;
        if (q_at > quad_count) q_at = quad_count;
        g_surfaces[i].q_at = q_at;

        bool need_new = (batch_count == 0);
        if (!need_new && batch_count < DIRI_GLASS_MAX_BATCHES) {
            int32_t b = batch_count - 1;
            int32_t bq = batch_q[b];
            if (q_at > bq) {
                const DiriGlassSurface *s = &g_surfaces[i];
                // Check if any earlier glass surface in batch b overlaps this surface.
                for (int32_t k = batch_s0[b]; k < batch_s1[b]; k++) {
                    const DiriGlassSurface *p = &g_surfaces[k];
                    if (rects_overlap_pad(s->x, s->y, s->w, s->h, p->x, p->y, p->w, p->h, 24.0f)) {
                        need_new = true;
                        break;
                    }
                }
                // Or if any quad emitted between bq and q_at overlaps this surface's blur footprint.
                if (!need_new && quads) {
                    for (int32_t qi = bq; qi < q_at; qi++) {
                        const LGlassQuad *q = &quads[qi];
                        if (q->w <= 0.0f || q->h <= 0.0f) continue;
                        if (rects_overlap_pad(s->x, s->y, s->w, s->h, q->x, q->y, q->w, q->h, 24.0f)) {
                            need_new = true;
                            break;
                        }
                    }
                }
            }
        }

        if (need_new) {
            int32_t b = batch_count++;
            batch_q[b] = q_at;
            batch_s0[b] = i;
            batch_s1[b] = i + 1;
            g_surf_batch[i] = b;
        } else {
            int32_t b = batch_count - 1;
            batch_s1[b] = i + 1;
            g_surf_batch[i] = b;
        }
    }

    // Lazily allocate 0.5x logical snap texture + 0.25x logical blur targets.
    NSUInteger used_sw = (NSUInteger)ceilf(logical_w * 0.5f);
    NSUInteger used_sh = (NSUInteger)ceilf(logical_h * 0.5f);
    NSUInteger used_bw = (NSUInteger)ceilf(logical_w * 0.25f);
    NSUInteger used_bh = (NSUInteger)ceilf(logical_h * 0.25f);
    if (used_sw < 2u) used_sw = 2u;
    if (used_sh < 2u) used_sh = 2u;
    if (used_bw < 2u) used_bw = 2u;
    if (used_bh < 2u) used_bh = 2u;

    g_snap_tex = ensure_tex(dev, g_snap_tex, used_sw, used_sh);
    g_blur_scratch = ensure_tex(dev, g_blur_scratch, used_bw, used_bh);
    if (!g_snap_tex || !g_blur_scratch) return 0;

    for (int32_t b = 0; b < batch_count; b++) {
        g_blur_tex[b] = ensure_tex(dev, g_blur_tex[b], used_bw, used_bh);
        if (!g_blur_tex[b]) return 0;
    }
    for (int32_t b = batch_count; b < DIRI_GLASS_MAX_BATCHES; b++) {
        g_blur_tex[b] = nil;
    }

    // Tight union of active glass surfaces padded by 64pt (covers full 2-pass blur radius +
    // bezel refraction) so snap/down/blur passes shade only the strip behind active glass (~5-15%
    // of window pixels during normal scrolling/typing) instead of the entire window.
    float ux0 = logical_w, uy0 = logical_h, ux1 = 0.0f, uy1 = 0.0f;
    for (int32_t i = 0; i < g_surface_count; i++) {
        const DiriGlassSurface *s = &g_surfaces[i];
        if (s->w < 1.0f || s->h < 1.0f || s->alpha <= 0.002f) continue;
        if (s->x < ux0) ux0 = s->x;
        if (s->y < uy0) uy0 = s->y;
        if (s->x + s->w > ux1) ux1 = s->x + s->w;
        if (s->y + s->h > uy1) uy1 = s->y + s->h;
    }
    const float sc_pad = 64.0f;
    ux0 = fmaxf(0.0f, ux0 - sc_pad);
    uy0 = fmaxf(0.0f, uy0 - sc_pad);
    ux1 = fminf(logical_w, ux1 + sc_pad);
    uy1 = fminf(logical_h, uy1 + sc_pad);
    if (ux1 <= ux0 + 2.0f || uy1 <= uy0 + 2.0f) {
        ux0 = 0.0f; uy0 = 0.0f; ux1 = logical_w; uy1 = logical_h;
    }

    NSUInteger sx0 = (NSUInteger)floorf(ux0 * 0.5f);
    NSUInteger sy0 = (NSUInteger)floorf(uy0 * 0.5f);
    NSUInteger sx1 = (NSUInteger)ceilf(ux1 * 0.5f);
    NSUInteger sy1 = (NSUInteger)ceilf(uy1 * 0.5f);
    if (sx1 > used_sw) sx1 = used_sw;
    if (sy1 > used_sh) sy1 = used_sh;
    if (sx1 <= sx0) { sx0 = 0; sx1 = used_sw; }
    if (sy1 <= sy0) { sy0 = 0; sy1 = used_sh; }
    MTLScissorRect snap_sc = { sx0, sy0, sx1 - sx0, sy1 - sy0 };

    NSUInteger bx0 = (NSUInteger)floorf(ux0 * 0.25f);
    NSUInteger by0 = (NSUInteger)floorf(uy0 * 0.25f);
    NSUInteger bx1 = (NSUInteger)ceilf(ux1 * 0.25f);
    NSUInteger by1 = (NSUInteger)ceilf(uy1 * 0.25f);
    if (bx1 > used_bw) bx1 = used_bw;
    if (by1 > used_bh) by1 = used_bh;
    if (bx1 <= bx0) { bx0 = 0; bx1 = used_bw; }
    if (by1 <= by0) { by0 = 0; by1 = used_bh; }
    MTLScissorRect blur_sc = { bx0, by0, bx1 - bx0, by1 - by0 };

    // Incrementally render scene quads into g_snap_tex up to each batch's q_at, then blur.
    float snap_vp_w = (float)(g_snap_tex.width * 2u);
    float snap_vp_h = (float)(g_snap_tex.height * 2u);
    int32_t drawn_q = 0;

    for (int32_t b = 0; b < batch_count; b++) {
        int32_t target_q = batch_q[b];
        bool draw_prev_glass = (b > 0);
        if (b == 0 || target_q > drawn_q || draw_prev_glass) {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = g_snap_tex;
            rp.colorAttachments[0].loadAction = (b == 0) ? MTLLoadActionClear : MTLLoadActionLoad;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.colorAttachments[0].clearColor = clear;
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            [enc setScissorRect:snap_sc];

            // If stacking glass (e.g., @ menu or Cmd+K over composer), composite the previous
            // batch's glass surfaces into g_snap_tex at their exact q_at before drawing delta quads.
            int32_t cur_q = drawn_q;
            int32_t ps = draw_prev_glass ? batch_s0[b - 1] : 0;
            int32_t pe = draw_prev_glass ? batch_s1[b - 1] : 0;

            LGlassQuadUniforms qu = {0};
            qu.viewport[0] = snap_vp_w;
            qu.viewport[1] = snap_vp_h;
            qu.scale = 0.5f;
            qu.sharp_fade_top[2] = backing_scale >= 1.5f ? 1.0f : 0.0f; // glyph ink (shader.metal glyph_ink)

            while (cur_q < target_q || ps < pe) {
                int32_t next_q = target_q;
                if (ps < pe && g_surfaces[ps].q_at < next_q) {
                    next_q = g_surfaces[ps].q_at;
                }
                if (next_q > cur_q) {
                    [enc setRenderPipelineState:quad_pipe];
                    [enc setVertexBuffer:quad_buf offset:0 atIndex:0];
                    [enc setVertexBytes:&qu length:sizeof(qu) atIndex:1];
                    [enc setFragmentTexture:atlas_tex atIndex:0];
                    [enc setFragmentSamplerState:atlas_samp atIndex:0];
                    [enc setFragmentTexture:img_tex atIndex:1];
                    [enc setFragmentTexture:snap_tex atIndex:2];
                    [enc setFragmentTexture:video_tex atIndex:3];
                    [enc setFragmentSamplerState:img_samp atIndex:1];
                    [enc setFragmentTexture:zoom_tex atIndex:4];
                    [enc setFragmentSamplerState:zoom_samp atIndex:2];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
                            vertexStart:0
                            vertexCount:4
                          instanceCount:(NSUInteger)(next_q - cur_q)
                           baseInstance:(NSUInteger)cur_q];
                    cur_q = next_q;
                }
                while (ps < pe && g_surfaces[ps].q_at <= cur_q) {
                    id<MTLTexture> bt_prev = g_blur_tex[b - 1];
                    LGlassSurfU su = make_surf_uniforms(&g_surfaces[ps], bt_prev, bt_prev, 4.0f, snap_vp_w, snap_vp_h, logical_w, logical_h, dark);
                    [enc setRenderPipelineState:g_pipe_surf];
                    [enc setVertexBytes:&su length:sizeof(su) atIndex:0];
                    [enc setFragmentBytes:&su length:sizeof(su) atIndex:0];
                    [enc setFragmentTexture:bt_prev atIndex:0]; // never sample g_snap_tex while rendering to it!
                    [enc setFragmentTexture:bt_prev atIndex:1];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                    ps++;
                }
            }
            [enc endEncoding];
            drawn_q = target_q;
        }

        encode_blur_into(cb, g_snap_tex, g_blur_tex[b], g_blur_scratch, used_sw, used_sh, used_bw, used_bh, blur_sc);
    }

    g_last_batch_count = batch_count;
    return g_surface_count;
}

void diri_glass_draw_surface(
    id<MTLRenderCommandEncoder> enc,
    int32_t idx,
    float logical_w,
    float logical_h,
    bool dark
) {
    if (!enc || idx < 0 || idx >= g_surface_count || !g_pipe_surf || !g_snap_tex) return;
    const DiriGlassSurface *s = &g_surfaces[idx];
    if (s->w < 1.0f || s->h < 1.0f || s->alpha <= 0.002f) return;
    int32_t b = g_surf_batch[idx];
    if (b < 0 || b >= DIRI_GLASS_MAX_BATCHES || !g_blur_tex[b]) b = 0;
    id<MTLTexture> bt = g_blur_tex[b];
    if (!bt) return;

    // Last batch uses the uncontaminated 0.5x sharp g_snap_tex for crisp bevel refraction;
    // earlier batches (when a popup stacks on top) use their own isolated g_blur_tex[b].
    bool use_snap = (b == g_last_batch_count - 1);
    id<MTLTexture> tex0 = use_snap ? g_snap_tex : bt;
    float tex0_scale = use_snap ? 2.0f : 4.0f;

    LGlassSurfU su = make_surf_uniforms(s, tex0, bt, tex0_scale, logical_w, logical_h, logical_w, logical_h, dark);
    [enc setRenderPipelineState:g_pipe_surf];
    [enc setVertexBytes:&su length:sizeof(su) atIndex:0];
    [enc setFragmentBytes:&su length:sizeof(su) atIndex:0];
    [enc setFragmentTexture:tex0 atIndex:0];
    [enc setFragmentTexture:bt atIndex:1];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
}
