// The light along the edge of the window an agent is driving (cua_rim.metal draws it).
//
// One CuaRim per lane panel (macos_cua_overlay.m). It shows where the agent works (only that
// window's edge) and who (the agent's colour, a per-agent rhythm), spreads in from the first
// action, moves slowly while the agent acts, comes to rest while it thinks, and fades when the
// agent lets go.
//
// Cost: four CAMetalLayers in a band along the edges (never the middle of the window), one small
// fragment pass per strip, frames only while something moves. At rest the display link is paused
// and nothing is drawn. The pipeline exists only while some lane is on screen.
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>

#include "cua_shims.h"
#include "cua_rim.h"
#include "../build/cua_rim_lib.h"
#include <math.h>

// Matches RimU in cua_rim.metal.
typedef struct {
    float size[2], origin[2], px[2];
    float scale, corner, time, alive, reveal, reveal_from, seed, width, strength, hair, split, dark;
    float lab[3][3];
} CuaRimU;

static const double kRimIn       = 0.6;  // fade in
static const double kRimReveal   = 1.1;  // spread around the window
static const double kRimLive     = 8.0;  // keeps moving this long after an action
static const double kRimSettle   = 1.6;  // then slows to rest over this
static const CGFloat kRimCorner  = 24.0; // over most windows' radius: the light stays inside them
static const CGFloat kRimWidth   = 11.0;
static const CGFloat kRimBand    = 60.0; // strips this deep, points

// ── Shared GPU state: exists while any rim does ──────────────────────────────

static id<MTLDevice> g_dev;
static id<MTLCommandQueue> g_queue;
static id<MTLRenderPipelineState> g_pipe;
static int g_users;

static bool rim_gpu_acquire(void) {
    if (g_pipe) { g_users++; return true; }
    if (getenv("DIRI_CUA_NO_RIM")) return false;
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) return false;
    dispatch_data_t data = dispatch_data_create(CUA_RIM_METALLIB, CUA_RIM_METALLIB_LEN, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithData:data error:&err];
    if (!lib) return false;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"rim_vs"];
    pd.fragmentFunction = [lib newFunctionWithName:@"rim_fs"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    id<MTLRenderPipelineState> pipe = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!pipe) return false;
    g_dev = dev;
    g_queue = [dev newCommandQueue];
    g_pipe = pipe;
    g_users = 1;
    return true;
}

static void rim_gpu_release(void) {
    if (g_users <= 0) return;
    if (--g_users > 0) return;
    g_pipe = nil;
    g_queue = nil;
    g_dev = nil;
}

bool cua_hal_rim_gpu_alive(void) { return g_pipe != nil; }

// ── Colour ───────────────────────────────────────────────────────────────────

static float srgb_to_lin(float c) { return c <= 0.04045f ? c / 12.92f : powf((c + 0.055f) / 1.055f, 2.4f); }

static void srgb_to_oklab(float r, float g, float b, float out[3]) {
    r = srgb_to_lin(r); g = srgb_to_lin(g); b = srgb_to_lin(b);
    float l = cbrtf(0.4122214708f * r + 0.5363325363f * g + 0.0514459929f * b);
    float m = cbrtf(0.2119034982f * r + 0.6806995451f * g + 0.1073969566f * b);
    float s = cbrtf(0.0883024619f * r + 0.2817188376f * g + 0.6299787005f * b);
    out[0] = 0.2104542553f * l + 0.7936177850f * m - 0.0040720468f * s;
    out[1] = 1.9779984951f * l - 2.4285922050f * m + 0.4505937099f * s;
    out[2] = 0.0259040371f * l + 0.7827717662f * m - 0.8086757660f * s;
}

// The agent's colour and two close neighbours (a little hue either way, one lighter), so the
// light has some life in it without reading as a rainbow or as another agent.
static void rim_palette(uint32_t rgba, bool dark, float lab[3][3]) {
    float base[3];
    srgb_to_oklab(((rgba >> 24) & 0xFF) / 255.0f, ((rgba >> 16) & 0xFF) / 255.0f, ((rgba >> 8) & 0xFF) / 255.0f, base);
    float C = hypotf(base[1], base[2]), h = atan2f(base[2], base[1]);
    C = fmaxf(C, 0.09f); // a grey tint still needs some colour to glow
    float L = dark ? fminf(fmaxf(base[0], 0.68f), 0.82f) : fminf(fmaxf(base[0], 0.5f), 0.64f);
    const float dh[3] = {0.0f, 0.32f, -0.26f}, dl[3] = {0.0f, 0.05f, 0.09f}, dc[3] = {1.0f, 0.95f, 0.85f};
    for (int i = 0; i < 3; i++) {
        lab[i][0] = fminf(L + dl[i], 0.9f);
        lab[i][1] = C * dc[i] * cosf(h + dh[i]);
        lab[i][2] = C * dc[i] * sinf(h + dh[i]);
    }
}

static CuaRimU rim_uniforms(CGSize size, CGFloat scale, uint32_t rgba, bool dark, uint32_t slot) {
    CuaRimU u;
    memset(&u, 0, sizeof(u));
    u.size[0] = (float)size.width;
    u.size[1] = (float)size.height;
    u.scale = (float)scale;
    u.corner = (float)fmin(kRimCorner, fmin(size.width, size.height) * 0.5);
    u.seed = (float)(fmod(slot * 1.6180339, 7.0) + 0.37);
    u.width = (float)kRimWidth;
    u.strength = dark ? 0.36f : 0.42f;
    u.hair = dark ? 0.85f : 0.75f;
    u.split = 0.7f;
    u.dark = dark ? 1.0f : 0.0f;
    rim_palette(rgba, dark, u.lab);
    return u;
}

// The four strips: top and bottom span the width (with the corners), the sides fill between.
static int rim_strips(CGSize size, CGRect out[4]) {
    CGFloat b = fmin(kRimBand, floor(fmin(size.width, size.height) * 0.5));
    if (b < 1) return 0;
    out[0] = CGRectMake(0, 0, size.width, b);
    out[1] = CGRectMake(0, size.height - b, size.width, b);
    CGFloat mid = size.height - 2 * b;
    if (mid < 1) return 2;
    out[2] = CGRectMake(0, b, b, mid);
    out[3] = CGRectMake(size.width - b, b, b, mid);
    return 4;
}

static void rim_encode(id<MTLCommandBuffer> cb, id<MTLTexture> tex, CuaRimU u) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = tex;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    [enc setRenderPipelineState:g_pipe];
    [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [enc endEncoding];
}

// ── The live rim ─────────────────────────────────────────────────────────────

@interface CuaRim ()
@property (weak) NSView *view;
@property (strong) CALayer *host;
@property (strong) NSArray<CAMetalLayer *> *strips;
@property (strong) CADisplayLink *link;
@property (assign) CGSize size;
@property (assign) CGFloat scale;
@property (assign) int stripCount;
@property (assign) uint32_t rgba;
@property (assign) uint32_t slot;
@property (assign) bool dark;
@property (assign) bool reduce;
@property (assign) double start, lastAct, lastTick, fadeStart, fadeDur;
@property (assign) double motion, energy;
@property (assign) float revealFrom;
@property (assign) bool acted;
@property (nonatomic, assign) bool suspended;
@property (copy) void (^onFaded)(void);
@end

@implementation CuaRim {
    CGRect _rects[4]; // the strips, y down like the shader
}

+ (instancetype)rimInView:(NSView *)view container:(CALayer *)container below:(CALayer *)above slot:(uint32_t)slot {
    CALayer *parent = container ?: view.layer;
    if (!parent || !rim_gpu_acquire()) return nil;
    CuaRim *r = [CuaRim new];
    r.view = view;
    r.slot = slot;
    r.scale = view.window.backingScaleFactor > 0 ? view.window.backingScaleFactor : 2.0;
    r.host = [CALayer layer];
    r.host.anchorPoint = CGPointZero;
    NSMutableArray *ls = [NSMutableArray array];
    for (int i = 0; i < 4; i++) {
        CAMetalLayer *m = [CAMetalLayer layer];
        m.device = g_dev;
        m.pixelFormat = MTLPixelFormatBGRA8Unorm;
        m.opaque = NO;
        m.framebufferOnly = YES;
        m.maximumDrawableCount = 2;
        m.contentsScale = r.scale;
        m.anchorPoint = CGPointZero;
        m.hidden = YES;
        [r.host addSublayer:m];
        [ls addObject:m];
    }
    r.strips = ls;
    if (above && above.superlayer == parent) [parent insertSublayer:r.host below:above];
    else [parent addSublayer:r.host];
    r.start = CACurrentMediaTime();
    r.fadeStart = -1;
    r.revealFrom = 0.0f;
    return r;
}

+ (instancetype)rimInView:(NSView *)view below:(CALayer *)above slot:(uint32_t)slot {
    return [self rimInView:view container:view.layer below:above slot:slot];
}

- (void)setColor:(uint32_t)rgba dark:(bool)dark {
    self.rgba = rgba;
    self.dark = dark;
}

- (void)layoutForSize:(CGSize)size scale:(CGFloat)scale {
    CGFloat useScale = scale > 0.0 ? scale : (self.view.window.backingScaleFactor > 0 ? self.view.window.backingScaleFactor : self.scale);
    if (useScale <= 0.0) useScale = 2.0;
    if (CGSizeEqualToSize(size, self.size) && fabs(useScale - self.scale) < 0.01) return;
    self.size = size;
    self.scale = useScale;
    CGRect *r = _rects;
    int n = rim_strips(size, r);
    self.stripCount = n;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.host.frame = CGRectMake(0, 0, size.width, size.height);
    for (int i = 0; i < 4; i++) {
        CAMetalLayer *m = self.strips[i];
        m.contentsScale = useScale;
        m.hidden = i >= n;
        if (i >= n) continue;
        m.frame = CGRectMake(r[i].origin.x, size.height - r[i].origin.y - r[i].size.height, r[i].size.width, r[i].size.height);
        m.drawableSize = CGSizeMake(round(r[i].size.width * useScale), round(r[i].size.height * useScale));
    }
    [CATransaction commit];
    if (!self.suspended) {
        [self redrawNow];
        [self wake];
    }
}

- (void)layoutForSize:(CGSize)size {
    CGFloat sc = self.view.window.backingScaleFactor > 0 ? self.view.window.backingScaleFactor : self.scale;
    [self layoutForSize:size scale:sc];
}

// norm: the action point, 0..1 within the window, y down.
- (void)actedAt:(CGPoint)norm reduceMotion:(bool)reduce {
    double now = CACurrentMediaTime();
    self.reduce = reduce;
    if (!self.acted) {
        self.acted = true;
        self.start = now;
        self.revealFrom = [self aroundOf:norm];
    }
    if (self.fadeStart >= 0) { // taken up again while fading: come back
        self.fadeStart = -1;
        self.onFaded = nil;
    }
    self.lastAct = now;
    [self wake];
}

// Where on the way around the window (0..1, as edge_at measures it) the point nearest `norm` is.
- (float)aroundOf:(CGPoint)norm {
    CGFloat w = self.size.width, h = self.size.height;
    if (w <= 0 || h <= 0) return 0;
    CGFloat x = norm.x * w - w * 0.5, y = norm.y * h - h * 0.5;
    CGFloat r = fmin(kRimCorner, fmin(w, h) * 0.5);
    CGFloat ex = fmax(w * 0.5 - r, 0), ey = fmax(h * 0.5 - r, 0), arc = 0.5 * M_PI * r;
    CGFloat quarter = ex + arc + ey;
    // Nearest side, then the length from the middle of the top as edge_at counts it.
    CGFloat dx = w * 0.5 - fabs(x), dy = h * 0.5 - fabs(y), s;
    if (dy <= dx) s = fmin(fabs(x), ex); // top or bottom
    else s = ex + arc + ey - fmin(fabs(y), ey);
    CGFloat along;
    if (x >= 0) along = y < 0 ? s : 2 * quarter - s;
    else along = y >= 0 ? 2 * quarter + s : 4 * quarter - s;
    return (float)(along / (4 * quarter));
}

- (void)fadeOut:(double)dur then:(void (^)(void))done {
    if (self.fadeStart >= 0) { self.onFaded = done; return; }
    self.fadeStart = CACurrentMediaTime();
    self.fadeDur = self.reduce ? fmin(dur, 0.2) : dur;
    self.onFaded = done;
    [self wake];
}

- (void)setSuspended:(bool)suspended {
    if (_suspended == suspended) return;
    _suspended = suspended;
    if (_suspended) {
        if (self.link) self.link.paused = YES;
    } else {
        [self redrawNow];
        [self wake];
    }
}

- (void)redrawNow {
    if (!g_pipe || self.size.width < 2 || !self.acted) return;
    double now = CACurrentMediaTime();
    bool rm = self.reduce;
    double alive = ease_out((now - self.start) / (rm ? 0.2 : kRimIn));
    double reveal = rm ? 1.0 : ease_out((now - self.start) / kRimReveal);
    if (self.fadeStart >= 0) {
        double f = (now - self.fadeStart) / fmax(self.fadeDur, 0.01);
        alive *= 1.0 - ease_in_out(f);
    }
    [self drawAlive:(float)alive reveal:(float)reveal];
}

- (void)wake {
    if (!self.view || self.suspended) return;
    if (!self.link) {
        self.link = [self.view displayLinkWithTarget:self selector:@selector(tick:)];
        if (!self.link) {
            NSScreen *scr = [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
            if (scr) self.link = [scr displayLinkWithTarget:self selector:@selector(tick:)];
        }
        if (!self.link) return;
        // Slow light: 30 frames a second is plenty, and halves the work of a 60/120 Hz display.
        self.link.preferredFrameRateRange = CAFrameRateRangeMake(24, 60, 30);
        [self.link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        self.lastTick = CACurrentMediaTime();
    }
    if (self.link.paused) self.lastTick = CACurrentMediaTime();
    self.link.paused = NO;
}

static double ease_out(double t) { t = fmin(fmax(t, 0), 1); return 1 - pow(1 - t, 3); }
static double ease_in_out(double t) { t = fmin(fmax(t, 0), 1); return t * t * (3 - 2 * t); }

- (void)tick:(CADisplayLink *)link {
    if (self.suspended) { link.paused = YES; return; }
    double now = CACurrentMediaTime();
    double dt = fmin(fmax(now - self.lastTick, 0), 0.1);
    self.lastTick = now;
    bool rm = self.reduce;
    double want = (!rm && now - self.lastAct < kRimLive) ? 1.0 : 0.0;
    double rate = dt / (want > self.energy ? 0.5 : kRimSettle);
    self.energy = want > self.energy ? fmin(want, self.energy + rate) : fmax(want, self.energy - rate);
    self.motion += dt * ease_in_out(self.energy);

    double alive = ease_out((now - self.start) / (rm ? 0.2 : kRimIn));
    double reveal = rm ? 1.0 : ease_out((now - self.start) / kRimReveal);
    bool faded = false;
    if (self.fadeStart >= 0) {
        double f = (now - self.fadeStart) / fmax(self.fadeDur, 0.01);
        alive *= 1.0 - ease_in_out(f);
        faded = f >= 1.0;
    }
    [self drawAlive:(float)alive reveal:(float)reveal];
    if (faded) {
        link.paused = YES;
        void (^done)(void) = self.onFaded;
        self.onFaded = nil;
        if (done) done();
        return;
    }
    // At rest: nothing moves until the next action, so stop asking for frames.
    if (self.fadeStart < 0 && self.energy <= 0 && alive >= 1.0 && reveal >= 1.0) link.paused = YES;
}

- (void)drawAlive:(float)alive reveal:(float)reveal {
    if (!g_pipe || self.size.width < 2) return;
    CuaRimU u = rim_uniforms(self.size, self.scale, self.rgba, self.dark, self.slot);
    u.time = (float)self.motion;
    u.alive = alive;
    u.reveal = reveal;
    u.reveal_from = self.revealFrom;
    id<MTLCommandBuffer> cb = [g_queue commandBuffer];
    for (int i = 0; i < self.stripCount; i++) {
        CAMetalLayer *m = self.strips[i];
        id<CAMetalDrawable> d = [m nextDrawable];
        if (!d) continue;
        CuaRimU s = u;
        s.origin[0] = (float)_rects[i].origin.x;
        s.origin[1] = (float)_rects[i].origin.y;
        s.px[0] = (float)m.drawableSize.width;
        s.px[1] = (float)m.drawableSize.height;
        rim_encode(cb, d.texture, s);
        [cb presentDrawable:d];
    }
    [cb commit];
}

- (bool)animating { return self.link && !self.link.paused; }

- (void)stop {
    [self.link invalidate];
    self.link = nil;
    [self.host removeFromSuperlayer];
    self.strips = nil;
    self.host = nil;
    if (self.onFaded) self.onFaded = nil;
    rim_gpu_release();
}

@end

// ── Offscreen: stills and timing for tests and the PR ────────────────────────

// Draws the rim of a `size` window over `ctx` (y-down, points), as it looks at `motion` seconds
// of movement with the given fade and spread.
bool cua_rim_draw_offscreen(CGContextRef ctx, CGSize size, CGFloat scale, uint32_t rgba, bool dark, uint32_t slot,
                            float motion, float alive, float reveal, float reveal_from) {
    if (!rim_gpu_acquire()) return false;
    bool ok = false;
    @autoreleasepool {
        NSUInteger w = (NSUInteger)lround(size.width * scale), h = (NSUInteger)lround(size.height * scale);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModeShared;
        id<MTLTexture> tex = [g_dev newTextureWithDescriptor:td];
        if (tex) {
            CuaRimU u = rim_uniforms(size, scale, rgba, dark, slot);
            u.time = motion;
            u.alive = alive;
            u.reveal = reveal;
            u.reveal_from = reveal_from;
            u.px[0] = (float)w;
            u.px[1] = (float)h;
            id<MTLCommandBuffer> cb = [g_queue commandBuffer];
            rim_encode(cb, tex, u);
            [cb commit];
            [cb waitUntilCompleted];
            NSMutableData *bytes = [NSMutableData dataWithLength:w * h * 4];
            [tex getBytes:bytes.mutableBytes bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
            CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            CGDataProviderRef dp = CGDataProviderCreateWithCFData((__bridge CFDataRef)bytes);
            CGImageRef img = CGImageCreate(w, h, 8, 32, w * 4, cs,
                                           (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little,
                                           dp, NULL, false, kCGRenderingIntentDefault);
            if (img) {
                // ctx is y-down: draw the image right side up.
                CGContextSaveGState(ctx);
                CGContextTranslateCTM(ctx, 0, size.height);
                CGContextScaleCTM(ctx, 1, -1);
                CGContextDrawImage(ctx, CGRectMake(0, 0, size.width, size.height), img);
                CGContextRestoreGState(ctx);
                CGImageRelease(img);
                ok = true;
            }
            CGDataProviderRelease(dp);
            CGColorSpaceRelease(cs);
        }
    }
    rim_gpu_release();
    return ok;
}

// GPU time of one live frame (the four strips) for a window of w x h pixels at 2x: median of
// `frames` runs, milliseconds. Returns -1 without Metal.
double cua_hal_rim_gpu_ms(int32_t w_px, int32_t h_px, int32_t frames) {
    if (!rim_gpu_acquire()) return -1;
    double med = -1;
    @autoreleasepool {
        CGFloat scale = 2.0;
        CGSize size = CGSizeMake(w_px / scale, h_px / scale);
        CGRect r[4];
        int n = rim_strips(size, r);
        id<MTLTexture> tex[4];
        for (int i = 0; i < n; i++) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                          width:(NSUInteger)lround(r[i].size.width * scale)
                                                                                         height:(NSUInteger)lround(r[i].size.height * scale)
                                                                                      mipmapped:NO];
            td.usage = MTLTextureUsageRenderTarget;
            td.storageMode = MTLStorageModePrivate;
            tex[i] = [g_dev newTextureWithDescriptor:td];
        }
        NSMutableArray<NSNumber *> *ms = [NSMutableArray array];
        for (int f = 0; f < frames + 5; f++) {
            CuaRimU u = rim_uniforms(size, scale, 0xD97857FF, true, 1);
            u.time = f / 30.0f;
            u.alive = 1;
            u.reveal = 1;
            id<MTLCommandBuffer> cb = [g_queue commandBuffer];
            for (int i = 0; i < n; i++) {
                CuaRimU s = u;
                s.origin[0] = (float)r[i].origin.x;
                s.origin[1] = (float)r[i].origin.y;
                s.px[0] = (float)tex[i].width;
                s.px[1] = (float)tex[i].height;
                rim_encode(cb, tex[i], s);
            }
            [cb commit];
            [cb waitUntilCompleted];
            if (f >= 5) [ms addObject:@((cb.GPUEndTime - cb.GPUStartTime) * 1000.0)];
        }
        [ms sortUsingSelector:@selector(compare:)];
        if (ms.count) med = ms[ms.count / 2].doubleValue;
    }
    rim_gpu_release();
    return med;
}
