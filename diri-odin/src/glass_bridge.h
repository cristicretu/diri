#ifndef DIRI_GLASS_BRIDGE_H
#define DIRI_GLASS_BRIDGE_H

#include <stdint.h>
#include <stdbool.h>

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#define DIRI_GLASS_MAX_SURFACES 16
#define DIRI_GLASS_MAX_BATCHES  4

#define DIRI_GLASS_KIND_LIQUID_REGULAR 0
#define DIRI_GLASS_KIND_LIQUID_CLEAR   1
#define DIRI_GLASS_KIND_VEV_WITHIN     2
#define DIRI_GLASS_KIND_VEV_BEHIND     3

// Mirrors Glass_Surface in glass_experiment.odin byte-for-byte (4-byte fields only).
typedef struct {
    uint32_t id;
    int32_t  q_at;        // Exact Draw_List quad index where this glass surface draws in painter's order
    float    x, y, w, h;  // Logical points (top-left origin)
    float    radius;      // Corner radius (logical points)
    float    tint_r;
    float    tint_g;
    float    tint_b;
    float    tint_a;
    float    alpha;       // 0..1 surface opacity
    int32_t  kind;        // DIRI_GLASS_KIND_*
    int32_t  interactive;
    int32_t  merge_group;
    int32_t  tier;
} DiriGlassSurface;

// ── Odin FFI ─────────────────────────────────────────────────────────────────
void diri_os_glass_set(const DiriGlassSurface *surfaces, int32_t surface_count);
void diri_os_glass_set_pointer(float x, float y, bool active);
void diri_os_glass_get_pointer(float *x, float *y, bool *active);
bool diri_os_glass_available(void);
bool diri_os_glass_interactive_avail(void);
int32_t diri_os_glass_env_mode(void);
bool diri_os_glass_capture_window(const char *path);
int32_t diri_os_glass_overlay_bytes(void);

// ── Internal Metal Renderer Hooks (platform_macos.m) ─────────────────────────
int32_t diri_glass_surface_count(void);
const DiriGlassSurface *diri_glass_surface_at(int32_t idx);

#ifdef __OBJC__
bool diri_metal_build_cached_psos(
    id<MTLDevice> dev,
    const char *tag,
    const unsigned char *metallib_bytes,
    unsigned int metallib_len,
    MTLRenderPipelineDescriptor * const *descs,
    id<MTLRenderPipelineState> __strong *out_psos,
    int count
);
void diri_glass_prepare_pipelines(id<MTLDevice> dev);
void diri_glass_release(void);

// Encodes minimal 0.5x/0.25x-logical backdrop blur prepasses into the SAME async command buffer
// before the main drawable render pass starts. Returns the number of active glass surfaces ready
// to draw in painter's order during encode_quads (0 when glass is off or unavailable).
int32_t diri_glass_encode_backdrops(
    id<MTLCommandBuffer> cb,
    id<MTLDevice> dev,
    id<MTLRenderPipelineState> quad_pipe,
    id<MTLBuffer> quad_buf,
    const void *quads,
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
);

// Draws glass surface `idx` in-place inside the active main render pass encoder.
void diri_glass_draw_surface(
    id<MTLRenderCommandEncoder> enc,
    int32_t idx,
    float logical_w,
    float logical_h,
    bool dark
);
#endif

#endif // DIRI_GLASS_BRIDGE_H
