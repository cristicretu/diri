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
#include "cua_overlay_track.h"
#include <math.h>
#include <string.h>
#include <unistd.h>

bool cua_window_bounds(uint32_t window_id, CGRect *out_rect);          // macos_cua_shim.m
bool cua_sl_order_window_above(uint32_t wid, uint32_t relative_to_wid); // macos_cua_skylight.m
bool cua_sl_get_window_bounds(uint32_t wid, CGRect *out_rect);          // macos_cua_skylight.m
bool cua_sl_window_is_ordered_in(uint32_t wid);                         // macos_cua_skylight.m
bool cua_sl_is_window_off_space(uint32_t wid);                          // macos_cua_skylight.m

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
// Never let AppKit clamp the overlay onto a screen edge when the target window is partially
// offscreen or spans monitors; the panel must stay locked 1:1 to target_wid's exact frame.
- (NSRect)constrainFrameRect:(NSRect)frameRect toScreen:(NSScreen *)screen {
    (void)screen;
    return frameRect;
}
@end

static void lane_sync_target_ex(uint32_t idx, bool force_full, bool force_z);

// Weak-free proxy so CADisplayLink never creates a retain cycle with CuaLane.
@interface CuaTrackProxy : NSObject
@property (assign) uint32_t idx;
@end
@implementation CuaTrackProxy
- (void)onTrackTick:(CADisplayLink *)link {
    (void)link;
    lane_sync_target_ex(self.idx, false, false);
}
@end

@interface CuaLane : NSObject {
@public
    CuaTrackState  _trackState;
    AXObserverRef  _axObserver;
    AXUIElementRef _axApp;
    pid_t          _axPid;
}
@property (strong) CuaLanePanel *panel;
@property (strong) CALayer      *root;     // owns rim + canvas; controls drag-hide opacity independently of session fade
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
@property (strong) CALayer      *callout;
@property (strong) CATextLayer  *calloutText;
@property (strong) CuaRim       *rim;      // the light on the window's edge (nil without Metal)
@property (assign) BOOL          leaving;  // fading out after the agent let go
@property (assign) uint64_t      gen;
@property (assign) BOOL          shown;
@property (assign) int           cursorMode; // 0 = arrow, 1 = caret, 2 = grab
@property (assign) uint32_t      targetWid;
@property (assign) int32_t       targetPid;
@property (assign) int32_t       targetLayer;
@property (assign) CGRect        targetFrame;
@property (strong) CADisplayLink *trackLink;
@property (strong) CuaTrackProxy *trackProxy;
@property (assign) uint32_t       trackDisplayId;
@property (strong) NSArray<id>   *wsObservers;
@property (assign) int           trackRateTier; // 0=unset, 1=offscreen(4Hz), 2=rest(60Hz), 3=active(120Hz)
@property (assign) double        lastFullQuerySec;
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

    // Element outline: crisp highlight of the targeted control (1.75pt stroke + 8% tint fill), then fades.
    CAShapeLayer *outline = [CAShapeLayer layer];
    outline.fillColor = NULL;
    outline.lineWidth = 1.75;
    outline.opacity = 0;
    [canvas addSublayer:outline];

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

    [canvas addSublayer:cursor];

    lane.canvas = canvas;
    lane.trail = trail;
    lane.cursor = cursor;
    lane.pointer = ptr;
    lane.caret = caret;
    lane.grab = grab;
    lane.pill = pill;
    lane.pillText = txt;
    lane.ripple = ripple;
    lane.outline = outline;
    lane.callout = callout;
    lane.calloutText = calloutText;
}

static void lane_set_style(CuaLane *lane, uint32_t rgba, const char *label) {
    lane.pointer.fillColor = rgba_color(rgba, 1.0);
    lane.caret.fillColor = rgba_color(rgba, 1.0);
    lane.grab.fillColor = rgba_color(rgba, 1.0);
    lane.trail.strokeColor = rgba_color(rgba, 0.36);
    lane.ripple.strokeColor = rgba_color(rgba, 1.0);
    lane.outline.strokeColor = rgba_color(rgba, 0.90);
    lane.outline.fillColor = rgba_color(rgba, 0.08);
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
    CGFloat scale = p.backingScaleFactor > 0 ? p.backingScaleFactor : 2.0;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CALayer *root = [CALayer layer];
    root.anchorPoint = CGPointZero;
    root.frame = v.layer.bounds;
    root.opacity = 1.0f;
    [v.layer addSublayer:root];
    lane.root = root;

    lane_build_layers(lane, scale);
    lane.canvas.frame = root.bounds;
    [root addSublayer:lane.canvas];
    lane.rim = [CuaRim rimInView:v container:root below:lane.canvas slot:slot];
    [CATransaction commit];
    atomic_fetch_add(&g_window_count, 1);
    return lane;
}

static void lane_stop_ax_observer(CuaLane *lane) {
    if (!lane) return;
    if (lane->_axObserver) {
        CFRunLoopSourceRef src = AXObserverGetRunLoopSource(lane->_axObserver);
        if (src) CFRunLoopRemoveSource(CFRunLoopGetMain(), src, kCFRunLoopCommonModes);
        CFRelease(lane->_axObserver);
        lane->_axObserver = NULL;
    }
    if (lane->_axApp) {
        CFRelease(lane->_axApp);
        lane->_axApp = NULL;
    }
    lane->_axPid = 0;
}

static void lane_ax_callback(AXObserverRef observer, AXUIElementRef element, CFStringRef notification, void *refcon) {
    (void)observer;
    (void)element;
    uint32_t idx = (uint32_t)(uintptr_t)refcon;
    if (idx >= CUA_LANES) return;
    bool force_full = CFEqual(notification, kAXWindowMiniaturizedNotification) ||
                      CFEqual(notification, kAXWindowDeminiaturizedNotification) ||
                      CFEqual(notification, kAXUIElementDestroyedNotification) ||
                      CFEqual(notification, kAXApplicationHiddenNotification) ||
                      CFEqual(notification, kAXApplicationShownNotification);
    bool force_z = CFEqual(notification, kAXFocusedWindowChangedNotification) ||
                   CFEqual(notification, kAXMainWindowChangedNotification) ||
                   CFEqual(notification, kAXWindowDeminiaturizedNotification) ||
                   CFEqual(notification, kAXApplicationShownNotification);
    lane_sync_target_ex(idx, force_full, force_z);
}

static void lane_start_ax_observer(CuaLane *lane, uint32_t idx, int32_t pid) {
    if (!lane) return;
    if (pid <= 0 || pid == (int32_t)getpid()) {
        lane_stop_ax_observer(lane);
        return;
    }
    if (lane->_axObserver && lane->_axPid == (pid_t)pid) return;
    lane_stop_ax_observer(lane);
    if (!AXIsProcessTrusted()) return;

    AXObserverRef obs = NULL;
    if (AXObserverCreate((pid_t)pid, lane_ax_callback, &obs) != kAXErrorSuccess || !obs) return;
    AXUIElementRef app = AXUIElementCreateApplication((pid_t)pid);
    if (!app) {
        CFRelease(obs);
        return;
    }
    static CFStringRef const kNotifs[] = {
        kAXMovedNotification,
        kAXResizedNotification,
        kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
        kAXUIElementDestroyedNotification,
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification,
        kAXApplicationHiddenNotification,
        kAXApplicationShownNotification,
    };
    void *refcon = (void *)(uintptr_t)idx;
    for (size_t i = 0; i < sizeof(kNotifs) / sizeof(kNotifs[0]); i++) {
        (void)AXObserverAddNotification(obs, app, kNotifs[i], refcon);
    }
    CFRunLoopSourceRef src = AXObserverGetRunLoopSource(obs);
    if (src) CFRunLoopAddSource(CFRunLoopGetMain(), src, kCFRunLoopCommonModes);
    lane->_axObserver = obs;
    lane->_axApp = app;
    lane->_axPid = (pid_t)pid;
}

static void lane_stop_tracking(CuaLane *lane) {
    if (!lane) return;
    if (lane.trackLink) {
        [lane.trackLink invalidate];
        lane.trackLink = nil;
    }
    lane.trackProxy = nil;
    lane.trackDisplayId = 0;
    lane.trackRateTier = 0;
    if (lane.wsObservers) {
        NSNotificationCenter *wc = [[NSWorkspace sharedWorkspace] notificationCenter];
        for (id obs in lane.wsObservers) [wc removeObserver:obs];
        lane.wsObservers = nil;
    }
    lane_stop_ax_observer(lane);
}

static bool target_window_state_full(
    uint32_t wid,
    CGRect *out_frame,
    bool *out_onscreen,
    int32_t *out_pid,
    int32_t *out_layer
) {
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
        if (out_onscreen) {
            bool on = [info[(id)kCGWindowIsOnscreen] boolValue];
            if (on && cua_sl_is_window_off_space(wid)) on = false;
            *out_onscreen = on;
        }
        if (out_pid) *out_pid = [info[(id)kCGWindowOwnerPID] intValue];
        if (out_layer) *out_layer = [info[(id)kCGWindowLayer] intValue];
        return true;
    }
    return false;
}

static bool target_window_state(uint32_t wid, CGRect *out_frame, bool *out_onscreen) {
    return target_window_state_full(wid, out_frame, out_onscreen, NULL, NULL);
}

// True only when `my_wid` is the immediate window at `target_layer` directly above `target_wid`
// (neither buried behind `target_wid` nor stranded above another app that came between them).
static bool window_is_directly_above(uint32_t my_wid, uint32_t target_wid, int32_t target_layer) {
    if (my_wid == 0 || target_wid == 0) return false;
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenAboveWindow, (CGWindowID)target_wid);
    if (!list) return false;
    uint32_t immediate_above = 0;
    CFIndex n = CFArrayGetCount(list);
    for (CFIndex i = n - 1; i >= 0; i--) {
        NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, i);
        if ([info[(id)kCGWindowLayer] intValue] == target_layer) {
            immediate_above = [info[(id)kCGWindowNumber] unsignedIntValue];
            break;
        }
    }
    CFRelease(list);
    return immediate_above == my_wid;
}

// True only when NO other real window at `target_layer` sits above `target_wid`.
static bool target_is_frontmost_at_layer(uint32_t target_wid, uint32_t my_wid, int32_t target_layer) {
    if (target_wid == 0) return false;
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenAboveWindow, (CGWindowID)target_wid);
    if (!list) return false;
    bool other_above = false;
    CFIndex n = CFArrayGetCount(list);
    for (CFIndex i = 0; i < n; i++) {
        NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, i);
        if ([info[(id)kCGWindowLayer] intValue] != target_layer) continue;
        uint32_t wid = [info[(id)kCGWindowNumber] unsignedIntValue];
        if (wid == my_wid || wid == target_wid) continue;
        CGRect b = CGRectZero;
        NSDictionary *bd = info[(id)kCGWindowBounds];
        if (bd && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bd, &b) &&
            b.size.width > 2.0 && b.size.height > 2.0) {
            other_above = true;
            break;
        }
    }
    CFRelease(list);
    return !other_above;
}

static void lane_reassert_z_order(CuaLane *lane, bool force) {
    if (!lane || lane.targetWid == 0) return;
    NSWindowLevel want_level = (NSWindowLevel)lane.targetLayer;
    if (lane.panel.level != want_level) lane.panel.level = want_level;
    uint32_t my_wid = lane.panel.windowNumber > 0 ? (uint32_t)lane.panel.windowNumber : 0;
    if (!force && lane.shown && my_wid != 0 &&
        window_is_directly_above(my_wid, lane.targetWid, lane.targetLayer)) {
        return;
    }
    [lane.panel orderWindow:NSWindowAbove relativeTo:(NSInteger)lane.targetWid];
    my_wid = lane.panel.windowNumber > 0 ? (uint32_t)lane.panel.windowNumber : 0;
    if (my_wid != 0) {
        (void)cua_sl_order_window_above(my_wid, lane.targetWid);
        // macOS 26/27 (Tahoe) can occasionally leave a normal-level transparent panel behind an
        // already-frontmost cross-process window after relative ordering. Only fall back to
        // orderFrontRegardless (which never activates our app) when no other window sits above
        // targetWid, so the overlay NEVER bleeds over another foreground app.
        if (!window_is_directly_above(my_wid, lane.targetWid, lane.targetLayer) &&
            target_is_frontmost_at_layer(lane.targetWid, my_wid, lane.targetLayer)) {
            [lane.panel orderFrontRegardless];
        }
    }
    lane.shown = YES;
}

static void lane_snap_geometry(CuaLane *lane, CGRect frame) {
    if (!lane) return;
    lane.targetFrame = frame;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [lane.panel setFrame:cg_to_cocoa(frame) display:NO animate:NO];
    CGRect bounds = lane.panel.contentView.layer.bounds;
    CGFloat scale = lane.panel.backingScaleFactor > 0 ? lane.panel.backingScaleFactor : 2.0;
    lane.root.frame = bounds;
    lane.canvas.frame = bounds;
    lane.pillText.contentsScale = scale;
    lane.calloutText.contentsScale = scale;
    [CATransaction commit];
    [lane.rim layoutForSize:frame.size scale:scale];
}

// Interruptible Core Animation fade on lane.root (independent of lane_fade_close on canvas/rim).
static void lane_set_root_opacity(CuaLane *lane, float target_opacity, double dur) {
    if (!lane || !lane.root) return;
    CALayer *pres = lane.root.presentationLayer;
    float from_op = pres ? pres.opacity : lane.root.opacity;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [lane.root removeAnimationForKey:@"dragFade"];
    lane.root.opacity = target_opacity;
    if (dur > 0.001 && fabsf(from_op - target_opacity) > 0.001f) {
        CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"opacity"];
        a.fromValue = @(from_op);
        a.toValue = @(target_opacity);
        a.duration = dur;
        a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        [lane.root addAnimation:a forKey:@"dragFade"];
    }
    [CATransaction commit];
}

static void lane_update_track_rate(CuaLane *lane, int32_t mode, bool high_rate) {
    if (!lane || !lane.trackLink) return;
    int tier = (mode == CUA_TRACK_OFFSCREEN) ? 1 : (high_rate ? 3 : 2);
    if (tier == lane.trackRateTier) return;
    lane.trackRateTier = tier;
    if (tier == 3) {
        lane.trackLink.preferredFrameRateRange = CAFrameRateRangeMake(60, 120, 120);
    } else if (tier == 2) {
        lane.trackLink.preferredFrameRateRange = CAFrameRateRangeMake(30, 60, 60);
    } else {
        lane.trackLink.preferredFrameRateRange = CAFrameRateRangeMake(4, 10, 4);
    }
}

static void lane_close(uint32_t idx);
static void lane_bind_display_link(CuaLane *lane, uint32_t idx, CGRect target_cg_rect);

static void lane_sync_target_ex(uint32_t idx, bool force_full, bool force_z) {
    CuaLane *lane = g_lanes[idx];
    if (!lane || lane.leaving || lane.targetWid == 0) return;

    double now = CACurrentMediaTime();
    CGRect frame = CGRectZero;
    bool exists = false;
    bool onscreen = false;

    bool want_full = force_full ||
                     (lane->_trackState.mode == CUA_TRACK_OFFSCREEN) ||
                     ((now - lane.lastFullQuerySec) >= CUA_TRACK_Z_CHECK_INTERVAL);

    if (!want_full && cua_sl_get_window_bounds(lane.targetWid, &frame)) {
        if (cua_sl_window_is_ordered_in(lane.targetWid)) {
            exists = true;
            onscreen = true;
        } else {
            want_full = true;
        }
    } else {
        want_full = true;
    }

    if (want_full) {
        int32_t pid = lane.targetPid;
        int32_t layer = lane.targetLayer;
        exists = target_window_state_full(lane.targetWid, &frame, &onscreen, &pid, &layer);
        lane.lastFullQuerySec = now;
        if (exists) {
            if (pid > 0 && pid != lane.targetPid) {
                lane.targetPid = pid;
                lane_start_ax_observer(lane, idx, pid);
            }
            lane.targetLayer = layer;
        }
    }

    bool mouse_down = ([NSEvent pressedMouseButtons] & 1) != 0;
    bool reduce = [[NSWorkspace sharedWorkspace] accessibilityDisplayShouldReduceMotion];
    CuaTrackRect tr = { frame.origin.x, frame.origin.y, frame.size.width, frame.size.height };
    CuaTrackAction act = cua_track_step(&lane->_trackState, now, exists, onscreen, tr, mouse_down, reduce);

    if (act.close_lane) {
        lane_close(idx);
        return;
    }

    lane_update_track_rate(lane, act.mode, act.high_rate);

    if (act.hide_panel) {
        [lane.rim setSuspended:true];
        if (lane.shown) {
            [lane.panel orderOut:nil];
            lane.shown = NO;
        }
        return;
    }

    if (act.mode == CUA_TRACK_OFFSCREEN) {
        [lane.rim setSuspended:true];
        if (lane.shown) {
            [lane.panel orderOut:nil];
            lane.shown = NO;
        }
        return;
    }

    if (act.fade == CUA_TRACK_FADE_OUT) {
        lane_set_root_opacity(lane, 0.0f, act.fade_dur_sec);
        [lane.rim setSuspended:true];
        return;
    }

    if (act.mode == CUA_TRACK_DRAGGING) {
        [lane.rim setSuspended:true];
        return;
    }

    // CUA_TRACK_ATTACHED
    if (act.snap_frame) {
        lane_snap_geometry(lane, frame);
        lane_bind_display_link(lane, idx, frame);
    }
    if (!act.suspend_rim) {
        [lane.rim setSuspended:false];
    }
    if (act.show_panel) {
        // Prepare root at opacity 0 before ordering in so fade-in starts cleanly without a 1-frame flash.
        lane_set_root_opacity(lane, 0.0f, 0.0);
    }
    if (act.show_panel || act.reassert_z || force_z || !lane.shown) {
        lane_reassert_z_order(lane, act.show_panel || force_z || !lane.shown);
    }
    if (act.fade == CUA_TRACK_FADE_IN) {
        [lane.rim redrawNow];
        lane_set_root_opacity(lane, 1.0f, act.fade_dur_sec);
    }
}

static NSScreen *screen_for_cg_rect(CGRect cg_rect, uint32_t *out_display_id) {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    if (screens.count == 0) {
        if (out_display_id) *out_display_id = 0;
        return nil;
    }
    NSRect cocoa_r = cg_to_cocoa(cg_rect);
    NSPoint center = NSMakePoint(NSMidX(cocoa_r), NSMidY(cocoa_r));
    NSScreen *chosen = nil;
    for (NSScreen *s in screens) {
        if (NSPointInRect(center, s.frame)) { chosen = s; break; }
    }
    if (!chosen) {
        for (NSScreen *s in screens) {
            if (NSIntersectsRect(cocoa_r, s.frame)) { chosen = s; break; }
        }
    }
    if (!chosen) chosen = screens[0];
    if (out_display_id) {
        NSNumber *num = chosen.deviceDescription[@"NSScreenNumber"];
        *out_display_id = num ? num.unsignedIntValue : 0;
    }
    return chosen;
}

static void lane_bind_display_link(CuaLane *lane, uint32_t idx, CGRect target_cg_rect) {
    if (!lane) return;
    uint32_t disp_id = 0;
    NSScreen *scr = screen_for_cg_rect(target_cg_rect, &disp_id);
    if (!scr) return;
    if (lane.trackLink && lane.trackDisplayId == disp_id) return;
    if (lane.trackLink) {
        [lane.trackLink invalidate];
        lane.trackLink = nil;
    }
    if (!lane.trackProxy) {
        CuaTrackProxy *proxy = [CuaTrackProxy new];
        proxy.idx = idx;
        lane.trackProxy = proxy;
    }
    // Bind CADisplayLink to NSScreen (not NSWindow) so hardware vsync ticks keep firing
    // even when the overlay panel is ordered out on Space switch or offscreen!
    CADisplayLink *dl = [scr displayLinkWithTarget:lane.trackProxy selector:@selector(onTrackTick:)];
    if (!dl) return;
    lane.trackLink = dl;
    lane.trackDisplayId = disp_id;
    lane.trackRateTier = 0;
    lane_update_track_rate(lane, lane->_trackState.mode, true);
    [dl addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

static void lane_start_tracking(CuaLane *lane, uint32_t idx) {
    if (!lane || lane.targetWid == 0) {
        lane_stop_tracking(lane);
        return;
    }
    lane_bind_display_link(lane, idx, lane.targetFrame);
    if (!lane.wsObservers) {
        NSNotificationCenter *wc = [[NSWorkspace sharedWorkspace] notificationCenter];
        NSOperationQueue *mq = [NSOperationQueue mainQueue];
        id o1 = [wc addObserverForName:NSWorkspaceDidActivateApplicationNotification object:nil queue:mq usingBlock:^(NSNotification *n) {
            (void)n;
            lane_sync_target_ex(idx, true, true);
        }];
        id o2 = [wc addObserverForName:NSWorkspaceActiveSpaceDidChangeNotification object:nil queue:mq usingBlock:^(NSNotification *n) {
            (void)n;
            lane_sync_target_ex(idx, true, true);
        }];
        id o3 = [wc addObserverForName:NSWorkspaceDidHideApplicationNotification object:nil queue:mq usingBlock:^(NSNotification *n) {
            (void)n;
            lane_sync_target_ex(idx, true, false);
        }];
        id o4 = [wc addObserverForName:NSWorkspaceDidUnhideApplicationNotification object:nil queue:mq usingBlock:^(NSNotification *n) {
            (void)n;
            lane_sync_target_ex(idx, true, true);
        }];
        lane.wsObservers = @[o1, o2, o3, o4];
    }
    lane_start_ax_observer(lane, idx, lane.targetPid);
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

    if (ev->target_w > 0.001f && ev->target_h > 0.001f) {
        CGRect r = flip_rect(CGRectMake(ev->target_x * size.width, ev->target_y * size.height,
                                        ev->target_w * size.width, ev->target_h * size.height), size.height);
        CGRect box = CGRectInset(r, -2.5, -2.5);
        CGPathRef rp = CGPathCreateWithRoundedRect(box, 5.5, 5.5, NULL);
        lane.outline.path = rp;
        CGPathRelease(rp);
        CABasicAnimation *fd = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fd.fromValue = @0.92; fd.toValue = @0; fd.duration = 0.85;
        fd.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn];
        [lane.outline addAnimation:fd forKey:@"outline"];

        if (ev->action_callout[0]) {
            NSString *cs = [NSString stringWithUTF8String:ev->action_callout];
            if (cs.length > 0) {
                NSDictionary *attrs = @{NSFontAttributeName: [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium]};
                CGFloat cw = fmin(168.0, ceil([cs sizeWithAttributes:attrs].width) + 14.0);
                CGFloat ch = 20.0;
                CGFloat cx = fmax(6.0, fmin(size.width - cw - 6.0, box.origin.x));
                CGFloat cy = CGRectGetMaxY(box) + 5.0; // above target in y-up space
                if (cy + ch + 4.0 > size.height) cy = fmax(6.0, box.origin.y - ch - 5.0);
                lane.callout.frame = CGRectMake(cx, cy, cw, ch);
                lane.calloutText.frame = CGRectMake(7.0, 2.5, cw - 14.0, 15.0);
                lane.calloutText.string = cs;
                lane.callout.hidden = NO;
                CABasicAnimation *cfd = [CABasicAnimation animationWithKeyPath:@"opacity"];
                cfd.fromValue = @0.96; cfd.toValue = @0; cfd.duration = 0.90;
                cfd.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn];
                [lane.callout addAnimation:cfd forKey:@"calloutFade"];
            }
        } else {
            lane.callout.hidden = YES;
        }
    } else {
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
    int32_t target_pid = 0;
    int32_t target_layer = (int32_t)NSNormalWindowLevel;
    if (ev.window_id != 0 && !target_window_state_full(ev.window_id, &frame, &target_onscreen, &target_pid, &target_layer)) return;
    if (frame.size.width < 8 || frame.size.height < 8) return;

    CuaLane *lane = g_lanes[idx];
    bool fresh = lane == nil;
    bool same_target = (!fresh && lane.targetWid == ev.window_id && ev.window_id != 0);
    bool dragging_same = (same_target && lane->_trackState.mode == CUA_TRACK_DRAGGING);

    if (fresh) {
        lane = lane_create(frame, idx);
        g_lanes[idx] = lane;
    }
    lane.leaving = NO;
    lane.targetWid = ev.window_id;
    lane.targetPid = target_pid;
    lane.targetLayer = target_layer;
    lane.lastFullQuerySec = CACurrentMediaTime();

    if (!dragging_same) {
        lane_snap_geometry(lane, frame);
    }

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    lane_set_style(lane, ev.rgba, ev.agent_label);
    if (!dragging_same) {
        [lane.root removeAnimationForKey:@"dragFade"];
        lane.root.opacity = 1.0f;
    }
    [CATransaction commit];

    NSAppearanceName look = [NSApp.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
    [lane.rim setColor:ev.rgba dark:[look isEqualToString:NSAppearanceNameDarkAqua]];
    if (!dragging_same) {
        [lane.rim layoutForSize:frame.size scale:lane.panel.backingScaleFactor];
    }

    if (ev.window_id != 0) {
        if (!same_target) {
            CuaTrackRect tr = { frame.origin.x, frame.origin.y, frame.size.width, frame.size.height };
            cua_track_state_init(&lane->_trackState, tr, target_onscreen, lane.lastFullQuerySec);
        }
        if (target_onscreen) {
            if (!dragging_same) {
                [lane.rim setSuspended:false];
                lane_reassert_z_order(lane, !same_target || !lane.shown);
            }
        } else {
            // Target lives on another macOS Desktop (Space) or is minimized: never flash a
            // ghost border on the user's active Desktop; tracking will show it if they switch.
            [lane.rim setSuspended:true];
            [lane.panel orderOut:nil];
            lane.shown = NO;
        }
        lane_start_tracking(lane, idx);
    } else {
        lane_stop_tracking(lane);
        CuaTrackRect tr = { frame.origin.x, frame.origin.y, frame.size.width, frame.size.height };
        cua_track_state_init(&lane->_trackState, tr, true, lane.lastFullQuerySec);
        [lane.rim setSuspended:false];
        [lane.panel orderFrontRegardless];
        lane.shown = YES;
    }

    bool reduce = [[NSWorkspace sharedWorkspace] accessibilityDisplayShouldReduceMotion];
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
            if (p.windowNumber > 0) (void)cua_sl_order_window_above((uint32_t)p.windowNumber, window_id);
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
        NSRect pf = p.frame;
        json = [NSString stringWithFormat:
            @"{\"exists\":true,\"visible\":%s,\"key\":%s,\"can_key\":%s,\"can_main\":%s,"
             "\"nonactivating\":%s,\"ignores_mouse\":%s,\"sharing_none\":%s,\"in_cycle\":%s,"
             "\"transient\":%s,\"level\":%ld,\"app_active\":%s,\"policy\":%ld,\"rim\":%s,\"rim_animating\":%s,"
             "\"track_mode\":%d,\"root_opacity\":%.3f,\"display_link\":%s,\"ax_observer\":%s,"
             "\"win_id\":%ld,\"frame_x\":%.1f,\"frame_y\":%.1f,\"frame_w\":%.1f,\"frame_h\":%.1f}",
            p.isVisible ? "true" : "false", p.isKeyWindow ? "true" : "false",
            p.canBecomeKeyWindow ? "true" : "false", p.canBecomeMainWindow ? "true" : "false",
            nonact ? "true" : "false", p.ignoresMouseEvents ? "true" : "false",
            p.sharingType == NSWindowSharingNone ? "true" : "false", in_cycle ? "true" : "false",
            transient ? "true" : "false",
            (long)p.level, app_active ? "true" : "false", policy,
            lane.rim ? "true" : "false", [lane.rim animating] ? "true" : "false",
            (int)lane->_trackState.mode, (double)lane.root.opacity,
            lane.trackLink != nil ? "true" : "false", lane->_axObserver != NULL ? "true" : "false",
            (long)p.windowNumber, (double)pf.origin.x, (double)pf.origin.y,
            (double)pf.size.width, (double)pf.size.height];
    });
    const char *u = json.UTF8String ?: "";
    strlcpy(out, u, (size_t)cap);
    return (int32_t)strlen(out);
}

void cua_hal_overlay_track_init(CuaTrackState *st, double x, double y, double w, double h, bool onscreen, double now_sec) {
    CuaTrackRect r = { x, y, w, h };
    cua_track_state_init(st, r, onscreen, now_sec);
}

CuaTrackAction cua_hal_overlay_track_step(
    CuaTrackState *st, double now_sec, bool exists, bool onscreen,
    double x, double y, double w, double h, bool mouse_down, bool reduce_motion
) {
    CuaTrackRect r = { x, y, w, h };
    return cua_track_step(st, now_sec, exists, onscreen, r, mouse_down, reduce_motion);
}

static CGRect cocoa_to_cg(NSRect r) {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    CGFloat primary_h = screens.count > 0 ? screens[0].frame.size.height : 900.0;
    return CGRectMake(r.origin.x, primary_h - (r.origin.y + r.size.height), r.size.width, r.size.height);
}

static void check_z_between(uint32_t target_wid, uint32_t overlay_wid, uint32_t front_wid,
                            bool *out_above_target, bool *out_below_front) {
    *out_above_target = false;
    *out_below_front = false;
    if (target_wid == 0 || overlay_wid == 0 || front_wid == 0) return;
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenAboveWindow, (CGWindowID)target_wid);
    if (!list) return;
    CFIndex n = CFArrayGetCount(list);
    CFIndex ov_idx = -1, fr_idx = -1;
    for (CFIndex i = 0; i < n; i++) {
        NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, i);
        if ([info[(id)kCGWindowLayer] intValue] != 0) continue;
        uint32_t w = [info[(id)kCGWindowNumber] unsignedIntValue];
        if (w == overlay_wid && ov_idx < 0) ov_idx = i;
        if (w == front_wid && fr_idx < 0) fr_idx = i;
    }
    CFRelease(list);
    *out_above_target = (ov_idx >= 0) && window_is_directly_above(overlay_wid, target_wid, 0);
    *out_below_front  = (ov_idx >= 0 && fr_idx >= 0 && fr_idx < ov_idx);
}

// Live offscreen macOS WindowServer integration selftest for window tracking:
// verifies frame sync, relative z-order (strictly above target and strictly below an occluding
// foreground window), zero-lag programmatic move/resize via CADisplayLink, auto-hide on orderOut,
// clean reattach, auto-close on destroy, Metal GPU release, and zero focus steal.
int32_t cua_hal_overlay_selftest_track(char *out, int32_t cap) {
    if (!out || cap <= 0) return 0;
    out[0] = 0;
    if (!atomic_load(&g_loop_running) || [NSThread isMainThread]) {
        strlcpy(out, "{\"error\":\"must run on worker thread while overlay loop is running\"}", (size_t)cap);
        return (int32_t)strlen(out);
    }

    const uint32_t kSlot = 4;
    const CGRect kInitRect  = CGRectMake(-24000, -24000, 520, 340);
    const CGRect kMovedRect = CGRectMake(-23760, -23880, 640, 420);
    const CGRect kRetRect   = CGRectMake(-23700, -23820, 640, 420);

    int32_t front_before = cua_hal_frontmost_pid();
    __block CuaLanePanel *targetWin = nil;
    __block CuaLanePanel *frontWin  = nil;
    __block uint32_t target_wid = 0;
    __block uint32_t front_wid  = 0;

    run_on_main_sync(^{
        @autoreleasepool {
            if (!ensure_accessory_app()) return;
            targetWin = [[CuaLanePanel alloc] initWithContentRect:cg_to_cocoa(kInitRect)
                                                        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                          backing:NSBackingStoreBuffered
                                                            defer:NO];
            targetWin.level = NSNormalWindowLevel;
            targetWin.hidesOnDeactivate = NO;
            targetWin.releasedWhenClosed = NO;
            targetWin.ignoresMouseEvents = YES;
            targetWin.animationBehavior = NSWindowAnimationBehaviorNone;
            [targetWin setFrame:cg_to_cocoa(kInitRect) display:NO animate:NO];
            [targetWin orderFrontRegardless];
            target_wid = targetWin.windowNumber > 0 ? (uint32_t)targetWin.windowNumber : 0;

            frontWin = [[CuaLanePanel alloc] initWithContentRect:cg_to_cocoa(kInitRect)
                                                       styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                         backing:NSBackingStoreBuffered
                                                           defer:NO];
            frontWin.level = NSNormalWindowLevel;
            frontWin.hidesOnDeactivate = NO;
            frontWin.releasedWhenClosed = NO;
            frontWin.ignoresMouseEvents = YES;
            frontWin.animationBehavior = NSWindowAnimationBehaviorNone;
            [frontWin setFrame:cg_to_cocoa(kInitRect) display:NO animate:NO];
            if (target_wid > 0) {
                [frontWin orderWindow:NSWindowAbove relativeTo:(NSInteger)target_wid];
            } else {
                [frontWin orderFrontRegardless];
            }
            front_wid = frontWin.windowNumber > 0 ? (uint32_t)frontWin.windowNumber : 0;
        }
    });

    if (target_wid == 0 || front_wid == 0) {
        strlcpy(out, "{\"error\":\"failed to create offscreen fixture windows\"}", (size_t)cap);
        return (int32_t)strlen(out);
    }

    // 1. Attach overlay to target_wid (which sits strictly behind front_wid).
    CuaCursorOverlayEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.agent_slot = kSlot;
    ev.kind = CUA_MOTION_CLICK;
    ev.window_id = target_wid;
    ev.norm_x = 0.5f;
    ev.norm_y = 0.5f;
    ev.rgba = 0x4F8FFAFF;
    cua_hal_cursor_overlay(&ev);
    usleep(120 * 1000);

    __block bool init_ok = false, init_dl = false, init_above = false, init_below = false;
    __block long init_level = -1;
    __block CGRect init_ov_cg = CGRectZero;
    run_on_main_sync(^{
        CuaLane *l = g_lanes[kSlot];
        if (!l) return;
        init_ok = l.panel.isVisible && l.shown;
        init_dl = (l.trackLink != nil);
        init_level = (long)l.panel.level;
        init_ov_cg = cocoa_to_cg(l.panel.frame);
        uint32_t ov_wid = l.panel.windowNumber > 0 ? (uint32_t)l.panel.windowNumber : 0;
        check_z_between(target_wid, ov_wid, front_wid, &init_above, &init_below);
    });

    // 2. Programmatically move & resize targetWin (NO new overlay event sent!).
    //    CADisplayLink must sync the overlay to kMovedRect within 60ms with zero lag.
    run_on_main_sync(^{
        [targetWin setFrame:cg_to_cocoa(kMovedRect) display:NO animate:NO];
    });
    usleep(60 * 1000);

    __block CGRect moved_ov_cg = CGRectZero;
    __block bool moved_above = false, moved_below = false;
    run_on_main_sync(^{
        CuaLane *l = g_lanes[kSlot];
        if (!l) return;
        moved_ov_cg = cocoa_to_cg(l.panel.frame);
        uint32_t ov_wid = l.panel.windowNumber > 0 ? (uint32_t)l.panel.windowNumber : 0;
        check_z_between(target_wid, ov_wid, front_wid, &moved_above, &moved_below);
    });

    // 3. Hide targetWin (simulates minimize / Space switch / app hide).
    run_on_main_sync(^{
        [targetWin orderOut:nil];
    });
    usleep(120 * 1000);

    __block bool hidden_visible = true, hidden_rim_anim = true;
    __block int hidden_mode = -1;
    run_on_main_sync(^{
        CuaLane *l = g_lanes[kSlot];
        if (!l) return;
        hidden_visible = l.panel.isVisible || l.shown;
        hidden_rim_anim = [l.rim animating];
        hidden_mode = (int)l->_trackState.mode;
    });

    // 4. Bring targetWin back onscreen below frontWin at a new frame; overlay must reattach cleanly.
    run_on_main_sync(^{
        [targetWin setFrame:cg_to_cocoa(kRetRect) display:NO animate:NO];
        [targetWin orderWindow:NSWindowBelow relativeTo:(NSInteger)front_wid];
    });
    usleep(350 * 1000);

    __block bool ret_visible = false, ret_above = false, ret_below = false;
    __block int ret_mode = -1;
    __block CGRect ret_ov_cg = CGRectZero;
    run_on_main_sync(^{
        CuaLane *l = g_lanes[kSlot];
        if (!l) return;
        ret_visible = l.panel.isVisible && l.shown;
        ret_mode = (int)l->_trackState.mode;
        ret_ov_cg = cocoa_to_cg(l.panel.frame);
        uint32_t ov_wid = l.panel.windowNumber > 0 ? (uint32_t)l.panel.windowNumber : 0;
        check_z_between(target_wid, ov_wid, front_wid, &ret_above, &ret_below);
    });

    // 5. Destroy targetWin; overlay lane must auto-close and release Metal GPU resources.
    run_on_main_sync(^{
        @autoreleasepool {
            [targetWin orderOut:nil];
            [targetWin close];
            targetWin = nil;
        }
    });
    // Wait up to 600ms for autorelease + tracking loop to observe target destruction and close.
    int32_t closed_count = -1;
    for (int i = 0; i < 12; i++) {
        usleep(50 * 1000);
        closed_count = cua_hal_overlay_window_count();
        if (closed_count == 0) break;
    }
    bool rim_gpu_after = cua_hal_rim_gpu_alive();

    run_on_main_sync(^{
        @autoreleasepool {
            [frontWin orderOut:nil];
            [frontWin close];
            frontWin = nil;
            if (g_lanes[kSlot]) lane_close(kSlot);
        }
    });
    int32_t front_after = cua_hal_frontmost_pid();

    bool init_frame_ok = fabs(init_ov_cg.origin.x - kInitRect.origin.x) <= 1.0 &&
                         fabs(init_ov_cg.origin.y - kInitRect.origin.y) <= 1.0 &&
                         fabs(init_ov_cg.size.width - kInitRect.size.width) <= 1.0 &&
                         fabs(init_ov_cg.size.height - kInitRect.size.height) <= 1.0;
    bool moved_frame_ok = fabs(moved_ov_cg.origin.x - kMovedRect.origin.x) <= 1.0 &&
                          fabs(moved_ov_cg.origin.y - kMovedRect.origin.y) <= 1.0 &&
                          fabs(moved_ov_cg.size.width - kMovedRect.size.width) <= 1.0 &&
                          fabs(moved_ov_cg.size.height - kMovedRect.size.height) <= 1.0;
    bool ret_frame_ok = fabs(ret_ov_cg.origin.x - kRetRect.origin.x) <= 1.0 &&
                        fabs(ret_ov_cg.origin.y - kRetRect.origin.y) <= 1.0 &&
                        fabs(ret_ov_cg.size.width - kRetRect.size.width) <= 1.0 &&
                        fabs(ret_ov_cg.size.height - kRetRect.size.height) <= 1.0;

    NSString *json = [NSString stringWithFormat:
        @"{\"init_ok\":%s,\"display_link\":%s,\"level\":%ld,"
         "\"init_frame_ok\":%s,\"init_above_target\":%s,\"init_below_front\":%s,"
         "\"moved_frame_ok\":%s,\"moved_above_target\":%s,\"moved_below_front\":%s,"
         "\"hidden_visible\":%s,\"hidden_mode\":%d,\"hidden_rim_animating\":%s,"
         "\"ret_visible\":%s,\"ret_mode\":%d,\"ret_frame_ok\":%s,\"ret_above_target\":%s,\"ret_below_front\":%s,"
         "\"closed_count\":%d,\"rim_gpu_after\":%s,"
         "\"front_before\":%d,\"front_after\":%d}",
        init_ok ? "true" : "false", init_dl ? "true" : "false", init_level,
        init_frame_ok ? "true" : "false", init_above ? "true" : "false", init_below ? "true" : "false",
        moved_frame_ok ? "true" : "false", moved_above ? "true" : "false", moved_below ? "true" : "false",
        hidden_visible ? "true" : "false", hidden_mode, hidden_rim_anim ? "true" : "false",
        ret_visible ? "true" : "false", ret_mode, ret_frame_ok ? "true" : "false", ret_above ? "true" : "false", ret_below ? "true" : "false",
        closed_count, rim_gpu_after ? "true" : "false",
        front_before, front_after];
    const char *u2 = json.UTF8String ?: "";
    strlcpy(out, u2, (size_t)cap);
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
