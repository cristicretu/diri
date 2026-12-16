// The light along the edge of a driven window (macos_cua_rim.m, cua_rim.metal).
#pragma once
#import <Cocoa/Cocoa.h>

@interface CuaRim : NSObject
// nil when Metal is unavailable or DIRI_CUA_NO_RIM is set; the cursor works without it.
+ (instancetype)rimInView:(NSView *)view container:(CALayer *)container below:(CALayer *)above slot:(uint32_t)slot;
+ (instancetype)rimInView:(NSView *)view below:(CALayer *)above slot:(uint32_t)slot;
- (void)setColor:(uint32_t)rgba dark:(bool)dark;
- (void)layoutForSize:(CGSize)size scale:(CGFloat)scale;
- (void)layoutForSize:(CGSize)size;
- (void)actedAt:(CGPoint)norm reduceMotion:(bool)reduce; // norm: 0..1 in the window, y down
- (void)setSuspended:(bool)suspended;
- (void)redrawNow;
- (void)fadeOut:(double)dur then:(void (^)(void))done;
- (bool)animating;
- (void)stop;
@end

bool cua_rim_draw_offscreen(CGContextRef ctx, CGSize size, CGFloat scale, uint32_t rgba, bool dark, uint32_t slot,
                            float motion, float alive, float reveal, float reveal_from);
