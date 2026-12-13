#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>

#include "cua_shims.h"
#include <libproc.h>
#include <stdatomic.h>
#include <string.h>
#include <unistd.h>

// Implemented in macos_cua_shim.m (Apple Vision Neural Engine OCR & JPEG encoder)
extern int32_t cua_ocr_cgimage(CGImageRef img, CuaRawNode *out, int32_t cap);
extern int32_t cua_encode_cgimage_jpeg(
    CGImageRef img,
    int32_t max_dim,
    int32_t quality,
    const CuaSomBox *som_boxes,
    int32_t som_count,
    uint8_t **out_bytes,
    int32_t *out_w,
    int32_t *out_h
);

static NSData *run_tool_capture(NSString *launchPath, NSArray<NSString *> *args, int *out_exit) {
    @autoreleasepool {
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:launchPath];
        task.arguments = args;

        NSPipe *outPipe = [NSPipe pipe];
        NSPipe *errPipe = [NSPipe pipe];
        task.standardOutput = outPipe;
        task.standardError = errPipe;

        NSError *err = nil;
        if (![task launchAndReturnError:&err]) {
            if (out_exit) *out_exit = -1;
            return nil;
        }
        NSData *data = [[outPipe fileHandleForReading] readDataToEndOfFile];
        [task waitUntilExit];
        if (out_exit) *out_exit = task.terminationStatus;
        return data;
    }
}

static bool valid_udid(const char *udid) {
    if (!udid || !udid[0]) return false;
    size_t n = strlen(udid);
    if (n < 4 || n > 63) return false;
    for (size_t i = 0; i < n; i++) {
        char c = udid[i];
        bool ok = (c >= '0' && c <= '9') || (c >= 'A' && c <= 'F') || (c >= 'a' && c <= 'f') || c == '-';
        if (!ok) return false;
    }
    return true;
}

// A booted simulator runs a `launchd_sim` process. Checking for it costs
// ~1 ms; `xcrun simctl list` costs 90-600 ms, so only run that when one is up.
bool cua_sim_any_booted(void) {
    int n = proc_listallpids(NULL, 0);
    if (n <= 0) return true; // cannot tell: let simctl decide
    pid_t *pids = calloc((size_t)n + 64, sizeof(pid_t));
    if (!pids) return true;
    n = proc_listallpids(pids, (int)(((size_t)n + 64) * sizeof(pid_t)));
    bool found = false;
    char name[64];
    for (int i = 0; i < n && !found; i++) {
        if (pids[i] <= 0) continue;
        if (proc_name(pids[i], name, sizeof(name)) > 0 && strcmp(name, "launchd_sim") == 0) found = true;
    }
    free(pids);
    return found;
}

int32_t cua_sim_list(CuaSimInfo *out, int32_t cap) {
    if (!out || cap <= 0) return 0;
    @autoreleasepool {
        int code = 0;
        NSData *data = run_tool_capture(@"/usr/bin/xcrun", @[@"simctl", @"list", @"devices", @"available", @"-j"], &code);
        if (code != 0 || !data || data.length == 0) return 0;

        NSDictionary *root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![root isKindOfClass:[NSDictionary class]]) return 0;
        NSDictionary *devices = root[@"devices"];
        if (![devices isKindOfClass:[NSDictionary class]]) return 0;

        int32_t count = 0;
        // Put booted simulators first for instant discovery
        for (int pass = 0; pass < 2 && count < cap; pass++) {
            BOOL want_booted = (pass == 0);
            for (NSString *runtime in devices) {
                NSArray *arr = devices[runtime];
                if (![arr isKindOfClass:[NSArray class]]) continue;
                for (NSDictionary *d in arr) {
                    if (count >= cap) break;
                    if (![d isKindOfClass:[NSDictionary class]]) continue;
                    NSString *state = d[@"state"] ?: @"";
                    BOOL is_booted = [state isEqualToString:@"Booted"];
                    if (is_booted != want_booted) continue;

                    NSString *udid = d[@"udid"] ?: @"";
                    NSString *name = d[@"name"] ?: @"Simulator";
                    if (udid.length == 0) continue;

                    CuaSimInfo *s = &out[count++];
                    memset(s, 0, sizeof(*s));
                    strlcpy(s->udid, [udid UTF8String], sizeof(s->udid));
                    strlcpy(s->name, [name UTF8String], sizeof(s->name));
                    strlcpy(s->runtime, [runtime UTF8String], sizeof(s->runtime));
                    s->booted = is_booted;
                    if (is_booted) cua_hal_warm_ocr_async();
                }
            }
        }
        return count;
    }
}

bool cua_sim_boot_headless(const char *udid) {
    if (!valid_udid(udid)) return false;
    @autoreleasepool {
        int code = 0;
        NSString *u = [NSString stringWithUTF8String:udid];
        // Boots CoreSimulator device directly without launching Simulator.app!
        (void)run_tool_capture(@"/usr/bin/xcrun", @[@"simctl", @"boot", u], &code);
        return code == 0;
    }
}

static atomic_uint g_sim_shot_seq = 0;

// Captures a booted simulator framebuffer via `simctl io <udid> screenshot` into a unique
// temp file (Xcode's simctl treats "-" as a literal filename in CWD rather than stdout!).
static CGImageRef sim_capture_cgimage(NSString *udid) {
    if (udid.length == 0) return NULL;
    uint32_t seq = atomic_fetch_add(&g_sim_shot_seq, 1);
    NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"diri-sim-%d-%u.png", (int)getpid(), (unsigned)seq]];
    int code = 0;
    (void)run_tool_capture(@"/usr/bin/xcrun", @[@"simctl", @"io", udid, @"screenshot", @"--type=png", tmpPath], &code);
    NSData *png = (code == 0) ? [NSData dataWithContentsOfFile:tmpPath] : nil;
    unlink(tmpPath.fileSystemRepresentation);
    if (!png || png.length < 32) return NULL;

    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)png, NULL);
    if (!src) return NULL;
    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    return img;
}

int32_t cua_sim_observe_ocr(const char *udid, CuaRawNode *out, int32_t cap) {
    if (!valid_udid(udid) || !out || cap <= 0) return 0;
    @autoreleasepool {
        NSString *u = [NSString stringWithUTF8String:udid];
        CGImageRef img = sim_capture_cgimage(u);
        if (!img) return 0;

        int32_t count = cua_ocr_cgimage(img, out, cap);
        CGImageRelease(img);
        return count;
    }
}

int32_t cua_sim_capture_jpeg(const char *udid, int32_t max_dim, int32_t quality, uint8_t **out_bytes, int32_t *out_w, int32_t *out_h) {
    if (!valid_udid(udid) || !out_bytes) return 0;
    *out_bytes = NULL;
    @autoreleasepool {
        NSString *u = [NSString stringWithUTF8String:udid];
        CGImageRef img = sim_capture_cgimage(u);
        if (!img) return 0;

        int32_t n = cua_encode_cgimage_jpeg(img, max_dim > 64 ? max_dim : 1024, quality, NULL, 0, out_bytes, out_w, out_h);
        CGImageRelease(img);
        return n;
    }
}

// Finds an open Simulator.app window if present, or delegates to `idb` if available for pure headless HID.
static bool try_idb_command(NSArray<NSString *> *args) {
    NSArray<NSString *> *cands = @[@"/opt/homebrew/bin/idb", @"/usr/local/bin/idb"];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in cands) {
        if ([fm isExecutableFileAtPath:path]) {
            int code = 0;
            (void)run_tool_capture(path, args, &code);
            return code == 0;
        }
    }
    return false;
}

bool cua_sim_tap(const char *udid, float norm_x, float norm_y) {
    if (!valid_udid(udid)) return false;
    @autoreleasepool {
        NSString *u = [NSString stringWithUTF8String:udid];
        // Standard iPhone logical point dimensions (393x852) for headless idb HID
        int px = (int)(norm_x * 393.0f);
        int py = (int)(norm_y * 852.0f);
        if (try_idb_command(@[@"ui", @"tap", @"--udid", u,
                              [NSString stringWithFormat:@"%d", px],
                              [NSString stringWithFormat:@"%d", py]])) {
            return true;
        }
        // Fallback: if Simulator.app has a window for this simulator, post targeted event to Simulator PID
        CuaWindowInfo wins[32];
        int32_t n = cua_hal_list_windows(wins, 32);
        for (int32_t i = 0; i < n; i++) {
            if (strcmp(wins[i].bundle_id, "com.apple.iphonesimulator") == 0) {
                return cua_hal_post_mouse(wins[i].pid, wins[i].window_id, norm_x, norm_y, false, false);
            }
        }
        return false;
    }
}

bool cua_sim_swipe(const char *udid, float x0, float y0, float x1, float y1, uint16_t duration_ms) {
    if (!valid_udid(udid)) return false;
    @autoreleasepool {
        NSString *u = [NSString stringWithUTF8String:udid];
        int px0 = (int)(x0 * 393.0f), py0 = (int)(y0 * 852.0f);
        int px1 = (int)(x1 * 393.0f), py1 = (int)(y1 * 852.0f);
        double dur_s = (duration_ms > 20 ? duration_ms : 180) / 1000.0;
        if (try_idb_command(@[@"ui", @"swipe", @"--udid", u,
                              [NSString stringWithFormat:@"%d", px0],
                              [NSString stringWithFormat:@"%d", py0],
                              [NSString stringWithFormat:@"%d", px1],
                              [NSString stringWithFormat:@"%d", py1],
                              @"--duration", [NSString stringWithFormat:@"%.2f", dur_s]])) {
            return true;
        }
        CuaWindowInfo wins[32];
        int32_t n = cua_hal_list_windows(wins, 32);
        for (int32_t i = 0; i < n; i++) {
            if (strcmp(wins[i].bundle_id, "com.apple.iphonesimulator") == 0) {
                return cua_hal_post_swipe(wins[i].pid, wins[i].window_id, x0, y0, x1, y1, duration_ms);
            }
        }
        return false;
    }
}

bool cua_sim_type_text(const char *udid, const char *utf8_text) {
    if (!valid_udid(udid) || !utf8_text) return false;
    @autoreleasepool {
        NSString *u = [NSString stringWithUTF8String:udid];
        NSString *t = [NSString stringWithUTF8String:utf8_text];
        if (try_idb_command(@[@"ui", @"text", @"--udid", u, t])) {
            return true;
        }
        CuaWindowInfo wins[32];
        int32_t n = cua_hal_list_windows(wins, 32);
        for (int32_t i = 0; i < n; i++) {
            if (strcmp(wins[i].bundle_id, "com.apple.iphonesimulator") == 0) {
                return cua_hal_post_text_ex(wins[i].pid, wins[i].window_id, utf8_text, true, NULL, 0);
            }
        }
        return false;
    }
}

bool cua_sim_open_url(const char *udid, const char *url) {
    if (!valid_udid(udid) || !url || !url[0]) return false;
    @autoreleasepool {
        int code = 0;
        NSString *u = [NSString stringWithUTF8String:udid];
        NSString *s = [NSString stringWithUTF8String:url];
        (void)run_tool_capture(@"/usr/bin/xcrun", @[@"simctl", @"openurl", u, s], &code);
        return code == 0;
    }
}
