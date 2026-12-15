// Agent cursor overlay (120 Hz GPU Cubic Bezier motion arc + MinJerk + click squish)
// and background-first focus control for diri-cua.
//
// Cursor: one borderless non-activating NSPanel per lane (agent session slot), created on
// the first action, pinned just above the target window with orderWindow:relativeTo: (never
// activates or covers unrelated foreground windows), and closed ~1.2 s after the last action.
// All animation runs in the WindowServer Core Animation compositor (0% idle CPU).

#import <ApplicationServices/ApplicationServices.h>
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#import <stdatomic.h>

#include "cua_shims.h"
#include "cua_rim.h"
#include <math.h>
#include <string.h>

bool cua_window_bounds(uint32_t window_id, CGRect *out_rect); // macos_cua_shim.m

#define CUA_LANES 16
static const double kHideAfterDefault = 180.0; // stay steadily visible across multi-minute LLM thinking gaps
static const double kFadeOut          = 0.7; // the cursor and the edge light leave together

static double overlay_hide_after_sec(void) {
    const char *env = getenv("DIRI_CUA_CURSOR_IDLE_MS");
    if (env && env[0]) {
        double ms = strtod(env, NULL);
        if (ms >= 50.0 && ms <= 600000.0) return ms / 1000.0;
    }
    return kHideAfterDefault;
}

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
@property (strong) CAShapeLayer *trail;    // subtle fading Bezier arc trail
@property (strong) CALayer      *cursor;   // pointer/caret + label; anchor (0,1) = hotspot
@property (strong) CAShapeLayer *pointer;
@property (strong) CAShapeLayer *caret;    // I-beam text caret (morphed in when typing/filling)
@property (strong) CAShapeLayer *grab;     // Grabbing hand (morphed in when dragging/swiping)
@property (strong) CALayer      *pill;
@property (strong) CATextLayer  *pillText;
@property (strong) CAShapeLayer *ripple;
@property (strong) CAShapeLayer *outline;
@property (strong) CAShapeLayer *outlineCorners;
@property (strong) CALayer      *callout;
@property (strong) CATextLayer  *calloutText;
@property (strong) CALayer      *annotLayer; // persistent read-only spatial annotations (box, ring, arrow, callout)
@property (strong) CuaRim       *rim;      // the light on the window's edge (nil without Metal)
@property (assign) BOOL          leaving;  // fading out after the agent let go
@property (assign) uint64_t      gen;
@property (assign) BOOL          shown;
@property (assign) int           cursorMode; // 0 = arrow, 1 = caret, 2 = grab
@property (assign) uint32_t      targetWid;
@property (assign) CGRect        targetFrame;
@property (strong) NSTimer      *trackTimer;
@property (strong) id            wsObserver;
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

// Crisp macOS arrow (13 x 20 pt), hotspot at top-left of the cursor box (y-up space).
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

// Crisp macOS I-beam caret (10 x 19 pt), centered on hotspot (0, CURSOR_BOX_H) in y-up space.
static CGPathRef ibeam_path(void) {
    const CGFloat cy = CURSOR_BOX_H - 9.0; // slightly below hotspot so tip aligns with text baseline
    const CGFloat hh = 9.0;                // half-height (total 18 pt)
    const CGFloat sw = 4.2;                // serif half-width
    const CGFloat sh = 1.6;                // serif thickness
    const CGFloat bw = 1.05;               // stem half-width
    CGMutablePathRef p = CGPathCreateMutable();
    CGPathMoveToPoint(p, NULL, -sw, cy + hh);
    CGPathAddLineToPoint(p, NULL,  sw, cy + hh);
    CGPathAddLineToPoint(p, NULL,  sw, cy + hh - sh);
    CGPathAddLineToPoint(p, NULL,  bw, cy + hh - sh);
    CGPathAddLineToPoint(p, NULL,  bw, cy - hh + sh);
    CGPathAddLineToPoint(p, NULL,  sw, cy - hh + sh);
    CGPathAddLineToPoint(p, NULL,  sw, cy - hh);
    CGPathAddLineToPoint(p, NULL, -sw, cy - hh);
    CGPathAddLineToPoint(p, NULL, -sw, cy - hh + sh);
    CGPathAddLineToPoint(p, NULL, -bw, cy - hh + sh);
    CGPathAddLineToPoint(p, NULL, -bw, cy + hh - sh);
    CGPathAddLineToPoint(p, NULL, -sw, cy + hh - sh);
    CGPathCloseSubpath(p);
    return p;
}

// Compact grabbing-hand silhouette (16 x 16 pt) centered near hotspot in y-up space.
static CGPathRef grab_path(void) {
    const CGFloat ox = -6.0;
    const CGFloat oy = CURSOR_BOX_H - 16.0;
    CGMutablePathRef p = CGPathCreateMutable();
    CGPathAddRoundedRect(p, NULL, CGRectMake(ox + 2.5, oy + 1.0, 11.5, 9.5), 4.0, 4.0);
    CGPathAddRoundedRect(p, NULL, CGRectMake(ox + 2.8, oy + 8.5, 2.5, 5.5), 1.2, 1.2);
    CGPathAddRoundedRect(p, NULL, CGRectMake(ox + 5.7, oy + 9.2, 2.5, 6.2), 1.2, 1.2);
    CGPathAddRoundedRect(p, NULL, CGRectMake(ox + 8.6, oy + 8.8, 2.5, 5.8), 1.2, 1.2);
    CGPathAddRoundedRect(p, NULL, CGRectMake(ox + 11.4, oy + 7.6, 2.3, 4.8), 1.1, 1.1);
    return p;
}

static CGPoint flip_pt(CGPoint p, CGFloat h) { return CGPointMake(p.x, h - p.y); }
static CGRect  flip_rect(CGRect r, CGFloat h) { return CGRectMake(r.origin.x, h - r.origin.y - r.size.height, r.size.width, r.size.height); }

// ── Cubic Bezier Signature Arc + MinJerk Easing Physics ──────────────────────

typedef struct {
    CGPoint p0, p1, p2, p3;
    double  dist;
    double  duration;
} CuaArcSpec;

static CGPoint cubic_eval(CGPoint p0, CGPoint p1, CGPoint p2, CGPoint p3, double u) {
    double inv = 1.0 - u;
    double b0 = inv * inv * inv;
    double b1 = 3.0 * inv * inv * u;
    double b2 = 3.0 * inv * u * u;
    double b3 = u * u * u;
    return CGPointMake(
        b0 * p0.x + b1 * p1.x + b2 * p2.x + b3 * p3.x,
        b0 * p0.y + b1 * p1.y + b2 * p2.y + b3 * p3.y
    );
}

static CuaArcSpec compute_signature_arc(CGPoint from, CGPoint to) {
    double dx = to.x - from.x;
    double dy = to.y - from.y;
    double d = hypot(dx, dy);

    CuaArcSpec spec;
    spec.p0 = from;
    spec.p3 = to;
    spec.dist = d;

    if (d < 4.0) {
        spec.p1 = from;
        spec.p2 = to;
        spec.duration = 0.08;
        return spec;
    }

    double ux = dx / d, uy = dy / d;
    double nx = -uy, ny = ux;
    // Natural upward bow on horizontal moves (AppKit canvas is y-up, so prefer ny > 0).
    double side = (ny < -0.15) ? -1.0 : ((ny > 0.15) ? 1.0 : (dx >= 0.0 ? 1.0 : -1.0));
    double bow = fmin(d * 0.16, 92.0) * side;

    spec.p1 = CGPointMake(from.x + ux * (d * 0.26) + nx * bow,        from.y + uy * (d * 0.26) + ny * bow);
    spec.p2 = CGPointMake(to.x   - ux * (d * 0.22) + nx * (bow * 0.72), to.y - uy * (d * 0.22) + ny * (bow * 0.72));

    // Fitts's Law distance-adaptive duration: snappy 140..340 ms (never sluggish!).
    spec.duration = fmax(0.14, fmin(0.34, 0.12 + 0.055 * log2(d / 24.0 + 1.0)));
    return spec;
}

static CGPathRef arc_spec_cgpath(CuaArcSpec s) {
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathMoveToPoint(path, NULL, s.p0.x, s.p0.y);
    CGPathAddCurveToPoint(path, NULL, s.p1.x, s.p1.y, s.p2.x, s.p2.y, s.p3.x, s.p3.y);
    return path;
}

// Builds arc-length re-parameterized MinJerk position + velocity-coupled tilt keyframes.
static void build_arc_animations(
    CuaArcSpec spec,
    CAKeyframeAnimation **out_pos,
    CAKeyframeAnimation **out_rot
) {
    enum { LUT_N = 64 };
    double cum_len[LUT_N + 1];
    CGPoint lut_pts[LUT_N + 1];
    cum_len[0] = 0.0;
    lut_pts[0] = spec.p0;
    for (int i = 1; i <= LUT_N; i++) {
        double u = (double)i / (double)LUT_N;
        lut_pts[i] = cubic_eval(spec.p0, spec.p1, spec.p2, spec.p3, u);
        cum_len[i] = cum_len[i - 1] + hypot(lut_pts[i].x - lut_pts[i - 1].x, lut_pts[i].y - lut_pts[i - 1].y);
    }
    double total_len = fmax(cum_len[LUT_N], 1e-4);

    // Subtle tangent follow-through vector at arrival (1.4% of distance, max 4 pt).
    double end_dx = spec.p3.x - spec.p2.x;
    double end_dy = spec.p3.y - spec.p2.y;
    double end_d = fmax(hypot(end_dx, end_dy), 1e-4);
    double ft_mag = fmin(spec.dist * 0.014, 4.0);
    double ft_x = (end_dx / end_d) * ft_mag;
    double ft_y = (end_dy / end_d) * ft_mag;

    const int FRAMES = 32;
    NSMutableArray *pos_vals = [NSMutableArray arrayWithCapacity:FRAMES + 1];
    NSMutableArray *rot_vals = [NSMutableArray arrayWithCapacity:FRAMES + 1];
    NSMutableArray *key_times = [NSMutableArray arrayWithCapacity:FRAMES + 1];

    CGPoint prev = spec.p0;
    double dt = spec.duration / (double)FRAMES;
    for (int k = 0; k <= FRAMES; k++) {
        double t = (double)k / (double)FRAMES;
        // MinJerk quintic ease: 10t^3 - 15t^4 + 6t^5 (zero vel & accel at endpoints).
        double s = t * t * t * (10.0 + t * (-15.0 + 6.0 * t));
        double target_len = s * total_len;

        // LUT binary/linear lookup for uniform arc-length progression.
        int hi = 1;
        while (hi < LUT_N && cum_len[hi] < target_len) hi++;
        double seg = fmax(cum_len[hi] - cum_len[hi - 1], 1e-6);
        double frac = fmax(0.0, fmin(1.0, (target_len - cum_len[hi - 1]) / seg));
        CGPoint p = CGPointMake(
            lut_pts[hi - 1].x + (lut_pts[hi].x - lut_pts[hi - 1].x) * frac,
            lut_pts[hi - 1].y + (lut_pts[hi].y - lut_pts[hi - 1].y) * frac
        );

        // Micro follow-through bump between t=0.78 and t=1.0, settling cleanly to exact target at t=1.0.
        if (spec.dist > 36.0 && t > 0.78 && t < 1.0) {
            double u = (t - 0.78) / 0.22;
            double env = sin(u * M_PI) * (1.0 - u);
            p.x += ft_x * env;
            p.y += ft_y * env;
        }
        if (k == FRAMES) p = spec.p3;

        double vx = (k == 0) ? 0.0 : (p.x - prev.x) / fmax(dt, 1e-4);
        double tilt = fmax(-0.095, fmin(0.095, -vx / 14000.0)); // gentle ~5.4 deg max banking
        if (k == 0 || k >= FRAMES - 2) tilt = 0.0;
        prev = p;

        [pos_vals addObject:[NSValue valueWithPoint:NSPointFromCGPoint(p)]];
        [rot_vals addObject:@(tilt)];
        [key_times addObject:@(t)];
    }

    CAKeyframeAnimation *pos_anim = [CAKeyframeAnimation animationWithKeyPath:@"position"];
    pos_anim.values = pos_vals;
    pos_anim.keyTimes = key_times;
    pos_anim.duration = spec.duration;
    pos_anim.calculationMode = kCAAnimationLinear;

    CAKeyframeAnimation *rot_anim = [CAKeyframeAnimation animationWithKeyPath:@"transform.rotation.z"];
    rot_anim.values = rot_vals;
    rot_anim.keyTimes = key_times;
    rot_anim.duration = spec.duration;
    rot_anim.calculationMode = kCAAnimationLinear;

    *out_pos = pos_anim;
    *out_rot = rot_anim;
}

// ── Layer Tree Builder (Shared by Live Panel and Visual PNG Checks) ──────────

static void lane_build_layers(CuaLane *lane, CGFloat scale) {
    CALayer *canvas = [CALayer layer];
    canvas.anchorPoint = CGPointZero;

    // Element outline: crisp highlight of the targeted control + concentric L-corner brackets.
    CAShapeLayer *outline = [CAShapeLayer layer];
    outline.fillColor = NULL;
    outline.lineWidth = 1.5;
    outline.opacity = 0;
    [canvas addSublayer:outline];

    CAShapeLayer *outlineCorners = [CAShapeLayer layer];
    outlineCorners.fillColor = NULL;
    outlineCorners.lineWidth = 2.25;
    outlineCorners.lineCap = kCALineCapRound;
    outlineCorners.lineJoin = kCALineJoinRound;
    outlineCorners.opacity = 0;
    [canvas addSublayer:outlineCorners];

    // Subtle action callout anchored just above the targeted control (only shown when motivated).
    CALayer *callout = [CALayer layer];
    callout.cornerRadius = 5.0;
    callout.backgroundColor = rgba_color(0x18181BFF, 0.94);
    callout.borderWidth = 0.75;
    callout.borderColor = rgba_color(0xFFFFFFFF, 0.14);
    callout.shadowColor = CGColorGetConstantColor(kCGColorBlack);
    callout.shadowOpacity = 0.22f;
    callout.shadowRadius = 6.0;
    callout.shadowOffset = CGSizeMake(0, -2);
    callout.opacity = 0;
    callout.hidden = YES;
    [canvas addSublayer:callout];

    CATextLayer *calloutText = [CATextLayer layer];
    calloutText.font = (__bridge CFTypeRef)[NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium];
    calloutText.fontSize = 11.0;
    calloutText.contentsScale = scale;
    calloutText.foregroundColor = CGColorGetConstantColor(kCGColorWhite);
    calloutText.truncationMode = kCATruncationEnd;
    [callout addSublayer:calloutText];

    // Subtle Bezier arc trail (motivating spatial continuity without neon glow slop).
    CAShapeLayer *trail = [CAShapeLayer layer];
    trail.fillColor = NULL;
    trail.lineWidth = 1.5;
    trail.lineCap = kCALineCapRound;
    trail.opacity = 0;
    [canvas addSublayer:trail];

    // Click ripple, centred on the hotspot.
    CAShapeLayer *ripple = [CAShapeLayer layer];
    ripple.bounds = CGRectMake(0, 0, 32, 32);
    CGPathRef ring = CGPathCreateWithEllipseInRect(CGRectInset(ripple.bounds, 1.5, 1.5), NULL);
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
    ptr.bounds = CGRectMake(0, 0, 20, CURSOR_BOX_H);
    ptr.anchorPoint = CGPointMake(0, 1);
    ptr.position = CGPointMake(0, CURSOR_BOX_H);
    CGPathRef ap = arrow_path();
    ptr.path = ap;
    CGPathRelease(ap);
    ptr.strokeColor = CGColorGetConstantColor(kCGColorWhite);
    ptr.lineWidth = 1.4;
    ptr.lineJoin = kCALineJoinRound;
    ptr.shadowColor = CGColorGetConstantColor(kCGColorBlack);
    ptr.shadowOpacity = 0.32f;
    ptr.shadowRadius = 2.0;
    ptr.shadowOffset = CGSizeMake(0, -1); // y-up: just below
    [cursor addSublayer:ptr];

    CAShapeLayer *caret = [CAShapeLayer layer];
    caret.bounds = CGRectMake(0, 0, 20, CURSOR_BOX_H);
    caret.anchorPoint = CGPointMake(0, 1);
    caret.position = CGPointMake(0, CURSOR_BOX_H);
    CGPathRef ip = ibeam_path();
    caret.path = ip;
    CGPathRelease(ip);
    caret.strokeColor = CGColorGetConstantColor(kCGColorWhite);
    caret.lineWidth = 1.3;
    caret.lineJoin = kCALineJoinRound;
    caret.shadowColor = CGColorGetConstantColor(kCGColorBlack);
    caret.shadowOpacity = 0.28f;
    caret.shadowRadius = 1.8;
    caret.shadowOffset = CGSizeMake(0, -1);
    caret.opacity = 0;
    caret.transform = CATransform3DMakeScale(0.65, 0.65, 1.0);
    [cursor addSublayer:caret];

    CAShapeLayer *grab = [CAShapeLayer layer];
    grab.bounds = CGRectMake(0, 0, 20, CURSOR_BOX_H);
    grab.anchorPoint = CGPointMake(0, 1);
    grab.position = CGPointMake(0, CURSOR_BOX_H);
    CGPathRef gp = grab_path();
    grab.path = gp;
    CGPathRelease(gp);
    grab.strokeColor = CGColorGetConstantColor(kCGColorWhite);
    grab.lineWidth = 1.2;
    grab.lineJoin = kCALineJoinRound;
    grab.shadowColor = CGColorGetConstantColor(kCGColorBlack);
    grab.shadowOpacity = 0.28f;
    grab.shadowRadius = 1.8;
    grab.shadowOffset = CGSizeMake(0, -1);
    grab.opacity = 0;
    grab.transform = CATransform3DMakeScale(0.65, 0.65, 1.0);
    [cursor addSublayer:grab];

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

    CALayer *annotLayer = [CALayer layer];
    annotLayer.anchorPoint = CGPointZero;
    [canvas addSublayer:annotLayer];

    [canvas addSublayer:cursor];

    lane.canvas = canvas;
    lane.annotLayer = annotLayer;
    lane.trail = trail;
    lane.cursor = cursor;
    lane.pointer = ptr;
    lane.caret = caret;
    lane.grab = grab;
    lane.pill = pill;
    lane.pillText = txt;
    lane.ripple = ripple;
    lane.outline = outline;
    lane.outlineCorners = outlineCorners;
    lane.callout = callout;
    lane.calloutText = calloutText;
}

static void lane_set_style(CuaLane *lane, uint32_t rgba, const char *label) {
    lane.pointer.fillColor = rgba_color(rgba, 1.0);
    lane.caret.fillColor = rgba_color(rgba, 1.0);
    lane.grab.fillColor = rgba_color(rgba, 1.0);
    lane.trail.strokeColor = rgba_color(rgba, 0.36);
    lane.ripple.strokeColor = rgba_color(rgba, 1.0);
    lane.outline.strokeColor = rgba_color(rgba, 0.86);
    lane.outline.fillColor = rgba_color(rgba, 0.065);
    lane.outlineCorners.strokeColor = rgba_color(rgba, 1.0);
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
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    g_app_ready = true;
    return true;
}

static CuaLane *lane_create(CGRect cg_frame, uint32_t slot) {
    CuaLanePanel *p = [[CuaLanePanel alloc] initWithContentRect:cg_to_cocoa(cg_frame)
                                                      styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                        backing:NSBackingStoreBuffered
                                                          defer:YES];
    p.opaque = NO;
    p.backgroundColor = [NSColor clearColor];
    p.hasShadow = NO;
    p.ignoresMouseEvents = YES;
    p.level = NSNormalWindowLevel;          // same level as target, ordered right above it
    p.hidesOnDeactivate = NO;
    p.releasedWhenClosed = NO;
    p.becomesKeyOnlyIfNeeded = YES;
    p.floatingPanel = NO;
    p.sharingType = NSWindowSharingNone;    // out of screenshots and recordings
    p.excludedFromWindowsMenu = YES;
    p.animationBehavior = NSWindowAnimationBehaviorNone;
    p.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                           NSWindowCollectionBehaviorTransient |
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
    lane.rim = [CuaRim rimInView:v below:lane.canvas slot:slot];
    atomic_fetch_add(&g_window_count, 1);
    return lane;
}

static void lane_stop_tracking(CuaLane *lane) {
    if (!lane) return;
    if (lane.trackTimer) {
        [lane.trackTimer invalidate];
        lane.trackTimer = nil;
    }
    if (lane.wsObserver) {
        [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver:lane.wsObserver];
        lane.wsObserver = nil;
    }
}

static bool target_window_state(uint32_t wid, CGRect *out_frame, bool *out_onscreen) {
    if (wid == 0) return false;
    NSDictionary *info = nil;
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, (CGWindowID)wid);
    if (list) {
        if (CFArrayGetCount(list) > 0) {
            info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, 0);
        }
        CFRelease(list);
    }
    if (!info) {
        CFArrayRef all = CGWindowListCopyWindowInfo(
            kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements,
            kCGNullWindowID
        );
        if (all) {
            CFIndex n = CFArrayGetCount(all);
            for (CFIndex i = 0; i < n; i++) {
                NSDictionary *cand = (__bridge NSDictionary *)CFArrayGetValueAtIndex(all, i);
                if ([cand[(id)kCGWindowNumber] unsignedIntValue] == wid) {
                    info = cand;
                    break;
                }
            }
            CFRelease(all);
        }
    }
    if (!info) return false;
    CGRect b = CGRectZero;
    NSDictionary *bd = info[(id)kCGWindowBounds];
    if (bd && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bd, &b) &&
        b.size.width >= 8.0 && b.size.height >= 8.0) {
        if (out_frame) *out_frame = b;
        if (out_onscreen) *out_onscreen = [info[(id)kCGWindowIsOnscreen] boolValue];
        return true;
    }
    return false;
}

// True only when `my_wid` is the immediate layer-0 window directly above `target_wid`
// (neither buried behind `target_wid` nor stranded above another app that came between them).
static bool window_is_directly_above(uint32_t my_wid, uint32_t target_wid) {
    if (my_wid == 0 || target_wid == 0) return false;
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenAboveWindow, (CGWindowID)target_wid);
    if (!list) return false;
    uint32_t immediate_above = 0;
    CFIndex n = CFArrayGetCount(list);
    for (CFIndex i = n - 1; i >= 0; i--) {
        NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, i);
        if ([info[(id)kCGWindowLayer] intValue] == 0) {
            immediate_above = [info[(id)kCGWindowNumber] unsignedIntValue];
            break;
        }
    }
    CFRelease(list);
    return immediate_above == my_wid;
}

static void lane_close(uint32_t idx);

static void lane_sync_target(uint32_t idx) {
    CuaLane *lane = g_lanes[idx];
    if (!lane || lane.leaving || lane.targetWid == 0) return;

    CGRect frame = CGRectZero;
    bool onscreen = false;
    if (!target_window_state(lane.targetWid, &frame, &onscreen)) {
        lane_close(idx);
        return;
    }
    if (!onscreen) {
        if (lane.shown) {
            [lane.panel orderOut:nil];
            lane.shown = NO;
        }
        return;
    }

    CGRect tf = lane.targetFrame;
    bool moved = fabs(frame.origin.x - tf.origin.x) > 0.5 ||
                 fabs(frame.origin.y - tf.origin.y) > 0.5 ||
                 fabs(frame.size.width - tf.size.width) > 0.5 ||
                 fabs(frame.size.height - tf.size.height) > 0.5;
    if (moved) {
        lane.targetFrame = frame;
        [lane.panel setFrame:cg_to_cocoa(frame) display:NO];
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        lane.canvas.frame = lane.panel.contentView.layer.bounds;
        lane.annotLayer.frame = lane.canvas.bounds;
        [CATransaction commit];
        [lane.rim layoutForSize:frame.size];
    }

    uint32_t my_wid = (uint32_t)lane.panel.windowNumber;
    if (!lane.shown || moved || !window_is_directly_above(my_wid, lane.targetWid)) {
        [lane.panel orderWindow:NSWindowAbove relativeTo:(NSInteger)lane.targetWid];
        lane.shown = YES;
    }
}

static void lane_start_tracking(CuaLane *lane, uint32_t idx) {
    if (!lane || lane.targetWid == 0) {
        lane_stop_tracking(lane);
        return;
    }
    if (!lane.trackTimer) {
        lane.trackTimer = [NSTimer scheduledTimerWithTimeInterval:0.10 repeats:YES block:^(NSTimer *t) {
            (void)t;
            lane_sync_target(idx);
        }];
        lane.trackTimer.tolerance = 0.03;
    }
    if (!lane.wsObserver) {
        NSNotificationCenter *wc = [[NSWorkspace sharedWorkspace] notificationCenter];
        lane.wsObserver = [wc addObserverForName:NSWorkspaceDidActivateApplicationNotification
                                          object:nil
                                           queue:[NSOperationQueue mainQueue]
                                      usingBlock:^(NSNotification *n) {
            (void)n;
            lane_sync_target(idx);
        }];
    }
}

static void lane_close(uint32_t idx) {
    CuaLane *lane = g_lanes[idx];
    if (!lane) return;
    lane_stop_tracking(lane);
    [lane.rim stop];
    lane.rim = nil;
    [lane.panel orderOut:nil];
    [lane.panel close];
    g_lanes[idx] = nil;
    atomic_fetch_sub(&g_window_count, 1);
}

// The agent let go (or went quiet for long): cursor and edge light fade together, then the panel
// closes. An action meanwhile bumps `gen` and keeps the lane.
static void lane_fade_close(uint32_t idx) {
    CuaLane *lane = g_lanes[idx];
    if (!lane || lane.leaving) return;
    lane.leaving = YES;
    uint64_t gen = lane.gen;
    bool reduce = [[NSWorkspace sharedWorkspace] accessibilityDisplayShouldReduceMotion];
    double dur = reduce ? 0.2 : kFadeOut;
    [CATransaction begin];
    [CATransaction setAnimationDuration:dur];
    lane.canvas.opacity = 0;
    [CATransaction commit];
    [lane.rim fadeOut:dur then:nil];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((dur + 0.05) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        CuaLane *l2 = g_lanes[idx];
        if (l2 && l2.gen == gen && l2.leaving) lane_close(idx);
    });
}

static void lane_schedule_hide(uint32_t idx, uint64_t gen) {
    double wait_s = overlay_hide_after_sec();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait_s * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        CuaLane *lane = g_lanes[idx];
        if (!lane || lane.gen != gen) return;
        lane_fade_close(idx);
    });
}

// Smoothly morphs between Arrow (0), I-beam Caret (1), and Grabbing Hand (2).
static void lane_set_shape_vis(CAShapeLayer *layer, bool show, double t0, double dur, CAMediaTimingFunction *ease) {
    CGFloat want_op = show ? 1.0f : 0.0f;
    CGFloat from_sc = show ? 0.60f : 1.0f;
    CGFloat to_sc   = show ? 1.0f  : 0.60f;
    if ((show && layer.opacity > 0.9f) || (!show && layer.opacity < 0.05f)) return;
    CABasicAnimation *ao = [CABasicAnimation animationWithKeyPath:@"opacity"];
    ao.fromValue = @(layer.opacity); ao.toValue = @(want_op);
    ao.duration = dur; ao.beginTime = t0; ao.timingFunction = ease; ao.fillMode = kCAFillModeBackwards;
    CABasicAnimation *as = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    as.fromValue = @(from_sc); as.toValue = @(to_sc);
    as.duration = dur; as.beginTime = t0; as.timingFunction = ease; as.fillMode = kCAFillModeBackwards;
    layer.opacity = want_op;
    layer.transform = show ? CATransform3DIdentity : CATransform3DMakeScale(0.60, 0.60, 1.0);
    [layer addAnimation:ao forKey:@"morphOp"];
    [layer addAnimation:as forKey:@"morphSc"];
}

static void lane_apply_morph(CuaLane *lane, int want_mode, double delay, bool reduce_motion) {
    CAMediaTimingFunction *ease = [CAMediaTimingFunction functionWithControlPoints:0.22f :1.0f :0.36f :1.0f];
    double dur = reduce_motion ? 0.01 : 0.16;
    double t0 = CACurrentMediaTime() + delay;

    if (want_mode != lane.cursorMode) {
        lane.cursorMode = want_mode;
        lane_set_shape_vis(lane.pointer, want_mode == 0, t0, dur, ease);
        lane_set_shape_vis(lane.caret,   want_mode == 1, t0, dur, ease);
        lane_set_shape_vis(lane.grab,    want_mode == 2, t0, dur, ease);
    }
    if (want_mode == 1 && !reduce_motion) {
        [lane.caret removeAnimationForKey:@"blink"];
        CABasicAnimation *bl = [CABasicAnimation animationWithKeyPath:@"opacity"];
        bl.fromValue = @1.0;
        bl.toValue = @0.30;
        bl.duration = 0.52;
        bl.autoreverses = YES;
        bl.repeatCount = HUGE_VALF;
        bl.beginTime = t0 + dur + 0.08;
        bl.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [lane.caret addAnimation:bl forKey:@"blink"];
    } else {
        [lane.caret removeAnimationForKey:@"blink"];
    }
}

static CGPathRef create_corner_brackets_path(CGRect box, CGFloat r, CGFloat arm);

static void lane_apply(CuaLane *lane, const CuaCursorOverlayEvent *ev, CGSize size, bool fresh, bool reduce_motion) {
    CGPoint dst = flip_pt(CGPointMake(ev->norm_x * size.width, ev->norm_y * size.height), size.height);
    int want_mode = (ev->kind == CUA_MOTION_FILL) ? 1 : ((ev->kind == CUA_MOTION_DRAG || ev->kind == CUA_MOTION_SWIPE) ? 2 : 0);
    bool is_typing = (want_mode == 1);
    bool clicky = (ev->kind == CUA_MOTION_CLICK || ev->kind == CUA_MOTION_FILL);
    double impact_delay = 0.0;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    lane.canvas.opacity = 1;
    if (fresh || reduce_motion) {
        lane.cursor.position = dst;
        lane.trail.opacity = 0;
        if (fresh && !reduce_motion) {
            CABasicAnimation *in = [CABasicAnimation animationWithKeyPath:@"opacity"];
            in.fromValue = @0; in.toValue = @1; in.duration = 0.12;
            [lane.cursor addAnimation:in forKey:@"in"];
        }
    } else {
        CALayer *pres = lane.cursor.presentationLayer;
        CGPoint from = pres ? pres.position : lane.cursor.position;
        CuaArcSpec spec = compute_signature_arc(from, dst);
        impact_delay = spec.duration * 0.90;

        CAKeyframeAnimation *pos_anim = nil;
        CAKeyframeAnimation *rot_anim = nil;
        build_arc_animations(spec, &pos_anim, &rot_anim);
        lane.cursor.position = dst;
        [lane.cursor addAnimation:pos_anim forKey:@"glide"];
        [lane.pointer addAnimation:rot_anim forKey:@"tilt"];

        // Subtle arc trail that sweeps along behind the pointer and dissolves on arrival.
        if (spec.dist > 28.0) {
            CGPathRef tp = arc_spec_cgpath(spec);
            lane.trail.path = tp;
            CGPathRelease(tp);
            CABasicAnimation *se = [CABasicAnimation animationWithKeyPath:@"strokeEnd"];
            se.fromValue = @0; se.toValue = @1; se.duration = spec.duration * 0.85;
            se.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            CABasicAnimation *ss = [CABasicAnimation animationWithKeyPath:@"strokeStart"];
            ss.fromValue = @0; ss.toValue = @1; ss.beginTime = spec.duration * 0.35; ss.duration = spec.duration * 0.85;
            ss.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
            CABasicAnimation *op = [CABasicAnimation animationWithKeyPath:@"opacity"];
            op.fromValue = @0.85; op.toValue = @0; op.duration = spec.duration * 1.25;
            CAAnimationGroup *tg = [CAAnimationGroup animation];
            tg.animations = @[se, ss, op];
            tg.duration = spec.duration * 1.25;
            [lane.trail addAnimation:tg forKey:@"trail"];
        }
    }
    lane.cursor.opacity = 1;
    // Morph immediately back to arrow on lift-off for moves/clicks, I-beam on arrival for fill, Grabbing Hand for drag!
    lane_apply_morph(lane, want_mode, is_typing ? impact_delay : 0.0, reduce_motion);

    if (clicky) {
        double t_hit = CACurrentMediaTime() + impact_delay;
        // Pointer click squish: 10% scale compression on press, springy release.
        if (!reduce_motion) {
            CAKeyframeAnimation *sq = [CAKeyframeAnimation animationWithKeyPath:@"transform.scale"];
            sq.values = @[@1.0, @0.88, @1.02, @1.0];
            sq.keyTimes = @[@0.0, @0.32, @0.72, @1.0];
            sq.duration = 0.21;
            sq.beginTime = t_hit;
            sq.fillMode = kCAFillModeBackwards;
            [lane.pointer addAnimation:sq forKey:@"squish"];
        }
        // Single-ring impact ripple synchronized to cursor landing.
        lane.ripple.position = dst;
        CABasicAnimation *sc = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
        sc.fromValue = @0.30; sc.toValue = @1.38;
        CABasicAnimation *fd = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fd.fromValue = @0.85; fd.toValue = @0;
        CABasicAnimation *lw = [CABasicAnimation animationWithKeyPath:@"lineWidth"];
        lw.fromValue = @2.2; lw.toValue = @0.8;
        CAAnimationGroup *g = [CAAnimationGroup animation];
        g.animations = @[sc, fd, lw];
        g.duration = 0.32;
        g.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        g.beginTime = t_hit;
        g.fillMode = kCAFillModeBackwards;
        [lane.ripple addAnimation:g forKey:@"ripple"];
    }

    [lane.outline removeAnimationForKey:@"outline"];
    [lane.outlineCorners removeAnimationForKey:@"outlineCorners"];
    [lane.callout removeAnimationForKey:@"calloutFade"];
    if (ev->target_w > 0.001f && ev->target_h > 0.001f) {
        CGRect r = flip_rect(CGRectMake(ev->target_x * size.width, ev->target_y * size.height,
                                        ev->target_w * size.width, ev->target_h * size.height), size.height);
        CGRect box = CGRectInset(r, -3.0, -3.0);
        CGFloat rad = fmax(5.5, fmin(9.0, fmin(box.size.width, box.size.height) * 0.24));
        CGPathRef rp = CGPathCreateWithRoundedRect(box, rad, rad, NULL);
        lane.outline.path = rp;
        CGPathRelease(rp);
        CGPathRef cp = create_corner_brackets_path(box, rad, 6.5);
        lane.outlineCorners.path = cp;
        CGPathRelease(cp);

        // Snappy 420 ms fade (and instant snap on next step) so highlights keep up at 120 Hz.
        CABasicAnimation *fd = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fd.fromValue = @0.92; fd.toValue = @0; fd.duration = 0.42;
        fd.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        [lane.outline addAnimation:fd forKey:@"outline"];
        [lane.outlineCorners addAnimation:fd forKey:@"outlineCorners"];

        if (ev->action_callout[0]) {
            NSString *cs = [NSString stringWithUTF8String:ev->action_callout];
            if (cs.length > 0) {
                NSDictionary *attrs = @{NSFontAttributeName: [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium]};
                CGFloat cw = fmin(168.0, ceil([cs sizeWithAttributes:attrs].width) + 14.0);
                CGFloat ch = 20.0;
                CGFloat cx = fmax(6.0, fmin(size.width - cw - 6.0, box.origin.x));
                CGFloat cy = CGRectGetMaxY(box) + 6.0; // above target in y-up space
                if (cy + ch + 4.0 > size.height) cy = fmax(6.0, box.origin.y - ch - 6.0);
                lane.callout.frame = CGRectMake(cx, cy, cw, ch);
                lane.calloutText.frame = CGRectMake(7.0, 2.5, cw - 14.0, 15.0);
                lane.calloutText.string = cs;
                lane.callout.hidden = NO;
                CABasicAnimation *cfd = [CABasicAnimation animationWithKeyPath:@"opacity"];
                cfd.fromValue = @0.95; cfd.toValue = @0; cfd.duration = 0.45;
                cfd.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
                [lane.callout addAnimation:cfd forKey:@"calloutFade"];
            }
        } else {
            lane.callout.hidden = YES;
        }
    } else {
        lane.outline.opacity = 0;
        lane.outlineCorners.opacity = 0;
        lane.callout.hidden = YES;
    }
    [CATransaction commit];
}

static void overlay_on_main(CuaCursorOverlayEvent ev) {
    uint32_t idx = ev.agent_slot % CUA_LANES;
    if (ev.kind == CUA_MOTION_HIDE) {
        lane_fade_close(idx);
        return;
    }
    if (!ensure_accessory_app()) return;

    CGRect frame = CGRectMake(ev.win_x, ev.win_y, ev.win_w, ev.win_h);
    bool target_onscreen = true;
    if (ev.window_id != 0 && !target_window_state(ev.window_id, &frame, &target_onscreen)) return;
    if (frame.size.width < 8 || frame.size.height < 8) return;

    CuaLane *lane = g_lanes[idx];
    bool fresh = lane == nil;
    if (fresh) {
        lane = lane_create(frame, idx);
        g_lanes[idx] = lane;
    } else {
        [lane.panel setFrame:cg_to_cocoa(frame) display:NO];
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    lane.canvas.frame = lane.panel.contentView.layer.bounds;
    lane.annotLayer.frame = lane.canvas.bounds;
    lane_set_style(lane, ev.rgba, ev.agent_label);
    [CATransaction commit];
    lane.leaving = NO;
    NSAppearanceName look = [NSApp.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
    [lane.rim setColor:ev.rgba dark:[look isEqualToString:NSAppearanceNameDarkAqua]];
    [lane.rim layoutForSize:frame.size];

    lane.targetWid = ev.window_id;
    lane.targetFrame = frame;
    if (ev.window_id != 0) {
        if (target_onscreen) {
            [lane.panel orderWindow:NSWindowAbove relativeTo:(NSInteger)ev.window_id];
            lane.shown = YES;
        } else {
            // Target lives on another macOS Desktop (Space) or is minimized: never flash a
            // ghost border on the user's active Desktop; tracking will show it if they switch.
            [lane.panel orderOut:nil];
            lane.shown = NO;
        }
        lane_start_tracking(lane, idx);
    } else {
        lane_stop_tracking(lane);
        [lane.panel orderFrontRegardless];
        lane.shown = YES;
    }

    bool reduce = [[NSWorkspace sharedWorkspace] accessibilityDisplayShouldReduceMotion];
    // Any real cursor action immediately retires lingering read-only annotations so nothing stale stays behind.
    if (lane.annotLayer.sublayers.count > 0) {
        NSArray<CALayer *> *stale = [lane.annotLayer.sublayers copy];
        [CATransaction begin];
        [CATransaction setAnimationDuration:0.12];
        for (CALayer *s in stale) s.opacity = 0;
        [CATransaction commit];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.14 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            for (CALayer *s in stale) [s removeFromSuperlayer];
        });
    }
    lane_apply(lane, &ev, frame.size, fresh, reduce);
    [lane.rim actedAt:CGPointMake(ev.norm_x, ev.norm_y) reduceMotion:reduce];
    lane.gen += 1;
    lane_schedule_hide(idx, lane.gen);
}

void cua_hal_cursor_overlay(const CuaCursorOverlayEvent *ev) {
    if (!ev || !atomic_load(&g_loop_running)) return;
    CuaCursorOverlayEvent copy = *ev;
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool { overlay_on_main(copy); }
    });
}

// ── Inline Confirmation Pill (Non-Activating, Zero Focus Steal) ──────────────

@interface CuaConfirmPillView : NSView
@property (nonatomic, copy)   NSString *actionTitle;
@property (nonatomic, assign) uint32_t  accentRgba;
@property (nonatomic, assign) BOOL      darkMode;
@property (nonatomic, assign) CGRect    cancelRect;
@property (nonatomic, assign) CGRect    allowRect;
@property (nonatomic, assign) int       hoverBtn; // 0=none, 1=cancel, 2=allow
@property (nonatomic, copy)   void (^onDecision)(int32_t decision);
@end

@implementation CuaConfirmPillView
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }

- (void)layoutButtons {
    CGSize sz = self.bounds.size;
    CGFloat btnH = 24.0;
    CGFloat y = floor((sz.height - btnH) * 0.5);
    CGFloat allowW = 54.0;
    CGFloat cancelW = 58.0;
    self.allowRect  = CGRectMake(sz.width - 8.0 - allowW, y, allowW, btnH);
    self.cancelRect = CGRectMake(self.allowRect.origin.x - 6.0 - cancelW, y, cancelW, btnH);
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *ta in self.trackingAreas) [self removeTrackingArea:ta];
    NSTrackingArea *ta = [[NSTrackingArea alloc]
        initWithRect:self.bounds
             options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways
               owner:self
            userInfo:nil];
    [self addTrackingArea:ta];
}

- (void)mouseMoved:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    int h = CGRectContainsPoint(self.allowRect, p) ? 2 : (CGRectContainsPoint(self.cancelRect, p) ? 1 : 0);
    if (h != self.hoverBtn) { self.hoverBtn = h; [self setNeedsDisplay:YES]; }
}

- (void)mouseExited:(NSEvent *)event {
    (void)event;
    if (self.hoverBtn != 0) { self.hoverBtn = 0; [self setNeedsDisplay:YES]; }
}

- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (CGRectContainsPoint(self.allowRect, p)) {
        if (self.onDecision) self.onDecision(1);
    } else if (CGRectContainsPoint(self.cancelRect, p)) {
        if (self.onDecision) self.onDecision(0);
    }
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    [self layoutButtons];
    CGContextRef c = [[NSGraphicsContext currentContext] CGContext];
    CGRect b = CGRectInset(self.bounds, 1.0, 1.0);
    CGPathRef bgPath = CGPathCreateWithRoundedRect(b, 8.5, 8.5, NULL);
    CGContextSetFillColorWithColor(c, self.darkMode ? rgba_color(0x18181BFF, 0.96) : rgba_color(0xFFFFFFFF, 0.97));
    CGContextAddPath(c, bgPath);
    CGContextFillPath(c);
    CGContextSetStrokeColorWithColor(c, self.darkMode ? rgba_color(0xFFFFFFFF, 0.14) : rgba_color(0x000000FF, 0.12));
    CGContextSetLineWidth(c, 1.0);
    CGContextAddPath(c, bgPath);
    CGContextStrokePath(c);
    CGPathRelease(bgPath);

    // Label on the left (plain sentence-case verb, zero emoji / eyebrow slop).
    NSColor *fg = self.darkMode
        ? [NSColor colorWithSRGBRed:0.96 green:0.96 blue:0.98 alpha:1.0]
        : [NSColor colorWithSRGBRed:0.10 green:0.11 blue:0.14 alpha:1.0];
    NSDictionary *lblAttr = @{
        NSFontAttributeName: [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: fg,
    };
    CGFloat maxLblW = fmax(24.0, self.cancelRect.origin.x - 18.0);
    NSString *title = self.actionTitle.length > 0 ? self.actionTitle : @"Confirm";
    [title drawInRect:NSMakeRect(12.0, floor((self.bounds.size.height - 15.0) * 0.5), maxLblW, 16.0)
       withAttributes:lblAttr];

    // Cancel button (neutral hairline)
    CGPathRef cp = CGPathCreateWithRoundedRect(self.cancelRect, 5.5, 5.5, NULL);
    CGColorRef cancelBg = self.darkMode
        ? rgba_color(0xFFFFFFFF, self.hoverBtn == 1 ? 0.14 : 0.08)
        : rgba_color(0x000000FF, self.hoverBtn == 1 ? 0.10 : 0.05);
    CGContextSetFillColorWithColor(c, cancelBg);
    CGContextAddPath(c, cp);
    CGContextFillPath(c);
    CGPathRelease(cp);

    NSDictionary *cAttr = @{
        NSFontAttributeName: [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: self.darkMode
            ? [NSColor colorWithSRGBRed:0.86 green:0.87 blue:0.90 alpha:1.0]
            : [NSColor colorWithSRGBRed:0.24 green:0.26 blue:0.30 alpha:1.0],
    };
    NSSize csz = [@"Cancel" sizeWithAttributes:cAttr];
    [@"Cancel" drawAtPoint:NSMakePoint(CGRectGetMidX(self.cancelRect) - csz.width * 0.5,
                                       CGRectGetMidY(self.cancelRect) - csz.height * 0.5)
            withAttributes:cAttr];

    // Allow button (single deliberate agent accent tint, zero gradients)
    CGPathRef ap = CGPathCreateWithRoundedRect(self.allowRect, 5.5, 5.5, NULL);
    CGContextSetFillColorWithColor(c, rgba_color(self.accentRgba, self.hoverBtn == 2 ? 0.86 : 1.0));
    CGContextAddPath(c, ap);
    CGContextFillPath(c);
    CGPathRelease(ap);

    NSDictionary *aAttr = @{
        NSFontAttributeName: [NSFont systemFontOfSize:11.5 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: [NSColor whiteColor],
    };
    NSSize asz = [@"Allow" sizeWithAttributes:aAttr];
    [@"Allow" drawAtPoint:NSMakePoint(CGRectGetMidX(self.allowRect) - asz.width * 0.5,
                                      CGRectGetMidY(self.allowRect) - asz.height * 0.5)
           withAttributes:aAttr];
}
@end

int32_t cua_hal_overlay_confirm_pill(
    uint32_t agent_slot,
    uint32_t window_id,
    float norm_x, float norm_y,
    float target_x, float target_y, float target_w, float target_h,
    uint32_t rgba,
    const char *action_label,
    int32_t timeout_ms
) {
    if (!atomic_load(&g_loop_running) || window_id == 0) return -1;
    CGRect win_frame = CGRectZero;
    bool onscreen = false;
    if (!target_window_state(window_id, &win_frame, &onscreen) || !onscreen) return -1;

    NSString *title = (action_label && action_label[0])
        ? [NSString stringWithUTF8String:action_label]
        : @"Confirm action";
    if (title.length > 26) title = [[title substringToIndex:25] stringByAppendingString:@"…"];

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block int32_t decision = -1;
    __block CuaLanePanel *pillPanel = nil;
    uint32_t idx = agent_slot % CUA_LANES;

    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            if (!ensure_accessory_app()) {
                dispatch_semaphore_signal(sem);
                return;
            }
            NSAppearanceName look = [NSApp.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
            bool dark = [look isEqualToString:NSAppearanceNameDarkAqua];

            // Keep steady target outline highlighted while awaiting user click.
            CuaLane *lane = g_lanes[idx];
            if (lane && target_w > 0.001f && target_h > 0.001f) {
                CGSize sz = lane.panel.contentView.layer.bounds.size;
                CGRect r = flip_rect(CGRectMake(target_x * sz.width, target_y * sz.height,
                                                target_w * sz.width, target_h * sz.height), sz.height);
                CGPathRef rp = CGPathCreateWithRoundedRect(CGRectInset(r, -2.5, -2.5), 5.5, 5.5, NULL);
                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                [lane.outline removeAnimationForKey:@"outline"];
                lane.outline.path = rp;
                lane.outline.opacity = 1.0f;
                [CATransaction commit];
                CGPathRelease(rp);
            }

            NSDictionary *attrs = @{NSFontAttributeName: [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium]};
            CGFloat textW = ceil([title sizeWithAttributes:attrs].width);
            CGFloat pw = fmax(204.0, fmin(280.0, textW + 148.0));
            CGFloat ph = 36.0;

            CGFloat anchorX = win_frame.origin.x + (target_w > 0.001f ? (target_x + target_w * 0.5) : norm_x) * win_frame.size.width;
            CGFloat anchorTopY = win_frame.origin.y + (target_h > 0.001f ? target_y : norm_y) * win_frame.size.height;
            CGFloat px = fmax(win_frame.origin.x + 8.0, fmin(CGRectGetMaxX(win_frame) - pw - 8.0, anchorX - pw * 0.5));
            CGFloat py = anchorTopY - ph - 8.0;
            if (py < win_frame.origin.y + 8.0) {
                py = win_frame.origin.y + (target_h > 0.001f ? (target_y + target_h) : norm_y) * win_frame.size.height + 8.0;
            }
            CGRect cgPill = CGRectMake(px, py, pw, ph);

            CuaLanePanel *p = [[CuaLanePanel alloc]
                initWithContentRect:cg_to_cocoa(cgPill)
                          styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                            backing:NSBackingStoreBuffered
                              defer:NO];
            p.opaque = NO;
            p.backgroundColor = [NSColor clearColor];
            p.hasShadow = YES;
            p.ignoresMouseEvents = NO;
            p.level = NSNormalWindowLevel;
            p.hidesOnDeactivate = NO;
            p.releasedWhenClosed = NO;
            p.floatingPanel = NO;
            p.sharingType = NSWindowSharingNone;
            p.excludedFromWindowsMenu = YES;
            p.animationBehavior = NSWindowAnimationBehaviorNone;
            p.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                   NSWindowCollectionBehaviorTransient |
                                   NSWindowCollectionBehaviorIgnoresCycle;

            CuaConfirmPillView *pv = [[CuaConfirmPillView alloc] initWithFrame:NSMakeRect(0, 0, pw, ph)];
            pv.actionTitle = title;
            pv.accentRgba = rgba;
            pv.darkMode = dark;
            pv.onDecision = ^(int32_t dec) {
                if (decision == -1) {
                    decision = dec;
                    dispatch_semaphore_signal(sem);
                }
            };
            p.contentView = pv;
            [p orderWindow:NSWindowAbove relativeTo:(NSInteger)window_id];
            pillPanel = p;
        }
    });

    int64_t wait_ns = (int64_t)(timeout_ms > 0 ? timeout_ms : 30000) * NSEC_PER_MSEC;
    (void)dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, wait_ns));

    dispatch_sync(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            if (pillPanel) {
                [pillPanel orderOut:nil];
                [pillPanel close];
                pillPanel = nil;
            }
            CuaLane *lane = g_lanes[idx];
            if (lane) {
                [CATransaction begin];
                [CATransaction setAnimationDuration:0.2];
                lane.outline.opacity = 0;
                [CATransaction commit];
            }
        }
    });
    return decision;
}

static void draw_fixture_window(CGContextRef c, CGSize sz, bool dark);
static void save_png(CGContextRef c, const char *path, bool *ok);

bool cua_hal_overlay_render_confirm_png(const char *path, bool dark) {
    if (!path || !path[0]) return false;
    @autoreleasepool {
        const CGFloat scale = 2.0;
        const CGSize sz = CGSizeMake(560, 340);
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef c = CGBitmapContextCreate(NULL, (size_t)(sz.width * scale), (size_t)(sz.height * scale), 8, 0, cs,
                                               (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(cs);
        if (!c) return false;
        CGContextScaleCTM(c, scale, scale);
        CGContextSaveGState(c);
        CGContextTranslateCTM(c, 0, sz.height);
        CGContextScaleCTM(c, 1, -1);
        draw_fixture_window(c, sz, dark);
        CGContextRestoreGState(c);

        // Render target outline + subtle callout + inline confirmation pill anchored above button (32, 250, 120, 30)
        uint32_t accent = 0x2563EBFF;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        CuaLane *lane = [CuaLane new];
        lane_build_layers(lane, scale);
        lane.canvas.frame = CGRectMake(0, 0, sz.width, sz.height);
        lane_set_style(lane, accent, "");
        CGRect btnYUp = flip_rect(CGRectMake(32, 250, 120, 30), sz.height);
        CGRect box = CGRectInset(btnYUp, -2.5, -2.5);
        CGPathRef rp = CGPathCreateWithRoundedRect(box, 6.0, 6.0, NULL);
        lane.outline.path = rp;
        CGPathRelease(rp);
        lane.outline.opacity = 1.0f;
        lane.cursor.position = CGPointMake(92, sz.height - 265);
        lane.cursor.opacity = 1.0f;
        [lane.canvas renderInContext:c];
        [CATransaction commit];

        // Draw inline confirmation pill directly above the highlighted button (y-down space for NSView drawRect)
        CGFloat pw = 228.0, ph = 36.0;
        CGRect pillYDown = CGRectMake(32.0, 250.0 - ph - 10.0, pw, ph);
        CuaConfirmPillView *pv = [[CuaConfirmPillView alloc] initWithFrame:NSMakeRect(0, 0, pw, ph)];
        pv.actionTitle = @"Send email";
        pv.accentRgba = accent;
        pv.darkMode = dark;

        NSGraphicsContext *prevGC = [NSGraphicsContext currentContext];
        CGContextSaveGState(c);
        CGContextTranslateCTM(c, pillYDown.origin.x, sz.height - pillYDown.origin.y);
        CGContextScaleCTM(c, 1.0, -1.0);
        CGContextSetShadowWithColor(c, CGSizeMake(0, 4), 14, rgba_color(0x000000FF, dark ? 0.45 : 0.20));
        NSGraphicsContext *ngc = [NSGraphicsContext graphicsContextWithCGContext:c flipped:YES];
        [NSGraphicsContext setCurrentContext:ngc];
        [pv drawRect:pv.bounds];
        [NSGraphicsContext setCurrentContext:prevGC];
        CGContextRestoreGState(c);

        bool ok = false;
        save_png(c, path, &ok);
        CGContextRelease(c);
        return ok;
    }
}

// ── Design-Engineered Read-Only Spatial Annotations (box, ring, arrow, callout) ──

static NSFont *annot_tabular_font(CGFloat size, NSFontWeight weight) {
    NSFont *base = [NSFont systemFontOfSize:size weight:weight];
    NSDictionary *feat = @{
        NSFontFeatureTypeIdentifierKey: @(kNumberSpacingType),
        NSFontFeatureSelectorIdentifierKey: @(kMonospacedNumbersSelector),
    };
    NSFontDescriptor *desc = [base.fontDescriptor fontDescriptorByAddingAttributes:@{
        NSFontFeatureSettingsAttribute: @[feat],
    }];
    return [NSFont fontWithDescriptor:desc size:size] ?: base;
}

// Builds precision L-shaped architectural corner ticks concentric with `box` and corner radius `r`.
static CGPathRef create_corner_brackets_path(CGRect box, CGFloat r, CGFloat arm) {
    CGFloat minX = CGRectGetMinX(box), maxX = CGRectGetMaxX(box);
    CGFloat minY = CGRectGetMinY(box), maxY = CGRectGetMaxY(box);
    CGFloat rr = fmax(2.0, fmin(r, fmin(box.size.width, box.size.height) * 0.45));
    CGFloat legX = fmax(2.0, fmin(arm, box.size.width * 0.28 - rr));
    CGFloat legY = fmax(2.0, fmin(arm, box.size.height * 0.28 - rr));
    if (legX < 1.5) legX = 1.5;
    if (legY < 1.5) legY = 1.5;

    CGMutablePathRef p = CGPathCreateMutable();
    // Bottom-left (y-up)
    CGPathMoveToPoint(p, NULL, minX, minY + rr + legY);
    CGPathAddLineToPoint(p, NULL, minX, minY + rr);
    CGPathAddArc(p, NULL, minX + rr, minY + rr, rr, M_PI, 1.5 * M_PI, false);
    CGPathAddLineToPoint(p, NULL, minX + rr + legX, minY);
    // Bottom-right
    CGPathMoveToPoint(p, NULL, maxX - rr - legX, minY);
    CGPathAddLineToPoint(p, NULL, maxX - rr, minY);
    CGPathAddArc(p, NULL, maxX - rr, minY + rr, rr, 1.5 * M_PI, 0.0, false);
    CGPathAddLineToPoint(p, NULL, maxX, minY + rr + legY);
    // Top-right
    CGPathMoveToPoint(p, NULL, maxX, maxY - rr - legY);
    CGPathAddLineToPoint(p, NULL, maxX, maxY - rr);
    CGPathAddArc(p, NULL, maxX - rr, maxY - rr, rr, 0.0, 0.5 * M_PI, false);
    CGPathAddLineToPoint(p, NULL, maxX - rr - legX, maxY);
    // Top-left
    CGPathMoveToPoint(p, NULL, minX + rr + legX, maxY);
    CGPathAddLineToPoint(p, NULL, minX + rr, maxY);
    CGPathAddArc(p, NULL, minX + rr, maxY - rr, rr, 0.5 * M_PI, M_PI, false);
    CGPathAddLineToPoint(p, NULL, minX, maxY - rr - legY);
    return p;
}

// Builds a refined, design-engineered floating callout surface (y-up CoreAnimation coordinates).
// Pure black/white optical hairlines, subtle elevation shadow, optional tabular step badge,
// and clean 1-line title + optional 1-line muted detail — zero gradients, eyebrows, or emojis.
static CALayer *build_callout_card_layer(
    NSString *title,
    NSString *detail,
    int32_t step,
    uint32_t accent,
    bool dark,
    CGFloat scale,
    CGSize *out_size
) {
    bool hasDetail = detail.length > 0;
    NSFont *titleFont = [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium];
    NSFont *detailFont = [NSFont systemFontOfSize:10.75 weight:NSFontWeightRegular];
    NSDictionary *tAttr = @{NSFontAttributeName: titleFont};
    NSDictionary *dAttr = @{NSFontAttributeName: detailFont};

    CGFloat tw = ceil([title sizeWithAttributes:tAttr].width);
    CGFloat dw = hasDetail ? ceil([detail sizeWithAttributes:dAttr].width) : 0.0;
    CGFloat textW = fmin(232.0, fmax(tw, dw));

    CGFloat padL = step > 0 ? 8.0 : 10.0;
    CGFloat padR = 11.0;
    CGFloat leadW = step > 0 ? 17.0 : 6.0;
    CGFloat leadGap = step > 0 ? 7.5 : 7.0;
    CGFloat cardW = fmax(74.0, padL + leadW + leadGap + textW + padR);
    CGFloat cardH = hasDetail ? 42.0 : 28.0;
    CGFloat radius = hasDetail ? 9.5 : 8.5;

    CALayer *card = [CALayer layer];
    card.bounds = CGRectMake(0, 0, cardW, cardH);
    card.anchorPoint = CGPointZero;
    card.cornerRadius = radius;
    card.cornerCurve = kCACornerCurveContinuous;
    card.backgroundColor = dark ? rgba_color(0x18181BFF, 0.95) : rgba_color(0xFFFFFFFF, 0.97);
    card.borderWidth = 0.75;
    card.borderColor = dark ? rgba_color(0xFFFFFFFF, 0.14) : rgba_color(0x000000FF, 0.10);
    card.shadowColor = CGColorGetConstantColor(kCGColorBlack);
    card.shadowOpacity = dark ? 0.44f : 0.14f;
    card.shadowRadius = dark ? 14.0 : 10.0;
    card.shadowOffset = CGSizeMake(0, dark ? -4.0 : -3.0);

    if (dark) {
        CALayer *rim = [CALayer layer];
        rim.frame = CGRectMake(radius * 0.7, cardH - 1.0, cardW - radius * 1.4, 0.75);
        rim.backgroundColor = rgba_color(0xFFFFFFFF, 0.09);
        [card addSublayer:rim];
    }

    if (step > 0) {
        CGFloat badgeSz = 18.0;
        CGFloat by = floor((cardH - badgeSz) * 0.5);
        CALayer *badge = [CALayer layer];
        badge.frame = CGRectMake(padL, by, badgeSz, badgeSz);
        badge.cornerRadius = badgeSz * 0.5;
        badge.backgroundColor = rgba_color(accent, 1.0);
        [card addSublayer:badge];

        CATextLayer *num = [CATextLayer layer];
        NSString *ns = [NSString stringWithFormat:@"%d", step];
        NSFont *nf = annot_tabular_font(10.5, NSFontWeightSemibold);
        num.font = (__bridge CFTypeRef)nf;
        num.fontSize = 10.5;
        num.contentsScale = scale;
        num.alignmentMode = kCAAlignmentCenter;
        num.foregroundColor = CGColorGetConstantColor(kCGColorWhite);
        num.string = ns;
        num.frame = CGRectMake(0, 2.25, badgeSz, 13.5);
        [badge addSublayer:num];
    } else {
        CGFloat dotSz = 6.0;
        CGFloat dy = hasDetail ? (cardH - 13.5 - dotSz * 0.5) : floor((cardH - dotSz) * 0.5);
        CALayer *dot = [CALayer layer];
        dot.frame = CGRectMake(padL, dy, dotSz, dotSz);
        dot.cornerRadius = dotSz * 0.5;
        dot.backgroundColor = rgba_color(accent, 1.0);
        [card addSublayer:dot];
    }

    CGFloat tx = padL + leadW + leadGap;
    CATextLayer *tl = [CATextLayer layer];
    tl.font = (__bridge CFTypeRef)titleFont;
    tl.fontSize = 12.0;
    tl.contentsScale = scale;
    tl.foregroundColor = dark ? rgba_color(0xF4F4F6FF, 1.0) : rgba_color(0x111216FF, 1.0);
    tl.truncationMode = kCATruncationEnd;
    tl.string = title;
    CGFloat ty = hasDetail ? (cardH - 22.0) : floor((cardH - 15.0) * 0.5) + 0.5;
    tl.frame = CGRectMake(tx, ty, textW + 2.0, 15.5);
    [card addSublayer:tl];

    if (hasDetail) {
        CATextLayer *dl = [CATextLayer layer];
        dl.font = (__bridge CFTypeRef)detailFont;
        dl.fontSize = 10.75;
        dl.contentsScale = scale;
        dl.foregroundColor = dark ? rgba_color(0x9A9CA6FF, 1.0) : rgba_color(0x63666FFF, 1.0);
        dl.truncationMode = kCATruncationEnd;
        dl.string = detail;
        dl.frame = CGRectMake(tx, 6.5, textW + 2.0, 14.0);
        [card addSublayer:dl];
    }

    if (out_size) *out_size = CGSizeMake(cardW, cardH);
    return card;
}

static CALayer *build_annotation_layer(
    const CuaAnnotationEvent *ev,
    CGSize sz,
    bool dark,
    CGFloat scale,
    bool animate,
    bool reduce_motion
) {
    uint32_t accent = ev->rgba != 0 ? ev->rgba : (dark ? 0x4F8FFAFF : 0x2563EBFF);
    CALayer *root = [CALayer layer];
    root.anchorPoint = CGPointZero;
    root.frame = CGRectMake(0, 0, sz.width, sz.height);

    NSString *title = (ev->label[0]) ? [NSString stringWithUTF8String:ev->label] : @"";
    NSString *detail = (ev->detail[0]) ? [NSString stringWithUTF8String:ev->detail] : @"";
    CGColorRef contrastHalo = dark ? rgba_color(0x000000FF, 0.48) : rgba_color(0xFFFFFFFF, 0.78);
    CAMediaTimingFunction *easeOut = [CAMediaTimingFunction functionWithControlPoints:0.20f :0.0f :0.0f :1.0f];
    CAMediaTimingFunction *swiftOut = [CAMediaTimingFunction functionWithControlPoints:0.22f :1.0f :0.36f :1.0f];

    bool hasBox = (ev->w > 0.002f && ev->h > 0.002f);
    CGRect boxYUp = hasBox
        ? flip_rect(CGRectMake(ev->x * sz.width, ev->y * sz.height, ev->w * sz.width, ev->h * sz.height), sz.height)
        : CGRectZero;
    CGPoint ptYUp = hasBox
        ? CGPointMake(CGRectGetMidX(boxYUp), CGRectGetMidY(boxYUp))
        : flip_pt(CGPointMake(ev->x * sz.width, ev->y * sz.height), sz.height);

    CGRect anchorRect = hasBox ? boxYUp : CGRectMake(ptYUp.x - 14.0, ptYUp.y - 14.0, 28.0, 28.0);
    bool calloutAtTail = false;
    CGPoint tailPt = CGPointZero;
    CGPoint tailAwayDir = CGPointMake(0, 1);

    if (ev->kind == CUA_ANNOT_BOX) {
        CGRect frame = hasBox ? CGRectInset(boxYUp, -3.5, -3.5) : CGRectMake(ptYUp.x - 24, ptYUp.y - 16, 48, 32);
        CGFloat r = fmax(6.0, fmin(10.0, fmin(frame.size.width, frame.size.height) * 0.24));
        CGPathRef bp = CGPathCreateWithRoundedRect(frame, r, r, NULL);

        CAShapeLayer *halo = [CAShapeLayer layer];
        halo.path = bp;
        halo.fillColor = NULL;
        halo.strokeColor = contrastHalo;
        halo.lineWidth = 3.25;
        [root addSublayer:halo];

        CAShapeLayer *stroke = [CAShapeLayer layer];
        stroke.path = bp;
        stroke.fillColor = rgba_color(accent, dark ? 0.11 : 0.065);
        stroke.strokeColor = rgba_color(accent, 0.88);
        stroke.lineWidth = 1.5;
        [root addSublayer:stroke];
        CGPathRelease(bp);

        CGPathRef corners = create_corner_brackets_path(frame, r, 7.5);
        CAShapeLayer *ticks = [CAShapeLayer layer];
        ticks.path = corners;
        ticks.fillColor = NULL;
        ticks.strokeColor = rgba_color(accent, 1.0);
        ticks.lineWidth = 2.25;
        ticks.lineCap = kCALineCapRound;
        ticks.lineJoin = kCALineJoinRound;
        [root addSublayer:ticks];
        CGPathRelease(corners);

        anchorRect = frame;

        if (animate && !reduce_motion) {
            CABasicAnimation *op = [CABasicAnimation animationWithKeyPath:@"opacity"];
            op.fromValue = @0.0; op.toValue = @1.0; op.duration = 0.20; op.timingFunction = easeOut;
            [root addAnimation:op forKey:@"annotBoxIn"];
        }
    } else if (ev->kind == CUA_ANNOT_RING) {
        CGFloat rad = hasBox
            ? fmax(16.0, fmin(42.0, hypot(boxYUp.size.width, boxYUp.size.height) * 0.42))
            : 18.0;
        CGRect innerR = CGRectMake(ptYUp.x - rad, ptYUp.y - rad, rad * 2.0, rad * 2.0);
        CGRect outerR = CGRectInset(innerR, -5.0, -5.0);

        CGPathRef opPath = CGPathCreateWithEllipseInRect(outerR, NULL);
        CAShapeLayer *outerRing = [CAShapeLayer layer];
        outerRing.path = opPath;
        outerRing.fillColor = NULL;
        outerRing.strokeColor = rgba_color(accent, dark ? 0.34 : 0.26);
        outerRing.lineWidth = 1.0;
        [root addSublayer:outerRing];
        CGPathRelease(opPath);

        CGPathRef ipPath = CGPathCreateWithEllipseInRect(innerR, NULL);
        CAShapeLayer *halo = [CAShapeLayer layer];
        halo.path = ipPath;
        halo.fillColor = NULL;
        halo.strokeColor = contrastHalo;
        halo.lineWidth = 3.75;
        [root addSublayer:halo];

        CAShapeLayer *innerRing = [CAShapeLayer layer];
        innerRing.path = ipPath;
        innerRing.fillColor = rgba_color(accent, dark ? 0.08 : 0.045);
        innerRing.strokeColor = rgba_color(accent, 0.96);
        innerRing.lineWidth = 1.85;
        [root addSublayer:innerRing];
        CGPathRelease(ipPath);

        anchorRect = outerR;

        if (animate && !reduce_motion) {
            CABasicAnimation *op = [CABasicAnimation animationWithKeyPath:@"opacity"];
            op.fromValue = @0.0; op.toValue = @1.0; op.duration = 0.22; op.timingFunction = easeOut;
            [root addAnimation:op forKey:@"annotRingIn"];
        }
    } else if (ev->kind == CUA_ANNOT_ARROW) {
        CGPoint tip = ptYUp;
        CGPoint start;
        if (ev->has_from) {
            start = flip_pt(CGPointMake(ev->from_x * sz.width, ev->from_y * sz.height), sz.height);
        } else {
            CGFloat dx = (tip.x > sz.width * 0.55) ? -72.0 : 72.0;
            CGFloat dy = (tip.y > sz.height * 0.55) ? -48.0 : 48.0;
            start = CGPointMake(fmax(24.0, fmin(sz.width - 24.0, tip.x + dx)),
                                fmax(24.0, fmin(sz.height - 24.0, tip.y + dy)));
        }

        CGFloat rawDx = tip.x - start.x;
        CGFloat rawDy = tip.y - start.y;
        CGFloat rawLen = fmax(hypot(rawDx, rawDy), 1.0);
        CGFloat trim = hasBox ? (fmin(boxYUp.size.width, boxYUp.size.height) * 0.42 + 6.0) : 7.0;
        if (rawLen > trim + 16.0) {
            tip.x -= (rawDx / rawLen) * trim;
            tip.y -= (rawDy / rawLen) * trim;
        }

        CGFloat dx = tip.x - start.x, dy = tip.y - start.y;
        CGFloat dist = fmax(hypot(dx, dy), 1.0);
        CGFloat ux = dx / dist, uy = dy / dist;
        CGFloat nx = -uy, ny = ux;
        CGFloat bowSign = (ny >= -0.1) ? 1.0 : -1.0;
        CGFloat bow = fmax(8.0, fmin(28.0, dist * 0.16)) * bowSign;
        CGPoint ctrl = CGPointMake((start.x + tip.x) * 0.5 + nx * bow,
                                   (start.y + tip.y) * 0.5 + ny * bow);

        CGMutablePathRef shaft = CGPathCreateMutable();
        CGPathMoveToPoint(shaft, NULL, start.x, start.y);
        CGPathAddQuadCurveToPoint(shaft, NULL, ctrl.x, ctrl.y, tip.x, tip.y);

        CGFloat tdx = tip.x - ctrl.x, tdy = tip.y - ctrl.y;
        CGFloat tlen = fmax(hypot(tdx, tdy), 1e-4);
        CGFloat tux = tdx / tlen, tuy = tdy / tlen;
        CGFloat headLen = 9.0;
        CGFloat ang = 0.50;
        CGFloat ca = cos(ang), sa = sin(ang);
        CGPoint wing1 = CGPointMake(tip.x - headLen * (tux * ca - tuy * sa),
                                    tip.y - headLen * (tux * sa + tuy * ca));
        CGPoint wing2 = CGPointMake(tip.x - headLen * (tux * ca + tuy * sa),
                                    tip.y - headLen * (-tux * sa + tuy * ca));
        CGMutablePathRef head = CGPathCreateMutable();
        CGPathMoveToPoint(head, NULL, wing1.x, wing1.y);
        CGPathAddLineToPoint(head, NULL, tip.x, tip.y);
        CGPathAddLineToPoint(head, NULL, wing2.x, wing2.y);

        CAShapeLayer *shaftHalo = [CAShapeLayer layer];
        shaftHalo.path = shaft;
        shaftHalo.fillColor = NULL;
        shaftHalo.strokeColor = contrastHalo;
        shaftHalo.lineWidth = 4.0;
        shaftHalo.lineCap = kCALineCapRound;
        [root addSublayer:shaftHalo];

        CAShapeLayer *shaftLayer = [CAShapeLayer layer];
        shaftLayer.path = shaft;
        shaftLayer.fillColor = NULL;
        shaftLayer.strokeColor = rgba_color(accent, 0.96);
        shaftLayer.lineWidth = 2.0;
        shaftLayer.lineCap = kCALineCapRound;
        [root addSublayer:shaftLayer];

        CAShapeLayer *headHalo = [CAShapeLayer layer];
        headHalo.path = head;
        headHalo.fillColor = NULL;
        headHalo.strokeColor = contrastHalo;
        headHalo.lineWidth = 4.0;
        headHalo.lineCap = kCALineCapRound;
        headHalo.lineJoin = kCALineJoinRound;
        [root addSublayer:headHalo];

        CAShapeLayer *headLayer = [CAShapeLayer layer];
        headLayer.path = head;
        headLayer.fillColor = NULL;
        headLayer.strokeColor = rgba_color(accent, 1.0);
        headLayer.lineWidth = 2.0;
        headLayer.lineCap = kCALineCapRound;
        headLayer.lineJoin = kCALineJoinRound;
        [root addSublayer:headLayer];

        CGPathRef tdot = CGPathCreateWithEllipseInRect(CGRectMake(start.x - 2.25, start.y - 2.25, 4.5, 4.5), NULL);
        CAShapeLayer *tailDot = [CAShapeLayer layer];
        tailDot.path = tdot;
        tailDot.fillColor = rgba_color(accent, 1.0);
        tailDot.strokeColor = contrastHalo;
        tailDot.lineWidth = 1.25;
        [root addSublayer:tailDot];
        CGPathRelease(tdot);

        CGPathRelease(shaft);
        CGPathRelease(head);

        calloutAtTail = true;
        tailPt = start;
        tailAwayDir = CGPointMake(-ux, -uy);

        if (animate && !reduce_motion) {
            CABasicAnimation *se = [CABasicAnimation animationWithKeyPath:@"strokeEnd"];
            se.fromValue = @0.0; se.toValue = @1.0; se.duration = 0.24; se.timingFunction = swiftOut;
            [shaftHalo addAnimation:se forKey:@"drawHalo"];
            [shaftLayer addAnimation:se forKey:@"drawShaft"];
            CABasicAnimation *ho = [CABasicAnimation animationWithKeyPath:@"opacity"];
            ho.fromValue = @0.0; ho.toValue = @1.0; ho.beginTime = CACurrentMediaTime() + 0.12;
            ho.duration = 0.14; ho.fillMode = kCAFillModeBackwards; ho.timingFunction = easeOut;
            [headHalo addAnimation:ho forKey:@"headInH"];
            [headLayer addAnimation:ho forKey:@"headIn"];
        }
    }

    if (title.length > 0 || ev->kind == CUA_ANNOT_CALLOUT) {
        NSString *effTitle = title.length > 0 ? title : @"Note";
        CGSize cardSz = CGSizeZero;
        CALayer *card = build_callout_card_layer(effTitle, detail, ev->step, accent, dark, scale, &cardSz);

        CGFloat cx, cy;
        if (calloutAtTail) {
            if (fabs(tailAwayDir.x) >= fabs(tailAwayDir.y)) {
                cx = (tailAwayDir.x < 0) ? (tailPt.x - cardSz.width - 5.0) : (tailPt.x + 5.0);
                cy = tailPt.y - cardSz.height * 0.5;
            } else {
                cx = tailPt.x - cardSz.width * 0.5;
                cy = (tailAwayDir.y > 0) ? (tailPt.y + 5.0) : (tailPt.y - cardSz.height - 5.0);
            }
        } else {
            // Grid-aligned placement: snap flush-left on wide frames, center on compact controls.
            if (anchorRect.size.width > cardSz.width * 1.15) {
                cx = CGRectGetMinX(anchorRect);
            } else {
                cx = CGRectGetMidX(anchorRect) - cardSz.width * 0.5;
            }
            cy = CGRectGetMaxY(anchorRect) + 8.0;
            if (cy + cardSz.height + 10.0 > sz.height) {
                cy = CGRectGetMinY(anchorRect) - cardSz.height - 8.0;
            }
        }
        cx = fmax(10.0, fmin(sz.width - cardSz.width - 10.0, cx));
        cy = fmax(10.0, fmin(sz.height - cardSz.height - 10.0, cy));
        card.position = CGPointMake(floor(cx), floor(cy));
        [root addSublayer:card];

        if (animate && !reduce_motion) {
            CABasicAnimation *op = [CABasicAnimation animationWithKeyPath:@"opacity"];
            op.fromValue = @0.0; op.toValue = @1.0; op.duration = 0.18; op.timingFunction = easeOut;
            CABasicAnimation *ty = [CABasicAnimation animationWithKeyPath:@"position.y"];
            ty.fromValue = @(floor(cy) - 4.0); ty.toValue = @(floor(cy)); ty.duration = 0.20; ty.timingFunction = swiftOut;
            [card addAnimation:op forKey:@"cardOp"];
            [card addAnimation:ty forKey:@"cardY"];
        }
    }

    return root;
}

static void annotate_on_main(CuaAnnotationEvent ev) {
    uint32_t idx = ev.agent_slot % CUA_LANES;
    if (ev.kind == CUA_ANNOT_CLEAR) {
        CuaLane *lane = g_lanes[idx];
        if (!lane || !lane.annotLayer) return;
        NSArray<CALayer *> *subs = [lane.annotLayer.sublayers copy];
        [CATransaction begin];
        [CATransaction setAnimationDuration:0.18];
        for (CALayer *s in subs) s.opacity = 0;
        [CATransaction commit];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.20 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            for (CALayer *s in subs) [s removeFromSuperlayer];
        });
        return;
    }

    if (!ensure_accessory_app() || ev.window_id == 0) return;
    CGRect frame = CGRectZero;
    bool target_onscreen = false;
    if (!target_window_state(ev.window_id, &frame, &target_onscreen)) return;
    if (frame.size.width < 8 || frame.size.height < 8) return;

    CuaLane *lane = g_lanes[idx];
    if (!lane) {
        lane = lane_create(frame, idx);
        g_lanes[idx] = lane;
    } else {
        [lane.panel setFrame:cg_to_cocoa(frame) display:NO];
    }

    NSAppearanceName look = [NSApp.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
    bool dark = [look isEqualToString:NSAppearanceNameDarkAqua];
    CGFloat scale = lane.panel.backingScaleFactor > 0 ? lane.panel.backingScaleFactor : 2.0;
    bool reduce = [[NSWorkspace sharedWorkspace] accessibilityDisplayShouldReduceMotion];

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    lane.canvas.frame = lane.panel.contentView.layer.bounds;
    lane.canvas.opacity = 1;
    lane.annotLayer.frame = lane.canvas.bounds;
    if (ev.clear_others) {
        for (CALayer *s in [lane.annotLayer.sublayers copy]) [s removeFromSuperlayer];
    } else if (lane.annotLayer.sublayers.count >= 8) {
        [lane.annotLayer.sublayers.firstObject removeFromSuperlayer];
    }
    CALayer *item = build_annotation_layer(&ev, frame.size, dark, scale, true, reduce);
    [lane.annotLayer addSublayer:item];
    [CATransaction commit];

    lane.leaving = NO;
    lane.targetWid = ev.window_id;
    lane.targetFrame = frame;
    if (target_onscreen) {
        [lane.panel orderWindow:NSWindowAbove relativeTo:(NSInteger)ev.window_id];
        lane.shown = YES;
    }
    lane_start_tracking(lane, idx);
    lane.gen += 1;
    lane_schedule_hide(idx, lane.gen);

    int32_t default_ttl = ev.step > 0 ? 3200 : 1800;
    int32_t ttl = ev.duration_ms > 0 ? ev.duration_ms : default_ttl;
    if (ttl < 300) ttl = 300;
    if (ttl > 10000) ttl = 10000;
    __weak CALayer *weakItem = item;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)ttl * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        CALayer *it = weakItem;
        if (!it || !it.superlayer) return;
        double fadeDur = reduce ? 0.08 : 0.24;
        [CATransaction begin];
        [CATransaction setAnimationDuration:fadeDur];
        [CATransaction setAnimationTimingFunction:[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut]];
        it.opacity = 0;
        [CATransaction commit];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((fadeDur + 0.04) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [it removeFromSuperlayer];
        });
    });
}

void cua_hal_overlay_annotate(const CuaAnnotationEvent *ev) {
    if (!ev || !atomic_load(&g_loop_running)) return;
    CuaAnnotationEvent copy = *ev;
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool { annotate_on_main(copy); }
    });
}

static void draw_settings_showcase_window(CGContextRef c, CGSize sz, bool dark) {
    CGColorRef winBg   = dark ? rgba_color(0x1C1C1EFF, 1.0) : rgba_color(0xFBFBFBFF, 1.0);
    CGColorRef sideBg  = dark ? rgba_color(0x232327FF, 1.0) : rgba_color(0xF3F3F6FF, 1.0);
    CGColorRef sep     = dark ? rgba_color(0xFFFFFFFF, 0.10) : rgba_color(0x000000FF, 0.09);
    CGColorRef cardBg  = dark ? rgba_color(0x26262BFF, 1.0) : rgba_color(0xFFFFFFFF, 1.0);
    CGColorRef ctrlBg  = dark ? rgba_color(0x323238FF, 1.0) : rgba_color(0xF5F5F7FF, 1.0);
    NSColor *fgPrimary = dark
        ? [NSColor colorWithSRGBRed:0.95 green:0.95 blue:0.97 alpha:1.0]
        : [NSColor colorWithSRGBRed:0.09 green:0.10 blue:0.13 alpha:1.0];
    NSColor *fgMuted = dark
        ? [NSColor colorWithSRGBRed:0.60 green:0.61 blue:0.66 alpha:1.0]
        : [NSColor colorWithSRGBRed:0.43 green:0.45 blue:0.50 alpha:1.0];

    CGContextSetFillColorWithColor(c, winBg);
    CGContextFillRect(c, CGRectMake(0, 0, sz.width, sz.height));

    CGFloat sideW = 186.0;
    CGContextSetFillColorWithColor(c, sideBg);
    CGContextFillRect(c, CGRectMake(0, 0, sideW, sz.height));
    CGContextSetFillColorWithColor(c, sep);
    CGContextFillRect(c, CGRectMake(sideW, 0, 1.0, sz.height));

    uint32_t lights[3] = {0xFF5F57FF, 0xFEBC2EFF, 0x28C840FF};
    for (int i = 0; i < 3; i++) {
        CGContextSetFillColorWithColor(c, rgba_color(lights[i], 1.0));
        CGContextFillEllipseInRect(c, CGRectMake(18 + i * 20, 18, 12, 12));
    }

    NSGraphicsContext *prevGC = [NSGraphicsContext currentContext];
    NSGraphicsContext *ngc = [NSGraphicsContext graphicsContextWithCGContext:c flipped:YES];
    [NSGraphicsContext setCurrentContext:ngc];

    NSArray<NSString *> *nav = @[@"General", @"Computer use", @"Models", @"Shortcuts", @"Privacy"];
    for (NSUInteger i = 0; i < nav.count; i++) {
        CGFloat ny = 60.0 + i * 32.0;
        if (i == 1) {
            CGPathRef sel = CGPathCreateWithRoundedRect(CGRectMake(12, ny - 4, sideW - 24, 28), 7, 7, NULL);
            CGContextSetFillColorWithColor(c, dark ? rgba_color(0xFFFFFFFF, 0.10) : rgba_color(0x000000FF, 0.065));
            CGContextAddPath(c, sel);
            CGContextFillPath(c);
            CGPathRelease(sel);
        }
        NSDictionary *a = @{
            NSFontAttributeName: [NSFont systemFontOfSize:13.0 weight:(i == 1 ? NSFontWeightMedium : NSFontWeightRegular)],
            NSForegroundColorAttributeName: (i == 1 ? fgPrimary : fgMuted),
        };
        [nav[i] drawAtPoint:NSMakePoint(24, ny + 2) withAttributes:a];
    }

    CGFloat mx = sideW + 32.0;
    CGFloat mw = sz.width - mx - 32.0;
    [@"Computer use" drawAtPoint:NSMakePoint(mx, 26) withAttributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:19.0 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: fgPrimary,
    }];
    [@"Control desktop windows and mirrored devices locally." drawAtPoint:NSMakePoint(mx, 52) withAttributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:12.5 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: fgMuted,
    }];

    CGRect grp = CGRectMake(mx, 134, mw, 214);
    CGPathRef gp = CGPathCreateWithRoundedRect(grp, 10, 10, NULL);
    CGContextSetFillColorWithColor(c, cardBg);
    CGContextAddPath(c, gp);
    CGContextFillPath(c);
    CGContextSetStrokeColorWithColor(c, sep);
    CGContextSetLineWidth(c, 1.0);
    CGContextAddPath(c, gp);
    CGContextStrokePath(c);
    CGPathRelease(gp);

    [@"Reflex sidecar" drawAtPoint:NSMakePoint(mx + 16, 152) withAttributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: fgPrimary,
    }];
    [@"Local Apple Neural Engine grounding and Metal motion detection" drawAtPoint:NSMakePoint(mx + 16, 172) withAttributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: fgMuted,
    }];
    CGRect tog = CGRectMake(CGRectGetMaxX(grp) - 56, 158, 40, 22);
    CGPathRef tp = CGPathCreateWithRoundedRect(tog, 11, 11, NULL);
    CGContextSetFillColorWithColor(c, rgba_color(0x34C759FF, 1.0));
    CGContextAddPath(c, tp);
    CGContextFillPath(c);
    CGPathRelease(tp);
    CGContextSetFillColorWithColor(c, CGColorGetConstantColor(kCGColorWhite));
    CGContextFillEllipseInRect(c, CGRectMake(CGRectGetMaxX(tog) - 20, tog.origin.y + 2, 18, 18));

    CGContextSetFillColorWithColor(c, sep);
    CGContextFillRect(c, CGRectMake(mx + 16, 206, mw - 32, 1));

    [@"Model pack" drawAtPoint:NSMakePoint(mx + 16, 224) withAttributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: fgPrimary,
    }];
    [@"Quantized weights stored locally under ~/.diri-odin" drawAtPoint:NSMakePoint(mx + 16, 244) withAttributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: fgMuted,
    }];
    CGRect dd = CGRectMake(CGRectGetMaxX(grp) - 166, 226, 150, 28);
    CGPathRef dp = CGPathCreateWithRoundedRect(dd, 6.5, 6.5, NULL);
    CGContextSetFillColorWithColor(c, ctrlBg);
    CGContextAddPath(c, dp);
    CGContextFillPath(c);
    CGContextSetStrokeColorWithColor(c, sep);
    CGContextSetLineWidth(c, 1.0);
    CGContextAddPath(c, dp);
    CGContextStrokePath(c);
    CGPathRelease(dp);
    [@"W8A16 (INT8 + 1-pass)" drawAtPoint:NSMakePoint(dd.origin.x + 10, dd.origin.y + 6.5) withAttributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: fgPrimary,
    }];

    CGContextSetFillColorWithColor(c, sep);
    CGContextFillRect(c, CGRectMake(mx + 16, 278, mw - 32, 1));

    [@"Yield on physical input" drawAtPoint:NSMakePoint(mx + 16, 296) withAttributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: fgPrimary,
    }];
    [@"Pause immediately if you click, press Escape, or take over the window" drawAtPoint:NSMakePoint(mx + 16, 316) withAttributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: fgMuted,
    }];
    CGRect tog2 = CGRectMake(CGRectGetMaxX(grp) - 56, 302, 40, 22);
    CGPathRef tp2 = CGPathCreateWithRoundedRect(tog2, 11, 11, NULL);
    CGContextSetFillColorWithColor(c, rgba_color(0x34C759FF, 1.0));
    CGContextAddPath(c, tp2);
    CGContextFillPath(c);
    CGPathRelease(tp2);
    CGContextSetFillColorWithColor(c, CGColorGetConstantColor(kCGColorWhite));
    CGContextFillEllipseInRect(c, CGRectMake(CGRectGetMaxX(tog2) - 20, tog2.origin.y + 2, 18, 18));

    CGRect applyBtn = CGRectMake(CGRectGetMaxX(grp) - 118, 412, 118, 32);
    CGPathRef abp = CGPathCreateWithRoundedRect(applyBtn, 7.5, 7.5, NULL);
    CGContextSetFillColorWithColor(c, dark ? rgba_color(0x2F2F36FF, 1.0) : rgba_color(0x18181BFF, 1.0));
    CGContextAddPath(c, abp);
    CGContextFillPath(c);
    CGPathRelease(abp);
    [@"Apply changes" drawAtPoint:NSMakePoint(applyBtn.origin.x + 17, applyBtn.origin.y + 8) withAttributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: [NSColor whiteColor],
    }];

    [NSGraphicsContext setCurrentContext:prevGC];
}

bool cua_hal_overlay_render_annotations_png(const char *path, bool dark) {
    if (!path || !path[0]) return false;
    @autoreleasepool {
        const CGFloat scale = 2.0;
        const CGSize sz = CGSizeMake(760, 480);
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef c = CGBitmapContextCreate(NULL, (size_t)(sz.width * scale), (size_t)(sz.height * scale), 8, 0, cs,
                                               (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(cs);
        if (!c) return false;
        CGContextScaleCTM(c, scale, scale);

        CGContextSaveGState(c);
        CGContextTranslateCTM(c, 0, sz.height);
        CGContextScaleCTM(c, 1, -1);
        draw_settings_showcase_window(c, sz, dark);
        CGContextRestoreGState(c);

        uint32_t accent = dark ? 0x4F8FFAFF : 0x2563EBFF;

        CuaAnnotationEvent a1;
        memset(&a1, 0, sizeof(a1));
        a1.kind = CUA_ANNOT_BOX;
        a1.rgba = accent;
        a1.step = 1;
        a1.x = 228.0f / sz.width;
        a1.y = 142.0f / sz.height;
        a1.w = 490.0f / sz.width;
        a1.h = 56.0f  / sz.height;
        strlcpy(a1.label, "Turn on Reflex sidecar", sizeof(a1.label));
        strlcpy(a1.detail, "Enables 6 ms local Apple Silicon grounding", sizeof(a1.detail));

        CuaAnnotationEvent a2;
        memset(&a2, 0, sizeof(a2));
        a2.kind = CUA_ANNOT_ARROW;
        a2.rgba = accent;
        a2.step = 2;
        a2.x = 562.0f / sz.width;
        a2.y = 226.0f / sz.height;
        a2.w = 150.0f / sz.width;
        a2.h = 28.0f  / sz.height;
        a2.has_from = true;
        a2.from_x = 468.0f / sz.width;
        a2.from_y = 418.0f / sz.height;
        strlcpy(a2.label, "Choose W8A16 model pack", sizeof(a2.label));
        strlcpy(a2.detail, "Includes 1-pass 32-target batch encoder", sizeof(a2.detail));

        CuaAnnotationEvent a3;
        memset(&a3, 0, sizeof(a3));
        a3.kind = CUA_ANNOT_RING;
        a3.rgba = accent;
        a3.step = 3;
        a3.x = 692.0f / sz.width;
        a3.y = 313.0f / sz.height;
        strlcpy(a3.label, "Yield on input", sizeof(a3.label));

        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        CALayer *host = [CALayer layer];
        host.anchorPoint = CGPointZero;
        host.frame = CGRectMake(0, 0, sz.width, sz.height);
        [host addSublayer:build_annotation_layer(&a1, sz, dark, scale, false, true)];
        [host addSublayer:build_annotation_layer(&a2, sz, dark, scale, false, true)];
        [host addSublayer:build_annotation_layer(&a3, sz, dark, scale, false, true)];
        [host renderInContext:c];
        [CATransaction commit];

        bool ok = false;
        save_png(c, path, &ok);
        CGContextRelease(c);
        return ok;
    }
}

// ── Target-Window Physical Human-Takeover / Yield Monitor ────────────────────

static atomic_uint_fast32_t g_yield_target_wid = 0;
static atomic_int_fast32_t  g_yield_target_pid = 0;
static atomic_uint_fast64_t g_yield_epoch      = 0;
static atomic_int           g_yield_reason     = CUA_YIELD_NONE;
static id                   g_yield_mouse_mon  = nil;
static id                   g_yield_key_mon    = nil;
static float                g_yield_acc_dx     = 0.0f;
static float                g_yield_acc_dy     = 0.0f;
static double               g_yield_win_start  = 0.0;

bool cua_hal_yield_eval_motion(float dx, float dy, float *acc_dx, float *acc_dy, double *win_start, double now_sec) {
    if (!acc_dx || !acc_dy || !win_start) return false;
    if (*win_start <= 0.0 || (now_sec - *win_start) > 0.25) {
        *win_start = now_sec;
        *acc_dx = 0.0f;
        *acc_dy = 0.0f;
    }
    *acc_dx += dx;
    *acc_dy += dy;
    float d2 = (*acc_dx) * (*acc_dx) + (*acc_dy) * (*acc_dy);
    if (d2 >= 196.0f) { // 14.0 pt deliberate displacement threshold (filters desk vibration/jitter)
        *acc_dx = 0.0f;
        *acc_dy = 0.0f;
        *win_start = now_sec;
        return true;
    }
    return false;
}

static bool event_is_synthetic(NSEvent *ev) {
    CGEventRef cg = ev.CGEvent;
    if (!cg) return false;
    if (CGEventGetIntegerValueField(cg, kCGEventSourceUserData) == CUA_SYNTHETIC_EVENT_TAG) return true;
    int64_t src_pid = CGEventGetIntegerValueField(cg, kCGEventSourceUnixProcessID);
    if (src_pid != 0 && src_pid == (int64_t)getpid()) return true;
    return false;
}

static bool is_our_overlay_window(uint32_t wid) {
    if (wid == 0) return false;
    for (int i = 0; i < CUA_LANES; i++) {
        if (g_lanes[i] && g_lanes[i].panel && (uint32_t)g_lanes[i].panel.windowNumber == wid) return true;
    }
    return false;
}

static uint32_t topmost_window_at_cg_point(CGPoint cg_pt) {
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    if (!list) return 0;
    uint32_t hit = 0;
    CFIndex n = CFArrayGetCount(list);
    for (CFIndex i = 0; i < n; i++) {
        NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, i);
        if ([info[(id)kCGWindowLayer] intValue] != 0) continue;
        uint32_t wid = [info[(id)kCGWindowNumber] unsignedIntValue];
        if (wid == 0 || is_our_overlay_window(wid)) continue;
        CGRect b = CGRectZero;
        NSDictionary *bd = info[(id)kCGWindowBounds];
        if (bd && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bd, &b)) {
            if (CGRectContainsPoint(b, cg_pt)) {
                hit = wid;
                break;
            }
        }
    }
    CFRelease(list);
    return hit;
}

static void yield_trigger(int reason) {
    atomic_store(&g_yield_reason, reason);
    atomic_fetch_add(&g_yield_epoch, 1);
    g_yield_acc_dx = 0.0f;
    g_yield_acc_dy = 0.0f;
    g_yield_win_start = 0.0;
}

static void yield_install_monitors_on_main(void) {
    if (g_yield_mouse_mon || g_yield_key_mon) return;
    if (!ensure_accessory_app()) return;

    NSEventMask mouseMask =
        NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown |
        NSEventMaskLeftMouseDragged | NSEventMaskRightMouseDragged |
        NSEventMaskMouseMoved | NSEventMaskScrollWheel;

    g_yield_mouse_mon = [NSEvent addGlobalMonitorForEventsMatchingMask:mouseMask handler:^(NSEvent *ev) {
        uint32_t twid = (uint32_t)atomic_load(&g_yield_target_wid);
        if (twid == 0) return;
        if (event_is_synthetic(ev)) {
            g_yield_acc_dx = 0.0f;
            g_yield_acc_dy = 0.0f;
            return;
        }
        CGEventRef cg = ev.CGEvent;
        if (!cg) return;
        CGPoint pt = CGEventGetLocation(cg);
        if (topmost_window_at_cg_point(pt) != twid) {
            g_yield_acc_dx = 0.0f;
            g_yield_acc_dy = 0.0f;
            return;
        }
        NSEventType t = ev.type;
        if (t == NSEventTypeLeftMouseDown || t == NSEventTypeRightMouseDown ||
            t == NSEventTypeOtherMouseDown || t == NSEventTypeScrollWheel) {
            yield_trigger(CUA_YIELD_TARGET_CLICK);
            return;
        }
        if (cua_hal_yield_eval_motion((float)ev.deltaX, (float)ev.deltaY,
                                      &g_yield_acc_dx, &g_yield_acc_dy,
                                      &g_yield_win_start, CACurrentMediaTime())) {
            yield_trigger(CUA_YIELD_TARGET_MOVE);
        }
    }];

    g_yield_key_mon = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^(NSEvent *ev) {
        uint32_t twid = (uint32_t)atomic_load(&g_yield_target_wid);
        if (twid == 0) return;
        if (event_is_synthetic(ev)) return;
        if (ev.keyCode == 53) {
            yield_trigger(CUA_YIELD_ESCAPE);
            return;
        }
        int32_t tpid = (int32_t)atomic_load(&g_yield_target_pid);
        if (tpid > 0 && cua_hal_frontmost_pid() == tpid) {
            yield_trigger(CUA_YIELD_TARGET_KEY);
        }
    }];
}

uint64_t cua_hal_yield_monitor_arm(uint32_t target_wid, int32_t target_pid) {
    if (getenv("DIRI_CUA_NO_YIELD")) return 0;
    if (target_wid == 0 || !atomic_load(&g_loop_running)) return 0;
    atomic_store(&g_yield_reason, CUA_YIELD_NONE);
    atomic_store(&g_yield_target_pid, target_pid);
    atomic_store(&g_yield_target_wid, target_wid);
    uint64_t ep = atomic_load(&g_yield_epoch);
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            g_yield_acc_dx = 0.0f;
            g_yield_acc_dy = 0.0f;
            g_yield_win_start = 0.0;
            yield_install_monitors_on_main();
        }
    });
    return ep;
}

void cua_hal_yield_monitor_disarm(void) {
    atomic_store(&g_yield_target_wid, 0);
    atomic_store(&g_yield_target_pid, 0);
}

int32_t cua_hal_yield_monitor_check(uint64_t start_epoch) {
    if (atomic_load(&g_yield_target_wid) == 0) return CUA_YIELD_NONE;
    uint64_t cur = atomic_load(&g_yield_epoch);
    if (cur > start_epoch) {
        return atomic_load(&g_yield_reason);
    }
    return CUA_YIELD_NONE;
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
        bool transient = (p.collectionBehavior & NSWindowCollectionBehaviorTransient) != 0;
        json = [NSString stringWithFormat:
            @"{\"exists\":true,\"visible\":%s,\"key\":%s,\"can_key\":%s,\"can_main\":%s,"
             "\"nonactivating\":%s,\"ignores_mouse\":%s,\"sharing_none\":%s,\"in_cycle\":%s,"
             "\"transient\":%s,\"level\":%ld,\"app_active\":%s,\"policy\":%ld,\"rim\":%s,\"rim_animating\":%s}",
            p.isVisible ? "true" : "false", p.isKeyWindow ? "true" : "false",
            p.canBecomeKeyWindow ? "true" : "false", p.canBecomeMainWindow ? "true" : "false",
            nonact ? "true" : "false", p.ignoresMouseEvents ? "true" : "false",
            p.sharingType == NSWindowSharingNone ? "true" : "false", in_cycle ? "true" : "false",
            transient ? "true" : "false",
            (long)p.level, app_active ? "true" : "false", policy,
            lane.rim ? "true" : "false", [lane.rim animating] ? "true" : "false"];
    });
    const char *u = json.UTF8String ?: "";
    strlcpy(out, u, (size_t)cap);
    return (int32_t)strlen(out);
}

// ── PNG render of the cursor & Bezier arc over a synthetic window ───────────

static void draw_fixture_window(CGContextRef c, CGSize sz, bool dark) {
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
        CGContextSaveGState(c);
        CGContextTranslateCTM(c, 0, sz.height);
        CGContextScaleCTM(c, 1, -1);
        draw_fixture_window(c, sz, dark);
        CGContextRestoreGState(c);

        CGPoint starts[3] = {CGPointMake(280, 140), CGPointMake(170, 160), CGPointMake(460, 260)};
        CGPoint pts[3]    = {CGPointMake(92, 265),  CGPointMake(380, 96),  CGPointMake(300, 200)};
        int n = lanes < 1 ? 1 : (lanes > 3 ? 3 : lanes);
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        for (int i = 0; i < n; i++) {
            CuaLane *lane = [CuaLane new];
            lane_build_layers(lane, scale);
            lane.canvas.frame = CGRectMake(0, 0, sz.width, sz.height);
            lane_set_style(lane, rgba[i], n > 1 ? labels[i] : "");
            CGPoint from_y = flip_pt(starts[i], sz.height);
            CGPoint to_y   = flip_pt(pts[i], sz.height);
            CuaArcSpec arc = compute_signature_arc(from_y, to_y);
            CGPathRef tp = arc_spec_cgpath(arc);
            lane.trail.path = tp;
            CGPathRelease(tp);
            lane.trail.strokeStart = 0.25;
            lane.trail.strokeEnd = 1.0;
            lane.trail.opacity = 0.65f;

            lane.cursor.position = to_y;
            lane.cursor.opacity = 1;
            if (i == 0) {
                lane.ripple.position = to_y;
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

// ── PNG render of the edge light (the PR's stills and GIF frames, and the tests) ──

static void save_png(CGContextRef c, const char *path, bool *ok) {
    CGImageRef img = CGBitmapContextCreateImage(c);
    *ok = false;
    if (!img) return;
    NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL);
    if (dst) {
        CGImageDestinationAddImage(dst, img, NULL);
        *ok = CGImageDestinationFinalize(dst);
        CFRelease(dst);
    }
    CGImageRelease(img);
}

// One driven (or not) window at `org` (y-down points in a canvas `ch` tall): the window, its edge
// light, then the agent's cursor.
typedef struct {
    CGRect   frame;
    uint32_t rgba;
    const char *label;
    bool     driven;
    CGPoint  from, to; // cursor arc, window points y-down
    bool     click;
} RimShot;

static void draw_rim_shot(CGContextRef c, CGFloat ch, CGFloat scale, bool dark, RimShot w, uint32_t slot, bool rim,
                          float motion, float alive, float reveal, float reveal_from, float cursor_alpha) {
    CGSize sz = w.frame.size;
    CGFloat corner = 24;
    // y-down for the window and the light
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, 0, ch);
    CGContextScaleCTM(c, 1, -1);
    CGContextTranslateCTM(c, w.frame.origin.x, w.frame.origin.y);
    CGPathRef shape = CGPathCreateWithRoundedRect(CGRectMake(0, 0, sz.width, sz.height), corner, corner, NULL);
    CGContextSaveGState(c);
    CGContextSetShadowWithColor(c, CGSizeMake(0, 10), 28, rgba_color(0x00000000, dark ? 0.55 : 0.22));
    CGContextAddPath(c, shape);
    CGContextSetFillColorWithColor(c, dark ? rgba_color(0x1E1E20FF, 1) : rgba_color(0xFFFFFFFF, 1));
    CGContextFillPath(c);
    CGContextRestoreGState(c);
    CGContextAddPath(c, shape);
    CGContextClip(c);
    draw_fixture_window(c, sz, dark);
    CGContextAddPath(c, shape);
    CGContextSetStrokeColorWithColor(c, dark ? rgba_color(0xFFFFFFFF, 0.12) : rgba_color(0x000000FF, 0.10));
    CGContextSetLineWidth(c, 1);
    CGContextStrokePath(c);
    if (w.driven && rim && alive > 0) cua_rim_draw_offscreen(c, sz, scale, w.rgba, dark, slot, motion, alive, reveal, reveal_from);
    CGPathRelease(shape);
    CGContextRestoreGState(c);
    if (!w.driven || cursor_alpha <= 0) return;

    // y-up for the cursor layers
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, w.frame.origin.x, ch - w.frame.origin.y - sz.height);
    CGContextSetAlpha(c, cursor_alpha);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CuaLane *lane = [CuaLane new];
    lane_build_layers(lane, scale);
    lane.canvas.frame = CGRectMake(0, 0, sz.width, sz.height);
    lane_set_style(lane, w.rgba, w.label ? w.label : "");
    CGPoint from_y = flip_pt(w.from, sz.height), to_y = flip_pt(w.to, sz.height);
    if (hypot(w.to.x - w.from.x, w.to.y - w.from.y) > 4) {
        CuaArcSpec arc = compute_signature_arc(from_y, to_y);
        CGPathRef tp = arc_spec_cgpath(arc);
        lane.trail.path = tp;
        CGPathRelease(tp);
        lane.trail.strokeStart = 0.25;
        lane.trail.strokeEnd = 1.0;
        lane.trail.opacity = 0.65f;
    }
    lane.cursor.position = to_y;
    lane.cursor.opacity = 1;
    if (w.click) {
        lane.ripple.position = to_y;
        lane.ripple.opacity = 0.55f;
    }
    [lane.canvas renderInContext:c];
    [CATransaction commit];
    CGContextRestoreGState(c);
}

// scene 0: one window an agent drives. scene 1: three agents in three windows, and a fourth
// window nobody drives. `rim` false draws the same scene as before the edge light.
bool cua_hal_rim_render_png(const char *path, int32_t scene, bool dark, bool rim, float motion, float alive, float reveal, float cursor_alpha) {
    if (!path || !path[0]) return false;
    @autoreleasepool {
        const CGFloat scale = 2.0;
        CGSize canvas = scene == 0 ? CGSizeMake(680, 440) : CGSizeMake(1240, 760);
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef c = CGBitmapContextCreate(NULL, (size_t)(canvas.width * scale), (size_t)(canvas.height * scale), 8, 0, cs,
                                               (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(cs);
        if (!c) return false;
        CGContextScaleCTM(c, scale, scale);
        // A plain desktop, so the windows' own edges are what you look at.
        CGContextSetFillColorWithColor(c, dark ? rgba_color(0x2B2D33FF, 1) : rgba_color(0xC9CED6FF, 1));
        CGContextFillRect(c, CGRectMake(0, 0, canvas.width, canvas.height));
        if (scene == 0) {
            RimShot w = {CGRectMake(60, 50, 560, 340), 0xD97857FF, "", true, CGPointMake(300, 150), CGPointMake(92, 265), true};
            draw_rim_shot(c, canvas.height, scale, dark, w, 0, rim, motion, alive, reveal, 0.62f, cursor_alpha);
        } else {
            RimShot idle = {CGRectMake(70, 430, 360, 280), 0, NULL, false, CGPointZero, CGPointZero, false};
            RimShot ws[3] = {
                {CGRectMake(40, 40, 560, 340), 0xD97857FF, "Claude", true, CGPointMake(300, 150), CGPointMake(92, 265), true},
                {CGRectMake(640, 60, 560, 320), 0x4F8FFAFF, "Gemini", true, CGPointMake(160, 180), CGPointMake(380, 96), false},
                {CGRectMake(470, 420, 520, 300), 0x059669FF, "Codex", true, CGPointMake(420, 240), CGPointMake(300, 200), false},
            };
            draw_rim_shot(c, canvas.height, scale, dark, idle, 9, rim, motion, alive, reveal, 0, cursor_alpha);
            const float from[3] = {0.62f, 0.1f, 0.4f};
            for (int i = 0; i < 3; i++) draw_rim_shot(c, canvas.height, scale, dark, ws[i], (uint32_t)i, rim, motion + i * 3.1f, alive, reveal, from[i], cursor_alpha);
        }
        bool ok = false;
        save_png(c, path, &ok);
        CGContextRelease(c);
        return ok;
    }
}

// ── Focus control ────────────────────────────────────────────────────────────

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
int32_t cua_hal_frontmost_pid(void) {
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
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [app activateWithOptions:NSApplicationActivateIgnoringOtherApps];
#pragma clang diagnostic pop
        for (int i = 0; i < 20; i++) {
            if (cua_hal_frontmost_pid() == pid) return true;
            usleep(15 * 1000);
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

    // Fast path for common system / developer apps whose display name differs from bundle folder or location.
    NSString *low = [app lowercaseString];
    NSDictionary<NSString *, NSString *> *wellKnown = @{
        @"finder": @"com.apple.finder",
        @"device hub": @"com.apple.dt.Devices",
        @"devicehub": @"com.apple.dt.Devices",
        @"iphone mirroring": @"com.apple.ScreenContinuity",
        @"simulator": @"com.apple.iphonesimulator",
        @"screen sharing": @"com.apple.ScreenSharing",
        @"system settings": @"com.apple.systempreferences",
        @"system preferences": @"com.apple.systempreferences",
    };
    NSString *mappedBid = wellKnown[low];
    if (mappedBid) {
        NSURL *u = [ws URLForApplicationWithBundleIdentifier:mappedBid];
        if (u) return u;
    }

    // Check currently running applications (matches localizedName, e.g. "Finder", "Device Hub").
    for (NSRunningApplication *ra in ws.runningApplications) {
        if (ra.bundleURL && ra.localizedName && [ra.localizedName caseInsensitiveCompare:app] == NSOrderedSame) {
            return ra.bundleURL;
        }
    }

    NSString *base = [app hasSuffix:@".app"] ? [app substringToIndex:app.length - 4] : app;
    NSString *name = [base stringByAppendingString:@".app"];
    NSString *compact = [[base stringByReplacingOccurrencesOfString:@" " withString:@""] stringByAppendingString:@".app"];

    NSMutableArray<NSString *> *dirs = [NSMutableArray arrayWithArray:@[
        @"/Applications",
        @"/System/Applications",
        @"/System/Applications/Utilities",
        @"/Applications/Utilities",
        @"/System/Library/CoreServices",
        @"/System/Library/CoreServices/Applications",
        [@"~/Applications" stringByExpandingTildeInPath],
    ]];
    // Include Xcode bundled developer apps (DeviceHub.app, Simulator.app, Instruments.app).
    NSArray<NSString *> *topApps = [fm contentsOfDirectoryAtPath:@"/Applications" error:nil];
    for (NSString *entry in topApps) {
        if ([entry hasPrefix:@"Xcode"] && [entry hasSuffix:@".app"]) {
            NSString *sub = [[@"/Applications" stringByAppendingPathComponent:entry]
                             stringByAppendingPathComponent:@"Contents/Applications"];
            if ([fm fileExistsAtPath:sub]) [dirs addObject:sub];
        }
    }

    for (NSString *d in dirs) {
        NSString *p1 = [d stringByAppendingPathComponent:name];
        if ([fm fileExistsAtPath:p1]) return [NSURL fileURLWithPath:p1];
        if (![compact isEqualToString:name]) {
            NSString *p2 = [d stringByAppendingPathComponent:compact];
            if ([fm fileExistsAtPath:p2]) return [NSURL fileURLWithPath:p2];
        }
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

static bool fill_bundle_info_from_url(NSURL *bundle_url, char *bundle_id, int32_t bid_cap, char *name, int32_t name_cap, char *version, int32_t ver_cap) {
    if (!bundle_url) return false;
    NSBundle *b = [NSBundle bundleWithURL:bundle_url];
    if (!b) return false;
    NSString *bid = b.bundleIdentifier ?: @"";
    if (bid.length == 0) return false;
    NSDictionary *info = b.infoDictionary;
    NSString *nm = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"] ?: [[bundle_url lastPathComponent] stringByDeletingPathExtension] ?: bid;
    NSString *ver = info[@"CFBundleShortVersionString"] ?: info[@"CFBundleVersion"] ?: @"";
    if (bundle_id && bid_cap > 0) strlcpy(bundle_id, bid.UTF8String ?: "", (size_t)bid_cap);
    if (name && name_cap > 0) strlcpy(name, nm.UTF8String ?: "", (size_t)name_cap);
    if (version && ver_cap > 0) strlcpy(version, ver.UTF8String ?: "", (size_t)ver_cap);
    return true;
}

bool cua_hal_app_bundle_info(int32_t pid, char *bundle_id, int32_t bid_cap, char *name, int32_t name_cap, char *version, int32_t ver_cap) {
    if (bundle_id && bid_cap > 0) bundle_id[0] = 0;
    if (name && name_cap > 0) name[0] = 0;
    if (version && ver_cap > 0) version[0] = 0;
    if (pid <= 0) return false;
    @autoreleasepool {
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        if (!app) return false;
        if (fill_bundle_info_from_url(app.bundleURL, bundle_id, bid_cap, name, name_cap, version, ver_cap)) {
            if (name && name_cap > 0 && name[0] == 0 && app.localizedName) {
                strlcpy(name, app.localizedName.UTF8String ?: "", (size_t)name_cap);
            }
            return true;
        }
        if (app.bundleIdentifier.length > 0) {
            if (bundle_id && bid_cap > 0) strlcpy(bundle_id, app.bundleIdentifier.UTF8String ?: "", (size_t)bid_cap);
            if (name && name_cap > 0) strlcpy(name, (app.localizedName ?: app.bundleIdentifier).UTF8String ?: "", (size_t)name_cap);
            return true;
        }
        return false;
    }
}

bool cua_hal_resolve_installed_app(const char *query, char *bundle_id, int32_t bid_cap, char *name, int32_t name_cap, char *version, int32_t ver_cap) {
    if (bundle_id && bid_cap > 0) bundle_id[0] = 0;
    if (name && name_cap > 0) name[0] = 0;
    if (version && ver_cap > 0) version[0] = 0;
    if (!query || !query[0]) return false;
    @autoreleasepool {
        NSString *q = [NSString stringWithUTF8String:query];
        if (!q || q.length == 0) return false;
        NSWorkspace *ws = [NSWorkspace sharedWorkspace];
        NSURL *url = nil;
        if ([q hasPrefix:@"/"] || [q hasSuffix:@".app"]) {
            url = [NSURL fileURLWithPath:q];
        } else {
            url = [ws URLForApplicationWithBundleIdentifier:q];
            if (!url) {
                NSString *with_ext = [q hasSuffix:@".app"] ? q : [q stringByAppendingString:@".app"];
                NSArray<NSString *> *dirs = @[
                    @"/Applications",
                    @"/System/Applications",
                    @"/System/Applications/Utilities",
                    [NSHomeDirectory() stringByAppendingPathComponent:@"Applications"]
                ];
                NSFileManager *fm = [NSFileManager defaultManager];
                for (NSString *dir in dirs) {
                    NSString *cand = [dir stringByAppendingPathComponent:with_ext];
                    if ([fm fileExistsAtPath:cand]) {
                        url = [NSURL fileURLWithPath:cand];
                        break;
                    }
                    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dir error:nil];
                    for (NSString *item in items) {
                        if (![item hasSuffix:@".app"]) continue;
                        NSString *stem = [item stringByDeletingPathExtension];
                        if ([stem caseInsensitiveCompare:q] == NSOrderedSame) {
                            url = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:item]];
                            break;
                        }
                    }
                    if (url) break;
                }
            }
        }
        if (url && fill_bundle_info_from_url(url, bundle_id, bid_cap, name, name_cap, version, ver_cap)) {
            return true;
        }
        return false;
    }
}
