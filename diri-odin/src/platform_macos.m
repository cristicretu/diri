// Minimal macOS native platform host (~390 LOC):
// Direct Metal (zero-copy unified MTLBuffer, 1 draw call, 0 Hz idle, instant on NSEvent),
// CoreText dynamic LRU R8 glyph atlas (SF Pro + PingFang SC CJK + SF Mono tabular),
// NSTextInputClient (Spanish dead keys + Chinese Pinyin IME positioned at caret),
// and native macOS NSMenu + RSS/frame-latency telemetry.

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/QuartzCore.h>
#import <ImageIO/ImageIO.h>
#include <stdatomic.h>
#include <os/lock.h>
#include <pthread.h>
#include <signal.h>
#include <fcntl.h>
#include <sys/sysctl.h>
#import <CoreText/CoreText.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
#include <unistd.h>
#include <errno.h>
#include <sys/stat.h>
#include <stdlib.h>
#include <malloc/malloc.h>
#include <sys/mman.h>
#include <string.h>
#include <stdio.h>
#include <math.h>
#include <sqlite3.h>
#include <dlfcn.h>
#include <libproc.h>
#include <sys/resource.h>
#include "platform.h"
#include "wave_bridge.h"
#include "../build/shader_src.h"

extern int32_t diri_posix_mkdir_0700(const char *path);
extern int32_t diri_atomic_write_file(const char *path, const uint8_t *data, int32_t len);

#define MAX_QUADS 16384
#define MAX_EVENTS 128
#define ATLAS_SIZE 2048
#define IMG_ATLAS_SIZE 2048
#define MAX_CACHED_IMAGES 64
#define GLYPH_TABLE_BITS 14 // more than the atlas holds, so running out of space is what empties it
#define GLYPH_TABLE_CAP (1 << GLYPH_TABLE_BITS)

typedef struct {
    uint64_t key;
    DiriGlyph glyph;
    uint32_t last_used;
    bool occupied;
} GlyphEntry;

typedef struct {
    char url[512];
    int32_t state; // 0 = empty, 1 = loading, 2 = ready, -1 = failed
    float nat_w, nat_h;
    float u0, v0, u1, v1;
} ImageCacheEntry;

static id<MTLDevice> g_device = nil;
static id<MTLCommandQueue> g_queue = nil;
static id<MTLRenderPipelineState> g_pipeline = nil;
static id<MTLBuffer> g_quad_buf = nil;
static id<MTLTexture> g_atlas_tex = nil;
static id<MTLSamplerState> g_sampler = nil;
static id<MTLTexture> g_img_tex = nil;
static id<MTLTexture> g_img_placeholder_tex = nil;
static id<MTLTexture> g_snap_tex = nil; // browser snapshot drawn while an overlay covers a WKWebView
extern id<MTLTexture> diri_os_video_texture(void);
id<MTLDevice> diri_os_get_metal_device(void) { return g_device; }
static id<MTLSamplerState> g_img_sampler = nil;

static ImageCacheEntry g_img_cache[MAX_CACHED_IMAGES];
static bool g_headless_images_inline = false; // diri_os_headless_init: local images load synchronously
static int32_t g_img_atlas_x = 1, g_img_atlas_y = 1, g_img_atlas_row_h = 0;

static GlyphEntry g_glyphs[GLYPH_TABLE_CAP];
static int32_t g_atlas_x = 1, g_atlas_y = 1, g_atlas_row_h = 0;
static uint32_t g_atlas_count = 0;
static uint32_t g_frame_serial = 0;
static float g_backing_scale = 2.0f;

static DiriFrameFn g_frame_fn = NULL;
// Applies daemon lines between frames; true when something on screen changed (client_pump.odin).
static DiriPumpFn g_pump_fn = NULL;
void diri_os_set_pump_fn(DiriPumpFn fn) { g_pump_fn = fn; }
static DiriVoidFn g_will_quit_fn = NULL;
void diri_os_set_will_quit_fn(DiriVoidFn fn) { g_will_quit_fn = fn; }
// >0 while app_frame runs. A modal (NSOpenPanel runModal) inside app_frame spins the run loop,
// and the display link would re-enter app_frame with the same unconsumed events, replaying the click.
static int g_frame_depth = 0;
static DiriMetrics g_metrics = {0};
static DiriFrameStats g_last_stats = {0};
static double g_prev_frame_start_ms = 0.0;
static bool g_prev_frame_wanted_anim = false;
static int32_t g_prev_frame_anim_fps = 0;  // rate the previous frame's animation asked for
static int32_t g_prev_frame_trigger = 0;
static _Atomic float g_last_gpu_ms = 0.0f;

void diri_os_last_frame_stats(DiriFrameStats *out) {
    if (out) *out = g_last_stats;
}
static mach_timebase_info_data_t g_timebase = {0};
static uint64_t g_process_start_mach = 0;
static double g_first_frame_ms = -1.0;
static double g_t_os_run_ms = 0.0;
static double g_t_nsapp_ms = 0.0;
static double g_t_metal_dev_ms = 0.0;
static double g_t_metal_lib_ms = 0.0;
static double g_t_metal_ms = 0.0;
static double g_t_menu_ms = 0.0;
static double g_t_window_ms = 0.0;
static bool g_bench_startup = false;
static bool g_titlebar_drag_candidate = false;
static DiriVoidFn g_after_first_frame_cb = NULL;
static void *g_after_first_frame_ctx = NULL;
static bool g_after_first_frame_fired = false;

static float g_ime_rect[4] = {0, 0, 2, 16};
static bool g_dark_chrome = false;
static NSVisualEffectView *g_vev = nil;
static int32_t g_current_cursor = 0;
static int32_t g_anim_fps = 60;

void diri_os_set_anim_fps(int32_t fps) {
    if (fps < 8) fps = 8;
    if (fps > 120) fps = 120;
    g_anim_fps = fps;
}

int32_t diri_os_anim_fps(void) { return g_anim_fps; }

// ── Frame pacing decisions (pure; unit-tested in pacing_tests.odin) ──
// Input (scroll, pointer, drag) holds the display link at the display's full rate for this long
// after the last event. Without it every input frame dropped the link back to the ambient rate
// (20 Hz for the working spinner), and the next scroll event waited for that slow vsync grid:
// scroll ran at 8 ms / 25-50 ms alternating intervals while an agent was working.
#define DIRI_INPUT_HOLD_MS 250.0

int32_t diri_pacing_link_fps(bool needs_frame, bool want_anim, int32_t anim_fps, int32_t display_fps, double ms_since_input) {
    if (!needs_frame && !want_anim) return 0; // idle: the link pauses on its next tick
    if (needs_frame || ms_since_input < DIRI_INPUT_HOLD_MS) return display_fps;
    return anim_fps < display_fps ? anim_fps : display_fps;
}

int32_t diri_pacing_on_tick(bool needs_frame, bool want_anim, int32_t anim_fps, int32_t display_fps, double ms_since_frame) {
    if (needs_frame) return DIRI_TICK_INPUT;
    if (!want_anim) return DIRI_TICK_PAUSE;
    if (anim_fps < display_fps && anim_fps > 0) {
        // The link may run at the full rate (input hold) while only an ambient animation wants
        // frames: keep that animation at its own rate instead of rendering every vsync.
        double period = 1000.0 / (double)anim_fps;
        double half_vsync = 500.0 / (double)display_fps;
        if (ms_since_frame < period - half_vsync) return DIRI_TICK_SKIP;
    }
    return DIRI_TICK_ANIM;
}

double diri_pacing_input_delay_ms(int32_t link_fps, bool link_running, int32_t display_fps, double ms_since_frame) {
    // A paused link resumes at the full rate and a full-rate link fires within one vsync.
    if (!link_running || link_fps >= display_fps) return -1.0;
    // A slow (ambient) link would make the input wait up to a whole ambient period, and a rate
    // change only takes effect after its next tick. Render directly, at most once per vsync.
    double vsync = 1000.0 / (double)(display_fps > 0 ? display_fps : 60);
    if (ms_since_frame >= vsync) return 0.0;
    return vsync - ms_since_frame;
}

bool diri_pacing_drain(double wait_ms, double work_ms, double vsync_ms, double ms_since_drain) {
    // A frame that waited for a drawable found the queue full: an earlier frame ran late and every
    // one since has been blocked here and shown a refresh later than it could be. That lasts until
    // the motion stops. Sitting out one refresh empties the queue, and the frame already queued
    // fills the gap on screen. When the work itself doesn't fit in a refresh the wait is real
    // and skipping would only lower the rate.
    return wait_ms > vsync_ms * 0.5 && work_ms < vsync_ms * 0.7 && ms_since_drain > 100.0;
}

__attribute__((constructor))
static void diri_ctor_start_clock(void) {
    mach_timebase_info(&g_timebase);
    g_process_start_mach = mach_absolute_time();
}

static double now_ms(void) {
    if (g_timebase.denom == 0) mach_timebase_info(&g_timebase);
    uint64_t t = mach_absolute_time();
    return (double)t * (double)g_timebase.numer / (double)g_timebase.denom / 1e6;
}

static double elapsed_since_start_ms(void) {
    if (g_timebase.denom == 0) mach_timebase_info(&g_timebase);
    uint64_t now = mach_absolute_time();
    if (g_process_start_mach == 0 || now <= g_process_start_mach) return 0.0;
    return (double)(now - g_process_start_mach) * (double)g_timebase.numer / (double)g_timebase.denom / 1e6;
}

float diri_os_first_frame_ms(void) {
    return (float)g_first_frame_ms;
}

void diri_os_begin_titlebar_drag(void) {
    g_titlebar_drag_candidate = true;
}

void diri_os_set_after_first_frame_cb(DiriVoidFn cb, void *ctx) {
    g_after_first_frame_cb = cb;
    g_after_first_frame_ctx = ctx;
}

// bg_temp.odin: hand the worker thread's Odin temp arena over so pooled GCD workers never keep
// (or, when GCD retires them, leak) temp blocks between jobs.
extern void *diri_bg_temp_detach(void);
extern void diri_bg_temp_release(void *held);
extern void diri_bg_temp_prepare(void);

void *diri_vm_alloc(size_t size) {
    void *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    return p == MAP_FAILED ? NULL : p;
}
void diri_vm_free(void *p, size_t size) { if (p) munmap(p, size); }

static void dispatch_bg(qos_class_t qos, DiriVoidFn bg_fn, DiriVoidFn main_done_fn, void *ctx);
void diri_os_dispatch_async_bg(DiriVoidFn bg_fn, DiriVoidFn main_done_fn, void *ctx) { dispatch_bg(QOS_CLASS_USER_INITIATED, bg_fn, main_done_fn, ctx); }
// Work nobody waits for: runs on the efficiency cores.
void diri_os_dispatch_async_low(DiriVoidFn bg_fn, DiriVoidFn main_done_fn, void *ctx) { dispatch_bg(QOS_CLASS_UTILITY, bg_fn, main_done_fn, ctx); }

static void dispatch_bg(qos_class_t qos, DiriVoidFn bg_fn, DiriVoidFn main_done_fn, void *ctx) {
    if (!bg_fn) return;
    dispatch_async(dispatch_get_global_queue(qos, 0), ^{
        diri_bg_temp_prepare();
        bg_fn(ctx);
        void *held = diri_bg_temp_detach();
        if (main_done_fn) {
            dispatch_async(dispatch_get_main_queue(), ^{
                main_done_fn(ctx);
                // Done may still have read the work's temp data; free it off the main thread.
                if (held) dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ diri_bg_temp_release(held); });
            });
        } else {
            diri_bg_temp_release(held);
        }
    });
}

static float current_rss_mb(void) {
    struct task_vm_info info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        return (float)((double)info.phys_footprint / (1024.0 * 1024.0));
    }
    return 0.0f;
}

typedef struct {
    uint32_t key;
    CTFontRef font;
} FontCacheEntry;

static FontCacheEntry g_font_cache[64];
static int g_font_cache_count = 0;

static CTFontDescriptorRef g_stix_math_desc = NULL;
static CTFontDescriptorRef g_stix_ital_desc = NULL;
static bool g_stix_probed = false;

static CTFontDescriptorRef load_font_desc_from_path(const char *path) {
    NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
    if (!url) return NULL;
    CFArrayRef arr = CTFontManagerCreateFontDescriptorsFromURL((__bridge CFURLRef)url);
    if (!arr) return NULL;
    CTFontDescriptorRef out = NULL;
    if (CFArrayGetCount(arr) > 0) {
        out = (CTFontDescriptorRef)CFRetain(CFArrayGetValueAtIndex(arr, 0));
    }
    CFRelease(arr);
    return out;
}

static CTFontRef make_ui_ct_font(float size_pt, int32_t style) { // styles 0, 1, 2, 4, 5; any thread
    NSFont *nf = nil;
    if (style == 4 || style == 5) {
        NSFont *base = [NSFont systemFontOfSize:size_pt weight:(style == 5) ? NSFontWeightSemibold : NSFontWeightRegular];
        nf = [NSFont fontWithDescriptor:[base.fontDescriptor fontDescriptorWithSymbolicTraits:NSFontDescriptorTraitItalic] size:size_pt];
        if (!nf) nf = base;
    } else {
        nf = [NSFont systemFontOfSize:size_pt weight:style == 1 ? NSFontWeightMedium : style == 2 ? NSFontWeightSemibold : NSFontWeightRegular];
    }
    return (__bridge_retained CTFontRef)nf;
}

static CTFontRef get_cached_ct_font(float size_pt, int32_t style) {
    uint32_t sz_q = (uint32_t)(size_pt * 4.0f + 0.5f);
    uint32_t key = (sz_q << 4) | (uint32_t)(style & 0xF);
    for (int i = 0; i < g_font_cache_count; i++) {
        if (g_font_cache[i].key == key) return g_font_cache[i].font;
    }
    if ((style == 6 || style == 7) && !g_stix_probed) {
        g_stix_probed = true;
        g_stix_math_desc = load_font_desc_from_path("/System/Library/Fonts/Supplemental/STIXTwoMath.otf");
        if (!g_stix_math_desc) g_stix_math_desc = load_font_desc_from_path("/System/Library/Fonts/Supplemental/STIXGeneral.otf");
        g_stix_ital_desc = load_font_desc_from_path("/System/Library/Fonts/Supplemental/STIXTwoText-Italic.ttf");
        if (!g_stix_ital_desc) g_stix_ital_desc = load_font_desc_from_path("/System/Library/Fonts/Supplemental/STIXGeneralItalic.otf");
    }

    CTFontRef ref = NULL;
    if (style == 6 && g_stix_math_desc) {
        ref = CTFontCreateWithFontDescriptor(g_stix_math_desc, (CGFloat)size_pt, NULL);
    } else if (style == 7 && g_stix_ital_desc) {
        ref = CTFontCreateWithFontDescriptor(g_stix_ital_desc, (CGFloat)size_pt, NULL);
    } else {
        NSFont *nf = nil;
        if (style == 3) {
            nf = [NSFont monospacedSystemFontOfSize:size_pt weight:NSFontWeightRegular];
            if (!nf) nf = [NSFont fontWithName:@"Menlo" size:size_pt];
        } else if (style == 6 || style == 7) {
            nf = [NSFont fontWithName:(style == 7 ? @"TimesNewRomanPS-ItalicMT" : @"TimesNewRomanPSMT") size:size_pt];
            if (!nf) nf = [NSFont systemFontOfSize:size_pt weight:NSFontWeightRegular];
        }
        ref = nf ? (__bridge_retained CTFontRef)nf : make_ui_ct_font(size_pt, style);
    }
    if (g_font_cache_count < 64) {
        g_font_cache[g_font_cache_count++] = (FontCacheEntry){ .key = key, .font = ref };
    }
    return ref;
}

static uint32_t g_atlas_gen = 1;
static float g_ui_zoom = 1.0f;
static float g_target_ui_zoom = 1.0f;
static void position_traffic_lights(NSWindow *win);

static void atlas_init_empty(void) {
    memset(g_glyphs, 0, sizeof(g_glyphs));
    g_atlas_x = 1;
    g_atlas_y = 1;
    g_atlas_row_h = 0;
    g_atlas_count = 0;
    g_atlas_gen++;
}

static void atlas_reset(void) {
    atlas_init_empty();
    uint8_t *zeros = calloc(ATLAS_SIZE * ATLAS_SIZE, 1);
    if (zeros) {
        [g_atlas_tex replaceRegion:MTLRegionMake2D(0, 0, ATLAS_SIZE, ATLAS_SIZE)
                       mipmapLevel:0
                         withBytes:zeros
                       bytesPerRow:ATLAS_SIZE];
        free(zeros);
    }
}

// Glyphs and icons are drawn for one pixel scale. Another screen or zoom starts over: an atlas kept
// from a Retina screen drops every other pixel on a 1x monitor.
static void set_backing_scale(float sc) {
    if (fabsf(sc - g_backing_scale) < 0.0001f) return;
    g_backing_scale = sc;
    if (g_atlas_tex) atlas_reset();
}

float diri_os_pixel_scale(void) { return g_backing_scale; }

// For textures the CPU fills or reads. Macs with an Intel or AMD GPU have no shared ones.
static MTLStorageMode cpu_texture_mode(void) {
    return [g_device supportsFamily:MTLGPUFamilyApple1] ? MTLStorageModeShared : MTLStorageModeManaged;
}

static void ensure_img_atlas(void) {
    if (g_img_tex || !g_device) return;
    MTLTextureDescriptor *itd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                   width:IMG_ATLAS_SIZE
                                                                                  height:IMG_ATLAS_SIZE
                                                                               mipmapped:NO];
    itd.usage = MTLTextureUsageShaderRead;
    itd.storageMode = cpu_texture_mode();
    g_img_tex = [g_device newTextureWithDescriptor:itd];
}

static CGColorSpaceRef g_rgb_cs = NULL;

static DiriGlyph rasterize_glyph(CTFontRef font, CGGlyph glyph, float size_pt, int32_t subpx_phase) {
    DiriGlyph empty = {0};
    if (!g_atlas_tex || glyph == 0) return empty;
    bool is_color = (CTFontGetSymbolicTraits(font) & kCTFontTraitColorGlyphs) != 0;
    uint32_t phase = is_color ? 0u : (uint32_t)(subpx_phase & 3);
    uint32_t font_hash = (uint32_t)((uintptr_t)font >> 4) & 0x3FFFFFFF;
    uint32_t sz_q = (uint32_t)(size_pt * 4.0f + 0.5f) & 0x3FFF;
    uint64_t key = ((uint64_t)font_hash << 34) | ((uint64_t)glyph << 18) | ((uint64_t)sz_q << 4) | (uint64_t)phase;
    uint32_t slot = (uint32_t)((key * 11400714819323198485ULL) >> (64 - GLYPH_TABLE_BITS)) & (GLYPH_TABLE_CAP - 1);

    for (int i = 0; i < 64; i++) {
        uint32_t idx = (slot + i) & (GLYPH_TABLE_CAP - 1);
        if (!g_glyphs[idx].occupied) {
            slot = idx;
            break;
        }
        if (g_glyphs[idx].key == key) {
            g_glyphs[idx].last_used = g_frame_serial;
            return g_glyphs[idx].glyph;
        }
    }

    if (g_atlas_count > GLYPH_TABLE_CAP * 3 / 4) {
        atlas_reset();
    }

    CGRect bbox = CTFontGetBoundingRectsForGlyphs(font, kCTFontOrientationHorizontal, &glyph, NULL, 1);
    DiriGlyph out = {0};

    if (bbox.size.width > 0.01 && bbox.size.height > 0.01) {
        float sc = g_backing_scale;
        int32_t pad_px = 2;
        int32_t min_x = (int32_t)floorf((float)bbox.origin.x * sc) - pad_px;
        int32_t min_y = (int32_t)floorf((float)bbox.origin.y * sc) - pad_px;
        int32_t max_x = (int32_t)ceilf((float)(bbox.origin.x + bbox.size.width) * sc) + pad_px + 1;
        int32_t max_y = (int32_t)ceilf((float)(bbox.origin.y + bbox.size.height) * sc) + pad_px;
        int32_t px_w = max_x - min_x;
        int32_t px_h = max_y - min_y;
        if (px_w < 1) px_w = 1;
        if (px_h < 1) px_h = 1;
        if (px_w > 256) px_w = 256;
        if (px_h > 256) px_h = 256;

        if (!g_rgb_cs) g_rgb_cs = CGColorSpaceCreateDeviceRGB();
        size_t npix = (size_t)(px_w * px_h);

        if (is_color) {
            ensure_img_atlas();
            if (g_img_tex) {
                if (g_img_atlas_x + px_w + 2 >= IMG_ATLAS_SIZE) {
                    g_img_atlas_x = 1;
                    g_img_atlas_y += g_img_atlas_row_h + 2;
                    g_img_atlas_row_h = 0;
                }
                if (g_img_atlas_y + px_h + 2 >= IMG_ATLAS_SIZE) {
                    g_img_atlas_x = 1;
                    g_img_atlas_y = 1;
                    g_img_atlas_row_h = 0;
                }
                uint8_t *rgba_bytes = calloc(npix * 4, 1);
                if (rgba_bytes) {
                    CGContextRef ctx = CGBitmapContextCreate(
                        rgba_bytes, (size_t)px_w, (size_t)px_h, 8, (size_t)px_w * 4,
                        g_rgb_cs, (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big)
                    );
                    if (ctx) {
                        CGContextSetAllowsAntialiasing(ctx, true);
                        CGContextSetShouldAntialias(ctx, true);
                        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
                        CGContextScaleCTM(ctx, sc, sc);
                        CGPoint pt = CGPointMake((-(double)min_x) / sc, (-(double)min_y) / sc);
                        CTFontDrawGlyphs(font, &glyph, &pt, 1, ctx);
                        CGContextRelease(ctx);
                    }
                    // Unpremultiply so shader.metal kind=3 (`tex.rgb * a`) composites with zero dark fringe!
                    for (size_t p = 0; p < npix; p++) {
                        uint8_t *px = &rgba_bytes[p * 4];
                        uint8_t a = px[3];
                        if (a > 0 && a < 255) {
                            uint32_t r = ((uint32_t)px[0] * 255u + (uint32_t)(a >> 1)) / (uint32_t)a;
                            uint32_t g = ((uint32_t)px[1] * 255u + (uint32_t)(a >> 1)) / (uint32_t)a;
                            uint32_t b = ((uint32_t)px[2] * 255u + (uint32_t)(a >> 1)) / (uint32_t)a;
                            px[0] = (uint8_t)(r > 255u ? 255u : r);
                            px[1] = (uint8_t)(g > 255u ? 255u : g);
                            px[2] = (uint8_t)(b > 255u ? 255u : b);
                        }
                    }
                    [g_img_tex replaceRegion:MTLRegionMake2D((NSUInteger)g_img_atlas_x, (NSUInteger)g_img_atlas_y, (NSUInteger)px_w, (NSUInteger)px_h)
                                 mipmapLevel:0
                                   withBytes:rgba_bytes
                                 bytesPerRow:(NSUInteger)(px_w * 4)];
                    free(rgba_bytes);
                }

                // Negative u0 sentinel (`< -0.5f`) flags full-color RGBA emoji in `g_img_tex` without ABI changes!
                out.u0 = -((float)g_img_atlas_x / (float)IMG_ATLAS_SIZE + 1.0f);
                out.v0 = (float)g_img_atlas_y / (float)IMG_ATLAS_SIZE;
                out.u1 = (float)(g_img_atlas_x + px_w) / (float)IMG_ATLAS_SIZE;
                out.v1 = (float)(g_img_atlas_y + px_h) / (float)IMG_ATLAS_SIZE;
                out.w = (float)px_w / sc;
                out.h = (float)px_h / sc;
                out.bearing_x = (float)min_x / sc;
                out.bearing_y = (float)(min_y + px_h) / sc;

                g_img_atlas_x += px_w + 2;
                if (px_h > g_img_atlas_row_h) g_img_atlas_row_h = px_h;
            }
        } else {
            if (g_atlas_x + px_w + 1 >= ATLAS_SIZE) {
                g_atlas_x = 1;
                g_atlas_y += g_atlas_row_h + 1;
                g_atlas_row_h = 0;
            }
            if (g_atlas_y + px_h + 1 >= ATLAS_SIZE) {
                atlas_reset();
            }

            // True Apple macOS CoreGraphics text rendering:
            // Black ink on white RGB surface with Font Smoothing + Subpixel Positioning enabled!
            // (CoreGraphics only engages macOS optical stem smoothing on RGB contexts, never DeviceGray.)
            uint32_t *rgba = malloc(npix * sizeof(uint32_t));
            uint8_t *r8 = malloc(npix);
            if (rgba && r8) {
                memset(rgba, 0xFF, npix * sizeof(uint32_t)); // Solid white background
                CGContextRef ctx = CGBitmapContextCreate(
                    rgba, (size_t)px_w, (size_t)px_h, 8, (size_t)px_w * 4,
                    g_rgb_cs, (CGBitmapInfo)(kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host)
                );
                if (ctx) {
                    CGContextSetAllowsAntialiasing(ctx, true);
                    CGContextSetShouldAntialias(ctx, true);
                    CGContextSetAllowsFontSmoothing(ctx, true);
                    CGContextSetShouldSmoothFonts(ctx, true);
                    CGContextSetAllowsFontSubpixelPositioning(ctx, true);
                    CGContextSetShouldSubpixelPositionFonts(ctx, true);
                    CGContextSetAllowsFontSubpixelQuantization(ctx, false);
                    CGContextSetShouldSubpixelQuantizeFonts(ctx, false);
                    CGContextSetRGBFillColor(ctx, 0.0, 0.0, 0.0, 1.0);
                    CGContextScaleCTM(ctx, sc, sc);
                    double subpx_shift = ((double)phase * 0.25) / (double)sc;
                    CGPoint pt = CGPointMake((-(double)min_x) / sc + subpx_shift, (-(double)min_y) / sc);
                    CTFontDrawGlyphs(font, &glyph, &pt, 1, ctx);
                    CGContextRelease(ctx);
                }
                for (size_t p = 0; p < npix; p++) {
                    uint32_t px = rgba[p];
                    uint32_t r = (px >> 16) & 0xFF;
                    uint32_t g = (px >> 8) & 0xFF;
                    uint32_t b = px & 0xFF;
                    uint32_t lum = (77 * r + 150 * g + 29 * b) >> 8;
                    r8[p] = (uint8_t)(255 - lum);
                }
                [g_atlas_tex replaceRegion:MTLRegionMake2D((NSUInteger)g_atlas_x, (NSUInteger)g_atlas_y, (NSUInteger)px_w, (NSUInteger)px_h)
                               mipmapLevel:0
                                 withBytes:r8
                               bytesPerRow:(NSUInteger)px_w];
            }
            free(rgba);
            free(r8);

            out.u0 = (float)g_atlas_x / (float)ATLAS_SIZE;
            out.v0 = (float)g_atlas_y / (float)ATLAS_SIZE;
            out.u1 = (float)(g_atlas_x + px_w) / (float)ATLAS_SIZE;
            out.v1 = (float)(g_atlas_y + px_h) / (float)ATLAS_SIZE;
            out.w = (float)px_w / sc;
            out.h = (float)px_h / sc;
            out.bearing_x = (float)min_x / sc;
            out.bearing_y = (float)(min_y + px_h) / sc;

            g_atlas_x += px_w + 1;
            if (px_h > g_atlas_row_h) g_atlas_row_h = px_h;
        }
    }

    g_glyphs[slot].key = key;
    g_glyphs[slot].glyph = out;
    g_glyphs[slot].last_used = g_frame_serial;
    g_glyphs[slot].occupied = true;
    g_atlas_count++;
    return out;
}

typedef struct {
    float size_pt;
    float advance;
    CTFontRef font;
    CGGlyph glyphs[95]; // Printable ASCII 0x20..0x7E
    bool valid;
} MonoAsciiCache;

static MonoAsciiCache g_mono_ascii[4];

static const MonoAsciiCache *get_mono_ascii_cache(float size_pt) {
    for (int i = 0; i < 4; i++) {
        if (g_mono_ascii[i].valid && fabsf(g_mono_ascii[i].size_pt - size_pt) < 0.05f) {
            return &g_mono_ascii[i];
        }
    }
    int slot = 0;
    for (int i = 0; i < 4; i++) {
        if (!g_mono_ascii[i].valid) { slot = i; break; }
    }
    CTFontRef f = get_cached_ct_font(size_pt, 3);
    if (!f) return NULL;
    UniChar chars[95];
    for (int i = 0; i < 95; i++) chars[i] = (UniChar)(32 + i);
    MonoAsciiCache *c = &g_mono_ascii[slot];
    c->size_pt = size_pt;
    c->font = f;
    CTFontGetGlyphsForCharacters(f, chars, c->glyphs, 95);
    CGSize adv = {0, 0};
    CGGlyph mg = c->glyphs['M' - 32];
    CTFontGetAdvancesForGlyphs(f, kCTFontOrientationHorizontal, &mg, &adv, 1);
    c->advance = (adv.width > 0.5) ? (float)adv.width : (size_pt * 0.6f);
    c->valid = true;
    return c;
}

#define SHAPE_CACHE_CAP 1024 // 4 KB each; a word pushed out comes back from the run cache below in about 1 us
#define SHAPE_CACHE_MAX_BYTES 128
#define SHAPE_CACHE_MAX_GLYPHS 128

typedef struct {
    uint64_t hash;
    uint32_t atlas_gen;
    uint32_t size_q;
    int32_t  font_style;
    int32_t  utf8_len;
    float    width;
    int32_t  glyph_count;
    bool     has_glyphs;
    char     utf8[SHAPE_CACHE_MAX_BYTES];
    DiriShapedGlyph glyphs[SHAPE_CACHE_MAX_GLYPHS];
} ShapeCacheEntry;

static ShapeCacheEntry g_shape_cache[SHAPE_CACHE_CAP];

// Widths alone. Wrapping a chat measures thousands of different words but draws only the visible
// few hundred, and measuring through the shaped-line cache made each chat push out the last one's:
// reopening a chat shaped all its words again. Sixteen bytes a word holds every chat's.
// Any thread may read and write it: the key is stored mixed with the value, so a half-written entry
// matches nothing. Entries are matched by 64-bit hash (which covers size and style) and length.
#define WIDTH_CACHE_CAP 65536 // 1 MB, only touched as it fills
typedef struct { _Atomic uint64_t key; _Atomic uint64_t val; } WidthCacheEntry; // key = hash ^ val; val = len << 32 | width
// Eight places a word can be, one cache line: with four, 24,000 words pushed 2 % of each other out.
#define CACHE_WAYS 8u
static WidthCacheEntry g_width_cache[WIDTH_CACHE_CAP] __attribute__((aligned(128)));
static _Atomic uint32_t g_width_added = 0; // since the last save

static bool width_cache_get(uint64_t h, int32_t len, float *out) {
    uint32_t base = (uint32_t)(h >> 32) & (WIDTH_CACHE_CAP - CACHE_WAYS);
    for (uint32_t i = 0; i < CACHE_WAYS; i++) {
        uint64_t v = atomic_load_explicit(&g_width_cache[base + i].val, memory_order_relaxed);
        if ((atomic_load_explicit(&g_width_cache[base + i].key, memory_order_relaxed) ^ v) != h || (int32_t)(v >> 32) != len) continue;
        uint32_t bits = (uint32_t)v;
        if (out) memcpy(out, &bits, 4);
        return true;
    }
    return false;
}

static void width_cache_put_raw(uint64_t h, uint64_t v) {
    uint32_t base = (uint32_t)(h >> 32) & (WIDTH_CACHE_CAP - CACHE_WAYS);
    uint32_t at = (uint32_t)(h >> 20) & (CACHE_WAYS - 1); // full: any of them
    for (uint32_t i = 0; i < CACHE_WAYS; i++) {
        uint64_t hv = atomic_load_explicit(&g_width_cache[base + i].val, memory_order_relaxed);
        if (hv == 0 || (atomic_load_explicit(&g_width_cache[base + i].key, memory_order_relaxed) ^ hv) == h) { at = i; break; }
    }
    atomic_store_explicit(&g_width_cache[base + at].val, v, memory_order_relaxed);
    atomic_store_explicit(&g_width_cache[base + at].key, h ^ v, memory_order_relaxed);
}

static void width_cache_put(uint64_t h, int32_t len, float width) {
    uint32_t bits; memcpy(&bits, &width, 4);
    width_cache_put_raw(h, (uint64_t)(uint32_t)len << 32 | bits);
    atomic_fetch_add_explicit(&g_width_added, 1, memory_order_relaxed);
}

// The glyphs of a word set in one font: ids and positions, so the first frame that shows it needs no
// CoreText (20-30 us a word, hundreds of new words when a chat opens). Filled by the first draw and
// by width_warm.odin's worker. Words that fall back to another font aren't kept. Positions are in
// points, so a change of display or zoom doesn't matter. Same any-thread scheme as the widths.
#define RUN_MAX_GLYPHS SHAPE_CACHE_MAX_GLYPHS
#define RUN_CACHE_CAP 65536
#define RUN_POOL_BYTES (4u << 20) // about 80,000 words; only touched as it fills, then it stays as it is
typedef struct { _Atomic uint64_t key; _Atomic uint64_t val; } RunCacheEntry; // key = hash ^ val; val = (offset / 4 + 1) << 32 | len << 8 | glyphs
static RunCacheEntry g_run_cache[RUN_CACHE_CAP] __attribute__((aligned(128)));
static uint32_t g_run_pool[RUN_POOL_BYTES / 4];
static _Atomic uint32_t g_run_pool_used = 0; // in 4-byte units

static int32_t run_cache_get(uint64_t h, int32_t len, const float **x, const CGGlyph **g) {
    uint32_t base = (uint32_t)(h >> 32) & (RUN_CACHE_CAP - CACHE_WAYS);
    for (uint32_t i = 0; i < CACHE_WAYS; i++) {
        uint64_t v = atomic_load_explicit(&g_run_cache[base + i].val, memory_order_acquire);
        if ((atomic_load_explicit(&g_run_cache[base + i].key, memory_order_relaxed) ^ v) != h || (int32_t)((v >> 8) & 0xFFFF) != len) continue;
        int32_t n = (int32_t)(v & 0xFF);
        *x = (const float *)&g_run_pool[(v >> 32) - 1];
        *g = (const CGGlyph *)(*x + n);
        return n;
    }
    return -1;
}

static void run_cache_put(uint64_t h, int32_t len, CTLineRef line, CTFontRef font) {
    const float *x; const CGGlyph *g;
    if (run_cache_get(h, len, &x, &g) >= 0) return;
    CFArrayRef runs = CTLineGetGlyphRuns(line);
    if (CFArrayGetCount(runs) != 1) return;
    CTRunRef run = (CTRunRef)CFArrayGetValueAtIndex(runs, 0);
    CFIndex n = CTRunGetGlyphCount(run);
    if (n <= 0 || n > RUN_MAX_GLYPHS) return;
    CTFontRef f = CFDictionaryGetValue(CTRunGetAttributes(run), kCTFontAttributeName);
    if (f && f != font && !CFEqual(f, font)) return;
    CGPoint pos[RUN_MAX_GLYPHS]; CGGlyph ids[RUN_MAX_GLYPHS];
    CTRunGetPositions(run, CFRangeMake(0, n), pos);
    CTRunGetGlyphs(run, CFRangeMake(0, n), ids);
    for (CFIndex i = 0; i < n; i++) if (pos[i].y != 0) return;
    uint32_t need = (uint32_t)n + ((uint32_t)n + 1) / 2;
    if (atomic_load_explicit(&g_run_pool_used, memory_order_relaxed) + need > RUN_POOL_BYTES / 4) return;
    uint32_t at = atomic_fetch_add_explicit(&g_run_pool_used, need, memory_order_relaxed);
    if (at + need > RUN_POOL_BYTES / 4) return;
    float *px = (float *)&g_run_pool[at];
    for (CFIndex i = 0; i < n; i++) px[i] = (float)pos[i].x;
    memcpy(px + n, ids, sizeof(CGGlyph) * (size_t)n);
    uint64_t v = (uint64_t)(at + 1) << 32 | (uint64_t)(uint32_t)len << 8 | (uint64_t)n;
    uint32_t base = (uint32_t)(h >> 32) & (RUN_CACHE_CAP - CACHE_WAYS), slot = (uint32_t)(h >> 20) & (CACHE_WAYS - 1);
    for (uint32_t i = 0; i < CACHE_WAYS; i++) if (atomic_load_explicit(&g_run_cache[base + i].val, memory_order_relaxed) == 0) { slot = i; break; }
    atomic_store_explicit(&g_run_cache[base + slot].key, h ^ v, memory_order_relaxed);
    atomic_store_explicit(&g_run_cache[base + slot].val, v, memory_order_release);
}

// Glyphs the worker's words need (shape, size and quarter-pixel step), drawn into the atlas between
// frames: a chat's first frame otherwise draws up to 150 of them at 40 us each.
#define GLYPHS_AHEAD_CAP 4096
typedef struct { CGGlyph id; uint8_t phase, style; float size_pt; } GlyphAhead;
static GlyphAhead g_ahead[GLYPHS_AHEAD_CAP];
static _Atomic int32_t g_ahead_n = 0;
static int32_t g_ahead_drawn = 0; // main thread
static bool g_ahead_running = false;
static double g_last_frame_s = 0;

// Worker only, one at a time (width_warm.odin runs one job).
static void glyphs_ahead_add(const float *x, const CGGlyph *ids, int32_t n, float size_pt, int32_t style) {
    static uint64_t seen[GLYPHS_AHEAD_CAP * 2];
    float sc = g_backing_scale;
    for (int32_t i = 0; i < n; i++) {
        float px = x[i] * sc;
        uint32_t phase = (uint32_t)floorf((px - floorf(px)) * 4.0f + 0.5f) & 3u;
        uint64_t k = (uint64_t)ids[i] << 32 | (uint64_t)(uint32_t)(size_pt * 8.0f + 0.5f) << 8 | (uint64_t)(uint32_t)style << 4 | phase << 1 | 1u;
        uint32_t at = (uint32_t)((k * 11400714819323198485ull) >> 40) & (GLYPHS_AHEAD_CAP * 2 - 1);
        int32_t have = atomic_load_explicit(&g_ahead_n, memory_order_relaxed);
        if (have >= GLYPHS_AHEAD_CAP) return;
        while (seen[at] && seen[at] != k) at = (at + 1) & (GLYPHS_AHEAD_CAP * 2 - 1);
        if (seen[at]) continue;
        seen[at] = k;
        g_ahead[have] = (GlyphAhead){ ids[i], (uint8_t)phase, (uint8_t)style, size_pt };
        atomic_store_explicit(&g_ahead_n, have + 1, memory_order_release);
    }
}

static void glyphs_ahead_slice(void) {
    double now = CACurrentMediaTime();
    bool busy = now - g_last_frame_s < 0.05;
    if (!busy && g_atlas_tex) {
        int32_t n = atomic_load_explicit(&g_ahead_n, memory_order_acquire);
        // Half of the atlas stays free for what people open next.
        while (g_ahead_drawn < n && g_atlas_y < ATLAS_SIZE / 2 && CACurrentMediaTime() - now < 0.0005) {
            GlyphAhead a = g_ahead[g_ahead_drawn++];
            (void)rasterize_glyph(get_cached_ct_font(a.size_pt, a.style), a.id, a.size_pt, a.phase);
        }
        if (g_ahead_drawn >= n || g_atlas_y >= ATLAS_SIZE / 2) { g_ahead_running = false; return; }
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, busy ? 100 * NSEC_PER_MSEC : 4 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ glyphs_ahead_slice(); });
}

void diri_os_glyphs_ahead(void) {
    if (g_ahead_running || !g_atlas_tex || g_ahead_drawn >= atomic_load_explicit(&g_ahead_n, memory_order_acquire)) return;
    g_ahead_running = true;
    dispatch_async(dispatch_get_main_queue(), ^{ glyphs_ahead_slice(); });
}

static uint64_t shape_hash_key(const char *utf8, int32_t len, uint32_t size_q, int32_t font_style) {
    uint64_t h = 14695981039346656037ULL;
    h ^= (uint64_t)size_q; h *= 1099511628211ULL;
    h ^= (uint64_t)(uint32_t)font_style; h *= 1099511628211ULL;
    for (int32_t i = 0; i < len; i++) {
        h ^= (uint8_t)utf8[i];
        h *= 1099511628211ULL;
    }
    return h ? h : 1ULL;
}

// One shaped glyph at x, y (points from the line's start): rasterized if it is new.
static inline bool shaped_glyph(CTFontRef font, CGGlyph id, float x, float y, float size_pt, DiriShapedGlyph *out) {
    // 4-phase horizontal subpixel positioning (0.00, 0.25, 0.50, 0.75 device px)
    // preserves exact Apple SF Pro kerning with 1:1 Retina crispness!
    float sc = g_backing_scale, gx_px = x * sc, ix = floorf(gx_px);
    int32_t phase = (int32_t)floorf((gx_px - ix) * 4.0f + 0.5f);
    if (phase >= 4) { phase = 0; ix += 1.0f; }
    DiriGlyph dg = rasterize_glyph(font, id, size_pt, phase);
    if (!(dg.w > 0 && dg.h > 0)) return false;
    *out = (DiriShapedGlyph){
        .u0 = dg.u0, .v0 = dg.v0, .u1 = dg.u1, .v1 = dg.v1,
        .x = (ix / sc) + dg.bearing_x, .y = -y - dg.bearing_y, .w = dg.w, .h = dg.h,
    };
    return true;
}

static void shape_entry_fill(ShapeCacheEntry *e, const char *utf8, int32_t utf8_len, uint64_t sh, uint32_t sz_q, int32_t style, float width, const DiriShapedGlyph *glyphs, int32_t count) {
    e->hash = sh; e->size_q = sz_q; e->font_style = style; e->utf8_len = utf8_len; e->width = width;
    memcpy(e->utf8, utf8, (size_t)utf8_len);
    e->has_glyphs = count >= 0;
    e->glyph_count = count >= 0 ? count : 0;
    e->atlas_gen = count >= 0 ? g_atlas_gen : 0;
    if (count > 0) memcpy(e->glyphs, glyphs, sizeof(DiriShapedGlyph) * (size_t)count);
}

int32_t diri_os_shape_text(
    const char *utf8,
    int32_t utf8_len,
    float size_pt,
    int32_t font_style,
    DiriShapedGlyph *out_glyphs,
    int32_t max_glyphs,
    float *out_width
) {
    if (out_width) *out_width = 0.0f;
    if (!utf8 || utf8_len <= 0) return 0;

    // Ultra-fast zero-ObjC Mono ASCII path for 120Hz terminal rendering (200x faster than CTLine!)
    if (font_style == 3) {
        bool all_ascii = true;
        for (int32_t i = 0; i < utf8_len; i++) {
            unsigned char b = (unsigned char)utf8[i];
            if (b < 0x20 || b > 0x7E) { all_ascii = false; break; }
        }
        if (all_ascii) {
            const MonoAsciiCache *mc = get_mono_ascii_cache(size_pt);
            if (mc) {
                float adv = mc->advance;
                if (out_width) *out_width = adv * (float)utf8_len;
                if (!out_glyphs || max_glyphs <= 0) return 0;
                float sc = g_backing_scale;
                int32_t count = 0;
                for (int32_t i = 0; i < utf8_len && count < max_glyphs; i++) {
                    unsigned char b = (unsigned char)utf8[i];
                    if (b == ' ') continue;
                    CGGlyph gid = mc->glyphs[b - 32];
                    if (gid == 0) continue;
                    float gx_px = ((float)i * adv) * sc;
                    float ix = floorf(gx_px);
                    float frac = gx_px - ix;
                    int32_t phase = (int32_t)floorf(frac * 4.0f + 0.5f);
                    if (phase >= 4) { phase = 0; ix += 1.0f; }
                    DiriGlyph dg = rasterize_glyph(mc->font, gid, size_pt, phase);
                    if (dg.w > 0 && dg.h > 0) {
                        out_glyphs[count++] = (DiriShapedGlyph){
                            .u0 = dg.u0, .v0 = dg.v0, .u1 = dg.u1, .v1 = dg.v1,
                            .x = (ix / sc) + dg.bearing_x,
                            .y = -dg.bearing_y,
                            .w = dg.w, .h = dg.h,
                        };
                    }
                }
                return count;
            }
        }
    }

    // Shaped-line cache for UI/Chat CoreText runs -> 0 CTLine allocations on steady/scroll/hover frames!
    bool can_cache = (utf8_len <= SHAPE_CACHE_MAX_BYTES) && (g_atlas_tex != nil || !out_glyphs);
    uint32_t sz_q = (uint32_t)(size_pt * 8.0f + 0.5f);
    uint64_t sh = 0;
    ShapeCacheEntry *slot_e = NULL;
    if (can_cache) {
        sh = shape_hash_key(utf8, utf8_len, sz_q, font_style);
        if ((!out_glyphs || max_glyphs <= 0) && width_cache_get(sh, utf8_len, out_width)) return 0;
        uint32_t base = (uint32_t)sh & (SHAPE_CACHE_CAP - 1);
        ShapeCacheEntry *empty_slot = NULL;
        ShapeCacheEntry *width_only_slot = NULL;
        for (int probe = 0; probe < 8; probe++) {
            ShapeCacheEntry *e = &g_shape_cache[(base + (uint32_t)probe) & (SHAPE_CACHE_CAP - 1)];
            if (e->hash == sh && e->utf8_len == utf8_len && e->size_q == sz_q && e->font_style == font_style &&
                memcmp(e->utf8, utf8, (size_t)utf8_len) == 0) {
                if (!out_glyphs || max_glyphs <= 0) {
                    if (out_width) *out_width = e->width;
                    return 0;
                }
                if (e->has_glyphs && e->atlas_gen == g_atlas_gen) {
                    if (out_width) *out_width = e->width;
                    int32_t n = e->glyph_count < max_glyphs ? e->glyph_count : max_glyphs;
                    if (n > 0) memcpy(out_glyphs, e->glyphs, sizeof(DiriShapedGlyph) * (size_t)n);
                    return n;
                }
                slot_e = e;
                break;
            }
            if (!empty_slot && e->hash == 0) empty_slot = e;
            else if (!width_only_slot && !e->has_glyphs) width_only_slot = e;
        }
        if (!slot_e) {
            if (empty_slot) slot_e = empty_slot;
            else if (width_only_slot) slot_e = width_only_slot;
            else slot_e = &g_shape_cache[(base + (g_frame_serial & 7U)) & (SHAPE_CACHE_CAP - 1)];
        }
    }

    if (can_cache && slot_e && out_glyphs && max_glyphs > 0) {
        const float *rx; const CGGlyph *rg; float w;
        int32_t n = run_cache_get(sh, utf8_len, &rx, &rg);
        if (n >= 0 && n <= max_glyphs && width_cache_get(sh, utf8_len, &w)) {
            CTFontRef f = get_cached_ct_font(size_pt, font_style);
            uint32_t gen = g_atlas_gen;
            int32_t count = 0;
            for (int32_t i = 0; i < n; i++) if (shaped_glyph(f, rg[i], rx[i], 0, size_pt, &out_glyphs[count])) count++;
            if (out_width) *out_width = w;
            shape_entry_fill(slot_e, utf8, utf8_len, sh, sz_q, font_style, w, out_glyphs, g_atlas_gen == gen ? count : -1);
            return count;
        }
    }

    @autoreleasepool {
        NSString *str = [[NSString alloc] initWithBytes:utf8 length:(NSUInteger)utf8_len encoding:NSUTF8StringEncoding];
        if (!str || str.length == 0) return 0;
        CTFontRef base_font = get_cached_ct_font(size_pt, font_style);
        // Use NSFontAttributeName so macOS applies SF Pro's exact optical tracking & ligatures!
        NSDictionary *attrs = @{ NSFontAttributeName: (__bridge NSFont *)base_font };
        NSAttributedString *attr = [[NSAttributedString alloc] initWithString:str attributes:attrs];
        CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)attr);
        if (!line) return 0;

        double line_w = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
        if (out_width) *out_width = (float)line_w;
        if (can_cache) { width_cache_put(sh, utf8_len, (float)line_w); run_cache_put(sh, utf8_len, line, base_font); }
        if (can_cache && (!out_glyphs || max_glyphs <= 0)) { CFRelease(line); return 0; }

        uint32_t gen_before = g_atlas_gen;
        int32_t count = 0;
        bool truncated = false;
        if (out_glyphs && max_glyphs > 0) {
            CFArrayRef runs = CTLineGetGlyphRuns(line);
            CFIndex run_count = CFArrayGetCount(runs);
            for (CFIndex ri = 0; ri < run_count; ri++) {
                CTRunRef run = (CTRunRef)CFArrayGetValueAtIndex(runs, ri);
                CFIndex g_count = CTRunGetGlyphCount(run);
                if (g_count <= 0) continue;
                NSDictionary *run_attrs = (__bridge NSDictionary *)CTRunGetAttributes(run);
                CTFontRef run_font = (__bridge CTFontRef)run_attrs[(id)kCTFontAttributeName];
                if (!run_font) run_font = base_font;

                CGGlyph stack_glyphs[128];
                CGPoint stack_pos[128];
                CGGlyph *g_ptr = (g_count <= 128) ? stack_glyphs : malloc(sizeof(CGGlyph) * (size_t)g_count);
                CGPoint *p_ptr = (g_count <= 128) ? stack_pos : malloc(sizeof(CGPoint) * (size_t)g_count);
                CTRunGetGlyphs(run, CFRangeMake(0, g_count), g_ptr);
                CTRunGetPositions(run, CFRangeMake(0, g_count), p_ptr);

                for (CFIndex gi = 0; gi < g_count; gi++) {
                    if (count >= max_glyphs) {
                        truncated = true;
                        break;
                    }
                    if (shaped_glyph(run_font, g_ptr[gi], (float)p_ptr[gi].x, (float)p_ptr[gi].y, size_pt, &out_glyphs[count])) count++;
                }
                if (g_count > 128) {
                    free(g_ptr);
                    free(p_ptr);
                }
            }
        }
        CFRelease(line);

        if (can_cache && slot_e) {
            bool keep = g_atlas_tex != nil && !truncated && count <= SHAPE_CACHE_MAX_GLYPHS && g_atlas_gen == gen_before;
            shape_entry_fill(slot_e, utf8, utf8_len, sh, sz_q, font_style, (float)line_w, out_glyphs, keep ? count : -1);
        }
        return count;
    }
}

// Measures one word into the width cache from a background thread (width_warm.odin). UI styles only.
// With glyphs, its glyphs too. Returns false when it was there already.
bool diri_os_width_warm(const char *utf8, int32_t len, float size_pt, int32_t style, bool glyphs) {
    if (!utf8 || len <= 0 || len > SHAPE_CACHE_MAX_BYTES || style < 0 || style > 5 || style == 3) return false;
    uint64_t h = shape_hash_key(utf8, len, (uint32_t)(size_pt * 8.0f + 0.5f), style);
    const float *rx; const CGGlyph *rg;
    bool measured = width_cache_get(h, len, NULL);
    if (measured && (!glyphs || run_cache_get(h, len, &rx, &rg) >= 0)) return false;
    static _Thread_local struct { float size; int32_t style; CTFontRef font; } fonts[8];
    static _Thread_local int next = 0;
    CTFontRef font = NULL;
    for (int i = 0; i < 8 && !font; i++) if (fonts[i].font && fonts[i].size == size_pt && fonts[i].style == style) font = fonts[i].font;
    if (!font) {
        // The same quarter-point size the cached fonts use is not needed: a key is an exact size.
        font = make_ui_ct_font(size_pt, style);
        if (fonts[next].font) CFRelease(fonts[next].font);
        fonts[next].size = size_pt; fonts[next].style = style; fonts[next].font = font;
        next = (next + 1) & 7;
    }
    @autoreleasepool {
        NSString *str = [[NSString alloc] initWithBytes:utf8 length:(NSUInteger)len encoding:NSUTF8StringEncoding];
        if (!str || str.length == 0) return false;
        NSAttributedString *attr = [[NSAttributedString alloc] initWithString:str attributes:@{ NSFontAttributeName: (__bridge NSFont *)font }];
        CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)attr);
        if (!line) return false;
        if (!measured) width_cache_put(h, len, (float)CTLineGetTypographicBounds(line, NULL, NULL, NULL));
        if (glyphs) {
            run_cache_put(h, len, line, font);
            int32_t n = run_cache_get(h, len, &rx, &rg);
            if (n > 0) glyphs_ahead_add(rx, rg, n, size_pt, style);
        }
        CFRelease(line);
    }
    return true;
}

// The width cache on disk, so the first look at a chat after a restart doesn't measure it again.
// Hashes and widths only, no text. Good for one macOS build: its system font decides the widths.
typedef struct { char magic[8]; char os[48]; uint64_t count; } WidthFileHead;
#define WIDTH_FILE_MAGIC "DIRIWID1"

static void width_file_head(WidthFileHead *hd) {
    memset(hd, 0, sizeof *hd);
    memcpy(hd->magic, WIDTH_FILE_MAGIC, 8);
    size_t n = sizeof hd->os - 1;
    sysctlbyname("kern.osversion", hd->os, &n, NULL, 0);
}

int32_t diri_os_widths_load(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    WidthFileHead want, hd;
    width_file_head(&want);
    int32_t n = 0;
    if (fread(&hd, sizeof hd, 1, f) == 1 && memcmp(hd.magic, want.magic, 8) == 0 && memcmp(hd.os, want.os, sizeof hd.os) == 0 && hd.count <= WIDTH_CACHE_CAP) {
        uint64_t (*rows)[2] = malloc((size_t)hd.count * 16 + 1);
        if (rows && fread(rows, 16, (size_t)hd.count, f) == (size_t)hd.count) {
            for (uint64_t i = 0; i < hd.count; i++) width_cache_put_raw(rows[i][0], rows[i][1]);
            n = (int32_t)hd.count;
        }
        free(rows);
    }
    fclose(f);
    return n;
}

// Writes it when at least `min_new` words were added since the last save. Any thread.
bool diri_os_widths_save(const char *path, int32_t min_new) {
    if (atomic_load(&g_width_added) < (uint32_t)(min_new > 0 ? min_new : 1)) return false;
    atomic_store(&g_width_added, 0);
    char tmp[1100];
    snprintf(tmp, sizeof tmp, "%s.%d", path, getpid());
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    FILE *f = fd >= 0 ? fdopen(fd, "wb") : NULL;
    if (!f) { if (fd >= 0) close(fd); return false; }
    WidthFileHead hd;
    width_file_head(&hd);
    bool ok = fwrite(&hd, sizeof hd, 1, f) == 1;
    for (int i = 0; ok && i < WIDTH_CACHE_CAP; i++) {
        uint64_t v = atomic_load_explicit(&g_width_cache[i].val, memory_order_relaxed), k = atomic_load_explicit(&g_width_cache[i].key, memory_order_relaxed);
        if (v == 0) continue;
        uint64_t row[2] = { k ^ v, v };
        ok = fwrite(row, 16, 1, f) == 1;
        hd.count++;
    }
    ok = ok && fseek(f, 0, SEEK_SET) == 0 && fwrite(&hd, sizeof hd, 1, f) == 1;
    ok = fclose(f) == 0 && ok;
    if (!ok || rename(tmp, path) != 0) { unlink(tmp); return false; }
    return true;
}

float diri_os_line_height(float size_pt, int32_t font_style) {
    CTFontRef font = get_cached_ct_font(size_pt, font_style);
    return (float)(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font));
}

void diri_os_get_metrics(DiriMetrics *out) {
    if (out) *out = g_metrics;
}

void diri_os_set_cursor(int32_t cursor_kind) {
    if (cursor_kind == g_current_cursor) return;
    g_current_cursor = cursor_kind;
    switch (cursor_kind) {
        case 1: [[NSCursor pointingHandCursor] set]; break;
        case 2: [[NSCursor IBeamCursor] set]; break;
        case 3: [[NSCursor resizeLeftRightCursor] set]; break;
        case 4: [[NSCursor resizeUpDownCursor] set]; break;
        default: [[NSCursor arrowCursor] set]; break;
    }
}

int32_t diri_os_device_name(char *out_buf, int32_t buf_cap) {
    if (!out_buf || buf_cap <= 1) return 0;
    char host[256] = {0};
    if (gethostname(host, sizeof(host) - 1) == 0 && host[0] != '\0') {
        host[sizeof(host) - 1] = '\0';
        size_t n = strlen(host);
        if (n > 6 && strcmp(host + n - 6, ".local") == 0) {
            n -= 6;
            host[n] = '\0';
        }
        if (n > 0) {
            if ((int32_t)n >= buf_cap) n = (size_t)(buf_cap - 1);
            memcpy(out_buf, host, n);
            out_buf[n] = '\0';
            return (int32_t)n;
        }
    }
    const char *fallback = "Mac";
    size_t n = strlen(fallback);
    if ((int32_t)n >= buf_cap) n = (size_t)(buf_cap - 1);
    memcpy(out_buf, fallback, n);
    out_buf[n] = '\0';
    return (int32_t)n;
}

static void svg_skip_sep(const char **p) {
    while (**p == ' ' || **p == '\t' || **p == '\r' || **p == '\n' || **p == ',') (*p)++;
}

static bool svg_has_num(const char *p) {
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n' || *p == ',') p++;
    return (*p >= '0' && *p <= '9') || *p == '.' || *p == '-' || *p == '+';
}

static double svg_read_num(const char **p) {
    svg_skip_sep(p);
    const char *s = *p;
    double sign = 1.0;
    if (*s == '-') { sign = -1.0; s++; }
    else if (*s == '+') { s++; }
    double val = 0.0;
    while (*s >= '0' && *s <= '9') { val = val * 10.0 + (*s - '0'); s++; }
    if (*s == '.') {
        s++;
        double frac = 0.1;
        while (*s >= '0' && *s <= '9') { val += (*s - '0') * frac; frac *= 0.1; s++; }
    }
    if (*s == 'e' || *s == 'E') {
        s++;
        int esign = 1, exp = 0;
        if (*s == '-') { esign = -1; s++; }
        else if (*s == '+') { s++; }
        while (*s >= '0' && *s <= '9') { exp = exp * 10 + (*s - '0'); s++; }
        val *= pow(10.0, esign * exp);
    }
    *p = s;
    return sign * val;
}

static int svg_read_flag(const char **p) {
    svg_skip_sep(p);
    if (**p == '0' || **p == '1') {
        int f = (**p == '1') ? 1 : 0;
        (*p)++;
        return f;
    }
    return (int)svg_read_num(p);
}

// W3C SVG 1.1 F.6.5 endpoint-to-center elliptical arc -> cubic Bezier segments
static void svg_add_arc(CGMutablePathRef path, double x1, double y1, double rx, double ry,
                        double phi_deg, int large_arc, int sweep, double x2, double y2) {
    if (fabs(x1 - x2) < 1e-9 && fabs(y1 - y2) < 1e-9) return;
    rx = fabs(rx); ry = fabs(ry);
    if (rx < 1e-9 || ry < 1e-9) {
        CGPathAddLineToPoint(path, NULL, (CGFloat)x2, (CGFloat)y2);
        return;
    }
    double phi = phi_deg * (M_PI / 180.0);
    double cp = cos(phi), sp = sin(phi);
    double dx2 = (x1 - x2) * 0.5, dy2 = (y1 - y2) * 0.5;
    double x1p = cp * dx2 + sp * dy2;
    double y1p = -sp * dx2 + cp * dy2;
    double rx2 = rx * rx, ry2 = ry * ry;
    double x1p2 = x1p * x1p, y1p2 = y1p * y1p;
    double lam = x1p2 / rx2 + y1p2 / ry2;
    if (lam > 1.0) {
        double s = sqrt(lam);
        rx *= s; ry *= s;
        rx2 = rx * rx; ry2 = ry * ry;
    }
    double num = rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2;
    double den = rx2 * y1p2 + ry2 * x1p2;
    double sq = (den > 1e-12 && num > 0.0) ? sqrt(num / den) : 0.0;
    if (large_arc == sweep) sq = -sq;
    double cxp = sq * (rx * y1p / ry);
    double cyp = sq * (-ry * x1p / rx);
    double cx = cp * cxp - sp * cyp + (x1 + x2) * 0.5;
    double cy = sp * cxp + cp * cyp + (y1 + y2) * 0.5;

    double ux = (x1p - cxp) / rx, uy = (y1p - cyp) / ry;
    double vx = (-x1p - cxp) / rx, vy = (-y1p - cyp) / ry;
    double t1 = atan2(uy, ux);
    double dt = atan2(ux * vy - uy * vx, ux * vx + uy * vy);
    if (!sweep && dt > 0.0) dt -= 2.0 * M_PI;
    else if (sweep && dt < 0.0) dt += 2.0 * M_PI;

    int segs = (int)ceil(fabs(dt) / (M_PI * 0.5));
    if (segs < 1) segs = 1;
    double dseg = dt / (double)segs;
    double alpha = (4.0 / 3.0) * tan(dseg * 0.25);

    for (int i = 0; i < segs; i++) {
        double a1 = t1 + i * dseg;
        double a2 = a1 + dseg;
        double c1 = cos(a1), s1 = sin(a1);
        double c2 = cos(a2), s2 = sin(a2);
        double p1x = c1 - alpha * s1, p1y = s1 + alpha * c1;
        double p2x = c2 + alpha * s2, p2y = s2 - alpha * c2;
        double ex = cp * (rx * c2) - sp * (ry * s2) + cx;
        double ey = sp * (rx * c2) + cp * (ry * s2) + cy;
        double c1x = cp * (rx * p1x) - sp * (ry * p1y) + cx;
        double c1y = sp * (rx * p1x) + cp * (ry * p1y) + cy;
        double c2x = cp * (rx * p2x) - sp * (ry * p2y) + cx;
        double c2y = sp * (rx * p2x) + cp * (ry * p2y) + cy;
        CGPathAddCurveToPoint(path, NULL, (CGFloat)c1x, (CGFloat)c1y, (CGFloat)c2x, (CGFloat)c2y, (CGFloat)ex, (CGFloat)ey);
    }
}

static void svg_append_d(CGMutablePathRef path, const char *d) {
    const char *p = d;
    double cx = 0, cy = 0, sx = 0, sy = 0;
    double last_cpx = 0, last_cpy = 0;
    char cmd = 0, prev_cmd = 0;

    while (*p) {
        svg_skip_sep(&p);
        if (!*p) break;
        if ((*p >= 'A' && *p <= 'Z') || (*p >= 'a' && *p <= 'z')) {
            cmd = *p++;
        } else if (!cmd) {
            break;
        }
        bool rel = (cmd >= 'a' && cmd <= 'z');
        char u = rel ? (char)(cmd - 32) : cmd;

        if (u == 'Z') {
            CGPathCloseSubpath(path);
            cx = sx; cy = sy;
            prev_cmd = u;
            cmd = 0;
            continue;
        }
        if (u == 'M') {
            double x = svg_read_num(&p), y = svg_read_num(&p);
            if (rel) { x += cx; y += cy; }
            CGPathMoveToPoint(path, NULL, (CGFloat)x, (CGFloat)y);
            cx = sx = x; cy = sy = y;
            prev_cmd = 'M';
            cmd = rel ? 'l' : 'L';
            continue;
        }
        if (!svg_has_num(p)) { cmd = 0; continue; }

        switch (u) {
            case 'L': {
                double x = svg_read_num(&p), y = svg_read_num(&p);
                if (rel) { x += cx; y += cy; }
                CGPathAddLineToPoint(path, NULL, (CGFloat)x, (CGFloat)y);
                cx = x; cy = y;
                break;
            }
            case 'H': {
                double x = svg_read_num(&p);
                if (rel) x += cx;
                CGPathAddLineToPoint(path, NULL, (CGFloat)x, (CGFloat)cy);
                cx = x;
                break;
            }
            case 'V': {
                double y = svg_read_num(&p);
                if (rel) y += cy;
                CGPathAddLineToPoint(path, NULL, (CGFloat)cx, (CGFloat)y);
                cy = y;
                break;
            }
            case 'C': {
                double x1 = svg_read_num(&p), y1 = svg_read_num(&p);
                double x2 = svg_read_num(&p), y2 = svg_read_num(&p);
                double x = svg_read_num(&p), y = svg_read_num(&p);
                if (rel) { x1 += cx; y1 += cy; x2 += cx; y2 += cy; x += cx; y += cy; }
                CGPathAddCurveToPoint(path, NULL, (CGFloat)x1, (CGFloat)y1, (CGFloat)x2, (CGFloat)y2, (CGFloat)x, (CGFloat)y);
                last_cpx = x2; last_cpy = y2;
                cx = x; cy = y;
                break;
            }
            case 'S': {
                double x1 = (prev_cmd == 'C' || prev_cmd == 'S') ? (2.0 * cx - last_cpx) : cx;
                double y1 = (prev_cmd == 'C' || prev_cmd == 'S') ? (2.0 * cy - last_cpy) : cy;
                double x2 = svg_read_num(&p), y2 = svg_read_num(&p);
                double x = svg_read_num(&p), y = svg_read_num(&p);
                if (rel) { x2 += cx; y2 += cy; x += cx; y += cy; }
                CGPathAddCurveToPoint(path, NULL, (CGFloat)x1, (CGFloat)y1, (CGFloat)x2, (CGFloat)y2, (CGFloat)x, (CGFloat)y);
                last_cpx = x2; last_cpy = y2;
                cx = x; cy = y;
                break;
            }
            case 'Q': {
                double x1 = svg_read_num(&p), y1 = svg_read_num(&p);
                double x = svg_read_num(&p), y = svg_read_num(&p);
                if (rel) { x1 += cx; y1 += cy; x += cx; y += cy; }
                CGPathAddQuadCurveToPoint(path, NULL, (CGFloat)x1, (CGFloat)y1, (CGFloat)x, (CGFloat)y);
                last_cpx = x1; last_cpy = y1;
                cx = x; cy = y;
                break;
            }
            case 'T': {
                double x1 = (prev_cmd == 'Q' || prev_cmd == 'T') ? (2.0 * cx - last_cpx) : cx;
                double y1 = (prev_cmd == 'Q' || prev_cmd == 'T') ? (2.0 * cy - last_cpy) : cy;
                double x = svg_read_num(&p), y = svg_read_num(&p);
                if (rel) { x += cx; y += cy; }
                CGPathAddQuadCurveToPoint(path, NULL, (CGFloat)x1, (CGFloat)y1, (CGFloat)x, (CGFloat)y);
                last_cpx = x1; last_cpy = y1;
                cx = x; cy = y;
                break;
            }
            case 'A': {
                double rx = svg_read_num(&p), ry = svg_read_num(&p);
                double rot = svg_read_num(&p);
                int la = svg_read_flag(&p), sw = svg_read_flag(&p);
                double x = svg_read_num(&p), y = svg_read_num(&p);
                if (rel) { x += cx; y += cy; }
                svg_add_arc(path, cx, cy, rx, ry, rot, la, sw, x, y);
                cx = x; cy = y;
                break;
            }
            default:
                cmd = 0;
                break;
        }
        prev_cmd = u;
    }
}

static void draw_svg_paths(CGContextRef ctx, CGFloat s, CGFloat vb_w, CGFloat vb_h,
                           const char *const *paths, int count, bool even_odd) {
    CGFloat pad = s * 0.06;
    CGFloat avail = s - pad * 2.0;
    CGFloat sc = avail / ((vb_w > vb_h) ? vb_w : vb_h);
    CGFloat ox = (s - vb_w * sc) * 0.5;
    CGFloat oy = (s - vb_h * sc) * 0.5;

    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, ox, s - oy);
    CGContextScaleCTM(ctx, sc, -sc);
    CGContextSetRGBFillColor(ctx, 0.0, 0.0, 0.0, 1.0);

    CGMutablePathRef mp = CGPathCreateMutable();
    for (int i = 0; i < count; i++) {
        svg_append_d(mp, paths[i]);
    }
    CGContextAddPath(ctx, mp);
    if (even_odd) CGContextEOFillPath(ctx);
    else CGContextFillPath(ctx);
    CGPathRelease(mp);
    CGContextRestoreGState(ctx);
}

// Official Untitled UI stroke renderer (viewBox 0 0 24 24, round caps & joins, crisp Retina antialiasing!)
static void draw_svg_stroke_paths(CGContextRef ctx, CGFloat s,
                                  const char *const *paths, int count, CGFloat stroke_w) {
    CGFloat pad = s * 0.08;
    CGFloat avail = s - pad * 2.0;
    CGFloat sc = avail / 24.0;
    CGFloat ox = (s - 24.0 * sc) * 0.5;
    CGFloat oy = (s - 24.0 * sc) * 0.5;

    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, ox, s - oy);
    CGContextScaleCTM(ctx, sc, -sc);
    CGContextSetRGBStrokeColor(ctx, 0.0, 0.0, 0.0, 1.0);
    CGContextSetLineWidth(ctx, stroke_w);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);

    CGMutablePathRef mp = CGPathCreateMutable();
    for (int i = 0; i < count; i++) {
        svg_append_d(mp, paths[i]);
    }
    CGContextAddPath(ctx, mp);
    CGContextStrokePath(ctx);
    CGPathRelease(mp);
    CGContextRestoreGState(ctx);
}

// Project glyphs (lucide geometry, ISC): the icons a project can wear in the sidebar
// (project_style.odin). UI icon ids 100..155; keep the order in sync with PS_GLYPHS there.
#define DIRI_PROJECT_GLYPH_BASE 100
#define DIRI_PROJECT_GLYPH_COUNT 56
static const char *const k_project_glyphs[DIRI_PROJECT_GLYPH_COUNT] = {
        /* 100 folder */ "M20 20a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-7.9a2 2 0 0 1-1.69-.9L9.6 3.9A2 2 0 0 0 7.93 3H4a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2Z",
        /* 101 briefcase */ "M16 20V4a2 2 0 0 0-2-2h-4a2 2 0 0 0-2 2v16 M4 6h16a2 2 0 0 1 2 2v10a2 2 0 0 1 -2 2h-16a2 2 0 0 1 -2 -2v-10a2 2 0 0 1 2 -2Z",
        /* 102 circle-dollar-sign */ "M2 12a10 10 0 1 0 20 0a10 10 0 1 0 -20 0Z M16 8h-6a2 2 0 1 0 0 4h4a2 2 0 1 1 0 4H8 M12 18V6",
        /* 103 wallet */ "M19 7V4a1 1 0 0 0-1-1H5a2 2 0 0 0 0 4h15a1 1 0 0 1 1 1v4h-3a2 2 0 0 0 0 4h3a1 1 0 0 0 1-1v-2a1 1 0 0 0-1-1 M3 5v14a2 2 0 0 0 2 2h15a1 1 0 0 0 1-1v-4",
        /* 104 chart-line */ "M3 3v16a2 2 0 0 0 2 2h16 M19 9l-5 5-4-4-3 3",
        /* 105 building-2 */ "M10 12h4 M10 8h4 M14 21v-3a2 2 0 0 0-4 0v3 M6 10H4a2 2 0 0 0-2 2v7a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2V9a2 2 0 0 0-2-2h-2 M6 21V5a2 2 0 0 1 2-2h8a2 2 0 0 1 2 2v16",
        /* 106 mail */ "M22 7l-8.991 5.727a2 2 0 0 1-2.009 0L2 7 M4 4h16a2 2 0 0 1 2 2v12a2 2 0 0 1 -2 2h-16a2 2 0 0 1 -2 -2v-12a2 2 0 0 1 2 -2Z",
        /* 107 calendar */ "M8 2v3 M16 2v3 M5 3h14a2 2 0 0 1 2 2v14a2 2 0 0 1 -2 2h-14a2 2 0 0 1 -2 -2v-14a2 2 0 0 1 2 -2Z M3 9h18",
        /* 108 code-xml */ "M18 16l 4-4-4-4 M6 8l-4 4 4 4 M14.5 4l-5 16",
        /* 109 square-terminal */ "M7 11l 2-2-2-2 M11 13h4 M5 3h14a2 2 0 0 1 2 2v14a2 2 0 0 1 -2 2h-14a2 2 0 0 1 -2 -2v-14a2 2 0 0 1 2 -2Z",
        /* 110 database */ "M3 5a9 3 0 1 0 18 0a9 3 0 1 0 -18 0Z M3 5V19A9 3 0 0 0 21 19V5 M3 12A9 3 0 0 0 21 12",
        /* 111 cpu */ "M12 20v2 M12 2v2 M17 20v2 M17 2v2 M2 12h2 M2 17h2 M2 7h2 M20 12h2 M20 17h2 M20 7h2 M7 20v2 M7 2v2 M6 4h12a2 2 0 0 1 2 2v12a2 2 0 0 1 -2 2h-12a2 2 0 0 1 -2 -2v-12a2 2 0 0 1 2 -2Z M9 8h6a1 1 0 0 1 1 1v6a1 1 0 0 1 -1 1h-6a1 1 0 0 1 -1 -1v-6a1 1 0 0 1 1 -1Z",
        /* 112 bug */ "M12 20v-9 M14 7a4 4 0 0 1 4 4v3a6 6 0 0 1-12 0v-3a4 4 0 0 1 4-4z M14.12 3.88 16 2 M21 21a4 4 0 0 0-3.81-4 M21 5a4 4 0 0 1-3.55 3.97 M22 13h-4 M3 21a4 4 0 0 1 3.81-4 M3 5a4 4 0 0 0 3.55 3.97 M6 13H2 M8 2l 1.88 1.88 M9 7.13V6a3 3 0 1 1 6 0v1.13",
        /* 113 bot */ "M12 8V4H8 M6 8h12a2 2 0 0 1 2 2v8a2 2 0 0 1 -2 2h-12a2 2 0 0 1 -2 -2v-8a2 2 0 0 1 2 -2Z M2 14h2 M20 14h2 M15 13v2 M9 13v2",
        /* 114 cloud */ "M17.5 19H9a7 7 0 1 1 6.71-9h1.79a4.5 4.5 0 1 1 0 9Z",
        /* 115 globe */ "M2 12a10 10 0 1 0 20 0a10 10 0 1 0 -20 0Z M12 2a14.5 14.5 0 0 0 0 20 14.5 14.5 0 0 0 0-20 M2 12h20",
        /* 116 book */ "M4 19.5v-15A2.5 2.5 0 0 1 6.5 2H19a1 1 0 0 1 1 1v18a1 1 0 0 1-1 1H6.5a1 1 0 0 1 0-5H20",
        /* 117 graduation-cap */ "M21.42 10.922a1 1 0 0 0-.019-1.838L12.83 5.18a2 2 0 0 0-1.66 0L2.6 9.08a1 1 0 0 0 0 1.832l8.57 3.908a2 2 0 0 0 1.66 0z M22 10v6 M6 12.5V16a6 3 0 0 0 12 0v-3.5",
        /* 118 pen-line */ "M13 21h8 M21.174 6.812a1 1 0 0 0-3.986-3.987L3.842 16.174a2 2 0 0 0-.5.83l-1.321 4.352a.5.5 0 0 0 .623.622l4.353-1.32a2 2 0 0 0 .83-.497z",
        /* 119 lightbulb */ "M15 14c.2-1 .7-1.7 1.5-2.5 1-.9 1.5-2.2 1.5-3.5A6 6 0 0 0 6 8c0 1 .2 2.2 1.5 3.5.7.7 1.3 1.5 1.5 2.5 M9 18h6 M10 22h4",
        /* 120 brain */ "M12 18V5 M15 13a4.17 4.17 0 0 1-3-4 4.17 4.17 0 0 1-3 4 M17.598 6.5A3 3 0 1 0 12 5a3 3 0 1 0-5.598 1.5 M17.997 5.125a4 4 0 0 1 2.526 5.77 M18 18a4 4 0 0 0 2-7.464 M19.967 17.483A4 4 0 1 1 12 18a4 4 0 1 1-7.967-.517 M6 18a4 4 0 0 1-2-7.464 M6.003 5.125a4 4 0 0 0-2.526 5.77",
        /* 121 flask-conical */ "M14 2v6a2 2 0 0 0 .245.96l5.51 10.08A2 2 0 0 1 18 22H6a2 2 0 0 1-1.755-2.96l5.51-10.08A2 2 0 0 0 10 8V2 M6.453 15h11.094 M8.5 2h7",
        /* 122 puzzle */ "M15.39 4.39a1 1 0 0 0 1.68-.474 2.5 2.5 0 1 1 3.014 3.015 1 1 0 0 0-.474 1.68l1.683 1.682a2.414 2.414 0 0 1 0 3.414L19.61 15.39a1 1 0 0 1-1.68-.474 2.5 2.5 0 1 0-3.014 3.015 1 1 0 0 1 .474 1.68l-1.683 1.682a2.414 2.414 0 0 1-3.414 0L8.61 19.61a1 1 0 0 0-1.68.474 2.5 2.5 0 1 1-3.014-3.015 1 1 0 0 0 .474-1.68l-1.683-1.682a2.414 2.414 0 0 1 0-3.414L4.39 8.61a1 1 0 0 1 1.68.474 2.5 2.5 0 1 0 3.014-3.015 1 1 0 0 1-.474-1.68l1.683-1.682a2.414 2.414 0 0 1 3.414 0z",
        /* 123 target */ "M2 12a10 10 0 1 0 20 0a10 10 0 1 0 -20 0Z M6 12a6 6 0 1 0 12 0a6 6 0 1 0 -12 0Z M10 12a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z",
        /* 124 palette */ "M12 22a1 1 0 0 1 0-20 10 9 0 0 1 10 9 5 5 0 0 1-5 5h-2.25a1.75 1.75 0 0 0-1.4 2.8l.3.4a1.75 1.75 0 0 1-1.4 2.8z M13 6.5a0.5 0.5 0 1 0 1 0a0.5 0.5 0 1 0 -1 0Z M17 10.5a0.5 0.5 0 1 0 1 0a0.5 0.5 0 1 0 -1 0Z M6 12.5a0.5 0.5 0 1 0 1 0a0.5 0.5 0 1 0 -1 0Z M8 7.5a0.5 0.5 0 1 0 1 0a0.5 0.5 0 1 0 -1 0Z",
        /* 125 image */ "M5 3h14a2 2 0 0 1 2 2v14a2 2 0 0 1 -2 2h-14a2 2 0 0 1 -2 -2v-14a2 2 0 0 1 2 -2Z M7 9a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z M21 15l-3.086-3.086a2 2 0 0 0-2.828 0L6 21",
        /* 126 camera */ "M13.997 4a2 2 0 0 1 1.76 1.05l.486.9A2 2 0 0 0 18.003 7H20a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V9a2 2 0 0 1 2-2h1.997a2 2 0 0 0 1.759-1.048l.489-.904A2 2 0 0 1 10.004 4z M9 13a3 3 0 1 0 6 0a3 3 0 1 0 -6 0Z",
        /* 127 film */ "M5 3h14a2 2 0 0 1 2 2v14a2 2 0 0 1 -2 2h-14a2 2 0 0 1 -2 -2v-14a2 2 0 0 1 2 -2Z M7 3v18 M3 7.5h4 M3 12h18 M3 16.5h4 M17 3v18 M17 7.5h4 M17 16.5h4",
        /* 128 music */ "M9 18V5l12-2v13 M3 18a3 3 0 1 0 6 0a3 3 0 1 0 -6 0Z M15 16a3 3 0 1 0 6 0a3 3 0 1 0 -6 0Z",
        /* 129 headphones */ "M3 14h3a2 2 0 0 1 2 2v3a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-7a9 9 0 0 1 18 0v7a2 2 0 0 1-2 2h-1a2 2 0 0 1-2-2v-3a2 2 0 0 1 2-2h3",
        /* 130 gamepad-2 */ "M6 11L10 11 M8 9L8 13 M15 12L15.01 12 M18 10L18.01 10 M17.32 5H6.68a4 4 0 0 0-3.978 3.59c-.006.052-.01.101-.017.152C2.604 9.416 2 14.456 2 16a3 3 0 0 0 3 3c1 0 1.5-.5 2-1l1.414-1.414A2 2 0 0 1 9.828 16h4.344a2 2 0 0 1 1.414.586L17 18c.5.5 1 1 2 1a3 3 0 0 0 3-3c0-1.545-.604-6.584-.685-7.258-.007-.05-.011-.1-.017-.151A4 4 0 0 0 17.32 5z",
        /* 131 smartphone */ "M7 2h10a2 2 0 0 1 2 2v16a2 2 0 0 1 -2 2h-10a2 2 0 0 1 -2 -2v-16a2 2 0 0 1 2 -2Z M12 18h.01",
        /* 132 message-circle */ "M2.992 16.342a2 2 0 0 1 .094 1.167l-1.065 3.29a1 1 0 0 0 1.236 1.168l3.413-.998a2 2 0 0 1 1.099.092 10 10 0 1 0-4.777-4.719",
        /* 133 users */ "M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2 M16 3.128a4 4 0 0 1 0 7.744 M22 21v-2a4 4 0 0 0-3-3.87 M5 7a4 4 0 1 0 8 0a4 4 0 1 0 -8 0Z",
        /* 134 bell */ "M10.268 21a2 2 0 0 0 3.464 0 M3.262 15.326A1 1 0 0 0 4 17h16a1 1 0 0 0 .74-1.673C19.41 13.956 18 12.499 18 8A6 6 0 0 0 6 8c0 4.499-1.411 5.956-2.738 7.326",
        /* 135 lock */ "M5 11h14a2 2 0 0 1 2 2v7a2 2 0 0 1 -2 2h-14a2 2 0 0 1 -2 -2v-7a2 2 0 0 1 2 -2Z M7 11V7a5 5 0 0 1 10 0v4",
        /* 136 key-round */ "M2.586 17.414A2 2 0 0 0 2 18.828V21a1 1 0 0 0 1 1h3a1 1 0 0 0 1-1v-1a1 1 0 0 1 1-1h1a1 1 0 0 0 1-1v-1a1 1 0 0 1 1-1h.172a2 2 0 0 0 1.414-.586l.814-.814a6.5 6.5 0 1 0-4-4z M16 7.5a0.5 0.5 0 1 0 1 0a0.5 0.5 0 1 0 -1 0Z",
        /* 137 shield */ "M20 13c0 5-3.5 7.5-7.66 8.95a1 1 0 0 1-.67-.01C7.5 20.5 4 18 4 13V6a1 1 0 0 1 1-1c2 0 4.5-1.2 6.24-2.72a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1z",
        /* 138 wrench */ "M14.7 6.3a1 1 0 0 0 0 1.4l1.6 1.6a1 1 0 0 0 1.4 0l3.106-3.105c.32-.322.863-.22.983.218a6 6 0 0 1-8.259 7.057l-7.91 7.91a1 1 0 0 1-2.999-3l7.91-7.91a6 6 0 0 1 7.057-8.259c.438.12.54.662.219.984z",
        /* 139 flag */ "M4 22V4a1 1 0 0 1 .4-.8A6 6 0 0 1 8 2c3 0 5 2 7.333 2q2 0 3.067-.8A1 1 0 0 1 20 4v10a1 1 0 0 1-.4.8A6 6 0 0 1 16 16c-3 0-5-2-8-2a6 6 0 0 0-4 1.528",
        /* 140 house */ "M15 21v-8a1 1 0 0 0-1-1h-4a1 1 0 0 0-1 1v8 M3 10a2 2 0 0 1 .709-1.528l7-6a2 2 0 0 1 2.582 0l7 6A2 2 0 0 1 21 10v9a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z",
        /* 141 shopping-cart */ "M2.05 2.05l 1.099-.028a1 1 0 0 1 1.008.815l2.69 14.347A1 1 0 0 0 7.83 18H18 M4.563 5h16.435a1 1 0 0 1 .981 1.204l-1.026 6.226A2 2 0 0 1 18.962 14H6.25 M16 20a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z M6 20a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z",
        /* 142 gift */ "M12 7v14 M20 11v8a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2v-8 M7.5 7a1 1 0 0 1 0-5A4.8 8 0 0 1 12 7a4.8 8 0 0 1 4.5-5 1 1 0 0 1 0 5 M4 7h16a1 1 0 0 1 1 1v2a1 1 0 0 1 -1 1h-16a1 1 0 0 1 -1 -1v-2a1 1 0 0 1 1 -1Z",
        /* 143 coffee */ "M10 2v2 M14 2v2 M16 8a1 1 0 0 1 1 1v8a4 4 0 0 1-4 4H7a4 4 0 0 1-4-4V9a1 1 0 0 1 1-1h14a4 4 0 1 1 0 8h-1 M6 2v2",
        /* 144 utensils */ "M3 2v7c0 1.1.9 2 2 2h4a2 2 0 0 0 2-2V2 M7 2v20 M21 15V2a5 5 0 0 0-5 5v6c0 1.1.9 2 2 2h3Zm0 0v7",
        /* 145 heart */ "M2 9.5a5.5 5.5 0 0 1 9.591-3.676.56.56 0 0 0 .818 0A5.49 5.49 0 0 1 22 9.5c0 2.29-1.5 4-3 5.5l-5.492 5.313a2 2 0 0 1-3 .019L5 15c-1.5-1.5-3-3.2-3-5.5",
        /* 146 star */ "M11.525 2.295a.53.53 0 0 1 .95 0l2.31 4.679a2.123 2.123 0 0 0 1.595 1.16l5.166.756a.53.53 0 0 1 .294.904l-3.736 3.638a2.123 2.123 0 0 0-.611 1.878l.882 5.14a.53.53 0 0 1-.771.56l-4.618-2.428a2.122 2.122 0 0 0-1.973 0L6.396 21.01a.53.53 0 0 1-.77-.56l.881-5.139a2.122 2.122 0 0 0-.611-1.879L2.16 9.795a.53.53 0 0 1 .294-.906l5.165-.755a2.122 2.122 0 0 0 1.597-1.16z",
        /* 147 trophy */ "M10 14.66V17a1 1 0 0 1-1 1 2 2 0 0 0-2 2v2 M14 14.66V17a1 1 0 0 0 1 1 2 2 0 0 1 2 2v2 M17.916 10H19.5A2.5 2.5 0 0 0 22 7.5V5a1 1 0 0 0-1-1h-3 M4 22h16 M6 9a6 6 0 0 0 12 0V3a1 1 0 0 0-1-1H7a1 1 0 0 0-1 1z M6.084 10H4.5A2.5 2.5 0 0 1 2 7.5V5a1 1 0 0 1 1-1h3",
        /* 148 rocket */ "M12 15v5s3.03-.55 4-2c1.08-1.62 0-5 0-5 M4.5 16.5c-1.5 1.26-2 5-2 5s3.74-.5 5-2c.71-.84.7-2.13-.09-2.91a2.18 2.18 0 0 0-2.91-.09 M9 12a22 22 0 0 1 2-3.95A12.88 12.88 0 0 1 22 2c0 2.72-.78 7.5-6 11a22.4 22.4 0 0 1-4 2z M9 12H4s.55-3.03 2-4c1.62-1.08 5 .05 5 .05",
        /* 149 plane */ "M17.8 19.2 16 11l3.5-3.5C21 6 21.5 4 21 3c-1-.5-3 0-4.5 1.5L13 8 4.8 6.2c-.5-.1-.9.1-1.1.5l-.3.5c-.2.5-.1 1 .3 1.3L9 12l-2 3H4l-1 1 3 2 2 3 1-1v-3l3-2 3.5 5.3c.3.4.8.5 1.3.3l.5-.2c.4-.3.6-.7.5-1.2z",
        /* 150 map */ "M14.106 5.553a2 2 0 0 0 1.788 0l3.659-1.83A1 1 0 0 1 21 4.619v12.764a1 1 0 0 1-.553.894l-4.553 2.277a2 2 0 0 1-1.788 0l-4.212-2.106a2 2 0 0 0-1.788 0l-3.659 1.83A1 1 0 0 1 3 19.381V6.618a1 1 0 0 1 .553-.894l4.553-2.277a2 2 0 0 1 1.788 0z M15 5.764v15 M9 3.236v15",
        /* 151 mountain */ "M8 3l 4 8 5-5 5 15H2L8 3z",
        /* 152 leaf */ "M11 20a10 10 0 0010-10 25.9 25.9 0 00-1.04-7.281 1 1 0 00-1.755-.325C15.833 5.5 13 5.5 9.8 6.1A7 7 0 0011 20 M2 21a5 5 0 012.911-4.544C7.613 15.212 8.351 15.24 11 13",
        /* 153 zap */ "M15.914 4a1.5 1.5 0 00-2.474-1.561l-9 9A1.5 1.5 0 005.5 14h4.002a.5.5 0 01.471.666L8.086 20a1.5 1.5 0 002.475 1.56l9-9A1.5 1.5 0 0018.5 10h-3.997a.5.5 0 01-.472-.667z",
        /* 154 anchor */ "M12 6v16 M19 13l 2-1a9 9 0 0 1-18 0l2 1 M9 11h6 M10 4a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z",
        /* 155 paw-print */ "M9 4a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z M16 8a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z M18 16a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z M9 10a5 5 0 0 1 5 5v3.5a3.5 3.5 0 0 1-6.84 1.045Q6.52 17.48 4.46 16.84A3.5 3.5 0 0 1 5.5 10Z",
};

// Official @untitledui/icons@0.0.23 SVG stroke paths (viewBox 0 0 24 24):
// 0=SearchMd, 1=Plus, 2=XClose, 3=Settings01, 4=Moon01, 5=Sun,
// 6=LayoutLeft, 7=LayoutRight, 8=ChevronDown, 9=ChevronUp,
// 10=ChevronSelectorVertical, 11=ArrowUp, 12=Copy01, 13=Check,
// 14=Bell01, 15=Palette, 16=InfoCircle, 17=Columns02
static void draw_cg_ui_icon(CGContextRef ctx, int32_t icon_id, CGFloat s) {
    CGFloat sw = 1.9;
    if (icon_id >= DIRI_PROJECT_GLYPH_BASE && icon_id < DIRI_PROJECT_GLYPH_BASE + DIRI_PROJECT_GLYPH_COUNT) {
        draw_svg_stroke_paths(ctx, s, &k_project_glyphs[icon_id - DIRI_PROJECT_GLYPH_BASE], 1, sw);
        return;
    }
    switch (icon_id) {
        case 0: { // SearchMd
            static const char *const p[] = {
                "m21 21-4.35-4.35M19 11a8 8 0 1 1-16 0 8 8 0 0 1 16 0Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 1: { // Plus
            static const char *const p[] = { "M12 5v14m-7-7h14" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 2: { // XClose
            static const char *const p[] = { "M18 6 6 18M6 6l12 12" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 3: { // Settings01
            static const char *const p[] = {
                "M12 15a3 3 0 1 0 0-6 3 3 0 0 0 0 6Z",
                "M18.727 14.727a1.5 1.5 0 0 0 .3 1.655l.055.054a1.816 1.816 0 0 1 0 2.573 1.818 1.818 0 0 1-2.573 0l-.055-.055a1.5 1.5 0 0 0-1.654-.3 1.5 1.5 0 0 0-.91 1.373v.155a1.818 1.818 0 1 1-3.636 0V20.1a1.5 1.5 0 0 0-.981-1.373 1.5 1.5 0 0 0-1.655.3l-.054.055a1.818 1.818 0 0 1-3.106-1.287 1.818 1.818 0 0 1 .533-1.286l.054-.055a1.5 1.5 0 0 0 .3-1.654 1.5 1.5 0 0 0-1.372-.91h-.155a1.818 1.818 0 1 1 0-3.636H3.9a1.5 1.5 0 0 0 1.373-.981 1.5 1.5 0 0 0-.3-1.655l-.055-.054A1.818 1.818 0 1 1 7.491 4.99l.054.054a1.5 1.5 0 0 0 1.655.3h.073a1.5 1.5 0 0 0 .909-1.372v-.155a1.818 1.818 0 0 1 3.636 0V3.9a1.499 1.499 0 0 0 .91 1.373 1.5 1.5 0 0 0 1.654-.3l.054-.055a1.817 1.817 0 0 1 2.573 0 1.819 1.819 0 0 1 0 2.573l-.055.054a1.5 1.5 0 0 0-.3 1.655v.073a1.5 1.5 0 0 0 1.373.909h.155a1.818 1.818 0 0 1 0 3.636H20.1a1.499 1.499 0 0 0-1.373.91Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 2, 1.75);
            break;
        }
        case 4: { // Moon01
            static const char *const p[] = {
                "M22 15.844a10.424 10.424 0 0 1-4.306.925c-5.779 0-10.463-4.684-10.463-10.462 0-1.536.33-2.994.925-4.307A10.464 10.464 0 0 0 2 11.538C2 17.316 6.684 22 12.462 22c4.243 0 7.896-2.526 9.538-6.156Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 5: { // Sun
            static const char *const p[] = {
                "M12 2v2m0 16v2M4 12H2m4.314-5.686L4.9 4.9m12.786 1.414L19.1 4.9M6.314 17.69 4.9 19.104m12.786-1.414 1.414 1.414M22 12h-2m-3 0a5 5 0 1 1-10 0 5 5 0 0 1 10 0Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 6: { // LayoutLeft
            static const char *const p[] = {
                "M9 3v18M7.8 3h8.4c1.68 0 2.52 0 3.162.327a3 3 0 0 1 1.311 1.311C21 5.28 21 6.12 21 7.8v8.4c0 1.68 0 2.52-.327 3.162a3 3 0 0 1-1.311 1.311C18.72 21 17.88 21 16.2 21H7.8c-1.68 0-2.52 0-3.162-.327a3 3 0 0 1-1.311-1.311C3 18.72 3 17.88 3 16.2V7.8c0-1.68 0-2.52.327-3.162a3 3 0 0 1 1.311-1.311C5.28 3 6.12 3 7.8 3Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 7: { // LayoutRight
            static const char *const p[] = {
                "M15 3v18M7.8 3h8.4c1.68 0 2.52 0 3.162.327a3 3 0 0 1 1.311 1.311C21 5.28 21 6.12 21 7.8v8.4c0 1.68 0 2.52-.327 3.162a3 3 0 0 1-1.311 1.311C18.72 21 17.88 21 16.2 21H7.8c-1.68 0-2.52 0-3.162-.327a3 3 0 0 1-1.311-1.311C3 18.72 3 17.88 3 16.2V7.8c0-1.68 0-2.52.327-3.162a3 3 0 0 1 1.311-1.311C5.28 3 6.12 3 7.8 3Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 8: { // ChevronDown
            static const char *const p[] = { "m6 9 6 6 6-6" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 9: { // ChevronUp
            static const char *const p[] = { "m18 15-6-6-6 6" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 10: { // ChevronSelectorVertical
            static const char *const p[] = { "m7 15 5 5 5-5M7 9l5-5 5 5" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 11: { // ArrowUp
            static const char *const p[] = { "M12 19V5m0 0-7 7m7-7 7 7" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 12: { // Copy01
            static const char *const p[] = {
                "M5 15c-.932 0-1.398 0-1.765-.152a2 2 0 0 1-1.083-1.083C2 13.398 2 12.932 2 12V5.2c0-1.12 0-1.68.218-2.108a2 2 0 0 1 .874-.874C3.52 2 4.08 2 5.2 2H12c.932 0 1.398 0 1.765.152a2 2 0 0 1 1.083 1.083C15 3.602 15 4.068 15 5m-2.8 17h6.6c1.12 0 1.68 0 2.108-.218a2 2 0 0 0 .874-.874C22 20.48 22 19.92 22 18.8v-6.6c0-1.12 0-1.68-.218-2.108a2 2 0 0 0-.874-.874C20.48 9 19.92 9 18.8 9h-6.6c-1.12 0-1.68 0-2.108.218a2 2 0 0 0-.874.874C9 10.52 9 11.08 9 12.2v6.6c0 1.12 0 1.68.218 2.108a2 2 0 0 0 .874.874C10.52 22 11.08 22 12.2 22Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.8);
            break;
        }
        case 13: { // Check
            static const char *const p[] = { "M20 6 9 17l-5-5" };
            draw_svg_stroke_paths(ctx, s, p, 1, 2.1);
            break;
        }
        case 14: { // Bell01
            static const char *const p[] = {
                "M9.354 21c.705.622 1.632 1 2.646 1s1.94-.378 2.646-1M18 8A6 6 0 1 0 6 8c0 3.09-.78 5.206-1.65 6.605-.735 1.18-1.102 1.771-1.089 1.936.015.182.054.252.2.36.133.099.732.099 1.928.099H18.61c1.196 0 1.795 0 1.927-.098.147-.11.186-.179.2-.361.014-.165-.353-.755-1.088-1.936C18.78 13.206 18 11.09 18 8Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.85);
            break;
        }
        case 15: { // Palette
            static const char *const p[] = {
                "M2 12c0 5.523 4.477 10 10 10a3 3 0 0 0 3-3v-.5c0-.464 0-.697.026-.892a3 3 0 0 1 2.582-2.582c.195-.026.428-.026.892-.026h.5a3 3 0 0 0 3-3c0-5.523-4.477-10-10-10S2 6.477 2 12Z",
                "M7 13a1 1 0 1 0 0-2 1 1 0 0 0 0 2Zm9-4a1 1 0 1 0 0-2 1 1 0 0 0 0 2Zm-6-1a1 1 0 1 0 0-2 1 1 0 0 0 0 2Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 2, 1.8);
            break;
        }
        case 16: { // InfoCircle
            static const char *const p[] = {
                "M12 16v-4m0-4h.01M22 12c0 5.523-4.477 10-10 10S2 17.523 2 12 6.477 2 12 2s10 4.477 10 10Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 17: { // Columns02
            static const char *const p[] = {
                "M12 3v18M7.8 3h8.4c1.68 0 2.52 0 3.162.327a3 3 0 0 1 1.311 1.311C21 5.28 21 6.12 21 7.8v8.4c0 1.68 0 2.52-.327 3.162a3 3 0 0 1-1.311 1.311C18.72 21 17.88 21 16.2 21H7.8c-1.68 0-2.52 0-3.162-.327a3 3 0 0 1-1.311-1.311C3 18.72 3 17.88 3 16.2V7.8c0-1.68 0-2.52.327-3.162a3 3 0 0 1 1.311-1.311C5.28 3 6.12 3 7.8 3Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 18: { // TerminalSquare
            static const char *const p[] = {
                "m7 15 3-3-3-3m6 6h4m-9.2 6h8.4c1.68 0 2.52 0 3.162-.327a3 3 0 0 0 1.311-1.311C21 18.72 21 17.88 21 16.2V7.8c0-1.68 0-2.52-.327-3.162a3 3 0 0 0-1.311-1.311C18.72 3 17.88 3 16.2 3H7.8c-1.68 0-2.52 0-3.162.327a3 3 0 0 0-1.311 1.311C3 5.28 3 6.12 3 7.8v8.4c0 1.68 0 2.52.327 3.162a3 3 0 0 0 1.311 1.311C5.28 21 6.12 21 7.8 21Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 19: { // MessageChatCircle
            static const char *const p[] = {
                "M6.094 11.229A8.01 8.01 0 0 1 6 10c0-4.418 3.605-8 8.053-8 4.447 0 8.052 3.582 8.052 8a7.94 7.94 0 0 1-.52 2.835c-.07.182-.105.274-.12.345a.897.897 0 0 0-.024.194c-.002.073.008.153.028.314l.403 3.27c.043.355.065.532.006.66a.5.5 0 0 1-.257.252c-.13.055-.306.03-.66-.022l-3.184-.467c-.167-.024-.25-.037-.326-.036a.898.898 0 0 0-.2.021 2.989 2.989 0 0 0-.358.122 8.174 8.174 0 0 1-4.07.42M7.632 22C10.597 22 13 19.538 13 16.5S10.597 11 7.632 11c-2.965 0-5.369 2.462-5.369 5.5 0 .61.097 1.198.277 1.747.075.232.113.348.126.427.013.083.015.13.01.213-.005.08-.025.17-.065.351L2 22l2.995-.409c.163-.022.245-.034.316-.033.076 0 .115.005.19.02.07.013.173.05.381.123a5.246 5.246 0 0 0 1.75.299Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 20: { // File06
            static const char *const p[] = {
                "M14 2.27V6.4c0 .56 0 .84.109 1.054a1 1 0 0 0 .437.437c.214.11.494.11 1.054.11h4.13M16 13H8m8 4H8m2-8H8m6-7H8.8c-1.68 0-2.52 0-3.162.327a3 3 0 0 0-1.311 1.311C4 4.28 4 5.12 4 6.8v10.4c0 1.68 0 2.52.327 3.162a3 3 0 0 0 1.311 1.311C6.28 22 7.12 22 8.8 22h6.4c1.68 0 2.52 0 3.162-.327a3 3 0 0 0 1.311-1.311C20 19.72 20 18.88 20 17.2V8l-6-6Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 21: { // Globe02
            static const char *const p[] = {
                "M12 2a15.3 15.3 0 0 1 4 10 15.3 15.3 0 0 1-4 10m0-20a15.3 15.3 0 0 0-4 10 15.3 15.3 0 0 0 4 10m0-20C6.477 2 2 6.477 2 12s4.477 10 10 10m0-20c5.523 0 10 4.477 10 10s-4.477 10-10 10M2.5 9h19m-19 6h19"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 22: { // Folder
            static const char *const p[] = {
                "m13 7-1.116-2.231c-.32-.642-.481-.963-.72-1.198a2 2 0 0 0-.748-.462C10.1 3 9.74 3 9.022 3H5.2c-1.12 0-1.68 0-2.108.218a2 2 0 0 0-.874.874C2 4.52 2 5.08 2 6.2V7m0 0h15.2c1.68 0 2.52 0 3.162.327a3 3 0 0 1 1.311 1.311C22 9.28 22 10.12 22 11.8v4.4c0 1.68 0 2.52-.327 3.162a3 3 0 0 1-1.311 1.311C19.72 21 18.88 21 17.2 21H6.8c-1.68 0-2.52 0-3.162-.327a3 3 0 0 1-1.311-1.311C2 18.72 2 17.88 2 16.2V7Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 23: { // DotsHorizontal
            static const char *const p[] = {
                "M12 13a1 1 0 1 0 0-2 1 1 0 0 0 0 2Zm7 0a1 1 0 1 0 0-2 1 1 0 0 0 0 2ZM5 13a1 1 0 1 0 0-2 1 1 0 0 0 0 2Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 24: { // GitBranch02 (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M6 3v12m0 0a3 3 0 1 0 3 3m-3-3a3 3 0 0 1 3 3m9-9a3 3 0 1 0 0-6 3 3 0 0 0 0 6Zm0 0a9 9 0 0 1-9 9"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 25: { // SwitchHorizontal01 (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M20 17H4m0 0 4-4m-4 4 4 4M4 7h16m0 0-4-4m4 4-4 4"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 26: { // Pin02 (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M8.377 15.616 2.72 21.273m8.974-14.631-1.56 1.56a2.1 2.1 0 0 1-.264.242 1 1 0 0 1-.207.111c-.082.032-.17.05-.347.085l-3.665.733c-.952.19-1.428.286-1.65.537a1 1 0 0 0-.243.8c.046.333.39.677 1.076 1.363l7.086 7.086c.686.687 1.03 1.03 1.362 1.076a1 1 0 0 0 .801-.242c.251-.223.346-.7.537-1.651l.733-3.665a2.11 2.11 0 0 1 .085-.347.997.997 0 0 1 .11-.207c.051-.072.115-.136.242-.263l1.561-1.561c.082-.082.122-.122.167-.158.04-.031.082-.06.126-.085.05-.029.103-.051.208-.097l2.495-1.069c.727-.312 1.091-.467 1.256-.72a1 1 0 0 0 .144-.747c-.06-.295-.34-.575-.9-1.135l-5.142-5.143c-.56-.56-.84-.84-1.135-.9a1 1 0 0 0-.748.145c-.252.165-.407.529-.72 1.256l-1.068 2.495a2.096 2.096 0 0 1-.097.208.998.998 0 0 1-.085.126 2.065 2.065 0 0 1-.158.167Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.85);
            break;
        }
        case 27: { // Archive (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M4 7.997a2.295 2.295 0 0 1-.39-.035A2 2 0 0 1 2.038 6.39C2 6.197 2 5.965 2 5.5s0-.697.038-.89A2 2 0 0 1 3.61 3.038C3.803 3 4.035 3 4.5 3h15c.465 0 .697 0 .89.038a2 2 0 0 1 1.572 1.572c.038.193.038.425.038.89s0 .697-.038.89a2 2 0 0 1-1.572 1.572c-.107.02-.226.03-.39.035M10 13h4M4 8h16v8.2c0 1.68 0 2.52-.327 3.162a3 3 0 0 1-1.311 1.311C17.72 21 16.88 21 15.2 21H8.8c-1.68 0-2.52 0-3.162-.327a3 3 0 0 1-1.311-1.311C4 18.72 4 17.88 4 16.2V8Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.85);
            break;
        }
        case 28: { // ArrowLeft (@untitledui/icons@0.0.23)
            static const char *const p[] = { "M19 12H5m0 0 7 7m-7-7 7-7" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 29: { // ArrowRight (@untitledui/icons@0.0.23)
            static const char *const p[] = { "M5 12h14m0 0-7-7m7 7-7 7" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 30: { // RefreshCw01 (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M21 3v5h-5",
                "M3 21v-5h5",
                "M22 10s-2.005-2.732-3.32-4.047c-1.316-1.316-3.143-2.053-5.03-2.053-3.91 0-7.147 3.012-7.55 6.89",
                "M2 14s2.005 2.732 3.32 4.047c1.316 1.316 3.143 2.053 5.03 2.053 3.91 0 7.147-3.012 7.55-6.89"
            };
            draw_svg_stroke_paths(ctx, s, p, 4, 1.85);
            break;
        }
        case 31: { // LinkExternal01 (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M21 9V3m0 0h-6m6 0-8 8",
                "M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4"
            };
            draw_svg_stroke_paths(ctx, s, p, 2, 1.85);
            break;
        }
        case 32: { // ChevronRight (@untitledui/icons@0.0.23)
            static const char *const p[] = { "m9 18 6-6-6-6" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 41: { // Calendar (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M21 10H3m13-8v4M8 2v4m-.2 16h8.4c1.68 0 2.52 0 3.162-.327a3 3 0 0 0 1.311-1.311C21 19.72 21 18.88 21 17.2V8.8c0-1.68 0-2.52-.327-3.162a3 3 0 0 0-1.311-1.311C18.72 4 17.88 4 16.2 4H7.8c-1.68 0-2.52 0-3.162.327a3 3 0 0 0-1.311 1.311C3 6.28 3 7.12 3 8.8v8.4c0 1.68 0 2.52.327 3.162a3 3 0 0 0 1.311 1.311C5.28 22 6.12 22 7.8 22Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 40: { // ChevronLeft (@untitledui/icons@0.0.23)
            static const char *const p[] = { "m15 18-6-6 6-6" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 33: { // Edit03 (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M12 20h9M3 20h1.675c.489 0 .733 0 .964-.055.204-.05.399-.13.578-.24.201-.123.374-.296.72-.642L19.5 6.5a2.121 2.121 0 0 0-3-3L3.937 16.063c-.346.346-.519.519-.642.72a2 2 0 0 0-.24.578c-.055.23-.055.475-.055.965V20Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.8);
            break;
        }
        case 34: { // Lightbulb02 (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M10 17.659V20a2 2 0 1 0 4 0v-2.341M12 2v1m-9 9H2m3.5-6.5-.6-.6m13.6.6.6-.6M22 12h-1m-3 0a6 6 0 1 1-12 0 6 6 0 0 1 12 0Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.8);
            break;
        }
        case 35: { // AlertCircle (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M12 8v4m0 4h.01M22 12c0 5.523-4.477 10-10 10S2 17.523 2 12 6.477 2 12 2s10 4.477 10 10Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.8);
            break;
        }
        case 36: { // Microphone (Zeron geometry: 7x12.5 capsule, open cradle arc, stem + foot)
            static const char *const p[] = {
                "M8.5 5.75a3.5 3.5 0 0 1 7 0v5.5a3.5 3.5 0 0 1-7 0Z",
                "M5 11a7 7 0 0 0 14 0M12 18v3.75M9 21.75h6"
            };
            draw_svg_stroke_paths(ctx, s, p, 2, 1.8);
            break;
        }
        case 37: { // VolumeMax (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M16 7.5a5 5 0 0 1 0 9m3-11.5a9 9 0 0 1 0 14M11 5 6 9H3a1 1 0 0 0-1 1v4a1 1 0 0 0 1 1h3l5 4V5Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.8);
            break;
        }
        // Sidebar triage (sidebar_g.odin): Lucide clock / alarm-clock / alarm-clock-off / undo-2.
        case 60: { // Clock
            static const char *const p[] = { "M12 6v6l4 2", "M22 12c0 5.523-4.477 10-10 10S2 17.523 2 12 6.477 2 12 2s10 4.477 10 10Z" };
            draw_svg_stroke_paths(ctx, s, p, 2, 2.0);
            break;
        }
        case 61: { // AlarmClock
            static const char *const p[] = {
                "M20 13a8 8 0 1 1-16 0 8 8 0 0 1 16 0Z", "M12 9v4l2 2", "M5 3 2 6", "m22 6-3-3", "M6.38 18.7 4 21", "M17.64 18.67 20 21"
            };
            draw_svg_stroke_paths(ctx, s, p, 6, 2.0);
            break;
        }
        case 62: { // AlarmClockOff
            static const char *const p[] = {
                "M6.87 6.87a8 8 0 1 0 11.26 11.26", "M19.9 14.25a8 8 0 0 0-9.15-9.15", "m22 6-3-3", "M6.26 18.67 4 21", "m2 2 20 20", "M4 4 2 6"
            };
            draw_svg_stroke_paths(ctx, s, p, 6, 2.0);
            break;
        }
        case 63: { // Undo2
            static const char *const p[] = { "M9 14 4 9l5-5", "M4 9h10.5a5.5 5.5 0 0 1 5.5 5.5 5.5 5.5 0 0 1-5.5 5.5H11" };
            draw_svg_stroke_paths(ctx, s, p, 2, 2.0);
            break;
        }
        case 64: { // FilterLines (@untitledui/icons@0.0.23): sidebar project scope button
            static const char *const p[] = { "M6 12h12M3 6h18M9 18h6" };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.8);
            break;
        }
        case 70: { // TextQuote (lucide geometry): reply / quote into composer
            static const char *const p[] = { "M17 6H3M21 12H8M21 18H8M3 12v6" };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.9);
            break;
        }
        // Terminal program glyphs (lucide geometry): terminal_names.odin
        case 80: { // Server: ssh / mosh
            static const char *const p[] = {
                "M4 2h16a2 2 0 0 1 2 2v4a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2Z",
                "M4 14h16a2 2 0 0 1 2 2v4a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2v-4a2 2 0 0 1 2-2Z",
                "M6 6h.01M6 18h.01"
            };
            draw_svg_stroke_paths(ctx, s, p, 3, 1.9);
            break;
        }
        case 81: { // Hexagon: node / npm / pnpm / bun
            static const char *const p[] = {
                "M21 16V8a2 2 0 0 0-1-1.73l-7-4a2 2 0 0 0-2 0l-7 4A2 2 0 0 0 3 8v8a2 2 0 0 0 1 1.73l7 4a2 2 0 0 0 2 0l7-4A2 2 0 0 0 21 16Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.9);
            break;
        }
        case 82: { // Code: python / REPLs / databases
            static const char *const p[] = { "m16 18 6-6-6-6", "m8 6-6 6 6 6" };
            draw_svg_stroke_paths(ctx, s, p, 2, 1.9);
            break;
        }
        case 83: { // Package: build tools / containers
            static const char *const p[] = {
                "M11 21.73a2 2 0 0 0 2 0l7-4A2 2 0 0 0 21 16V8a2 2 0 0 0-1-1.73l-7-4a2 2 0 0 0-2 0l-7 4A2 2 0 0 0 3 8v8a2 2 0 0 0 1 1.73Z",
                "M12 22V12",
                "m3.3 7 7.7 4.73a2 2 0 0 0 2 0L20.7 7",
                "m7.5 4.27 9 5.15"
            };
            draw_svg_stroke_paths(ctx, s, p, 4, 1.9);
            break;
        }
        case 84: { // Activity: htop / btop / top
            static const char *const p[] = { "M22 12h-4l-3 9L9 3l-3 9H2" };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.9);
            break;
        }
        case 85: { // BookOpen: less / man
            static const char *const p[] = {
                "M12 7v14",
                "M3 18a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1h5a4 4 0 0 1 4 4 4 4 0 0 1 4-4h5a1 1 0 0 1 1 1v13a1 1 0 0 1-1 1h-6a3 3 0 0 0-3 3 3 3 0 0 0-3-3Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 2, 1.9);
            break;
        }
        case 86: { // Laptop (lucide geometry): "This Mac" in the machine chip / filter
            static const char *const p[] = {
                "M20 16V7a2 2 0 0 0-2-2H6a2 2 0 0 0-2 2v9m16 0H4m16 0 1.28 2.55a1 1 0 0 1-.9 1.45H3.62a1 1 0 0 1-.9-1.45L4 16"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 2.0);
            break;
        }
        case 87: { // MousePointer2 (lucide geometry)
            static const char *const p[] = {
                "M4.037 4.688a.495.495 0 0 1 .651-.651l16 6.5a.5.5 0 0 1-.063.947l-6.124 1.58a2 2 0 0 0-1.438 1.435l-1.579 6.126a.5.5 0 0 1-.947.063Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 2.0);
            break;
        }
        case 38: { // ArrowDown (@untitledui/icons@0.0.23)
            static const char *const p[] = { "M12 5v14m0 0 7-7m-7 7-7-7" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        default: { // 39: BarChart01 (@untitledui/icons@0.0.23)
            static const char *const p[] = { "M18 20V10m-6 10V4M6 20v-6" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
    }
}

static void draw_cg_agent_logo(CGContextRef ctx, int32_t logo_id, CGFloat s) {
    // Exact official brand SVG path data (LobeHub / Simple Icons / pi.dev / opencode.ai)
    switch (logo_id) {
        case 0: {
            // Claude — official Anthropic / LobeHub SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M4.709 15.955l4.72-2.647.08-.23-.08-.128H9.2l-.79-.048-2.698-.073-2.339-.097-2.266-.122-.571-.121L0 11.784l.055-.352.48-.321.686.06 1.52.103 2.278.158 1.652.097 2.449.255h.389l.055-.157-.134-.098-.103-.097-2.358-1.596-2.552-1.688-1.336-.972-.724-.491-.364-.462-.158-1.008.656-.722.881.06.225.061.893.686 1.908 1.476 2.491 1.833.365.304.145-.103.019-.073-.164-.274-1.355-2.446-1.446-2.49-.644-1.032-.17-.619a2.97 2.97 0 01-.104-.729L6.283.134 6.696 0l.996.134.42.364.62 1.414 1.002 2.229 1.555 3.03.456.898.243.832.091.255h.158V9.01l.128-1.706.237-2.095.23-2.695.08-.76.376-.91.747-.492.584.28.48.685-.067.444-.286 1.851-.559 2.903-.364 1.942h.212l.243-.242.985-1.306 1.652-2.064.73-.82.85-.904.547-.431h1.033l.76 1.129-.34 1.166-1.064 1.347-.881 1.142-1.264 1.7-.79 1.36.073.11.188-.02 2.856-.606 1.543-.28 1.841-.315.833.388.091.395-.328.807-1.969.486-2.309.462-3.439.813-.042.03.049.061 1.549.146.662.036h1.622l3.02.225.79.522.474.638-.079.485-1.215.62-1.64-.389-3.829-.91-1.312-.329h-.182v.11l1.093 1.068 2.006 1.81 2.509 2.33.127.578-.322.455-.34-.049-2.205-1.657-.851-.747-1.926-1.62h-.128v.17l.444.649 2.345 3.521.122 1.08-.17.353-.608.213-.668-.122-1.374-1.925-1.415-2.167-1.143-1.943-.14.08-.674 7.254-.316.37-.729.28-.607-.461-.322-.747.322-1.476.389-1.924.315-1.53.286-1.9.17-.632-.012-.042-.14.018-1.434 1.967-2.18 2.945-1.726 1.845-.414.164-.717-.37.067-.662.401-.589 2.388-3.036 1.44-1.882.93-1.086-.006-.158h-.055L4.132 18.56l-1.13.146-.487-.456.061-.746.231-.243 1.908-1.312-.006.006z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, true);
            break;
        }
        case 1: {
            // OpenAI / Codex — official LobeHub / Simple Icons SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M9.205 8.658v-2.26c0-.19.072-.333.238-.428l4.543-2.616c.619-.357 1.356-.523 2.117-.523 2.854 0 4.662 2.212 4.662 4.566 0 .167 0 .357-.024.547l-4.71-2.759a.797.797 0 00-.856 0l-5.97 3.473zm10.609 8.8V12.06c0-.333-.143-.57-.429-.737l-5.97-3.473 1.95-1.118a.433.433 0 01.476 0l4.543 2.617c1.309.76 2.189 2.378 2.189 3.948 0 1.808-1.07 3.473-2.76 4.163zM7.802 12.703l-1.95-1.142c-.167-.095-.239-.238-.239-.428V5.899c0-2.545 1.95-4.472 4.591-4.472 1 0 1.927.333 2.712.928L8.23 5.067c-.285.166-.428.404-.428.737v6.898zM12 15.128l-2.795-1.57v-3.33L12 8.658l2.795 1.57v3.33L12 15.128zm1.796 7.23c-1 0-1.927-.332-2.712-.927l4.686-2.712c.285-.166.428-.404.428-.737v-6.898l1.974 1.142c.167.095.238.238.238.428v5.233c0 2.545-1.974 4.472-4.614 4.472zm-5.637-5.303l-4.544-2.617c-1.308-.761-2.188-2.378-2.188-3.948A4.482 4.482 0 014.21 6.327v5.423c0 .333.143.571.428.738l5.947 3.449-1.95 1.118a.432.432 0 01-.476 0zm-.262 3.9c-2.688 0-4.662-2.021-4.662-4.519 0-.19.024-.38.047-.57l4.686 2.71c.286.167.571.167.856 0l5.97-3.448v2.26c0 .19-.07.333-.237.428l-4.543 2.616c-.619.357-1.356.523-2.117.523zm5.899 2.83a5.947 5.947 0 005.827-4.756C22.287 18.339 24 15.84 24 13.296c0-1.665-.713-3.282-1.998-4.448.119-.5.19-.999.19-1.498 0-3.401-2.759-5.947-5.946-5.947-.642 0-1.26.095-1.88.31A5.962 5.962 0 0010.205 0a5.947 5.947 0 00-5.827 4.757C1.713 5.447 0 7.945 0 10.49c0 1.666.713 3.283 1.998 4.448-.119.5-.19 1-.19 1.499 0 3.401 2.759 5.946 5.946 5.946.642 0 1.26-.095 1.88-.309a5.96 5.96 0 004.162 1.713z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, true);
            break;
        }
        case 2: {
            // Pi — official pi.dev favicon SVG (viewBox 0 0 560 560)
            static const char *const p[] = {
                "M420 280H280V140H0V0H420V280Z",
                "M560 560H420V280H560V560Z",
                "M140 560H0V140H140V280H280V420H140V560Z"
            };
            draw_svg_paths(ctx, s, 560.0, 560.0, p, 3, false);
            break;
        }
        case 3: {
            // Google Gemini — official LobeHub SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M20.616 10.835a14.147 14.147 0 01-4.45-3.001 14.111 14.111 0 01-3.678-6.452.503.503 0 00-.975 0 14.134 14.134 0 01-3.679 6.452 14.155 14.155 0 01-4.45 3.001c-.65.28-1.318.505-2.002.678a.502.502 0 000 .975c.684.172 1.35.397 2.002.677a14.147 14.147 0 014.45 3.001 14.112 14.112 0 013.679 6.453.502.502 0 00.975 0c.172-.685.397-1.351.677-2.003a14.145 14.145 0 013.001-4.45 14.113 14.113 0 016.453-3.678.503.503 0 000-.975 13.245 13.245 0 01-2.003-.678z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, true);
            break;
        }
        case 4: {
            // OpenCode — official opencode.ai / LobeHub SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M16 6H8v12h8V6zm4 16H4V2h16v20z",
                "M15 11H9v7h6v-7z"
            };
            // Render outer frame solid + inner core at 50% opacity (matching opencode-logo-dark.svg!)
            draw_svg_paths(ctx, s, 24.0, 24.0, &p[0], 1, true);
            CGContextSaveGState(ctx);
            CGContextSetAlpha(ctx, 0.45);
            draw_svg_paths(ctx, s, 24.0, 24.0, &p[1], 1, false);
            CGContextRestoreGState(ctx);
            break;
        }
        case 5: {
            // Cursor / Aider — official Cursor LobeHub SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M22.106 5.68L12.5.135a.998.998 0 00-.998 0L1.893 5.68a.84.84 0 00-.419.726v11.186c0 .3.16.577.42.727l9.607 5.547a.999.999 0 00.998 0l9.608-5.547a.84.84 0 00.42-.727V6.407a.84.84 0 00-.42-.726zm-.603 1.176L12.228 22.92c-.063.108-.228.064-.228-.061V12.34a.59.59 0 00-.295-.51l-9.11-5.26c-.107-.062-.063-.228.062-.228h18.55c.264 0 .428.286.296.514z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, true);
            break;
        }
        case 6: {
            // Amp — official Sourcegraph Amp / LobeHub SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M15.087 23.18L12.03 24l-2.097-7.823-5.738 5.738-2.251-2.251 5.718-5.719-7.769-2.082.82-3.057 11.294 3.08 3.08 11.295z",
                "M19.505 18.762l-3.057.82-2.564-9.573-9.572-2.564.819-3.057 11.295 3.079 3.08 11.295z",
                "M23.893 14.374l-3.057.82-2.565-9.572L8.7 3.057 9.52 0l11.295 3.08 3.079 11.294z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 3, true);
            break;
        }
        case 7: {
            // GitHub — official Simple Icons SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M12 .297c-6.63 0-12 5.373-12 12 0 5.303 3.438 9.8 8.205 11.385.6.113.82-.258.82-.577 0-.285-.01-1.04-.015-2.04-3.338.724-4.042-1.61-4.042-1.61C4.422 18.07 3.633 17.7 3.633 17.7c-1.087-.744.084-.729.084-.729 1.205.084 1.838 1.236 1.838 1.236 1.07 1.835 2.809 1.305 3.495.998.108-.776.417-1.305.76-1.605-2.665-.3-5.466-1.332-5.466-5.93 0-1.31.465-2.38 1.235-3.22-.135-.303-.54-1.523.105-3.176 0 0 1.005-.322 3.3 1.23.96-.267 1.98-.399 3-.405 1.02.006 2.04.138 3 .405 2.28-1.552 3.285-1.23 3.285-1.23.645 1.653.24 2.873.12 3.176.765.84 1.23 1.91 1.23 3.22 0 4.61-2.805 5.625-5.475 5.92.42.36.81 1.096.81 2.22 0 1.606-.015 2.896-.015 3.286 0 .315.21.69.825.57C20.565 22.092 24 17.592 24 12.297c0-6.627-5.373-12-12-12"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, true);
            break;
        }
        case 8: {
            // Slack — official MDI/Brand SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M6 15a2 2 0 0 1-2 2a2 2 0 0 1-2-2a2 2 0 0 1 2-2h2zm1 0a2 2 0 0 1 2-2a2 2 0 0 1 2 2v5a2 2 0 0 1-2 2a2 2 0 0 1-2-2zm2-8a2 2 0 0 1-2-2a2 2 0 0 1 2-2a2 2 0 0 1 2 2v2zm0 1a2 2 0 0 1 2 2a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2a2 2 0 0 1 2-2zm8 2a2 2 0 0 1 2-2a2 2 0 0 1 2 2a2 2 0 0 1-2 2h-2zm-1 0a2 2 0 0 1-2 2a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2a2 2 0 0 1 2 2zm-2 8a2 2 0 0 1 2 2a2 2 0 0 1-2 2a2 2 0 0 1-2-2v-2zm0-1a2 2 0 0 1-2-2a2 2 0 0 1 2-2h5a2 2 0 0 1 2 2a2 2 0 0 1-2 2z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, false);
            break;
        }
        case 9: {
            // Linear — official Simple Icons SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M2.886 4.18A11.982 11.982 0 0 1 11.99 0C18.624 0 24 5.376 24 12.009c0 3.64-1.62 6.903-4.18 9.105L2.887 4.18ZM1.817 5.626l16.556 16.556c-.524.33-1.075.62-1.65.866L.951 7.277c.247-.575.537-1.126.866-1.65ZM.322 9.163l14.515 14.515c-.71.172-1.443.282-2.195.322L0 11.358a12 12 0 0 1 .322-2.195Zm-.17 4.862 9.823 9.824a12.02 12.02 0 0 1-9.824-9.824Z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, true);
            break;
        }
        case 10: {
            // Notion — official Simple Icons SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M4.459 4.208c.746.606 1.026.56 2.428.466l13.215-.793c.28 0 .047-.28-.046-.326L17.86 1.968c-.42-.326-.981-.7-2.055-.607L3.01 2.295c-.466.046-.56.28-.374.466zm.793 3.08v13.904c0 .747.373 1.027 1.214.98l14.523-.84c.841-.046.935-.56.935-1.167V6.354c0-.606-.233-.933-.748-.887l-15.177.887c-.56.047-.747.327-.747.933zm14.337.745c.093.42 0 .84-.42.888l-.7.14v10.264c-.608.327-1.168.514-1.635.514-.748 0-.935-.234-1.495-.933l-4.577-7.186v6.952L12.21 19s0 .84-1.168.84l-3.222.186c-.093-.186 0-.653.327-.746l.84-.233V9.854L7.822 9.76c-.094-.42.14-1.026.793-1.073l3.456-.233 4.764 7.279v-6.44l-1.215-.139c-.093-.514.28-.887.747-.933zM1.936 1.035l13.31-.98c1.634-.14 2.055-.047 3.082.7l4.249 2.986c.7.513.934.653.934 1.213v16.378c0 1.026-.373 1.634-1.68 1.726l-15.458.934c-.98.047-1.448-.093-1.962-.747l-3.129-4.06c-.56-.747-.793-1.306-.793-1.96V2.667c0-.839.374-1.54 1.447-1.632z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, true);
            break;
        }
        case 11: {
            // Figma — official Simple Icons SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M15.852 8.981h-4.588V0h4.588c2.476 0 4.49 2.014 4.49 4.49s-2.014 4.491-4.49 4.491zM12.735 7.51h3.117c1.665 0 3.019-1.355 3.019-3.019s-1.355-3.019-3.019-3.019h-3.117V7.51zm0 1.471H8.148c-2.476 0-4.49-2.014-4.49-4.49S5.672 0 8.148 0h4.588v8.981zm-4.587-7.51c-1.665 0-3.019 1.355-3.019 3.019s1.354 3.02 3.019 3.02h3.117V1.471H8.148zm4.587 15.019H8.148c-2.476 0-4.49-2.014-4.49-4.49s2.014-4.49 4.49-4.49h4.588v8.98zM8.148 8.981c-1.665 0-3.019 1.355-3.019 3.019s1.355 3.019 3.019 3.019h3.117V8.981H8.148zM8.172 24c-2.489 0-4.515-2.014-4.515-4.49s2.014-4.49 4.49-4.49h4.588v4.441c0 2.503-2.047 4.539-4.563 4.539zm-.024-7.51a3.023 3.023 0 0 0-3.019 3.019c0 1.665 1.365 3.019 3.044 3.019 1.705 0 3.093-1.376 3.093-3.068v-2.97H8.148zm7.704 0h-.098c-2.476 0-4.49-2.014-4.49-4.49s2.014-4.49 4.49-4.49h.098c2.476 0 4.49 2.014 4.49 4.49s-2.014 4.49-4.49 4.49zm-.097-7.509c-1.665 0-3.019 1.355-3.019 3.019s1.355 3.019 3.019 3.019h.098c1.665 0 3.019-1.355 3.019-3.019s-1.355-3.019-3.019-3.019h-.098z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, true);
            break;
        }
        case 13: {
            // Sentry — official Simple Icons SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M13.91 2.505c-.873-1.448-2.972-1.448-3.844 0L6.904 7.92a15.478 15.478 0 0 1 8.53 12.811h-2.221A13.301 13.301 0 0 0 5.784 9.814l-2.926 5.06a7.65 7.65 0 0 1 4.435 5.848H2.194a.365.365 0 0 1-.298-.534l1.413-2.402a5.16 5.16 0 0 0-1.614-.913L.296 19.275a2.182 2.182 0 0 0 .812 2.999 2.24 2.24 0 0 0 1.086.288h6.983a9.322 9.322 0 0 0-3.845-8.318l1.11-1.922a11.47 11.47 0 0 1 4.95 10.24h5.915a17.242 17.242 0 0 0-7.885-15.28l2.244-3.845a.37.37 0 0 1 .504-.13c.255.14 9.75 16.708 9.928 16.9a.365.365 0 0 1-.327.543h-2.287c.029.612.029 1.223 0 1.831h2.297a2.206 2.206 0 0 0 1.922-3.31z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, false);
            break;
        }
        case 14: {
            // Git — official Simple Icons SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M23.546 10.93L13.067.452c-.604-.603-1.582-.603-2.188 0L8.708 2.627l2.76 2.76c.645-.215 1.379-.07 1.889.441.516.515.658 1.258.438 1.9l2.658 2.66c.645-.223 1.387-.078 1.9.435.721.72.721 1.884 0 2.604-.719.719-1.881.719-2.6 0-.539-.541-.674-1.337-.404-1.996L12.86 8.955v6.525c.176.086.342.203.488.348.713.721.713 1.883 0 2.6-.719.721-1.889.721-2.609 0-.719-.719-.719-1.879 0-2.598.182-.18.387-.316.605-.406V8.835c-.217-.091-.424-.222-.6-.401-.545-.545-.676-1.342-.396-2.009L7.636 3.7.45 10.881c-.6.605-.6 1.584 0 2.189l10.48 10.477c.604.604 1.582.604 2.186 0l10.43-10.43c.605-.603.605-1.582 0-2.187"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, false);
            break;
        }
        default: {
            // 12: Vercel — official Simple Icons SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "m12 1.608 12 20.784H0Z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, false);
            break;
        }
    }
}

bool diri_os_agent_logo(int32_t logo_id, float size_pt, DiriGlyph *out_glyph) {
    if (!out_glyph || !g_atlas_tex || size_pt < 4.0f) return false;
    uint32_t sz_q = (uint32_t)(size_pt * 4.0f + 0.5f) & 0x3FFF;
    // Special reserved high-bit namespace so logo keys never collide with font glyphs
    uint64_t key = (0x7FFFFFFFULL << 34) | ((uint64_t)(logo_id & 0xFF) << 18) | ((uint64_t)sz_q << 4) | 3ULL;
    uint32_t slot = (uint32_t)((key * 11400714819323198485ULL) >> (64 - GLYPH_TABLE_BITS)) & (GLYPH_TABLE_CAP - 1);

    for (int i = 0; i < 64; i++) {
        uint32_t idx = (slot + i) & (GLYPH_TABLE_CAP - 1);
        if (!g_glyphs[idx].occupied) {
            slot = idx;
            break;
        }
        if (g_glyphs[idx].key == key) {
            g_glyphs[idx].last_used = g_frame_serial;
            *out_glyph = g_glyphs[idx].glyph;
            return true;
        }
    }

    if (g_atlas_count > GLYPH_TABLE_CAP * 3 / 4) atlas_reset();
    float sc = g_backing_scale;
    int32_t px = (int32_t)ceilf(size_pt * sc);
    if (px < 8) px = 8;
    if (px > 128) px = 128;

    if (g_atlas_x + px + 1 >= ATLAS_SIZE) {
        g_atlas_x = 1;
        g_atlas_y += g_atlas_row_h + 1;
        g_atlas_row_h = 0;
    }
    if (g_atlas_y + px + 1 >= ATLAS_SIZE) atlas_reset();

    if (!g_rgb_cs) g_rgb_cs = CGColorSpaceCreateDeviceRGB();
    size_t npix = (size_t)(px * px);
    uint32_t *rgba = malloc(npix * sizeof(uint32_t));
    uint8_t *r8 = malloc(npix);
    if (rgba && r8) {
        memset(rgba, 0xFF, npix * sizeof(uint32_t));
        CGContextRef ctx = CGBitmapContextCreate(
            rgba, (size_t)px, (size_t)px, 8, (size_t)px * 4,
            g_rgb_cs, (CGBitmapInfo)(kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host)
        );
        if (ctx) {
            CGContextSetAllowsAntialiasing(ctx, true);
            CGContextSetShouldAntialias(ctx, true);
            draw_cg_agent_logo(ctx, logo_id, (CGFloat)px);
            CGContextRelease(ctx);
        }
        for (size_t p = 0; p < npix; p++) {
            uint32_t v = rgba[p];
            uint32_t r = (v >> 16) & 0xFF;
            uint32_t g = (v >> 8) & 0xFF;
            uint32_t b = v & 0xFF;
            r8[p] = (uint8_t)(255 - ((77 * r + 150 * g + 29 * b) >> 8));
        }
        [g_atlas_tex replaceRegion:MTLRegionMake2D((NSUInteger)g_atlas_x, (NSUInteger)g_atlas_y, (NSUInteger)px, (NSUInteger)px)
                       mipmapLevel:0
                         withBytes:r8
                       bytesPerRow:(NSUInteger)px];
    }
    free(rgba);
    free(r8);

    DiriGlyph out = {
        .u0 = (float)g_atlas_x / (float)ATLAS_SIZE,
        .v0 = (float)g_atlas_y / (float)ATLAS_SIZE,
        .u1 = (float)(g_atlas_x + px) / (float)ATLAS_SIZE,
        .v1 = (float)(g_atlas_y + px) / (float)ATLAS_SIZE,
        .w = (float)px / sc,
        .h = (float)px / sc,
    };
    g_atlas_x += px + 1;
    if (px > g_atlas_row_h) g_atlas_row_h = px;

    g_glyphs[slot].key = key;
    g_glyphs[slot].glyph = out;
    g_glyphs[slot].last_used = g_frame_serial;
    g_glyphs[slot].occupied = true;
    g_atlas_count++;
    *out_glyph = out;
    return true;
}

bool diri_os_ui_icon(int32_t icon_id, float size_pt, DiriGlyph *out_glyph) {
    if (!out_glyph || !g_atlas_tex || size_pt < 4.0f) return false;
    uint32_t sz_q = (uint32_t)(size_pt * 4.0f + 0.5f) & 0x3FFF;
    // Distinct namespace (tag = 5) so Untitled UI icons never collide with fonts or brand logos
    uint64_t key = (0x7FFFFFFFULL << 34) | ((uint64_t)(icon_id & 0xFF) << 18) | ((uint64_t)sz_q << 4) | 5ULL;
    uint32_t slot = (uint32_t)((key * 11400714819323198485ULL) >> (64 - GLYPH_TABLE_BITS)) & (GLYPH_TABLE_CAP - 1);

    for (int i = 0; i < 64; i++) {
        uint32_t idx = (slot + i) & (GLYPH_TABLE_CAP - 1);
        if (!g_glyphs[idx].occupied) {
            slot = idx;
            break;
        }
        if (g_glyphs[idx].key == key) {
            g_glyphs[idx].last_used = g_frame_serial;
            *out_glyph = g_glyphs[idx].glyph;
            return true;
        }
    }

    if (g_atlas_count > GLYPH_TABLE_CAP * 3 / 4) atlas_reset();
    float sc = g_backing_scale;
    int32_t px = (int32_t)ceilf(size_pt * sc);
    if (px < 8) px = 8;
    if (px > 128) px = 128;

    if (g_atlas_x + px + 1 >= ATLAS_SIZE) {
        g_atlas_x = 1;
        g_atlas_y += g_atlas_row_h + 1;
        g_atlas_row_h = 0;
    }
    if (g_atlas_y + px + 1 >= ATLAS_SIZE) atlas_reset();

    if (!g_rgb_cs) g_rgb_cs = CGColorSpaceCreateDeviceRGB();
    size_t npix = (size_t)(px * px);
    uint32_t *rgba = malloc(npix * sizeof(uint32_t));
    uint8_t *r8 = malloc(npix);
    if (rgba && r8) {
        memset(rgba, 0xFF, npix * sizeof(uint32_t));
        CGContextRef ctx = CGBitmapContextCreate(
            rgba, (size_t)px, (size_t)px, 8, (size_t)px * 4,
            g_rgb_cs, (CGBitmapInfo)(kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host)
        );
        if (ctx) {
            CGContextSetAllowsAntialiasing(ctx, true);
            CGContextSetShouldAntialias(ctx, true);
            draw_cg_ui_icon(ctx, icon_id, (CGFloat)px);
            CGContextRelease(ctx);
        }
        for (size_t p = 0; p < npix; p++) {
            uint32_t v = rgba[p];
            uint32_t r = (v >> 16) & 0xFF;
            uint32_t g = (v >> 8) & 0xFF;
            uint32_t b = v & 0xFF;
            r8[p] = (uint8_t)(255 - ((77 * r + 150 * g + 29 * b) >> 8));
        }
        [g_atlas_tex replaceRegion:MTLRegionMake2D((NSUInteger)g_atlas_x, (NSUInteger)g_atlas_y, (NSUInteger)px, (NSUInteger)px)
                       mipmapLevel:0
                         withBytes:r8
                       bytesPerRow:(NSUInteger)px];
    }
    free(rgba);
    free(r8);

    DiriGlyph out = {
        .u0 = (float)g_atlas_x / (float)ATLAS_SIZE,
        .v0 = (float)g_atlas_y / (float)ATLAS_SIZE,
        .u1 = (float)(g_atlas_x + px) / (float)ATLAS_SIZE,
        .v1 = (float)(g_atlas_y + px) / (float)ATLAS_SIZE,
        .w = (float)px / sc,
        .h = (float)px / sc,
    };
    g_atlas_x += px + 1;
    if (px > g_atlas_row_h) g_atlas_row_h = px;

    g_glyphs[slot].key = key;
    g_glyphs[slot].glyph = out;
    g_glyphs[slot].last_used = g_frame_serial;
    g_glyphs[slot].occupied = true;
    g_atlas_count++;
    *out_glyph = out;
    return true;
}

static uint32_t translate_mods(NSEventModifierFlags f) {
    uint32_t m = 0;
    if (f & NSEventModifierFlagShift) m |= 1;
    if (f & NSEventModifierFlagControl) m |= 2;
    if (f & NSEventModifierFlagOption) m |= 4;
    if (f & NSEventModifierFlagCommand) m |= 8;
    return m;
}

static int32_t translate_key(unsigned short kc) {
    switch (kc) {
        case 53: return DIRI_KEY_ESCAPE;
        case 36: case 76: return DIRI_KEY_ENTER;
        case 48: return DIRI_KEY_TAB;
        case 51: return DIRI_KEY_BACKSPACE;
        case 117: return DIRI_KEY_DELETE;
        case 123: return DIRI_KEY_LEFT;
        case 124: return DIRI_KEY_RIGHT;
        case 126: return DIRI_KEY_UP;
        case 125: return DIRI_KEY_DOWN;
        case 115: return DIRI_KEY_HOME;
        case 119: return DIRI_KEY_END;
        case 116: return DIRI_KEY_PAGE_UP;
        case 121: return DIRI_KEY_PAGE_DOWN;
        case 49: return DIRI_KEY_SPACE;
        case 0: return DIRI_KEY_A;
        case 40: return DIRI_KEY_K;
        case 37: return DIRI_KEY_L;
        case 45: return DIRI_KEY_N;
        case 43: return DIRI_KEY_COMMA;
        case 11: return DIRI_KEY_B;
        case 44: return DIRI_KEY_SLASH;
        case 42: return DIRI_KEY_BACKSLASH;
        case 8: return DIRI_KEY_C;
        case 17: return DIRI_KEY_T;
        case 13: return DIRI_KEY_W;
        case 6: return DIRI_KEY_Z;
        case 18: return DIRI_KEY_1;
        case 19: return DIRI_KEY_2;
        case 20: return DIRI_KEY_3;
        case 21: return DIRI_KEY_4;
        case 23: return DIRI_KEY_5;
        case 22: return DIRI_KEY_6;
        case 26: return DIRI_KEY_7;
        case 28: return DIRI_KEY_8;
        case 25: return DIRI_KEY_9;
        case 33: return DIRI_KEY_LBRACKET;
        case 30: return DIRI_KEY_RBRACKET;
        case 9: return DIRI_KEY_V;
        case 38: return DIRI_KEY_J;
        case 7: return DIRI_KEY_X;
        case 24: case 69: return DIRI_KEY_EQUAL;
        case 27: case 78: return DIRI_KEY_MINUS;
        case 29: case 82: return DIRI_KEY_0;
        case 35: return DIRI_KEY_P;
        case 2: return DIRI_KEY_D;
        case 15: return DIRI_KEY_R;
        default: return DIRI_KEY_UNKNOWN;
    }
}

static NSMutableArray<NSString *> *g_dropped_paths = nil;
static uint32_t g_clip_img_seq = 0;

static NSString *default_attachments_dir(void) {
    const char *home = getenv("HOME");
    if (!home || !home[0]) return @"/tmp/diri-odin-attachments";
    return [NSString stringWithFormat:@"%s/.diri-odin/attachments", home];
}

static NSArray<NSString *> *extract_pasteboard_paths(NSPasteboard *pb, NSString *save_dir, const char *prefix) {
    if (!pb) return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];

    // 1. Finder file URLs FIRST (prevents pasting Finder icon TIFF or bare filename string!)
    NSArray<NSURL *> *urls = [pb readObjectsForClasses:@[[NSURL class]]
                                               options:@{ NSPasteboardURLReadingFileURLsOnlyKey: @YES }];
    if (urls && urls.count > 0) {
        for (NSURL *u in urls) {
            if (u.isFileURL && u.path.length > 0) {
                [out addObject:u.path];
            }
        }
        if (out.count > 0) return out;
    }

    // 2. Raw clipboard/dragged image (PNG preferred, else TIFF -> PNG)
    NSData *png_data = [pb dataForType:NSPasteboardTypePNG];
    if (!png_data || png_data.length == 0) {
        NSData *tiff_data = [pb dataForType:NSPasteboardTypeTIFF];
        if (tiff_data && tiff_data.length > 0) {
            NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:tiff_data];
            if (rep) {
                png_data = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            }
        }
    }
    if (png_data && png_data.length > 0) {
        NSString *dir = (save_dir && save_dir.length > 0) ? save_dir : default_attachments_dir();
        const char *cdir = [dir UTF8String];
        if (cdir) {
            // Ensure parent ~/.diri-odin and attachments subdir exist (0700)
            NSString *parent = [dir stringByDeletingLastPathComponent];
            if (parent.length > 0 && [parent UTF8String]) diri_posix_mkdir_0700([parent UTF8String]);
            diri_posix_mkdir_0700(cdir);
            g_clip_img_seq++;
            long long ms = (long long)([[NSDate date] timeIntervalSince1970] * 1000.0);
            NSString *fname = [NSString stringWithFormat:@"%s-%lld-%u.png", prefix ? prefix : "clip", ms, g_clip_img_seq];
            NSString *full = [dir stringByAppendingPathComponent:fname];
            const char *cfull = [full UTF8String];
            if (cfull && diri_atomic_write_file(cfull, (const uint8_t *)png_data.bytes, (int32_t)png_data.length) == 0) {
                [out addObject:full];
            }
        }
    }
    return out;
}

// ── File drag payload (drop_overlay.odin decides the surface, copy and whether it takes the drop) ─
static DiriDragPayload g_drag_payload;
static uint32_t g_drag_gen = 0;
static bool g_drop_accept = true;

uint32_t diri_os_drag_payload(DiriDragPayload *out) {
    if (out) *out = g_drag_payload;
    return g_drag_gen;
}

void diri_os_set_drop_accept(bool accept) { g_drop_accept = accept; }

// Same extensions as attachment_is_image (agent_runner.odin).
static bool drag_path_is_image(NSString *path) {
    NSString *ext = path.pathExtension.lowercaseString;
    return [@[@"png", @"jpg", @"jpeg", @"webp", @"gif", @"bmp", @"heic"] containsObject:ext];
}

static DiriDragPayload drag_payload_from_pasteboard(NSPasteboard *pb) {
    DiriDragPayload pl = {0};
    if (!pb) return pl;
    NSArray<NSURL *> *urls = [pb readObjectsForClasses:@[[NSURL class]]
                                               options:@{ NSPasteboardURLReadingFileURLsOnlyKey: @YES }];
    if (urls.count == 0) {
        if ([pb availableTypeFromArray:@[NSPasteboardTypePNG, NSPasteboardTypeTIFF]] != nil) {
            pl.items = 1;
            pl.images = 1;
            pl.raw_image = 1;
        }
        return pl;
    }
    pl.items = (int32_t)urls.count;
    int warmed = 0;
    NSUInteger n = 0;
    for (NSURL *u in urls) {
        if (++n > 64) break; // at most 32 paths are used; the rest only count
        const char *cp = u.isFileURL ? u.path.fileSystemRepresentation : NULL;
        int32_t probe = diri_os_probe_path(cp);
        if (probe < 0) { pl.unreadable++; continue; }
        if (probe == 2) { pl.folders++; continue; }
        if (drag_path_is_image(u.path)) {
            pl.images++;
            // Start decoding now so the composer thumbnail is ready the frame the drop lands.
            struct stat st;
            if (warmed < 8 && stat(cp, &st) == 0 && st.st_size <= 64LL * 1024 * 1024) {
                diri_os_image_slot(u.path.UTF8String, NULL, NULL, NULL, NULL, NULL, NULL);
                warmed++;
            }
        }
    }
    return pl;
}

// Where a ⌘ key equivalent goes before AppKit's menu pass. 1 = the app (keyDown on the Metal view),
// 0 = let AppKit continue: a focused web view gets its own editing keys, then the menu bar handles
// the standard shortcuts (Edit items target the first responder, so ⌘C/⌘V/⌘X/⌘A/⌘Z reach whichever
// surface has focus). Pure so it is unit-tested.
int32_t diri_key_equivalent_route(int32_t key, uint32_t mods, uint32_t ch, bool web_focused) {
    if (!(mods & 8)) return 0;
    bool app_global = (key >= DIRI_KEY_1 && key <= DIRI_KEY_9) ||
                      key == DIRI_KEY_LBRACKET || key == DIRI_KEY_RBRACKET ||
                      key == DIRI_KEY_EQUAL || key == DIRI_KEY_MINUS || key == DIRI_KEY_0 ||
                      ch == '+' || ch == '=' || ch == '-' || ch == '_' || ch == '0' ||
                      (mods == 8 && (key == DIRI_KEY_UP || key == DIRI_KEY_DOWN)); // previous / next session
    if (app_global) return 1;
    if (web_focused) return 0;
    bool text_nav = key == DIRI_KEY_ENTER || key == DIRI_KEY_BACKSPACE || key == DIRI_KEY_DELETE ||
                    key == DIRI_KEY_LEFT || key == DIRI_KEY_RIGHT || key == DIRI_KEY_UP || key == DIRI_KEY_DOWN ||
                    key == DIRI_KEY_HOME || key == DIRI_KEY_END;
    return text_nav ? 1 : 0;
}

// The app's quads into `target`, then whatever `over` adds in the same pass.
static void encode_quads(id<MTLCommandBuffer> cb, id<MTLTexture> target, MTLClearColor clear, int32_t quad_count, float logical_w, float logical_h, float sc, void (^over)(id<MTLRenderCommandEncoder>)) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = clear;
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    if (quad_count > 0) {
        float uniforms[4] = {logical_w, logical_h, sc, 0.0f};
        [enc setRenderPipelineState:g_pipeline];
        [enc setVertexBuffer:g_quad_buf offset:0 atIndex:0];
        [enc setVertexBytes:uniforms length:sizeof(uniforms) atIndex:1];
        [enc setFragmentTexture:g_atlas_tex atIndex:0];
        [enc setFragmentSamplerState:g_sampler atIndex:0];
        [enc setFragmentTexture:(g_img_tex ? g_img_tex : g_img_placeholder_tex) atIndex:1];
        [enc setFragmentTexture:(g_snap_tex ? g_snap_tex : g_img_placeholder_tex) atIndex:2];
        id<MTLTexture> vtex = diri_os_video_texture();
        [enc setFragmentTexture:(vtex ? vtex : g_img_placeholder_tex) atIndex:3];
        [enc setFragmentSamplerState:g_img_sampler atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:(NSUInteger)quad_count];
    }
    if (over) over(enc);
    [enc endEncoding];
}

// One frame of the window. Straight to `target`, unless the welcome's closing wave is out
// (wave_bridge.m): it keeps the welcome's last frame, then draws the app through a picture.
static void encode_frame(id<MTLCommandBuffer> cb, id<MTLTexture> target, MTLClearColor clear, int32_t quad_count, float logical_w, float logical_h, float sc) {
    if (diri_wave_mode() == DIRI_WAVE_OFF) {
        encode_quads(cb, target, clear, quad_count, logical_w, logical_h, sc, nil);
        return;
    }
    NSUInteger W = target.width, H = target.height;
    id<MTLTexture> picture = diri_wave_picture(g_device, W, H);
    if (picture) {
        encode_quads(cb, picture, clear, quad_count, logical_w, logical_h, sc, nil);
        diri_wave_picture_done(cb);
    }
    int mode = diri_wave_mode(); // taking the picture can end the wave
    if (mode == DIRI_WAVE_PICTURES) {
        encode_quads(cb, target, MTLClearColorMake(0, 0, 0, 0), 0, logical_w, logical_h, sc, ^(id<MTLRenderCommandEncoder> enc) { diri_wave_draw(g_device, enc, W, H); });
    } else if (mode == DIRI_WAVE_COLOUR) {
        encode_quads(cb, target, clear, quad_count, logical_w, logical_h, sc, ^(id<MTLRenderCommandEncoder> enc) { diri_wave_draw(g_device, enc, W, H); });
    } else {
        encode_quads(cb, target, clear, quad_count, logical_w, logical_h, sc, nil);
    }
    diri_wave_frame_done();
}

#define DIRI_MAX_SEAMS 16
static float g_seams[DIRI_MAX_SEAMS][5];
static int g_seam_count = 0;

void diri_os_wave_prepare(void) { diri_wave_prepare(g_device); }


@interface DiriMetalView : NSView <NSTextInputClient, NSDraggingDestination> {
    CAMetalLayer *_layer;
    DiriEvent _events[MAX_EVENTS];
    int32_t _ev_count;
    CADisplayLink *_link;      // vsync-aligned frames for animation, scroll and pointer streams
    int32_t _link_fps;
    BOOL _anim_on;             // last frame asked for more animation frames
    BOOL _needs_frame;         // input/data arrived; render on the next vsync
    int32_t _trigger;          // what drove the frame being rendered (DIRI_TRIGGER_*)
    BOOL _drain;               // sit out the next link tick: the drawable queue is full
    double _last_drain_ms;
    double _last_frame_ms;
    NSString *_marked_text;
    BOOL _handled_ime_text;
    BOOL _hidden_tick_pending; // window off screen: run app_frame without presenting
    double _last_input_ms;     // last scroll/pointer/drag event (holds the link at full rate)
    int32_t _display_fps;      // screen's maximum refresh rate (120 on ProMotion)
    BOOL _input_render_pending; // a direct input render is scheduled for the next vsync slot
    BOOL _data_frame;          // the pending frame is for streamed data or a timer, not for input
}
- (void)renderNow:(double)input_start_ms;
- (void)renderPendingInput;
- (void)dispatchSyntheticKey:(int32_t)key mods:(uint32_t)mods;
@end

@implementation DiriMetalView

+ (Class)layerClass { return [CAMetalLayer class]; }

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.wantsLayer = YES;
        _layer = [CAMetalLayer layer];
        _layer.device = g_device;
        _layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        _layer.opaque = NO; // Premultiplied transparency over macOS NSVisualEffectView glass!
        _layer.framebufferOnly = YES;
        _layer.maximumDrawableCount = 2; // Double-buffered: cuts 4K Retina IOSurface footprint ~35-45 MB!
#ifdef DIRI_WINDOW_BENCH
        if (getenv("WB_DRAWABLES")) _layer.maximumDrawableCount = (NSUInteger)atoi(getenv("WB_DRAWABLES"));
#endif
        _layer.displaySyncEnabled = YES;
        self.layer = _layer;
        _last_frame_ms = now_ms();
        _marked_text = @"";
        NSTrackingArea *ta = [[NSTrackingArea alloc]
            initWithRect:NSZeroRect
                 options:(NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect)
                   owner:self
                userInfo:nil];
        [self addTrackingArea:ta];
        [self registerForDraggedTypes:@[
            NSPasteboardTypeFileURL,
            NSPasteboardTypePNG,
            NSPasteboardTypeTIFF,
        ]];
    }
    return self;
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    if ([sender draggingSource] == self) return NSDragOperationNone; // never our own drags
    DiriDragPayload pl = drag_payload_from_pasteboard([sender draggingPasteboard]);
    if (pl.items <= 0) return NSDragOperationNone;
    g_drag_payload = pl;
    g_drag_gen++;
    NSPoint p = [self convertPoint:[sender draggingLocation] fromView:nil];
    DiriEvent ev = { .kind = DIRI_EV_DRAG_UPDATE, .x = (float)(p.x / g_ui_zoom), .y = (float)(p.y / g_ui_zoom), .key = (int32_t)pl.items };
    [self pushEvent:ev];
    [self renderNow:now_ms()]; // the frame resolves the surface under the pointer and sets g_drop_accept
    return g_drop_accept ? NSDragOperationCopy : NSDragOperationNone;
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender {
    NSPoint p = [self convertPoint:[sender draggingLocation] fromView:nil];
    float lx = (float)(p.x / g_ui_zoom);
    float ly = (float)(p.y / g_ui_zoom);
    if (_ev_count > 0 && _events[_ev_count - 1].kind == DIRI_EV_DRAG_UPDATE) {
        _events[_ev_count - 1].x = lx;
        _events[_ev_count - 1].y = ly;
    } else {
        DiriEvent ev = { .kind = DIRI_EV_DRAG_UPDATE, .x = lx, .y = ly, .key = 1 };
        [self pushEvent:ev];
    }
    [self requestInputFrame];
    return g_drop_accept ? NSDragOperationCopy : NSDragOperationNone;
}

- (void)draggingExited:(id<NSDraggingInfo>)sender {
    (void)sender;
    DiriEvent ev = { .kind = DIRI_EV_DRAG_LEAVE };
    [self pushEvent:ev];
    [self renderNow:now_ms()];
}

- (void)draggingEnded:(id<NSDraggingInfo>)sender {
    (void)sender;
    DiriEvent ev = { .kind = DIRI_EV_DRAG_LEAVE };
    [self pushEvent:ev];
    [self renderNow:now_ms()];
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    if (!g_drop_accept) {
        DiriEvent ev = { .kind = DIRI_EV_DRAG_LEAVE };
        [self pushEvent:ev];
        [self renderNow:now_ms()];
        return NO;
    }
    NSArray<NSString *> *paths = extract_pasteboard_paths([sender draggingPasteboard], default_attachments_dir(), "drop");
    if (paths.count == 0) {
        DiriEvent ev = { .kind = DIRI_EV_DRAG_LEAVE };
        [self pushEvent:ev];
        [self renderNow:now_ms()];
        return NO;
    }
    g_dropped_paths = [paths mutableCopy];
    NSPoint p = [self convertPoint:[sender draggingLocation] fromView:nil];
    DiriEvent ev = {
        .kind = DIRI_EV_DROP_FILES,
        .x = (float)(p.x / g_ui_zoom),
        .y = (float)(p.y / g_ui_zoom),
        .key = (int32_t)paths.count,
    };
    [self pushEvent:ev];
    if (self.window) {
        [self.window makeKeyAndOrderFront:nil];
        [self.window makeFirstResponder:self];
    }
    [self renderNow:now_ms()];
    return YES;
}

- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)isFlipped { return YES; }

- (void)pushEvent:(DiriEvent)ev {
    if (_ev_count < MAX_EVENTS) _events[_ev_count++] = ev;
}

- (void)ensureLink {
    if (_link) return;
    _link = [self displayLinkWithTarget:self selector:@selector(onLink:)];
    _link.paused = YES;
    [_link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    _link_fps = 0;
}

- (int32_t)displayFps {
    if (_display_fps <= 0) {
        NSInteger hz = self.window.screen.maximumFramesPerSecond;
        _display_fps = hz >= 60 ? (int32_t)hz : 60;
    }
    return _display_fps;
}

- (void)applyLinkRate:(int32_t)fps {
    if (fps < 8) fps = 8;
    if (_link_fps == fps) return;
    _link_fps = fps;
    float f = (float)fps;
    // Ask for the display's full rate for motion (ProMotion goes to 120 Hz); ambient spinners stay low.
    _link.preferredFrameRateRange = CAFrameRateRangeMake(fps >= 60 ? 60.0f : f * 0.5f, f, f);
}

// Scroll, pointer or drag event: like requestFrame, and hold the full display rate while the
// stream continues so a running ambient animation never paces it.
- (void)requestInputFrame {
    _last_input_ms = now_ms();
    [self requestFrame];
}

// Input or data arrived: render on the next vsync at the display's full rate.
- (void)requestFrame {
    // A minimized, hidden or fully covered window gets no vsync callbacks, but daemon/PTY updates
    // must still reach app_frame (agent alerts, dock badge). Tick it without presenting, <= 5 Hz.
    if ([self isOffScreen]) {
        if (_hidden_tick_pending) return;
        _hidden_tick_pending = YES;
        __weak DiriMetalView *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            DiriMetalView *s = weakSelf;
            if (!s) return;
            s->_hidden_tick_pending = NO;
            if ([s isOffScreen]) [s tickOffScreen];
            else [s requestFrame];
        });
        return;
    }
    [self ensureLink];
    _needs_frame = YES;
    _data_frame = NO;
    int32_t disp = [self displayFps];
    double delay = diri_pacing_input_delay_ms(_link_fps, !_link.paused, disp, now_ms() - _last_frame_ms);
    [self applyLinkRate:disp];
    _link.paused = NO;
    if (delay < 0.0 || _input_render_pending) return;
    if (delay == 0.0) {
        [self renderPendingInput];
        return;
    }
    _input_render_pending = YES;
    __weak DiriMetalView *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * 1000000.0)), dispatch_get_main_queue(), ^{
        DiriMetalView *s = weakSelf;
        if (!s) return;
        s->_input_render_pending = NO;
        [s renderPendingInput];
    });
}

- (void)renderPendingInput {
    if (!_needs_frame || g_frame_depth > 0) return; // the link already took it, or re-entered
    _trigger = DIRI_TRIGGER_INPUT;
    _needs_frame = NO;
    _data_frame = NO;
    [self renderNow:now_ms()];
}

- (BOOL)isOffScreen {
    NSWindow *w = self.window;
    if (!w) return NO;
    return !w.isVisible || w.isMiniaturized || (w.occlusionState & NSWindowOcclusionStateVisible) == 0;
}

- (void)tickOffScreen {
    if (!g_frame_fn || !self.window) return;
    diri_os_wave_drop(); // nobody sees it
    NSSize sz = self.bounds.size;
    if (sz.width < 1 || sz.height < 1) return;
    double t = now_ms();
    float dt = (float)((t - _last_frame_ms) / 1000.0);
    if (dt < 0.0f || dt > 0.08f) dt = 0.08f;
    _last_frame_ms = t;
    int32_t quad_count = 0;
    float bg[4] = {0};
    bool dark = g_dark_chrome;
    if (g_frame_depth > 0) return;
    g_frame_depth++;
    (void)g_frame_fn(_events, _ev_count, (float)sz.width / g_ui_zoom, (float)sz.height / g_ui_zoom, dt,
                     (DiriQuad *)[g_quad_buf contents], MAX_QUADS, &quad_count, bg, &dark, g_ime_rect);
    g_frame_depth--;
    _ev_count = 0;
}

- (void)onLink:(CADisplayLink *)l {
    if (_drain) { _drain = NO; return; }
    double t = now_ms();
    int32_t tick = diri_pacing_on_tick(_needs_frame, _anim_on, g_anim_fps, [self displayFps], t - _last_frame_ms);
    if (tick == DIRI_TICK_PAUSE) {
        l.paused = YES; // 0 Hz when idle
        return;
    }
    if (tick == DIRI_TICK_SKIP) {
        // Full-rate hold after input with only an ambient animation running: drop back to the
        // ambient rate once the hold expires, without rendering in between.
        int32_t fps = diri_pacing_link_fps(NO, YES, g_anim_fps, [self displayFps], t - _last_input_ms);
        if (fps > 0) [self applyLinkRate:fps];
        return;
    }
    _trigger = tick != DIRI_TICK_INPUT ? DIRI_TRIGGER_ANIM : _data_frame ? DIRI_TRIGGER_DATA : DIRI_TRIGGER_INPUT;
    _needs_frame = NO;
    _data_frame = NO;
    [self renderNow:t];
}

- (void)scheduleAnimIfNeeded:(BOOL)want_more {
    _anim_on = want_more;
    if (want_more) {
        [self ensureLink];
        int32_t fps = diri_pacing_link_fps(_needs_frame, YES, g_anim_fps, [self displayFps], now_ms() - _last_input_ms);
        [self applyLinkRate:fps];
        _link.paused = NO;
    }
    // Not animating: onLink pauses the link on its next tick unless new input arrived.
}

// Streamed data (daemon lines, PTY output) or a timer: the next vsync takes it, so a burst of them
// is one frame and the rate tops out at the display's. The link pauses again on the tick after.
- (void)requestDataFrame {
    BOOL input_pending = _needs_frame && !_data_frame;
    [self requestFrame];
    if (_needs_frame && !input_pending) _data_frame = YES;
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    if (self.window) {
        DiriEvent ev = {0};
        ev.kind = DIRI_EV_RESIZE;
        ev.x = (float)newSize.width / g_ui_zoom;
        ev.y = (float)newSize.height / g_ui_zoom;
        [self pushEvent:ev];
        [self renderNow:now_ms()];
    }
}

- (NSPoint)localPt:(NSEvent *)e {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    return NSMakePoint(p.x / g_ui_zoom, p.y / g_ui_zoom);
}

// Resize dividers, as Odin last drew them (seams.odin). Over a web page, which is a view of its own
// above this one, they still take the press, and the cursor rect keeps WebKit from setting its own.
- (NSRect)seamRect:(int)i {
    return NSMakeRect(g_seams[i][0] * g_ui_zoom, g_seams[i][1] * g_ui_zoom, g_seams[i][2] * g_ui_zoom, g_seams[i][3] * g_ui_zoom);
}

- (NSView *)hitTest:(NSPoint)point {
    NSView *hit = [super hitTest:point];
    if (!hit || hit == self || g_seam_count == 0) return hit;
    NSEventType t = NSApp.currentEvent.type;
    if (t == NSEventTypeScrollWheel || t == NSEventTypeRightMouseDown || t == NSEventTypeOtherMouseDown) return hit; // the page's
    NSPoint p = [self convertPoint:point fromView:self.superview];
    for (int i = 0; i < g_seam_count; i++) {
        if (NSPointInRect(p, [self seamRect:i])) return self;
    }
    return hit;
}

- (void)resetCursorRects {
    [super resetCursorRects];
    for (int i = 0; i < g_seam_count; i++) {
        [self addCursorRect:[self seamRect:i] cursor:(g_seams[i][4] > 0 ? NSCursor.resizeUpDownCursor : NSCursor.resizeLeftRightCursor)];
    }
}

- (void)mouseMoved:(NSEvent *)e {
    double t0 = now_ms();
    NSPoint p = [self localPt:e];
    uint32_t mods = translate_mods(e.modifierFlags);
    // Coalesce consecutive mouse moves so 240Hz trackpad/mouse polling never stalls Metal nextDrawable!
    if (_ev_count > 0 && _events[_ev_count - 1].kind == DIRI_EV_MOUSE_MOVE) {
        _events[_ev_count - 1].x = (float)p.x;
        _events[_ev_count - 1].y = (float)p.y;
        _events[_ev_count - 1].mods = mods;
    } else {
        DiriEvent ev = { .kind = DIRI_EV_MOUSE_MOVE, .x = (float)p.x, .y = (float)p.y, .mods = mods };
        [self pushEvent:ev];
    }
    (void)t0;
    [self requestInputFrame];
}

- (void)mouseDragged:(NSEvent *)e { [self mouseMoved:e]; }

- (void)mouseExited:(NSEvent *)e {
    double t0 = now_ms();
    DiriEvent ev = { .kind = DIRI_EV_MOUSE_MOVE, .x = -1000.0f, .y = -1000.0f, .mods = translate_mods(e.modifierFlags) };
    [self pushEvent:ev];
    [self renderNow:t0];
}

static void perform_titlebar_double_click(NSWindow *win) {
    if (!win) return;
    NSString *action = [[NSUserDefaults standardUserDefaults] stringForKey:@"AppleActionOnDoubleClick"];
    if ([action isEqualToString:@"Minimize"]) {
        [win performMiniaturize:nil];
    } else if ([action isEqualToString:@"None"]) {
        return;
    } else {
        [win performZoom:nil];
    }
}

- (void)dispatchSyntheticKey:(int32_t)key mods:(uint32_t)mods {
    double t0 = now_ms();
    DiriEvent ev = { .kind = DIRI_EV_KEY_DOWN, .key = key, .mods = mods };
    [self pushEvent:ev];
    [self renderNow:t0];
}

// Standard macOS Responder Chain Edit Actions (routes Edit menu & ⌘X/C/V/A/Z/⇧Z cleanly without breaking NSOpenPanel!)
- (void)cut:(id)sender { (void)sender; [self dispatchSyntheticKey:DIRI_KEY_X mods:8]; }
- (void)copy:(id)sender { (void)sender; [self dispatchSyntheticKey:DIRI_KEY_C mods:8]; }
- (void)paste:(id)sender { (void)sender; [self dispatchSyntheticKey:DIRI_KEY_V mods:8]; }
- (void)selectAll:(id)sender { (void)sender; [self dispatchSyntheticKey:DIRI_KEY_A mods:8]; }
// A focused WKWebView sits in front of this view in the responder chain but registers its edits with
// the window's undo manager instead of implementing undo:/redo:, so route those there.
- (void)undo:(id)sender {
    (void)sender;
    if ([self webHasFocus]) { [self.undoManager undo]; return; }
    [self dispatchSyntheticKey:DIRI_KEY_Z mods:8];
}
- (void)redo:(id)sender {
    (void)sender;
    if ([self webHasFocus]) { [self.undoManager redo]; return; }
    [self dispatchSyntheticKey:DIRI_KEY_Z mods:(8 | 1)];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if ([self webHasFocus] && (item.action == @selector(undo:) || item.action == @selector(redo:))) {
        return item.action == @selector(undo:) ? self.undoManager.canUndo : self.undoManager.canRedo;
    }
    return YES;
}

- (void)mouseDown:(NSEvent *)e {
    double t0 = now_ms();
    [self.window makeFirstResponder:self];
    NSPoint p = [self localPt:e];
    uint32_t mods = translate_mods(e.modifierFlags);
    // Support macOS Ctrl+Click as right-click!
    int32_t kind = (mods & 2) ? DIRI_EV_RIGHT_MOUSE_DOWN : DIRI_EV_MOUSE_DOWN;
    DiriEvent ev = { .kind = kind, .x = (float)p.x, .y = (float)p.y, .key = (int32_t)e.clickCount, .mods = mods };
    g_titlebar_drag_candidate = false;
    [self pushEvent:ev];
    [self renderNow:t0];

    if (kind == DIRI_EV_MOUSE_DOWN && g_titlebar_drag_candidate) {
        g_titlebar_drag_candidate = false;
        if (e.clickCount == 2) {
            perform_titlebar_double_click(self.window);
        } else if (e.clickCount == 1) {
            [self.window performWindowDragWithEvent:e];
            // performWindowDragWithEvent: consumes the trailing mouseUp, so reset Odin pointer state cleanly!
            DiriEvent up_ev = { .kind = DIRI_EV_MOUSE_UP, .x = (float)p.x, .y = (float)p.y, .mods = mods };
            [self pushEvent:up_ev];
            [self renderNow:now_ms()];
        }
    }
}

- (void)rightMouseDown:(NSEvent *)e {
    double t0 = now_ms();
    [self.window makeFirstResponder:self];
    NSPoint p = [self localPt:e];
    DiriEvent ev = { .kind = DIRI_EV_RIGHT_MOUSE_DOWN, .x = (float)p.x, .y = (float)p.y, .key = (int32_t)e.clickCount, .mods = translate_mods(e.modifierFlags) };
    [self pushEvent:ev];
    [self renderNow:t0];
}

// Middle button: one event on release, only when it was pressed in the same place (as browsers do).
static NSPoint g_middle_down;
- (void)otherMouseDown:(NSEvent *)e {
    if (e.buttonNumber == 2) g_middle_down = [self localPt:e];
}

- (void)otherMouseUp:(NSEvent *)e {
    if (e.buttonNumber != 2) return;
    double t0 = now_ms();
    NSPoint p = [self localPt:e];
    if (fabs(p.x - g_middle_down.x) > 6 || fabs(p.y - g_middle_down.y) > 6) return;
    DiriEvent ev = { .kind = DIRI_EV_MIDDLE_CLICK, .x = (float)p.x, .y = (float)p.y, .mods = translate_mods(e.modifierFlags) };
    [self pushEvent:ev];
    [self renderNow:t0];
}

- (void)mouseUp:(NSEvent *)e {
    double t0 = now_ms();
    NSPoint p = [self localPt:e];
    DiriEvent ev = { .kind = DIRI_EV_MOUSE_UP, .x = (float)p.x, .y = (float)p.y, .mods = translate_mods(e.modifierFlags) };
    [self pushEvent:ev];
    [self renderNow:t0];
}

- (void)scrollWheel:(NSEvent *)e {
    double t0 = now_ms();
    NSPoint p = [self localPt:e];
    int32_t precise = e.hasPreciseScrollingDeltas ? 1 : 0;
    // Trackpad gives pixel deltas (1.8x snappy); mouse wheels give discrete line notches (* 28pt)
    float mult = (precise ? 1.8f : 28.0f) / g_ui_zoom;
    float dx = (float)e.scrollingDeltaX * mult;
    float dy = (float)e.scrollingDeltaY * mult;
    // Coalesce consecutive scroll events already queued before next frame
    if (_ev_count > 0 && _events[_ev_count - 1].kind == DIRI_EV_SCROLL && _events[_ev_count - 1].key == precise) {
        _events[_ev_count - 1].dx += dx;
        _events[_ev_count - 1].dy += dy;
        _events[_ev_count - 1].x = (float)p.x;
        _events[_ev_count - 1].y = (float)p.y;
    } else {
        DiriEvent ev = {
            .kind = DIRI_EV_SCROLL,
            .x = (float)p.x,
            .y = (float)p.y,
            .dx = dx,
            .dy = dy,
            .key = precise,
            .mods = translate_mods(e.modifierFlags),
        };
        [self pushEvent:ev];
    }
    // Scroll streams render on the next vsync via the display link: even frame pacing at the
    // display's full rate (120 Hz on ProMotion) instead of an 8 ms gate + 15 ms coalesce timer.
    (void)t0;
    [self requestInputFrame];
}

// YES when keyboard focus is inside a native subview (a WKWebView browser pane).
- (BOOL)webHasFocus {
    NSResponder *fr = self.window.firstResponder;
    return fr != self && [fr isKindOfClass:[NSView class]] && [(NSView *)fr isDescendantOf:self];
}

- (BOOL)performKeyEquivalent:(NSEvent *)e {
    uint32_t mods = translate_mods(e.modifierFlags);
    int32_t key = translate_key(e.keyCode);
    NSString *ch = e.charactersIgnoringModifiers;
    uint32_t c = (ch.length == 1) ? (uint32_t)[ch characterAtIndex:0] : 0;
    // Standard menu shortcuts (⌘C/⌘V/⌘X/⌘A/⌘Z/⌘K/⌘W/...) are left to NSMenu: the Edit items reach the
    // first responder (this view, or a focused WKWebView). See diri_key_equivalent_route.
    if (diri_key_equivalent_route(key, mods, c, [self webHasFocus]) == 1) {
        [self keyDown:e];
        return YES;
    }
    return [super performKeyEquivalent:e];
}

- (void)keyDown:(NSEvent *)e {
    double t0 = now_ms();
    _last_input_ms = t0; // a terminal's echo is data: render it at the full rate, not 60 Hz
    uint32_t mods = translate_mods(e.modifierFlags);
    int32_t key = translate_key(e.keyCode);
    if (key == DIRI_KEY_UNKNOWN && (mods & 8)) {
        NSString *ch = e.charactersIgnoringModifiers;
        if (ch.length == 1) {
            unichar c = [ch characterAtIndex:0];
            if (c == '+' || c == '=') key = DIRI_KEY_EQUAL;
            else if (c == '-' || c == '_') key = DIRI_KEY_MINUS;
            else if (c == '0') key = DIRI_KEY_0;
        }
    }
    BOOL has_cmd_or_ctrl = (mods & (2 | 8)) != 0;
    BOOL is_control_key =
        key == DIRI_KEY_ESCAPE || key == DIRI_KEY_ENTER || key == DIRI_KEY_TAB ||
        key == DIRI_KEY_BACKSPACE || key == DIRI_KEY_DELETE ||
        key == DIRI_KEY_LEFT || key == DIRI_KEY_RIGHT ||
        key == DIRI_KEY_UP || key == DIRI_KEY_DOWN ||
        key == DIRI_KEY_HOME || key == DIRI_KEY_END ||
        key == DIRI_KEY_PAGE_UP || key == DIRI_KEY_PAGE_DOWN;

    // When IME composition is active (e.g. Chinese Pinyin candidate bar), let IME handle non-Cmd keys first.
    // When idle, let IME handle all printable keys (including 'a', 'k', 'l', 'space'!) while routing
    // control/navigation keys and Cmd/Ctrl shortcuts directly to our app.
    _handled_ime_text = NO;
    BOOL route_to_ime = !has_cmd_or_ctrl && (_marked_text.length > 0 || !is_control_key);
    if (route_to_ime) {
        [self interpretKeyEvents:@[e]];
    }
    if (!_handled_ime_text) {
        if (is_control_key || has_cmd_or_ctrl) {
            DiriEvent ev = { .kind = DIRI_EV_KEY_DOWN, .key = key, .mods = mods };
            // Also include unshifted character for Ctrl+<letter> so terminal PTYs get every Ctrl+A..Z!
            NSString *raw_chars = e.charactersIgnoringModifiers;
            if (raw_chars.length > 0) {
                const char *u = [raw_chars UTF8String];
                if (u) {
                    size_t n = strlen(u);
                    if (n > sizeof(ev.text) - 1) n = sizeof(ev.text) - 1;
                    memcpy(ev.text, u, n);
                    ev.text_len = (int32_t)n;
                }
            }
            [self pushEvent:ev];
        } else if (e.characters.length > 0) {
            const char *utf8 = [e.characters UTF8String];
            if (utf8 && (unsigned char)utf8[0] >= 0x20) {
                DiriEvent ev = { .kind = DIRI_EV_TEXT, .mods = mods };
                size_t n = strlen(utf8);
                if (n > sizeof(ev.text) - 1) n = sizeof(ev.text) - 1;
                memcpy(ev.text, utf8, n);
                ev.text_len = (int32_t)n;
                [self pushEvent:ev];
            }
        }
    }
    [self renderNow:t0];
}

// ── NSTextInputClient (Native macOS IME for Chinese Pinyin & Spanish dead keys) ──
- (void)insertText:(id)string replacementRange:(NSRange)replacementRange {
    (void)replacementRange;
    NSString *s = [string isKindOfClass:[NSAttributedString class]] ? [(NSAttributedString *)string string] : (NSString *)string;
    _marked_text = @"";
    if (s.length > 0) {
        const char *utf8 = [s UTF8String];
        DiriEvent ev = { .kind = DIRI_EV_TEXT };
        size_t n = strlen(utf8);
        if (n > sizeof(ev.text) - 1) n = sizeof(ev.text) - 1;
        memcpy(ev.text, utf8, n);
        ev.text_len = (int32_t)n;
        [self pushEvent:ev];
        _handled_ime_text = YES;
    }
}

- (void)setMarkedText:(id)string selectedRange:(NSRange)selectedRange replacementRange:(NSRange)replacementRange {
    (void)selectedRange; (void)replacementRange;
    NSString *s = [string isKindOfClass:[NSAttributedString class]] ? [(NSAttributedString *)string string] : (NSString *)string;
    _marked_text = s ?: @"";
    const char *utf8 = [_marked_text UTF8String];
    DiriEvent ev = { .kind = DIRI_EV_IME_MARKED };
    size_t n = utf8 ? strlen(utf8) : 0;
    if (n > sizeof(ev.text) - 1) n = sizeof(ev.text) - 1;
    if (n > 0) memcpy(ev.text, utf8, n);
    ev.text_len = (int32_t)n;
    [self pushEvent:ev];
    _handled_ime_text = YES;
}

- (void)unmarkText {
    _marked_text = @"";
    DiriEvent ev = { .kind = DIRI_EV_IME_MARKED, .text_len = 0 };
    [self pushEvent:ev];
}

- (NSRange)selectedRange { return NSMakeRange(NSNotFound, 0); }
- (NSRange)markedRange { return _marked_text.length > 0 ? NSMakeRange(0, _marked_text.length) : NSMakeRange(NSNotFound, 0); }
- (BOOL)hasMarkedText { return _marked_text.length > 0; }
- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)range actualRange:(NSRangePointer)actualRange { (void)range; (void)actualRange; return nil; }
- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText { return @[]; }
- (NSUInteger)characterIndexForPoint:(NSPoint)point { (void)point; return 0; }
- (void)doCommandBySelector:(SEL)selector { (void)selector; }

- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
    (void)range; (void)actualRange;
    NSRect local = NSMakeRect(g_ime_rect[0] * g_ui_zoom, g_ime_rect[1] * g_ui_zoom, g_ime_rect[2] * g_ui_zoom, g_ime_rect[3] * g_ui_zoom);
    NSRect winRect = [self convertRect:local toView:nil];
    return [self.window convertRectToScreen:winRect];
}

#ifdef DIRI_WINDOW_BENCH
static int wb_frame_begin(void);
static void wb_frame_present(id<CAMetalDrawable> d, int i);
static void wb_frame_cost(int i, double cpu_ms);
static void wb_start(void);
#endif

- (void)renderNow:(double)input_start_ms {
    @autoreleasepool {
    if (!g_frame_fn || !self.window) return;
    if (g_frame_depth > 0) { _needs_frame = YES; return; } // re-entered from a modal inside app_frame
    if (fabsf(g_target_ui_zoom - g_ui_zoom) > 0.001f) {
        g_ui_zoom = g_target_ui_zoom;
        if (self.window) position_traffic_lights(self.window);
    }
    double t_start = now_ms();
#ifdef DIRI_WINDOW_BENCH
    int wb_i = wb_frame_begin();
#endif
    float dt = (float)((t_start - _last_frame_ms) / 1000.0);
    if (dt < 0.0f || dt > 0.25f) {
        dt = 1.0f / 60.0f;
    } else if (dt > 0.08f) {
        dt = 0.08f;
    }
    _last_frame_ms = t_start;
    g_frame_serial++;

    float base_sc = (float)(self.window.backingScaleFactor > 0 ? self.window.backingScaleFactor : 2.0);
    float sc = base_sc * g_ui_zoom;
    set_backing_scale(sc);
    NSSize sz = self.bounds.size;
    if (sz.width < 1 || sz.height < 1) return;
    CGSize want_drawable = CGSizeMake(round(sz.width * base_sc), round(sz.height * base_sc));
    if (_layer.contentsScale != base_sc) {
        _layer.contentsScale = base_sc;
    }
    if (_layer.drawableSize.width != want_drawable.width ||
        _layer.drawableSize.height != want_drawable.height) {
        _layer.drawableSize = want_drawable;
    }

    float logical_w = (float)sz.width / g_ui_zoom;
    float logical_h = (float)sz.height / g_ui_zoom;

    // Zero-copy write directly into Apple Silicon unified MTLBuffer!
    DiriQuad *quads = (DiriQuad *)[g_quad_buf contents];
    int32_t quad_count = 0;
    float bg[4] = {0.98f, 0.98f, 0.98f, 1.0f};
    bool dark = false;

    double t_app0 = now_ms();
    uint32_t atlas_gen = g_atlas_gen;
    g_frame_depth++;
    bool want_anim = g_frame_fn(
        _events, _ev_count,
        logical_w, logical_h, dt,
        quads, MAX_QUADS, &quad_count,
        bg, &dark, g_ime_rect
    );
    g_frame_depth--;
    double t_app1 = now_ms();
    // The glyph atlas filled up and started over mid-frame: what was drawn before that points at
    // wiped glyphs. Draw once more; not again, in case one screen alone overfills it.
    static bool s_atlas_redraw = false;
    s_atlas_redraw = g_atlas_gen != atlas_gen && !s_atlas_redraw;
    if (s_atlas_redraw) dispatch_async(dispatch_get_main_queue(), ^{ [self requestFrame]; });
    double t_drawable_wait = 0.0;
    _ev_count = 0;

    if (dark != g_dark_chrome) {
        g_dark_chrome = dark;
        self.window.appearance = [NSAppearance appearanceNamed:(dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua)];
        if (g_vev) {
            g_vev.material = dark ? NSVisualEffectMaterialHUDWindow : NSVisualEffectMaterialSidebar;
        }
    }

    @autoreleasepool {
        double t_dw0 = now_ms();
        id<CAMetalDrawable> drawable = [_layer nextDrawable];
        t_drawable_wait = now_ms() - t_dw0;
        if (drawable) {
            // Premultiplied clear color so subtle frosted glass composites cleanly over NSVisualEffectView!
            MTLClearColor clear = MTLClearColorMake(bg[0] * bg[3], bg[1] * bg[3], bg[2] * bg[3], bg[3]);
            id<MTLCommandBuffer> cb = [g_queue commandBuffer];
            encode_frame(cb, drawable.texture, clear, quad_count, logical_w, logical_h, sc);
#ifdef DIRI_WINDOW_BENCH
            wb_frame_present(drawable, wb_i);
#endif
            [cb presentDrawable:drawable];
            [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
                double g = (done.GPUEndTime - done.GPUStartTime) * 1000.0;
                if (g >= 0.0 && g < 1000.0) g_last_gpu_ms = (float)g;
            }];
            [cb commit];

            if (g_first_frame_ms < 0.0) {
                g_first_frame_ms = elapsed_since_start_ms();
                g_metrics.first_frame_ms = (float)g_first_frame_ms;
                if (g_bench_startup) {
                    fprintf(stdout,
                        "DIRI_BENCH_STARTUP first_frame_ms=%.2f (os_run=%.2f nsapp=%.2f mtl_dev=%.2f mtl_lib=%.2f mtl_pso=%.2f menu=%.2f win=%.2f draw=%.2f) quads=%d rss_mb=%.1f\n",
                        g_first_frame_ms, g_t_os_run_ms, g_t_nsapp_ms, g_t_metal_dev_ms, g_t_metal_lib_ms, g_t_metal_ms, g_t_menu_ms, g_t_window_ms, g_first_frame_ms - g_t_window_ms, quad_count, current_rss_mb());
                    fflush(stdout);
                    _exit(0);
                }
                if (g_after_first_frame_cb && !g_after_first_frame_fired) {
                    g_after_first_frame_fired = true;
                    DiriVoidFn cb_fn = g_after_first_frame_cb;
                    void *cb_ctx = g_after_first_frame_ctx;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        cb_fn(cb_ctx);
                    });
                }
            }
        }
    }

    double t_end = now_ms();
#ifdef DIRI_WINDOW_BENCH
    wb_frame_cost(wb_i, t_end - t_start);
#endif
    {
        // Frame pacing facts for the Odin perf recorder (read at the start of the next frame).
        NSInteger hz = self.window.screen.maximumFramesPerSecond;
        if (hz <= 0) hz = 60;
        _display_fps = hz >= 60 ? (int32_t)hz : 60;
        float budget = 1000.0f / (float)hz;
        float interval = (g_prev_frame_start_ms > 0.0) ? (float)(t_start - g_prev_frame_start_ms) : 0.0f;
        // Only frames inside a continuous stream (animation, scroll, pointer) can drop a vsync;
        // the first frame after idle has a long interval by design. An ambient animation (the
        // working spinner) is paced at its own lower rate, so its expected period is longer:
        // judging it against the display budget logged every spinner tick as a 5-vsync drop.
        bool full_anim = g_prev_frame_wanted_anim && g_prev_frame_anim_fps >= (int32_t)hz;
        bool ambient_tick = g_prev_frame_wanted_anim && !full_anim && _trigger == DIRI_TRIGGER_ANIM;
        bool input_stream = _trigger == DIRI_TRIGGER_INPUT && g_prev_frame_trigger == DIRI_TRIGGER_INPUT && interval > 0.0f && interval < 100.0f;
        bool continuous = full_anim || ambient_tick || input_stream;
        float period = ambient_tick && g_prev_frame_anim_fps > 0 ? 1000.0f / (float)g_prev_frame_anim_fps : budget;
        int32_t missed = 0;
        if (continuous && interval > period * 1.5f) missed = (int32_t)(interval / period + 0.5f) - 1;
        g_last_stats = (DiriFrameStats){
            .serial = g_frame_serial,
            .t_start_ms = t_start,
            .interval_ms = interval,
            .budget_ms = budget,
            .cpu_ms = (float)(t_end - t_start),
            .app_ms = (float)(t_app1 - t_app0),
            .drawable_wait_ms = (float)t_drawable_wait,
            .encode_ms = (float)((t_end - t_app1) - t_drawable_wait),
            .gpu_ms = g_last_gpu_ms,
            .missed = missed,
            .continuous = continuous ? 1 : 0,
            .display_hz = (int32_t)hz,
            .trigger = _trigger,
            .quads = (uint32_t)quad_count,
            .rss_mb = g_metrics.rss_mb,
        };
        g_prev_frame_start_ms = t_start;
        g_prev_frame_wanted_anim = want_anim;
        g_prev_frame_anim_fps = g_anim_fps;
        g_prev_frame_trigger = _trigger;
        _trigger = DIRI_TRIGGER_DIRECT;
    }
    g_metrics.frame_ms = (float)(t_end - t_start);
    g_last_frame_s = t_end / 1000.0;
    g_metrics.input_to_submit_ms = (float)(t_end - input_start_ms);
    g_metrics.quad_count = (uint32_t)quad_count;
    g_metrics.atlas_glyphs = g_atlas_count;
    if ((g_frame_serial & 31) == 1) {
        g_metrics.rss_mb = current_rss_mb();
    }
    if (diri_pacing_drain(t_drawable_wait, fmax(t_app1 - t_app0, g_last_gpu_ms), 1000.0 / (double)[self displayFps], t_end - _last_drain_ms)) {
        _drain = YES;
        _last_drain_ms = t_end;
    }
    [self scheduleAnimIfNeeded:want_anim];
    }
}

@end

static void setup_metal(void);

// ── Headless rendering (perf replay) ─────────────────────────────────────────
// Metal device, glyph atlas and pipeline without NSApplication or a window, so a recorded
// slow frame can be re-run, timed and rendered to PNG off-screen.
bool diri_os_headless_init(float backing_scale, float ui_zoom) {
    if (g_timebase.denom == 0) mach_timebase_info(&g_timebase);
    if (!g_device) setup_metal();
    g_headless_images_inline = true;
    g_ui_zoom = g_target_ui_zoom = (ui_zoom > 0.0f ? ui_zoom : 1.0f);
    set_backing_scale((backing_scale > 0.0f ? backing_scale : 2.0f) * g_ui_zoom);
    return g_device != nil && g_pipeline != nil;
}

// As the app does it: images load in the background and draw a placeholder until then.
void diri_os_headless_images_async(void) { g_headless_images_inline = false; }

DiriQuad *diri_os_headless_quad_buf(int32_t *out_cap) {
    if (out_cap) *out_cap = MAX_QUADS;
    return g_quad_buf ? (DiriQuad *)[g_quad_buf contents] : NULL;
}

void diri_os_headless_frame_tick(void) { g_frame_serial++; }
// Headless benches: services the main run loop (dispatch sources, main-queue blocks) for up to
// `seconds`, the way the window's run loop does between vsyncs.
void diri_os_headless_run_loop(double seconds) {
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds > 0 ? seconds : 0, false);
}
float diri_os_footprint_mb(void) { return current_rss_mb(); }
double diri_os_uptime_ms(void) { return elapsed_since_start_ms(); }

// GPU time (median of `reps`, ms) to draw the quads in the shared quad buffer into a
// logical_w x logical_h target at the backing scale: the whole target (sw <= 0), or only the
// scissor rect (logical units, the rest of the target kept), as a partial redraw would.
double diri_os_headless_gpu_ms(int32_t quad_count, float logical_w, float logical_h, float sx, float sy, float sw, float sh, int32_t reps) {
    if (!g_device || quad_count <= 0 || reps <= 0) return -1;
    @autoreleasepool {
        float sc = g_backing_scale;
        NSUInteger W = (NSUInteger)lround(logical_w * sc), H = (NSUInteger)lround(logical_h * sc);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> tex = [g_device newTextureWithDescriptor:td];
        double *t = calloc((size_t)reps, sizeof(double));
        for (int32_t i = 0; i < reps; i++) {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = tex;
            rp.colorAttachments[0].loadAction = sw > 0 ? MTLLoadActionLoad : MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLCommandBuffer> cb = [g_queue commandBuffer];
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            if (sw > 0) {
                NSUInteger x = (NSUInteger)fmax(0, sx * sc), y = (NSUInteger)fmax(0, sy * sc);
                NSUInteger w = (NSUInteger)fmin(W - x, sw * sc), h = (NSUInteger)fmin(H - y, sh * sc);
                [enc setScissorRect:(MTLScissorRect){x, y, w, h}];
            }
            float uniforms[4] = {logical_w, logical_h, sc, 0.0f};
            [enc setRenderPipelineState:g_pipeline];
            [enc setVertexBuffer:g_quad_buf offset:0 atIndex:0];
            [enc setVertexBytes:uniforms length:sizeof(uniforms) atIndex:1];
            [enc setFragmentTexture:g_atlas_tex atIndex:0];
            [enc setFragmentSamplerState:g_sampler atIndex:0];
            [enc setFragmentTexture:(g_img_tex ? g_img_tex : g_img_placeholder_tex) atIndex:1];
            [enc setFragmentTexture:(g_snap_tex ? g_snap_tex : g_img_placeholder_tex) atIndex:2];
            id<MTLTexture> vtex2 = diri_os_video_texture();
            [enc setFragmentTexture:(vtex2 ? vtex2 : g_img_placeholder_tex) atIndex:3];
            [enc setFragmentSamplerState:g_img_sampler atIndex:1];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:(NSUInteger)quad_count];
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            t[i] = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
        }
        for (int32_t i = 1; i < reps; i++) for (int32_t j = i; j > 0 && t[j] < t[j - 1]; j--) { double x = t[j]; t[j] = t[j - 1]; t[j - 1] = x; }
        double med = t[reps / 2];
        free(t);
        return med;
    }
}

// GPU time (ms) of one frame as the window would draw it, closing wave included; -1 = none.
double diri_os_headless_frame_gpu_ms(int32_t quad_count, float logical_w, float logical_h, const float *bg) {
    if (!g_device) return -1;
    @autoreleasepool {
        static id<MTLTexture> tex;
        float sc = g_backing_scale;
        NSUInteger W = (NSUInteger)lround(logical_w * sc), H = (NSUInteger)lround(logical_h * sc);
        if (!tex || tex.width != W || tex.height != H) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
            td.usage = MTLTextureUsageRenderTarget;
            td.storageMode = MTLStorageModePrivate;
            tex = [g_device newTextureWithDescriptor:td];
        }
        id<MTLCommandBuffer> cb = [g_queue commandBuffer];
        encode_frame(cb, tex, MTLClearColorMake(bg[0] * bg[3], bg[1] * bg[3], bg[2] * bg[3], bg[3]), quad_count, logical_w, logical_h, sc);
        [cb commit];
        [cb waitUntilCompleted];
        return (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
    }
}

// Draws the quads currently in the shared quad buffer into an offscreen texture and writes a PNG.
static bool g_headless_glass; // keep the window's real alpha in PNGs, as the compositor gets it
void diri_os_headless_keep_alpha(bool on) { g_headless_glass = on; }

bool diri_os_headless_render_png(const char *path, int32_t quad_count, float logical_w, float logical_h, const float *bg) {
    if (!g_device || !path || logical_w < 1 || logical_h < 1) return false;
    @autoreleasepool {
        float sc = g_backing_scale;
        NSUInteger W = (NSUInteger)lround(logical_w * sc), H = (NSUInteger)lround(logical_h * sc);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = cpu_texture_mode();
        id<MTLTexture> tex = [g_device newTextureWithDescriptor:td];
        if (!tex) return false;
        // Opaque backdrop stands in for the window's NSVisualEffectView glass.
        float a = bg ? bg[3] : 1.0f;
        float r = bg ? bg[0] : 0.1f, g = bg ? bg[1] : 0.1f, b = bg ? bg[2] : 0.1f;
        MTLClearColor clear = MTLClearColorMake(r * a + 0.08 * (1 - a), g * a + 0.08 * (1 - a), b * a + 0.09 * (1 - a), 1.0);
        if (g_headless_glass) clear = MTLClearColorMake(r * a, g * a, b * a, a);
        id<MTLCommandBuffer> cb = [g_queue commandBuffer];
        encode_frame(cb, tex, clear, quad_count, logical_w, logical_h, sc);
        if (td.storageMode == MTLStorageModeManaged) { // bring the GPU's pixels back for getBytes
            id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
            [be synchronizeResource:tex];
            [be endEncoding];
        }
        [cb commit];
        [cb waitUntilCompleted];

        size_t row = W * 4;
        uint8_t *px = malloc(row * H);
        if (!px) return false;
        [tex getBytes:px bytesPerRow:row fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(px, W, H, 8, row, cs, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
        CGImageRef img = ctx ? CGBitmapContextCreateImage(ctx) : NULL;
        bool ok = false;
        if (img) {
            CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
            CGImageDestinationRef dst = url ? CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, NULL) : NULL;
            if (dst) {
                CGImageDestinationAddImage(dst, img, NULL);
                ok = CGImageDestinationFinalize(dst);
                CFRelease(dst);
            }
            if (url) CFRelease(url);
            CGImageRelease(img);
        }
        if (ctx) CGContextRelease(ctx);
        CGColorSpaceRelease(cs);
        free(px);
        return ok;
    }
}

static void setup_metal(void) {
    g_device = MTLCreateSystemDefaultDevice();
    g_queue = [g_device newCommandQueue];
    g_t_metal_dev_ms = elapsed_since_start_ms();

    NSError *err = nil;
    dispatch_data_t data = dispatch_data_create(
        DIRI_SHADER_METALLIB,
        DIRI_SHADER_METALLIB_LEN,
        NULL,
        DISPATCH_DATA_DESTRUCTOR_DEFAULT
    );
    id<MTLLibrary> lib = [g_device newLibraryWithData:data error:&err];
    g_t_metal_lib_ms = elapsed_since_start_ms();
    if (!lib) {
        fprintf(stderr, "Metal library error: %s\n", [[err localizedDescription] UTF8String]);
        exit(1);
    }

    MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.vertexFunction = [lib newFunctionWithName:@"diri_vs"];
    pd.fragmentFunction = [lib newFunctionWithName:@"diri_fs"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    pd.colorAttachments[0].blendingEnabled = YES;
    pd.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
    pd.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
    pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne; // Premultiplied!
    pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
    pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;

    g_pipeline = [g_device newRenderPipelineStateWithDescriptor:pd error:&err];
    g_quad_buf = [g_device newBufferWithLength:(sizeof(DiriQuad) * MAX_QUADS)
                                       options:MTLResourceStorageModeShared];

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                  width:ATLAS_SIZE
                                                                                 height:ATLAS_SIZE
                                                                              mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead;
    td.storageMode = cpu_texture_mode();
    g_atlas_tex = [g_device newTextureWithDescriptor:td];
    atlas_init_empty();

    MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
    sd.minFilter = MTLSamplerMinMagFilterNearest;
    sd.magFilter = MTLSamplerMinMagFilterNearest;
    g_sampler = [g_device newSamplerStateWithDescriptor:sd];

    // Tiny 1x1 placeholder until first Markdown image loads (saves 16 MB RSS + startup latency!)
    MTLTextureDescriptor *ptd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                   width:1
                                                                                  height:1
                                                                               mipmapped:NO];
    ptd.usage = MTLTextureUsageShaderRead;
    ptd.storageMode = cpu_texture_mode();
    g_img_placeholder_tex = [g_device newTextureWithDescriptor:ptd];

    MTLSamplerDescriptor *isd = [[MTLSamplerDescriptor alloc] init];
    isd.minFilter = MTLSamplerMinMagFilterLinear;
    isd.magFilter = MTLSamplerMinMagFilterLinear;
    g_img_sampler = [g_device newSamplerStateWithDescriptor:isd];
}

static __weak DiriMetalView *g_active_view = nil;
static NSWindow *g_main_window = nil;

NSView *diri_os_get_metal_view(void) {
    return g_active_view;
}

// Each frame; only a change costs anything.
void diri_os_set_seams(const float *rects, int32_t count) {
    static float zoom = 0;
    count = MAX(0, MIN(count, DIRI_MAX_SEAMS));
    size_t n = (size_t)count * sizeof(g_seams[0]);
    if (count == g_seam_count && zoom == g_ui_zoom && memcmp(g_seams, rects, n) == 0) return;
    g_seam_count = count;
    zoom = g_ui_zoom;
    memcpy(g_seams, rects, n);
    DiriMetalView *v = g_active_view;
    if (v.window) [v.window invalidateCursorRectsForView:v];
}
static dispatch_source_t g_fd_source = nil;
static int32_t g_watched_fd = -1;

// Wake requests since launch, for the idle bench (diri-odin --bench soak).
static int32_t g_wake_render_count = 0, g_wake_after_count = 0;
void diri_os_wake_counts(int32_t *render, int32_t *after) {
    if (render) *render = g_wake_render_count;
    if (after) *after = g_wake_after_count;
}

// Tests only (idle_probe.odin): the suite runs tests on parallel threads, and another test's
// render request or timed wake would count as the probed app's and fire its timer. While on,
// requests from threads other than the one that turned it on are dropped.
// Turning it on also drops a timed wake another test left pending.
static pthread_t g_wake_owner;
static _Atomic bool g_wake_owner_only = false;
static double g_render_after_deadline_ms;
void diri_os_wake_owner_only(bool on) {
    if (on) {
        g_wake_owner = pthread_self();
        g_render_after_deadline_ms = 0;
    }
    atomic_store(&g_wake_owner_only, on);
}
static inline bool wake_foreign(void) {
    return atomic_load(&g_wake_owner_only) && !pthread_equal(pthread_self(), g_wake_owner);
}

// ── Headless live mode (idle_probe.odin) ─────────────────────────────────────
// Stands in for a visible window's scheduling without one: every path that would ask the view
// for a frame (render requests, timed wakes, the daemon socket, PTY output) marks a frame
// pending and stops the main run loop, so a bench or test renders exactly the frames the window
// would. `occluded` drops timed wakes the way a covered window does; `key` is the window focus.
static bool g_hl_live = false, g_hl_occluded = false, g_hl_key = true, g_hl_pending = false;
static int32_t g_hl_wakes[4];    // by DIRI_HL_WAKE_*: request, timer, socket, pty
static int32_t g_hl_loop_wakes;  // main run loop wakeups (after waiting)
static CFRunLoopObserverRef g_hl_observer = NULL;

static void hl_wake(int kind) {
    if (kind >= 0 && kind < 4) g_hl_wakes[kind]++;
    g_hl_pending = true;
    CFRunLoopStop(CFRunLoopGetMain());
}

void diri_os_headless_live(bool on, bool occluded, bool key) {
    g_hl_live = on;
    g_hl_occluded = occluded;
    g_hl_key = key;
    if (on && !g_hl_observer) {
        g_hl_observer = CFRunLoopObserverCreateWithHandler(NULL, kCFRunLoopAfterWaiting, true, 0,
            ^(CFRunLoopObserverRef o, CFRunLoopActivity a) { (void)o; (void)a; g_hl_loop_wakes++; });
        CFRunLoopAddObserver(CFRunLoopGetMain(), g_hl_observer, kCFRunLoopCommonModes);
    }
}

// Services the main run loop until something asks for a frame or `seconds` pass. True = frame due.
bool diri_os_headless_wait(double seconds) {
    if (!g_hl_pending && seconds > 0) CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, false);
    bool due = g_hl_pending;
    g_hl_pending = false;
    return due;
}

void diri_os_headless_live_counts(int32_t *out_wakes4, int32_t *out_loop_wakes) {
    if (out_wakes4) for (int i = 0; i < 4; i++) out_wakes4[i] = g_hl_wakes[i];
    if (out_loop_wakes) *out_loop_wakes = g_hl_loop_wakes;
}

// Process CPU time and the kernel's wakeup counters (what `top` shows as IDLEW).
void diri_os_proc_usage(double *out_cpu_ms, uint64_t *out_idle_wakeups, uint64_t *out_interrupt_wakeups) {
    struct rusage_info_v4 ri;
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&ri) != 0) return;
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    double ns = (double)(ri.ri_user_time + ri.ri_system_time) * tb.numer / tb.denom;
    if (out_cpu_ms) *out_cpu_ms = ns / 1e6;
    if (out_idle_wakeups) *out_idle_wakeups = ri.ri_pkg_idle_wkups;
    if (out_interrupt_wakeups) *out_interrupt_wakeups = ri.ri_interrupt_wkups;
}

// ── Working marks animated by Core Animation (ca_marks.odin) ─────────────────
// Each mark is a container layer of nine dots above the Metal surface; every dot runs a repeating
// opacity keyframe animation in the window server, phase-locked to a shared clock, so the app
// draws no frames for it. Containers are keyed by the mark's owner (a sidebar row's thread id) and
// rebuilt only when its look changes; a frame only moves them, to the absolute position it drew.
//
// Coordinates: Odin's are top-left in view points / ui zoom. The Metal view is flipped, and AppKit
// already flips a flipped view's backing layer (layer.geometryFlipped = YES), so the host layer
// must NOT flip again: a second flip mirrored every mark vertically (y -> height - y), which put
// spinners in empty space while the working rows showed none (their quads are hidden).
static CALayer *g_marks_host = nil;
static NSMutableDictionary<NSNumber *, CALayer *> *g_mark_layers = nil; // key -> container
static NSView *g_marks_test_view = nil; // tests: a real DiriMetalView outside any window
static int32_t g_marks_builds = 0;      // containers (re)built since launch, for tests

static NSView *marks_view(void) {
    return g_marks_test_view ? g_marks_test_view : (NSView *)g_active_view;
}

bool diri_os_marks_supported(void) {
    DiriMetalView *v = g_active_view;
    return v != nil && v.window != nil && ![v isOffScreen];
}

// The clock both the Metal loader and these layers take their phase from (ca_marks.odin,
// loader_phase): a loader handed between frames and Core Animation keeps its place.
double diri_os_media_time(void) {
    return CACurrentMediaTime();
}

static void mark_build(CALayer *box, const DiriMark *m, float z) {
    for (CALayer *l in [box.sublayers copy]) [l removeFromSuperlayer];
    double period = m->period / (m->speed > 0.01f ? m->speed : 1.0);
    double now = CACurrentMediaTime();
    float step = (m->dot + m->gap) * z, d = m->dot * z;
    CGColorRef col = CGColorCreateSRGB(m->r, m->g, m->b, 1.0);
    for (int i = 0; i < 9; i++) {
        CALayer *dot = [CALayer layer];
        dot.frame = CGRectMake((i % 3) * step, (i / 3) * step, d, d);
        dot.cornerRadius = 0.36f * d; // MARK_ROUND
        dot.backgroundColor = col;
        CAKeyframeAnimation *a = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
        NSMutableArray *vals = [NSMutableArray arrayWithCapacity:(NSUInteger)m->steps + 1];
        for (int k = 0; k <= m->steps; k++) [vals addObject:@(m->keys[i * (m->steps + 1) + k] * m->a)];
        a.values = vals;
        a.duration = period;
        a.repeatCount = HUGE_VALF;
        a.beginTime = now - fmod(now, period); // same phase as every other mark (and the Metal loader)
        a.removedOnCompletion = NO;
        dot.opacity = 0.4f * m->a;
        [dot addAnimation:a forKey:@"mark"];
        [box addSublayer:dot];
    }
    CGColorRelease(col);
}

static NSMutableDictionary<NSNumber *, CALayer *> *g_sprite_layers = nil; // key -> container

static void marks_host_ready(NSView *v) {
    if (!g_marks_host || g_marks_host.superlayer != v.layer) {
        [g_marks_host removeFromSuperlayer];
        g_marks_host = [CALayer layer];
        g_marks_host.anchorPoint = CGPointMake(0, 0);
        g_marks_host.zPosition = 1;
        g_mark_layers = [NSMutableDictionary dictionary];
        g_sprite_layers = [NSMutableDictionary dictionary];
        [v.layer addSublayer:g_marks_host];
    }
    // The view's layer space is the view's space (top-left for a flipped view). Flip the host only
    // when the view itself isn't flipped.
    g_marks_host.geometryFlipped = !v.isFlipped;
    g_marks_host.bounds = CGRectMake(0, 0, v.bounds.size.width, v.bounds.size.height);
    g_marks_host.position = CGPointMake(0, 0);
}

// scroll_fade_alpha_at (scroll_fade.odin)
static float fade_alpha(float y, const float f[4]) {
    if (f[2] <= 0) return 1;
    uint32_t ab = (uint32_t)f[3];
    float kt = (float)(ab >> 8) / 255.0f, kb = (float)(ab & 0xFF) / 255.0f;
    float t0 = fminf(fmaxf((y - f[0]) / f[2], 0), 1), t1 = fminf(fmaxf((f[1] - y) / f[2], 0), 1);
    return (1 - kt * (1 - t0)) * (1 - kb * (1 - t1));
}

// Cuts and fades a container the way the shader does its quads: half scrolled under a header, or
// in a list's dissolving edge. r = the container in Odin's points.
static void layer_edge_mask(CALayer *box, CGRect r, const float clip[4], const float fade[4], float z) {
    CGRect vis = clip[2] > 0 && clip[3] > 0 ? CGRectIntersection(r, CGRectMake(clip[0], clip[1], clip[2], clip[3])) : r;
    if (CGRectIsNull(vis)) vis = CGRectMake(r.origin.x, r.origin.y, 0, 0);
    float a0 = fade_alpha((float)CGRectGetMinY(vis), fade), a1 = fade_alpha((float)CGRectGetMaxY(vis), fade);
    if (CGRectEqualToRect(vis, r) && a0 > 0.999f && a1 > 0.999f) { if (box.mask) box.mask = nil; return; }
    CAGradientLayer *m = [box.mask isKindOfClass:[CAGradientLayer class]] ? (CAGradientLayer *)box.mask : nil;
    if (!m) { m = [CAGradientLayer layer]; box.mask = m; }
    m.frame = CGRectMake((vis.origin.x - r.origin.x) * z, (vis.origin.y - r.origin.y) * z, vis.size.width * z, vis.size.height * z);
    m.startPoint = CGPointMake(0.5, 0); m.endPoint = CGPointMake(0.5, 1);
    m.colors = @[(__bridge id)[NSColor colorWithWhite:0 alpha:a0].CGColor, (__bridge id)[NSColor colorWithWhite:0 alpha:a1].CGColor];
}

// True when the layers already show exactly this: a frame that changed something else (streaming
// text, typing) then costs a compare instead of a Core Animation commit, which was over half of it.
typedef struct { void *data; size_t size, cap; CGSize view; float zoom; uint32_t atlas, screen; } MarksSeen;
static bool marks_unchanged(MarksSeen *p, const void *items, size_t size, NSView *v) {
    uint32_t screen = [v.window.screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
    if (g_marks_host && g_marks_host.superlayer == v.layer && p->size == size && p->zoom == g_ui_zoom && p->atlas == g_atlas_gen && p->screen == screen &&
        CGSizeEqualToSize(p->view, v.bounds.size) && (size == 0 || memcmp(p->data, items, size) == 0)) return true;
    if (size > p->cap) { p->data = realloc(p->data, size); p->cap = size; }
    if (size) memcpy(p->data, items, size);
    p->size = size; p->zoom = g_ui_zoom; p->atlas = g_atlas_gen; p->screen = screen; p->view = v.bounds.size;
    return false;
}

void diri_os_marks_set(const DiriMark *marks, int32_t n) {
    NSView *v = marks_view();
    if (!v || !v.layer) return;
    if (n <= 0 && g_mark_layers.count == 0) return;
    static MarksSeen seen;
    if (marks_unchanged(&seen, marks, sizeof(DiriMark) * (size_t)(n > 0 ? n : 0), v) && (int32_t)g_mark_layers.count == n) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    marks_host_ready(v);
    float z = g_ui_zoom;
    NSMutableDictionary<NSNumber *, CALayer *> *next = [NSMutableDictionary dictionaryWithCapacity:(NSUInteger)(n > 0 ? n : 1)];
    for (int32_t i = 0; i < n; i++) {
        const DiriMark *m = &marks[i];
        uint64_t k = m->key;
        while (next[@(k)]) k = k * 1099511628211ull + 1; // the same owner drawn twice (drag ghost)
        NSNumber *key = @(k);
        CALayer *box = g_mark_layers[key];
        if (box) {
            [g_mark_layers removeObjectForKey:key];
        } else {
            box = [CALayer layer];
            box.anchorPoint = CGPointMake(0, 0);
            [g_marks_host addSublayer:box];
        }
        next[key] = box;
        NSString *look = [NSString stringWithFormat:@"%.2f %.2f %.3f %.3f %.3f %.3f %.2f %.2f %p", m->dot, m->gap, m->r, m->g, m->b, m->a, m->speed, z, (const void *)m->keys];
        if (![box.name isEqualToString:look]) {
            box.name = look;
            mark_build(box, m, z);
            g_marks_builds++;
        }
        float total = (m->dot * 3 + m->gap * 2) * z;
        box.bounds = CGRectMake(0, 0, total, total);
        box.position = CGPointMake(m->cx * z - total * 0.5f, m->cy * z - total * 0.5f);
        box.hidden = NO;
        float side = total / z;
        layer_edge_mask(box, CGRectMake(m->cx - side * 0.5f, m->cy - side * 0.5f, side, side), m->clip, m->fade, z);
    }
    // Marks not drawn this frame go: a hidden layer keeps its animation running in the window server.
    for (CALayer *box in g_mark_layers.allValues) [box removeFromSuperlayer];
    g_mark_layers = next;
    [CATransaction commit];
}

// The Metal layer's values go to the screen unconverted (it has no colour space), so a layer's
// colour has to be given in the screen's own space to look the same.
static CGColorSpaceRef marks_color_space(NSView *v) {
    CGColorSpaceRef cs = v.window.screen.colorSpace.CGColorSpace;
    return cs ? CGColorSpaceRetain(cs) : CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
}

// A glyph atlas region tinted the way the shader tints it.
static CGImageRef sprite_glyph_image(const DiriSprite *s, CGColorSpaceRef cs) {
    NSUInteger x = (NSUInteger)lroundf(s->u0 * ATLAS_SIZE), y = (NSUInteger)lroundf(s->v0 * ATLAS_SIZE);
    NSUInteger w = (NSUInteger)lroundf((s->u1 - s->u0) * ATLAS_SIZE), h = (NSUInteger)lroundf((s->v1 - s->v0) * ATLAS_SIZE);
    if (!g_atlas_tex || w < 1 || h < 1 || w > 512 || h > 512 || x + w > ATLAS_SIZE || y + h > ATLAS_SIZE) return NULL;
    uint8_t *cov = malloc(w * h), *px = malloc(w * h * 4);
    [g_atlas_tex getBytes:cov bytesPerRow:w fromRegion:MTLRegionMake2D(x, y, w, h) mipmapLevel:0];
    float lum = s->r * 0.2126f + s->g * 0.7152f + s->b * 0.0722f;
    float t = fminf(fmaxf((lum - 0.20f) / 0.62f, 0), 1); t = t * t * (3 - 2 * t);
    float gamma = 1.0f - 0.20f * t;
    for (NSUInteger i = 0; i < w * h; i++) {
        float a = powf(cov[i] / 255.0f, gamma) * 255.0f;
        px[i * 4] = (uint8_t)(s->r * a + 0.5f); px[i * 4 + 1] = (uint8_t)(s->g * a + 0.5f); px[i * 4 + 2] = (uint8_t)(s->b * a + 0.5f); px[i * 4 + 3] = (uint8_t)(a + 0.5f);
    }
    free(cov);
    CGContextRef ctx = CGBitmapContextCreate(px, w, h, 8, w * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGImageRef im = ctx ? CGBitmapContextCreateImage(ctx) : NULL;
    if (ctx) CGContextRelease(ctx);
    free(px);
    return im;
}

static CAKeyframeAnimation *sprite_anim(NSString *path, const float *v, int32_t steps, float scale, double period, double begin) {
    bool moves = false;
    for (int32_t i = 1; i <= steps; i++) if (fabsf(v[i] - v[0]) > 0.0005f) { moves = true; break; }
    if (!moves) return nil;
    NSMutableArray *vals = [NSMutableArray arrayWithCapacity:(NSUInteger)steps + 1];
    for (int32_t i = 0; i <= steps; i++) [vals addObject:@(v[i] * scale)];
    CAKeyframeAnimation *a = [CAKeyframeAnimation animationWithKeyPath:path];
    a.values = vals; a.duration = period; a.repeatCount = HUGE_VALF; a.beginTime = begin; a.removedOnCompletion = NO;
    return a;
}

// Looping quads (the logo that breathes while a reply starts, typing dots, a progress sweep), run
// by the window server at the display's rate. Same life cycle as the marks above.
void diri_os_sprites_set(const DiriSprite *sprites, int32_t n) {
    NSView *v = marks_view();
    if (!v || !v.layer) return;
    if (n <= 0 && g_sprite_layers.count == 0) return;
    static MarksSeen seen;
    if (marks_unchanged(&seen, sprites, sizeof(DiriSprite) * (size_t)(n > 0 ? n : 0), v) && (int32_t)g_sprite_layers.count == n) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    marks_host_ready(v);
    float z = g_ui_zoom;
    CGColorSpaceRef cs = marks_color_space(v);
    unsigned long long screen = [v.window.screen.deviceDescription[@"NSScreenNumber"] unsignedLongLongValue];
    NSMutableDictionary<NSNumber *, CALayer *> *next = [NSMutableDictionary dictionaryWithCapacity:(NSUInteger)(n > 0 ? n : 1)];
    for (int32_t i = 0; i < n; i++) {
        const DiriSprite *s = &sprites[i];
        uint64_t k = s->key;
        while (next[@(k)]) k = k * 1099511628211ull + 1;
        CALayer *box = g_sprite_layers[@(k)];
        if (box) [g_sprite_layers removeObjectForKey:@(k)];
        else { box = [CALayer layer]; box.anchorPoint = CGPointMake(0, 0); [g_marks_host addSublayer:box]; }
        next[@(k)] = box;
        uint64_t curve = 1469598103934665603ull;
        for (int32_t j = 0; j <= s->steps; j++) {
            uint32_t b[3]; memcpy(&b[0], &s->opacity[j], 4); memcpy(&b[1], &s->dx[j], 4); memcpy(&b[2], &s->dy[j], 4);
            for (int q = 0; q < 3; q++) curve = (curve ^ b[q]) * 1099511628211ull;
        }
        NSString *look = [NSString stringWithFormat:@"%.2f %.2f %.3f %.3f %.3f %.3f %.2f %d %.5f %.5f %u %.3f %.2f %llu %llx", s->w, s->h, s->r, s->g, s->b, s->a, s->radius, s->glyph, s->u0, s->v0, s->glyph ? g_atlas_gen : 0, s->period, z, screen, curve];
        if (![box.name isEqualToString:look]) {
            box.name = look;
            for (CALayer *l in [box.sublayers copy]) [l removeFromSuperlayer];
            CALayer *l = [CALayer layer];
            if (s->glyph) {
                CGImageRef im = sprite_glyph_image(s, cs);
                l.contents = (__bridge_transfer id)im;
            } else {
                CGFloat c[4] = { s->r, s->g, s->b, 1 };
                CGColorRef col = CGColorCreate(cs, c);
                l.backgroundColor = col;
                CGColorRelease(col);
                l.cornerRadius = s->radius * z;
            }
            l.opacity = s->opacity[0] * s->a;
            double now = CACurrentMediaTime(), begin = now - fmod(now, s->period);
            CAKeyframeAnimation *o = sprite_anim(@"opacity", s->opacity, s->steps, s->a, s->period, begin);
            CAKeyframeAnimation *x = sprite_anim(@"transform.translation.x", s->dx, s->steps, z, s->period, begin);
            CAKeyframeAnimation *y = sprite_anim(@"transform.translation.y", s->dy, s->steps, z, s->period, begin);
            if (o) [l addAnimation:o forKey:@"o"];
            if (x) [l addAnimation:x forKey:@"x"];
            if (y) [l addAnimation:y forKey:@"y"];
            [box addSublayer:l];
            g_marks_builds++;
        }
        box.bounds = CGRectMake(0, 0, s->tw * z, s->th * z);
        box.position = CGPointMake(s->tx * z, s->ty * z);
        CALayer *l = box.sublayers.firstObject;
        l.bounds = CGRectMake(0, 0, s->w * z, s->h * z);
        l.position = CGPointMake((s->x - s->tx + s->w * 0.5f) * z, (s->y - s->ty + s->h * 0.5f) * z);
        layer_edge_mask(box, CGRectMake(s->tx, s->ty, s->tw, s->th), s->clip, s->fade, z);
    }
    CGColorSpaceRelease(cs);
    for (CALayer *box in g_sprite_layers.allValues) [box removeFromSuperlayer];
    g_sprite_layers = next;
    [CATransaction commit];
}

int32_t diri_os_sprites_count(void) { return (int32_t)g_sprite_layers.count; }

// Tests: host marks on a real (flipped) DiriMetalView of w x h points that is in no window, or
// drop it (w <= 0) together with every mark layer.
void diri_os_marks_test_attach(float w, float h) {
    [g_marks_host removeFromSuperlayer];
    g_marks_host = nil;
    g_mark_layers = nil;
    g_sprite_layers = nil;
    g_marks_test_view = w > 0 ? [[DiriMetalView alloc] initWithFrame:NSMakeRect(0, 0, w, h)] : nil;
}

// Tests: each live mark container's frame in the view's coordinates (top-left, logical points),
// converted through the real layer tree, plus its key. Returns the count.
int32_t diri_os_marks_frames(float *out_xywh, uint64_t *out_keys, int32_t cap, int32_t *out_builds) {
    if (out_builds) *out_builds = g_marks_builds;
    NSView *v = marks_view();
    if (!v || !g_marks_host) return 0;
    int32_t n = 0;
    float z = g_ui_zoom > 0 ? g_ui_zoom : 1.0f;
    for (NSNumber *key in g_mark_layers) {
        if (n >= cap) break;
        CALayer *box = g_mark_layers[key];
        CGRect r = [box convertRect:box.bounds toLayer:v.layer];
        // Layer space -> view space: identical for a flipped view's backing layer; flip otherwise.
        if (!v.isFlipped) r.origin.y = v.bounds.size.height - r.origin.y - r.size.height;
        out_xywh[n * 4 + 0] = (float)r.origin.x / z;
        out_xywh[n * 4 + 1] = (float)r.origin.y / z;
        out_xywh[n * 4 + 2] = (float)r.size.width / z;
        out_xywh[n * 4 + 3] = (float)r.size.height / z;
        if (out_keys) out_keys[n] = key.unsignedLongLongValue;
        n++;
    }
    return n;
}

// One main-queue block per burst: background threads (PTY drain, workers) may ask thousands of
// times a second, and each block is a main-thread wake.
static _Atomic bool g_render_req_queued = false;

void diri_os_request_render(void) {
    if (wake_foreign()) return;
    g_wake_render_count++;
    if (atomic_exchange(&g_render_req_queued, true)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        atomic_store(&g_render_req_queued, false);
        DiriMetalView *v = g_active_view;
        if (v) [v requestDataFrame];
        else if (g_hl_live) hl_wake(0);
    });
}

// One-shot delayed redraw (caret blink toggles). Main thread only. Keeps at most the earliest
// deadline: a later request while an earlier one is pending is dropped, because the earlier frame
// asks again. A covered or minimized window skips the wake; becoming visible renders anyway.
static double g_render_after_deadline_ms = 0;

void diri_os_request_render_after(double delay_ms) {
    if (wake_foreign()) return;
    if (delay_ms < 1.0) delay_ms = 1.0;
    double now = now_ms();
    double at = now + delay_ms;
    if (g_render_after_deadline_ms > now && g_render_after_deadline_ms <= at + 0.5) return;
    g_render_after_deadline_ms = at;
    g_wake_after_count++;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay_ms * 1000000.0)), dispatch_get_main_queue(), ^{
        if (g_render_after_deadline_ms != at) return; // superseded by an earlier wake
        g_render_after_deadline_ms = 0;
        DiriMetalView *v = g_active_view;
        if (v && ![v isOffScreen]) [v requestDataFrame];
        else if (!v && g_hl_live && !g_hl_occluded) hl_wake(1);
    });
}

// Headless live mode: the pending timed wake, for schedulers whose thread never runs the main
// queue (tests). Milliseconds until it is due (0 = due now), or -1 when none is pending.
double diri_os_headless_timer_in_ms(void) {
    if (g_render_after_deadline_ms <= 0) return -1;
    double left = g_render_after_deadline_ms - now_ms();
    return left > 0 ? left : 0;
}

// Takes a due timed wake (the main-queue block then finds it superseded). True = it was due.
bool diri_os_headless_take_timer(void) {
    if (g_render_after_deadline_ms <= 0 || g_render_after_deadline_ms > now_ms()) return false;
    g_render_after_deadline_ms = 0;
    return true;
}

// System scroll bar style (System Settings > Appearance > Show scroll bars). Overlay = hide at rest.
// Cached; the notification observer keeps it current and redraws.
static int g_scroller_overlay = -1;

bool diri_os_scroller_overlay(void) {
    if (g_scroller_overlay < 0) {
        g_scroller_overlay = [NSScroller preferredScrollerStyle] == NSScrollerStyleOverlay ? 1 : 0;
        [[NSNotificationCenter defaultCenter] addObserverForName:NSPreferredScrollerStyleDidChangeNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            (void)note;
            g_scroller_overlay = [NSScroller preferredScrollerStyle] == NSScrollerStyleOverlay ? 1 : 0;
            diri_os_request_render();
        }];
    }
    return g_scroller_overlay == 1;
}

bool diri_os_window_is_key(void) {
    NSWindow *w = g_main_window;
    if (!w) return g_hl_key; // headless / tests: the focused window unless a probe says otherwise
    return w.isKeyWindow;
}

// Browser snapshot texture: browser_bridge.m hands over a WKWebView snapshot when an overlay opens
// over it, Odin draws it as a kind-4 quad where the live view was, and the live view is hidden so
// Metal overlays stay on top. One texture: the snapshot of the most recently covered browser.
static int32_t g_snap_owner = -1;

void diri_os_snapshot_upload(int32_t owner, CGImageRef img) {
    if (!img || !g_device) return;
    size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
    if (w < 1 || h < 1 || w > 16384 || h > 16384) return;
    uint8_t *rgba = calloc(w * h * 4, 1);
    if (!rgba) return;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(rgba, w, h, 8, w * 4, cs,
        (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big));
    CGColorSpaceRelease(cs);
    if (!ctx) { free(rgba); return; }
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), img);
    CGContextRelease(ctx);
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:w height:h mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead;
    td.storageMode = cpu_texture_mode();
    id<MTLTexture> tex = [g_device newTextureWithDescriptor:td];
    if (tex) {
        [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:rgba bytesPerRow:w * 4];
        g_snap_tex = tex;
        g_snap_owner = owner;
    }
    free(rgba);
}

void diri_os_snapshot_clear(int32_t owner) {
    if (owner < 0 || owner == g_snap_owner) {
        g_snap_tex = nil;
        g_snap_owner = -1;
    }
}

int32_t diri_os_snapshot_owner(void) { return g_snap_tex ? g_snap_owner : -1; }

// Daemon socket watch. A GCD read source is level-triggered: while bytes sit unread it re-fires
// continuously (measured: ~25k handler runs per 15 ms, two cores busy), and the socket is only
// read inside the next frame. So the handler suspends the source and the frame re-arms it once
// it has drained the socket (diri_os_fd_watches_rearm).
static BOOL g_fd_source_suspended = NO;

static void cancel_fd_source(void) {
    if (!g_fd_source) return;
    if (g_fd_source_suspended) {
        dispatch_resume(g_fd_source); // a suspended source must be resumed before it can be released
        g_fd_source_suspended = NO;
    }
    dispatch_source_cancel(g_fd_source);
    g_fd_source = nil;
}

static void attach_fd_watch_if_ready(void) {
    cancel_fd_source();
    if (g_watched_fd < 0 || (!g_active_view && !g_hl_live)) return;
    int32_t fd = g_watched_fd;
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, dispatch_get_main_queue());
    if (!src) return;
    dispatch_source_set_event_handler(src, ^{
        DiriMetalView *v = g_active_view;
        if (!v && !g_hl_live) return;
        if (!g_fd_source_suspended && g_fd_source) {
            g_fd_source_suspended = YES;
            dispatch_suspend(g_fd_source);
        }
        // Apply the lines now; draw only if something on screen changed (it re-arms the source).
        if (g_pump_fn && g_frame_depth == 0 && !g_pump_fn()) return;
        if (!v) { hl_wake(2); return; }
        [v requestDataFrame];
    });
    g_fd_source = src;
    g_fd_source_suspended = NO;
    dispatch_resume(src);
}

void diri_os_watch_fd(int32_t fd) {
    g_watched_fd = fd;
    attach_fd_watch_if_ready();
}

// PTY watches. macOS PTYs hold only 1 KiB of unread output, so a writer blocks as soon as the
// reader falls 1 KiB behind. Each watched PTY is drained by a dispatch source on one background
// serial queue (g_pty_q) into a per-fd buffer, so a program keeps writing at full speed while the
// main thread is busy parsing or drawing (reading on the main queue held `cat` to what the frame
// loop could drain between frames). The frame takes the buffered bytes with diri_os_fd_take.
// The buffer is bounded: past PTY_PENDING_CAP the source is suspended, which back-pressures the
// program until the frame catches up. Slot fields other than the buffer are written on the main
// thread only; the buffer, `suspended` and `eof` are guarded by the slot lock.
#define MAX_EXTRA_FD_WATCHES 32 // == MAX_TERM_SESSIONS (terminal_emu.odin)
#define PTY_PENDING_CAP (4u << 20)
#define PTY_READ_CHUNK 65536

typedef struct {
    int32_t fd;
    dispatch_source_t src;
    os_unfair_lock lock;
    BOOL suspended;
    BOOL eof;
    uint8_t *buf;
    size_t head, len, cap;
    // Streaming reads (see extra_stream_main). `streaming` and `closing` are guarded by `lock`;
    // `wlock` serializes the description's O_NONBLOCK flag between the reader and writers.
    BOOL is_tty;
    BOOL streaming;
    BOOL closing;
    uint32_t full_reads;
    pthread_t reader;
    pthread_mutex_t wlock;
} DiriFdWatch;

static DiriFdWatch g_extra[MAX_EXTRA_FD_WATCHES];
static BOOL g_extra_init = NO;
static dispatch_queue_t g_pty_q;
static atomic_bool g_pty_notify_pending;

static void extra_init_once(void) {
    if (g_extra_init) return;
    g_extra_init = YES;
    for (int i = 0; i < MAX_EXTRA_FD_WATCHES; i++) g_extra[i].fd = -1;
    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    g_pty_q = dispatch_queue_create("diri.pty", attr);
}

static DiriFdWatch *extra_find(int32_t fd) {
    extra_init_once();
    if (fd < 0) return NULL;
    for (int i = 0; i < MAX_EXTRA_FD_WATCHES; i++) {
        if (g_extra[i].fd == fd) return &g_extra[i];
    }
    return NULL;
}

// Lock held.
static void extra_suspend(DiriFdWatch *w) {
    if (w->src && !w->suspended) {
        w->suspended = YES;
        dispatch_suspend(w->src);
    }
}

// Lock held.
static void extra_resume(DiriFdWatch *w) {
    if (w->src && w->suspended) {
        w->suspended = NO;
        dispatch_resume(w->src);
    }
}

// Lock held. Makes room for `need` more bytes at the end of the buffer.
static BOOL extra_reserve(DiriFdWatch *w, size_t need) {
    size_t live = w->len - w->head;
    if (w->head > 0 && (w->head >= w->cap / 2 || w->len + need > w->cap)) {
        memmove(w->buf, w->buf + w->head, live);
        w->len = live;
        w->head = 0;
    }
    if (w->len + need <= w->cap) return YES;
    size_t nc = w->cap ? w->cap * 2 : 65536;
    while (nc < w->len + need) nc *= 2;
    uint8_t *nb = realloc(w->buf, nc);
    if (!nb) return NO;
    w->buf = nb;
    w->cap = nc;
    return YES;
}

// Streaming reads. A macOS PTY master hands over about a kilobyte per read: the writer sleeps
// once the kernel's output queue reaches its high-water mark (~1 KiB at the default speed), and
// each read wakes it for the next kilobyte. Waiting for those kilobytes through the read source
// (kqueue, then read, then a read returning EAGAIN) wakes the reader later than a read sleeping
// on the queue: a 100 MB `cat` drained in 0.86 s through the source against 0.65 s with plain
// blocking reads (bench3/c/ptyread.c). Diri 1.0's Holder does the same (holder/pty_read.rs).
//
// So after PTY_STREAM_ENTER near-full reads in a row the source is suspended and a thread sleeps
// in read() on the description made blocking, until a short read (output paused), EOF, the
// buffer cap, or unwatch (which interrupts the read with SIGURG). Then the source takes over
// again. A quiet terminal has no thread and no wakeups. Writers clear O_NONBLOCK's absence
// around each write (diri_os_fd_write) so typing never blocks on a child that stopped reading.
#define PTY_STREAM_READ_BYTES 512
#define PTY_STREAM_ENTER 4

static void extra_on_sigurg(int sig) { (void)sig; }

static void extra_set_nonblock(int fd, BOOL on) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl < 0) return;
    int want = on ? (fl | O_NONBLOCK) : (fl & ~O_NONBLOCK);
    if (want != fl) fcntl(fd, F_SETFL, want);
}

static void extra_notify_main(void);
static void term_pump_run(void);

int32_t diri_fd_write_all(int32_t fd, const uint8_t *buf, int32_t len); // daemon_posix.c

// Lock held. Appends n bytes.
static BOOL extra_append_locked(DiriFdWatch *w, const uint8_t *p, size_t n) {
    if (!extra_reserve(w, n)) return NO;
    memcpy(w->buf + w->len, p, n);
    w->len += n;
    return YES;
}

static void *extra_stream_main(void *arg) {
    DiriFdWatch *w = arg;
    pthread_setname_np("diri.pty.stream");
    uint8_t *chunk = malloc(PTY_READ_CHUNK);
    pthread_mutex_lock(&w->wlock);
    extra_set_nonblock(w->fd, NO);
    pthread_mutex_unlock(&w->wlock);
    BOOL eof = NO, full = NO;
    for (; chunk;) {
        os_unfair_lock_lock(&w->lock);
        BOOL closing = w->closing;
        full = (w->len - w->head) >= PTY_PENDING_CAP;
        os_unfair_lock_unlock(&w->lock);
        if (closing || full) break;
        ssize_t n = read(w->fd, chunk, PTY_READ_CHUNK);
        if (n > 0) {
            os_unfair_lock_lock(&w->lock);
            BOOL ok = extra_append_locked(w, chunk, (size_t)n);
            os_unfair_lock_unlock(&w->lock);
            extra_notify_main();
            if (!ok || n < PTY_STREAM_READ_BYTES) break; // output paused: back to the source
            continue;
        }
        if (n < 0 && errno == EINTR) continue; // unwatch's SIGURG: `closing` says so
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break; // a writer has it nonblocking
        eof = YES;
        break;
    }
    free(chunk);
    pthread_mutex_lock(&w->wlock);
    extra_set_nonblock(w->fd, YES);
    pthread_mutex_unlock(&w->wlock);
    os_unfair_lock_lock(&w->lock);
    w->streaming = NO;
    w->full_reads = 0;
    if (eof) w->eof = YES;
    // Source still suspended: resumed here, or by diri_os_fd_take once the buffer is below half.
    if (!eof && !full && !w->closing) extra_resume(w);
    os_unfair_lock_unlock(&w->lock);
    if (eof) extra_notify_main();
    return NULL;
}

// Lock held, on g_pty_q. Hands the fd to a streaming thread.
static void extra_start_stream_locked(DiriFdWatch *w) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        struct sigaction sa;
        memset(&sa, 0, sizeof sa);
        sa.sa_handler = extra_on_sigurg; // no SA_RESTART: a sleeping read returns EINTR
        sigemptyset(&sa.sa_mask);
        sigaction(SIGURG, &sa, NULL);
    });
    extra_suspend(w);
    w->streaming = YES;
    pthread_attr_t at;
    pthread_attr_init(&at);
    pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
    pthread_attr_set_qos_class_np(&at, QOS_CLASS_USER_INITIATED, 0);
    if (pthread_create(&w->reader, &at, extra_stream_main, w) != 0) {
        w->streaming = NO;
        extra_resume(w);
    }
    pthread_attr_destroy(&at);
}

// Reads everything the fd has right now into the watch buffer. Returns bytes appended.
// Runs on g_pty_q (the source handler, or diri_os_fd_watch_pump through dispatch_sync).
static size_t extra_drain(DiriFdWatch *w) {
    uint8_t chunk[PTY_READ_CHUNK];
    size_t added = 0;
    for (;;) {
        os_unfair_lock_lock(&w->lock);
        if (w->streaming) { os_unfair_lock_unlock(&w->lock); break; } // the stream thread owns reads
        BOOL stop = w->eof || (w->len - w->head) >= PTY_PENDING_CAP;
        if (!w->eof && stop) extra_suspend(w); // back-pressure: diri_os_fd_take resumes below half
        os_unfair_lock_unlock(&w->lock);
        if (stop) break;
        ssize_t n = read(w->fd, chunk, sizeof chunk);
        if (n > 0) {
            os_unfair_lock_lock(&w->lock);
            BOOL ok = extra_append_locked(w, chunk, (size_t)n);
            if (ok && w->is_tty && !w->closing) {
                w->full_reads = n >= PTY_STREAM_READ_BYTES ? w->full_reads + 1 : 0;
                if (w->full_reads >= PTY_STREAM_ENTER) {
                    extra_start_stream_locked(w);
                    os_unfair_lock_unlock(&w->lock);
                    added += (size_t)n;
                    break;
                }
            }
            os_unfair_lock_unlock(&w->lock);
            if (!ok) break;
            added += (size_t)n;
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) break;
        // EOF / EIO: the child is gone. Stop watching; the frame reports the exit once the
        // buffered output is consumed.
        os_unfair_lock_lock(&w->lock);
        w->eof = YES;
        extra_suspend(w);
        os_unfair_lock_unlock(&w->lock);
        break;
    }
    return added;
}

// One main-queue block per burst, however many sources fire before the frame runs.
static void extra_notify_main(void) {
    if (atomic_exchange(&g_pty_notify_pending, true)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        atomic_store(&g_pty_notify_pending, false);
        term_pump_run();
    });
}

// Hidden terminals' output is parsed here, between frames; a frame only follows when something on
// screen changed (term_pump.odin).
static DiriPumpFn g_term_pump_fn = NULL;
void diri_os_set_term_pump_fn(DiriPumpFn fn) { g_term_pump_fn = fn; }

static void term_pump_run(void) {
    DiriMetalView *v = g_active_view;
    if (g_term_pump_fn && v && g_frame_depth == 0 && !g_term_pump_fn()) return;
    if (v) [v requestDataFrame];
    else if (g_hl_live) hl_wake(3);
}

// One-shot; keeps the earliest deadline, like diri_os_request_render_after. Main thread only.
// Runs for a covered window too: statuses drive alerts and the dock badge.
static double g_term_pump_at_ms = 0;
void diri_os_request_term_pump_after(double delay_ms) {
    if (wake_foreign() || !g_active_view) return;
    if (delay_ms < 1.0) delay_ms = 1.0;
    double now = now_ms(), at = now + delay_ms;
    if (g_term_pump_at_ms > now && g_term_pump_at_ms <= at + 0.5) return;
    g_term_pump_at_ms = at;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay_ms * 1000000.0)), dispatch_get_main_queue(), ^{
        if (g_term_pump_at_ms != at) return;
        g_term_pump_at_ms = 0;
        term_pump_run();
    });
}

bool diri_os_fd_ready(int32_t fd) {
    DiriFdWatch *w = extra_find(fd);
    if (!w) return false;
    os_unfair_lock_lock(&w->lock);
    bool ready = w->len > w->head || w->eof;
    os_unfair_lock_unlock(&w->lock);
    return ready;
}

void diri_os_watch_extra_fd(int32_t fd) {
    if (fd < 0) return;
    extra_init_once();
    int free_slot = -1;
    for (int i = 0; i < MAX_EXTRA_FD_WATCHES; i++) {
        if (g_extra[i].fd == fd) return;
        if (g_extra[i].fd < 0 && free_slot < 0) free_slot = i;
    }
    if (free_slot < 0) return; // unwatched fds are still read directly by the frame
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, g_pty_q);
    if (!src) return;
    DiriFdWatch *w = &g_extra[free_slot];
    *w = (DiriFdWatch){ .fd = fd, .src = src, .lock = OS_UNFAIR_LOCK_INIT, .is_tty = isatty(fd) ? YES : NO };
    pthread_mutex_init(&w->wlock, NULL);
    dispatch_source_set_event_handler(src, ^{
        if (extra_drain(w) > 0 || w->eof) extra_notify_main(); // eof: only this queue writes it
    });
    dispatch_resume(src);
}

void diri_os_unwatch_extra_fd(int32_t fd) {
    DiriFdWatch *w = extra_find(fd);
    if (!w) return;
    // A streaming thread may be asleep in read(): interrupt it until it has let go. The lock is
    // held across pthread_kill, so the thread (which clears `streaming` under it) is alive.
    for (;;) {
        os_unfair_lock_lock(&w->lock);
        w->closing = YES;
        BOOL streaming = w->streaming;
        if (streaming) pthread_kill(w->reader, SIGURG);
        os_unfair_lock_unlock(&w->lock);
        if (!streaming) break;
        usleep(100);
    }
    if (w->src) {
        os_unfair_lock_lock(&w->lock);
        extra_resume(w);
        os_unfair_lock_unlock(&w->lock);
        dispatch_source_cancel(w->src);
        dispatch_sync(g_pty_q, ^{}); // a handler already running finishes before the slot is freed
        w->src = nil;
    }
    free(w->buf);
    pthread_mutex_destroy(&w->wlock);
    *w = (DiriFdWatch){ .fd = -1 };
}

// Moves up to `cap` buffered bytes of a watched fd into `out`.
// Returns n > 0 bytes, 0 when nothing is buffered, -1 at EOF once the buffered output has been
// consumed, -2 when the fd is not watched (the caller may read it directly; a watched fd must
// never be read directly: the background drain owns it and a direct read would reorder bytes).
int32_t diri_os_fd_take(int32_t fd, uint8_t *out, int32_t cap) {
    DiriFdWatch *w = extra_find(fd);
    if (!w) return -2;
    if (!out || cap <= 0) return 0;
    os_unfair_lock_lock(&w->lock);
    size_t live = w->len - w->head;
    if (live == 0) {
        w->head = w->len = 0;
        // A burst (cat of a big file) grew the buffer to megabytes: give it back once drained.
        if (w->cap > (1u << 20)) { free(w->buf); w->buf = NULL; w->cap = 0; }
        BOOL eof = w->eof;
        os_unfair_lock_unlock(&w->lock);
        return eof ? -1 : 0;
    }
    size_t n = live < (size_t)cap ? live : (size_t)cap;
    memcpy(out, w->buf + w->head, n);
    w->head += n;
    if (w->head == w->len) w->head = w->len = 0;
    if (!w->eof && !w->streaming && w->suspended && (w->len - w->head) < PTY_PENDING_CAP / 2) extra_resume(w);
    os_unfair_lock_unlock(&w->lock);
    return (int32_t)n;
}

// Writes all of buf to fd (diri_fd_write_all), with the description nonblocking for the write
// when a streaming reader has made it blocking: input must never wait on a child that stopped
// reading it.
int32_t diri_os_fd_write(int32_t fd, const uint8_t *buf, int32_t len) {
    DiriFdWatch *w = extra_find(fd);
    if (!w || !w->is_tty) return diri_fd_write_all(fd, buf, len);
    pthread_mutex_lock(&w->wlock);
    extra_set_nonblock(fd, YES); // a no-op unless a stream thread cleared it
    int32_t r = diri_fd_write_all(fd, buf, len);
    os_unfair_lock_lock(&w->lock);
    BOOL streaming = w->streaming;
    os_unfair_lock_unlock(&w->lock);
    if (streaming) extra_set_nonblock(fd, NO);
    pthread_mutex_unlock(&w->wlock);
    return r;
}

// Bytes buffered for a watched fd and not yet taken.
int32_t diri_os_fd_pending(int32_t fd) {
    DiriFdWatch *w = extra_find(fd);
    if (!w) return 0;
    os_unfair_lock_lock(&w->lock);
    size_t live = w->len - w->head;
    os_unfair_lock_unlock(&w->lock);
    return (int32_t)live;
}

// Runs the watch's read path synchronously on the PTY queue (tests). Returns bytes read.
int32_t diri_os_fd_watch_pump(int32_t fd) {
    DiriFdWatch *w = extra_find(fd);
    if (!w) return -1;
    __block size_t added = 0;
    dispatch_sync(g_pty_q, ^{ added = extra_drain(w); });
    return (int32_t)added;
}

// Called by the frame after it has drained the daemon socket: lets the next byte wake us again.
void diri_os_fd_watches_rearm(void) {
    if (g_fd_source && g_fd_source_suspended) {
        g_fd_source_suspended = NO;
        dispatch_resume(g_fd_source);
    }
}

void diri_os_open_url(const char *url) {
    if (!url || !url[0]) return;
    @autoreleasepool {
        NSString *s = [NSString stringWithUTF8String:url];
        if (!s || s.length == 0) return;
        NSURL *u = nil;
        if ([s hasPrefix:@"http://"] || [s hasPrefix:@"https://"] || [s hasPrefix:@"mailto:"] || [s hasPrefix:@"file://"]) {
            u = [NSURL URLWithString:s];
        } else if ([s hasPrefix:@"/"]) {
            u = [NSURL fileURLWithPath:s];
        }
        if (u) {
            [[NSWorkspace sharedWorkspace] openURL:u];
        }
    }
}

// Every pasteboard read/write goes through diri_pb(). Tests swap in a private, uniquely named
// pasteboard so they never touch the user's general pasteboard.
static NSPasteboard *g_private_pb = nil;
static NSPasteboard *diri_pb(void) { return g_private_pb ? g_private_pb : [NSPasteboard generalPasteboard]; }

void diri_os_clipboard_use_private(bool on) {
    @autoreleasepool {
        if (on) {
            if (!g_private_pb) g_private_pb = [NSPasteboard pasteboardWithUniqueName];
            [g_private_pb clearContents];
        } else if (g_private_pb) {
            [g_private_pb releaseGlobally];
            g_private_pb = nil;
        }
    }
}

void diri_os_clipboard_set(const char *utf8, int32_t len) {
    if (!utf8 || len <= 0) return;
    @autoreleasepool {
        NSString *s = [[NSString alloc] initWithBytes:utf8 length:(NSUInteger)len encoding:NSUTF8StringEncoding];
        if (s) {
            NSPasteboard *pb = diri_pb();
            [pb clearContents];
            [pb setString:s forType:NSPasteboardTypeString];
        }
    }
}

int32_t diri_os_clipboard_text_len(void) {
    @autoreleasepool {
        NSString *s = [diri_pb() stringForType:NSPasteboardTypeString];
        NSUInteger n = s ? [s lengthOfBytesUsingEncoding:NSUTF8StringEncoding] : 0;
        return n > INT32_MAX ? INT32_MAX : (int32_t)n;
    }
}

int32_t diri_os_clipboard_get(char *out_buf, int32_t cap) {
    if (!out_buf || cap <= 1) return 0;
    @autoreleasepool {
        NSString *s = [diri_pb() stringForType:NSPasteboardTypeString];
        if (!s || s.length == 0) return 0;
        const char *u = [s UTF8String];
        if (!u) return 0;
        size_t n = strlen(u);
        if ((int32_t)n >= cap) n = (size_t)(cap - 1);
        memcpy(out_buf, u, n);
        out_buf[n] = '\0';
        return (int32_t)n;
    }
}

bool diri_os_clipboard_has_content(void) {
    @autoreleasepool {
        NSPasteboard *pb = diri_pb();
        return [pb availableTypeFromArray:@[NSPasteboardTypeString, NSPasteboardTypeFileURL,
                                            NSPasteboardTypePNG, NSPasteboardTypeTIFF]] != nil;
    }
}

// Native right-click menu for text surfaces. Items target the Metal view's cut:/copy:/paste:/selectAll:,
// which feed the same edit-command path as ⌘X/⌘C/⌘V/⌘A. Shown after the current frame returns
// (menu tracking is modal). flags: 1 = has selection, 2 = editable, 4 = can select all.
void diri_os_popup_edit_menu(float x, float y, int32_t flags) {
    dispatch_async(dispatch_get_main_queue(), ^{
        DiriMetalView *v = g_active_view;
        if (!v || !v.window) return;
        NSMenu *m = [[NSMenu alloc] initWithTitle:@""];
        m.autoenablesItems = NO;
        BOOL sel = (flags & 1) != 0, editable = (flags & 2) != 0;
        NSMenuItem *cut = [m addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@""];
        cut.enabled = sel && editable;
        NSMenuItem *cpy = [m addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@""];
        cpy.enabled = sel;
        NSMenuItem *pst = [m addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@""];
        pst.enabled = editable && diri_os_clipboard_has_content();
        [m addItem:[NSMenuItem separatorItem]];
        NSMenuItem *all = [m addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@""];
        all.enabled = (flags & 4) != 0;
        for (NSMenuItem *it in m.itemArray) it.target = v;
        [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(x * g_ui_zoom, y * g_ui_zoom) inView:v];
    });
}

int32_t diri_os_clipboard_extract_files(const char *save_dir, char *out_buf, int32_t cap) {
    if (!out_buf || cap <= 1) return 0;
    @autoreleasepool {
        NSString *dir = (save_dir && save_dir[0]) ? [NSString stringWithUTF8String:save_dir] : default_attachments_dir();
        NSArray<NSString *> *paths = extract_pasteboard_paths(diri_pb(), dir, "clip");
        if (paths.count == 0) return 0;
        int32_t pos = 0;
        int32_t cnt = 0;
        for (NSString *p in paths) {
            const char *u = [p UTF8String];
            if (!u || !u[0]) continue;
            size_t n = strlen(u);
            if (pos + (int32_t)n + 2 >= cap) break;
            if (cnt > 0) out_buf[pos++] = '\n';
            memcpy(out_buf + pos, u, n);
            pos += (int32_t)n;
            cnt++;
        }
        out_buf[pos] = '\0';
        return pos;
    }
}

int32_t diri_os_take_dropped_path(int32_t idx, char *out_buf, int32_t cap) {
    if (!out_buf || cap <= 1 || !g_dropped_paths || idx < 0 || idx >= (int32_t)g_dropped_paths.count) return 0;
    @autoreleasepool {
        const char *u = [g_dropped_paths[(NSUInteger)idx] UTF8String];
        if (!u) return 0;
        size_t n = strlen(u);
        if ((int32_t)n >= cap) n = (size_t)(cap - 1);
        memcpy(out_buf, u, n);
        out_buf[n] = '\0';
        return (int32_t)n;
    }
}

void diri_os_clear_dropped_paths(void) {
    g_dropped_paths = nil;
}

int32_t diri_os_pick_files(char *out_buf, int32_t cap) {
    if (!out_buf || cap <= 1) return 0;
    @autoreleasepool {
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        panel.canChooseFiles = YES;
        panel.canChooseDirectories = YES;
        panel.allowsMultipleSelection = YES;
        panel.prompt = @"Attach";
        NSModalResponse resp = [panel runModal];
        if (g_active_view && g_active_view.window) {
            [g_active_view.window makeKeyAndOrderFront:nil];
        }
        if (resp != NSModalResponseOK || panel.URLs.count == 0) return 0;
        int32_t pos = 0;
        int32_t cnt = 0;
        for (NSURL *url in panel.URLs) {
            if (!url.isFileURL || url.path.length == 0) continue;
            const char *u = [url.path UTF8String];
            if (!u || !u[0]) continue;
            size_t n = strlen(u);
            if (pos + (int32_t)n + 2 >= cap) break;
            if (cnt > 0) out_buf[pos++] = '\n';
            memcpy(out_buf + pos, u, n);
            pos += (int32_t)n;
            cnt++;
        }
        out_buf[pos] = '\0';
        return pos;
    }
}

int32_t diri_os_probe_path(const char *path) {
    if (!path || !path[0]) return -1;
    struct stat st;
    if (stat(path, &st) != 0) return -1;
#ifdef SF_DATALESS
    if ((st.st_flags & SF_DATALESS) != 0) return -3;
#endif
    if (access(path, R_OK) != 0) return -2;
    if (S_ISDIR(st.st_mode)) return 2;
    return 1;
}

int32_t diri_os_pick_folder(char *out_buf, int32_t cap) {
    if (!out_buf || cap <= 1) return 0;
    @autoreleasepool {
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        panel.canChooseFiles = NO;
        panel.canChooseDirectories = YES;
        panel.allowsMultipleSelection = NO;
        panel.canCreateDirectories = YES;
        panel.prompt = @"Select";
        NSModalResponse resp = [panel runModal];
        if (g_active_view && g_active_view.window) {
            [g_active_view.window makeKeyAndOrderFront:nil];
        }
        if (resp != NSModalResponseOK || !panel.URL || panel.URL.path.length == 0) {
            return 0;
        }
        const char *u = [panel.URL.path UTF8String];
        if (!u) return 0;
        size_t n = strlen(u);
        if ((int32_t)n >= cap) n = (size_t)(cap - 1);
        memcpy(out_buf, u, n);
        out_buf[n] = '\0';
        return (int32_t)n;
    }
}

static bool parse_svg_hex_color(const char *s, CGFloat *r, CGFloat *g, CGFloat *b) {
    if (!s || !s[0]) return false;
    if (s[0] == '#') {
        size_t n = strlen(s + 1);
        unsigned int v = 0;
        if (n == 3 && sscanf(s + 1, "%3x", &v) == 1) {
            *r = ((v >> 8) & 0xF) / 15.0; *g = ((v >> 4) & 0xF) / 15.0; *b = (v & 0xF) / 15.0;
            return true;
        }
        if (n >= 6 && sscanf(s + 1, "%6x", &v) == 1) {
            *r = ((v >> 16) & 0xFF) / 255.0; *g = ((v >> 8) & 0xFF) / 255.0; *b = (v & 0xFF) / 255.0;
            return true;
        }
    }
    if (strncasecmp(s, "white", 5) == 0) { *r = 1; *g = 1; *b = 1; return true; }
    if (strncasecmp(s, "black", 5) == 0) { *r = 0; *g = 0; *b = 0; return true; }
    return false;
}

static bool extract_xml_attr(const char *tag, const char *attr, char *out, size_t cap) {
    if (!tag || !attr || !out || cap < 2) return false;
    char pat[64];
    snprintf(pat, sizeof(pat), "%s=", attr);
    const char *p = strstr(tag, pat);
    if (!p) return false;
    p += strlen(pat);
    char q = (*p == '"' || *p == '\'') ? *p++ : 0;
    size_t i = 0;
    while (*p && i + 1 < cap) {
        if (q ? (*p == q) : (*p == ' ' || *p == '>' || *p == '/')) break;
        out[i++] = *p++;
    }
    out[i] = '\0';
    return i > 0;
}

static bool try_upload_svg_to_slot(int slot_idx, NSData *data) {
    NSString *svg = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!svg) return false;
    const char *s = [svg UTF8String];
    if (!s) return false;
    const char *svg_tag = strstr(s, "<svg");
    if (!svg_tag) return false;

    double vb_w = 240.0, vb_h = 120.0;
    char buf[128];
    const char *tag_end = strchr(svg_tag, '>');
    if (tag_end) {
        size_t tlen = (size_t)(tag_end - svg_tag);
        if (tlen > 2000) tlen = 2000;
        char *hdr = malloc(tlen + 1);
        if (hdr) {
            memcpy(hdr, svg_tag, tlen);
            hdr[tlen] = '\0';
            if (extract_xml_attr(hdr, "viewBox", buf, sizeof(buf))) {
                double vx = 0, vy = 0, vw = 0, vh = 0;
                if (sscanf(buf, "%lf %lf %lf %lf", &vx, &vy, &vw, &vh) == 4 && vw > 0 && vh > 0) {
                    vb_w = vw; vb_h = vh;
                }
            } else {
                if (extract_xml_attr(hdr, "width", buf, sizeof(buf))) { double v = atof(buf); if (v > 0) vb_w = v; }
                if (extract_xml_attr(hdr, "height", buf, sizeof(buf))) { double v = atof(buf); if (v > 0) vb_h = v; }
            }
            free(hdr);
        }
    }

    // Rasterize crisp 2x Retina bitmap into g_img_tex!
    CGFloat sc = 2.0;
    if (vb_w * sc > 512.0) sc = 512.0 / vb_w;
    if (vb_h * sc > 384.0) sc = fmin(sc, 384.0 / vb_h);
    int32_t pw = (int32_t)fmax(24.0, round(vb_w * sc));
    int32_t ph = (int32_t)fmax(24.0, round(vb_h * sc));

    if (g_img_atlas_x + pw + 2 >= IMG_ATLAS_SIZE) {
        g_img_atlas_x = 1;
        g_img_atlas_y += g_img_atlas_row_h + 2;
        g_img_atlas_row_h = 0;
    }
    if (g_img_atlas_y + ph + 2 >= IMG_ATLAS_SIZE) {
        g_img_atlas_x = 1; g_img_atlas_y = 1; g_img_atlas_row_h = 0;
    }

    uint8_t *rgba = calloc((size_t)(pw * ph * 4), 1);
    if (!rgba) return false;

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        rgba, (size_t)pw, (size_t)ph, 8, (size_t)(pw * 4),
        cs, (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big)
    );
    CGColorSpaceRelease(cs);
    if (!ctx) { free(rgba); return false; }

    // Fill background rect (from first <rect fill="..."> or crisp neutral #EEE)
    CGFloat bg_r = 0.93, bg_g = 0.93, bg_b = 0.93;
    const char *rect_p = strstr(svg_tag, "<rect");
    if (rect_p && extract_xml_attr(rect_p, "fill", buf, sizeof(buf))) {
        parse_svg_hex_color(buf, &bg_r, &bg_g, &bg_b);
    }
    CGContextSetRGBFillColor(ctx, bg_r, bg_g, bg_b, 1.0);
    CGContextFillRect(ctx, CGRectMake(0, 0, pw, ph));

    // Render any <path d="..."> elements using our real SVG path parser!
    const char *pp = svg_tag;
    while ((pp = strstr(pp, "<path")) != NULL) {
        const char *pe = strchr(pp, '>');
        if (!pe) break;
        size_t plen = (size_t)(pe - pp);
        char *ptag = malloc(plen + 1);
        if (ptag) {
            memcpy(ptag, pp, plen);
            ptag[plen] = '\0';
            char *d_attr = malloc(plen + 1);
            if (d_attr && extract_xml_attr(ptag, "d", d_attr, plen + 1)) {
                CGFloat fr = 0.2, fg = 0.2, fb = 0.2;
                if (extract_xml_attr(ptag, "fill", buf, sizeof(buf))) {
                    parse_svg_hex_color(buf, &fr, &fg, &fb);
                }
                CGContextSaveGState(ctx);
                CGContextTranslateCTM(ctx, 0, ph);
                CGContextScaleCTM(ctx, (CGFloat)pw / vb_w, -(CGFloat)ph / vb_h);
                CGContextSetRGBFillColor(ctx, fr, fg, fb, 1.0);
                CGMutablePathRef mp = CGPathCreateMutable();
                svg_append_d(mp, d_attr);
                CGContextAddPath(ctx, mp);
                CGContextEOFillPath(ctx);
                CGPathRelease(mp);
                CGContextRestoreGState(ctx);
            }
            free(d_attr);
            free(ptag);
        }
        pp = pe + 1;
    }

    // Render <text>Label</text> centered cleanly with CoreText (e.g. placehold.co!)
    const char *tp = strstr(svg_tag, "<text");
    if (tp) {
        const char *te = strchr(tp, '>');
        const char *tc = te ? strstr(te, "</text>") : NULL;
        if (te && tc && tc > te + 1) {
            CGFloat tr = 0.19, tg = 0.19, tb = 0.19;
            if (extract_xml_attr(tp, "fill", buf, sizeof(buf))) {
                parse_svg_hex_color(buf, &tr, &tg, &tb);
            }
            NSString *label = [[NSString alloc] initWithBytes:(te + 1) length:(NSUInteger)(tc - (te + 1)) encoding:NSUTF8StringEncoding];
            if (label && label.length > 0) {
                CGFloat fsz = fmax(12.0, fmin((CGFloat)ph * 0.42, 28.0));
                CTFontRef font = get_cached_ct_font((float)fsz, 1);
                CGColorRef cgcol = CGColorCreateGenericRGB(tr, tg, tb, 1.0);
                NSDictionary *attrs = @{
                    (__bridge NSString *)kCTFontAttributeName: (__bridge id)font,
                    (__bridge NSString *)kCTForegroundColorAttributeName: (__bridge id)cgcol,
                };
                NSAttributedString *as = [[NSAttributedString alloc] initWithString:label attributes:attrs];
                CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
                CGFloat ascent = 0, descent = 0, leading = 0;
                double lw = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
                CGFloat tx = ((CGFloat)pw - (CGFloat)lw) * 0.5;
                CGFloat ty = ((CGFloat)ph - (ascent + descent)) * 0.5 + descent;
                CGContextSetTextMatrix(ctx, CGAffineTransformIdentity);
                CGContextSetTextPosition(ctx, tx, ty);
                CTLineDraw(line, ctx);
                CFRelease(line);
                CGColorRelease(cgcol);
            }
        }
    }

    CGContextRelease(ctx);
    [g_img_tex replaceRegion:MTLRegionMake2D((NSUInteger)g_img_atlas_x, (NSUInteger)g_img_atlas_y, (NSUInteger)pw, (NSUInteger)ph)
                 mipmapLevel:0
                   withBytes:rgba
                 bytesPerRow:(NSUInteger)(pw * 4)];
    free(rgba);

    g_img_cache[slot_idx].nat_w = (float)vb_w;
    g_img_cache[slot_idx].nat_h = (float)vb_h;
    g_img_cache[slot_idx].u0 = (float)g_img_atlas_x / (float)IMG_ATLAS_SIZE;
    g_img_cache[slot_idx].v0 = (float)g_img_atlas_y / (float)IMG_ATLAS_SIZE;
    g_img_cache[slot_idx].u1 = (float)(g_img_atlas_x + pw) / (float)IMG_ATLAS_SIZE;
    g_img_cache[slot_idx].v1 = (float)(g_img_atlas_y + ph) / (float)IMG_ATLAS_SIZE;
    g_img_cache[slot_idx].state = 2;

    g_img_atlas_x += pw + 2;
    if (ph > g_img_atlas_row_h) g_img_atlas_row_h = ph;
    return true;
}

typedef struct { uint8_t *rgba; int32_t pw, ph; float nat_w, nat_h; } DecodedImage;

static bool data_is_svg(NSData *data) {
    const uint8_t *b = (const uint8_t *)data.bytes;
    return data.length > 8 && (b[0] == '<' || (b[0] == ' ' && b[1] == '<'));
}

// Any thread: a screenshot takes 10 to 170 ms to decode and scale, which must not hold up a frame.
static DecodedImage decode_image(NSData *data) {
    DecodedImage out = {0};
    if (!data || data.length == 0) return out;
    NSImage *img = [[NSImage alloc] initWithData:data];
    if (!img || img.size.width <= 0 || img.size.height <= 0) return out;
    CGFloat nat_w = img.size.width;
    CGFloat nat_h = img.size.height;
    CGFloat max_w = 512.0, max_h = 384.0;
    CGFloat sc = 1.0;
    if (nat_w > max_w) sc = fmin(sc, max_w / nat_w);
    if (nat_h > max_h) sc = fmin(sc, max_h / nat_h);
    int32_t pw = (int32_t)fmax(16.0, round(nat_w * sc));
    int32_t ph = (int32_t)fmax(16.0, round(nat_h * sc));

    uint8_t *rgba = calloc((size_t)(pw * ph * 4), 1);
    if (!rgba) return out;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        rgba, (size_t)pw, (size_t)ph, 8, (size_t)(pw * 4),
        cs, (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big)
    );
    CGColorSpaceRelease(cs);
    if (ctx) {
        NSRect rect = NSMakeRect(0, 0, pw, ph);
        CGImageRef cg = [img CGImageForProposedRect:&rect context:nil hints:nil];
        if (cg) {
            CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
            CGContextDrawImage(ctx, CGRectMake(0, 0, pw, ph), cg);
        }
        CGContextRelease(ctx);
    }
    return (DecodedImage){ rgba, pw, ph, (float)nat_w, (float)nat_h };
}

// Main thread: puts a decoded image (or an SVG's data) in the atlas and takes its pixels.
static void upload_decoded_image_to_slot(int slot_idx, NSData *svg, DecodedImage im) {
    ensure_img_atlas();
    if (svg && g_img_tex && try_upload_svg_to_slot(slot_idx, svg)) { free(im.rgba); return; }
    if (!im.rgba && svg) im = decode_image(svg);
    if (!im.rgba || !g_img_tex) {
        free(im.rgba);
        g_img_cache[slot_idx].state = -1;
        return;
    }
    int32_t pw = im.pw, ph = im.ph;
    float nat_w = im.nat_w, nat_h = im.nat_h;
    uint8_t *rgba = im.rgba;
    if (g_img_atlas_x + pw + 2 >= IMG_ATLAS_SIZE) {
        g_img_atlas_x = 1;
        g_img_atlas_y += g_img_atlas_row_h + 2;
        g_img_atlas_row_h = 0;
    }
    if (g_img_atlas_y + ph + 2 >= IMG_ATLAS_SIZE) {
        // Simple atlas wrap reset if completely full
        g_img_atlas_x = 1;
        g_img_atlas_y = 1;
        g_img_atlas_row_h = 0;
    }

    [g_img_tex replaceRegion:MTLRegionMake2D((NSUInteger)g_img_atlas_x, (NSUInteger)g_img_atlas_y, (NSUInteger)pw, (NSUInteger)ph)
                 mipmapLevel:0
                   withBytes:rgba
                 bytesPerRow:(NSUInteger)(pw * 4)];
    free(rgba);

    g_img_cache[slot_idx].nat_w = (float)nat_w;
    g_img_cache[slot_idx].nat_h = (float)nat_h;
    g_img_cache[slot_idx].u0 = (float)g_img_atlas_x / (float)IMG_ATLAS_SIZE;
    g_img_cache[slot_idx].v0 = (float)g_img_atlas_y / (float)IMG_ATLAS_SIZE;
    g_img_cache[slot_idx].u1 = (float)(g_img_atlas_x + pw) / (float)IMG_ATLAS_SIZE;
    g_img_cache[slot_idx].v1 = (float)(g_img_atlas_y + ph) / (float)IMG_ATLAS_SIZE;
    g_img_cache[slot_idx].state = 2;

    g_img_atlas_x += pw + 2;
    if (ph > g_img_atlas_row_h) g_img_atlas_row_h = ph;
}

int32_t diri_os_image_slot(
    const char *url,
    float *out_w,
    float *out_h,
    float *out_u0,
    float *out_v0,
    float *out_u1,
    float *out_v1
) {
    if (!url || !url[0] || !g_device) return -1;
    int free_slot = -1;
    for (int i = 0; i < MAX_CACHED_IMAGES; i++) {
        if (g_img_cache[i].state != 0 && strcmp(g_img_cache[i].url, url) == 0) {
            if (g_img_cache[i].state == 2) {
                if (out_w) *out_w = g_img_cache[i].nat_w;
                if (out_h) *out_h = g_img_cache[i].nat_h;
                if (out_u0) *out_u0 = g_img_cache[i].u0;
                if (out_v0) *out_v0 = g_img_cache[i].v0;
                if (out_u1) *out_u1 = g_img_cache[i].u1;
                if (out_v1) *out_v1 = g_img_cache[i].v1;
                return 1;
            }
            return (g_img_cache[i].state == 1) ? 0 : -1;
        }
        if (g_img_cache[i].state == 0 && free_slot < 0) free_slot = i;
    }
    if (free_slot < 0) return -1;

    strncpy(g_img_cache[free_slot].url, url, sizeof(g_img_cache[free_slot].url) - 1);
    g_img_cache[free_slot].url[sizeof(g_img_cache[free_slot].url) - 1] = '\0';
    g_img_cache[free_slot].state = 1; // loading

    NSString *url_str = [NSString stringWithUTF8String:url];
    if (!url_str) { g_img_cache[free_slot].state = -1; return -1; }

    int slot = free_slot;
    if ([url_str hasPrefix:@"http://"] || [url_str hasPrefix:@"https://"]) {
        NSURL *nsurl = [NSURL URLWithString:url_str];
        if (!nsurl) { g_img_cache[slot].state = -1; return -1; }
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:nsurl
                                                           cachePolicy:NSURLRequestUseProtocolCachePolicy
                                                       timeoutInterval:6.0];
        [req setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Diri/2.0" forHTTPHeaderField:@"User-Agent"];
        [req setValue:@"image/png,image/jpeg,image/webp,image/gif,image/svg+xml,*/*;q=0.8" forHTTPHeaderField:@"Accept"];
        NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            (void)resp;
            bool svg = !err && data_is_svg(data);
            DecodedImage im = svg || err ? (DecodedImage){0} : decode_image(data);
            dispatch_async(dispatch_get_main_queue(), ^{
                upload_decoded_image_to_slot(slot, svg ? data : nil, im);
                DiriMetalView *v = g_active_view;
                if (v) [v requestDataFrame]; // several images finish together: one frame
            });
        }];
        [task resume];
        return 0;
    } else {
        NSString *fpath = [url_str hasPrefix:@"file://"] ? [[NSURL URLWithString:url_str] path] : url_str;
        if (g_headless_images_inline) {
            // Headless renders have no main run loop to finish an async load: decode inline.
            NSData *data = fpath ? [NSData dataWithContentsOfFile:fpath] : nil;
            bool svg = data_is_svg(data);
            upload_decoded_image_to_slot(slot, svg ? data : nil, svg ? (DecodedImage){0} : decode_image(data));
            return diri_os_image_slot(url, out_w, out_h, out_u0, out_v0, out_u1, out_v1);
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSData *data = fpath ? [NSData dataWithContentsOfFile:fpath] : nil;
            bool svg = data_is_svg(data);
            DecodedImage im = svg ? (DecodedImage){0} : decode_image(data);
            dispatch_async(dispatch_get_main_queue(), ^{
                upload_decoded_image_to_slot(slot, svg ? data : nil, im);
                DiriMetalView *v = g_active_view;
                if (v) [v requestDataFrame]; // several images finish together: one frame
            });
        });
        return 0;
    }
}

// ── Window Frame Persistence (~/.diri-odin/window.json) & Screen Clamping ───

DiriScreenRect diri_clamp_window_frame(
    DiriScreenRect desired,
    const DiriScreenRect *screens,
    int32_t screen_count,
    float min_w,
    float min_h
) {
    DiriScreenRect out = desired;
    if (!isfinite(out.w) || out.w < min_w) out.w = min_w;
    if (!isfinite(out.h) || out.h < min_h) out.h = min_h;
    if (!isfinite(out.x)) out.x = 0.0f;
    if (!isfinite(out.y)) out.y = 0.0f;
    if (!screens || screen_count <= 0) return out;

    int32_t best_idx = -1;
    double best_area = 0.0;
    for (int32_t i = 0; i < screen_count; i++) {
        DiriScreenRect s = screens[i];
        if (s.w <= 0.0f || s.h <= 0.0f) continue;
        float ix0 = fmaxf(out.x, s.x);
        float iy0 = fmaxf(out.y, s.y);
        float ix1 = fminf(out.x + out.w, s.x + s.w);
        float iy1 = fminf(out.y + out.h, s.y + s.h);
        if (ix1 > ix0 && iy1 > iy0) {
            double area = (double)(ix1 - ix0) * (double)(iy1 - iy0);
            if (area > best_area) {
                best_area = area;
                best_idx = i;
            }
        }
    }

    if (best_idx < 0) {
        // Off-screen (e.g. unplugged external monitor): center safely on primary screen[0]!
        DiriScreenRect s = screens[0];
        if (s.w > 0.0f && out.w > s.w) out.w = s.w;
        if (s.h > 0.0f && out.h > s.h) out.h = s.h;
        out.x = floorf(s.x + (s.w - out.w) * 0.5f);
        out.y = floorf(s.y + (s.h - out.h) * 0.5f);
        return out;
    }

    DiriScreenRect target = screens[best_idx];
    if (out.w > target.w) out.w = target.w;
    if (out.h > target.h) out.h = target.h;
    if (out.x < target.x) out.x = target.x;
    if (out.y < target.y) out.y = target.y;
    if (out.x + out.w > target.x + target.w) out.x = target.x + target.w - out.w;
    if (out.y + out.h > target.y + target.h) out.y = target.y + target.h - out.h;
    out.x = floorf(out.x);
    out.y = floorf(out.y);
    out.w = floorf(out.w);
    out.h = floorf(out.h);
    return out;
}

static bool extract_json_float(const char *json, const char *key, float *out_val) {
    if (!json || !key || !out_val) return false;
    char pat[64];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *p = strstr(json, pat);
    if (!p) return false;
    p += strlen(pat);
    while (*p == ' ' || *p == '\t' || *p == ':') p++;
    char *end = NULL;
    double v = strtod(p, &end);
    if (end == p || !isfinite(v)) return false;
    *out_val = (float)v;
    return true;
}

static bool extract_json_bool(const char *json, const char *key, bool fallback) {
    if (!json || !key) return fallback;
    char pat[64];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *p = strstr(json, pat);
    if (!p) return fallback;
    p += strlen(pat);
    while (*p == ' ' || *p == '\t' || *p == ':') p++;
    if (strncmp(p, "true", 4) == 0) return true;
    if (strncmp(p, "false", 5) == 0) return false;
    return fallback;
}

bool diri_parse_window_frame_json(
    const char *json,
    DiriScreenRect *out_rect,
    bool *out_zoomed,
    bool *out_fullscreen
) {
    if (!json || !out_rect) return false;
    DiriScreenRect r = {0};
    if (!extract_json_float(json, "x", &r.x)) return false;
    if (!extract_json_float(json, "y", &r.y)) return false;
    if (!extract_json_float(json, "w", &r.w)) return false;
    if (!extract_json_float(json, "h", &r.h)) return false;
    if (r.w < 200.0f || r.h < 200.0f || r.w > 16384.0f || r.h > 16384.0f) return false;
    *out_rect = r;
    if (out_zoomed) *out_zoomed = extract_json_bool(json, "zoomed", false);
    if (out_fullscreen) *out_fullscreen = extract_json_bool(json, "fullscreen", false);
    return true;
}

int32_t diri_format_window_frame_json(
    DiriScreenRect rect,
    bool zoomed,
    bool fullscreen,
    char *out_buf,
    int32_t cap
) {
    if (!out_buf || cap <= 1) return 0;
    int n = snprintf(
        out_buf, (size_t)cap,
        "{\"x\":%.0f,\"y\":%.0f,\"w\":%.0f,\"h\":%.0f,\"zoomed\":%s,\"fullscreen\":%s}\n",
        (double)roundf(rect.x), (double)roundf(rect.y),
        (double)roundf(rect.w), (double)roundf(rect.h),
        zoomed ? "true" : "false",
        fullscreen ? "true" : "false"
    );
    if (n < 0) return 0;
    if (n >= cap) return cap - 1;
    return (int32_t)n;
}

static bool get_window_json_path(char *dir_buf, size_t dir_cap, char *file_buf, size_t file_cap) {
    const char *home = getenv("HOME");
    if (!home || !home[0]) return false;
    snprintf(dir_buf, dir_cap, "%s/.diri-odin", home);
    snprintf(file_buf, file_cap, "%s/.diri-odin/window.json", home);
    return true;
}

static float g_cached_titlebar_cy = 26.0f;
static float g_cached_traffic_right = -1.0f; // view pt; -1 = unknown (headless), 0 = hidden (full screen)
static bool g_in_fullscreen = false;
static DiriScreenRect g_normal_frame = {0, 0, 1080, 720};
static bool g_has_normal_frame = false;
static uint64_t g_save_frame_gen = 0;

float diri_os_window_corner(void) {
    if (g_main_window && (g_main_window.styleMask & NSWindowStyleMaskFullScreen)) return 0.0f;
    float r = 10.0f;
    if (@available(macOS 26.0, *)) r = 16.0f;
    return r / g_ui_zoom;
}

static void save_window_frame_now(NSWindow *win) {
    if (!win || g_bench_startup) return;
    bool is_fs = g_in_fullscreen || ((win.styleMask & NSWindowStyleMaskFullScreen) != 0);
    if (!is_fs) {
        NSRect f = win.frame;
        if (f.size.width >= 200 && f.size.height >= 200) {
            g_normal_frame = (DiriScreenRect){
                (float)f.origin.x, (float)f.origin.y, (float)f.size.width, (float)f.size.height
            };
            g_has_normal_frame = true;
        }
    }
    if (!g_has_normal_frame) return;

    char dir_path[512], file_path[512];
    if (!get_window_json_path(dir_path, sizeof(dir_path), file_path, sizeof(file_path))) return;
    diri_posix_mkdir_0700(dir_path);

    char json_buf[256];
    int32_t n = diri_format_window_frame_json(g_normal_frame, win.isZoomed ? true : false, is_fs, json_buf, (int32_t)sizeof(json_buf));
    if (n > 0) {
        diri_atomic_write_file(file_path, (const uint8_t *)json_buf, n);
    }
}

static void schedule_save_window_frame(NSWindow *win) {
    if (!win || g_bench_startup) return;
    bool is_fs = g_in_fullscreen || ((win.styleMask & NSWindowStyleMaskFullScreen) != 0);
    if (!is_fs) {
        NSRect f = win.frame;
        if (f.size.width >= 200 && f.size.height >= 200) {
            g_normal_frame = (DiriScreenRect){
                (float)f.origin.x, (float)f.origin.y, (float)f.size.width, (float)f.size.height
            };
            g_has_normal_frame = true;
        }
    }
    uint64_t gen = ++g_save_frame_gen;
    __weak NSWindow *weakWin = win;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(180 * 1000000LL)), dispatch_get_main_queue(), ^{
        if (gen != g_save_frame_gen) return;
        NSWindow *w = weakWin;
        if (w) save_window_frame_now(w);
    });
}

static bool load_saved_window_frame(DiriScreenRect *out_rect, bool *out_zoomed, bool *out_fullscreen) {
    char dir_path[512], file_path[512];
    if (!get_window_json_path(dir_path, sizeof(dir_path), file_path, sizeof(file_path))) return false;
    FILE *fp = fopen(file_path, "rb");
    if (!fp) return false;
    char buf[512];
    size_t nr = fread(buf, 1, sizeof(buf) - 1, fp);
    fclose(fp);
    if (nr == 0) return false;
    buf[nr] = '\0';
    return diri_parse_window_frame_json(buf, out_rect, out_zoomed, out_fullscreen);
}

static DiriScreenRect clamp_frame_to_active_screens(DiriScreenRect desired) {
    NSArray<NSScreen *> *ns_screens = [NSScreen screens];
    if (!ns_screens || ns_screens.count == 0) return desired;

    DiriScreenRect rects[16];
    int32_t count = 0;
    NSScreen *main_sc = [NSScreen mainScreen];
    if (main_sc) {
        NSRect vf = main_sc.visibleFrame;
        rects[count++] = (DiriScreenRect){ (float)vf.origin.x, (float)vf.origin.y, (float)vf.size.width, (float)vf.size.height };
    }
    for (NSScreen *sc in ns_screens) {
        if (sc == main_sc) continue;
        if (count >= 16) break;
        NSRect vf = sc.visibleFrame;
        rects[count++] = (DiriScreenRect){ (float)vf.origin.x, (float)vf.origin.y, (float)vf.size.width, (float)vf.size.height };
    }
    return diri_clamp_window_frame(desired, rects, count, 640.0f, 420.0f);
}

// Position native macOS traffic lights cleanly centered at y = 26.0pt (matching sheet.y=8 + hdr_h=36!)
static void position_traffic_lights(NSWindow *win) {
    if (!win) return;
    if (g_in_fullscreen || ((win.styleMask & NSWindowStyleMaskFullScreen) != 0)) {
        // In macOS full-screen, traffic lights live in the system auto-hiding menu bar; keep header baseline crisp!
        g_cached_titlebar_cy = 26.0f;
        g_cached_traffic_right = 0.0f;
        return;
    }
    NSButton *close_b = [win standardWindowButton:NSWindowCloseButton];
    NSButton *mini_b  = [win standardWindowButton:NSWindowMiniaturizeButton];
    NSButton *zoom_b  = [win standardWindowButton:NSWindowZoomButton];
    if (!close_b || !close_b.superview) return;
    NSView *sv = close_b.superview;
    // Place buttons cleanly at zoomed toolbar baseline (26pt * g_ui_zoom, clamped for crisp native chrome!)
    CGFloat win_h = win.frame.size.height;
    CGFloat target_top = 26.0 * (CGFloat)g_ui_zoom;
    if (target_top < 20.0) target_top = 20.0;
    if (target_top > 38.0) target_top = 38.0;
    CGFloat target_win_cy = win_h - target_top;
    NSPoint local_pt = [sv convertPoint:NSMakePoint(0, target_win_cy) fromView:nil];
    NSButton *btns[3] = { close_b, mini_b, zoom_b };
    CGFloat xs[3] = { 16.0, 36.0, 56.0 };
    for (int i = 0; i < 3; i++) {
        if (!btns[i]) continue;
        NSRect f = btns[i].frame;
        f.origin.x = xs[i];
        f.origin.y = round(local_pt.y - f.size.height * 0.5);
        [btns[i] setFrameOrigin:f.origin];
    }
    DiriMetalView *v = g_active_view;
    if (v) {
        NSRect r = [v convertRect:close_b.frame fromView:close_b.superview];
        float cy = (float)(r.origin.y + r.size.height * 0.5);
        if (cy >= 16.0f && cy <= 44.0f) g_cached_titlebar_cy = cy;
        NSButton *last_b = zoom_b ? zoom_b : (mini_b ? mini_b : close_b);
        NSRect lr = [v convertRect:last_b.frame fromView:last_b.superview];
        float right = (float)(lr.origin.x + lr.size.width);
        if (right > 0.0f && right < 200.0f) g_cached_traffic_right = right;
    }
}

static __weak NSView *g_focus_back;

void diri_os_focus_take(void) {
    DiriMetalView *v = g_active_view;
    if (!v || !v.window) return;
    NSResponder *fr = v.window.firstResponder;
    if (fr == v) return;
    g_focus_back = [fr isKindOfClass:[NSView class]] ? (NSView *)fr : nil;
    [v.window makeFirstResponder:v];
}

void diri_os_focus_return(void) {
    NSView *back = g_focus_back;
    g_focus_back = nil;
    DiriMetalView *v = g_active_view;
    if (back && v && back.window == v.window && v.window.firstResponder == v && !back.hiddenOrHasHiddenAncestor)
        [back.window makeFirstResponder:back];
}

static void show_and_focus_main_window(void) {
    if (!g_main_window) return;
    if (g_main_window.isMiniaturized) {
        [g_main_window deminiaturize:nil];
    }
    [g_main_window makeKeyAndOrderFront:nil];
    position_traffic_lights(g_main_window);
    DiriMetalView *v = g_active_view;
    if (v) {
        [g_main_window makeFirstResponder:v];
        [v renderNow:now_ms()];
    }
    [NSApp activateIgnoringOtherApps:YES];
}

@interface DiriAppDelegate : NSObject <NSApplicationDelegate>
- (void)menuDispatchKey:(NSMenuItem *)sender;
- (void)menuCenterWindow:(id)sender;
- (void)menuCheckForUpdates:(id)sender;
@end

@implementation DiriAppDelegate

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return NO;
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    (void)sender;
    if (!flag || !g_main_window.isVisible || g_main_window.isMiniaturized) {
        show_and_focus_main_window();
    } else if (g_main_window) {
        [g_main_window makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
    }
    return YES;
}

// ssh and man page links, shell scripts (open_handler.odin). Only the com.dirijor.diri build
// declares them in its Info.plist.
- (void)application:(NSApplication *)app openURLs:(NSArray<NSURL *> *)urls {
    (void)app;
    diri_os_queue_open_urls(urls);
    if (g_main_window && !g_main_window.isVisible) show_and_focus_main_window();
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    (void)notification;
    // Pre-warm one Metal frame asynchronously on app reactivation so immediate scrolling never stalls!
    DiriMetalView *v = g_active_view;
    if (v) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [v renderNow:now_ms()];
        });
    }
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    if (g_main_window) {
        save_window_frame_now(g_main_window);
    }
    if (g_will_quit_fn) g_will_quit_fn(NULL);
}

- (void)menuDispatchKey:(NSMenuItem *)sender {
    NSInteger tag = sender.tag;
    int32_t key = (int32_t)(tag & 0xFFFF);
    uint32_t mods = (uint32_t)((tag >> 16) & 0xFFFF);
    if (key == DIRI_KEY_W && (!g_main_window || !g_main_window.isVisible)) {
        return;
    }
    if (g_main_window && (!g_main_window.isVisible || g_main_window.isMiniaturized)) {
        show_and_focus_main_window();
    }
    DiriMetalView *v = g_active_view;
    if (v) {
        [v dispatchSyntheticKey:key mods:mods];
    }
}

- (void)menuCenterWindow:(id)sender {
    (void)sender;
    if (!g_main_window) return;
    if (!g_main_window.isVisible || g_main_window.isMiniaturized) {
        show_and_focus_main_window();
    }
    if (!g_in_fullscreen && ((g_main_window.styleMask & NSWindowStyleMaskFullScreen) == 0)) {
        [g_main_window center];
        position_traffic_lights(g_main_window);
        save_window_frame_now(g_main_window);
    }
}

- (void)menuCheckForUpdates:(id)sender {
    (void)sender;
    if (diri_os_updater_staged(NULL, 0) > 0) {
        diri_os_updater_menu_restart();
        return;
    }
    diri_os_updater_menu_check(); // Settings > About says what it finds
    if (g_main_window && (!g_main_window.isVisible || g_main_window.isMiniaturized)) show_and_focus_main_window();
}

- (BOOL)validateMenuItem:(NSMenuItem *)menuItem {
    if (menuItem.action == @selector(menuCheckForUpdates:)) {
        bool staged = diri_os_updater_staged(NULL, 0) > 0;
        menuItem.title = staged ? @"Restart to Update" : @"Check for Updates…";
    }
    return YES;
}

@end

static DiriAppDelegate *g_app_delegate = nil;

static NSMenuItem *add_key_menu_item(
    NSMenu *menu,
    NSString *title,
    NSString *key_equiv,
    NSEventModifierFlags mod_mask,
    int32_t diri_key,
    uint32_t diri_mods
) {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title
                                                  action:@selector(menuDispatchKey:)
                                           keyEquivalent:key_equiv];
    item.target = g_app_delegate;
    item.keyEquivalentModifierMask = mod_mask;
    item.tag = ((NSInteger)(diri_mods & 0xFFFF) << 16) | (NSInteger)(diri_key & 0xFFFF);
    [menu addItem:item];
    return item;
}

static void setup_menu(NSString *app_name) {
    NSMenu *bar = [[NSMenu alloc] init];

    // 1. Diri (Application Menu)
    NSMenuItem *app_item = [[NSMenuItem alloc] init];
    [bar addItem:app_item];
    NSMenu *app_menu = [[NSMenu alloc] initWithTitle:app_name];
    [app_menu addItemWithTitle:[NSString stringWithFormat:@"About %@", app_name]
                        action:@selector(orderFrontStandardAboutPanel:)
                 keyEquivalent:@""];
    NSMenuItem *update_item = [[NSMenuItem alloc] initWithTitle:@"Check for Updates…"
                                                         action:@selector(menuCheckForUpdates:)
                                                  keyEquivalent:@""];
    update_item.target = g_app_delegate;
    [app_menu addItem:update_item];
    [app_menu addItem:[NSMenuItem separatorItem]];
    add_key_menu_item(app_menu, @"Settings…", @",", NSEventModifierFlagCommand, DIRI_KEY_COMMA, 8);
    [app_menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *services_item = [[NSMenuItem alloc] initWithTitle:@"Services" action:nil keyEquivalent:@""];
    NSMenu *services_menu = [[NSMenu alloc] initWithTitle:@"Services"];
    services_item.submenu = services_menu;
    [app_menu addItem:services_item];
    [NSApp setServicesMenu:services_menu];

    [app_menu addItem:[NSMenuItem separatorItem]];
    [app_menu addItemWithTitle:[NSString stringWithFormat:@"Hide %@", app_name]
                        action:@selector(hide:)
                 keyEquivalent:@"h"];
    NSMenuItem *hide_others = [app_menu addItemWithTitle:@"Hide Others"
                                                  action:@selector(hideOtherApplications:)
                                           keyEquivalent:@"h"];
    hide_others.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    [app_menu addItemWithTitle:@"Show All"
                        action:@selector(unhideAllApplications:)
                 keyEquivalent:@""];
    [app_menu addItem:[NSMenuItem separatorItem]];
    [app_menu addItemWithTitle:[NSString stringWithFormat:@"Quit %@", app_name]
                        action:@selector(terminate:)
                 keyEquivalent:@"q"];
    [app_item setSubmenu:app_menu];

    // 2. File Menu
    NSMenuItem *file_item = [[NSMenuItem alloc] init];
    [bar addItem:file_item];
    NSMenu *file_menu = [[NSMenu alloc] initWithTitle:@"File"];
    add_key_menu_item(file_menu, @"New Tab", @"t", NSEventModifierFlagCommand, DIRI_KEY_T, 8);
    add_key_menu_item(file_menu, @"Split Right", @"d", NSEventModifierFlagCommand, DIRI_KEY_D, 8);
    add_key_menu_item(file_menu, @"Split Down", @"d",
                      NSEventModifierFlagCommand | NSEventModifierFlagShift, DIRI_KEY_D, 8 | 1);
    add_key_menu_item(file_menu, @"New Launchpad", @"n", NSEventModifierFlagCommand, DIRI_KEY_N, 8);
    add_key_menu_item(file_menu, @"New Terminal", @"j", NSEventModifierFlagCommand, DIRI_KEY_J, 8);
    [file_menu addItem:[NSMenuItem separatorItem]];
    add_key_menu_item(file_menu, @"Rename Session", @"r", NSEventModifierFlagCommand, DIRI_KEY_R, 8);
    add_key_menu_item(file_menu, @"Close Tab", @"w", NSEventModifierFlagCommand, DIRI_KEY_W, 8);
    add_key_menu_item(file_menu, @"Reopen Closed Tab", @"t",
                      NSEventModifierFlagCommand | NSEventModifierFlagShift, DIRI_KEY_T, 8 | 1);
    [file_menu addItem:[NSMenuItem separatorItem]];
    add_key_menu_item(file_menu, @"Command Palette…", @"k", NSEventModifierFlagCommand, DIRI_KEY_K, 8);
    add_key_menu_item(file_menu, @"Open Folder…", @"p", NSEventModifierFlagCommand, DIRI_KEY_P, 8);
    [file_item setSubmenu:file_menu];

    // 3. Edit Menu (Responder chain: target=nil so NSOpenPanel & native dialogs also work!)
    NSMenuItem *edit_item = [[NSMenuItem alloc] init];
    [bar addItem:edit_item];
    NSMenu *edit_menu = [[NSMenu alloc] initWithTitle:@"Edit"];
    NSMenuItem *undo_it = [edit_menu addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
    undo_it.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    NSMenuItem *redo_it = [edit_menu addItemWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"z"];
    redo_it.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    [edit_menu addItem:[NSMenuItem separatorItem]];
    [edit_menu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [edit_menu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [edit_menu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [edit_menu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    [edit_item setSubmenu:edit_menu];

    // 4. View Menu
    NSMenuItem *view_item = [[NSMenuItem alloc] init];
    [bar addItem:view_item];
    NSMenu *view_menu = [[NSMenu alloc] initWithTitle:@"View"];
    add_key_menu_item(view_menu, @"Toggle Sidebar", @"b", NSEventModifierFlagCommand, DIRI_KEY_B, 8);
    add_key_menu_item(view_menu, @"Move Sidebar Left/Right", @"\\", NSEventModifierFlagCommand, DIRI_KEY_BACKSLASH, 8);
    add_key_menu_item(view_menu, @"Toggle Appearance", @"l",
                      NSEventModifierFlagCommand | NSEventModifierFlagShift, DIRI_KEY_L, 8 | 1);
    [view_menu addItem:[NSMenuItem separatorItem]];
    add_key_menu_item(view_menu, @"Zoom In", @"+", NSEventModifierFlagCommand, DIRI_KEY_EQUAL, 8);
    add_key_menu_item(view_menu, @"Zoom Out", @"-", NSEventModifierFlagCommand, DIRI_KEY_MINUS, 8);
    add_key_menu_item(view_menu, @"Actual Size", @"0", NSEventModifierFlagCommand, DIRI_KEY_0, 8);
    [view_menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *fs_item = [view_menu addItemWithTitle:@"Enter Full Screen"
                                               action:@selector(toggleFullScreen:)
                                        keyEquivalent:@"f"];
    fs_item.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagControl;
    [view_item setSubmenu:view_menu];

    // 5. Window Menu
    NSMenuItem *win_item = [[NSMenuItem alloc] init];
    [bar addItem:win_item];
    NSMenu *win_menu = [[NSMenu alloc] initWithTitle:@"Window"];
    [win_menu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [win_menu addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
    NSMenuItem *center_item = [[NSMenuItem alloc] initWithTitle:@"Center Window"
                                                         action:@selector(menuCenterWindow:)
                                                  keyEquivalent:@""];
    center_item.target = g_app_delegate;
    [win_menu addItem:center_item];
    [win_menu addItem:[NSMenuItem separatorItem]];
    [win_menu addItemWithTitle:@"Bring All to Front" action:@selector(arrangeInFront:) keyEquivalent:@""];
    [win_item setSubmenu:win_menu];
    [NSApp setWindowsMenu:win_menu];

    // 6. Help Menu
    NSMenuItem *help_item = [[NSMenuItem alloc] init];
    [bar addItem:help_item];
    NSMenu *help_menu = [[NSMenu alloc] initWithTitle:@"Help"];
    add_key_menu_item(help_menu, @"Welcome to Diri", @"", 0, DIRI_KEY_MENU_WELCOME, 0);
    add_key_menu_item(help_menu, @"Keyboard Shortcuts", @"/", NSEventModifierFlagCommand, DIRI_KEY_SLASH, 8);
    [help_item setSubmenu:help_menu];
    [NSApp setHelpMenu:help_menu];

    [NSApp setMainMenu:bar];
}

@interface DiriWindowDelegate : NSObject <NSWindowDelegate>
@end

@implementation DiriWindowDelegate
- (void)windowDidMove:(NSNotification *)n {
    schedule_save_window_frame((NSWindow *)n.object);
}
- (void)windowDidResize:(NSNotification *)n {
    NSWindow *w = (NSWindow *)n.object;
    position_traffic_lights(w);
    schedule_save_window_frame(w);
}
- (void)windowDidEndLiveResize:(NSNotification *)n {
    NSWindow *w = (NSWindow *)n.object;
    position_traffic_lights(w);
    save_window_frame_now(w);
}
- (void)windowWillClose:(NSNotification *)n {
    diri_os_wave_drop();
    save_window_frame_now((NSWindow *)n.object);
}
- (void)windowDidBecomeKey:(NSNotification *)n {
    position_traffic_lights((NSWindow *)n.object);
    diri_os_request_render(); // caret blink restarts / shows
}
- (void)windowDidResignKey:(NSNotification *)n {
    (void)n;
    diri_os_request_render(); // carets hide while another window is key
}
- (void)windowDidChangeBackingProperties:(NSNotification *)n {
    (void)n;
    diri_os_request_render(); // another pixel scale: the next frame redraws the text for it
}
- (void)windowDidChangeScreen:(NSNotification *)n {
    NSWindow *w = (NSWindow *)n.object;
    position_traffic_lights(w);
    schedule_save_window_frame(w);
}
- (void)windowWillEnterFullScreen:(NSNotification *)n {
    NSWindow *w = (NSWindow *)n.object;
    save_window_frame_now(w);
    g_in_fullscreen = true;
}
- (void)windowDidEnterFullScreen:(NSNotification *)n {
    NSWindow *w = (NSWindow *)n.object;
    g_in_fullscreen = true;
    position_traffic_lights(w);
    save_window_frame_now(w);
    DiriMetalView *v = g_active_view;
    if (v) [v renderNow:now_ms()];
}
- (void)windowWillExitFullScreen:(NSNotification *)n {
    (void)n;
    g_in_fullscreen = false;
}
- (void)windowDidExitFullScreen:(NSNotification *)n {
    NSWindow *w = (NSWindow *)n.object;
    g_in_fullscreen = false;
    position_traffic_lights(w);
    save_window_frame_now(w);
    DiriMetalView *v = g_active_view;
    if (v) [v renderNow:now_ms()];
}
@end

static DiriWindowDelegate *g_win_delegate = nil;

float diri_os_titlebar_center_y(void) {
    return g_cached_titlebar_cy / g_ui_zoom;
}

// Right edge of the traffic-light buttons in logical (zoomed) points. -1 = unknown, 0 = hidden.
float diri_os_traffic_lights_right(void) {
    if (g_cached_traffic_right <= 0.0f) return g_cached_traffic_right;
    return g_cached_traffic_right / g_ui_zoom;
}

void diri_os_set_ui_zoom(float zoom) {
    if (zoom < 0.70f) zoom = 0.70f;
    if (zoom > 1.60f) zoom = 1.60f;
    if (fabsf(zoom - g_target_ui_zoom) < 0.001f) return;
    g_target_ui_zoom = zoom;
    if (!g_active_view) {
        g_ui_zoom = zoom;
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        DiriMetalView *v = g_active_view;
        if (v) [v renderNow:now_ms()];
    });
}

float diri_os_get_ui_zoom(void) {
    return g_target_ui_zoom;
}

int64_t diri_os_local_day_start_unix(void) {
    time_t now = time(NULL);
    struct tm lt;
    if (!localtime_r(&now, &lt)) {
        return (int64_t)((now / 86400) * 86400);
    }
    lt.tm_hour = 0;
    lt.tm_min = 0;
    lt.tm_sec = 0;
    lt.tm_isdst = -1;
    time_t midnight = mktime(&lt);
    if (midnight <= 0) {
        return (int64_t)((now / 86400) * 86400);
    }
    return (int64_t)midnight;
}

static int64_t parse_iso8601_utc_unix(const char *s) {
    if (!s || strlen(s) < 19) return 0;
    if (strncmp(s, "0001-", 5) == 0) return 0;
    int yr = 0, mo = 0, dy = 0, hr = 0, mi = 0, sc = 0;
    if (sscanf(s, "%d-%d-%d%*c%d:%d:%d", &yr, &mo, &dy, &hr, &mi, &sc) != 6) return 0;
    if (yr < 1970 || mo < 1 || mo > 12 || dy < 1 || dy > 31) return 0;
    struct tm t;
    memset(&t, 0, sizeof(t));
    t.tm_year = yr - 1900;
    t.tm_mon = mo - 1;
    t.tm_mday = dy;
    t.tm_hour = hr;
    t.tm_min = mi;
    t.tm_sec = sc;
    int64_t base = (int64_t)timegm(&t);
    // Optional trailing timezone offset (+HH:MM or -HH:MM) after index 19
    const char *p = s + 19;
    while (*p && *p != '+' && *p != '-' && *p != 'Z' && *p != 'z') p++;
    if (*p == '+' || *p == '-') {
        int sign = (*p == '+') ? 1 : -1;
        int tzh = 0, tzm = 0;
        if (sscanf(p + 1, "%2d:%2d", &tzh, &tzm) == 2) {
            base -= (int64_t)sign * ((int64_t)tzh * 3600 + (int64_t)tzm * 60);
        }
    }
    return base;
}

static void copy_sql_text(sqlite3_stmt *stmt, int col, char *dst, size_t cap) {
    if (cap == 0) return;
    dst[0] = '\0';
    const unsigned char *txt = sqlite3_column_text(stmt, col);
    if (!txt) return;
    size_t n = (size_t)sqlite3_column_bytes(stmt, col);
    if (n >= cap) n = cap - 1;
    memcpy(dst, txt, n);
    dst[n] = '\0';
}

int32_t diri_os_agy_load_conversations(
    const char *db_path,
    DiriAgyConv *out_items,
    int32_t max_items
) {
    if (!db_path || !out_items || max_items <= 0) return 0;
    sqlite3 *db = NULL;
    if (sqlite3_open_v2(db_path, &db, SQLITE_OPEN_READONLY, NULL) != SQLITE_OK) {
        if (db) sqlite3_close(db);
        return 0;
    }
    sqlite3_busy_timeout(db, 100);

    static const char *SQL =
        "SELECT cs.conversation_id, cs.title, cs.workspace_uris, cs.last_modified_time, "
        "COALESCE((SELECT c13 FROM conversations_fts_content WHERE c0 = cs.conversation_id ORDER BY CAST(c1 AS INT) ASC LIMIT 1), '') "
        "FROM conversation_summaries cs "
        "WHERE cs.parent_conversation_id = '' "
        "ORDER BY cs.last_modified_time DESC "
        "LIMIT ?1;";

    sqlite3_stmt *stmt = NULL;
    int32_t count = 0;
    if (sqlite3_prepare_v2(db, SQL, -1, &stmt, NULL) == SQLITE_OK) {
        sqlite3_bind_int(stmt, 1, max_items);
        while (count < max_items && sqlite3_step(stmt) == SQLITE_ROW) {
            DiriAgyConv *it = &out_items[count];
            memset(it, 0, sizeof(*it));
            copy_sql_text(stmt, 0, it->conversation_id, sizeof(it->conversation_id));
            copy_sql_text(stmt, 1, it->title, sizeof(it->title));
            copy_sql_text(stmt, 2, it->workspace_uris, sizeof(it->workspace_uris));
            char ts_buf[64];
            copy_sql_text(stmt, 3, ts_buf, sizeof(ts_buf));
            it->last_modified_unix = parse_iso8601_utc_unix(ts_buf);
            copy_sql_text(stmt, 4, it->first_user, sizeof(it->first_user));
            if (it->conversation_id[0] != '\0') {
                count++;
            }
        }
        sqlite3_finalize(stmt);
    }
    sqlite3_close(db);
    return count;
}

void diri_os_run(const char *title, int32_t width, int32_t height, DiriFrameFn frame_fn) {
    if (g_timebase.denom == 0) mach_timebase_info(&g_timebase);
    g_t_os_run_ms = elapsed_since_start_ms();
    const char *bench_env = getenv("DIRI_BENCH_STARTUP");
    g_bench_startup = (bench_env && strcmp(bench_env, "1") == 0);
    g_frame_fn = frame_fn;

    @autoreleasepool {
        // Overlap thread-safe Metal device + precompiled metallib + PSO creation with NSApplication init!
        dispatch_group_t metal_grp = dispatch_group_create();
        dispatch_group_async(metal_grp, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
            setup_metal();
            g_t_metal_ms = elapsed_since_start_ms();
        });

        [NSApplication sharedApplication];
        // DIRI_OFFSCREEN=1 (tests, e.g. the updater rehearsal): no Dock icon, never takes focus,
        // window fully transparent and click-through. Nothing appears on the person's screen.
        const char *offscreen_env = getenv("DIRI_OFFSCREEN");
        bool offscreen = offscreen_env && strcmp(offscreen_env, "1") == 0;
        if (offscreen) {
            [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        } else if ([NSApp activationPolicy] != NSApplicationActivationPolicyRegular) {
            [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        }
        // Opt out of macOS App Nap so returning after idle & immediately scrolling has ZERO cold-wake lag!
        // (Still allows normal Mac display/system sleep via AllowingIdleSystemSleep.)
        static id<NSObject> s_no_nap_token = nil;
        if (!s_no_nap_token) {
            s_no_nap_token = [[NSProcessInfo processInfo]
                beginActivityWithOptions:(NSActivityUserInitiatedAllowingIdleSystemSleep | NSActivityLatencyCritical)
                                  reason:@"Interactive native Metal workspace"];
        }
        g_app_delegate = [[DiriAppDelegate alloc] init];
        [NSApp setDelegate:g_app_delegate];
        g_t_nsapp_ms = elapsed_since_start_ms();

        NSString *ns_title = [NSString stringWithUTF8String:(title ? title : "Diri")];

        NSWindowStyleMask mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                 NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable |
                                 NSWindowStyleMaskFullSizeContentView;
        NSWindow *win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, width, height)
                                                    styleMask:mask
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
        win.title = ns_title;
        win.titlebarAppearsTransparent = YES;
        win.titleVisibility = NSWindowTitleHidden;
        win.opaque = NO;
        win.backgroundColor = [NSColor colorWithSRGBRed:0.0 green:0.0 blue:0.0 alpha:0.0001];
        win.minSize = NSMakeSize(640.0, 420.0);
        win.releasedWhenClosed = NO;
        win.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary | NSWindowCollectionBehaviorManaged;
        g_win_delegate = [[DiriWindowDelegate alloc] init];
        win.delegate = g_win_delegate;
        g_main_window = win;
        if (offscreen) {
            win.alphaValue = 0.0;
            win.ignoresMouseEvents = YES;
        }

        // Restore exact saved window size & position clamped onto connected displays (skip center if saved!)
        DiriScreenRect saved_rect = {0};
        bool saved_zoomed = false;
        bool saved_fullscreen = false;
        if (load_saved_window_frame(&saved_rect, &saved_zoomed, &saved_fullscreen)) {
            DiriScreenRect clamped = clamp_frame_to_active_screens(saved_rect);
            [win setFrame:NSMakeRect(clamped.x, clamped.y, clamped.w, clamped.h) display:NO];
            g_normal_frame = clamped;
            g_has_normal_frame = true;
            (void)saved_zoomed;
        } else {
            [win center];
            NSRect f = win.frame;
            g_normal_frame = (DiriScreenRect){ (float)f.origin.x, (float)f.origin.y, (float)f.size.width, (float)f.size.height };
            g_has_normal_frame = true;
        }

        // Hardware-accelerated macOS frosted glass vibrancy behind our Metal canvas!
        NSRect content_bounds = win.contentLayoutRect;
        if (content_bounds.size.width < 1 || content_bounds.size.height < 1) {
            content_bounds = NSMakeRect(0, 0, win.frame.size.width, win.frame.size.height);
        }
        NSVisualEffectView *vev = [[NSVisualEffectView alloc] initWithFrame:content_bounds];
        vev.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        vev.material = NSVisualEffectMaterialHUDWindow;
        vev.state = NSVisualEffectStateActive;
        vev.emphasized = NO;
        vev.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        win.contentView = vev;
        g_vev = vev;

        // Ensure background Metal init has completed before attaching CAMetalLayer!
        dispatch_group_wait(metal_grp, DISPATCH_TIME_FOREVER);

        DiriMetalView *view = [[DiriMetalView alloc] initWithFrame:vev.bounds];
        view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [vev addSubview:view];
        g_active_view = view;
        attach_fd_watch_if_ready();

        g_dark_chrome = true;
        win.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
#ifdef DIRI_WINDOW_BENCH
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory]; // no Dock icon, no focus
        [win orderBack:nil];
        position_traffic_lights(win);
        [win makeFirstResponder:view];
        wb_start();
#else
        [win makeKeyAndOrderFront:nil];
        position_traffic_lights(win);
        [win makeFirstResponder:view];
        [NSApp activateIgnoringOtherApps:YES];
#endif
        g_t_window_ms = elapsed_since_start_ms();

        g_metrics.rss_mb = current_rss_mb();
        [view renderNow:now_ms()];

        // Attach complete native macOS Menu Bar while GPU executes Frame 0 (before first event arrives!)
        setup_menu(ns_title);
        diri_os_updater_init();
        g_t_menu_ms = elapsed_since_start_ms();

        if (saved_fullscreen && !g_bench_startup) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (g_main_window && ((g_main_window.styleMask & NSWindowStyleMaskFullScreen) == 0)) {
                    [g_main_window toggleFullScreen:nil];
                }
            });
        }

        [NSApp run];
    }
}

// ── Agent alerts: system notifications, completion sound, dock badge ─────────────────────────
// UserNotifications is loaded at runtime (NSClassFromString) so no extra framework is linked and
// test/headless binaries never touch it. Notifications only work for a bundled app with a window.
#import <UserNotifications/UserNotifications.h>

@interface DiriMetalView (DiriAlerts)
- (void)pushEvent:(DiriEvent)ev;
- (void)requestFrame;
@end

@interface DiriNotifyDelegate : NSObject <UNUserNotificationCenterDelegate>
@end

static DiriNotifyDelegate *g_notify_delegate = nil;
static BOOL g_notify_auth_requested = NO;

static BOOL diri_alerts_live(void) {
    return NSApp != nil && g_main_window != nil;
}

static id diri_notify_center(void) {
    if (!diri_alerts_live()) return nil;
    NSBundle *mb = [NSBundle mainBundle];
    if (mb.bundleIdentifier.length == 0 || ![mb.bundlePath hasSuffix:@".app"]) return nil;
    static Class center_cls = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [[NSBundle bundleWithPath:@"/System/Library/Frameworks/UserNotifications.framework"] load];
        center_cls = NSClassFromString(@"UNUserNotificationCenter");
    });
    if (!center_cls) return nil;
    return [center_cls currentNotificationCenter];
}

@implementation DiriNotifyDelegate
- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completionHandler {
    (void)center; (void)notification;
    // Posted only for threads the user is not looking at, so show it even while Diri is frontmost.
    completionHandler(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList);
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
didReceiveNotificationResponse:(UNNotificationResponse *)response
         withCompletionHandler:(void (^)(void))completionHandler {
    (void)center;
    NSString *action = response.actionIdentifier;
    NSString *tid = response.notification.request.content.userInfo[@"thread_id"];
    if (![action isEqualToString:@"com.apple.UNNotificationDismissActionIdentifier"] && [tid isKindOfClass:[NSString class]] && tid.length > 0) {
        NSString *tid_copy = [tid copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            show_and_focus_main_window();
            DiriMetalView *v = g_active_view;
            if (!v) return;
            DiriEvent ev = { .kind = DIRI_EV_NOTIFY_OPEN };
            const char *s = tid_copy.UTF8String;
            size_t n = s ? strlen(s) : 0;
            if (n > sizeof(ev.text) - 1) n = sizeof(ev.text) - 1;
            if (n > 0) memcpy(ev.text, s, n);
            ev.text_len = (int32_t)n;
            [v pushEvent:ev];
            [v requestFrame];
        });
    }
    completionHandler();
}
@end

static void diri_alerts_watch_occlusion(void) {
    static BOOL installed = NO;
    if (installed || !diri_alerts_live()) return;
    installed = YES;
    // Off-screen frames are not presented; repaint as soon as the window is visible again.
    [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowDidChangeOcclusionStateNotification
                                                      object:g_main_window
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        (void)note;
        DiriMetalView *v = g_active_view;
        if (v && (g_main_window.occlusionState & NSWindowOcclusionStateVisible)) [v requestFrame];
        else if (!(g_main_window.occlusionState & NSWindowOcclusionStateVisible)) {
            diri_os_wave_drop();
            // Hidden: hand malloc's cached free pages (freed temp arenas, scratch) back to the
            // system while nothing is drawn, so the next visible frame pays nothing for it.
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ malloc_zone_pressure_relief(NULL, 0); });
        }
    }];
}

// Authorization as macOS last reported it (diri_os_notify_auth_status). Read and written on the
// main thread only; the settings query completes on a background queue and hops back.
static int32_t g_notify_auth = -1; // -1 not asked yet; else UNAuthorizationStatus
static BOOL g_notify_query_inflight = NO;
static BOOL g_notify_sound_setting_off = NO;
// One request posted while authorization is still undecided; delivered if the user allows.
static UNNotificationRequest *g_notify_pending = nil;

static void diri_notify_wake(void) {
    DiriMetalView *v = g_active_view;
    if (v) [v requestFrame];
}

static BOOL diri_notify_can_deliver(int32_t s) {
    return s == UNAuthorizationStatusAuthorized || s == UNAuthorizationStatusProvisional || s == 4 /* ephemeral */;
}

void diri_os_notify_refresh_status(void) {
    UNUserNotificationCenter *c = diri_notify_center();
    if (!c || g_notify_query_inflight) return;
    g_notify_query_inflight = YES;
    [c getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *st) {
        int32_t s = (int32_t)st.authorizationStatus;
        BOOL sound_off = st.soundSetting == UNNotificationSettingDisabled;
        dispatch_async(dispatch_get_main_queue(), ^{
            g_notify_query_inflight = NO;
            BOOL changed = s != g_notify_auth || sound_off != g_notify_sound_setting_off;
            g_notify_auth = s;
            g_notify_sound_setting_off = sound_off;
            if (changed) diri_notify_wake();
        });
    }];
}

int32_t diri_os_notify_auth_status(void) {
    if (!diri_notify_center()) return -2;
    return g_notify_auth;
}

static void diri_notify_add(UNNotificationRequest *req) {
    UNUserNotificationCenter *c = diri_notify_center();
    if (!c || !req) return;
    [c addNotificationRequest:req withCompletionHandler:^(NSError *error) {
        // A refused post means the permission changed under us: re-read it so Settings says so.
        if (error) dispatch_async(dispatch_get_main_queue(), ^{ diri_os_notify_refresh_status(); });
    }];
}

void diri_os_notify_request_auth(void) {
    UNUserNotificationCenter *c = diri_notify_center();
    if (!c || g_notify_auth_requested) return;
    g_notify_auth_requested = YES;
    [c requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge)
                     completionHandler:^(BOOL granted, NSError *error) {
        (void)error;
        dispatch_async(dispatch_get_main_queue(), ^{
            UNNotificationRequest *pending = g_notify_pending;
            g_notify_pending = nil;
            if (granted && pending) diri_notify_add(pending);
            diri_os_notify_refresh_status();
        });
    }];
}

bool diri_os_notify_setup(bool request_auth) {
    diri_alerts_watch_occlusion();
    UNUserNotificationCenter *c = diri_notify_center();
    if (!c) return false;
    if (!g_notify_delegate) {
        g_notify_delegate = [DiriNotifyDelegate new];
        c.delegate = g_notify_delegate;
        // Coming back to Diri is when a permission changed in System Settings shows up.
        [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            (void)note;
            diri_os_notify_refresh_status();
        }];
        diri_os_notify_refresh_status();
    }
    if (request_auth) diri_os_notify_request_auth();
    return true;
}

static NSString *diri_notify_str(const char *s) {
    if (!s) return @"";
    return [NSString stringWithUTF8String:s] ?: @"";
}

void diri_os_notify_post(const char *ident, const char *thread_id, const char *title, const char *body) {
    UNUserNotificationCenter *c = diri_notify_center();
    if (!c || !ident || !ident[0]) return;
    if (g_notify_auth == UNAuthorizationStatusDenied) return;
    Class content_cls = NSClassFromString(@"UNMutableNotificationContent");
    Class request_cls = NSClassFromString(@"UNNotificationRequest");
    if (!content_cls || !request_cls) return;
    UNMutableNotificationContent *content = [content_cls new];
    content.title = diri_notify_str(title);
    content.body = diri_notify_str(body);
    NSString *tid = diri_notify_str(thread_id);
    content.userInfo = @{ @"thread_id": tid };
    // Grouped per session in Notification Center. Diri plays its own sound (one per burst, chosen
    // per event in Settings), so the banner itself is silent.
    content.threadIdentifier = tid.length > 0 ? tid : diri_notify_str(ident);
    // Same identifier per session: a newer alert replaces the older one instead of stacking.
    UNNotificationRequest *req = [request_cls requestWithIdentifier:diri_notify_str(ident) content:content trigger:nil];
    if (diri_notify_can_deliver(g_notify_auth)) {
        diri_notify_add(req);
    } else {
        // Undecided (or not read yet): ask once, deliver the latest alert if allowed.
        g_notify_pending = req;
        if (!g_notify_auth_requested && g_notify_auth != -1) diri_os_notify_request_auth();
        else if (g_notify_auth == -1) {
            // Status not read yet: read it, then either deliver or ask.
            UNUserNotificationCenter *cc = c;
            [cc getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *st) {
                int32_t s = (int32_t)st.authorizationStatus;
                dispatch_async(dispatch_get_main_queue(), ^{
                    g_notify_auth = s;
                    if (diri_notify_can_deliver(s)) {
                        UNNotificationRequest *p = g_notify_pending;
                        g_notify_pending = nil;
                        diri_notify_add(p);
                    } else if (s == UNAuthorizationStatusNotDetermined) {
                        diri_os_notify_request_auth();
                    } else {
                        g_notify_pending = nil;
                    }
                    diri_notify_wake();
                });
            }];
        }
    }
}

void diri_os_notify_remove(const char *ident) {
    UNUserNotificationCenter *c = diri_notify_center();
    if (!c || !ident) return;
    NSString *s = diri_notify_str(ident);
    if (g_notify_pending && [g_notify_pending.identifier isEqualToString:s]) g_notify_pending = nil;
    [c removeDeliveredNotificationsWithIdentifiers:@[ s ]];
}

bool diri_os_notify_sound_muted_by_system(void) {
    return g_notify_sound_setting_off;
}

void diri_os_open_notification_settings(void) {
    if (!diri_alerts_live()) return;
    NSString *bid = [NSBundle mainBundle].bundleIdentifier ?: @"";
    NSString *u = [NSString stringWithFormat:@"x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=%@", bid];
    NSURL *url = [NSURL URLWithString:u];
    if (!url || ![[NSWorkspace sharedWorkspace] openURL:url]) {
        [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.Notifications-Settings.extension"]];
    }
}

// Settings › Computer use: puts Diri in macOS's list for a permission (the first time, macOS asks)
// and opens that list. 0 = Accessibility, 1 = Screen Recording.
void diri_os_allow_computer_use(int32_t which) {
    if (!diri_alerts_live()) return;
    NSString *page = @"Privacy_Accessibility";
    if (which == 1) {
        page = @"Privacy_ScreenCapture";
        CGRequestScreenCaptureAccess();
    } else {
        AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @YES});
    }
    NSString *u = [@"x-apple.systempreferences:com.apple.preference.security?" stringByAppendingString:page];
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:u]];
}

// System Sound Services: plays at the user's alert volume on the sound-effects output device,
// like any macOS alert. AudioToolbox is resolved at runtime so nothing new is linked.
typedef int32_t (*DiriCreateSoundFn)(CFURLRef, uint32_t *);
typedef void (*DiriPlaySoundFn)(uint32_t);

void diri_os_play_sound(const char *name) {
    if (!diri_alerts_live() || !name || !name[0]) return;
    static DiriCreateSoundFn create_fn = NULL;
    static DiriPlaySoundFn play_fn = NULL;
    static NSMutableDictionary<NSString *, NSNumber *> *ids = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_LAZY);
        if (h) {
            create_fn = (DiriCreateSoundFn)dlsym(h, "AudioServicesCreateSystemSoundID");
            play_fn = (DiriPlaySoundFn)dlsym(h, "AudioServicesPlaySystemSound");
        }
        ids = [NSMutableDictionary new];
    });
    NSString *n = diri_notify_str(name);
    // Names only: never a path, so a pref can't point anywhere but the system sound folder.
    if (n.length == 0 || n.length > 32 || [n rangeOfString:@"/"].location != NSNotFound || [n hasPrefix:@"."]) return;
    if (!create_fn || !play_fn) {
        NSSound *s = [NSSound soundNamed:n];
        if (s) { [s stop]; [s play]; }
        return;
    }
    NSNumber *sid = ids[n];
    if (!sid) {
        NSString *path = [NSString stringWithFormat:@"/System/Library/Sounds/%@.aiff", n];
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return;
        uint32_t out = 0;
        if (create_fn((__bridge CFURLRef)[NSURL fileURLWithPath:path], &out) != 0 || out == 0) return;
        sid = @(out);
        ids[n] = sid;
    }
    play_fn(sid.unsignedIntValue);
}

void diri_os_play_alert_sound(void) {
    diri_os_play_sound("Glass");
}

void diri_os_set_dock_badge(int32_t count) {
    if (!diri_alerts_live()) return;
    NSApp.dockTile.badgeLabel = count > 0 ? [NSString stringWithFormat:@"%d", count] : nil;
}

bool diri_os_app_is_active(void) {
    return diri_alerts_live() && NSApp.isActive;
}

// ── System appearance (themes.odin "Auto") ───────────────────────────────────
// Read once, then kept current by the distributed theme-change notification, which also wakes
// the render loop: no polling, no frames while nothing changes.
static int g_sys_dark = -1;

static int diri_read_sys_dark(void) {
    NSString *style = [[NSUserDefaults standardUserDefaults] stringForKey:@"AppleInterfaceStyle"];
    return (style != nil && [style caseInsensitiveCompare:@"Dark"] == NSOrderedSame) ? 1 : 0;
}

bool diri_os_system_is_dark(void) {
    if (g_sys_dark < 0) {
        g_sys_dark = diri_read_sys_dark();
        [[NSDistributedNotificationCenter defaultCenter]
            addObserverForName:@"AppleInterfaceThemeChangedNotification"
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        g_sys_dark = diri_read_sys_dark();
                        diri_os_request_render();
                    }];
    }
    return g_sys_dark == 1;
}

// ── Another app's process and the file it writes (dup_resume.odin) ──────────
// Two dispatch sources on one queue: no timer, nothing runs while both are quiet.

@interface DiriEndWatch : NSObject
@property(nonatomic, strong) dispatch_source_t proc, file;
@end
@implementation DiriEndWatch
@end

static dispatch_queue_t end_watch_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("diri.end-watch", DISPATCH_QUEUE_SERIAL); });
    return q;
}

int64_t diri_os_end_watch_start(int32_t pid, const char *path, int32_t *fired) {
    DiriEndWatch *w = [DiriEndWatch new];
    if (pid > 0) {
        w.proc = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)pid, DISPATCH_PROC_EXIT, end_watch_queue());
        if (w.proc) {
            dispatch_source_set_event_handler(w.proc, ^{
                __atomic_fetch_or(fired, 1, __ATOMIC_SEQ_CST);
                diri_os_request_render();
            });
            dispatch_resume(w.proc);
        }
    }
    int fd = path ? open(path, O_EVTONLY | O_CLOEXEC) : -1;
    if (fd >= 0) {
        w.file = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, (uintptr_t)fd,
            DISPATCH_VNODE_WRITE | DISPATCH_VNODE_EXTEND | DISPATCH_VNODE_DELETE | DISPATCH_VNODE_RENAME, end_watch_queue());
        if (w.file) {
            dispatch_source_set_event_handler(w.file, ^{
                // Already asked and not looked at yet: no wake per line written.
                if (__atomic_fetch_or(fired, 2, __ATOMIC_SEQ_CST) & 2) return;
                diri_os_request_render();
            });
            dispatch_source_set_cancel_handler(w.file, ^{ close(fd); });
            dispatch_resume(w.file);
        } else {
            close(fd);
        }
    }
    if (!w.proc && !w.file) return 0;
    return (int64_t)CFBridgingRetain(w);
}

void diri_os_end_watch_stop(int64_t watch) {
    if (!watch) return;
    DiriEndWatch *w = CFBridgingRelease((void *)watch);
    if (w.proc) dispatch_source_cancel(w.proc);
    if (w.file) dispatch_source_cancel(w.file);
    dispatch_sync(end_watch_queue(), ^{}); // a handler already running is done with `fired`
}

#ifdef DIRI_WINDOW_BENCH
#include "window_bench.inc.m"
#endif
