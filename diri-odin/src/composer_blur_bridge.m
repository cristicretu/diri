// GPU side of the floating chat composer's progressive bottom blur (composer_blur.odin, composer_blur.metal).
//
// Memory discipline:
//   - Textures are allocated lazily only for active chat panes that actually have messages entering
//     the bottom blur strip (0 bytes on home, terminal, diff, short chats, or at max scroll).
//   - Each strip texture is sized only to the bottom dock strip at 1x logical (~700 KB) plus a 0.5x
//     logical blur target (~180 KB) and one shared half-res scratch buffer (~180 KB) — ~1.1 MB total
//     instead of a 30+ MB full-window copy.
//   - Dimensions round up to 64 px multiples so composer height springs never reallocate textures.
//   - After IDLE_RELEASE_FRAMES consecutive frames without blur regions, strip textures are dropped.
#import <Metal/Metal.h>
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <string.h>
#include "composer_blur_bridge.h"
#include "../build/composer_blur_src.h"

#define CBLUR_IDLE_RELEASE_FRAMES 60
#define CBLUR_TEX_QUANT 64u

// Mirrors DiriUniforms in platform_macos.m / Uniforms in shader.metal (first 48 bytes; dissolve_n = 0).
typedef struct {
    float viewport[2];
    float scale;
    float dissolve_n;
    float origin[2];
    float sharp_fade[2];
    float sharp_fade_top[4]; // y_end, ramp_h, retina (glyph ink), 0
    float ember[4];
    float dissolve[16][8];
} CBlurQuadUniforms;

typedef struct {
    float src_texel[2];
    float uv_scale[2];
} CBlurDownU;

typedef struct {
    float step[2];
    float uv_max[2];
    float scale;
    float sigma;
} CBlurAxisU;

typedef struct {
    float viewport[2];
    float draw_rect[4];
    float strip_rect[4];
    float sheet_rect[4];
    float tex_a_size[2];
    float tex_h_size[2];
    float sheet_radius;
    float stack_y0;
    float box_y0;
    float box_y1;
    float crossfade_h;
    float bg_rgb[3];
    float dark_mode;
    float top_strength;
    float veil;
} CBlurCompU;

static DiriComposerBlurRegion g_regions[DIRI_COMPOSER_BLUR_MAX];
static int32_t g_region_count = 0;
static int32_t g_idle_frames = 0;

static id<MTLRenderPipelineState> g_pipe_down = nil;
static id<MTLRenderPipelineState> g_pipe_axis = nil;
static id<MTLRenderPipelineState> g_pipe_comp = nil;
static os_unfair_lock g_pipe_lock = OS_UNFAIR_LOCK_INIT;
static _Atomic int g_pipes_state = 0; // 0 = uninitialized, 1 = ready, -1 = failed

static id<MTLTexture> g_tex_a[DIRI_COMPOSER_BLUR_MAX];
static id<MTLTexture> g_tex_h[DIRI_COMPOSER_BLUR_MAX];
static id<MTLTexture> g_tex_scratch = nil;
static uint64_t g_cblur_h0[DIRI_COMPOSER_BLUR_MAX];
static uint64_t g_cblur_h1[DIRI_COMPOSER_BLUR_MAX];
static bool g_cblur_valid[DIRI_COMPOSER_BLUR_MAX];

static inline uint64_t cblur_mix64(uint64_t x) {
    x ^= x >> 30;
    x *= 0xbf58476d1ce4e5b9ULL;
    x ^= x >> 27;
    x *= 0x94d049bb133111ebULL;
    return x ^ (x >> 31);
}

static void cblur_hash_region(
    const DiriComposerBlurRegion *r,
    const void *quad_bytes,
    size_t byte_len,
    uint64_t tex_gen,
    NSUInteger ta_w,
    NSUInteger ta_h,
    NSUInteger th_w,
    NSUInteger th_h,
    uint64_t *out0,
    uint64_t *out1
) {
    uint64_t h0 = 0xcbf29ce484222325ULL ^ tex_gen;
    uint64_t h1 = 0x9e3779b97f4a7c15ULL ^ (uint64_t)byte_len;
    uint32_t meta[8];
    memcpy(&meta[0], r->strip, sizeof(r->strip));
    memcpy(&meta[4], &r->blur_scale, sizeof(float));
    meta[5] = (uint32_t)((ta_w & 0xFFFFu) | ((ta_h & 0xFFFFu) << 16));
    meta[6] = (uint32_t)((th_w & 0xFFFFu) | ((th_h & 0xFFFFu) << 16));
    meta[7] = r->veil > 0.0f ? 1u : 0u; // another kernel; the count is in byte_len
    for (int k = 0; k < 4; k++) {
        uint64_t w;
        memcpy(&w, &meta[k * 2], sizeof(w));
        h0 = (h0 ^ w) * 0x100000001b3ULL;
        h1 = cblur_mix64(h1 ^ w);
    }
    const uint8_t *p = (const uint8_t *)quad_bytes;
    size_t n64 = byte_len / 8u;
    for (size_t k = 0; k < n64; k++) {
        uint64_t w;
        memcpy(&w, p + k * 8u, sizeof(w));
        h0 = (h0 ^ w) * 0x100000001b3ULL;
        h1 = (h1 + w) * 0x9e3779b185ebca87ULL;
        h1 ^= h1 >> 29;
    }
    for (size_t k = n64 * 8u; k < byte_len; k++) {
        h0 = (h0 ^ p[k]) * 0x100000001b3ULL;
        h1 = (h1 ^ ((uint64_t)p[k] << 7)) * 0x9e3779b185ebca87ULL;
    }
    *out0 = cblur_mix64(h0);
    *out1 = cblur_mix64(h1);
}

static NSUInteger quant_up(NSUInteger v) {
    if (v < CBLUR_TEX_QUANT) return CBLUR_TEX_QUANT;
    return ((v + CBLUR_TEX_QUANT - 1u) / CBLUR_TEX_QUANT) * CBLUR_TEX_QUANT;
}

static id<MTLTexture> ensure_tex(id<MTLDevice> dev, id<MTLTexture> cur, NSUInteger req_w, NSUInteger req_h, MTLPixelFormat fmt) {
    NSUInteger w = quant_up(req_w);
    NSUInteger h = quant_up(req_h);
    // Keep current texture if it fits and isn't more than 2x oversized (avoids thrashing on resize/spring).
    if (cur && cur.width >= req_w && cur.height >= req_h && cur.width <= w * 2u && cur.height <= h * 2u) {
        return cur;
    }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:td];
}

void diri_cblur_prepare(id<MTLDevice> dev) {
    if (!dev || atomic_load_explicit(&g_pipes_state, memory_order_acquire) != 0) return;
    os_unfair_lock_lock(&g_pipe_lock);
    if (atomic_load_explicit(&g_pipes_state, memory_order_relaxed) != 0) {
        os_unfair_lock_unlock(&g_pipe_lock);
        return;
    }
    int final_state = -1;
    dispatch_data_t data = dispatch_data_create(DIRI_CBLUR_METALLIB, DIRI_CBLUR_METALLIB_LEN, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    id<MTLLibrary> lib = [dev newLibraryWithData:data error:NULL];
    if (lib) {
        id<MTLFunction> pass_vs = [lib newFunctionWithName:@"cblur_pass_vs"];
        id<MTLFunction> down_fs = [lib newFunctionWithName:@"cblur_down_fs"];
        id<MTLFunction> axis_fs = [lib newFunctionWithName:@"cblur_axis_fs"];
        id<MTLFunction> comp_vs = [lib newFunctionWithName:@"cblur_comp_vs"];
        id<MTLFunction> comp_fs = [lib newFunctionWithName:@"cblur_comp_fs"];
        if (pass_vs && down_fs && axis_fs && comp_vs && comp_fs) {
            MTLRenderPipelineDescriptor *pd_down = [[MTLRenderPipelineDescriptor alloc] init];
            pd_down.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float; // 8 bits shows steps in a wide, dark blur
            pd_down.vertexFunction = pass_vs;
            pd_down.fragmentFunction = down_fs;

            MTLRenderPipelineDescriptor *pd_axis = [[MTLRenderPipelineDescriptor alloc] init];
            pd_axis.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
            pd_axis.vertexFunction = pass_vs;
            pd_axis.fragmentFunction = axis_fs;

            // Composite shader blends premultiplied blurred chat over the translucent sheet.
            MTLRenderPipelineDescriptor *pd_comp = [[MTLRenderPipelineDescriptor alloc] init];
            pd_comp.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            pd_comp.vertexFunction = comp_vs;
            pd_comp.fragmentFunction = comp_fs;
            pd_comp.colorAttachments[0].blendingEnabled = YES;
            pd_comp.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
            pd_comp.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            pd_comp.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
            pd_comp.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;

            MTLRenderPipelineDescriptor *descs[3] = { pd_down, pd_axis, pd_comp };
            id<MTLRenderPipelineState> psos[3] = { nil, nil, nil };
            if (diri_metal_build_cached_psos(dev, "cblur", DIRI_CBLUR_METALLIB, DIRI_CBLUR_METALLIB_LEN, descs, psos, 3)) {
                g_pipe_down = psos[0];
                g_pipe_axis = psos[1];
                g_pipe_comp = psos[2];
                final_state = 1;
            }
        }
    }
    atomic_store_explicit(&g_pipes_state, final_state, memory_order_release);
    os_unfair_lock_unlock(&g_pipe_lock);
}

bool diri_os_composer_blur_ready(void) {
    return atomic_load_explicit(&g_pipes_state, memory_order_acquire) != -1;
}

void diri_os_composer_blur_set(const DiriComposerBlurRegion *regions, int32_t count) {
    if (count < 0) count = 0;
    if (count > DIRI_COMPOSER_BLUR_MAX) count = DIRI_COMPOSER_BLUR_MAX;
    if (count > 0 && regions) {
        memcpy(g_regions, regions, sizeof(DiriComposerBlurRegion) * (size_t)count);
        g_region_count = count;
        g_idle_frames = 0;
    } else {
        g_region_count = 0;
        if (g_idle_frames < CBLUR_IDLE_RELEASE_FRAMES) {
            g_idle_frames++;
            if (g_idle_frames >= CBLUR_IDLE_RELEASE_FRAMES) {
                diri_os_composer_blur_release();
            }
        }
    }
}

void diri_os_composer_blur_release(void) {
    for (int i = 0; i < DIRI_COMPOSER_BLUR_MAX; i++) {
        g_tex_a[i] = nil;
        g_tex_h[i] = nil;
        g_cblur_valid[i] = false;
    }
    g_tex_scratch = nil;
}

int32_t diri_os_composer_blur_bytes(void) {
    NSUInteger n = g_tex_scratch ? g_tex_scratch.allocatedSize : 0;
    for (int i = 0; i < DIRI_COMPOSER_BLUR_MAX; i++) {
        if (g_tex_a[i]) n += g_tex_a[i].allocatedSize;
        if (g_tex_h[i]) n += g_tex_h[i].allocatedSize;
    }
    return (int32_t)n;
}

int32_t diri_cblur_count(void) {
    if (!diri_os_composer_blur_ready()) return 0;
    return g_region_count;
}

const DiriComposerBlurRegion *diri_cblur_region(int32_t idx) {
    if (idx < 0 || idx >= g_region_count) return NULL;
    return &g_regions[idx];
}

bool diri_cblur_encode_prepasses(
    id<MTLCommandBuffer> cb,
    id<MTLDevice> dev,
    id<MTLRenderPipelineState> quad_pipe,
    id<MTLBuffer> quad_buf,
    id<MTLTexture> atlas_tex,
    id<MTLSamplerState> atlas_samp,
    id<MTLTexture> img_tex,
    id<MTLSamplerState> img_samp,
    id<MTLTexture> snap_tex,
    id<MTLTexture> video_tex,
    id<MTLTexture> zoom_tex,
    id<MTLSamplerState> zoom_samp,
    float backing_scale,
    uint64_t tex_gen
) {
    if (g_region_count <= 0 || !dev || !quad_pipe || !quad_buf) return false;
    if (atomic_load_explicit(&g_pipes_state, memory_order_acquire) == 0) diri_cblur_prepare(dev);
    if (!g_pipe_down || !g_pipe_axis || !g_pipe_comp) return false;
    (void)backing_scale;

    // Release textures for slots beyond the active split pane count.
    for (int i = g_region_count; i < DIRI_COMPOSER_BLUR_MAX; i++) {
        g_tex_a[i] = nil;
        g_tex_h[i] = nil;
        g_cblur_valid[i] = false;
    }

    const uint8_t *qbase = (const uint8_t *)[quad_buf contents];
    size_t qbuf_len = (size_t)[quad_buf length];
    // DiriQuad is 28 floats = 112 bytes (platform.h).
    const size_t qstride = 28u * sizeof(float);

    for (int32_t i = 0; i < g_region_count; i++) {
        const DiriComposerBlurRegion *r = &g_regions[i];
        int32_t from = r->veil > 0.0f ? r->veil_q0 : r->q0;
        int32_t inst_count = r->q1 - from;
        if (inst_count <= 0 || r->strip[2] < 2.0f || r->strip[3] < 2.0f) continue;

        // 1x logical capture texture (~half Retina linear = 1/4 pixels) + 0.5x logical blur pair.
        NSUInteger aw = (NSUInteger)ceilf(r->strip[2]);
        NSUInteger ah = (NSUInteger)ceilf(r->strip[3]);
        NSUInteger hw = (NSUInteger)ceilf(r->strip[2] * 0.5f);
        NSUInteger hh = (NSUInteger)ceilf(r->strip[3] * 0.5f);
        if (hw < 2u) hw = 2u;
        if (hh < 2u) hh = 2u;

        id<MTLTexture> prev_a = g_tex_a[i];
        id<MTLTexture> prev_h = g_tex_h[i];
        g_tex_a[i] = ensure_tex(dev, g_tex_a[i], aw, ah, MTLPixelFormatBGRA8Unorm);
        g_tex_h[i] = ensure_tex(dev, g_tex_h[i], hw, hh, MTLPixelFormatRGBA16Float);
        g_tex_scratch = ensure_tex(dev, g_tex_scratch, hw, hh, MTLPixelFormatRGBA16Float);
        if (!g_tex_a[i] || !g_tex_h[i] || !g_tex_scratch) return false;
        if (g_tex_a[i] != prev_a || g_tex_h[i] != prev_h) {
            g_cblur_valid[i] = false;
        }

        id<MTLTexture> ta = g_tex_a[i];
        id<MTLTexture> th = g_tex_h[i];
        id<MTLTexture> ts = g_tex_scratch;

        // Skip all 4 offscreen blur prepasses when this strip's input quads and textures are
        // bit-identical to the cached tex_a/tex_h (e.g. radial menu or hover animations over a
        // stationary scrolled chat). tex_gen == 0 disables caching (e.g. live playing video).
        bool can_cache = (tex_gen != 0 && qbase != NULL && from >= 0 &&
                          (size_t)r->q1 * qstride <= qbuf_len);
        uint64_t h0 = 0, h1 = 0;
        if (can_cache) {
            cblur_hash_region(r, qbase + (size_t)from * qstride, (size_t)inst_count * qstride,
                              tex_gen, ta.width, ta.height, th.width, th.height, &h0, &h1);
            if (g_cblur_valid[i] && g_cblur_h0[i] == h0 && g_cblur_h1[i] == h1) {
                continue;
            }
        }

        // Pass 1: Render ONLY this chat pane's message quads [q0..q1) into tex_a on transparent (0,0,0,0).
        {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = ta;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];

            // Viewport matches full allocated tex_a so vertex NDC maps (strip_x, strip_y) -> (0, 0)
            // at exact 1.0 texel per logical point, while scissor limits rasterization to the used region.
            MTLScissorRect sc = { 0, 0, aw, ah };
            [enc setScissorRect:sc];

            CBlurQuadUniforms u = {0};
            u.viewport[0] = (float)ta.width;
            u.viewport[1] = (float)ta.height;
            u.scale = 1.0f;
            u.dissolve_n = 0.0f;
            u.origin[0] = r->strip[0];
            u.origin[1] = r->strip[1];
            u.sharp_fade[0] = 0.0f;
            u.sharp_fade[1] = 0.0f;
            u.sharp_fade_top[2] = backing_scale >= 1.5f ? 1.0f : 0.0f; // glyph ink (shader.metal glyph_ink)

            [enc setRenderPipelineState:quad_pipe];
            [enc setVertexBuffer:quad_buf offset:0 atIndex:0];
            [enc setVertexBytes:&u length:sizeof(u) atIndex:1];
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
                  instanceCount:(NSUInteger)inst_count
                   baseInstance:(NSUInteger)from];
            [enc endEncoding];
        }

        // Pass 2: 2x tent downsample tex_a -> tex_h (0.5x logical).
        {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = th;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            MTLViewport vp = { 0, 0, (double)hw, (double)hh, 0.0, 1.0 };
            [enc setViewport:vp];

            CBlurDownU du = {
                .src_texel = { 1.0f / (float)ta.width, 1.0f / (float)ta.height },
                .uv_scale  = { (float)(hw * 2u) / (float)ta.width, (float)(hh * 2u) / (float)ta.height },
            };
            [enc setRenderPipelineState:g_pipe_down];
            [enc setFragmentBytes:&du length:sizeof(du) atIndex:0];
            [enc setFragmentTexture:ta atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];
        }

        float bscale = r->blur_scale > 0.05f ? r->blur_scale : 1.0f;
        float sigma = r->veil > 0.0f ? r->blur_scale * 0.5f : 0.0f; // points to half-size texels

        // Pass 3: Horizontal 11-texel Gaussian (tex_h -> tex_scratch).
        {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = ts;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            MTLViewport vp = { 0, 0, (double)hw, (double)hh, 0.0, 1.0 };
            [enc setViewport:vp];

            CBlurAxisU au = {
                .step   = { 1.0f / (float)th.width, 0.0f },
                .uv_max = { (float)hw / (float)th.width, (float)hh / (float)th.height },
                .scale  = bscale,
                .sigma  = sigma,
            };
            [enc setRenderPipelineState:g_pipe_axis];
            [enc setFragmentBytes:&au length:sizeof(au) atIndex:0];
            [enc setFragmentTexture:th atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];
        }

        // Pass 4: Vertical 11-texel Gaussian (tex_scratch -> tex_h).
        {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = th;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            MTLViewport vp = { 0, 0, (double)hw, (double)hh, 0.0, 1.0 };
            [enc setViewport:vp];

            CBlurAxisU au = {
                .step   = { 0.0f, 1.0f / (float)ts.height },
                .uv_max = { (float)hw / (float)ts.width, (float)hh / (float)ts.height },
                .scale  = bscale,
                .sigma  = sigma,
            };
            [enc setRenderPipelineState:g_pipe_axis];
            [enc setFragmentBytes:&au length:sizeof(au) atIndex:0];
            [enc setFragmentTexture:ts atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];
        }

        if (can_cache) {
            g_cblur_h0[i] = h0;
            g_cblur_h1[i] = h1;
            g_cblur_valid[i] = true;
        } else {
            g_cblur_valid[i] = false;
        }
    }
    return true;
}

void diri_cblur_draw_composite(id<MTLRenderCommandEncoder> enc, int32_t idx, float logical_w, float logical_h) {
    if (!g_pipe_comp || idx < 0 || idx >= g_region_count) return;
    id<MTLTexture> ta = g_tex_a[idx];
    id<MTLTexture> th = g_tex_h[idx];
    if (!ta || !th) return;

    const DiriComposerBlurRegion *r = &g_regions[idx];
    CBlurCompU cu = {
        .viewport     = { logical_w, logical_h },
        .draw_rect    = { r->draw[0], r->draw[1], r->draw[2], r->draw[3] },
        .strip_rect   = { r->strip[0], r->strip[1], r->strip[2], r->strip[3] },
        .sheet_rect   = { r->sheet[0], r->sheet[1], r->sheet[2], r->sheet[3] },
        .tex_a_size   = { (float)ta.width, (float)ta.height },
        .tex_h_size   = { (float)(th.width * 2u), (float)(th.height * 2u) },
        .sheet_radius = r->sheet_radius,
        .stack_y0     = r->stack_y0,
        .box_y0       = r->box_y0,
        .box_y1       = r->box_y1,
        .crossfade_h  = r->crossfade_h,
        .bg_rgb       = { r->bg_rgb[0], r->bg_rgb[1], r->bg_rgb[2] },
        .dark_mode    = r->dark_mode,
        .top_strength = r->top_strength,
        .veil         = r->veil,
    };

    [enc setRenderPipelineState:g_pipe_comp];
    [enc setVertexBytes:&cu length:sizeof(cu) atIndex:0];
    [enc setFragmentBytes:&cu length:sizeof(cu) atIndex:0];
    [enc setFragmentTexture:ta atIndex:0];
    [enc setFragmentTexture:th atIndex:1];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
}
