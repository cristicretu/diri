// macOS Accessibility element-tree capture for window screenshots.
// Walks the target window's AXUIElement hierarchy within a tight time/node budget and maps
// every element's screen bounds into captured-image pixel coordinates. Never prompts for
// Accessibility permission and never reads AXSecureTextField values.

#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <dlfcn.h>
#import <math.h>
#import "platform.h"

#define AX_WALK_MAX_DEPTH   12
#define AX_WALK_MAX_NODES   240
#define AX_WALK_DEADLINE_S  0.14
#define AX_MAX_TEXT_CHARS   240

typedef AXError (*AXGetWindowFn)(AXUIElementRef, CGWindowID *);

typedef struct {
    double crop_x, crop_y;
    double scale_x, scale_y;
    int32_t img_w, img_h;
    int32_t nodes_used;
    double deadline;
    bool truncated;
} AxWalkCtx;

static void ax_json_escape(NSMutableString *sb, NSString *s) {
    [sb appendString:@"\""];
    NSUInteger len = s.length;
    if (len > AX_MAX_TEXT_CHARS) len = AX_MAX_TEXT_CHARS;
    for (NSUInteger i = 0; i < len; i++) {
        unichar c = [s characterAtIndex:i];
        switch (c) {
            case '"':  [sb appendString:@"\\\""]; break;
            case '\\': [sb appendString:@"\\\\"]; break;
            case '\n': [sb appendString:@"\\n"];  break;
            case '\r': [sb appendString:@"\\r"];  break;
            case '\t': [sb appendString:@"\\t"];  break;
            default:
                if (c < 0x20) {
                    [sb appendFormat:@"\\u%04x", (unsigned)c];
                } else {
                    [sb appendFormat:@"%C", c];
                }
                break;
        }
    }
    [sb appendString:@"\""];
}

static NSString *ax_normalize_role(NSString *raw) {
    if (!raw || raw.length == 0) return @"unknown";
    if ([raw isEqualToString:@"AXWindow"])        return @"window";
    if ([raw isEqualToString:@"AXButton"])        return @"button";
    if ([raw isEqualToString:@"AXStaticText"])    return @"static_text";
    if ([raw isEqualToString:@"AXTextField"])     return @"text_field";
    if ([raw isEqualToString:@"AXSecureTextField"]) return @"text_field";
    if ([raw isEqualToString:@"AXTextArea"])      return @"text_area";
    if ([raw isEqualToString:@"AXGroup"])         return @"group";
    if ([raw isEqualToString:@"AXTabGroup"])      return @"tab_group";
    if ([raw isEqualToString:@"AXSplitter"] || [raw isEqualToString:@"AXSeparator"]) return @"separator";
    if ([raw isEqualToString:@"AXCheckBox"])      return @"check_box";
    if ([raw isEqualToString:@"AXRadioButton"])   return @"radio_button";
    if ([raw isEqualToString:@"AXPopUpButton"])   return @"popup_button";
    if ([raw isEqualToString:@"AXComboBox"])      return @"combo_box";
    if ([raw isEqualToString:@"AXLink"])          return @"link";
    if ([raw isEqualToString:@"AXImage"])         return @"image";
    if ([raw isEqualToString:@"AXList"])          return @"list";
    if ([raw isEqualToString:@"AXOutline"])       return @"outline";
    if ([raw isEqualToString:@"AXTable"])         return @"table";
    if ([raw isEqualToString:@"AXRow"])           return @"row";
    if ([raw isEqualToString:@"AXCell"])          return @"cell";
    if ([raw isEqualToString:@"AXScrollArea"])    return @"scroll_area";
    if ([raw isEqualToString:@"AXToolbar"])       return @"toolbar";
    if ([raw isEqualToString:@"AXSheet"])         return @"sheet";
    if ([raw isEqualToString:@"AXMenuItem"])      return @"menu_item";
    if ([raw isEqualToString:@"AXMenuBar"])       return @"menu_bar";
    if ([raw isEqualToString:@"AXWebArea"])       return @"web_area";
    if ([raw isEqualToString:@"AXHeading"])       return @"heading";
    if ([raw isEqualToString:@"AXSlider"])        return @"slider";
    if ([raw isEqualToString:@"AXSwitch"])        return @"switch";

    NSString *s = [raw hasPrefix:@"AX"] ? [raw substringFromIndex:2] : raw;
    NSMutableString *out = [NSMutableString stringWithCapacity:s.length + 4];
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c >= 'A' && c <= 'Z') {
            if (i > 0) [out appendString:@"_"];
            [out appendFormat:@"%c", (char)(c + 32)];
        } else {
            [out appendFormat:@"%C", c];
        }
    }
    return out.length > 0 ? out : @"unknown";
}

static NSString *ax_normalize_action(NSString *raw) {
    if (!raw || raw.length == 0) return nil;
    if ([raw isEqualToString:@"AXPress"])     return @"press";
    if ([raw isEqualToString:@"AXConfirm"])   return @"confirm";
    if ([raw isEqualToString:@"AXCancel"])    return @"cancel";
    if ([raw isEqualToString:@"AXShowMenu"])  return @"show_menu";
    if ([raw isEqualToString:@"AXPick"])      return @"pick";
    if ([raw isEqualToString:@"AXRaise"])     return @"raise";
    if ([raw isEqualToString:@"AXIncrement"]) return @"increment";
    if ([raw isEqualToString:@"AXDecrement"]) return @"decrement";
    return nil;
}

static NSString *ax_copy_string(AXUIElementRef el, CFStringRef attr) {
    CFTypeRef v = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &v) != kAXErrorSuccess || !v) return nil;
    NSString *res = nil;
    if (CFGetTypeID(v) == CFStringGetTypeID()) {
        NSString *s = [(__bridge NSString *)v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (s.length > 0) res = s;
    }
    CFRelease(v);
    return res;
}

static bool ax_copy_bool(AXUIElementRef el, CFStringRef attr, bool *out_val) {
    CFTypeRef v = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &v) != kAXErrorSuccess || !v) return false;
    bool ok = false;
    if (CFGetTypeID(v) == CFBooleanGetTypeID()) {
        *out_val = CFBooleanGetValue((CFBooleanRef)v);
        ok = true;
    } else if (CFGetTypeID(v) == CFNumberGetTypeID()) {
        int iv = 0;
        if (CFNumberGetValue((CFNumberRef)v, kCFNumberIntType, &iv)) {
            *out_val = (iv != 0);
            ok = true;
        }
    }
    CFRelease(v);
    return ok;
}

static bool ax_copy_frame(AXUIElementRef el, CGRect *out_rect) {
    CFTypeRef pv = NULL, sv = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXPositionAttribute, &pv) != kAXErrorSuccess || !pv) return false;
    if (AXUIElementCopyAttributeValue(el, kAXSizeAttribute, &sv) != kAXErrorSuccess || !sv) {
        CFRelease(pv);
        return false;
    }
    CGPoint pt = CGPointZero;
    CGSize sz = CGSizeZero;
    bool ok = (CFGetTypeID(pv) == AXValueGetTypeID() && AXValueGetValue((AXValueRef)pv, kAXValueCGPointType, &pt)) &&
              (CFGetTypeID(sv) == AXValueGetTypeID() && AXValueGetValue((AXValueRef)sv, kAXValueCGSizeType, &sz));
    CFRelease(pv);
    CFRelease(sv);
    if (!ok || sz.width <= 0.0 || sz.height <= 0.0) return false;
    *out_rect = CGRectMake(pt.x, pt.y, sz.width, sz.height);
    return true;
}

static void ax_walk_node(AXUIElementRef el, int depth, AxWalkCtx *ctx, NSMutableString *sb) {
    AXUIElementSetMessagingTimeout(el, 0.04f);

    NSString *raw_role = ax_copy_string(el, kAXRoleAttribute);
    NSString *role = ax_normalize_role(raw_role);
    bool is_secure = [raw_role isEqualToString:@"AXSecureTextField"];

    NSString *title = ax_copy_string(el, kAXTitleAttribute);
    NSString *desc = ax_copy_string(el, kAXDescriptionAttribute);
    NSString *name = title ?: desc;
    NSString *extra_desc = (title && desc && ![desc isEqualToString:title]) ? desc : ax_copy_string(el, kAXHelpAttribute);
    if (extra_desc && name && [extra_desc isEqualToString:name]) extra_desc = nil;

    NSString *val = nil;
    if (!is_secure) {
        val = ax_copy_string(el, kAXValueAttribute);
        if (val && name && [val isEqualToString:name]) val = nil;
    }

    [sb appendString:@"{\"role\":"];
    ax_json_escape(sb, role);
    if (name) {
        [sb appendString:@",\"name\":"];
        ax_json_escape(sb, name);
    }
    if (val) {
        [sb appendString:@",\"value\":"];
        ax_json_escape(sb, val);
    }
    if (extra_desc) {
        [sb appendString:@",\"description\":"];
        ax_json_escape(sb, extra_desc);
    }

    CGRect frame;
    if (ax_copy_frame(el, &frame)) {
        double fx0 = (frame.origin.x - ctx->crop_x) * ctx->scale_x;
        double fy0 = (frame.origin.y - ctx->crop_y) * ctx->scale_y;
        double fx1 = (frame.origin.x + frame.size.width - ctx->crop_x) * ctx->scale_x;
        double fy1 = (frame.origin.y + frame.size.height - ctx->crop_y) * ctx->scale_y;
        // Clip to captured image bounds and drop off-image elements.
        int32_t x0 = (int32_t)llround(fmax(0.0, fx0));
        int32_t y0 = (int32_t)llround(fmax(0.0, fy0));
        int32_t x1 = (int32_t)llround(fmin((double)ctx->img_w, fx1));
        int32_t y1 = (int32_t)llround(fmin((double)ctx->img_h, fy1));
        if (x1 > x0 && y1 > y0) {
            [sb appendFormat:@",\"bounds\":{\"x\":%d,\"y\":%d,\"width\":%d,\"height\":%d}",
                x0, y0, x1 - x0, y1 - y0];
        }
    }

    bool enabled = true, has_en = ax_copy_bool(el, kAXEnabledAttribute, &enabled);
    bool selected = false, has_sel = ax_copy_bool(el, kAXSelectedAttribute, &selected);
    bool focused = false, has_foc = ax_copy_bool(el, kAXFocusedAttribute, &focused);
    bool expanded = false, has_exp = ax_copy_bool(el, kAXExpandedAttribute, &expanded);
    bool disabled = has_en && !enabled;
    if (disabled || (has_sel && selected) || (has_foc && focused) || (has_exp && expanded)) {
        [sb appendString:@",\"state\":{"];
        bool first = true;
        if (disabled) { [sb appendString:@"\"disabled\":true"]; first = false; }
        if (has_sel && selected) { [sb appendFormat:@"%s\"selected\":true", first ? "" : ","]; first = false; }
        if (has_exp && expanded) { [sb appendFormat:@"%s\"expanded\":true", first ? "" : ","]; first = false; }
        if (has_foc && focused)  { [sb appendFormat:@"%s\"focused\":true",  first ? "" : ","]; }
        [sb appendString:@"}"];
    }

    CFArrayRef actions = NULL;
    if (AXUIElementCopyActionNames(el, &actions) == kAXErrorSuccess && actions) {
        CFIndex ac = CFArrayGetCount(actions);
        NSMutableArray<NSString *> *norm_acts = nil;
        for (CFIndex i = 0; i < ac; i++) {
            NSString *a = (__bridge NSString *)CFArrayGetValueAtIndex(actions, i);
            NSString *na = ax_normalize_action(a);
            if (!na) continue;
            if (!norm_acts) norm_acts = [NSMutableArray arrayWithCapacity:4];
            if (![norm_acts containsObject:na]) [norm_acts addObject:na];
        }
        CFRelease(actions);
        if (norm_acts.count > 0) {
            [sb appendString:@",\"actions\":["];
            for (NSUInteger i = 0; i < norm_acts.count; i++) {
                if (i > 0) [sb appendString:@","];
                ax_json_escape(sb, norm_acts[i]);
            }
            [sb appendString:@"]"];
        }
    }

    CFTypeRef cv = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &cv) == kAXErrorSuccess && cv) {
        if (CFGetTypeID(cv) == CFArrayGetTypeID()) {
            CFArrayRef kids = (CFArrayRef)cv;
            CFIndex kc = CFArrayGetCount(kids);
            if (kc > 0) {
                if (depth >= AX_WALK_MAX_DEPTH || ctx->nodes_used >= AX_WALK_MAX_NODES || CFAbsoluteTimeGetCurrent() >= ctx->deadline) {
                    ctx->truncated = true;
                } else {
                    [sb appendString:@",\"children\":["];
                    int wrote = 0;
                    for (CFIndex i = 0; i < kc; i++) {
                        if (ctx->nodes_used >= AX_WALK_MAX_NODES || CFAbsoluteTimeGetCurrent() >= ctx->deadline) {
                            ctx->truncated = true;
                            break;
                        }
                        AXUIElementRef child = (AXUIElementRef)CFArrayGetValueAtIndex(kids, i);
                        if (!child) continue;
                        ctx->nodes_used += 1;
                        if (wrote > 0) [sb appendString:@","];
                        ax_walk_node(child, depth + 1, ctx, sb);
                        wrote += 1;
                    }
                    [sb appendString:@"]"];
                }
            }
        }
        CFRelease(cv);
    }
    [sb appendString:@"}"];
}

int32_t diri_os_capture_window_ax(
    uint32_t wid,
    int32_t pid,
    int32_t img_w,
    int32_t img_h,
    float crop_x,
    float crop_y,
    float crop_w,
    float crop_h,
    uint8_t *out_json,
    int32_t cap
) {
    if (wid == 0 || img_w <= 0 || img_h <= 0 || !out_json || cap < 64) return 0;
    if (!AXIsProcessTrusted()) return 0;

    static AXGetWindowFn p_get_win = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        p_get_win = (AXGetWindowFn)dlsym(RTLD_DEFAULT, "_AXUIElementGetWindow");
    });

    @autoreleasepool {
        CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, wid);
        if (!list) return 0;
        NSString *app_name = @"";
        NSString *win_title = @"";
        CGRect win_bounds = CGRectZero;
        int32_t owner_pid = pid;
        if (CFArrayGetCount(list) > 0) {
            NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, 0);
            if ([info isKindOfClass:[NSDictionary class]]) {
                app_name = info[(NSString *)kCGWindowOwnerName] ?: @"";
                win_title = info[(NSString *)kCGWindowName] ?: @"";
                if (owner_pid <= 0) owner_pid = [info[(NSString *)kCGWindowOwnerPID] intValue];
                NSDictionary *b = info[(NSString *)kCGWindowBounds];
                if ([b isKindOfClass:[NSDictionary class]]) {
                    win_bounds = CGRectMake(
                        [b[@"X"] doubleValue], [b[@"Y"] doubleValue],
                        [b[@"Width"] doubleValue], [b[@"Height"] doubleValue]
                    );
                }
            }
        }
        CFRelease(list);
        if (owner_pid <= 0 || win_bounds.size.width <= 0.0 || win_bounds.size.height <= 0.0) return 0;

        AXUIElementRef app_el = AXUIElementCreateApplication((pid_t)owner_pid);
        if (!app_el) return 0;
        AXUIElementSetMessagingTimeout(app_el, 0.05f);

        CFTypeRef wins_ref = NULL;
        AXUIElementRef target_win = NULL;
        if (AXUIElementCopyAttributeValue(app_el, kAXWindowsAttribute, &wins_ref) == kAXErrorSuccess && wins_ref) {
            if (CFGetTypeID(wins_ref) == CFArrayGetTypeID()) {
                CFArrayRef wins = (CFArrayRef)wins_ref;
                CFIndex wc = CFArrayGetCount(wins);
                for (CFIndex i = 0; i < wc; i++) {
                    AXUIElementRef w = (AXUIElementRef)CFArrayGetValueAtIndex(wins, i);
                    if (!w) continue;
                    if (p_get_win) {
                        CGWindowID ax_wid = 0;
                        if (p_get_win(w, &ax_wid) == kAXErrorSuccess && ax_wid == wid) {
                            target_win = (AXUIElementRef)CFRetain(w);
                            break;
                        }
                    }
                    if (!target_win) {
                        CGRect rf;
                        if (ax_copy_frame(w, &rf) &&
                            fabs(rf.origin.x - win_bounds.origin.x) < 4.0 &&
                            fabs(rf.origin.y - win_bounds.origin.y) < 4.0) {
                            target_win = (AXUIElementRef)CFRetain(w);
                        }
                    }
                }
                if (!target_win && wc == 1) {
                    target_win = (AXUIElementRef)CFRetain(CFArrayGetValueAtIndex(wins, 0));
                }
            }
            CFRelease(wins_ref);
        }
        CFRelease(app_el);
        if (!target_win) return 0;

        double cx = fmax(0.0, fmin(1.0, (double)crop_x));
        double cy = fmax(0.0, fmin(1.0, (double)crop_y));
        double cw = (crop_w > 0.0f) ? fmin(1.0 - cx, (double)crop_w) : (1.0 - cx);
        double ch = (crop_h > 0.0f) ? fmin(1.0 - cy, (double)crop_h) : (1.0 - cy);
        if (cw <= 0.001) cw = 1.0;
        if (ch <= 0.001) ch = 1.0;

        AxWalkCtx ctx = {
            .crop_x = win_bounds.origin.x + cx * win_bounds.size.width,
            .crop_y = win_bounds.origin.y + cy * win_bounds.size.height,
            .scale_x = (double)img_w / (cw * win_bounds.size.width),
            .scale_y = (double)img_h / (ch * win_bounds.size.height),
            .img_w = img_w,
            .img_h = img_h,
            .nodes_used = 1,
            .deadline = CFAbsoluteTimeGetCurrent() + AX_WALK_DEADLINE_S,
            .truncated = false,
        };

        NSMutableString *root_sb = [NSMutableString stringWithCapacity:4096];
        ax_walk_node(target_win, 0, &ctx, root_sb);
        CFRelease(target_win);

        NSMutableString *out = [NSMutableString stringWithCapacity:root_sb.length + 256];
        [out appendString:@"{\"appName\":"];
        ax_json_escape(out, app_name);
        [out appendString:@",\"windowTitle\":"];
        ax_json_escape(out, win_title);
        [out appendFormat:@",\"accessibility\":{\"format\":\"element-tree\",\"coordinateSpace\":\"captured-image\",\"imageSize\":{\"width\":%d,\"height\":%d}",
            img_w, img_h];
        if (ctx.truncated) [out appendString:@",\"truncated\":true"];
        [out appendString:@",\"root\":"];
        [out appendString:root_sb];
        [out appendString:@"}}"];

        NSData *utf8 = [out dataUsingEncoding:NSUTF8StringEncoding];
        if (!utf8 || (int32_t)utf8.length >= cap) return 0;
        memcpy(out_json, utf8.bytes, utf8.length);
        out_json[utf8.length] = '\0';
        return (int32_t)utf8.length;
    }
}
