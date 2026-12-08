// Agent cursor overlay + background-first focus control for diri-cua.
//
// Cursor: one borderless NSPanel per lane (agent session slot), created on the first action,
// pinned just above the target window with orderWindow:relativeTo: (never activates), and
// closed ~1.2 s after the last action. Nothing exists while no action runs: no window, no
// timer (the hide is a one-shot dispatch_after). Motion is Core Animation, so the glide and
// ripple run in the render server, not in this process.
//
// The panel never takes focus: non-activating style, canBecomeKey/Main NO, ignores the mouse,
// the process is an Accessory app (no Dock icon, no Cmd-Tab), and sharingType None keeps it
// out of window captures, including the agent's own screenshots.
//
// Focus: cua_hal_open opens URLs/apps through NSWorkspace with activates = NO; the caller
// (Odin) watches the frontmost pid and puts the owner's app back if a target activated itself.

#import <ApplicationServices/ApplicationServices.h>
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#import <stdatomic.h>

#include "cua_shims.h"
#include <string.h>

bool cua_window_bounds(uint32_t window_id, CGRect *out_rect); // macos_cua_shim.m

#define CUA_LANES 16
static const double kHideAfter = 1.2;   // seconds after the last action
static const double kFadeOut   = 0.2;

// ── Main run loop (owned by `diri-cua mcp`) ──────────────────────────────────

static atomic_bool g_loop_running = false;
static atomic_bool g_loop_quit = false;
static atomic_int  g_window_count = 0;

int32_t cua_hal_default_browser_path(char *out, int32_t cap) {
    @autoreleasepool {
        NSURL *probe = [NSURL URLWithString:@"https://example.com"];
        NSURL *app = [[NSWorkspace sharedWorkspace] URLForApplicationToOpenURL:probe];
        if (!app || !out || cap <= 1) return 0;
        const char *p = app.path.fileSystemRepresentation;
        size_t n = strlen(p);
        if ((int32_t)n >= cap) return 0;
        memcpy(out, p, n + 1);
        return (int32_t)n;
    }
}

bool cua_hal_gui_session_available(void) {
    if (getenv("DIRI_CUA_NO_CURSOR")) return false;
    CFDictionaryRef d = CGSessionCopyCurrentDictionary();
    if (!d) return false;
    CFRelease(d);
    return true;
}

void cua_hal_overlay_run_main_loop(void) {
    if (![NSThread isMainThread]) return;
    // A port keeps the run loop alive while idle; it sleeps in mach_msg (0% CPU).
    NSPort *keepalive = [NSMachPort port];
    [[NSRunLoop mainRunLoop] addPort:keepalive forMode:NSDefaultRunLoopMode];
    atomic_store(&g_loop_running, true);
    while (!atomic_load(&g_loop_quit)) {
        @autoreleasepool {
            [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate distantFuture]];
        }
    }
    atomic_store(&g_loop_running, false);
}

void cua_hal_overlay_quit_main_loop(void) {
    atomic_store(&g_loop_quit, true);
    dispatch_async(dispatch_get_main_queue(), ^{
        CFRunLoopStop(CFRunLoopGetMain());
    });
}

bool cua_hal_overlay_loop_running(void) { return atomic_load(&g_loop_running); }

int32_t cua_hal_overlay_window_count(void) { return atomic_load(&g_window_count); }

// ── Lane panel ───────────────────────────────────────────────────────────────

@interface CuaLanePanel : NSPanel
@end
@implementation CuaLanePanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

@interface CuaLane : NSObject
@property (strong) CuaLanePanel *panel;
@property (strong) CALayer      *canvas;   // y-up (AppKit) coordinates, sized to the target window
@property (strong) CALayer      *cursor;   // pointer + label; anchor (0,1) = hotspot
@property (strong) CAShapeLayer *pointer;
@property (strong) CALayer      *pill;
@property (strong) CATextLayer  *pillText;
@property (strong) CAShapeLayer *ripple;
@property (strong) CAShapeLayer *outline;
@property (assign) uint64_t      gen;
@property (assign) BOOL          shown;
@end
@implementation CuaLane
@end

static CuaLane *g_lanes[CUA_LANES];

static CGColorRef rgba_color(uint32_t rgba, CGFloat alpha) {
    CGFloat r = ((rgba >> 24) & 0xFF) / 255.0;
    CGFloat g = ((rgba >> 16) & 0xFF) / 255.0;
    CGFloat b = ((rgba >> 8) & 0xFF) / 255.0;
    return (CGColorRef)CFAutorelease(CGColorCreateSRGB(r, g, b, alpha));
}

#define CURSOR_BOX_H 40.0

// The macOS arrow (13 x 20 pt), hotspot at the top-left of the cursor box. Points are listed
// y-down and flipped into the box's y-up space; no layer uses geometryFlipped, so the live
// panel and renderInContext (PNG checks) draw identically.
static CGPathRef arrow_path(void) {
    static const CGFloat pts[7][2] = {
        {0, 0}, {0, 17}, {4.2, 13.2}, {7.0, 19.6}, {9.7, 18.4}, {7.0, 12.2}, {12.6, 12.2},
    };
    CGMutablePathRef p = CGPathCreateMutable();
    for (int i = 0; i < 7; i++) {
        CGFloat x = pts[i][0], y = CURSOR_BOX_H - pts[i][1];
        if (i == 0) CGPathMoveToPoint(p, NULL, x, y);
        else CGPathAddLineToPoint(p, NULL, x, y);
    }
    CGPathCloseSubpath(p);
    return p;
}

// Window-style (top-left, y-down) point/rect -> the canvas's y-up space of height `h`.
static CGPoint flip_pt(CGPoint p, CGFloat h) { return CGPointMake(p.x, h - p.y); }
static CGRect  flip_rect(CGRect r, CGFloat h) { return CGRectMake(r.origin.x, h - r.origin.y - r.size.height, r.size.width, r.size.height); }

// Builds the layer tree shared by the live panel and the PNG renderer.
static void lane_build_layers(CuaLane *lane, CGFloat scale) {
    CALayer *canvas = [CALayer layer];
    canvas.anchorPoint = CGPointZero;

    // Element outline: shows what the action targets, then fades.
    CAShapeLayer *outline = [CAShapeLayer layer];
    outline.fillColor = NULL;
    outline.lineWidth = 1.5;
    outline.opacity = 0;
    [canvas addSublayer:outline];

    // Click ripple, centred on the hotspot.
    CAShapeLayer *ripple = [CAShapeLayer layer];
    ripple.bounds = CGRectMake(0, 0, 30, 30);
    CGPathRef ring = CGPathCreateWithEllipseInRect(CGRectInset(ripple.bounds, 1, 1), NULL);
    ripple.path = ring;
    CGPathRelease(ring);
    ripple.fillColor = NULL;
    ripple.lineWidth = 2.0;
    ripple.opacity = 0;
    [canvas addSublayer:ripple];

    CALayer *cursor = [CALayer layer];
    cursor.bounds = CGRectMake(0, 0, 160, CURSOR_BOX_H);
    cursor.anchorPoint = CGPointMake(0, 1); // position == hotspot (top-left)
    cursor.opacity = 0;

    CAShapeLayer *ptr = [CAShapeLayer layer];
    CGPathRef ap = arrow_path();
    ptr.path = ap;
    CGPathRelease(ap);
    ptr.strokeColor = CGColorGetConstantColor(kCGColorWhite);
    ptr.lineWidth = 1.4;
    ptr.lineJoin = kCALineJoinRound;
    // A soft shadow keeps the arrow readable on white and on black.
    ptr.shadowColor = CGColorGetConstantColor(kCGColorBlack);
    ptr.shadowOpacity = 0.35f;
    ptr.shadowRadius = 2.0;
    ptr.shadowOffset = CGSizeMake(0, -1); // y-up: just below
    [cursor addSublayer:ptr];

    CALayer *pill = [CALayer layer];
    pill.frame = CGRectMake(12, CURSOR_BOX_H - 34, 60, 16); // 18 pt below the hotspot
    pill.cornerRadius = 4.0;
    pill.hidden = YES;
    [cursor addSublayer:pill];

    CATextLayer *txt = [CATextLayer layer];
    txt.frame = CGRectMake(5, 1.5, 50, 14);
    txt.font = (__bridge CFTypeRef)[NSFont systemFontOfSize:10.5 weight:NSFontWeightMedium];
    txt.fontSize = 10.5;
    txt.contentsScale = scale;
    txt.foregroundColor = CGColorGetConstantColor(kCGColorWhite);
    txt.truncationMode = kCATruncationEnd;
    [pill addSublayer:txt];

    [canvas addSublayer:cursor];

    lane.canvas = canvas;
    lane.cursor = cursor;
    lane.pointer = ptr;
    lane.pill = pill;
    lane.pillText = txt;
    lane.ripple = ripple;
    lane.outline = outline;
}

static void lane_set_style(CuaLane *lane, uint32_t rgba, const char *label) {
    lane.pointer.fillColor = rgba_color(rgba, 1.0);
    lane.ripple.strokeColor = rgba_color(rgba, 1.0);
    lane.outline.strokeColor = rgba_color(rgba, 0.9);
    lane.pill.backgroundColor = rgba_color(rgba, 0.92);
    NSString *s = (label && label[0]) ? [NSString stringWithUTF8String:label] : nil;
    if (s.length > 0) {
        lane.pillText.string = s;
        NSDictionary *attrs = @{NSFontAttributeName: [NSFont systemFontOfSize:10.5 weight:NSFontWeightMedium]};
        CGFloat w = fmin(120.0, ceil([s sizeWithAttributes:attrs].width) + 10.0);
        lane.pill.frame = CGRectMake(12, CURSOR_BOX_H - 34, w, 16);
        lane.pillText.frame = CGRectMake(5, 1.5, w - 10, 14);
        lane.pill.hidden = NO;
    } else {
        lane.pill.hidden = YES;
    }
}

static NSRect cg_to_cocoa(CGRect r) {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    CGFloat primary_h = screens.count > 0 ? screens[0].frame.size.height : 900.0;
    return NSMakeRect(r.origin.x, primary_h - (r.origin.y + r.size.height), r.size.width, r.size.height);
}

static bool g_app_ready = false;

static bool ensure_accessory_app(void) {
    if (g_app_ready) return true;
    if (!cua_hal_gui_session_available()) return false;
    // Accessory: no Dock icon, no menu bar, not in Cmd-Tab. Never call activate.
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    g_app_ready = true;
    return true;
}

static CuaLane *lane_create(CGRect cg_frame) {
    CuaLanePanel *p = [[CuaLanePanel alloc] initWithContentRect:cg_to_cocoa(cg_frame)
                                                      styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                        backing:NSBackingStoreBuffered
                                                          defer:YES];
    p.opaque = NO;
    p.backgroundColor = [NSColor clearColor];
    p.hasShadow = NO;
    p.ignoresMouseEvents = YES;
    p.level = NSNormalWindowLevel;          // same level as the target, ordered right above it
    p.hidesOnDeactivate = NO;               // this process is never active
    p.releasedWhenClosed = NO;
    p.becomesKeyOnlyIfNeeded = YES;
    p.floatingPanel = NO;
    p.sharingType = NSWindowSharingNone;    // out of screenshots and recordings
    p.excludedFromWindowsMenu = YES;
    p.animationBehavior = NSWindowAnimationBehaviorNone;
    p.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                           NSWindowCollectionBehaviorStationary |
                           NSWindowCollectionBehaviorIgnoresCycle |
                           NSWindowCollectionBehaviorFullScreenAuxiliary;
    NSView *v = p.contentView;
    v.wantsLayer = YES;
    v.layer.masksToBounds = YES;

    CuaLane *lane = [CuaLane new];
    lane.panel = p;
    lane_build_layers(lane, p.backingScaleFactor > 0 ? p.backingScaleFactor : 2.0);
    lane.canvas.frame = v.layer.bounds;
    [v.layer addSublayer:lane.canvas];
    atomic_fetch_add(&g_window_count, 1);
    return lane;
}

static void lane_close(uint32_t idx) {
    CuaLane *lane = g_lanes[idx];
    if (!lane) return;
    [lane.panel orderOut:nil];
    [lane.panel close];
    g_lanes[idx] = nil;
    atomic_fetch_sub(&g_window_count, 1);
}

static void lane_schedule_hide(uint32_t idx, uint64_t gen) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kHideAfter * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        CuaLane *lane = g_lanes[idx];
        if (!lane || lane.gen != gen) return; // a newer action re-armed it
        [CATransaction begin];
        [CATransaction setAnimationDuration:kFadeOut];
        lane.canvas.opacity = 0;
        [CATransaction commit];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((kFadeOut + 0.05) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            CuaLane *l2 = g_lanes[idx];
            if (l2 && l2.gen == gen) lane_close(idx);
        });
    });
}

static void lane_apply(CuaLane *lane, const CuaCursorOverlayEvent *ev, CGSize size, bool fresh, bool reduce_motion) {
    CGPoint dst = flip_pt(CGPointMake(ev->norm_x * size.width, ev->norm_y * size.height), size.height);
    bool clicky = ev->kind == CUA_MOTION_CLICK || ev->kind == CUA_MOTION_FILL;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    lane.canvas.opacity = 1;
    if (fresh || reduce_motion) {
        lane.cursor.position = dst;
        if (fresh && !reduce_motion) {
            CABasicAnimation *in = [CABasicAnimation animationWithKeyPath:@"opacity"];
            in.fromValue = @0; in.toValue = @1; in.duration = 0.12;
            [lane.cursor addAnimation:in forKey:@"in"];
        }
    } else {
        CALayer *pres = lane.cursor.presentationLayer;
        CGPoint from = pres ? pres.position : lane.cursor.position;
        CASpringAnimation *glide = [CASpringAnimation animationWithKeyPath:@"position"];
        glide.fromValue = [NSValue valueWithPoint:NSPointFromCGPoint(from)];
        glide.toValue = [NSValue valueWithPoint:NSPointFromCGPoint(dst)];
        glide.mass = 1.0;
        glide.stiffness = 300.0;
        glide.damping = 30.0; // critically damped-ish: no overshoot past the target
        glide.duration = fmin(glide.settlingDuration, 0.45);
        lane.cursor.position = dst;
        [lane.cursor addAnimation:glide forKey:@"glide"];
    }
    lane.cursor.opacity = 1;

    if (clicky) {
        lane.ripple.position = dst;
        CABasicAnimation *sc = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
        sc.fromValue = @0.3; sc.toValue = @1.4;
        CABasicAnimation *fd = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fd.fromValue = @0.9; fd.toValue = @0;
        CAAnimationGroup *g = [CAAnimationGroup animation];
        g.animations = @[sc, fd];
        g.duration = 0.28;
        g.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        g.beginTime = CACurrentMediaTime() + (fresh || reduce_motion ? 0.0 : 0.12); // after the glide lands
        g.fillMode = kCAFillModeBackwards;
        [lane.ripple addAnimation:g forKey:@"ripple"];
    }

    if (ev->target_w > 0.001f && ev->target_h > 0.001f) {
        CGRect r = flip_rect(CGRectMake(ev->target_x * size.width, ev->target_y * size.height,
                                        ev->target_w * size.width, ev->target_h * size.height), size.height);
        CGPathRef rp = CGPathCreateWithRoundedRect(CGRectInset(r, -2, -2), 5, 5, NULL);
        lane.outline.path = rp;
        CGPathRelease(rp);
        CABasicAnimation *fd = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fd.fromValue = @0.8; fd.toValue = @0; fd.duration = 0.7;
        fd.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn];
        [lane.outline addAnimation:fd forKey:@"outline"];
    }
    [CATransaction commit];
}

static void overlay_on_main(CuaCursorOverlayEvent ev) {
    uint32_t idx = ev.agent_slot % CUA_LANES;
    if (ev.kind == CUA_MOTION_HIDE) {
        lane_close(idx);
        return;
    }
    if (!ensure_accessory_app()) return;

    CGRect frame = CGRectMake(ev.win_x, ev.win_y, ev.win_w, ev.win_h);
    if (ev.window_id != 0 && !cua_window_bounds(ev.window_id, &frame)) return;
    if (frame.size.width < 8 || frame.size.height < 8) return;

    CuaLane *lane = g_lanes[idx];
    bool fresh = lane == nil;
    if (fresh) {
        lane = lane_create(frame);
        g_lanes[idx] = lane;
    } else {
        [lane.panel setFrame:cg_to_cocoa(frame) display:NO];
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    lane.canvas.frame = lane.panel.contentView.layer.bounds;
    lane_set_style(lane, ev.rgba, ev.agent_label);
    [CATransaction commit];

    // Pin above the target every action (the target may have moved in z-order). Neither
    // call activates this process or the target.
    if (ev.window_id != 0) {
        [lane.panel orderWindow:NSWindowAbove relativeTo:(NSInteger)ev.window_id];
    } else {
        [lane.panel orderFrontRegardless];
    }
    lane.shown = YES;

    bool reduce = [[NSWorkspace sharedWorkspace] accessibilityDisplayShouldReduceMotion];
    lane_apply(lane, &ev, frame.size, fresh, reduce);
    lane.gen += 1;
    lane_schedule_hide(idx, lane.gen);
}

void cua_hal_cursor_overlay(const CuaCursorOverlayEvent *ev) {
    if (!ev || !atomic_load(&g_loop_running)) return; // no AppKit loop: nothing to draw
    CuaCursorOverlayEvent copy = *ev;
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool { overlay_on_main(copy); }
    });
}

static void run_on_main_sync(dispatch_block_t b) {
    if ([NSThread isMainThread]) b();
    else dispatch_sync(dispatch_get_main_queue(), b);
}

int32_t cua_hal_overlay_describe_lane(uint32_t slot, char *out, int32_t cap) {
    if (!out || cap <= 0) return 0;
    out[0] = 0;
    if (!atomic_load(&g_loop_running) && ![NSThread isMainThread]) return 0;
    __block NSString *json = nil;
    run_on_main_sync(^{
        CuaLane *lane = g_lanes[slot % CUA_LANES];
        bool app_active = NSApp ? NSApp.isActive : false;
        long policy = NSApp ? (long)NSApp.activationPolicy : -1;
        if (!lane) {
            json = [NSString stringWithFormat:@"{\"exists\":false,\"app_active\":%s,\"policy\":%ld}",
                    app_active ? "true" : "false", policy];
            return;
        }
        CuaLanePanel *p = lane.panel;
        bool nonact = (p.styleMask & NSWindowStyleMaskNonactivatingPanel) != 0;
        bool in_cycle = (p.collectionBehavior & NSWindowCollectionBehaviorIgnoresCycle) == 0;
        json = [NSString stringWithFormat:
            @"{\"exists\":true,\"visible\":%s,\"key\":%s,\"can_key\":%s,\"can_main\":%s,"
             "\"nonactivating\":%s,\"ignores_mouse\":%s,\"sharing_none\":%s,\"in_cycle\":%s,"
             "\"level\":%ld,\"app_active\":%s,\"policy\":%ld}",
            p.isVisible ? "true" : "false", p.isKeyWindow ? "true" : "false",
            p.canBecomeKeyWindow ? "true" : "false", p.canBecomeMainWindow ? "true" : "false",
            nonact ? "true" : "false", p.ignoresMouseEvents ? "true" : "false",
            p.sharingType == NSWindowSharingNone ? "true" : "false", in_cycle ? "true" : "false",
            (long)p.level, app_active ? "true" : "false", policy];
    });
    const char *u = json.UTF8String ?: "";
    strlcpy(out, u, (size_t)cap);
    return (int32_t)strlen(out);
}

// ── PNG render of the cursor over a synthetic window (visual checks) ────────

static void draw_fixture_window(CGContextRef c, CGSize sz, bool dark) {
    // Window body, title bar, and a few text-like rows plus a button, so the cursor is seen
    // against realistic content rather than a flat fill.
    CGColorRef bg = dark ? rgba_color(0x1E1E20FF, 1) : rgba_color(0xFFFFFFFF, 1);
    CGColorRef bar = dark ? rgba_color(0x2A2A2DFF, 1) : rgba_color(0xF2F2F4FF, 1);
    CGColorRef line = dark ? rgba_color(0x3A3A3EFF, 1) : rgba_color(0xDCDCE0FF, 1);
    CGColorRef text = dark ? rgba_color(0x8E8E93FF, 1) : rgba_color(0xA1A1A6FF, 1);
    CGColorRef btn = dark ? rgba_color(0x3A3A3CFF, 1) : rgba_color(0xF5F5F7FF, 1);
    CGContextSetFillColorWithColor(c, bg);
    CGContextFillRect(c, CGRectMake(0, 0, sz.width, sz.height));
    CGContextSetFillColorWithColor(c, bar);
    CGContextFillRect(c, CGRectMake(0, 0, sz.width, 38));
    CGContextSetFillColorWithColor(c, line);
    CGContextFillRect(c, CGRectMake(0, 38, sz.width, 1));
    uint32_t lights[3] = {0xFF5F57FF, 0xFEBC2EFF, 0x28C840FF};
    for (int i = 0; i < 3; i++) {
        CGContextSetFillColorWithColor(c, rgba_color(lights[i], 1));
        CGContextFillEllipseInRect(c, CGRectMake(14 + i * 20, 13, 12, 12));
    }
    CGContextSetFillColorWithColor(c, text);
    CGFloat widths[6] = {0.62, 0.48, 0.70, 0.55, 0.40, 0.66};
    for (int i = 0; i < 6; i++) {
        CGPathRef r = CGPathCreateWithRoundedRect(CGRectMake(32, 70 + i * 26, (sz.width - 64) * widths[i], 9), 4, 4, NULL);
        CGContextAddPath(c, r);
        CGContextFillPath(c);
        CGPathRelease(r);
    }
    CGPathRef b = CGPathCreateWithRoundedRect(CGRectMake(32, 250, 120, 30), 7, 7, NULL);
    CGContextSetFillColorWithColor(c, btn);
    CGContextAddPath(c, b);
    CGContextFillPath(c);
    CGContextSetStrokeColorWithColor(c, line);
    CGContextSetLineWidth(c, 1);
    CGContextAddPath(c, b);
    CGContextStrokePath(c);
    CGPathRelease(b);
    CGContextSetFillColorWithColor(c, text);
    CGPathRef lbl = CGPathCreateWithRoundedRect(CGRectMake(62, 261, 60, 8), 4, 4, NULL);
    CGContextAddPath(c, lbl);
    CGContextFillPath(c);
    CGPathRelease(lbl);
}

bool cua_hal_overlay_render_png(const char *path, bool dark, int32_t lanes, const uint32_t *rgba, const char *const *labels) {
    if (!path || !path[0] || !rgba || !labels) return false;
    @autoreleasepool {
        const CGFloat scale = 2.0;
        const CGSize sz = CGSizeMake(560, 340);
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef c = CGBitmapContextCreate(NULL, (size_t)(sz.width * scale), (size_t)(sz.height * scale), 8, 0, cs,
                                               (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(cs);
        if (!c) return false;
        CGContextScaleCTM(c, scale, scale);
        // The fixture draws top-left like a window; the cursor layers render in the same y-up
        // space as the live panel.
        CGContextSaveGState(c);
        CGContextTranslateCTM(c, 0, sz.height);
        CGContextScaleCTM(c, 1, -1);
        draw_fixture_window(c, sz, dark);
        CGContextRestoreGState(c);

        CGPoint pts[3] = {CGPointMake(92, 265), CGPointMake(380, 96), CGPointMake(300, 200)};
        int n = lanes < 1 ? 1 : (lanes > 3 ? 3 : lanes);
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        for (int i = 0; i < n; i++) {
            CuaLane *lane = [CuaLane new];
            lane_build_layers(lane, scale);
            lane.canvas.frame = CGRectMake(0, 0, sz.width, sz.height);
            lane_set_style(lane, rgba[i], n > 1 ? labels[i] : "");
            lane.cursor.position = flip_pt(pts[i], sz.height);
            lane.cursor.opacity = 1;
            if (i == 0) {
                // Frozen mid-click: ripple at full size and half faded, button outlined.
                lane.ripple.position = flip_pt(pts[i], sz.height);
                lane.ripple.opacity = 0.55f;
                lane.ripple.transform = CATransform3DMakeScale(1.0, 1.0, 1);
                CGPathRef rp = CGPathCreateWithRoundedRect(flip_rect(CGRectMake(30, 248, 124, 34), sz.height), 8, 8, NULL);
                lane.outline.path = rp;
                CGPathRelease(rp);
                lane.outline.opacity = 0.8f;
            }
            [lane.canvas renderInContext:c];
        }
        [CATransaction commit];

        CGImageRef img = CGBitmapContextCreateImage(c);
        CGContextRelease(c);
        if (!img) return false;
        NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
        CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL);
        bool ok = false;
        if (dst) {
            CGImageDestinationAddImage(dst, img, NULL);
            ok = CGImageDestinationFinalize(dst);
            CFRelease(dst);
        }
        CGImageRelease(img);
        return ok;
    }
}

// ── Focus control ────────────────────────────────────────────────────────────

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
int32_t cua_hal_frontmost_pid(void) {
    // Process Manager reads the live front process; NSWorkspace.frontmostApplication is only
    // refreshed by this process's main run loop, which the MCP worker thread can't rely on.
    ProcessSerialNumber psn;
    pid_t pid = 0;
    if (GetFrontProcess(&psn) == noErr && GetProcessPID(&psn, &pid) == noErr) return (int32_t)pid;
    return 0;
}
#pragma clang diagnostic pop

bool cua_hal_app_is_active(int32_t pid) {
    return pid > 0 && cua_hal_frontmost_pid() == pid;
}

bool cua_hal_activate_pid(int32_t pid) {
    if (pid <= 0) return false;
    @autoreleasepool {
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        if (!app || app.terminated) return false;
        [app activateWithOptions:0];
        for (int i = 0; i < 20; i++) {
            if (cua_hal_frontmost_pid() == pid) return true;
            usleep(20 * 1000);
        }
        return cua_hal_frontmost_pid() == pid;
    }
}

static NSURL *resolve_app_url(NSString *app) {
    if (app.length == 0) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([app hasPrefix:@"/"] || [app hasPrefix:@"~"]) {
        NSString *p = [app stringByExpandingTildeInPath];
        return [fm fileExistsAtPath:p] ? [NSURL fileURLWithPath:p] : nil;
    }
    NSWorkspace *ws = [NSWorkspace sharedWorkspace];
    NSURL *byId = [ws URLForApplicationWithBundleIdentifier:app];
    if (byId) return byId;
    NSString *name = [app hasSuffix:@".app"] ? app : [app stringByAppendingString:@".app"];
    NSArray<NSString *> *dirs = @[@"/Applications", @"/System/Applications", @"/System/Applications/Utilities",
                                  @"/Applications/Utilities", [@"~/Applications" stringByExpandingTildeInPath]];
    for (NSString *d in dirs) {
        NSString *p = [d stringByAppendingPathComponent:name];
        if ([fm fileExistsAtPath:p]) return [NSURL fileURLWithPath:p];
    }
    return nil;
}

static void set_err(CuaOpenResult *r, NSString *msg) {
    strlcpy(r->error, msg.UTF8String ?: "", sizeof(r->error));
}

CuaOpenResult cua_hal_open(const char *target, const char *app, bool activate) {
    CuaOpenResult res;
    memset(&res, 0, sizeof(res));
    @autoreleasepool {
        NSString *t = (target && target[0]) ? [NSString stringWithUTF8String:target] : @"";
        NSString *a = (app && app[0]) ? [NSString stringWithUTF8String:app] : @"";
        NSURL *app_url = resolve_app_url(a);
        if (a.length > 0 && !app_url) {
            set_err(&res, [NSString stringWithFormat:@"app not found: %@", a]);
            return res;
        }
        NSURL *url = nil;
        if (t.length > 0) {
            if ([t hasPrefix:@"/"] || [t hasPrefix:@"~"]) {
                url = [NSURL fileURLWithPath:[t stringByExpandingTildeInPath]];
            } else {
                url = [NSURL URLWithString:t];
                if (url && url.scheme.length == 0) url = [NSURL URLWithString:[@"https://" stringByAppendingString:t]];
            }
            if (!url) {
                set_err(&res, @"not a valid URL or path");
                return res;
            }
        }
        if (!url && !app_url) {
            set_err(&res, @"nothing to open: pass url or app");
            return res;
        }
        if (url && !app_url) {
            app_url = [[NSWorkspace sharedWorkspace] URLForApplicationToOpenURL:url];
            if (!app_url) {
                set_err(&res, @"no app opens this URL");
                return res;
            }
        }

        NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
        cfg.activates = activate;
        cfg.addsToRecentItems = NO;
        cfg.promptsUserIfNeeded = NO;
        cfg.createsNewApplicationInstance = NO;

        __block NSRunningApplication *ran = nil;
        __block NSError *err = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        void (^done)(NSRunningApplication *, NSError *) = ^(NSRunningApplication *r, NSError *e) {
            ran = r;
            err = e;
            dispatch_semaphore_signal(sem);
        };
        NSWorkspace *ws = [NSWorkspace sharedWorkspace];
        if (url) {
            [ws openURLs:@[url] withApplicationAtURL:app_url configuration:cfg completionHandler:done];
        } else {
            [ws openApplicationAtURL:app_url configuration:cfg completionHandler:done];
        }
        if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))) != 0) {
            set_err(&res, @"timed out waiting for the app to open");
            return res;
        }
        if (err) {
            set_err(&res, err.localizedDescription ?: @"open failed");
            return res;
        }
        res.ok = true;
        res.pid = ran ? ran.processIdentifier : 0;
        NSString *nm = ran.localizedName ?: [[app_url lastPathComponent] stringByDeletingPathExtension];
        strlcpy(res.app_name, nm.UTF8String ?: "", sizeof(res.app_name));
        return res;
    }
}

int32_t cua_hal_app_name(int32_t pid, char *out, int32_t cap) {
    if (!out || cap <= 0) return 0;
    out[0] = 0;
    if (pid <= 0) return 0;
    @autoreleasepool {
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        NSString *n = app.localizedName ?: @"";
        strlcpy(out, n.UTF8String ?: "", (size_t)cap);
        return (int32_t)strlen(out);
    }
}
