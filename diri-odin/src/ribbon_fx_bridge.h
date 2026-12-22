// The screensaver's moments: screensaver_moments.odin <-> ribbon_fx_bridge.m <-> platform_macos.m. Main thread only.
#pragma once
#include <stdbool.h>
#include <stdint.h>

/* Matches Ribbon_Fx in screensaver_moments.odin and FxU in ribbon_fx.metal: 4-byte members only, points. */
typedef struct {
    int32_t kind;
    float amt;
    float front_in, front_out;
    float t;
    float x, y;
    float turn;
    float size[2];
} DiriRibbonFx;

void diri_os_ribbon_fx_prepare(void);
void diri_os_ribbon_fx(const DiriRibbonFx *f); /* for the frame being built; NULL = none, and its picture goes */
void diri_os_ribbon_fx_release(void);

#ifdef __OBJC__
#import <Metal/Metal.h>
void diri_ribbon_fx_prepare(id<MTLDevice> dev);
id<MTLTexture> diri_ribbon_fx_picture(id<MTLDevice> dev, NSUInteger w, NSUInteger h);
void diri_ribbon_fx_step(id<MTLCommandBuffer> cb); /* once the picture is drawn: the ice grows, if there is any */
void diri_ribbon_fx_draw(id<MTLRenderCommandEncoder> enc);
#endif
