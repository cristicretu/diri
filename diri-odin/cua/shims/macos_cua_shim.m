#import <ApplicationServices/ApplicationServices.h>
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <Vision/Vision.h>
#import <mach/mach.h>

#include "cua_shims.h"
#include <math.h>
#include <string.h>

// ── String Copy Helpers ──────────────────────────────────────────────────────

static void copy_cstr(char *dst, size_t cap, NSString *src) {
    if (!dst || cap == 0) return;
    dst[0] = '\0';
    if (!src) return;
    const char *utf8 = [src UTF8String];
    if (!utf8) return;
    strlcpy(dst, utf8, cap);
}

static bool cua_window_bounds(uint32_t window_id, CGRect *out_rect) {
    if (!out_rect) return false;
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionIncludingWindow,
        (CGWindowID)window_id
    );
    if (!list) return false;
    bool found = false;
    if (CFArrayGetCount(list) > 0) {
        NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, 0);
        NSDictionary *b = info[(id)kCGWindowBounds];
        if (b && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)b, out_rect)) {
            found = true;
        }
    }
    CFRelease(list);
    return found;
}

// ── Permissions & Process Memory ─────────────────────────────────────────────

CuaPermissions cua_hal_check_permissions(void) {
    CuaPermissions p;
    p.accessibility = AXIsProcessTrusted();
    p.screen_recording = CGPreflightScreenCaptureAccess();
    return p;
}

uint64_t cua_hal_process_rss_bytes(void) {
    task_vm_info_data_t vm;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count) == KERN_SUCCESS) {
        return (uint64_t)vm.phys_footprint;
    }
    struct mach_task_basic_info basic;
    mach_msg_type_number_t bcount = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&basic, &bcount) == KERN_SUCCESS) {
        return (uint64_t)basic.resident_size;
    }
    return 0;
}

// ── Window Discovery (macOS Apps, TikTok, iPhone Mirroring) ──────────────────

int32_t cua_hal_list_windows(CuaWindowInfo *out, int32_t cap) {
    if (!out || cap <= 0) return 0;
    @autoreleasepool {
        CFArrayRef list = CGWindowListCopyWindowInfo(
            kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements,
            kCGNullWindowID
        );
        if (!list) return 0;

        int32_t count = 0;
        CFIndex n = CFArrayGetCount(list);
        for (CFIndex i = 0; i < n && count < cap; i++) {
            NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, i);
            int layer = [info[(id)kCGWindowLayer] intValue];
            if (layer != 0) continue; // Normal application windows only

            CGRect bounds = CGRectZero;
            NSDictionary *bdict = info[(id)kCGWindowBounds];
            if (!bdict || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bdict, &bounds)) {
                continue;
            }
            if (bounds.size.width < 80 || bounds.size.height < 80) continue;

            uint32_t wid = [info[(id)kCGWindowNumber] unsignedIntValue];
            int32_t pid = [info[(id)kCGWindowOwnerPID] intValue];
            NSString *owner = info[(id)kCGWindowOwnerName] ?: @"";
            NSString *title = info[(id)kCGWindowName] ?: @"";
            bool onscreen = [info[(id)kCGWindowIsOnscreen] boolValue];

            NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
            NSString *bundle = app.bundleIdentifier ?: @"";

            // Skip invisible system helpers with no title unless it's iPhone Mirroring
            bool is_mirror = [bundle isEqualToString:@"com.apple.ScreenContinuity"] ||
                             [owner isEqualToString:@"iPhone Mirroring"];
            if (!is_mirror && !onscreen && title.length == 0) continue;

            CuaWindowInfo *w = &out[count++];
            memset(w, 0, sizeof(*w));
            w->window_id = wid;
            w->pid = pid;
            w->x = (float)bounds.origin.x;
            w->y = (float)bounds.origin.y;
            w->w = (float)bounds.size.width;
            w->h = (float)bounds.size.height;
            w->is_onscreen = onscreen;
            w->is_iphone_mirror = is_mirror;
            copy_cstr(w->app_name, sizeof(w->app_name), owner);
            copy_cstr(w->title, sizeof(w->title), title.length > 0 ? title : owner);
            copy_cstr(w->bundle_id, sizeof(w->bundle_id), bundle);
        }
        CFRelease(list);
        return count;
    }
}

// ── Bounded AX Element Cache (Zero-Leak Background AX Actions) ───────────────

#define CUA_AX_CACHE_CAP 512
#define CUA_AX_EPHEMERAL_BIT (1ULL << 61)

typedef struct {
    uint64_t       token;
    int32_t        pid;
    AXUIElementRef elem;
} CuaAxCacheEntry;

static CuaAxCacheEntry g_ax_cache[CUA_AX_CACHE_CAP];
static uint32_t        g_ax_cache_cursor = 0;
static uint64_t        g_ax_next_token = 1;

static uint64_t ax_cache_store(int32_t pid, AXUIElementRef elem) {
    uint32_t idx = g_ax_cache_cursor++ % CUA_AX_CACHE_CAP;
    if (g_ax_cache[idx].elem) {
        CFRelease(g_ax_cache[idx].elem);
        g_ax_cache[idx].elem = NULL;
    }
    CFRetain(elem);
    // Bit 61 marks the id as a per-read token: it changes on every read, so
    // diffs must not use it as node identity (see node_identity_key).
    uint64_t tok = (g_ax_next_token++) | CUA_AX_EPHEMERAL_BIT;
    g_ax_cache[idx].token = tok;
    g_ax_cache[idx].pid = pid;
    g_ax_cache[idx].elem = elem;
    return tok;
}

static AXUIElementRef ax_cache_lookup(int32_t pid, uint64_t token) {
    for (uint32_t i = 0; i < CUA_AX_CACHE_CAP; i++) {
        if (g_ax_cache[i].token == token && g_ax_cache[i].pid == pid && g_ax_cache[i].elem) {
            return g_ax_cache[i].elem;
        }
    }
    return NULL;
}

static NSString *ax_copy_string(AXUIElementRef el, CFStringRef attr) {
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &val) != kAXErrorSuccess || !val) {
        return nil;
    }
    NSString *out = nil;
    if (CFGetTypeID(val) == CFStringGetTypeID()) {
        out = [(__bridge NSString *)val copy];
    } else if (CFGetTypeID(val) == CFNumberGetTypeID()) {
        out = [(__bridge NSNumber *)val stringValue];
    }
    CFRelease(val);
    return out;
}

static bool ax_copy_bool(AXUIElementRef el, CFStringRef attr, bool def_val) {
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &val) != kAXErrorSuccess || !val) {
        return def_val;
    }
    bool res = def_val;
    if (CFGetTypeID(val) == CFBooleanGetTypeID()) {
        res = CFBooleanGetValue((CFBooleanRef)val);
    }
    CFRelease(val);
    return res;
}

static bool ax_copy_rect(AXUIElementRef el, CGRect *out_rect) {
    CFTypeRef pos_ref = NULL;
    CFTypeRef size_ref = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXPositionAttribute, &pos_ref) != kAXErrorSuccess || !pos_ref) {
        return false;
    }
    if (AXUIElementCopyAttributeValue(el, kAXSizeAttribute, &size_ref) != kAXErrorSuccess || !size_ref) {
        CFRelease(pos_ref);
        return false;
    }
    CGPoint pt = CGPointZero;
    CGSize sz = CGSizeZero;
    bool ok = AXValueGetValue((AXValueRef)pos_ref, kAXValueTypeCGPoint, &pt) &&
              AXValueGetValue((AXValueRef)size_ref, kAXValueTypeCGSize, &sz);
    CFRelease(pos_ref);
    CFRelease(size_ref);
    if (ok) {
        *out_rect = CGRectMake(pt.x, pt.y, sz.width, sz.height);
    }
    return ok;
}

static uint8_t map_ax_role(NSString *role) {
    if (!role) return CUA_ROLE_GENERIC;
    if ([role isEqualToString:@"AXButton"] || [role isEqualToString:@"AXPopUpButton"]) return CUA_ROLE_BUTTON;
    if ([role isEqualToString:@"AXLink"]) return CUA_ROLE_LINK;
    if ([role isEqualToString:@"AXTextField"] || [role isEqualToString:@"AXTextArea"] || [role isEqualToString:@"AXSearchField"]) return CUA_ROLE_TEXT_FIELD;
    if ([role isEqualToString:@"AXCheckBox"] || [role isEqualToString:@"AXRadioButton"]) return CUA_ROLE_CHECKBOX;
    if ([role isEqualToString:@"AXComboBox"] || [role isEqualToString:@"AXMenuButton"]) return CUA_ROLE_SELECT;
    if ([role isEqualToString:@"AXTab"]) return CUA_ROLE_TAB;
    if ([role isEqualToString:@"AXMenuItem"]) return CUA_ROLE_MENU_ITEM;
    if ([role isEqualToString:@"AXImage"]) return CUA_ROLE_IMAGE;
    if ([role isEqualToString:@"AXStaticText"]) return CUA_ROLE_STATIC_TEXT;
    if ([role isEqualToString:@"AXScrollArea"]) return CUA_ROLE_SCROLL_AREA;
    return CUA_ROLE_GENERIC;
}

typedef struct {
    int32_t     pid;
    AXUIElementRef skip; // subtree already walked (the web area)
    CGRect      win_rect;
    CuaRawNode *out;
    int32_t     cap;
    int32_t     count;
    int32_t     max_depth;
    double      deadline_sec;
} AxWalkCtx;

static void ax_walk_node(AxWalkCtx *ctx, AXUIElementRef el, int32_t depth, uint16_t parent_idx) {
    if (!el || ctx->count >= ctx->cap || depth > ctx->max_depth) return;
    if (CACurrentMediaTime() > ctx->deadline_sec) return;
    if (ctx->skip && CFEqual(el, ctx->skip)) return;

    NSString *role_s = ax_copy_string(el, kAXRoleAttribute);
    uint8_t role = map_ax_role(role_s);
    NSString *title = ax_copy_string(el, kAXTitleAttribute);
    NSString *desc = ax_copy_string(el, kAXDescriptionAttribute);
    NSString *val = ax_copy_string(el, kAXValueAttribute);
    NSString *label = (title.length > 0) ? title : (desc.length > 0 ? desc : @"");

    bool interesting = (role != CUA_ROLE_GENERIC) || (label.length > 0) || (val.length > 0);
    uint16_t my_idx = parent_idx;
    if (interesting && ctx->count < ctx->cap) {
        CGRect r = CGRectZero;
        ax_copy_rect(el, &r);
        float vw = (ctx->win_rect.size.width > 1.0f) ? (float)ctx->win_rect.size.width : 1280.0f;
        float vh = (ctx->win_rect.size.height > 1.0f) ? (float)ctx->win_rect.size.height : 800.0f;

        CuaRawNode *node = &ctx->out[ctx->count];
        memset(node, 0, sizeof(*node));
        node->native_id = ax_cache_store(ctx->pid, el);
        node->parent_idx = parent_idx;
        node->role = role;
        uint8_t flags = 0;
        if (ax_copy_bool(el, kAXEnabledAttribute, true)) flags |= CUA_FLAG_ENABLED;
        if (ax_copy_bool(el, kAXFocusedAttribute, false)) flags |= CUA_FLAG_FOCUSED;
        if (role == CUA_ROLE_TEXT_FIELD) flags |= (CUA_FLAG_EDITABLE | CUA_FLAG_FOCUSABLE);
        if (role == CUA_ROLE_BUTTON || role == CUA_ROLE_LINK || role == CUA_ROLE_CHECKBOX || role == CUA_ROLE_SELECT) {
            flags |= CUA_FLAG_FOCUSABLE;
        }
        node->flags = flags;
        node->x = fmaxf(0.0f, fminf(1.0f, (float)(r.origin.x - ctx->win_rect.origin.x) / vw));
        node->y = fmaxf(0.0f, fminf(1.0f, (float)(r.origin.y - ctx->win_rect.origin.y) / vh));
        node->w = fmaxf(0.0f, fminf(1.0f, (float)r.size.width / vw));
        node->h = fmaxf(0.0f, fminf(1.0f, (float)r.size.height / vh));
        copy_cstr(node->label, sizeof(node->label), label);
        copy_cstr(node->value, sizeof(node->value), val);
        my_idx = (uint16_t)(ctx->count + 1);
        ctx->count++;
    }

    CFTypeRef children_ref = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &children_ref) == kAXErrorSuccess && children_ref) {
        if (CFGetTypeID(children_ref) == CFArrayGetTypeID()) {
            CFArrayRef arr = (CFArrayRef)children_ref;
            CFIndex cn = CFArrayGetCount(arr);
            for (CFIndex i = 0; i < cn && ctx->count < ctx->cap; i++) {
                if (CACurrentMediaTime() > ctx->deadline_sec) break;
                AXUIElementRef child = (AXUIElementRef)CFArrayGetValueAtIndex(arr, i);
                ax_walk_node(ctx, child, depth + 1, my_idx);
            }
        }
        CFRelease(children_ref);
    }
}

// Chromium and Electron build their web accessibility tree only for clients
// they recognise (VoiceOver). AXManualAccessibility asks for the full tree
// without the side effects of AXEnhancedUserInterface, which is the fallback
// for builds that do not know the first attribute. The tree arrives
// asynchronously, so the first read after enabling waits briefly.
#define CUA_AX_ENABLED_CAP 32
static int32_t g_ax_enabled_pids[CUA_AX_ENABLED_CAP];
static uint32_t g_ax_enabled_next = 0;

static void cua_ax_enable_web_tree(AXUIElementRef app, int32_t pid) {
    for (uint32_t i = 0; i < CUA_AX_ENABLED_CAP; i++) {
        if (g_ax_enabled_pids[i] == pid) return;
    }
    g_ax_enabled_pids[g_ax_enabled_next++ % CUA_AX_ENABLED_CAP] = pid;
    AXError err = AXUIElementSetAttributeValue(app, CFSTR("AXManualAccessibility"), kCFBooleanTrue);
    if (err != kAXErrorSuccess) {
        NSRunningApplication *ra = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        NSString *bid = [ra.bundleIdentifier lowercaseString] ?: @"";
        // Only browsers: enhanced UI changes window behaviour in other apps.
        if ([bid containsString:@"chrom"] || [bid containsString:@"helium"] || [bid containsString:@"brave"] ||
            [bid containsString:@"edge"] || [bid containsString:@"vivaldi"] || [bid containsString:@"arc"]) {
            err = AXUIElementSetAttributeValue(app, CFSTR("AXEnhancedUserInterface"), kCFBooleanTrue);
        }
    }
    if (err == kAXErrorSuccess) usleep(250 * 1000);
}

// Finds the first AXWebArea under `el` (depth-limited, role + children only).
static AXUIElementRef ax_find_web_area(AXUIElementRef el, int depth, double deadline) {
    if (!el || depth > 24 || CACurrentMediaTime() > deadline) return NULL;
    CFTypeRef role = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXRoleAttribute, &role) == kAXErrorSuccess && role) {
        bool is_web = CFGetTypeID(role) == CFStringGetTypeID() && CFEqual(role, CFSTR("AXWebArea"));
        CFRelease(role);
        if (is_web) {
            CFRetain(el);
            return el;
        }
    }
    CFTypeRef children = NULL;
    AXUIElementRef found = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &children) == kAXErrorSuccess && children) {
        if (CFGetTypeID(children) == CFArrayGetTypeID()) {
            CFArrayRef arr = (CFArrayRef)children;
            for (CFIndex i = 0; i < CFArrayGetCount(arr) && !found; i++) {
                found = ax_find_web_area((AXUIElementRef)CFArrayGetValueAtIndex(arr, i), depth + 1, deadline);
            }
        }
        CFRelease(children);
    }
    return found;
}

int32_t cua_hal_read_ax_tree(
    int32_t pid,
    uint32_t window_id,
    CuaRawNode *out,
    int32_t cap,
    int32_t max_depth,
    int32_t timeout_ms
) {
    if (!out || cap <= 0 || pid <= 0 || !AXIsProcessTrusted()) return 0;
    @autoreleasepool {
        AXUIElementRef app = AXUIElementCreateApplication(pid);
        if (!app) return 0;

        CGRect win_rect = CGRectMake(0, 0, 1280, 800);
        cua_window_bounds(window_id, &win_rect);

        AXUIElementRef root = app;
        CFTypeRef win_ref = NULL;
        if (AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute, &win_ref) == kAXErrorSuccess && win_ref) {
            root = (AXUIElementRef)win_ref;
        } else if (AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute, &win_ref) == kAXErrorSuccess && win_ref) {
            root = (AXUIElementRef)win_ref;
        }

        cua_ax_enable_web_tree(app, pid);

        AxWalkCtx ctx;
        ctx.skip = NULL;
        ctx.pid = pid;
        ctx.win_rect = win_rect;
        ctx.out = out;
        ctx.cap = cap;
        ctx.count = 0;
        ctx.max_depth = (max_depth > 0) ? max_depth : 10;
        ctx.deadline_sec = CACurrentMediaTime() + ((timeout_ms > 0 ? timeout_ms : 150) / 1000.0);

        // Page content first: the browser's tab strip and toolbar would
        // otherwise use up the node budget before the page is reached.
        AXUIElementRef web = ax_find_web_area(root, 0, ctx.deadline_sec);
        if (web) {
            ax_walk_node(&ctx, web, 0, 0);
            ctx.skip = web;
        }
        ax_walk_node(&ctx, root, 0, 0);
        if (web) CFRelease(web);

        if (win_ref) CFRelease(win_ref);
        CFRelease(app);
        return ctx.count;
    }
}

bool cua_hal_ax_press(int32_t pid, uint64_t native_id) {
    AXUIElementRef el = ax_cache_lookup(pid, native_id);
    if (!el) return false;
    return AXUIElementPerformAction(el, kAXPressAction) == kAXErrorSuccess;
}

bool cua_hal_ax_set_value(int32_t pid, uint64_t native_id, const char *value) {
    if (!value) return false;
    AXUIElementRef el = ax_cache_lookup(pid, native_id);
    if (!el) return false;
    @autoreleasepool {
        NSString *ns = [NSString stringWithUTF8String:value];
        if (!ns) return false;
        AXError err = AXUIElementSetAttributeValue(el, kAXValueAttribute, (__bridge CFTypeRef)ns);
        return err == kAXErrorSuccess;
    }
}

// ── ScreenCaptureKit Per-Window Capture + Apple Vision Neural Engine OCR ─────

int32_t cua_ocr_cgimage(CGImageRef img, CuaRawNode *out, int32_t cap) {
    if (!img || !out || cap <= 0) return 0;
    @autoreleasepool {
        __block int32_t count = 0;
        VNRecognizeTextRequest *req = [[VNRecognizeTextRequest alloc] initWithCompletionHandler:^(VNRequest *request, NSError *error) {
            if (error) return;
            for (VNRecognizedTextObservation *obs in request.results) {
                if (count >= cap) break;
                VNRecognizedText *top = [[obs topCandidates:1] firstObject];
                if (!top || top.string.length == 0) continue;

                // Vision boundingBox uses bottom-left origin; flip Y to top-left 0..1
                CGRect bb = obs.boundingBox;
                CuaRawNode *n = &out[count++];
                memset(n, 0, sizeof(*n));
                n->native_id = (uint64_t)(count) | (1ULL << 60);
                n->role = CUA_ROLE_BUTTON; // OCR text regions are clickable targets
                n->flags = CUA_FLAG_ENABLED | CUA_FLAG_OCR_DERIVED;
                n->x = (float)bb.origin.x;
                n->y = (float)(1.0 - bb.origin.y - bb.size.height);
                n->w = (float)bb.size.width;
                n->h = (float)bb.size.height;
                copy_cstr(n->label, sizeof(n->label), top.string);
            }
        }];
        req.recognitionLevel = VNRequestTextRecognitionLevelFast;
        req.usesLanguageCorrection = NO;

        VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:img options:@{}];
        NSError *err = nil;
        [handler performRequests:@[req] error:&err];
        return count;
    }
}

int32_t cua_hal_capture_window_ocr(
    uint32_t window_id,
    int32_t max_w,
    int32_t max_h,
    CuaRawNode *out,
    int32_t cap
) {
    if (!out || cap <= 0 || window_id == 0) return 0;
    if (!CGPreflightScreenCaptureAccess()) return 0;

    @autoreleasepool {
        __block CGImageRef captured = NULL;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);

        [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *content, NSError *error) {
            if (error || !content) {
                dispatch_semaphore_signal(sem);
                return;
            }
            SCWindow *target = nil;
            for (SCWindow *w in content.windows) {
                if (w.windowID == window_id) {
                    target = w;
                    break;
                }
            }
            if (!target) {
                dispatch_semaphore_signal(sem);
                return;
            }
            SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:target];
            SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
            float w = (float)target.frame.size.width;
            float h = (float)target.frame.size.height;
            float mw = (max_w > 0) ? (float)max_w : 1280.0f;
            float mh = (max_h > 0) ? (float)max_h : 900.0f;
            float scale = fminf(1.0f, fminf(mw / fmaxf(w, 1.0f), mh / fmaxf(h, 1.0f)));
            cfg.width = (size_t)fmaxf(64.0f, w * scale);
            cfg.height = (size_t)fmaxf(64.0f, h * scale);
            cfg.showsCursor = NO;

            [SCScreenshotManager captureImageWithFilter:filter
                                          configuration:cfg
                                      completionHandler:^(CGImageRef image, NSError *capErr) {
                if (!capErr && image) {
                    captured = CGImageRetain(image);
                }
                dispatch_semaphore_signal(sem);
            }];
        }];

        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)));
        if (!captured) return 0;

        int32_t count = cua_ocr_cgimage(captured, out, cap);
        CGImageRelease(captured); // Immediately release GPU/bitmap memory!
        return count;
    }
}

// ── Targeted Background Input (CGEventPostToPid) ─────────────────────────────

bool cua_hal_post_mouse(int32_t pid, uint32_t window_id, float norm_x, float norm_y, bool is_right, bool is_double) {
    if (pid <= 0) return false;
    CGRect bounds = CGRectZero;
    if (!cua_window_bounds(window_id, &bounds)) return false;

    CGPoint pt = CGPointMake(
        bounds.origin.x + bounds.size.width * norm_x,
        bounds.origin.y + bounds.size.height * norm_y
    );
    CGEventType down_t = is_right ? kCGEventRightMouseDown : kCGEventLeftMouseDown;
    CGEventType up_t   = is_right ? kCGEventRightMouseUp   : kCGEventLeftMouseUp;
    CGMouseButton btn  = is_right ? kCGMouseButtonRight    : kCGMouseButtonLeft;

    int clicks = is_double ? 2 : 1;
    for (int c = 1; c <= clicks; c++) {
        CGEventRef down = CGEventCreateMouseEvent(NULL, down_t, pt, btn);
        CGEventRef up   = CGEventCreateMouseEvent(NULL, up_t, pt, btn);
        if (!down || !up) {
            if (down) CFRelease(down);
            if (up) CFRelease(up);
            return false;
        }
        CGEventSetIntegerValueField(down, kCGMouseEventClickState, c);
        CGEventSetIntegerValueField(up, kCGMouseEventClickState, c);
        CGEventPostToPid(pid, down);
        CGEventPostToPid(pid, up);
        CFRelease(down);
        CFRelease(up);
    }
    return true;
}

bool cua_hal_post_scroll(int32_t pid, uint32_t window_id, float norm_x, float norm_y, float dx, float dy) {
    if (pid <= 0) return false;
    CGRect bounds = CGRectZero;
    if (!cua_window_bounds(window_id, &bounds)) return false;
    CGPoint pt = CGPointMake(
        bounds.origin.x + bounds.size.width * norm_x,
        bounds.origin.y + bounds.size.height * norm_y
    );
    CGEventRef ev = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2, (int32_t)dy, (int32_t)dx);
    if (!ev) return false;
    CGEventSetLocation(ev, pt);
    CGEventPostToPid(pid, ev);
    CFRelease(ev);
    return true;
}

bool cua_hal_post_key(int32_t pid, uint16_t keycode, uint32_t mods) {
    if (pid <= 0) return false;
    CGEventFlags flags = 0;
    if (mods & 1) flags |= kCGEventFlagMaskShift;
    if (mods & 2) flags |= kCGEventFlagMaskControl;
    if (mods & 4) flags |= kCGEventFlagMaskAlternate;
    if (mods & 8) flags |= kCGEventFlagMaskCommand;

    CGEventRef down = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)keycode, true);
    CGEventRef up   = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)keycode, false);
    if (!down || !up) {
        if (down) CFRelease(down);
        if (up) CFRelease(up);
        return false;
    }
    CGEventSetFlags(down, flags);
    CGEventSetFlags(up, flags);
    CGEventPostToPid(pid, down);
    CGEventPostToPid(pid, up);
    CFRelease(down);
    CFRelease(up);
    return true;
}

bool cua_hal_post_text(int32_t pid, const char *utf8_text) {
    if (pid <= 0 || !utf8_text || !utf8_text[0]) return false;
    @autoreleasepool {
        NSString *s = [NSString stringWithUTF8String:utf8_text];
        if (!s) return false;
        NSUInteger len = s.length;
        for (NSUInteger i = 0; i < len; i++) {
            UniChar ch = [s characterAtIndex:i];
            CGEventRef down = CGEventCreateKeyboardEvent(NULL, 0, true);
            CGEventRef up   = CGEventCreateKeyboardEvent(NULL, 0, false);
            if (down && up) {
                CGEventKeyboardSetUnicodeString(down, 1, &ch);
                CGEventKeyboardSetUnicodeString(up, 1, &ch);
                CGEventPostToPid(pid, down);
                CGEventPostToPid(pid, up);
            }
            if (down) CFRelease(down);
            if (up) CFRelease(up);
        }
        return true;
    }
}

bool cua_hal_post_swipe(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms) {
    if (pid <= 0) return false;
    CGRect bounds = CGRectZero;
    if (!cua_window_bounds(window_id, &bounds)) return false;

    int steps = 10;
    uint32_t step_us = (uint32_t)((duration_ms > 20 ? duration_ms : 160) * 1000 / steps);
    CGPoint p0 = CGPointMake(bounds.origin.x + bounds.size.width * x0, bounds.origin.y + bounds.size.height * y0);
    CGPoint p1 = CGPointMake(bounds.origin.x + bounds.size.width * x1, bounds.origin.y + bounds.size.height * y1);

    CGEventRef down = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDown, p0, kCGMouseButtonLeft);
    if (!down) return false;
    CGEventPostToPid(pid, down);
    CFRelease(down);

    for (int i = 1; i < steps; i++) {
        float t = (float)i / (float)steps;
        // Ease-out cubic for natural swipe momentum
        float e = 1.0f - powf(1.0f - t, 3.0f);
        CGPoint p = CGPointMake(p0.x + (p1.x - p0.x) * e, p0.y + (p1.y - p0.y) * e);
        CGEventRef drag = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDragged, p, kCGMouseButtonLeft);
        if (drag) {
            CGEventPostToPid(pid, drag);
            CFRelease(drag);
        }
        usleep(step_us);
    }

    CGEventRef up = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseUp, p1, kCGMouseButtonLeft);
    if (up) {
        CGEventPostToPid(pid, up);
        CFRelease(up);
    }
    return true;
}

// ── GPU-Composited Agent Cursor Overlay (CALayer + CASpringAnimation, 0% Idle CPU) ─

#define CUA_MAX_OVERLAY_CURSORS 10

@interface CuaCursorNode : NSObject
@property (strong) CALayer      *container;
@property (strong) CAShapeLayer *pointer;
@property (strong) CALayer      *pillBg;
@property (strong) CATextLayer  *pillText;
@property (strong) CAShapeLayer *ripple;
@property (strong) CAShapeLayer *highlight;
@end

@implementation CuaCursorNode
@end

static NSWindow          *g_overlay_win = nil;
static CuaCursorNode     *g_cursors[CUA_MAX_OVERLAY_CURSORS];

static void ensure_overlay_window_on_main(void) {
    if (g_overlay_win) return;
    if (!NSApp) return; // Headless CLI without NSApplication: skip overlay safely
    NSScreen *screen = [NSScreen mainScreen];
    if (!screen) return;

    NSWindow *w = [[NSWindow alloc] initWithContentRect:screen.frame
                                              styleMask:NSWindowStyleMaskBorderless
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    w.opaque = NO;
    w.backgroundColor = [NSColor clearColor];
    w.ignoresMouseEvents = YES; // 100% click-through: never blocks user mouse!
    w.hasShadow = NO;
    w.level = NSScreenSaverWindowLevel;
    w.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                           NSWindowCollectionBehaviorStationary |
                           NSWindowCollectionBehaviorIgnoresCycle;
    w.contentView.wantsLayer = YES;
    w.contentView.layer.masksToBounds = NO;
    [w orderFrontRegardless];
    g_overlay_win = w;
}

static CuaCursorNode *ensure_cursor_slot(uint32_t slot, CGColorRef accent) {
    uint32_t idx = slot % CUA_MAX_OVERLAY_CURSORS;
    if (!g_cursors[idx]) {
        CuaCursorNode *node = [CuaCursorNode new];
        CALayer *root = g_overlay_win.contentView.layer;

        // Target bounding-box highlight (subtle crisp outline)
        CAShapeLayer *hl = [CAShapeLayer layer];
        hl.fillColor = [[NSColor clearColor] CGColor];
        hl.lineWidth = 1.5;
        hl.opacity = 0.0f;
        [root addSublayer:hl];
        node.highlight = hl;

        // Expanding click ripple ring
        CAShapeLayer *rip = [CAShapeLayer layer];
        rip.bounds = CGRectMake(0, 0, 28, 28);
        rip.path = CGPathCreateWithEllipseInRect(rip.bounds, NULL);
        rip.fillColor = [[NSColor clearColor] CGColor];
        rip.lineWidth = 2.0;
        rip.opacity = 0.0f;
        [root addSublayer:rip];
        node.ripple = rip;

        // Pointer + multiplayer pill container
        CALayer *cont = [CALayer layer];
        cont.bounds = CGRectMake(0, 0, 120, 32);
        cont.anchorPoint = CGPointMake(0.0, 1.0); // Top-left hotspot
        cont.opacity = 0.0f;

        // Crisp vector cursor path
        CGMutablePathRef path = CGPathCreateMutable();
        CGPathMoveToPoint(path, NULL, 0, 32);
        CGPathAddLineToPoint(path, NULL, 0, 12);
        CGPathAddLineToPoint(path, NULL, 6, 17);
        CGPathAddLineToPoint(path, NULL, 13, 15);
        CGPathCloseSubpath(path);

        CAShapeLayer *ptr = [CAShapeLayer layer];
        ptr.path = path;
        ptr.strokeColor = [[NSColor whiteColor] CGColor];
        ptr.lineWidth = 1.5;
        ptr.lineJoin = kCALineJoinRound;
        ptr.shadowColor = [[NSColor blackColor] CGColor];
        ptr.shadowOpacity = 0.28f;
        ptr.shadowRadius = 3.0f;
        ptr.shadowOffset = CGSizeMake(0, -1);
        CGPathRelease(path);
        [cont addSublayer:ptr];

        CALayer *pill = [CALayer layer];
        pill.frame = CGRectMake(14, 4, 72, 18);
        pill.cornerRadius = 5.0;
        [cont addSublayer:pill];

        CATextLayer *txt = [CATextLayer layer];
        txt.frame = CGRectMake(5, 2, 62, 14);
        txt.fontSize = 10.5;
        txt.contentsScale = [[NSScreen mainScreen] backingScaleFactor] ?: 2.0;
        txt.foregroundColor = [[NSColor whiteColor] CGColor];
        txt.truncationMode = kCATruncationEnd;
        [pill addSublayer:txt];

        [root addSublayer:cont];
        node.container = cont;
        node.pointer = ptr;
        node.pillBg = pill;
        node.pillText = txt;
        g_cursors[idx] = node;
    }

    CuaCursorNode *node = g_cursors[idx];
    node.pointer.fillColor = accent;
    node.pillBg.backgroundColor = accent;
    node.ripple.strokeColor = accent;
    node.highlight.strokeColor = accent;
    return node;
}

void cua_hal_cursor_overlay(const CuaCursorOverlayEvent *ev) {
    if (!ev) return;
    CuaCursorOverlayEvent copy_ev = *ev;

    // Only animate when a GUI Cocoa RunLoop is active; never block headless MCP stdio!
    if (!NSApp) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        ensure_overlay_window_on_main();
        if (!g_overlay_win) return;

        CGFloat r = ((copy_ev.rgba >> 24) & 0xFF) / 255.0;
        CGFloat g = ((copy_ev.rgba >> 16) & 0xFF) / 255.0;
        CGFloat b = ((copy_ev.rgba >> 8)  & 0xFF) / 255.0;
        NSColor *col = [NSColor colorWithRed:r green:g blue:b alpha:1.0];
        CuaCursorNode *node = ensure_cursor_slot(copy_ev.agent_slot, col.CGColor);

        if (copy_ev.kind == CUA_MOTION_HIDE) {
            node.container.opacity = 0.0f;
            node.highlight.opacity = 0.0f;
            return;
        }

        NSScreen *screen = [NSScreen mainScreen];
        CGFloat sh = screen ? screen.frame.size.height : 900.0;
        CGPoint dst = CGPointMake(copy_ev.screen_x, sh - copy_ev.screen_y);

        NSString *lbl = copy_ev.agent_label[0] ? [NSString stringWithUTF8String:copy_ev.agent_label] : @"Agent";
        node.pillText.string = lbl;

        // Spring-glided position animation runs purely on WindowServer GPU (0% CPU once settled!)
        CASpringAnimation *posAnim = [CASpringAnimation animationWithKeyPath:@"position"];
        posAnim.fromValue = [NSValue valueWithPoint:node.container.presentationLayer ? node.container.presentationLayer.position : dst];
        posAnim.toValue = [NSValue valueWithPoint:dst];
        posAnim.damping = 22.0;
        posAnim.stiffness = 320.0;
        posAnim.mass = 0.9;
        posAnim.duration = posAnim.settlingDuration;

        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        node.container.position = dst;
        node.container.opacity = 1.0f;
        [node.container addAnimation:posAnim forKey:@"springPos"];

        if (copy_ev.kind == CUA_MOTION_CLICK || copy_ev.kind == CUA_MOTION_FILL) {
            node.ripple.position = dst;
            CABasicAnimation *scale = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
            scale.fromValue = @(0.35);
            scale.toValue = @(1.55);
            scale.duration = 0.24;
            scale.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];

            CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
            fade.fromValue = @(0.85);
            fade.toValue = @(0.0);
            fade.duration = 0.24;

            [node.ripple addAnimation:scale forKey:@"ripScale"];
            [node.ripple addAnimation:fade forKey:@"ripFade"];
        }

        if (copy_ev.target_w > 2.0f && copy_ev.target_h > 2.0f) {
            CGRect hlRect = CGRectMake(
                copy_ev.target_x,
                sh - copy_ev.target_y - copy_ev.target_h,
                copy_ev.target_w,
                copy_ev.target_h
            );
            CGPathRef rpath = CGPathCreateWithRoundedRect(hlRect, 6.0, 6.0, NULL);
            node.highlight.path = rpath;
            CGPathRelease(rpath);
            node.highlight.opacity = 0.75f;
        }
        [CATransaction commit];
    });
}
