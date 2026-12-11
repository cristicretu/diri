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
@end

@implementation CuaVideoRecorder
- (void)dealloc {
    if (_lastBuffer) {
        CVPixelBufferRelease(_lastBuffer);
        _lastBuffer = NULL;
    }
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

bool cua_rec_append_window(void *handle, uint32_t window_id, int64_t pts_ms,
                           float cursor_x, float cursor_y, bool click_ring,
                           const char *poster_path) {
    if (!handle || window_id == 0) return false;
    uint8_t *jpeg = NULL;
    int32_t w = 0, h = 0;
    int32_t len = cua_hal_capture_window_jpeg(window_id, 1280, 86, NULL, 0, &jpeg, &w, &h);
    if (len <= 0 || !jpeg) return false;
    bool ok = cua_rec_append_jpeg(handle, jpeg, len, pts_ms, cursor_x, cursor_y, click_ring, poster_path);
    cua_hal_free_bytes(jpeg);
    return ok;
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
