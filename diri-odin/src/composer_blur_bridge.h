// Progressive bottom blur behind the floating chat composer:
// composer_blur.odin <-> composer_blur_bridge.m <-> platform_macos.m, and plat/plat_blur.h on Linux
// and Windows. Main thread only.
#pragma once
#include <stdint.h>
#include <stdbool.h>

#define DIRI_COMPOSER_BLUR_MAX 8

/* Matches Composer_Blur_Region in composer_blur.odin: 4-byte members only, logical points. */
typedef struct {
    int32_t q0;             // first chat message quad index in g_quad_buf
    int32_t q1;             // one past last chat message quad index
    float   strip[4];       // capture rect (with overscan toward the sharp side)
    float   draw[4];        // visible composite rect
    float   sheet[4];       // sheet rect for rounded corner clip
    float   sheet_radius;
    float   stack_y0;       // bottom: top of floating stack; top: header bottom (vp.y)
    float   box_y0;         // bottom: top of composer box; top: pane top
    float   box_y1;         // bottom: bottom of composer box; top: header midpoint y
    float   crossfade_h;    // overlap height where sharp chat fades out
    float   bg_rgb[3];      // effective sheet color for the progressive color-gradient blend
    float   blur_scale;     // Gaussian spread multiplier (1.0 = default)
    float   dark_mode;
    float   top_strength;   // 0 = bottom composer blur; (0..1] = top header progressive blur
    float   veil;           // > 0: the whole draw rect, evenly blurred and washed, at this opacity
    int32_t veil_q0;        // veil: captures [veil_q0, q0) and composites at q0 == q1
} DiriComposerBlurRegion;

void    diri_os_composer_blur_set(const DiriComposerBlurRegion *regions, int32_t count);
void    diri_os_composer_blur_release(void);
int32_t diri_os_composer_blur_bytes(void);
bool    diri_os_composer_blur_ready(void);

#ifdef __OBJC__
#import <Metal/Metal.h>
bool    diri_metal_build_cached_psos(
            id<MTLDevice> dev,
            const char *tag,
            const unsigned char *metallib_bytes,
            unsigned int metallib_len,
            MTLRenderPipelineDescriptor * const *descs,
            id<MTLRenderPipelineState> __strong *out_psos,
            int count);
void    diri_cblur_prepare(id<MTLDevice> dev);
int32_t diri_cblur_count(void);
const DiriComposerBlurRegion *diri_cblur_region(int32_t idx);
bool    diri_cblur_encode_prepasses(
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
            uint64_t tex_gen,
            bool dark);
void    diri_cblur_draw_composite(id<MTLRenderCommandEncoder> enc, int32_t idx, float logical_w, float logical_h);
#endif
