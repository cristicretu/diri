// The file drop lens: drop_lens.odin <-> drop_lens_bridge.m <-> platform_macos.m. Main thread only.
#pragma once
#include <stdint.h>
#include <stdbool.h>

/* Matches Drop_Lens_Frame in drop_lens.odin: 4-byte members only, points. */
typedef struct {
    int32_t on;
    float x, y;
    float clip[4];
    float radius, bulge, aberration, blur;
    float ring_r, ring_w, ring_amp;
    float rim[4];
} DiriLensFrame;

void diri_os_lens_frame(const DiriLensFrame *f);
void diri_os_lens_release(void);
int32_t diri_os_lens_bytes(void);

#ifdef __OBJC__
#import <Metal/Metal.h>
void diri_lens_prepare(id<MTLDevice> dev);
id<MTLTexture> diri_lens_picture(id<MTLDevice> dev, NSUInteger w, NSUInteger h);
void diri_lens_draw(id<MTLRenderCommandEncoder> enc, NSUInteger w, NSUInteger h, float logical_w);
#endif
