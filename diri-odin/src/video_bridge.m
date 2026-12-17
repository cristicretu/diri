// Native macOS hardware-decoded MP4 video player bridge for Diri Odin's
// inline chaptered QA recording modal (`cua_recording_ui.odin`).
// Decodes H.264 frames via AVPlayer + AVPlayerItemVideoOutput directly into
// an MTLTexture (`MTLPixelFormatBGRA8Unorm`) so the video renders inside Odin's
// Metal Draw_List with rounded corners, chapter pills, and 120 Hz scrubbing.

#import <AVFoundation/AVFoundation.h>
#import <Cocoa/Cocoa.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

extern id<MTLDevice> diri_os_get_metal_device(void);

static AVPlayer *g_vid_player = nil;
static AVPlayerItem *g_vid_item = nil;
static AVPlayerItemVideoOutput *g_vid_output = nil;
static id<MTLTexture> g_vid_tex = nil;
static float g_vid_rate = 1.0f;
static float g_vid_w = 0.0f;
static float g_vid_h = 0.0f;
static double g_vid_dur_ms = 0.0;
static bool g_vid_want_play = false;

id<MTLTexture> diri_os_video_texture(void) {
    return g_vid_tex;
}

void diri_os_video_close(void) {
    @autoreleasepool {
        if (g_vid_player) {
            [g_vid_player pause];
            [g_vid_player replaceCurrentItemWithPlayerItem:nil];
        }
        g_vid_player = nil;
        g_vid_item = nil;
        g_vid_output = nil;
        g_vid_tex = nil;
        g_vid_w = 0.0f;
        g_vid_h = 0.0f;
        g_vid_dur_ms = 0.0;
        g_vid_want_play = false;
        g_vid_rate = 1.0f;
    }
}

bool diri_os_video_open(const char *path) {
    diri_os_video_close();
    if (!path || !path[0]) return false;
    @autoreleasepool {
        NSString *ns = [NSString stringWithUTF8String:path];
        if (!ns || ![[NSFileManager defaultManager] fileExistsAtPath:ns]) return false;
        NSURL *url = [NSURL fileURLWithPath:ns];
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
        AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];

        NSDictionary *attrs = @{
            (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
        };
        AVPlayerItemVideoOutput *out = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:attrs];
        [item addOutput:out];

        AVPlayer *player = [AVPlayer playerWithPlayerItem:item];
        player.muted = YES;
        player.actionAtItemEnd = AVPlayerActionAtItemEndPause;

        g_vid_item = item;
        g_vid_output = out;
        g_vid_player = player;
        g_vid_rate = 1.0f;
        g_vid_want_play = true;
        [player play];
        return true;
    }
}

void diri_os_video_set_playing(bool playing) {
    if (!g_vid_player) return;
    @autoreleasepool {
        g_vid_want_play = playing;
        if (playing) {
            // If sitting at end, restart from 0.
            if (g_vid_dur_ms > 100.0) {
                CMTime cur = [g_vid_player currentTime];
                double cur_ms = CMTIME_IS_NUMERIC(cur) ? CMTimeGetSeconds(cur) * 1000.0 : 0.0;
                if (cur_ms >= g_vid_dur_ms - 80.0) {
                    [g_vid_player seekToTime:kCMTimeZero toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
                }
            }
            g_vid_player.rate = g_vid_rate;
        } else {
            [g_vid_player pause];
        }
    }
}

void diri_os_video_seek_ms(double ms) {
    if (!g_vid_player) return;
    @autoreleasepool {
        if (ms < 0.0) ms = 0.0;
        if (g_vid_dur_ms > 0.0 && ms > g_vid_dur_ms) ms = g_vid_dur_ms;
        CMTime t = CMTimeMakeWithSeconds(ms / 1000.0, 1000);
        [g_vid_player seekToTime:t toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    }
}

void diri_os_video_set_rate(float rate) {
    if (rate < 0.25f) rate = 0.25f;
    if (rate > 4.0f) rate = 4.0f;
    g_vid_rate = rate;
    if (g_vid_player && g_vid_player.rate > 0.0f) {
        g_vid_player.rate = rate;
    }
}

void diri_os_video_set_muted(bool muted) {
    if (g_vid_player) {
        g_vid_player.muted = muted ? YES : NO;
    }
}

// Any thread: extracts a single poster frame from a local video into premultiplied RGBA8 pixels
// for the shared image atlas (diri_os_image_slot), respecting track orientation metadata.
bool diri_video_decode_poster(
    const char *path,
    float max_w,
    float max_h,
    uint8_t **out_rgba,
    int32_t *out_pw,
    int32_t *out_ph,
    float *out_nat_w,
    float *out_nat_h
) {
    if (out_rgba) *out_rgba = NULL;
    if (out_pw) *out_pw = 0;
    if (out_ph) *out_ph = 0;
    if (out_nat_w) *out_nat_w = 0;
    if (out_nat_h) *out_nat_h = 0;
    if (!path || !path[0]) return false;

    @autoreleasepool {
        NSString *ns = [NSString stringWithUTF8String:path];
        if (!ns || ![[NSFileManager defaultManager] fileExistsAtPath:ns]) return false;
        NSURL *url = [NSURL fileURLWithPath:ns];
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @NO }];
        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        gen.maximumSize = CGSizeMake(max_w > 0 ? max_w : 1280.0, max_h > 0 ? max_h : 960.0);
        gen.requestedTimeToleranceBefore = CMTimeMakeWithSeconds(0.5, 600);
        gen.requestedTimeToleranceAfter = CMTimeMakeWithSeconds(0.5, 600);

        CGImageRef cg = NULL;
        NSError *err = nil;
        CMTime t0 = CMTimeMakeWithSeconds(0.15, 600);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        cg = [gen copyCGImageAtTime:t0 actualTime:NULL error:&err];
        if (!cg) {
            err = nil;
            cg = [gen copyCGImageAtTime:kCMTimeZero actualTime:NULL error:&err];
        }
#pragma clang diagnostic pop
        if (!cg) return false;

        CGFloat nat_w = (CGFloat)CGImageGetWidth(cg);
        CGFloat nat_h = (CGFloat)CGImageGetHeight(cg);
        if (nat_w <= 0 || nat_h <= 0) {
            CGImageRelease(cg);
            return false;
        }
        CGFloat sc = 1.0;
        if (max_w > 0 && nat_w > max_w) sc = fmin(sc, max_w / nat_w);
        if (max_h > 0 && nat_h > max_h) sc = fmin(sc, max_h / nat_h);
        int32_t pw = (int32_t)fmax(16.0, round(nat_w * sc));
        int32_t ph = (int32_t)fmax(16.0, round(nat_h * sc));

        uint8_t *rgba = calloc((size_t)pw * (size_t)ph * 4, 1);
        if (!rgba) {
            CGImageRelease(cg);
            return false;
        }
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(
            rgba, (size_t)pw, (size_t)ph, 8, (size_t)(pw * 4),
            cs, (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big)
        );
        CGColorSpaceRelease(cs);
        if (ctx) {
            CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
            CGContextDrawImage(ctx, CGRectMake(0, 0, pw, ph), cg);
            CGContextRelease(ctx);
        } else {
            free(rgba);
            CGImageRelease(cg);
            return false;
        }
        CGImageRelease(cg);
        if (out_rgba) *out_rgba = rgba; else free(rgba);
        if (out_pw) *out_pw = pw;
        if (out_ph) *out_ph = ph;
        if (out_nat_w) *out_nat_w = (float)nat_w;
        if (out_nat_h) *out_nat_h = (float)nat_h;
        return true;
    }
}

static void video_upload_pixel_buffer(CVPixelBufferRef pb) {
    id<MTLDevice> dev = diri_os_get_metal_device();
    if (!dev || !pb) return;
    size_t w = CVPixelBufferGetWidth(pb);
    size_t h = CVPixelBufferGetHeight(pb);
    if (w < 1 || h < 1 || w > 8192 || h > 8192) return;

    if (!g_vid_tex || g_vid_tex.width != w || g_vid_tex.height != h) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:w height:h mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModeShared;
        g_vid_tex = [dev newTextureWithDescriptor:td];
    }
    if (!g_vid_tex) return;

    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    void *base = CVPixelBufferGetBaseAddress(pb);
    size_t bpr = CVPixelBufferGetBytesPerRow(pb);
    if (base && bpr >= w * 4) {
        [g_vid_tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:base bytesPerRow:bpr];
        g_vid_w = (float)w;
        g_vid_h = (float)h;
    }
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
}

bool diri_os_video_poll(double *out_time_ms, double *out_dur_ms, float *out_w, float *out_h, bool *out_playing) {
    if (out_time_ms) *out_time_ms = 0.0;
    if (out_dur_ms) *out_dur_ms = 0.0;
    if (out_w) *out_w = g_vid_w;
    if (out_h) *out_h = g_vid_h;
    if (out_playing) *out_playing = false;
    if (!g_vid_player || !g_vid_output || !g_vid_item) return false;

    @autoreleasepool {
        CMTime dur = g_vid_item.duration;
        if (CMTIME_IS_NUMERIC(dur)) {
            double d = CMTimeGetSeconds(dur) * 1000.0;
            if (d > 0.0) g_vid_dur_ms = d;
        }
        CMTime now = [g_vid_player currentTime];
        double cur_ms = CMTIME_IS_NUMERIC(now) ? CMTimeGetSeconds(now) * 1000.0 : 0.0;
        if (cur_ms < 0.0) cur_ms = 0.0;

        bool got_new = false;
        if (CMTIME_IS_NUMERIC(now) && [g_vid_output hasNewPixelBufferForItemTime:now]) {
            CMTime disp = kCMTimeInvalid;
            CVPixelBufferRef pb = [g_vid_output copyPixelBufferForItemTime:now itemTimeForDisplay:&disp];
            if (pb) {
                video_upload_pixel_buffer(pb);
                CVPixelBufferRelease(pb);
                got_new = true;
            }
        }
        // Fallback when paused right after open/seek before first display tick:
        if (!g_vid_tex && CMTIME_IS_NUMERIC(now)) {
            CMTime disp = kCMTimeInvalid;
            CVPixelBufferRef pb = [g_vid_output copyPixelBufferForItemTime:now itemTimeForDisplay:&disp];
            if (pb) {
                video_upload_pixel_buffer(pb);
                CVPixelBufferRelease(pb);
                got_new = true;
            }
        }

        bool playing = g_vid_player.rate > 0.001f;
        if (out_time_ms) *out_time_ms = cur_ms;
        if (out_dur_ms) *out_dur_ms = g_vid_dur_ms;
        if (out_w) *out_w = g_vid_w;
        if (out_h) *out_h = g_vid_h;
        if (out_playing) *out_playing = playing;
        return got_new || playing || (g_vid_tex == nil);
    }
}

void diri_os_reveal_in_finder(const char *path) {
    if (!path || !path[0]) return;
    @autoreleasepool {
        NSString *ns = [NSString stringWithUTF8String:path];
        if (!ns) return;
        NSURL *url = [NSURL fileURLWithPath:ns];
        if (url) {
            [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[url]];
        }
    }
}
