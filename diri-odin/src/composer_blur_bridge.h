// Progressive bottom blur behind the floating chat composer:
// composer_blur.odin <-> composer_blur_bridge.m <-> platform_macos.m. Main thread only.
#pragma once
#include <stdint.h>
#include <stdbool.h>

#define DIRI_COMPOSER_BLUR_MAX 4

/* Matches Composer_Blur_Region in composer_blur.odin: 4-byte members only, logical points. */
typedef struct {
    int32_t q0;             // first chat message quad index in g_quad_buf
    int32_t q1;             // one past last chat message quad index
    float   strip[4];       // capture rect: x, blur_top - overscan, w, (pane_bot - (blur_top - overscan))
    float   draw[4];        // visible composite rect: x, blur_top, w, pane_bot - blur_top
    float   sheet[4];       // sheet rect for rounded bottom corner clip
    float   sheet_radius;
    float   stack_y0;       // top of floating bottom stack
    float   box_y0;         // top of composer box
    float   box_y1;         // bottom of composer box
    float   crossfade_h;    // overlap height where sharp chat fades out
    float   fade_box_top;   // blurred chat alpha at box_y0
    float   fade_box_bot;   // blurred chat alpha at box_y1
    float   blur_scale;     // Gaussian spread multiplier (1.0 = default)
    float   dark_mode;
} DiriComposerBlurRegion;

void    diri_os_composer_blur_set(const DiriComposerBlurRegion *regions, int32_t count);
void    diri_os_composer_blur_release(void);
int32_t diri_os_composer_blur_bytes(void);
bool    diri_os_composer_blur_ready(void);

#ifdef __OBJC__
#import <Metal/Metal.h>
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
            float backing_scale);
void    diri_cblur_draw_composite(id<MTLRenderCommandEncoder> enc, int32_t idx, float logical_w, float logical_h);
#endif
