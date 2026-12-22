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
#include <dlfcn.h>
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

// Lazy-loaded media framework symbols so AVFoundation/CoreMedia/CoreVideo never load at app launch.
static Float64 (*p_CMTimeGetSeconds)(CMTime) = NULL;
static CMTime (*p_CMTimeMakeWithSeconds)(Float64, int32_t) = NULL;
static CMTime g_cm_time_zero = {0};
static CMTime g_cm_time_invalid = {0};

static size_t (*p_CVPixelBufferGetWidth)(CVPixelBufferRef) = NULL;
static size_t (*p_CVPixelBufferGetHeight)(CVPixelBufferRef) = NULL;
static CVReturn (*p_CVPixelBufferLockBaseAddress)(CVPixelBufferRef, CVPixelBufferLockFlags) = NULL;
static void *(*p_CVPixelBufferGetBaseAddress)(CVPixelBufferRef) = NULL;
static size_t (*p_CVPixelBufferGetBytesPerRow)(CVPixelBufferRef) = NULL;
static CVReturn (*p_CVPixelBufferUnlockBaseAddress)(CVPixelBufferRef, CVPixelBufferLockFlags) = NULL;
static void (*p_CVPixelBufferRelease)(CVPixelBufferRef) = NULL;
static CFStringRef g_cv_key_pixel_fmt = NULL;
static CFStringRef g_cv_key_metal_compat = NULL;

static bool ensure_video_frameworks_loaded(void) {
    static bool ok = false;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h_av = dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY | RTLD_GLOBAL);
        void *h_cm = dlopen("/System/Library/Frameworks/CoreMedia.framework/CoreMedia", RTLD_LAZY | RTLD_GLOBAL);
        void *h_cv = dlopen("/System/Library/Frameworks/CoreVideo.framework/CoreVideo", RTLD_LAZY | RTLD_GLOBAL);
        if (!h_av || !h_cm || !h_cv) return;
        p_CMTimeGetSeconds = dlsym(h_cm, "CMTimeGetSeconds");
        p_CMTimeMakeWithSeconds = dlsym(h_cm, "CMTimeMakeWithSeconds");
        const CMTime *tz = (const CMTime *)dlsym(h_cm, "kCMTimeZero");
        const CMTime *ti = (const CMTime *)dlsym(h_cm, "kCMTimeInvalid");
        if (tz) g_cm_time_zero = *tz;
        if (ti) g_cm_time_invalid = *ti;

        p_CVPixelBufferGetWidth = dlsym(h_cv, "CVPixelBufferGetWidth");
        p_CVPixelBufferGetHeight = dlsym(h_cv, "CVPixelBufferGetHeight");
        p_CVPixelBufferLockBaseAddress = dlsym(h_cv, "CVPixelBufferLockBaseAddress");
        p_CVPixelBufferGetBaseAddress = dlsym(h_cv, "CVPixelBufferGetBaseAddress");
        p_CVPixelBufferGetBytesPerRow = dlsym(h_cv, "CVPixelBufferGetBytesPerRow");
        p_CVPixelBufferUnlockBaseAddress = dlsym(h_cv, "CVPixelBufferUnlockBaseAddress");
        p_CVPixelBufferRelease = dlsym(h_cv, "CVPixelBufferRelease");
        const CFStringRef *kpf = (const CFStringRef *)dlsym(h_cv, "kCVPixelBufferPixelFormatTypeKey");
        const CFStringRef *kmc = (const CFStringRef *)dlsym(h_cv, "kCVPixelBufferMetalCompatibilityKey");
        if (kpf) g_cv_key_pixel_fmt = *kpf;
        if (kmc) g_cv_key_metal_compat = *kmc;

        ok = p_CMTimeGetSeconds && p_CMTimeMakeWithSeconds && tz && ti &&
             p_CVPixelBufferGetWidth && p_CVPixelBufferGetHeight &&
             p_CVPixelBufferLockBaseAddress && p_CVPixelBufferGetBaseAddress &&
             p_CVPixelBufferGetBytesPerRow && p_CVPixelBufferUnlockBaseAddress &&
             p_CVPixelBufferRelease && g_cv_key_pixel_fmt && g_cv_key_metal_compat &&
             NSClassFromString(@"AVPlayer") != Nil;
    });
    return ok;
}

extern id<MTLDevice> diri_os_get_metal_device(void);
extern bool diri_os_window_is_shown(void);

static AVPlayer *g_vid_player = nil;
static AVPlayerItem *g_vid_item = nil;
static AVPlayerItemVideoOutput *g_vid_output = nil;
static id<MTLTexture> g_vid_tex = nil;
static float g_vid_rate = 1.0f;
static float g_vid_w = 0.0f;
static float g_vid_h = 0.0f;
static double g_vid_dur_ms = 0.0;
static bool g_vid_want_play = false;

// While paused nothing else asks for a frame, so a seek is followed until its picture has landed.
static uint32_t g_vid_seek_id = 0;
static double g_vid_seek_at = 0.0;           // where the last seek goes: the time shown until it lands
static _Atomic uint32_t g_vid_seek_done = 0; // set on whatever thread AVFoundation finishes on
static int g_vid_settle = 0; // polls left to wait for the frame of the last seek
static id g_vid_hidden_obs = nil;
static uint32_t g_vid_frames = 0; // decoded and shown, for tests

uint32_t diri_os_video_frames(void) { return g_vid_frames; }

static bool video_seeking(void) { return atomic_load(&g_vid_seek_done) != g_vid_seek_id; }

static void video_seek_to(double ms) {
    uint32_t seek = ++g_vid_seek_id;
    g_vid_seek_at = ms;
    g_vid_settle = 12;
    [g_vid_player seekToTime:p_CMTimeMakeWithSeconds(ms / 1000.0, 1000)
             toleranceBefore:g_cm_time_zero
              toleranceAfter:g_cm_time_zero
           completionHandler:^(BOOL finished) {
        // A seek replaced by a newer one ends too, unfinished, and may be heard of late.
        uint32_t done = atomic_load(&g_vid_seek_done);
        while ((int32_t)(seek - done) > 0 && !atomic_compare_exchange_weak(&g_vid_seek_done, &done, seek)) {}
        (void)finished;
    }];
}

// A path, a file:// URL or a web address.
static NSURL *video_url(const char *path) {
    NSString *ns = path && path[0] ? [NSString stringWithUTF8String:path] : nil;
    if (!ns) return nil;
    if ([ns hasPrefix:@"https://"] || [ns hasPrefix:@"http://"]) return [NSURL URLWithString:ns];
    NSURL *url = [ns hasPrefix:@"file://"] ? [NSURL URLWithString:ns] : [NSURL fileURLWithPath:ns];
    return url.path && [[NSFileManager defaultManager] fileExistsAtPath:url.path] ? url : nil;
}

// Lengths read along with the posters, so a video can say how long it is before it is played.
#define VIDEO_LENS 64
static struct { uint64_t key; double ms; } g_vid_lens[VIDEO_LENS];
static os_unfair_lock g_vid_lens_mu = OS_UNFAIR_LOCK_INIT;

static uint64_t video_key(const char *s) {
    uint64_t h = 0xcbf29ce484222325ULL;
    for (; *s; s++) h = (h ^ (uint8_t)*s) * 0x100000001b3ULL;
    return h | 1;
}

static void video_note_length(const char *path, double ms) {
    uint64_t k = video_key(path);
    os_unfair_lock_lock(&g_vid_lens_mu);
    g_vid_lens[k % VIDEO_LENS].key = k;
    g_vid_lens[k % VIDEO_LENS].ms = ms;
    os_unfair_lock_unlock(&g_vid_lens_mu);
}

double diri_os_video_length_ms(const char *path) {
    if (!path || !path[0]) return 0.0;
    uint64_t k = video_key(path);
    os_unfair_lock_lock(&g_vid_lens_mu);
    double ms = g_vid_lens[k % VIDEO_LENS].key == k ? g_vid_lens[k % VIDEO_LENS].ms : 0.0;
    os_unfair_lock_unlock(&g_vid_lens_mu);
    return ms;
}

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
        atomic_store(&g_vid_seek_done, g_vid_seek_id);
        g_vid_settle = 0;
        if (g_vid_hidden_obs) [[NSNotificationCenter defaultCenter] removeObserver:g_vid_hidden_obs];
        g_vid_hidden_obs = nil;
    }
}

void diri_os_video_set_playing(bool playing);

bool diri_os_video_open(const char *path) {
    diri_os_video_close();
    if (!path || !path[0] || !ensure_video_frameworks_loaded()) return false;
    @autoreleasepool {
        NSURL *url = video_url(path);
        if (!url) return false;
        Class cls_asset = NSClassFromString(@"AVURLAsset");
        Class cls_item = NSClassFromString(@"AVPlayerItem");
        Class cls_out = NSClassFromString(@"AVPlayerItemVideoOutput");
        Class cls_player = NSClassFromString(@"AVPlayer");
        if (!cls_asset || !cls_item || !cls_out || !cls_player) return false;
        AVURLAsset *asset = [(id)cls_asset URLAssetWithURL:url options:nil];
        AVPlayerItem *item = [(id)cls_item playerItemWithAsset:asset];

        NSDictionary *attrs = @{
            (__bridge NSString *)g_cv_key_pixel_fmt: @(kCVPixelFormatType_32BGRA),
            (__bridge NSString *)g_cv_key_metal_compat: @YES,
        };
        AVPlayerItemVideoOutput *out = [[cls_out alloc] initWithPixelBufferAttributes:attrs];
        [item addOutput:out];
        // The output hands over frames as stored. A phone's portrait video is stored on its side, with a
        // turn the poster already applies. Local files only: reading the track of a web video waits for it.
        if (url.isFileURL) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            AVAssetTrack *track = [asset tracksWithMediaType:@"vide"].firstObject;
            if (track && !CGAffineTransformIsIdentity(track.preferredTransform)) {
                item.videoComposition = [(id)NSClassFromString(@"AVVideoComposition") videoCompositionWithPropertiesOfAsset:asset];
            }
#pragma clang diagnostic pop
        }

        AVPlayer *player = [(id)cls_player playerWithPlayerItem:item];
        player.muted = YES;
        player.actionAtItemEnd = AVPlayerActionAtItemEndPause;

        g_vid_item = item;
        g_vid_output = out;
        g_vid_player = player;
        g_vid_rate = 1.0f;
        g_vid_want_play = true;
        // Nothing is drawn while the window is closed, minimised or hidden: no sound from it either.
        g_vid_hidden_obs = [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowDidChangeOcclusionStateNotification
                                                                             object:nil
                                                                              queue:[NSOperationQueue mainQueue]
                                                                         usingBlock:^(NSNotification *note) {
            (void)note;
            if (!diri_os_window_is_shown()) diri_os_video_set_playing(false);
        }];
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
                double cur_ms = CMTIME_IS_NUMERIC(cur) ? p_CMTimeGetSeconds(cur) * 1000.0 : 0.0;
                if (video_seeking()) cur_ms = g_vid_seek_at;
                if (cur_ms >= g_vid_dur_ms - 80.0) {
                    video_seek_to(0.0);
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
        video_seek_to(ms);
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
        if (!ensure_video_frameworks_loaded()) return false;
        NSURL *url = video_url(path);
        if (!url) return false;
        Class av_url_asset_cls = NSClassFromString(@"AVURLAsset");
        Class av_img_gen_cls = NSClassFromString(@"AVAssetImageGenerator");
        if (!av_url_asset_cls || !av_img_gen_cls) return false;
        AVURLAsset *asset = [av_url_asset_cls URLAssetWithURL:url options:@{ @"AVURLAssetPreferPreciseDurationAndTimingKey": @NO }];
        AVAssetImageGenerator *gen = [av_img_gen_cls assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        gen.maximumSize = CGSizeMake(max_w > 0 ? max_w : 1280.0, max_h > 0 ? max_h : 960.0);
        gen.requestedTimeToleranceBefore = p_CMTimeMakeWithSeconds(0.5, 600);
        gen.requestedTimeToleranceAfter = p_CMTimeMakeWithSeconds(0.5, 600);

        CGImageRef cg = NULL;
        NSError *err = nil;
        CMTime t0 = p_CMTimeMakeWithSeconds(0.15, 600);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        cg = [gen copyCGImageAtTime:t0 actualTime:NULL error:&err];
        if (!cg) {
            err = nil;
            cg = [gen copyCGImageAtTime:g_cm_time_zero actualTime:NULL error:&err];
        }
#pragma clang diagnostic pop
        if (!cg) return false;
        CMTime len = asset.duration; // read with the frame above
        if (CMTIME_IS_NUMERIC(len)) video_note_length(path, p_CMTimeGetSeconds(len) * 1000.0);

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
    size_t w = p_CVPixelBufferGetWidth(pb);
    size_t h = p_CVPixelBufferGetHeight(pb);
    if (w < 1 || h < 1 || w > 8192 || h > 8192) return;

    if (!g_vid_tex || g_vid_tex.width != w || g_vid_tex.height != h) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:w height:h mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModeShared;
        g_vid_tex = [dev newTextureWithDescriptor:td];
    }
    if (!g_vid_tex) return;

    p_CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    void *base = p_CVPixelBufferGetBaseAddress(pb);
    size_t bpr = p_CVPixelBufferGetBytesPerRow(pb);
    if (base && bpr >= w * 4) {
        [g_vid_tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:base bytesPerRow:bpr];
        g_vid_w = (float)w;
        g_vid_h = (float)h;
        g_vid_frames++;
    }
    p_CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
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
            double d = p_CMTimeGetSeconds(dur) * 1000.0;
            if (d > 0.0) g_vid_dur_ms = d;
        }
        CMTime now = [g_vid_player currentTime];
        double cur_ms = CMTIME_IS_NUMERIC(now) ? p_CMTimeGetSeconds(now) * 1000.0 : 0.0;
        if (cur_ms < 0.0) cur_ms = 0.0;
        if (video_seeking()) cur_ms = g_vid_seek_at;

        bool got_new = false;
        if (CMTIME_IS_NUMERIC(now) && [g_vid_output hasNewPixelBufferForItemTime:now]) {
            CMTime disp = g_cm_time_invalid;
            CVPixelBufferRef pb = [g_vid_output copyPixelBufferForItemTime:now itemTimeForDisplay:&disp];
            if (pb) {
                video_upload_pixel_buffer(pb);
                p_CVPixelBufferRelease(pb);
                got_new = true;
            }
        }
        // Fallback when paused right after open/seek before first display tick:
        if (!g_vid_tex && CMTIME_IS_NUMERIC(now)) {
            CMTime disp = g_cm_time_invalid;
            CVPixelBufferRef pb = [g_vid_output copyPixelBufferForItemTime:now itemTimeForDisplay:&disp];
            if (pb) {
                video_upload_pixel_buffer(pb);
                p_CVPixelBufferRelease(pb);
                got_new = true;
            }
        }

        bool playing = g_vid_player.rate > 0.001f;
        if (out_time_ms) *out_time_ms = cur_ms;
        if (out_dur_ms) *out_dur_ms = g_vid_dur_ms;
        if (out_w) *out_w = g_vid_w;
        if (out_h) *out_h = g_vid_h;
        if (out_playing) *out_playing = playing;
        bool seeking = video_seeking();
        if (!seeking && g_vid_settle > 0) g_vid_settle = got_new ? 0 : g_vid_settle - 1;
        return got_new || playing || g_vid_tex == nil || seeking || g_vid_settle > 0;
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
