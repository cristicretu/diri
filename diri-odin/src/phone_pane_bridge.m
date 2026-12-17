// Native macOS Phone Pane Bridge (`phone_pane_bridge.m`)
//
// Zero-dependency CoreGraphics / ImageIO bridge for the Phone pane (`phone_pane.odin`):
// - Enumerates live iPhone Mirroring, Apple Device Hub, and Simulator.app windows via
//   `CGWindowListCopyWindowInfo` (no subprocess forks).
// - Captures target window pixels via `dlsym("CGWindowListCreateImage")` (macOS 15 SDK clean),
//   crops strictly to the phone screen canvas, scales to fit the Metal image atlas, computes an
//   FNV-1a 64-bit content hash, and skips returning pixels when unchanged.
// - Decodes JPEG/PNG bytes from `xcrun simctl io <udid> screenshot` or `cua_live` frames via
//   ImageIO into RGBA8 with content-hash skip.
// - Writes cropped Pin screenshots directly from the resident RGBA8 frame buffer in <2 ms.
// - Uses only Cocoa, CoreGraphics, and ImageIO (no new linker flags).

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#include <dlfcn.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define PHONE_ATLAS_MAX_W 960
#define PHONE_ATLAS_MAX_H 960

static uint64_t fnv1a_rgba_sample(const uint8_t *rgba, int32_t w, int32_t h) {
    if (!rgba || w <= 0 || h <= 0) return 0;
    uint64_t hash = 14695981039346656037ULL;
    // Sample every pixel on small frames, stride cleanly on large frames for <0.2 ms dirty check.
    int32_t total = w * h;
    int32_t step = total > 65536 ? 4 : 1;
    const uint32_t *px = (const uint32_t *)rgba;
    for (int32_t i = 0; i < total; i += step) {
        uint32_t v = px[i];
        hash ^= (uint64_t)(v & 0xFFu);         hash *= 1099511628211ULL;
        hash ^= (uint64_t)((v >> 8) & 0xFFu);  hash *= 1099511628211ULL;
        hash ^= (uint64_t)((v >> 16) & 0xFFu); hash *= 1099511628211ULL;
    }
    hash ^= (uint64_t)w; hash *= 1099511628211ULL;
    hash ^= (uint64_t)h; hash *= 1099511628211ULL;
    return hash ? hash : 1ULL;
}

static int32_t rasterize_cgimage_rgba(
    CGImageRef src,
    float crop_x,
    float crop_y,
    float crop_w,
    float crop_h,
    uint8_t *out_rgba,
    int32_t max_bytes,
    int32_t *out_w,
    int32_t *out_h,
    uint64_t prev_hash,
    uint64_t *out_hash
) {
    if (!src || !out_rgba || max_bytes < 64) return 0;
    size_t sw = CGImageGetWidth(src);
    size_t sh = CGImageGetHeight(src);
    if (sw < 16 || sh < 16) return 0;

    CGImageRef img = src;
    bool owned = false;
    if (crop_w > 0.05f && crop_h > 0.05f && (crop_x > 0.001f || crop_y > 0.001f || crop_w < 0.999f || crop_h < 0.999f)) {
        float cx = fmaxf(0.0f, fminf(0.95f, crop_x));
        float cy = fmaxf(0.0f, fminf(0.95f, crop_y));
        float cw = fmaxf(0.05f, fminf(1.0f - cx, crop_w));
        float ch = fmaxf(0.05f, fminf(1.0f - cy, crop_h));
        CGRect cr = CGRectMake(
            floor((double)sw * (double)cx),
            floor((double)sh * (double)cy),
            fmax(16.0, floor((double)sw * (double)cw)),
            fmax(16.0, floor((double)sh * (double)ch))
        );
        CGImageRef cropped = CGImageCreateWithImageInRect(src, cr);
        if (cropped) {
            img = cropped;
            owned = true;
            sw = CGImageGetWidth(img);
            sh = CGImageGetHeight(img);
        }
    }

    double sc = 1.0;
    if ((double)sw > PHONE_ATLAS_MAX_W) sc = fmin(sc, (double)PHONE_ATLAS_MAX_W / (double)sw);
    if ((double)sh > PHONE_ATLAS_MAX_H) sc = fmin(sc, (double)PHONE_ATLAS_MAX_H / (double)sh);
    int32_t pw = (int32_t)fmax(16.0, round((double)sw * sc));
    int32_t ph = (int32_t)fmax(16.0, round((double)sh * sc));
    while ((int64_t)pw * (int64_t)ph * 4 > (int64_t)max_bytes && pw > 32 && ph > 32) {
        pw = (int32_t)fmax(16.0, floor((double)pw * 0.85));
        ph = (int32_t)fmax(16.0, floor((double)ph * 0.85));
    }
    if ((int64_t)pw * (int64_t)ph * 4 > (int64_t)max_bytes) {
        if (owned) CGImageRelease(img);
        return 0;
    }

    memset(out_rgba, 0, (size_t)pw * (size_t)ph * 4);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        out_rgba, (size_t)pw, (size_t)ph, 8, (size_t)pw * 4, cs,
        (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big)
    );
    CGColorSpaceRelease(cs);
    if (!ctx) {
        if (owned) CGImageRelease(img);
        return 0;
    }
    CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)pw, (CGFloat)ph), img);
    CGContextRelease(ctx);
    if (owned) CGImageRelease(img);

    uint64_t h = fnv1a_rgba_sample(out_rgba, pw, ph);
    if (out_w) *out_w = pw;
    if (out_h) *out_h = ph;
    if (out_hash) *out_hash = h;
    if (prev_hash != 0 && h == prev_hash) return 2; // unchanged frame -> skip GPU upload!
    return 1;
}

static void json_escape_append(NSMutableString *dst, NSString *src) {
    [dst appendString:@"\""];
    if (src) {
        NSUInteger len = src.length;
        for (NSUInteger i = 0; i < len; i++) {
            unichar c = [src characterAtIndex:i];
            if (c == '"') [dst appendString:@"\\\""];
            else if (c == '\\') [dst appendString:@"\\\\"];
            else if (c == '\n') [dst appendString:@"\\n"];
            else if (c == '\r') [dst appendString:@"\\r"];
            else if (c == '\t') [dst appendString:@"\\t"];
            else if (c >= 0x20) [dst appendFormat:@"%C", c];
        }
    }
    [dst appendString:@"\""];
}

// Lists live iPhone Mirroring, Apple Device Hub, and Simulator.app windows as compact JSON.
// Returns bytes written into `out_json` (0 if none).
int32_t diri_os_phone_list_windows(uint8_t *out_json, int32_t cap) {
    if (!out_json || cap < 8) return 0;
    @autoreleasepool {
        CFArrayRef list = CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
            kCGNullWindowID
        );
        if (!list) {
            const char *empty = "[]";
            memcpy(out_json, empty, 2);
            return 2;
        }

        NSMutableString *sb = [NSMutableString stringWithCapacity:1024];
        [sb appendString:@"["];
        bool first = true;

        CFIndex count = CFArrayGetCount(list);
        for (CFIndex i = 0; i < count; i++) {
            NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, i);
            if (![info isKindOfClass:[NSDictionary class]]) continue;
            NSNumber *layer = info[(NSString *)kCGWindowLayer];
            if (layer && layer.intValue != 0) continue;

            NSString *owner = info[(NSString *)kCGWindowOwnerName] ?: @"";
            NSString *title = info[(NSString *)kCGWindowName] ?: @"";
            bool is_mirror = [owner isEqualToString:@"iPhone Mirroring"] ||
                             [owner isEqualToString:@"Device Hub"] ||
                             [owner isEqualToString:@"ScreenContinuity"];
            bool is_sim = [owner isEqualToString:@"Simulator"];
            if (!is_mirror && !is_sim) continue;

            NSDictionary *bounds = info[(NSString *)kCGWindowBounds];
            double x = [bounds[@"X"] doubleValue];
            double y = [bounds[@"Y"] doubleValue];
            double w = [bounds[@"Width"] doubleValue];
            double h = [bounds[@"Height"] doubleValue];
            if (w < 140.0 || h < 180.0) continue;

            uint32_t wid = [info[(NSString *)kCGWindowNumber] unsignedIntValue];
            int32_t pid = [info[(NSString *)kCGWindowOwnerPID] intValue];
            if (wid == 0 || pid <= 0) continue;

            if (!first) [sb appendString:@","];
            first = false;
            [sb appendFormat:@"{\"wid\":%u,\"pid\":%d,\"kind\":%s,\"owner\":",
                wid, pid, is_mirror ? "\"mirror\"" : "\"simulator\""];
            json_escape_append(sb, owner);
            [sb appendString:@",\"title\":"];
            json_escape_append(sb, title);
            [sb appendFormat:@",\"x\":%.1f,\"y\":%.1f,\"w\":%.1f,\"h\":%.1f}", x, y, w, h];
        }
        CFRelease(list);
        [sb appendString:@"]"];

        NSData *utf8 = [sb dataUsingEncoding:NSUTF8StringEncoding];
        int32_t n = (int32_t)utf8.length;
        if (n >= cap) n = cap - 1;
        if (n > 0) memcpy(out_json, utf8.bytes, (size_t)n);
        out_json[n] = '\0';
        return n;
    }
}

// Captures a single macOS window into RGBA8, cropping to normalized (crop_x..crop_h).
// Returns: 1 = new frame decoded, 2 = identical frame (hash unchanged, skip GPU upload), 0 = failed.
int32_t diri_os_phone_capture_window(
    uint32_t wid,
    float crop_x,
    float crop_y,
    float crop_w,
    float crop_h,
    uint8_t *out_rgba,
    int32_t max_bytes,
    int32_t *out_w,
    int32_t *out_h,
    uint64_t prev_hash,
    uint64_t *out_hash
) {
    if (wid == 0 || !out_rgba || max_bytes < 64) return 0;
    typedef CGImageRef (*CGWLICreateFn)(CGRect, uint32_t, uint32_t, uint32_t);
    static CGWLICreateFn p_grab = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        p_grab = (CGWLICreateFn)dlsym(RTLD_DEFAULT, "CGWindowListCreateImage");
    });
    if (!p_grab) return 0;

    @autoreleasepool {
        // kCGWindowListOptionIncludingWindow (1<<3) | kCGWindowImageBoundsIgnoreFraming (1<<0)
        CGImageRef cg = p_grab(CGRectNull, (1u << 3), wid, (1u << 0));
        if (!cg) return 0;
        int32_t rc = rasterize_cgimage_rgba(
            cg, crop_x, crop_y, crop_w, crop_h,
            out_rgba, max_bytes, out_w, out_h, prev_hash, out_hash
        );
        CGImageRelease(cg);
        return rc;
    }
}

// Decodes JPEG/PNG bytes (e.g. from `xcrun simctl io <udid> screenshot --type=jpeg -` or `cua_live`)
// into RGBA8 with content-hash skip. Returns 1 = new, 2 = unchanged, 0 = failed.
int32_t diri_os_phone_decode_bytes(
    const uint8_t *bytes,
    int32_t byte_len,
    uint8_t *out_rgba,
    int32_t max_bytes,
    int32_t *out_w,
    int32_t *out_h,
    uint64_t prev_hash,
    uint64_t *out_hash
) {
    if (!bytes || byte_len <= 16 || !out_rgba || max_bytes < 64) return 0;
    @autoreleasepool {
        CFDataRef data = CFDataCreateWithBytesNoCopy(kCFAllocatorDefault, bytes, (CFIndex)byte_len, kCFAllocatorNull);
        if (!data) return 0;
        CGImageSourceRef src = CGImageSourceCreateWithData(data, NULL);
        CFRelease(data);
        if (!src) return 0;
        CGImageRef cg = CGImageSourceCreateImageAtIndex(src, 0, NULL);
        CFRelease(src);
        if (!cg) return 0;
        int32_t rc = rasterize_cgimage_rgba(
            cg, 0.0f, 0.0f, 1.0f, 1.0f,
            out_rgba, max_bytes, out_w, out_h, prev_hash, out_hash
        );
        CGImageRelease(cg);
        return rc;
    }
}

// Writes a cropped PNG from an RGBA8 frame buffer directly to `out_path` (for Pin context chips).
bool diri_os_phone_save_crop_png(
    const uint8_t *rgba,
    int32_t w,
    int32_t h,
    float nx,
    float ny,
    float nw,
    float nh,
    const char *out_path
) {
    if (!rgba || w < 4 || h < 4 || !out_path || !out_path[0]) return false;
    @autoreleasepool {
        int32_t cx = (int32_t)fmax(0.0, fmin((double)(w - 1), floor((double)nx * (double)w)));
        int32_t cy = (int32_t)fmax(0.0, fmin((double)(h - 1), floor((double)ny * (double)h)));
        int32_t cw = (int32_t)fmax(8.0, fmin((double)(w - cx), ceil((double)nw * (double)w)));
        int32_t ch = (int32_t)fmax(8.0, fmin((double)(h - cy), ceil((double)nh * (double)h)));
        if (cw <= 0 || ch <= 0) return false;

        uint8_t *crop = (uint8_t *)malloc((size_t)cw * (size_t)ch * 4);
        if (!crop) return false;
        for (int32_t row = 0; row < ch; row++) {
            const uint8_t *src_row = rgba + ((size_t)(cy + row) * (size_t)w + (size_t)cx) * 4;
            memcpy(crop + (size_t)row * (size_t)cw * 4, src_row, (size_t)cw * 4);
        }

        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGDataProviderRef dp = CGDataProviderCreateWithData(NULL, crop, (size_t)cw * (size_t)ch * 4, NULL);
        CGImageRef cg = CGImageCreate(
            (size_t)cw, (size_t)ch, 8, 32, (size_t)cw * 4, cs,
            (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big),
            dp, NULL, false, kCGRenderingIntentDefault
        );
        CGDataProviderRelease(dp);
        CGColorSpaceRelease(cs);
        if (!cg) {
            free(crop);
            return false;
        }

        NSString *path_str = [NSString stringWithUTF8String:out_path];
        NSString *dir_str = [path_str stringByDeletingLastPathComponent];
        if (dir_str.length > 0) {
            [[NSFileManager defaultManager] createDirectoryAtPath:dir_str withIntermediateDirectories:YES attributes:nil error:nil];
        }
        NSURL *url = [NSURL fileURLWithPath:path_str];
        CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL);
        bool ok = false;
        if (dst) {
            CGImageDestinationAddImage(dst, cg, NULL);
            ok = CGImageDestinationFinalize(dst);
            CFRelease(dst);
        }
        CGImageRelease(cg);
        free(crop);
        return ok;
    }
}

// Posts a targeted background click or drag to a macOS window's screen coordinates (for direct
// Interact mode on Simulator.app / iPhone Mirroring without requiring external tools).
static bool phone_lookup_window_bounds(uint32_t wid, CGRect *out_rect, int32_t *out_pid) {
    if (wid == 0) return false;
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, wid);
    if (!list) return false;
    bool found = false;
    if (CFArrayGetCount(list) > 0) {
        NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, 0);
        if ([info isKindOfClass:[NSDictionary class]]) {
            NSDictionary *b = info[(NSString *)kCGWindowBounds];
            if (b) {
                if (out_rect) {
                    *out_rect = CGRectMake(
                        [b[@"X"] doubleValue], [b[@"Y"] doubleValue],
                        [b[@"Width"] doubleValue], [b[@"Height"] doubleValue]
                    );
                }
                if (out_pid) *out_pid = [info[(NSString *)kCGWindowOwnerPID] intValue];
                found = true;
            }
        }
    }
    CFRelease(list);
    return found;
}

bool diri_os_phone_post_click(uint32_t wid, float wx_norm, float wy_norm) {
    @autoreleasepool {
        CGRect wb = CGRectZero;
        int32_t pid = 0;
        if (!phone_lookup_window_bounds(wid, &wb, &pid) || pid <= 0 || wb.size.width < 16 || wb.size.height < 16) {
            return false;
        }
        CGPoint pt = CGPointMake(
            wb.origin.x + fmax(0.01, fmin(0.99, (double)wx_norm)) * wb.size.width,
            wb.origin.y + fmax(0.01, fmin(0.99, (double)wy_norm)) * wb.size.height
        );
        CGEventRef down = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDown, pt, kCGMouseButtonLeft);
        CGEventRef up   = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseUp, pt, kCGMouseButtonLeft);
        if (!down || !up) {
            if (down) CFRelease(down);
            if (up) CFRelease(up);
            return false;
        }
        CGEventPostToPid((pid_t)pid, down);
        usleep(18000);
        CGEventPostToPid((pid_t)pid, up);
        CFRelease(down);
        CFRelease(up);
        return true;
    }
}

bool diri_os_phone_post_swipe(
    uint32_t wid,
    float x0_norm,
    float y0_norm,
    float x1_norm,
    float y1_norm,
    int32_t duration_ms
) {
    @autoreleasepool {
        CGRect wb = CGRectZero;
        int32_t pid = 0;
        if (!phone_lookup_window_bounds(wid, &wb, &pid) || pid <= 0 || wb.size.width < 16 || wb.size.height < 16) {
            return false;
        }
        CGPoint p0 = CGPointMake(
            wb.origin.x + fmax(0.01, fmin(0.99, (double)x0_norm)) * wb.size.width,
            wb.origin.y + fmax(0.01, fmin(0.99, (double)y0_norm)) * wb.size.height
        );
        CGPoint p1 = CGPointMake(
            wb.origin.x + fmax(0.01, fmin(0.99, (double)x1_norm)) * wb.size.width,
            wb.origin.y + fmax(0.01, fmin(0.99, (double)y1_norm)) * wb.size.height
        );
        int steps = 10;
        int dur = duration_ms < 80 ? 80 : (duration_ms > 600 ? 600 : duration_ms);
        useconds_t step_us = (useconds_t)((dur * 1000) / steps);

        CGEventRef down = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDown, p0, kCGMouseButtonLeft);
        if (!down) return false;
        CGEventPostToPid((pid_t)pid, down);
        CFRelease(down);

        for (int i = 1; i <= steps; i++) {
            usleep(step_us);
            double t = (double)i / (double)steps;
            CGPoint pt = CGPointMake(p0.x + (p1.x - p0.x) * t, p0.y + (p1.y - p0.y) * t);
            CGEventRef drag = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDragged, pt, kCGMouseButtonLeft);
            if (drag) {
                CGEventPostToPid((pid_t)pid, drag);
                CFRelease(drag);
            }
        }
        CGEventRef up = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseUp, p1, kCGMouseButtonLeft);
        if (up) {
            CGEventPostToPid((pid_t)pid, up);
            CFRelease(up);
        }
        return true;
    }
}

bool diri_os_phone_post_text(uint32_t wid, const char *utf8) {
    if (!utf8 || !utf8[0]) return false;
    @autoreleasepool {
        int32_t pid = 0;
        if (!phone_lookup_window_bounds(wid, NULL, &pid) || pid <= 0) return false;
        NSString *str = [NSString stringWithUTF8String:utf8];
        if (!str || str.length == 0) return false;
        NSUInteger len = str.length;
        UniChar *chars = (UniChar *)malloc(len * sizeof(UniChar));
        if (!chars) return false;
        [str getCharacters:chars range:NSMakeRange(0, len)];
        CGEventRef down = CGEventCreateKeyboardEvent(NULL, 0, true);
        CGEventRef up   = CGEventCreateKeyboardEvent(NULL, 0, false);
        if (down && up) {
            CGEventKeyboardSetUnicodeString(down, (UniCharCount)len, chars);
            CGEventKeyboardSetUnicodeString(up, (UniCharCount)len, chars);
            CGEventPostToPid((pid_t)pid, down);
            CGEventPostToPid((pid_t)pid, up);
        }
        if (down) CFRelease(down);
        if (up) CFRelease(up);
        free(chars);
        return true;
    }
}

bool diri_os_phone_post_shortcut(uint32_t wid, uint16_t keycode, uint32_t mod_flags) {
    @autoreleasepool {
        int32_t pid = 0;
        if (!phone_lookup_window_bounds(wid, NULL, &pid) || pid <= 0) return false;
        CGEventFlags flags = 0;
        if (mod_flags & 1u) flags |= kCGEventFlagMaskShift;
        if (mod_flags & 2u) flags |= kCGEventFlagMaskControl;
        if (mod_flags & 4u) flags |= kCGEventFlagMaskAlternate;
        if (mod_flags & 8u) flags |= kCGEventFlagMaskCommand;
        CGEventRef down = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)keycode, true);
        CGEventRef up   = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)keycode, false);
        if (!down || !up) {
            if (down) CFRelease(down);
            if (up) CFRelease(up);
            return false;
        }
        if (flags) {
            CGEventSetFlags(down, flags);
            CGEventSetFlags(up, flags);
        }
        CGEventPostToPid((pid_t)pid, down);
        usleep(12000);
        CGEventPostToPid((pid_t)pid, up);
        CFRelease(down);
        CFRelease(up);
        return true;
    }
}
