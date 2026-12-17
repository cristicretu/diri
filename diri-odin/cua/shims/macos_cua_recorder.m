// Native macOS hardware H.264 QA session recorder for `diri-cua`.
// Zero external dependencies: uses Apple AVFoundation (AVAssetWriter / VideoToolbox),
// CoreGraphics, CoreVideo, and ImageIO to record background browser tabs and desktop
// windows directly to crisp MP4 + poster JPEG while compositing the agent cursor.

#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <math.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include "cua_shims.h"

extern CGImageRef cua_capture_window_image(uint32_t window_id, int32_t max_w, int32_t max_h);
extern uint32_t   cua_sl_window_parent(uint32_t wid);
extern bool       cua_sl_window_shown(uint32_t wid);

// One window frame at the video's size, before the cursor is drawn on it.
typedef struct {
    uint8_t *px; // BGRA, width * 4 bytes per row
    size_t   len;
    CGRect   content; // where the window sits in the frame
} CuaRecGrab;

static void cua_rec_grab_release(CuaRecGrab *g) {
    if (!g) return;
    free(g->px);
    free(g);
}

@interface CuaVideoRecorder : NSObject
@property (nonatomic, strong) AVAssetWriter *writer;
@property (nonatomic, strong) AVAssetWriterInput *input;
@property (nonatomic, strong) AVAssetWriterInputPixelBufferAdaptor *adaptor;
@property (nonatomic, assign) int32_t width;
@property (nonatomic, assign) int32_t height;
@property (nonatomic, assign) int64_t lastPtsMs;
@property (nonatomic, assign) int32_t frameCount;
@property (nonatomic, assign) bool started;
@property (nonatomic, assign) bool posterWritten;
@property (nonatomic, assign) CVPixelBufferRef lastBuffer;
// Window capture. `plan*` belongs to whoever is grabbing (one at a time), `lastGrab` to appending.
@property (nonatomic, assign) uint32_t planFor;
@property (nonatomic, assign) uint32_t planWindow;
@property (nonatomic, assign) int32_t planPid;
@property (nonatomic, assign) CFTimeInterval planAt;
@property (nonatomic, assign) CGRect planBounds;
@property (nonatomic, strong) NSArray<NSDictionary *> *planAttached;
@property (nonatomic, assign) CuaRecGrab *lastGrab;
@property (nonatomic, assign) float lastCursorX;
@property (nonatomic, assign) float lastCursorY;
@property (nonatomic, assign) bool lastRing;
@end

@implementation CuaVideoRecorder
- (void)dealloc {
    if (_lastBuffer) {
        CVPixelBufferRelease(_lastBuffer);
        _lastBuffer = NULL;
    }
    cua_rec_grab_release(_lastGrab);
}
@end

static void cua_rec_draw_cursor(CGContextRef ctx, CGFloat cx, CGFloat cy, bool click_ring) {
    CGContextSaveGState(ctx);
    if (click_ring) {
        CGContextSetRGBStrokeColor(ctx, 0.22, 0.78, 0.45, 0.85);
        CGContextSetLineWidth(ctx, 2.5);
        CGContextStrokeEllipseInRect(ctx, CGRectMake(cx - 14.0, cy - 14.0, 28.0, 28.0));
        CGContextSetRGBFillColor(ctx, 0.22, 0.78, 0.45, 0.20);
        CGContextFillEllipseInRect(ctx, CGRectMake(cx - 14.0, cy - 14.0, 28.0, 28.0));
    }
    // Crisp macOS-style pointer arrow (pointing up-left at (cx, cy); CG y-axis is bottom-up).
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathMoveToPoint(path, NULL, cx, cy);
    CGPathAddLineToPoint(path, NULL, cx, cy - 19.0);
    CGPathAddLineToPoint(path, NULL, cx + 4.8, cy - 14.4);
    CGPathAddLineToPoint(path, NULL, cx + 8.6, cy - 21.8);
    CGPathAddLineToPoint(path, NULL, cx + 11.4, cy - 20.4);
    CGPathAddLineToPoint(path, NULL, cx + 7.6, cy - 13.0);
    CGPathAddLineToPoint(path, NULL, cx + 14.2, cy - 13.0);
    CGPathCloseSubpath(path);

    CGColorRef shadow = CGColorCreateGenericRGB(0.0, 0.0, 0.0, 0.35);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0.0, -1.5), 3.0, shadow);
    CGContextAddPath(ctx, path);
    CGContextSetRGBFillColor(ctx, 0.08, 0.08, 0.10, 1.0);
    CGContextFillPath(ctx);
    if (shadow) CGColorRelease(shadow);

    CGContextSetShadowWithColor(ctx, CGSizeZero, 0.0, NULL);
    CGContextAddPath(ctx, path);
    CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.96);
    CGContextSetLineWidth(ctx, 1.6);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextStrokePath(ctx);

    CGPathRelease(path);
    CGContextRestoreGState(ctx);
}

static void cua_rec_save_poster_from_cgimage(CGImageRef img, const char *poster_path) {
    if (!img || !poster_path || !poster_path[0]) return;
    NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:poster_path]];
    if (!url) return;
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL(
        (__bridge CFURLRef)url, (__bridge CFStringRef)UTTypeJPEG.identifier, 1, NULL);
    if (!dest) return;
    NSDictionary *opts = @{ (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @(0.86) };
    CGImageDestinationAddImage(dest, img, (__bridge CFDictionaryRef)opts);
    CGImageDestinationFinalize(dest);
    CFRelease(dest);
}

static bool cua_rec_wait_ready(AVAssetWriterInput *input) {
    for (int i = 0; i < 80; i++) {
        if (input.readyForMoreMediaData) return true;
        usleep(2000);
    }
    return input.readyForMoreMediaData;
}

static bool cua_rec_push_buffer(CuaVideoRecorder *rec, CVPixelBufferRef pb, int64_t pts_ms) {
    if (!rec || !pb) return false;
    if (rec.writer.status == AVAssetWriterStatusFailed || rec.writer.status == AVAssetWriterStatusCancelled) {
        return false;
    }
    if (!rec.started) {
        if (![rec.writer startWriting]) return false;
        [rec.writer startSessionAtSourceTime:kCMTimeZero];
        rec.started = true;
    }
    if (!cua_rec_wait_ready(rec.input)) return false;

    int64_t clamped = pts_ms < 0 ? 0 : pts_ms;
    if (rec.frameCount > 0 && clamped <= rec.lastPtsMs) {
        clamped = rec.lastPtsMs + 16;
    }
    CMTime pts = CMTimeMake(clamped, 1000);
    BOOL ok = [rec.adaptor appendPixelBuffer:pb withPresentationTime:pts];
    if (ok) {
        rec.lastPtsMs = clamped;
        rec.frameCount += 1;
        if (rec.lastBuffer) CVPixelBufferRelease(rec.lastBuffer);
        rec.lastBuffer = CVPixelBufferRetain(pb);
    }
    return ok ? true : false;
}

void *cua_rec_open(const char *mp4_path, int32_t width, int32_t height, int32_t fps) {
    if (!mp4_path || !mp4_path[0]) return NULL;
    @autoreleasepool {
        int32_t w = width < 64 ? 1280 : (width > 1920 ? 1920 : width);
        int32_t h = height < 64 ? 720 : (height > 1200 ? 1200 : height);
        w &= ~1;
        h &= ~1;
        int32_t target_fps = fps < 1 ? 8 : (fps > 30 ? 30 : fps);

        NSString *path = [NSString stringWithUTF8String:mp4_path];
        if (!path) return NULL;
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        NSURL *url = [NSURL fileURLWithPath:path];

        NSError *err = nil;
        AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:url fileType:AVFileTypeMPEG4 error:&err];
        if (!writer || err) return NULL;
        writer.shouldOptimizeForNetworkUse = YES;

        NSInteger bitrate = (NSInteger)w * (NSInteger)h * 4;
        if (bitrate < 1800000) bitrate = 1800000;
        if (bitrate > 5000000) bitrate = 5000000;

        NSDictionary *settings = @{
            AVVideoCodecKey: AVVideoCodecTypeH264,
            AVVideoWidthKey: @(w),
            AVVideoHeightKey: @(h),
            AVVideoCompressionPropertiesKey: @{
                AVVideoAverageBitRateKey: @(bitrate),
                AVVideoExpectedSourceFrameRateKey: @(target_fps),
                AVVideoMaxKeyFrameIntervalKey: @(target_fps * 2),
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            },
        };
        AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                       outputSettings:settings];
        input.expectsMediaDataInRealTime = YES;
        if (![writer canAddInput:input]) return NULL;
        [writer addInput:input];

        NSDictionary *pbAttrs = @{
            (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (NSString *)kCVPixelBufferWidthKey: @(w),
            (NSString *)kCVPixelBufferHeightKey: @(h),
            (NSString *)kCVPixelBufferCGImageCompatibilityKey: @YES,
            (NSString *)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES,
        };
        AVAssetWriterInputPixelBufferAdaptor *adaptor =
            [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input
                                                                             sourcePixelBufferAttributes:pbAttrs];

        CuaVideoRecorder *rec = [[CuaVideoRecorder alloc] init];
        rec.writer = writer;
        rec.input = input;
        rec.adaptor = adaptor;
        rec.width = w;
        rec.height = h;
        rec.lastPtsMs = -1;
        return (__bridge_retained void *)rec;
    }
}

static CVPixelBufferRef cua_rec_alloc_pb(CuaVideoRecorder *rec) {
    CVPixelBufferRef pb = NULL;
    if (rec.adaptor.pixelBufferPool) {
        if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, rec.adaptor.pixelBufferPool, &pb) == kCVReturnSuccess) {
            return pb;
        }
    }
    NSDictionary *attrs = @{
        (NSString *)kCVPixelBufferCGImageCompatibilityKey: @YES,
        (NSString *)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES,
    };
    CVPixelBufferCreate(kCFAllocatorDefault, (size_t)rec.width, (size_t)rec.height,
        kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)attrs, &pb);
    return pb;
}

static bool cua_rec_append_cgimage(CuaVideoRecorder *rec, CGImageRef img, int64_t pts_ms,
                                   float cursor_x, float cursor_y, bool click_ring,
                                   const char *poster_path) {
    if (!rec || !img) return false;
    // Start writer before borrowing from adaptor pixelBufferPool.
    if (!rec.started) {
        if (![rec.writer startWriting]) return false;
        [rec.writer startSessionAtSourceTime:kCMTimeZero];
        rec.started = true;
    }
    CVPixelBufferRef pb = cua_rec_alloc_pb(rec);
    if (!pb) return false;

    CVPixelBufferLockBaseAddress(pb, 0);
    void *base = CVPixelBufferGetBaseAddress(pb);
    size_t bpr = CVPixelBufferGetBytesPerRow(pb);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        base, (size_t)rec.width, (size_t)rec.height, 8, bpr, cs,
        (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst));
    CGColorSpaceRelease(cs);

    bool ok = false;
    if (ctx) {
        // Dark neutral canvas behind aspect-fitted capture.
        CGContextSetRGBFillColor(ctx, 0.08, 0.08, 0.09, 1.0);
        CGContextFillRect(ctx, CGRectMake(0, 0, rec.width, rec.height));

        CGFloat iw = (CGFloat)CGImageGetWidth(img);
        CGFloat ih = (CGFloat)CGImageGetHeight(img);
        CGFloat rw = (CGFloat)rec.width;
        CGFloat rh = (CGFloat)rec.height;
        CGFloat scale = fmin(rw / fmax(iw, 1.0), rh / fmax(ih, 1.0));
        CGFloat dw = iw * scale;
        CGFloat dh = ih * scale;
        CGFloat dx = floor((rw - dw) * 0.5);
        CGFloat dy = floor((rh - dh) * 0.5);

        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
        CGContextDrawImage(ctx, CGRectMake(dx, dy, dw, dh), img);

        if (cursor_x >= 0.0f && cursor_x <= 1.0f && cursor_y >= 0.0f && cursor_y <= 1.0f) {
            CGFloat cx = dx + (CGFloat)cursor_x * dw;
            CGFloat cy = dy + (1.0 - (CGFloat)cursor_y) * dh; // top-down -> bottom-up CG
            cua_rec_draw_cursor(ctx, cx, cy, click_ring);
        }

        if (poster_path && poster_path[0] && !rec.posterWritten) {
            CGImageRef snap = CGBitmapContextCreateImage(ctx);
            if (snap) {
                cua_rec_save_poster_from_cgimage(snap, poster_path);
                CGImageRelease(snap);
                rec.posterWritten = true;
            }
        }
        CGContextRelease(ctx);
        CVPixelBufferUnlockBaseAddress(pb, 0);
        ok = cua_rec_push_buffer(rec, pb, pts_ms);
    } else {
        CVPixelBufferUnlockBaseAddress(pb, 0);
    }
    CVPixelBufferRelease(pb);
    return ok;
}

bool cua_rec_append_jpeg(void *handle, const uint8_t *jpeg_bytes, int32_t jpeg_len,
                         int64_t pts_ms, float cursor_x, float cursor_y,
                         bool click_ring, const char *poster_path) {
    if (!handle || !jpeg_bytes || jpeg_len <= 0) return false;
    @autoreleasepool {
        CuaVideoRecorder *rec = (__bridge CuaVideoRecorder *)handle;
        NSData *data = [NSData dataWithBytesNoCopy:(void *)jpeg_bytes length:(NSUInteger)jpeg_len freeWhenDone:NO];
        CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
        if (!src) return false;
        CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
        CFRelease(src);
        if (!img) return false;
        bool ok = cua_rec_append_cgimage(rec, img, pts_ms, cursor_x, cursor_y, click_ring, poster_path);
        CGImageRelease(img);
        return ok;
    }
}

// ── Window capture ───────────────────────────────────────────────────────────

#define CUA_REC_PLAN_S 0.1

static CGRect cua_rec_info_bounds(NSDictionary *info) {
    CGRect r = CGRectZero;
    NSDictionary *b = info[(id)kCGWindowBounds];
    if (b) CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)b, &r);
    return r;
}

// Decides which windows make up the frame: the one being recorded and what is attached to it
// (sheets, popovers, open menus). When the app closed that window, its frontmost other window
// takes over, until the recorded one is shown again.
static void cua_rec_plan(CuaVideoRecorder *rec, uint32_t wid) {
    CFTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (rec.planFor == wid && now - rec.planAt < CUA_REC_PLAN_S) return;
    if (rec.planFor != wid) rec.planPid = 0;
    rec.planFor = wid;
    rec.planAt = now;
    rec.planWindow = wid;
    rec.planAttached = nil;
    NSArray *all = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID)); // front to back
    NSDictionary *main = nil;
    for (NSDictionary *d in all) {
        if ([d[(id)kCGWindowNumber] unsignedIntValue] == wid) { main = d; break; }
    }
    if (main) rec.planPid = [main[(id)kCGWindowOwnerPID] intValue];
    if (rec.planPid <= 0) return;
    if (!main || !cua_sl_window_shown(wid)) {
        for (NSDictionary *d in all) {
            uint32_t w = [d[(id)kCGWindowNumber] unsignedIntValue];
            CGRect b = cua_rec_info_bounds(d);
            if ([d[(id)kCGWindowOwnerPID] intValue] != rec.planPid || [d[(id)kCGWindowLayer] intValue] != 0) continue;
            if (w == wid || b.size.width < 100 || b.size.height < 100 || [d[(id)kCGWindowAlpha] doubleValue] < 0.05) continue;
            if (!cua_sl_window_shown(w) || cua_sl_window_parent(w) != 0) continue;
            main = d;
            rec.planWindow = w;
            break;
        }
    }
    if (!main) return;
    rec.planBounds = cua_rec_info_bounds(main);
    bool main_on = [main[(id)kCGWindowIsOnscreen] boolValue];
    NSMutableArray *attached = [NSMutableArray array];
    for (NSDictionary *d in all) {
        uint32_t w = [d[(id)kCGWindowNumber] unsignedIntValue];
        if (w == rec.planWindow || [d[(id)kCGWindowOwnerPID] intValue] != rec.planPid) continue;
        if ([d[(id)kCGWindowAlpha] doubleValue] < 0.05 || !CGRectIntersectsRect(cua_rec_info_bounds(d), rec.planBounds)) continue;
        if (!cua_sl_window_shown(w)) continue;
        uint32_t parent = cua_sl_window_parent(w);
        // A sheet can hold its own popover: follow parents up to the recorded window.
        for (int hop = 0; hop < 4 && parent != 0 && parent != rec.planWindow; hop++) parent = cua_sl_window_parent(parent);
        bool menu = main_on && [d[(id)kCGWindowIsOnscreen] boolValue] && [d[(id)kCGWindowLayer] intValue] == CGWindowLevelForKey(kCGPopUpMenuWindowLevelKey);
        if (parent == rec.planWindow || menu) [attached insertObject:d atIndex:0]; // back to front
        if (attached.count >= 6) break;
    }
    rec.planAttached = attached;
}

// Captures `window_id` at the video's size. One grab at a time per recorder; safe to call while
// another thread appends. Free with cua_rec_free_grab or hand it to cua_rec_append_grab.
void *cua_rec_grab_window(void *handle, uint32_t window_id) {
    if (!handle || window_id == 0) return NULL;
    @autoreleasepool {
        CuaVideoRecorder *rec = (__bridge CuaVideoRecorder *)handle;
        cua_rec_plan(rec, window_id);
        CGImageRef img = cua_capture_window_image(rec.planWindow, rec.width, rec.height);
        if (!img) return NULL;

        size_t w = (size_t)rec.width, h = (size_t)rec.height;
        CuaRecGrab *g = calloc(1, sizeof(*g));
        if (g) {
            g->len = w * h * 4;
            g->px = calloc(1, g->len);
        }
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = (g && g->px) ? CGBitmapContextCreate(g->px, w, h, 8, w * 4, cs,
            (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst)) : NULL;
        CGColorSpaceRelease(cs);
        if (!ctx) {
            cua_rec_grab_release(g);
            CGImageRelease(img);
            return NULL;
        }
        CGContextSetRGBFillColor(ctx, 0.08, 0.08, 0.09, 1.0);
        CGContextFillRect(ctx, CGRectMake(0, 0, w, h));
        CGFloat iw = (CGFloat)CGImageGetWidth(img), ih = (CGFloat)CGImageGetHeight(img);
        CGFloat scale = fmin(w / fmax(iw, 1.0), h / fmax(ih, 1.0));
        g->content = CGRectMake(floor((w - iw * scale) * 0.5), floor((h - ih * scale) * 0.5), iw * scale, ih * scale);
        CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
        CGContextDrawImage(ctx, g->content, img);
        CGImageRelease(img);

        CGRect mb = rec.planBounds;
        for (NSDictionary *d in rec.planAttached) {
            if (mb.size.width < 1) break;
            CGImageRef part = cua_capture_window_image([d[(id)kCGWindowNumber] unsignedIntValue], rec.width, rec.height);
            if (!part) continue;
            CGRect b = cua_rec_info_bounds(d);
            CGFloat k = g->content.size.width / mb.size.width;
            CGRect dst = CGRectMake(g->content.origin.x + (b.origin.x - mb.origin.x) * k,
                                    CGRectGetMaxY(g->content) - (CGRectGetMaxY(b) - mb.origin.y) * k,
                                    b.size.width * k, b.size.height * k);
            CGContextSaveGState(ctx);
            CGContextSetShadow(ctx, CGSizeMake(0, -4), 14);
            CGContextDrawImage(ctx, dst, part);
            CGContextRestoreGState(ctx);
            CGImageRelease(part);
        }
        CGContextRelease(ctx);
        return g;
    }
}

void cua_rec_free_grab(void *grab) { cua_rec_grab_release((CuaRecGrab *)grab); }

// False when appending this grab would repeat the last window frame exactly.
bool cua_rec_grab_changed(void *handle, void *grab, float cursor_x, float cursor_y, bool click_ring) {
    if (!handle || !grab) return false;
    CuaVideoRecorder *rec = (__bridge CuaVideoRecorder *)handle;
    CuaRecGrab *g = grab, *last = rec.lastGrab;
    return !last || rec.lastCursorX != cursor_x || rec.lastCursorY != cursor_y || rec.lastRing != click_ring ||
           last->len != g->len || memcmp(last->px, g->px, g->len) != 0;
}

// Draws the cursor on `grab` and appends it. Takes ownership of `grab`.
bool cua_rec_append_grab(void *handle, void *grab, int64_t pts_ms, float cursor_x, float cursor_y,
                         bool click_ring, const char *poster_path) {
    if (!grab) return false;
    if (!handle) {
        cua_rec_free_grab(grab);
        return false;
    }
    @autoreleasepool {
        CuaVideoRecorder *rec = (__bridge CuaVideoRecorder *)handle;
        CuaRecGrab *g = grab;
        if (!rec.started) {
            if (![rec.writer startWriting]) {
                cua_rec_grab_release(g);
                return false;
            }
            [rec.writer startSessionAtSourceTime:kCMTimeZero];
            rec.started = true;
        }
        CVPixelBufferRef pb = cua_rec_alloc_pb(rec);
        if (!pb) {
            cua_rec_grab_release(g);
            return false;
        }
        CVPixelBufferLockBaseAddress(pb, 0);
        uint8_t *base = CVPixelBufferGetBaseAddress(pb);
        size_t bpr = CVPixelBufferGetBytesPerRow(pb), row = (size_t)rec.width * 4;
        for (size_t y = 0; y < (size_t)rec.height; y++) memcpy(base + y * bpr, g->px + y * row, row);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(base, (size_t)rec.width, (size_t)rec.height, 8, bpr, cs,
            (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst));
        CGColorSpaceRelease(cs);
        if (ctx) {
            if (cursor_x >= 0.0f && cursor_x <= 1.0f && cursor_y >= 0.0f && cursor_y <= 1.0f) {
                cua_rec_draw_cursor(ctx, g->content.origin.x + cursor_x * g->content.size.width,
                                    CGRectGetMaxY(g->content) - cursor_y * g->content.size.height, click_ring);
            }
            if (poster_path && poster_path[0] && !rec.posterWritten) {
                CGImageRef snap = CGBitmapContextCreateImage(ctx);
                if (snap) {
                    cua_rec_save_poster_from_cgimage(snap, poster_path);
                    CGImageRelease(snap);
                    rec.posterWritten = true;
                }
            }
            CGContextRelease(ctx);
        }
        CVPixelBufferUnlockBaseAddress(pb, 0);
        bool ok = cua_rec_push_buffer(rec, pb, pts_ms);
        CVPixelBufferRelease(pb);
        cua_rec_grab_release(rec.lastGrab);
        rec.lastGrab = g;
        rec.lastCursorX = cursor_x;
        rec.lastCursorY = cursor_y;
        rec.lastRing = click_ring;
        return ok;
    }
}

bool cua_rec_append_solid_frame(void *handle, uint32_t rgba, int64_t pts_ms, const char *poster_path) {
    if (!handle) return false;
    @autoreleasepool {
        CuaVideoRecorder *rec = (__bridge CuaVideoRecorder *)handle;
        if (!rec.started) {
            if (![rec.writer startWriting]) return false;
            [rec.writer startSessionAtSourceTime:kCMTimeZero];
            rec.started = true;
        }
        CVPixelBufferRef pb = cua_rec_alloc_pb(rec);
        if (!pb) return false;
        CVPixelBufferLockBaseAddress(pb, 0);
        void *base = CVPixelBufferGetBaseAddress(pb);
        size_t bpr = CVPixelBufferGetBytesPerRow(pb);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(
            base, (size_t)rec.width, (size_t)rec.height, 8, bpr, cs,
            (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst));
        CGColorSpaceRelease(cs);
        bool ok = false;
        if (ctx) {
            CGFloat r = (CGFloat)((rgba >> 24) & 0xFF) / 255.0;
            CGFloat g = (CGFloat)((rgba >> 16) & 0xFF) / 255.0;
            CGFloat b = (CGFloat)((rgba >> 8) & 0xFF) / 255.0;
            CGFloat a = (CGFloat)(rgba & 0xFF) / 255.0;
            CGContextSetRGBFillColor(ctx, r, g, b, a);
            CGContextFillRect(ctx, CGRectMake(0, 0, rec.width, rec.height));
            if (poster_path && poster_path[0] && !rec.posterWritten) {
                CGImageRef snap = CGBitmapContextCreateImage(ctx);
                if (snap) {
                    cua_rec_save_poster_from_cgimage(snap, poster_path);
                    CGImageRelease(snap);
                    rec.posterWritten = true;
                }
            }
            CGContextRelease(ctx);
            CVPixelBufferUnlockBaseAddress(pb, 0);
            ok = cua_rec_push_buffer(rec, pb, pts_ms);
        } else {
            CVPixelBufferUnlockBaseAddress(pb, 0);
        }
        CVPixelBufferRelease(pb);
        return ok;
    }
}

bool cua_rec_close(void *handle, int64_t end_pts_ms) {
    if (!handle) return false;
    @autoreleasepool {
        CuaVideoRecorder *rec = (__bridge_transfer CuaVideoRecorder *)handle;
        if (!rec.started || rec.frameCount == 0) {
            [rec.writer cancelWriting];
            return false;
        }
        if (rec.lastBuffer && end_pts_ms > rec.lastPtsMs + 40) {
            (void)cua_rec_push_buffer(rec, rec.lastBuffer, end_pts_ms);
        }
        [rec.input markAsFinished];
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [rec.writer finishWritingWithCompletionHandler:^{
            dispatch_semaphore_signal(sem);
        }];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)));
        return rec.writer.status == AVAssetWriterStatusCompleted;
    }
}
