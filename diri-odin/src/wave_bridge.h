// Between platform_macos.m's frame and wave_bridge.m. Main thread only.
#pragma once
#import <Metal/Metal.h>

int diri_wave_mode(void);
void diri_wave_prepare(id<MTLDevice> dev);
id<MTLTexture> diri_wave_picture(id<MTLDevice> dev, NSUInteger w, NSUInteger h);
void diri_wave_picture_done(id<MTLCommandBuffer> cb);
void diri_wave_draw(id<MTLDevice> dev, id<MTLRenderCommandEncoder> enc, NSUInteger w, NSUInteger h);
void diri_wave_frame_done(void);
