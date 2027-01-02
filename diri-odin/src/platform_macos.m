// Minimal macOS native platform host (~390 LOC):
// Direct Metal (zero-copy unified MTLBuffer, 1 draw call, 0 Hz idle, instant on NSEvent),
// CoreText dynamic LRU R8 glyph atlas (SF Pro + PingFang SC CJK + SF Mono tabular),
// NSTextInputClient (Spanish dead keys + Chinese Pinyin IME positioned at caret),
// and native macOS NSMenu + RSS/frame-latency telemetry.

#import <Cocoa/Cocoa.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/CoreAudio.h>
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
#include "drop_lens_bridge.h"
#include "ribbon_fx_bridge.h"
#include "composer_blur_bridge.h"
#include "surprise_bridge.h"
#include "glass_bridge.h"
#include "../build/shader_src.h"

extern int32_t diri_posix_mkdir_0700(const char *path);
extern int32_t diri_atomic_write_file(const char *path, const uint8_t *data, int32_t len);

#define MAX_QUADS 16384
#define QUAD_BUF_COUNT 3
#define ATLAS_SIZE 2048
#define ATLAS_BPP 2 // RG8: r = dark ink drawn on white, g = light ink drawn on black (shader.metal glyph_ink)
#define IMG_ATLAS_SIZE 4096 // full width and default max height; shader.metal scales by 4096/atlas_sz
#define IMG_ATLAS_MAX_H_ATLAS 8192 // vertical expansion only when active on-screen images overflow 4096x4096
#define IMG_ATLAS_FIRST 1024
#define IMG_ATLAS_MAX_W 1280.0
#define IMG_ATLAS_MAX_H 960.0
#define MAX_CACHED_IMAGES 64
#define MAX_IMG_SHELVES 128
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
    int32_t state;       // 0 = empty, 1 = loading, 2 = ready, -1 = failed
    int32_t px, py;      // pixel origin in g_img_tex
    int32_t pw, ph;      // pixel size in g_img_tex
    uint64_t last_used;  // monotonic touch counter for LRU eviction
    uint32_t last_frame; // g_frame_serial when last queried
    float nat_w, nat_h;
    float u0, v0, u1, v1;
    double used;         // when it was last asked for (for 2s slot reuse guard)
} ImageCacheEntry;

typedef struct { int32_t y, h, x; } ImgShelf;
typedef struct { ImgShelf s[MAX_IMG_SHELVES]; int32_t n, top; } ImgShelfSet;

static id<MTLDevice> g_device = nil;
static id<MTLCommandQueue> g_queue = nil;
static id<MTLRenderPipelineState> g_pipeline = nil;
static id<MTLBuffer> g_quad_bufs[QUAD_BUF_COUNT];
static dispatch_semaphore_t g_quad_sem = nil;
static _Atomic uint32_t g_quad_free_mask = 0;
static os_unfair_lock g_inflight_lock = OS_UNFAIR_LOCK_INIT;
static id<MTLCommandBuffer> g_inflight_cb[QUAD_BUF_COUNT];
static id<MTLTexture> g_atlas_tex = nil;
static id<MTLSamplerState> g_sampler = nil;
static id<MTLTexture> g_img_tex = nil;
static id<MTLTexture> g_img_placeholder_tex = nil;
static id<MTLTexture> g_snap_tex = nil; // browser snapshot drawn while an overlay covers a WKWebView
extern id<MTLTexture> diri_os_video_texture(void);
extern bool diri_video_decode_poster(const char *path, float max_w, float max_h, uint8_t **out_rgba, int32_t *out_pw, int32_t *out_ph, float *out_nat_w, float *out_nat_h);
id<MTLDevice> diri_os_get_metal_device(void) { return g_device; }
static id<MTLSamplerState> g_img_sampler = nil;
static id<MTLTexture> g_zoom_tex = nil; // the open attachment at full size (diri_os_zoom_image)
static id<MTLSamplerState> g_zoom_sampler = nil;

static ImageCacheEntry g_img_cache[MAX_CACHED_IMAGES];
static bool g_headless_images_inline = false; // diri_os_headless_init: local images load synchronously
static bool g_headless_images_held = false; // or stay loading until let go (diri_os_headless_images_hold)
static ImgShelfSet g_img_shelves = { .n = 0, .top = 1 };
static uint64_t g_img_use_serial = 0;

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
static double g_frame_s = 0; // the time of the frame being built (diri_os_frame_time); 0 outside one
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

#include "native_shared.inc.h" // pacing, window frame, key equivalents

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

// Fonts by quarter-point size and style, asked for from any thread. When a new size needs a place the
// least recently used font leaves, so every caller holds its own reference (FONT_REF).
typedef struct {
    uint32_t key; // size_q << 4 | style
    uint32_t used;
    CTFontRef font;
    CFDictionaryRef attrs;
} FontCacheEntry;

typedef struct { CTFontRef font; CFDictionaryRef attrs; } FontRef;
static void font_ref_drop(FontRef *f) {
    if (f->attrs) CFRelease(f->attrs);
    if (f->font) CFRelease(f->font);
}
#define FONT_REF __attribute__((cleanup(font_ref_drop))) FontRef

#define FONT_CACHE_CAP 128
static FontCacheEntry g_font_cache[FONT_CACHE_CAP];
static int g_font_cache_count = 0;
static uint32_t g_font_cache_clock = 0;
static _Atomic uint32_t g_font_cache_gen = 1; // up when a font enters or leaves
static _Atomic int32_t g_font_cache_held = 0;
static os_unfair_lock g_font_cache_lock = OS_UNFAIR_LOCK_INIT;

static void font_cache_entry_release(FontCacheEntry *e) { // g_font_cache_lock held
    if (e->attrs) CFRelease(e->attrs);
    if (e->font) { CFRelease(e->font); atomic_fetch_sub_explicit(&g_font_cache_held, 1, memory_order_relaxed); }
    atomic_fetch_add_explicit(&g_font_cache_gen, 1, memory_order_release);
}

int32_t diri_os_fonts_held(void) { return atomic_load(&g_font_cache_held); } // tests
static char g_term_font[256] = {0};
static char g_code_font[256] = {0};
static char g_ui_font[256] = {0};
static os_unfair_lock g_ui_font_lock = OS_UNFAIR_LOCK_INIT;
static _Atomic uint32_t g_ui_font_gen = 1;
static _Atomic uint64_t g_ui_font_hash = 0; // 0 for default system UI font; FNV-1a(g_ui_font) otherwise
static bool g_custom_traffic_lights = false;
static bool g_hide_traffic_lights = false;
static bool g_traffic_lights_reposition = false;

static inline bool font_style_is_ui(int32_t st) {
    return st == 0 || st == 1 || st == 2 || st == 4 || st == 5 || st == 8 || st == 9 || st == 11;
}

static uint64_t ui_font_family_hash(const char *family) {
    if (!family || !family[0]) return 0;
    uint64_t h = 14695981039346656037ULL;
    for (const char *c = family; *c; c++) {
        h ^= (uint8_t)*c;
        h *= 1099511628211ULL;
    }
    return h ? h : 1ULL;
}

static CFDictionaryRef make_font_attrs(CTFontRef font) {
    if (!font) return NULL;
    // Use NSFontAttributeName so macOS applies SF Pro's exact optical tracking & ligatures.
    const void *keys[1] = { (__bridge const void *)NSFontAttributeName };
    const void *vals[1] = { (const void *)font };
    return CFDictionaryCreate(
        kCFAllocatorDefault, keys, vals, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
    );
}

static _Thread_local CTFontRef g_color_font_cache_f[8];
static _Thread_local bool      g_color_font_cache_v[8];
static _Thread_local uint32_t  g_color_font_cache_n = 0;
static _Atomic uint32_t        g_color_font_cache_gen = 1;
static _Thread_local uint32_t  g_color_font_cache_local_gen = 0;

static void font_color_cache_clear(void) {
    atomic_fetch_add_explicit(&g_color_font_cache_gen, 1, memory_order_release);
}

static inline bool font_is_color_cached(CTFontRef font) {
    uint32_t gen = atomic_load_explicit(&g_color_font_cache_gen, memory_order_acquire);
    if (g_color_font_cache_local_gen != gen) {
        g_color_font_cache_n = 0;
        g_color_font_cache_local_gen = gen;
    }
    uint32_t n = g_color_font_cache_n;
    for (uint32_t i = 0; i < n; i++) {
        if (g_color_font_cache_f[i] == font) return g_color_font_cache_v[i];
    }
    bool is_color = (CTFontGetSymbolicTraits(font) & kCTFontTraitColorGlyphs) != 0;
    uint32_t slot = (n < 8) ? g_color_font_cache_n++ : (uint32_t)(((uintptr_t)font >> 4) & 7u);
    g_color_font_cache_f[slot] = font;
    g_color_font_cache_v[slot] = is_color;
    return is_color;
}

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

// Fonts that came with a skin (diri_os_add_ui_font): looked up before the installed ones.
typedef struct { char family[128]; bool bold; CTFontDescriptorRef desc; } Skin_Font;
#define SKIN_FONT_CAP 16
static Skin_Font g_skin_fonts[SKIN_FONT_CAP];
static int g_skin_font_n = 0;
static os_unfair_lock g_skin_font_lock = OS_UNFAIR_LOCK_INIT;

static CTFontDescriptorRef skin_font_copy(const char *family, bool bold) {
    CTFontDescriptorRef out = NULL;
    os_unfair_lock_lock(&g_skin_font_lock);
    for (int i = 0; i < g_skin_font_n; i++) {
        if (strcasecmp(g_skin_fonts[i].family, family) != 0) continue;
        if (!out || g_skin_fonts[i].bold == bold) out = g_skin_fonts[i].desc;
    }
    if (out) CFRetain(out);
    os_unfair_lock_unlock(&g_skin_font_lock);
    return out;
}

bool diri_os_add_ui_font(const void *data, int32_t len) {
    if (!data || len <= 0) return false;
    CFDataRef bytes = CFDataCreate(NULL, data, len);
    CTFontDescriptorRef desc = bytes ? CTFontManagerCreateFontDescriptorFromData(bytes) : NULL;
    if (bytes) CFRelease(bytes);
    if (!desc) return false;
    CFStringRef fam = CTFontDescriptorCopyAttribute(desc, kCTFontFamilyNameAttribute);
    CTFontRef probe = CTFontCreateWithFontDescriptor(desc, 12.0, NULL);
    Skin_Font f = { .bold = probe && (CTFontGetSymbolicTraits(probe) & kCTFontTraitBold) != 0, .desc = desc };
    bool ok = fam && CFStringGetCString(fam, f.family, sizeof f.family, kCFStringEncodingUTF8);
    if (probe) CFRelease(probe);
    if (fam) CFRelease(fam);
    if (ok) {
        os_unfair_lock_lock(&g_skin_font_lock);
        int at = 0;
        while (at < g_skin_font_n && (strcasecmp(g_skin_fonts[at].family, f.family) != 0 || g_skin_fonts[at].bold != f.bold)) at++;
        ok = at < SKIN_FONT_CAP;
        if (ok) {
            if (at == g_skin_font_n) g_skin_font_n++;
            else CFRelease(g_skin_fonts[at].desc);
            g_skin_fonts[at] = f;
        }
        os_unfair_lock_unlock(&g_skin_font_lock);
    }
    if (!ok) CFRelease(desc);
    return ok;
}

static CTFontRef make_ui_ct_font_family(float size_pt, int32_t style, const char *ui_family) { // styles 0, 1, 2, 4, 5, 8, 9, 11; any thread
    char part[256]; // "interface families;title families": titles without their own take the interface's
    const char *title = ui_family ? strchr(ui_family, ';') : NULL;
    if (title) {
        strlcpy(part, style == 11 && title[1] ? title + 1 : ui_family, sizeof part);
        if (style != 11 || !title[1]) part[MIN((size_t)(title - ui_family), sizeof part - 1)] = 0;
        ui_family = part;
    }
    if (ui_family && ui_family[0] != '\0') {
        bool bold = (style == 2 || style == 5 || style == 8 || style == 11);
        bool ital = (style == 4 || style == 5);
        NSString *fam = nil;
        NSFont *nf = nil;
        // `ui_font` can list families, best first: the first one that came with a skin or is installed.
        for (NSString *part in [[NSString stringWithUTF8String:ui_family] componentsSeparatedByString:@","]) {
            fam = [part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            CTFontDescriptorRef own = skin_font_copy(fam.UTF8String, bold);
            if (own) {
                CGAffineTransform oblique = CGAffineTransformMake(1.0, 0.0, 0.20, 1.0, 0.0, 0.0);
                CTFontRef ct = CTFontCreateWithFontDescriptor(own, (CGFloat)size_pt, ital ? &oblique : NULL);
                CFRelease(own);
                if (ct) return ct;
            }
            if ([[NSFontManager sharedFontManager] availableMembersOfFontFamily:fam].count > 0) break;
        }
        if ([fam isEqualToString:@"Lucida Grande"]) {
            nf = [NSFont fontWithName:(bold ? @"LucidaGrande-Bold" : @"LucidaGrande") size:size_pt];
        }
        if (!nf) {
            NSFontTraitMask traits = bold ? NSBoldFontMask : 0;
            nf = [[NSFontManager sharedFontManager] fontWithFamily:fam traits:traits weight:(bold ? 9 : 5) size:size_pt];
        }
        if (!nf) nf = [NSFont fontWithName:fam size:size_pt];
        if (!nf && [fam isEqualToString:@"Segoe UI"]) {
            // Clean macOS fallback chain when Segoe UI is not installed: Tahoma / Helvetica Neue.
            static NSArray<NSString *> *segoeFallbacks = nil;
            static dispatch_once_t once;
            dispatch_once(&once, ^{ segoeFallbacks = @[@"Segoe UI", @"Selawik", @"Tahoma", @"Helvetica Neue"]; });
            NSFontTraitMask traits = bold ? NSBoldFontMask : 0;
            for (NSString *fb in segoeFallbacks) {
                nf = [[NSFontManager sharedFontManager] fontWithFamily:fb traits:traits weight:(bold ? 9 : 5) size:size_pt];
                if (nf) break;
            }
        }
        if (nf) {
            if (ital) {
                CGAffineTransform oblique = CGAffineTransformMake(1.0, 0.0, 0.20, 1.0, 0.0, 0.0);
                CTFontRef ct = CTFontCreateCopyWithAttributes((__bridge CTFontRef)nf, (CGFloat)size_pt, &oblique, NULL);
                if (ct) return ct;
            }
            return (__bridge_retained CTFontRef)nf;
        }
    }
    NSFont *nf = nil;
    if (style == 4 || style == 5) {
        NSFont *base = [NSFont systemFontOfSize:size_pt weight:(style == 5) ? NSFontWeightSemibold : NSFontWeightRegular];
        // The base's own traits too: italic alone would drop the semibold.
        nf = [NSFont fontWithDescriptor:[base.fontDescriptor fontDescriptorWithSymbolicTraits:base.fontDescriptor.symbolicTraits | NSFontDescriptorTraitItalic] size:size_pt];
        if (!nf) nf = base;
    } else if (style == 9) {
        nf = [NSFont monospacedDigitSystemFontOfSize:size_pt weight:NSFontWeightRegular];
    } else {
        NSFontWeight w = style == 8 || style == 11 ? NSFontWeightBold : style == 1 ? NSFontWeightMedium : style == 2 ? NSFontWeightSemibold : NSFontWeightRegular;
        nf = [NSFont systemFontOfSize:size_pt weight:w];
    }
    return (__bridge_retained CTFontRef)nf;
}

static CTFontRef make_ui_ct_font(float size_pt, int32_t style) { // styles 0, 1, 2, 4, 5, 8, 9; any thread
    char fam[256];
    os_unfair_lock_lock(&g_ui_font_lock);
    strlcpy(fam, g_ui_font, sizeof(fam));
    os_unfair_lock_unlock(&g_ui_font_lock);
    return make_ui_ct_font_family(size_pt, style, fam);
}

static CTFontRef resolve_mono_ct_font(const char *family, float size_pt) {
    if (family && family[0] != '\0') {
        NSString *name = [NSString stringWithUTF8String:family];
        if (name.length > 0 &&
            [name caseInsensitiveCompare:@"SF Mono"] != NSOrderedSame &&
            [name caseInsensitiveCompare:@"System"] != NSOrderedSame) {
            NSFont *nf = [[NSFontManager sharedFontManager] fontWithFamily:name traits:0 weight:5 size:size_pt];
            if (!nf) nf = [NSFont fontWithName:name size:size_pt];
            if (nf) return (__bridge_retained CTFontRef)nf;
            NSDictionary *attrs = @{ (id)kCTFontFamilyNameAttribute: name };
            CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)attrs);
            if (desc) {
                CFArrayRef matched = CTFontDescriptorCreateMatchingFontDescriptors(desc, NULL);
                if (matched && CFArrayGetCount(matched) > 0) {
                    CTFontDescriptorRef best = (CTFontDescriptorRef)CFArrayGetValueAtIndex(matched, 0);
                    CTFontRef ct = CTFontCreateWithFontDescriptor(best, (CGFloat)size_pt, NULL);
                    CFRelease(matched);
                    CFRelease(desc);
                    if (ct) return ct;
                }
                if (matched) CFRelease(matched);
                CFRelease(desc);
            }
        }
    }
    NSFont *sys = [NSFont monospacedSystemFontOfSize:size_pt weight:NSFontWeightRegular];
    if (!sys) sys = [NSFont fontWithName:@"Menlo" size:size_pt];
    if (!sys) sys = [NSFont userFixedPitchFontOfSize:size_pt];
    return sys ? (__bridge_retained CTFontRef)sys : make_ui_ct_font(size_pt, 0);
}

// Fonts are kept per quarter point, and made at that size: one that comes back is the one that left,
// and a word measured ahead is as wide as it is drawn.
static float font_size_drawn(float size_pt) { return floorf(size_pt * 4.0f + 0.5f) * 0.25f; }

static FontRef font_get(float size_pt, int32_t style) {
    size_pt = font_size_drawn(size_pt);
    uint32_t sz_q = (uint32_t)(size_pt * 4.0f);
    uint32_t key = (sz_q << 4) | (uint32_t)(style & 0xF);
    os_unfair_lock_lock(&g_font_cache_lock);
    int at = 0; // the place to fill: a free one, else the least recently used
    for (int i = 0; i < g_font_cache_count; i++) {
        FontCacheEntry *e = &g_font_cache[i];
        if (e->key == key) {
            e->used = ++g_font_cache_clock;
            FontRef hit = { e->font ? CFRetain(e->font) : NULL, e->attrs ? CFRetain(e->attrs) : NULL };
            os_unfair_lock_unlock(&g_font_cache_lock);
            return hit;
        }
        if (g_font_cache_clock - e->used > g_font_cache_clock - g_font_cache[at].used) at = i;
    }
    if ((style == 6 || style == 7) && !g_stix_probed) {
        g_stix_probed = true;
        g_stix_math_desc = load_font_desc_from_path("/System/Library/Fonts/Supplemental/STIXTwoMath.otf");
        if (!g_stix_math_desc) g_stix_math_desc = load_font_desc_from_path("/System/Library/Fonts/Supplemental/STIXGeneral.otf");
        g_stix_ital_desc = load_font_desc_from_path("/System/Library/Fonts/Supplemental/STIXTwoText-Italic.ttf");
        if (!g_stix_ital_desc) g_stix_ital_desc = load_font_desc_from_path("/System/Library/Fonts/Supplemental/STIXGeneralItalic.otf");
    }

    CTFontRef ref = NULL;
    if (style == 10) {
        ref = resolve_mono_ct_font(g_term_font, size_pt);
    } else if (style == 3) {
        ref = resolve_mono_ct_font(g_code_font, size_pt);
    } else if (style == 6 && g_stix_math_desc) {
        ref = CTFontCreateWithFontDescriptor(g_stix_math_desc, (CGFloat)size_pt, NULL);
    } else if (style == 7 && g_stix_ital_desc) {
        ref = CTFontCreateWithFontDescriptor(g_stix_ital_desc, (CGFloat)size_pt, NULL);
    } else {
        NSFont *nf = nil;
        if (style == 6 || style == 7) {
            nf = [NSFont fontWithName:(style == 7 ? @"TimesNewRomanPS-ItalicMT" : @"TimesNewRomanPSMT") size:size_pt];
            if (!nf) nf = [NSFont systemFontOfSize:size_pt weight:NSFontWeightRegular];
        }
        ref = nf ? (__bridge_retained CTFontRef)nf : make_ui_ct_font(size_pt, style);
    }
    CFDictionaryRef attrs = make_font_attrs(ref);
    if (g_font_cache_count < FONT_CACHE_CAP) at = g_font_cache_count++;
    else {
        font_cache_entry_release(&g_font_cache[at]);
        font_color_cache_clear(); // it is keyed by the font's address
    }
    g_font_cache[at] = (FontCacheEntry){ .key = key, .used = ++g_font_cache_clock, .font = ref, .attrs = attrs };
    if (ref) atomic_fetch_add_explicit(&g_font_cache_held, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_font_cache_gen, 1, memory_order_release);
    FontRef out = { ref ? CFRetain(ref) : NULL, attrs ? CFRetain(attrs) : NULL };
    os_unfair_lock_unlock(&g_font_cache_lock);
    return out;
}

static uint32_t g_atlas_gen = 1;     // places in the atlases changed: glyphs were wiped, or images moved
static uint32_t g_atlas_restarts = 0; // the glyphs were wiped
static uint32_t g_img_gen = 1;
static _Atomic uint32_t g_shape_pool_used = 0;
static _Atomic uint32_t g_shape_pool_gen = 1;

// ── Disk cache helpers: MTLBinaryArchive PSO cache + mmap glyph/run atlas cache ──
#define ATLAS_CACHE_MAGIC "DIRIATL4"
#define ATLAS_CACHE_MAX_ENTRIES 1024
#define ATLAS_CACHE_MAX_ROWS 512
#define ATLAS_RUN_CACHE_MAX 512
#define ATLAS_RUN_POOL_MAX_U32 16384 // 64 KB cap for persisted Frame-0 shaped runs

typedef struct {
    char     magic[8];
    char     os[48];
    float    backing_scale;
    uint32_t atlas_size;
    uint32_t used_rows;
    int32_t  atlas_x;
    int32_t  atlas_y;
    int32_t  atlas_row_h;
    uint32_t entry_count;
    uint32_t run_count;
    uint32_t run_pool_u32;
} AtlasCacheHead;

typedef struct {
    uint64_t raw_key;  // non-zero when font_key == 0xFFFFFFFFu (logo/icon deterministic keys)
    uint32_t font_key; // (sz_q << 4) | (style & 0xF) from FontCacheEntry, or 0xFFFFFFFFu for raw_key
    uint16_t glyph_id;
    uint8_t  phase;
    uint8_t  pad;
    float    size_pt;
    DiriGlyph glyph;
} AtlasCacheEntry;

typedef struct {
    uint64_t hash;
    uint64_t val; // exact RunCacheEntry val: (pool_u32_offset + 1) << 32 | len << 8 | glyphs
    float    width;
    uint32_t pad;
} AtlasRunMeta;

static AtlasCacheEntry  g_atlas_meta[ATLAS_CACHE_MAX_ENTRIES];
static _Atomic uint32_t g_atlas_meta_n = 0;
static AtlasRunMeta     g_atlas_runs[ATLAS_RUN_CACHE_MAX];
static _Atomic uint32_t g_atlas_runs_n = 0;
static _Atomic uint32_t g_atlas_runs_pool_u32 = 0;
static bool            g_atlas_cache_dirty = false;
static bool            g_atlas_volatile = false;
static bool            g_img_volatile = false;
static bool            g_has_color_glyphs_in_img_atlas = false;
static dispatch_group_t g_pso_save_group = nil;
static dispatch_queue_t g_pso_save_queue = nil;
static _Atomic bool     g_pso_save_stop;
static dispatch_once_t  g_pso_save_group_once;

static inline uint32_t glyph_table_slot(uint64_t key) {
    return (uint32_t)((key * 11400714819323198485ULL) >> (64 - GLYPH_TABLE_BITS)) & (GLYPH_TABLE_CAP - 1);
}
static void shape_cache_evict_color_glyphs(void);

static void width_cache_put(uint64_t h, int32_t len, float width);
static bool width_cache_get(uint64_t h, int32_t len, float *out);
static void run_cache_insert_raw(uint64_t h, uint64_t v);
static uint64_t shape_hash_key(const char *utf8, int32_t len, uint32_t size_q, int32_t font_style);
static bool run_cache_restore_pool(const uint32_t *src, uint32_t count_u32);
static void run_cache_copy_pool(uint32_t *dst, uint32_t count_u32);

static bool diri_ensure_cache_dir(char *out, size_t cap) {
    const char *home = getenv("HOME");
    if (!home || !home[0]) return false;
    char root[PATH_MAX];
    int rn = snprintf(root, sizeof(root), "%s/.diri-odin", home);
    if (rn <= 0 || (size_t)rn >= sizeof(root)) return false;
    (void)diri_posix_mkdir_0700(root);
    int cn = snprintf(out, cap, "%s/cache", root);
    if (cn <= 0 || (size_t)cn >= cap) return false;
    (void)diri_posix_mkdir_0700(out);
    return true;
}

static void diri_os_version_str(char out[48]) {
    memset(out, 0, 48);
    size_t n = 47;
    sysctlbyname("kern.osversion", out, &n, NULL, 0);
}

// size_q << 4 | style of a font from the cache, 0 for any other (a fallback font). Asked for every
// glyph, so the last answer is kept.
static uint32_t font_cache_key_for_font(CTFontRef font) {
    static _Thread_local CTFontRef last = NULL;
    static _Thread_local uint32_t last_key = 0, last_gen = 0;
    uint32_t gen = atomic_load_explicit(&g_font_cache_gen, memory_order_acquire);
    if (last == font && last_gen == gen) return last_key;
    uint32_t key = 0;
    os_unfair_lock_lock(&g_font_cache_lock);
    for (int i = 0; i < g_font_cache_count && !key; i++) if (g_font_cache[i].font == font) key = g_font_cache[i].key;
    os_unfair_lock_unlock(&g_font_cache_lock);
    last = font; last_key = key; last_gen = gen;
    return key;
}

// What the glyph table knows a font by. A cached font goes by its size and style: it may leave the
// cache and come back at another address, or leave its address to another font. Others go by the
// address of the first one equal to them, which is pinned (fallback_font_pin, fallback_font_pinned).
#define FONT_IDENT_CACHED 0x20000000u
static uint32_t font_ident(CTFontRef font) {
    uint32_t key = font_cache_key_for_font(font);
    return key ? FONT_IDENT_CACHED | key : (uint32_t)((uintptr_t)font >> 4) & (FONT_IDENT_CACHED - 1);
}

static void atlas_meta_record_font(CTFontRef font, CGGlyph glyph, uint8_t phase, float size_pt, DiriGlyph out) {
    if (g_atlas_y + g_atlas_row_h + 2 > ATLAS_CACHE_MAX_ROWS) return;
    uint32_t fk = font_cache_key_for_font(font), st = fk & 0xF;
    if (fk == 0 || st == 10 || (st == 3 && g_code_font[0]) ||
        (font_style_is_ui((int32_t)st) && atomic_load_explicit(&g_ui_font_hash, memory_order_relaxed) != 0)) return; // custom skin/code font can change before next launch
    uint32_t idx = atomic_fetch_add_explicit(&g_atlas_meta_n, 1, memory_order_relaxed);
    if (idx >= ATLAS_CACHE_MAX_ENTRIES) {
        atomic_store_explicit(&g_atlas_meta_n, ATLAS_CACHE_MAX_ENTRIES, memory_order_relaxed);
        return;
    }
    g_atlas_meta[idx] = (AtlasCacheEntry){
        .raw_key = 0, .font_key = fk, .glyph_id = (uint16_t)glyph, .phase = phase, .size_pt = size_pt, .glyph = out,
    };
    g_atlas_cache_dirty = true;
}

static void atlas_meta_record_raw(uint64_t key, DiriGlyph out) {
    if (g_atlas_y + g_atlas_row_h + 2 > ATLAS_CACHE_MAX_ROWS) return;
    uint32_t idx = atomic_fetch_add_explicit(&g_atlas_meta_n, 1, memory_order_relaxed);
    if (idx >= ATLAS_CACHE_MAX_ENTRIES) {
        atomic_store_explicit(&g_atlas_meta_n, ATLAS_CACHE_MAX_ENTRIES, memory_order_relaxed);
        return;
    }
    g_atlas_meta[idx] = (AtlasCacheEntry){
        .raw_key = key, .font_key = 0xFFFFFFFFu, .glyph = out,
    };
    g_atlas_cache_dirty = true;
}

static bool font_smoothing_allowed(void);
static bool atlas_load_cache(void);
static void atlas_save_cache(void);
static void atlas_reset(void);
static void atlas_ensure_nonvolatile(void);
static void img_atlas_ensure_nonvolatile(void);
static float g_ui_zoom = 1.0f;
static float g_target_ui_zoom = 1.0f;
static void position_traffic_lights(NSWindow *win);

// Acquires an idle shared quad buffer slot; blocks only if all QUAD_BUF_COUNT frames are still on GPU.
static int32_t quad_buf_acquire(void) {
    if (!g_quad_sem) return -1;
    dispatch_semaphore_wait(g_quad_sem, DISPATCH_TIME_FOREVER);
    for (;;) {
        uint32_t mask = atomic_load_explicit(&g_quad_free_mask, memory_order_acquire);
        if (mask == 0) continue;
        int32_t slot = __builtin_ctz(mask);
        if (atomic_compare_exchange_weak_explicit(
                &g_quad_free_mask, &mask, mask & ~(1u << slot),
                memory_order_acq_rel, memory_order_acquire)) {
            return slot;
        }
    }
}

static void quad_buf_release(int32_t slot) {
    if (slot < 0 || slot >= QUAD_BUF_COUNT || !g_quad_sem) return;
    atomic_fetch_or_explicit(&g_quad_free_mask, 1u << slot, memory_order_release);
    dispatch_semaphore_signal(g_quad_sem);
}

static void quad_buf_track_cb(int32_t slot, id<MTLCommandBuffer> cb) {
    if (slot < 0 || slot >= QUAD_BUF_COUNT) return;
    os_unfair_lock_lock(&g_inflight_lock);
    g_inflight_cb[slot] = cb;
    os_unfair_lock_unlock(&g_inflight_lock);
}

static void quad_buf_finish_cb(int32_t slot, id<MTLCommandBuffer> done) {
    if (slot >= 0 && slot < QUAD_BUF_COUNT) {
        os_unfair_lock_lock(&g_inflight_lock);
        if (g_inflight_cb[slot] == done) g_inflight_cb[slot] = nil;
        os_unfair_lock_unlock(&g_inflight_lock);
    }
    quad_buf_release(slot);
}

// Drains committed frames before wiping or wrapping a shared atlas texture in place.
static void drain_gpu_in_flight(void) {
    id<MTLCommandBuffer> pending[QUAD_BUF_COUNT];
    int n = 0;
    os_unfair_lock_lock(&g_inflight_lock);
    for (int i = 0; i < QUAD_BUF_COUNT; i++) {
        if (g_inflight_cb[i]) pending[n++] = g_inflight_cb[i];
    }
    os_unfair_lock_unlock(&g_inflight_lock);
    for (int i = 0; i < n; i++) {
        [pending[i] waitUntilCompleted];
    }
}

#define FALLBACK_FONT_PIN_CAP 256
static CTFontRef g_fallback_pins[FALLBACK_FONT_PIN_CAP];
static uint32_t  g_fallback_pin_n = 0;

// Pin CoreText fallback fonts (Arabic, Hebrew, CJK, Emoji, etc.) for the lifetime of the
// glyph atlas so CFRelease(line) cannot free a CTFontRef and let malloc reuse its pointer
// for another script's font (which would collide with font_hash in g_glyphs).
static inline void fallback_font_pin(CTFontRef font) {
    if (!font || font_cache_key_for_font(font) != 0) return;
    for (uint32_t i = 0; i < g_fallback_pin_n; i++) {
        if (g_fallback_pins[i] == font) return;
    }
    if (g_fallback_pin_n < FALLBACK_FONT_PIN_CAP) {
        CFRetain(font);
        g_fallback_pins[g_fallback_pin_n++] = font;
    }
}

// The pinned font this one equals, or itself; the caller's to release. CoreText makes a new object
// for a fallback font with every line it shapes, and by its own address each would have all its
// glyphs drawn again (#1863).
static CTFontRef fallback_font_pinned(CTFontRef font) {
    if (font_cache_key_for_font(font) == 0) {
        for (uint32_t i = 0; i < g_fallback_pin_n; i++) {
            if (CFEqual(g_fallback_pins[i], font)) return CFRetain(g_fallback_pins[i]);
        }
    }
    return CFRetain(font);
}

static void fallback_fonts_release(void) {
    for (uint32_t i = 0; i < g_fallback_pin_n; i++) {
        if (g_fallback_pins[i]) CFRelease(g_fallback_pins[i]);
        g_fallback_pins[i] = NULL;
    }
    g_fallback_pin_n = 0;
}

static void atlas_init_empty(void) {
    memset(g_glyphs, 0, sizeof(g_glyphs));
    fallback_fonts_release();
    font_color_cache_clear();
    g_atlas_x = 1;
    g_atlas_y = 1;
    g_atlas_row_h = 0;
    g_atlas_count = 0;
    g_has_color_glyphs_in_img_atlas = false;
    atomic_store_explicit(&g_atlas_meta_n, 0, memory_order_relaxed);
    g_atlas_cache_dirty = false;
    g_atlas_gen++;
    g_atlas_restarts++;
    atomic_store_explicit(&g_shape_pool_used, 0, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_shape_pool_gen, 1, memory_order_release);
}

static bool atlas_load_cache(void) {
    if (!g_atlas_tex || atomic_load_explicit(&g_ui_font_hash, memory_order_relaxed) != 0) return false;
    char dir[PATH_MAX], path[PATH_MAX];
    if (!diri_ensure_cache_dir(dir, sizeof(dir))) return false;
    int pn = snprintf(path, sizeof(path), "%s/glyph-atlas-v3.bin", dir);
    if (pn <= 0 || (size_t)pn >= sizeof(path)) return false;

    int fd = open(path, O_RDONLY);
    if (fd < 0) return false;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < (off_t)sizeof(AtlasCacheHead)) { close(fd); return false; }
    size_t fsz = (size_t)st.st_size;
    const uint8_t *base = mmap(NULL, fsz, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (base == MAP_FAILED) return false;

    AtlasCacheHead hd;
    memcpy(&hd, base, sizeof(hd));
    char cur_os[48];
    diri_os_version_str(cur_os);
    bool smooth = font_smoothing_allowed();
    float cache_scale = smooth ? g_backing_scale : -g_backing_scale;
    bool valid = (memcmp(hd.magic, ATLAS_CACHE_MAGIC, 8) == 0)
        && (memcmp(hd.os, cur_os, sizeof(cur_os)) == 0)
        && (fabsf(hd.backing_scale - cache_scale) < 0.001f)
        && (hd.atlas_size == ATLAS_SIZE)
        && (hd.used_rows > 0 && hd.used_rows <= ATLAS_CACHE_MAX_ROWS)
        && (hd.entry_count > 0 && hd.entry_count <= ATLAS_CACHE_MAX_ENTRIES)
        && (hd.run_count <= ATLAS_RUN_CACHE_MAX)
        && (hd.run_pool_u32 <= ATLAS_RUN_POOL_MAX_U32)
        && (hd.atlas_x >= 1 && hd.atlas_x < ATLAS_SIZE)
        && (hd.atlas_y >= 1 && hd.atlas_y < (int32_t)hd.used_rows)
        && (hd.atlas_row_h >= 0 && hd.atlas_y + hd.atlas_row_h <= (int32_t)hd.used_rows);

    size_t entries_bytes = (size_t)hd.entry_count * sizeof(AtlasCacheEntry);
    size_t pixels_bytes = (size_t)hd.used_rows * (size_t)ATLAS_SIZE * ATLAS_BPP;
    size_t runs_bytes = (size_t)hd.run_count * sizeof(AtlasRunMeta);
    size_t pool_bytes = (size_t)hd.run_pool_u32 * sizeof(uint32_t);
    if (!valid || fsz != sizeof(AtlasCacheHead) + entries_bytes + pixels_bytes + runs_bytes + pool_bytes) {
        munmap((void *)base, fsz);
        return false;
    }

    const AtlasCacheEntry *entries = (const AtlasCacheEntry *)(base + sizeof(AtlasCacheHead));
    const uint8_t *pixels = base + sizeof(AtlasCacheHead) + entries_bytes;
    const AtlasRunMeta *runs = (const AtlasRunMeta *)(pixels + pixels_bytes);
    const uint32_t *pool = (const uint32_t *)((const uint8_t *)runs + runs_bytes);

    [g_atlas_tex replaceRegion:MTLRegionMake2D(0, 0, ATLAS_SIZE, hd.used_rows)
                   mipmapLevel:0
                     withBytes:pixels
                   bytesPerRow:ATLAS_SIZE * ATLAS_BPP];

    uint32_t loaded = 0;
    for (uint32_t i = 0; i < hd.entry_count; i++) {
        AtlasCacheEntry e = entries[i];
        uint64_t key = 0;
        if (e.font_key == 0xFFFFFFFFu) {
            key = e.raw_key;
        } else {
            uint32_t sz_q = (uint32_t)(e.size_pt * 4.0f + 0.5f) & 0x3FFF;
            key = ((uint64_t)(FONT_IDENT_CACHED | e.font_key) << 34) | ((uint64_t)e.glyph_id << 18) | ((uint64_t)sz_q << 4) | (uint64_t)(e.phase & 3u);
        }
        if (key == 0) continue;
        uint32_t slot = (uint32_t)((key * 11400714819323198485ULL) >> (64 - GLYPH_TABLE_BITS)) & (GLYPH_TABLE_CAP - 1);
        for (int p = 0; p < 64; p++) {
            uint32_t idx = (slot + (uint32_t)p) & (GLYPH_TABLE_CAP - 1);
            if (!g_glyphs[idx].occupied || g_glyphs[idx].key == key) {
                if (!g_glyphs[idx].occupied) loaded++;
                g_glyphs[idx].key = key;
                g_glyphs[idx].glyph = e.glyph;
                g_glyphs[idx].last_used = g_frame_serial;
                g_glyphs[idx].occupied = true;
                break;
            }
        }
        g_atlas_meta[i] = e;
    }

    // Restore persisted Frame-0 shaped runs & widths so Frame 0 skips cold CoreText shaping.
    if (hd.run_count > 0 && hd.run_pool_u32 > 0 && run_cache_restore_pool(pool, hd.run_pool_u32)) {
        for (uint32_t i = 0; i < hd.run_count; i++) {
            AtlasRunMeta r = runs[i];
            uint32_t at = (uint32_t)((r.val >> 32) - 1u);
            uint32_t gn = (uint32_t)(r.val & 0xFFu);
            uint32_t need = gn + (gn + 1u) / 2u;
            int32_t ulen = (int32_t)((r.val >> 8) & 0xFFFFu);
            if (r.hash == 0 || gn == 0 || gn > 128u || at + need > hd.run_pool_u32) continue;
            run_cache_insert_raw(r.hash, r.val);
            if (r.width > 0.0f) width_cache_put(r.hash, ulen, r.width);
            g_atlas_runs[i] = r;
        }
        atomic_store_explicit(&g_atlas_runs_n, hd.run_count, memory_order_release);
        atomic_store_explicit(&g_atlas_runs_pool_u32, hd.run_pool_u32, memory_order_release);
    }

    atomic_store_explicit(&g_atlas_meta_n, hd.entry_count, memory_order_release);
    g_atlas_x = hd.atlas_x;
    g_atlas_y = hd.atlas_y;
    g_atlas_row_h = hd.atlas_row_h;
    g_atlas_count = loaded;
    g_atlas_cache_dirty = false;
    munmap((void *)base, fsz);
    return loaded > 0;
}

static void atlas_save_cache(void) {
    uint32_t meta_n = atomic_load_explicit(&g_atlas_meta_n, memory_order_acquire);
    if (meta_n > ATLAS_CACHE_MAX_ENTRIES) meta_n = ATLAS_CACHE_MAX_ENTRIES;
    if (!g_atlas_tex || !g_atlas_cache_dirty || meta_n < 32 || g_atlas_volatile) return;
    int32_t used_rows = g_atlas_y + g_atlas_row_h + 2;
    if (used_rows <= 0 || used_rows > ATLAS_CACHE_MAX_ROWS) return;
    char dir[PATH_MAX], path[PATH_MAX], tmp[PATH_MAX];
    if (!diri_ensure_cache_dir(dir, sizeof(dir))) return;
    int pn = snprintf(path, sizeof(path), "%s/glyph-atlas-v3.bin", dir);
    int tn = snprintf(tmp, sizeof(tmp), "%s/glyph-atlas-v3.tmp.%d", dir, (int)getpid());
    if (pn <= 0 || (size_t)pn >= sizeof(path) || tn <= 0 || (size_t)tn >= sizeof(tmp)) return;

    uint32_t run_n = atomic_load_explicit(&g_atlas_runs_n, memory_order_acquire);
    if (run_n > ATLAS_RUN_CACHE_MAX) run_n = ATLAS_RUN_CACHE_MAX;
    uint32_t pool_u32 = atomic_load_explicit(&g_atlas_runs_pool_u32, memory_order_acquire);
    if (pool_u32 > ATLAS_RUN_POOL_MAX_U32) { run_n = 0; pool_u32 = 0; }

    size_t entries_bytes = (size_t)meta_n * sizeof(AtlasCacheEntry);
    size_t pixels_bytes = (size_t)used_rows * (size_t)ATLAS_SIZE * ATLAS_BPP;
    size_t runs_bytes = (size_t)run_n * sizeof(AtlasRunMeta);
    size_t pool_bytes = (size_t)pool_u32 * sizeof(uint32_t);
    size_t total = sizeof(AtlasCacheHead) + entries_bytes + pixels_bytes + runs_bytes + pool_bytes;
    uint8_t *buf = malloc(total);
    if (!buf) return;

    AtlasCacheHead hd;
    memset(&hd, 0, sizeof(hd));
    memcpy(hd.magic, ATLAS_CACHE_MAGIC, 8);
    diri_os_version_str(hd.os);
    hd.backing_scale = font_smoothing_allowed() ? g_backing_scale : -g_backing_scale;
    hd.atlas_size = ATLAS_SIZE;
    hd.used_rows = (uint32_t)used_rows;
    hd.atlas_x = g_atlas_x;
    hd.atlas_y = g_atlas_y;
    hd.atlas_row_h = g_atlas_row_h;
    hd.entry_count = meta_n;
    hd.run_count = run_n;
    hd.run_pool_u32 = pool_u32;

    uint8_t *p = buf;
    memcpy(p, &hd, sizeof(hd)); p += sizeof(hd);
    memcpy(p, g_atlas_meta, entries_bytes); p += entries_bytes;
    [g_atlas_tex getBytes:p
              bytesPerRow:ATLAS_SIZE * ATLAS_BPP
               fromRegion:MTLRegionMake2D(0, 0, ATLAS_SIZE, (NSUInteger)used_rows)
              mipmapLevel:0];
    p += pixels_bytes;
    if (runs_bytes > 0) { memcpy(p, g_atlas_runs, runs_bytes); p += runs_bytes; }
    if (pool_bytes > 0) { run_cache_copy_pool((uint32_t *)p, pool_u32); }

    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd >= 0) {
        ssize_t w = write(fd, buf, total);
        close(fd);
        if (w == (ssize_t)total && rename(tmp, path) == 0) {
            g_atlas_cache_dirty = false;
        } else {
            unlink(tmp);
        }
    }
    free(buf);
}

static void atlas_save_cache_atexit(void) {
    atlas_save_cache();
    // Metal aborts when the process goes away under a save: let the one in flight end, start no other.
    atomic_store(&g_pso_save_stop, true);
    if (g_pso_save_group) {
        dispatch_group_wait(g_pso_save_group, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    }
}

static void atlas_ensure_nonvolatile(void) {
    if (!g_atlas_volatile || !g_atlas_tex) return;
    g_atlas_volatile = false;
    MTLPurgeableState st = [g_atlas_tex setPurgeableState:MTLPurgeableStateNonVolatile];
    if (st == MTLPurgeableStateEmpty) {
        atlas_init_empty();
        if (!atlas_load_cache()) {
            uint8_t *zeros = calloc(ATLAS_SIZE * ATLAS_SIZE, ATLAS_BPP);
            if (zeros) {
                [g_atlas_tex replaceRegion:MTLRegionMake2D(0, 0, ATLAS_SIZE, ATLAS_SIZE)
                               mipmapLevel:0 withBytes:zeros bytesPerRow:ATLAS_SIZE * ATLAS_BPP];
                free(zeros);
            }
        }
    }
}

static void glyph_table_delete_at(uint32_t i) {
    const uint32_t mask = GLYPH_TABLE_CAP - 1;
    g_glyphs[i].occupied = false;
    g_glyphs[i].key = 0;
    if (g_atlas_count > 0) g_atlas_count--;
    uint32_t hole = i;
    uint32_t j = (i + 1) & mask;
    while (g_glyphs[j].occupied) {
        uint32_t home = glyph_table_slot(g_glyphs[j].key);
        if (((hole - home) & mask) < ((j - home) & mask)) {
            g_glyphs[hole] = g_glyphs[j];
            g_glyphs[j].occupied = false;
            g_glyphs[j].key = 0;
            hole = j;
        }
        j = (j + 1) & mask;
    }
}

// Color glyphs (emoji) store pixels in g_img_tex and are tagged in g_glyphs[] with u0 < -0.5f.
// When g_img_tex purges under memory pressure or wraps, evict ONLY those color entries and
// color-bearing shape-cache runs so the 8 MB RG8 text glyph atlas stays completely intact.
static void atlas_evict_color_glyphs(void) {
    g_has_color_glyphs_in_img_atlas = false;
    for (uint32_t i = 0; i < GLYPH_TABLE_CAP; i++) {
        while (g_glyphs[i].occupied && g_glyphs[i].glyph.u0 < -0.5f) {
            glyph_table_delete_at(i);
        }
    }
    shape_cache_evict_color_glyphs();
}

static int32_t g_img_atlas_size = 0; // texture width now: 0 until first image, then IMG_ATLAS_FIRST..IMG_ATLAS_SIZE
static int32_t g_img_atlas_h = 0;    // texture height now: equals g_img_atlas_size, or 8192 when active images overflow 4096x4096

static void img_atlas_ensure_nonvolatile(void) {
    if (!g_img_volatile || !g_img_tex) return;
    g_img_volatile = false;
    MTLPurgeableState st = [g_img_tex setPurgeableState:MTLPurgeableStateNonVolatile];
    if (st == MTLPurgeableStateEmpty) {
        g_img_shelves = (ImgShelfSet){ .n = 0, .top = 1 };
        for (int i = 0; i < MAX_CACHED_IMAGES; i++) {
            if (g_img_cache[i].state == 2) memset(&g_img_cache[i], 0, sizeof g_img_cache[i]);
        }
        if (g_has_color_glyphs_in_img_atlas) {
            atlas_evict_color_glyphs();
        }
    }
}

// Only mark g_img_tex volatile when the window is off-screen/occluded: while visible, macOS memory
// pressure can immediately purge a volatile texture and force every thumbnail/icon on screen to
// flash back to placeholders while asynchronously re-decoding from disk.
static void metal_mark_atlases_volatile_if_idle(bool include_img) {
    bool inflight = false;
    os_unfair_lock_lock(&g_inflight_lock);
    for (int i = 0; i < QUAD_BUF_COUNT; i++) {
        if (g_inflight_cb[i]) { inflight = true; break; }
    }
    os_unfair_lock_unlock(&g_inflight_lock);
    if (inflight) return;
    atlas_save_cache();
    if (g_atlas_tex && !g_atlas_volatile) {
        [g_atlas_tex setPurgeableState:MTLPurgeableStateVolatile];
        g_atlas_volatile = true;
    }
    if (include_img && g_img_tex && !g_img_volatile) {
        [g_img_tex setPurgeableState:MTLPurgeableStateVolatile];
        g_img_volatile = true;
    }
}

static void atlas_reset(void) {
    drain_gpu_in_flight();
    if (g_atlas_volatile && g_atlas_tex) {
        g_atlas_volatile = false;
        [g_atlas_tex setPurgeableState:MTLPurgeableStateNonVolatile];
    }
    atlas_init_empty();
    uint8_t *zeros = calloc(ATLAS_SIZE * ATLAS_SIZE, ATLAS_BPP);
    if (zeros) {
        [g_atlas_tex replaceRegion:MTLRegionMake2D(0, 0, ATLAS_SIZE, ATLAS_SIZE)
                       mipmapLevel:0
                         withBytes:zeros
                       bytesPerRow:ATLAS_SIZE * ATLAS_BPP];
        free(zeros);
    }
}

// Glyphs and icons are drawn for one pixel scale. Another screen or zoom starts over: an atlas kept
// from a Retina screen drops every other pixel on a 1x monitor.
static void glyphs_ahead_rescale(float sc);
static void set_backing_scale(float sc) {
    if (fabsf(sc - g_backing_scale) < 0.0001f) return;
    glyphs_ahead_rescale(sc);
    if (g_atlas_tex) atlas_reset();
}

float diri_os_pixel_scale(void) { return g_backing_scale; }
uint32_t diri_os_atlas_gen(void) { return g_atlas_gen; }

// For textures the CPU fills or reads. Macs with an Intel or AMD GPU have no shared ones.
static MTLStorageMode cpu_texture_mode(void) {
    return [g_device supportsFamily:MTLGPUFamilyApple1] ? MTLStorageModeShared : MTLStorageModeManaged;
}

static id<MTLTexture> create_img_atlas_tex(int32_t w, int32_t h) {
    if (!g_device) return nil;
    MTLTextureDescriptor *itd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                   width:(NSUInteger)w
                                                                                  height:(NSUInteger)h
                                                                               mipmapped:NO];
    itd.usage = MTLTextureUsageShaderRead;
    itd.storageMode = cpu_texture_mode();
    return [g_device newTextureWithDescriptor:itd];
}

// A texture of side `size` holding what the current one holds. 4096 x 4096 is 64 MB and a few
// project icons need 4. A frame on the GPU keeps the texture it was encoded with.
static bool img_atlas_resize(int32_t size) {
    id<MTLTexture> tex = create_img_atlas_tex(size, size);
    if (!tex) return false;
    if (g_img_tex && g_img_shelves.n > 0 && g_queue) {
        id<MTLCommandBuffer> cb = [g_queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        // The next CPU upload can extend an existing shelf before this GPU
        // copy runs. Copying its unused tail would erase part of that image.
        for (int i = 0; i < g_img_shelves.n; i++) {
            ImgShelf sh = g_img_shelves.s[i];
            MTLOrigin origin = MTLOriginMake(0, sh.y, 0);
            [blit copyFromTexture:g_img_tex
                      sourceSlice:0
                      sourceLevel:0
                     sourceOrigin:origin
                       sourceSize:MTLSizeMake(sh.x, sh.h, 1)
                        toTexture:tex
                 destinationSlice:0
                 destinationLevel:0
                destinationOrigin:origin];
        }
        [blit endEncoding];
        [cb commit];
    }
    g_img_tex = tex;
    g_img_atlas_size = size;
    g_img_atlas_h = size;
    return true;
}

int32_t diri_os_img_atlas_size(void) { return g_img_atlas_size; }

static void ensure_img_atlas(void) {
    img_atlas_ensure_nonvolatile();
    if (g_img_tex || !g_device) return;
    g_img_shelves = (ImgShelfSet){ .n = 0, .top = 1 };
    (void)img_atlas_resize(IMG_ATLAS_FIRST);
}

static CGColorSpaceRef g_rgb_cs = NULL;

static bool img_shelves_alloc(ImgShelfSet *set, int32_t pw, int32_t ph, int32_t max_w, int32_t max_h, int32_t *ox, int32_t *oy) {
    if (pw + 3 >= max_w || ph + 3 >= max_h) return false;
    int best = -1;
    int32_t best_diff = 0x7fffffff;
    int32_t tight_cap = ph <= 64 ? 96 : ph * 2;
    for (int i = 0; i < set->n; i++) {
        ImgShelf *sh = &set->s[i];
        if (sh->h >= ph && sh->h <= tight_cap && sh->x + pw + 2 < max_w) {
            int32_t diff = sh->h - ph;
            if (diff < best_diff) { best_diff = diff; best = i; }
        }
    }
    if (best >= 0) {
        ImgShelf *sh = &set->s[best];
        *ox = sh->x;
        *oy = sh->y;
        sh->x += pw + 2;
        return true;
    }
    if (set->n < MAX_IMG_SHELVES && set->top + ph + 2 < max_h) {
        ImgShelf *sh = &set->s[set->n++];
        sh->y = set->top;
        sh->h = ph;
        sh->x = 1 + pw + 2;
        set->top += ph + 2;
        *ox = 1;
        *oy = sh->y;
        return true;
    }
    for (int i = 0; i < set->n; i++) {
        ImgShelf *sh = &set->s[i];
        if (sh->h >= ph && sh->x + pw + 2 < max_w) {
            int32_t diff = sh->h - ph;
            if (diff < best_diff) { best_diff = diff; best = i; }
        }
    }
    if (best >= 0) {
        ImgShelf *sh = &set->s[best];
        *ox = sh->x;
        *oy = sh->y;
        sh->x += pw + 2;
        return true;
    }
    return false;
}

typedef struct {
    int32_t kind; // 0 = new rect, 1 = cached image, 2 = color glyph
    int32_t idx;
    int32_t old_x, old_y;
    int32_t pw, ph;
    int32_t new_x, new_y;
    uint64_t last_used;
} ImgPackItem;

static bool img_entry_is_active(const ImageCacheEntry *e) {
    return g_frame_serial > 0 && e->last_frame > 0 && e->last_frame + 1 >= g_frame_serial;
}

static int img_pack_cmp(const void *a, const void *b) {
    const ImgPackItem *pa = (const ImgPackItem *)a;
    const ImgPackItem *pb = (const ImgPackItem *)b;
    if (pa->ph != pb->ph) return (pb->ph > pa->ph) ? 1 : -1;
    if (pa->kind != pb->kind) {
        if (pa->kind == 0) return -1;
        if (pb->kind == 0) return 1;
    }
    if (pa->last_used != pb->last_used) return (pb->last_used > pa->last_used) ? 1 : -1;
    return pa->idx - pb->idx;
}

// Reclaims atlas space without wiping active on-screen images back to async reload placeholders.
// Evicts cold LRU entries, GPU-blits surviving images and colour glyphs into a fresh texture
// (leaving any in-flight GPU frame reading the old texture untouched), and updates UVs in place.
// Places stay fractions of IMG_ATLAS_SIZE (4096); shader.metal scales by 4096 / atlas_sz.
static bool img_atlas_compact(int32_t new_pw, int32_t new_ph, int32_t *out_x, int32_t *out_y) {
    int32_t old_w = g_img_atlas_size;
    int32_t old_h = g_img_atlas_h;
    bool evict_img[MAX_CACHED_IMAGES] = {0};
    int32_t glyph_indices[GLYPH_TABLE_CAP];
    int32_t glyph_ox[GLYPH_TABLE_CAP], glyph_oy[GLYPH_TABLE_CAP];
    int32_t glyph_w[GLYPH_TABLE_CAP], glyph_h[GLYPH_TABLE_CAP];
    bool evict_glyph[GLYPH_TABLE_CAP] = {0};
    int32_t glyph_n = 0;

    if (g_has_color_glyphs_in_img_atlas) {
        for (int32_t i = 0; i < GLYPH_TABLE_CAP; i++) {
            if (!g_glyphs[i].occupied || g_glyphs[i].glyph.u0 >= -0.5f) continue;
            DiriGlyph g = g_glyphs[i].glyph;
            float u0 = -g.u0 - 1.0f;
            int32_t gx = (int32_t)lroundf(u0 * (float)IMG_ATLAS_SIZE);
            int32_t gy = (int32_t)lroundf(g.v0 * (float)IMG_ATLAS_SIZE);
            int32_t gw = (int32_t)lroundf((g.u1 - u0) * (float)IMG_ATLAS_SIZE);
            int32_t gh = (int32_t)lroundf((g.v1 - g.v0) * (float)IMG_ATLAS_SIZE);
            if (gx < 0 || gy < 0 || gw <= 0 || gh <= 0 || gx + gw > old_w || gy + gh > old_h) continue;
            glyph_indices[glyph_n] = i;
            glyph_ox[glyph_n] = gx;
            glyph_oy[glyph_n] = gy;
            glyph_w[glyph_n] = gw;
            glyph_h[glyph_n] = gh;
            glyph_n++;
        }
    }

    int32_t max_items = 1 + MAX_CACHED_IMAGES + glyph_n;
    ImgPackItem *items = malloc(sizeof(ImgPackItem) * (size_t)max_items);
    if (!items) return false;

    int32_t target_h = IMG_ATLAS_SIZE;
    ImgShelfSet packed = {0};
    int32_t item_n = 0;

    for (;;) {
        item_n = 0;
        items[item_n++] = (ImgPackItem){ .kind = 0, .idx = -1, .pw = new_pw, .ph = new_ph, .last_used = UINT64_MAX };
        for (int32_t i = 0; i < MAX_CACHED_IMAGES; i++) {
            if (g_img_cache[i].state != 2 || evict_img[i]) continue;
            if (g_img_cache[i].pw <= 0 || g_img_cache[i].ph <= 0) { evict_img[i] = true; continue; }
            items[item_n++] = (ImgPackItem){
                .kind = 1, .idx = i,
                .old_x = g_img_cache[i].px, .old_y = g_img_cache[i].py,
                .pw = g_img_cache[i].pw, .ph = g_img_cache[i].ph,
                .last_used = g_img_cache[i].last_used,
            };
        }
        for (int32_t k = 0; k < glyph_n; k++) {
            if (evict_glyph[k]) continue;
            items[item_n++] = (ImgPackItem){
                .kind = 2, .idx = k,
                .old_x = glyph_ox[k], .old_y = glyph_oy[k],
                .pw = glyph_w[k], .ph = glyph_h[k],
                .last_used = (uint64_t)g_glyphs[glyph_indices[k]].last_used,
            };
        }
        qsort(items, (size_t)item_n, sizeof(ImgPackItem), img_pack_cmp);

        packed = (ImgShelfSet){ .n = 0, .top = 1 };
        bool fit = true;
        for (int32_t i = 0; i < item_n; i++) {
            if (!img_shelves_alloc(&packed, items[i].pw, items[i].ph, IMG_ATLAS_SIZE, target_h, &items[i].new_x, &items[i].new_y)) {
                fit = false;
                break;
            }
        }
        if (fit) {
            if (packed.top > IMG_ATLAS_SIZE / 4) {
                int32_t cold_vic = -1;
                uint64_t cold_used = UINT64_MAX;
                for (int32_t i = 0; i < MAX_CACHED_IMAGES; i++) {
                    if (g_img_cache[i].state != 2 || evict_img[i] || img_entry_is_active(&g_img_cache[i])) continue;
                    if (g_img_cache[i].last_used < cold_used) { cold_used = g_img_cache[i].last_used; cold_vic = i; }
                }
                if (cold_vic >= 0) { evict_img[cold_vic] = true; continue; }
            }
            break;
        }

        int32_t vic = -1;
        uint64_t vic_used = UINT64_MAX;
        for (int32_t i = 0; i < MAX_CACHED_IMAGES; i++) {
            if (g_img_cache[i].state != 2 || evict_img[i] || img_entry_is_active(&g_img_cache[i])) continue;
            if (g_img_cache[i].last_used < vic_used) { vic_used = g_img_cache[i].last_used; vic = i; }
        }
        if (vic >= 0) { evict_img[vic] = true; continue; }

        if (target_h < IMG_ATLAS_MAX_H_ATLAS) {
            target_h = IMG_ATLAS_MAX_H_ATLAS;
            continue;
        }

        for (;;) {
            vic = -1;
            vic_used = UINT64_MAX;
            for (int32_t i = 0; i < MAX_CACHED_IMAGES; i++) {
                if (g_img_cache[i].state != 2 || evict_img[i]) continue;
                if (g_img_cache[i].last_used < vic_used) { vic_used = g_img_cache[i].last_used; vic = i; }
            }
            if (vic < 0) break;
            evict_img[vic] = true;
            item_n = 0;
            items[item_n++] = (ImgPackItem){ .kind = 0, .idx = -1, .pw = new_pw, .ph = new_ph, .last_used = UINT64_MAX };
            for (int32_t i = 0; i < MAX_CACHED_IMAGES; i++) {
                if (g_img_cache[i].state != 2 || evict_img[i]) continue;
                items[item_n++] = (ImgPackItem){
                    .kind = 1, .idx = i,
                    .old_x = g_img_cache[i].px, .old_y = g_img_cache[i].py,
                    .pw = g_img_cache[i].pw, .ph = g_img_cache[i].ph,
                    .last_used = g_img_cache[i].last_used,
                };
            }
            for (int32_t k = 0; k < glyph_n; k++) {
                if (evict_glyph[k]) continue;
                items[item_n++] = (ImgPackItem){
                    .kind = 2, .idx = k,
                    .old_x = glyph_ox[k], .old_y = glyph_oy[k],
                    .pw = glyph_w[k], .ph = glyph_h[k],
                    .last_used = (uint64_t)g_glyphs[glyph_indices[k]].last_used,
                };
            }
            qsort(items, (size_t)item_n, sizeof(ImgPackItem), img_pack_cmp);
            packed = (ImgShelfSet){ .n = 0, .top = 1 };
            fit = true;
            for (int32_t i = 0; i < item_n; i++) {
                if (!img_shelves_alloc(&packed, items[i].pw, items[i].ph, IMG_ATLAS_SIZE, target_h, &items[i].new_x, &items[i].new_y)) {
                    fit = false;
                    break;
                }
            }
            if (fit && packed.top <= IMG_ATLAS_SIZE / 4) break;
        }
        if (fit) break;

        bool dropped_g = false;
        for (int32_t k = 0; k < glyph_n; k++) {
            if (!evict_glyph[k]) { evict_glyph[k] = true; dropped_g = true; break; }
        }
        if (!dropped_g) { free(items); return false; }
    }

    id<MTLTexture> old_tex = g_img_tex;
    id<MTLTexture> new_tex = create_img_atlas_tex(IMG_ATLAS_SIZE, target_h);
    if (!new_tex) { free(items); return false; }

    int32_t copies = 0;
    for (int32_t i = 0; i < item_n; i++) if (items[i].kind != 0) copies++;
    if (copies > 0 && old_tex && g_queue) {
        id<MTLCommandBuffer> cb = [g_queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        for (int32_t i = 0; i < item_n; i++) {
            if (items[i].kind == 0) continue;
            [blit copyFromTexture:old_tex
                      sourceSlice:0
                      sourceLevel:0
                     sourceOrigin:MTLOriginMake((NSUInteger)items[i].old_x, (NSUInteger)items[i].old_y, 0)
                       sourceSize:MTLSizeMake((NSUInteger)items[i].pw, (NSUInteger)items[i].ph, 1)
                        toTexture:new_tex
                 destinationSlice:0
                 destinationLevel:0
                destinationOrigin:MTLOriginMake((NSUInteger)items[i].new_x, (NSUInteger)items[i].new_y, 0)];
        }
        [blit endEncoding];
        [cb commit];
    }

    for (int32_t i = 0; i < MAX_CACHED_IMAGES; i++) {
        if (evict_img[i] && g_img_cache[i].state == 2) memset(&g_img_cache[i], 0, sizeof g_img_cache[i]);
    }
    bool dropped_glyph = false;
    for (int32_t k = 0; k < glyph_n; k++) {
        if (evict_glyph[k]) { dropped_glyph = true; break; }
    }
    bool color_moved = false;
    for (int32_t i = 0; i < item_n; i++) {
        ImgPackItem *it = &items[i];
        if (it->kind == 0) {
            *out_x = it->new_x;
            *out_y = it->new_y;
        } else if (it->kind == 1) {
            ImageCacheEntry *e = &g_img_cache[it->idx];
            e->px = it->new_x;
            e->py = it->new_y;
            e->u0 = (float)it->new_x / (float)IMG_ATLAS_SIZE;
            e->v0 = (float)it->new_y / (float)IMG_ATLAS_SIZE;
            e->u1 = (float)(it->new_x + it->pw) / (float)IMG_ATLAS_SIZE;
            e->v1 = (float)(it->new_y + it->ph) / (float)IMG_ATLAS_SIZE;
        } else if (it->kind == 2 && !dropped_glyph) {
            DiriGlyph *g = &g_glyphs[glyph_indices[it->idx]].glyph;
            g->u0 = -((float)it->new_x / (float)IMG_ATLAS_SIZE + 1.0f);
            g->v0 = (float)it->new_y / (float)IMG_ATLAS_SIZE;
            g->u1 = (float)(it->new_x + it->pw) / (float)IMG_ATLAS_SIZE;
            g->v1 = (float)(it->new_y + it->ph) / (float)IMG_ATLAS_SIZE;
            color_moved = true;
        }
    }

    g_img_tex = new_tex;
    g_img_atlas_size = IMG_ATLAS_SIZE;
    g_img_atlas_h = target_h;
    g_img_shelves = packed;
    g_img_gen++;
    if (dropped_glyph && g_has_color_glyphs_in_img_atlas) atlas_evict_color_glyphs();
    else if (color_moved) { shape_cache_evict_color_glyphs(); g_atlas_gen++; }
    if (g_frame_depth > 0) {
        g_atlas_gen++;
        diri_os_request_render();
    }
    free(items);
    return true;
}

static bool img_atlas_alloc(int32_t pw, int32_t ph, int32_t *out_x, int32_t *out_y) {
    img_atlas_ensure_nonvolatile();
    for (;;) {
        if (img_shelves_alloc(&g_img_shelves, pw, ph, g_img_atlas_size, g_img_atlas_h, out_x, out_y)) return true;
        if (g_img_atlas_size >= IMG_ATLAS_SIZE) break;
        int32_t next = g_img_atlas_size ? g_img_atlas_size * 2 : IMG_ATLAS_FIRST;
        if (!img_atlas_resize(next)) break;
    }
    if (img_atlas_compact(pw, ph, out_x, out_y)) return true;
    drain_gpu_in_flight();
    g_img_shelves = (ImgShelfSet){ .n = 0, .top = 1 };
    for (int i = 0; i < MAX_CACHED_IMAGES; i++) {
        if (g_img_cache[i].state == 2) memset(&g_img_cache[i], 0, sizeof g_img_cache[i]);
    }
    if (g_has_color_glyphs_in_img_atlas) atlas_evict_color_glyphs();
    diri_os_request_render();
    return img_shelves_alloc(&g_img_shelves, pw, ph, g_img_atlas_size, g_img_atlas_h, out_x, out_y);
}

// Persistent 128x128 RGB bitmap context + scratch buffers for zero-malloc glyph rasterization.
// Thread-local so parallel tests never corrupt each other while the main UI thread keeps one context.
#define GLYPH_CTX_DIM 128
static _Thread_local CGContextRef g_glyph_ctx = NULL;
static _Thread_local uint32_t    *g_glyph_ctx_buf = NULL;
static _Thread_local uint8_t     *g_glyph_r8_buf = NULL;
static _Thread_local float        g_glyph_ctx_scale = 0.0f;
static _Thread_local uint32_t    *g_glyph_big_rgba = NULL;
static _Thread_local uint8_t     *g_glyph_big_r8 = NULL;
static _Thread_local size_t       g_glyph_big_cap = 0;
static _Thread_local uint8_t     *g_glyph_color_buf = NULL;
static _Thread_local size_t       g_glyph_color_cap = 0;

// CoreGraphics disables font smoothing only when AppleFontSmoothing is explicitly 0.
static bool font_smoothing_allowed(void) {
    static dispatch_once_t once;
    static bool allowed = true;
    dispatch_once(&once, ^{
        CFPropertyListRef val = CFPreferencesCopyAppValue(CFSTR("AppleFontSmoothing"), kCFPreferencesCurrentApplication);
        if (val) {
            int64_t n = 1;
            if (CFGetTypeID(val) == CFNumberGetTypeID() &&
                CFNumberGetValue((CFNumberRef)val, kCFNumberSInt64Type, &n) && n == 0) {
                allowed = false;
            }
            CFRelease(val);
        }
    });
    return allowed;
}

static bool ensure_glyph_ctx(float sc) {
    if (!g_rgb_cs) g_rgb_cs = CGColorSpaceCreateDeviceRGB();
    if (g_glyph_ctx && fabsf(g_glyph_ctx_scale - sc) < 0.0001f) return true;
    if (g_glyph_ctx) { CGContextRelease(g_glyph_ctx); g_glyph_ctx = NULL; }
    if (!g_glyph_ctx_buf) g_glyph_ctx_buf = malloc((size_t)GLYPH_CTX_DIM * GLYPH_CTX_DIM * sizeof(uint32_t));
    if (!g_glyph_r8_buf)  g_glyph_r8_buf  = malloc((size_t)GLYPH_CTX_DIM * GLYPH_CTX_DIM * ATLAS_BPP);
    if (!g_glyph_ctx_buf || !g_glyph_r8_buf) return false;
    g_glyph_ctx = CGBitmapContextCreate(
        g_glyph_ctx_buf, (size_t)GLYPH_CTX_DIM, (size_t)GLYPH_CTX_DIM, 8, (size_t)GLYPH_CTX_DIM * 4,
        g_rgb_cs, (CGBitmapInfo)(kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host)
    );
    if (!g_glyph_ctx) return false;
    bool smooth = font_smoothing_allowed();
    CGContextSetAllowsAntialiasing(g_glyph_ctx, true);
    CGContextSetShouldAntialias(g_glyph_ctx, true);
    CGContextSetAllowsFontSmoothing(g_glyph_ctx, smooth);
    CGContextSetShouldSmoothFonts(g_glyph_ctx, smooth);
    CGContextSetAllowsFontSubpixelPositioning(g_glyph_ctx, true);
    CGContextSetShouldSubpixelPositionFonts(g_glyph_ctx, true);
    CGContextSetAllowsFontSubpixelQuantization(g_glyph_ctx, false);
    CGContextSetShouldSubpixelQuantizeFonts(g_glyph_ctx, false);
    CGContextSetRGBFillColor(g_glyph_ctx, 0.0, 0.0, 0.0, 1.0);
    CGContextScaleCTM(g_glyph_ctx, sc, sc);
    g_glyph_ctx_scale = sc;
    return true;
}

// One ink of a glyph drawn into an opaque 32-bit context: dark ink on white (light = false) or
// light ink on black, written as coverage into channel r or g of an RG8 tile (ATLAS_BPP).
static void glyph_ink_fill(uint32_t *buf, size_t stride_px, int32_t w, int32_t h, bool light) {
    uint32_t bg = light ? 0xFF000000u : 0xFFFFFFFFu;
    for (int32_t y = 0; y < h; y++) {
        uint32_t *row = buf + (size_t)y * stride_px;
        for (int32_t x = 0; x < w; x++) row[x] = bg;
    }
}

static void glyph_ink_take(const uint32_t *buf, size_t stride_px, int32_t w, int32_t h, bool light, uint8_t *rg) {
    uint32_t bg = light ? 0xFF000000u : 0xFFFFFFFFu;
    for (int32_t y = 0; y < h; y++) {
        const uint32_t * __restrict src = buf + (size_t)y * stride_px;
        uint8_t * __restrict dst = rg + (size_t)y * (size_t)w * ATLAS_BPP + (light ? 1 : 0);
        for (int32_t x = 0; x < w; x++) {
            uint32_t px = src[x];
            uint32_t lum = 0;
            if (px != bg) lum = (77u * ((px >> 16) & 0xFF) + 150u * ((px >> 8) & 0xFF) + 29u * (px & 0xFF) + 128u) >> 8;
            dst[(size_t)x * ATLAS_BPP] = (uint8_t)(px == bg ? 0u : (light ? lum : 255u - lum));
        }
    }
}

// Both inks of a glyph. macOS draws lighter foreground colours with progressively thicker stems
// when font smoothing is active; when AppleFontSmoothing is 0 both inks are identical.
static void glyph_draw_inks(CGContextRef ctx, uint32_t *buf, size_t stride_px, int32_t w, int32_t h,
                            CTFontRef font, CGGlyph glyph, CGPoint pt, uint8_t *rg) {
    glyph_ink_fill(buf, stride_px, w, h, false);
    CGContextSetRGBFillColor(ctx, 0.0, 0.0, 0.0, 1.0);
    CTFontDrawGlyphs(font, &glyph, &pt, 1, ctx);
    glyph_ink_take(buf, stride_px, w, h, false, rg);
    if (!font_smoothing_allowed()) {
        size_t npix = (size_t)w * (size_t)h;
        for (size_t i = 0; i < npix; i++) rg[i * ATLAS_BPP + 1] = rg[i * ATLAS_BPP];
        return;
    }
    glyph_ink_fill(buf, stride_px, w, h, true);
    CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 1.0);
    CTFontDrawGlyphs(font, &glyph, &pt, 1, ctx);
    glyph_ink_take(buf, stride_px, w, h, true, rg);
    CGContextSetRGBFillColor(ctx, 0.0, 0.0, 0.0, 1.0);
}

static DiriGlyph rasterize_glyph(CTFontRef font, CGGlyph glyph, float size_pt, int32_t subpx_phase) {
    DiriGlyph empty = {0};
    if (!g_atlas_tex || glyph == 0) return empty;
    atlas_ensure_nonvolatile();
    fallback_font_pin(font);
    bool is_color = font_is_color_cached(font);
    uint32_t phase = is_color ? 0u : (uint32_t)(subpx_phase & 3);
    uint32_t sz_q = (uint32_t)(size_pt * 4.0f + 0.5f) & 0x3FFF;
    uint64_t key = ((uint64_t)font_ident(font) << 34) | ((uint64_t)glyph << 18) | ((uint64_t)sz_q << 4) | (uint64_t)phase;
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
            int32_t ax = 1, ay = 1;
            if (g_img_tex && img_atlas_alloc(px_w, px_h, &ax, &ay)) {
                if (npix * 4 > g_glyph_color_cap) {
                    uint8_t *nb = realloc(g_glyph_color_buf, npix * 4);
                    if (nb) { g_glyph_color_buf = nb; g_glyph_color_cap = npix * 4; }
                }
                uint8_t *rgba_bytes = (npix * 4 <= g_glyph_color_cap) ? g_glyph_color_buf : NULL;
                if (rgba_bytes) {
                    memset(rgba_bytes, 0, npix * 4);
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
                    [g_img_tex replaceRegion:MTLRegionMake2D((NSUInteger)ax, (NSUInteger)ay, (NSUInteger)px_w, (NSUInteger)px_h)
                                 mipmapLevel:0
                                   withBytes:rgba_bytes
                                 bytesPerRow:(NSUInteger)(px_w * 4)];
                    g_img_gen++;
                }

                // Negative u0 sentinel (`< -0.5f`) flags full-color RGBA emoji in `g_img_tex` without ABI changes!
                out.u0 = -((float)ax / (float)IMG_ATLAS_SIZE + 1.0f);
                out.v0 = (float)ay / (float)IMG_ATLAS_SIZE;
                out.u1 = (float)(ax + px_w) / (float)IMG_ATLAS_SIZE;
                out.v1 = (float)(ay + px_h) / (float)IMG_ATLAS_SIZE;
                out.w = (float)px_w / sc;
                out.h = (float)px_h / sc;
                out.bearing_x = (float)min_x / sc;
                out.bearing_y = (float)(min_y + px_h) / sc;
                g_has_color_glyphs_in_img_atlas = true;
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

            // CoreGraphics text on an opaque RGB surface with font smoothing and subpixel positioning,
            // once per ink (glyph_draw_inks). CoreGraphics only smooths stems on RGB contexts, never
            // DeviceGray or alpha-only ones.
            double subpx_shift = ((double)phase * 0.25) / (double)sc;
            if (px_w <= GLYPH_CTX_DIM && px_h <= GLYPH_CTX_DIM && ensure_glyph_ctx(sc)) {
                CGPoint pt = CGPointMake(
                    (-(double)min_x) / (double)sc + subpx_shift,
                    ((double)(GLYPH_CTX_DIM - px_h) - (double)min_y) / (double)sc
                );
                glyph_draw_inks(g_glyph_ctx, g_glyph_ctx_buf, GLYPH_CTX_DIM, px_w, px_h, font, glyph, pt, g_glyph_r8_buf);
                [g_atlas_tex replaceRegion:MTLRegionMake2D((NSUInteger)g_atlas_x, (NSUInteger)g_atlas_y, (NSUInteger)px_w, (NSUInteger)px_h)
                               mipmapLevel:0
                                 withBytes:g_glyph_r8_buf
                               bytesPerRow:(NSUInteger)px_w * ATLAS_BPP];
            } else {
                if (npix > g_glyph_big_cap) {
                    uint32_t *nrgba = realloc(g_glyph_big_rgba, npix * sizeof(uint32_t));
                    uint8_t *nr8 = realloc(g_glyph_big_r8, npix * ATLAS_BPP);
                    if (nrgba) g_glyph_big_rgba = nrgba;
                    if (nr8) g_glyph_big_r8 = nr8;
                    if (nrgba && nr8) g_glyph_big_cap = npix;
                }
                if (g_glyph_big_rgba && g_glyph_big_r8 && npix <= g_glyph_big_cap) {
                    CGContextRef ctx = CGBitmapContextCreate(
                        g_glyph_big_rgba, (size_t)px_w, (size_t)px_h, 8, (size_t)px_w * 4,
                        g_rgb_cs, (CGBitmapInfo)(kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host)
                    );
                    if (ctx) {
                        bool smooth = font_smoothing_allowed();
                        CGContextSetAllowsAntialiasing(ctx, true);
                        CGContextSetShouldAntialias(ctx, true);
                        CGContextSetAllowsFontSmoothing(ctx, smooth);
                        CGContextSetShouldSmoothFonts(ctx, smooth);
                        CGContextSetAllowsFontSubpixelPositioning(ctx, true);
                        CGContextSetShouldSubpixelPositionFonts(ctx, true);
                        CGContextSetAllowsFontSubpixelQuantization(ctx, false);
                        CGContextSetShouldSubpixelQuantizeFonts(ctx, false);
                        CGContextScaleCTM(ctx, sc, sc);
                        CGPoint pt = CGPointMake((-(double)min_x) / sc + subpx_shift, (-(double)min_y) / sc);
                        glyph_draw_inks(ctx, g_glyph_big_rgba, (size_t)px_w, px_w, px_h, font, glyph, pt, g_glyph_big_r8);
                        CGContextRelease(ctx);
                    } else {
                        memset(g_glyph_big_r8, 0, npix * ATLAS_BPP);
                    }
                    [g_atlas_tex replaceRegion:MTLRegionMake2D((NSUInteger)g_atlas_x, (NSUInteger)g_atlas_y, (NSUInteger)px_w, (NSUInteger)px_h)
                                   mipmapLevel:0
                                     withBytes:g_glyph_big_r8
                                   bytesPerRow:(NSUInteger)px_w * ATLAS_BPP];
                }
            }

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

    // Re-probe insert slot in case atlas_reset() or atlas_evict_color_glyphs() mutated g_glyphs.
    slot = glyph_table_slot(key);
    for (int i = 0; i < 64; i++) {
        uint32_t idx = (slot + (uint32_t)i) & (GLYPH_TABLE_CAP - 1);
        if (!g_glyphs[idx].occupied || g_glyphs[idx].key == key) {
            slot = idx;
            break;
        }
    }
    bool was_occupied = g_glyphs[slot].occupied;
    g_glyphs[slot].key = key;
    g_glyphs[slot].glyph = out;
    g_glyphs[slot].last_used = g_frame_serial;
    g_glyphs[slot].occupied = true;
    if (!was_occupied) g_atlas_count++;
    if (!is_color && out.w > 0 && out.h > 0) {
        atlas_meta_record_font(font, glyph, (uint8_t)phase, size_pt, out);
    }
    return out;
}

typedef struct {
    float size_pt;
    int32_t style;
    float advance;
    CTFontRef font;
    CGGlyph glyphs[95]; // Printable ASCII 0x20..0x7E
    bool valid;
} MonoAsciiCache;

static MonoAsciiCache g_mono_ascii[8];

static const MonoAsciiCache *get_mono_ascii_cache(float size_pt, int32_t style) {
    for (int i = 0; i < 8; i++) {
        if (g_mono_ascii[i].valid && g_mono_ascii[i].style == style && fabsf(g_mono_ascii[i].size_pt - size_pt) < 0.05f) {
            return &g_mono_ascii[i];
        }
    }
    int slot = 0;
    for (int i = 0; i < 8; i++) {
        if (!g_mono_ascii[i].valid) { slot = i; break; }
    }
    FONT_REF fr = font_get(size_pt, style);
    CTFontRef f = fr.font;
    if (!f) return NULL;
    UniChar chars[95];
    for (int i = 0; i < 95; i++) chars[i] = (UniChar)(32 + i);
    MonoAsciiCache *c = &g_mono_ascii[slot];
    c->size_pt = size_pt;
    c->style = style;
    if (c->font) CFRelease(c->font);
    c->font = CFRetain(f); // drawn with for as long as this is kept, whatever the font cache drops
    CTFontGetGlyphsForCharacters(f, chars, c->glyphs, 95);
    CGSize adv = {0, 0};
    CGGlyph mg = c->glyphs['M' - 32];
    CTFontGetAdvancesForGlyphs(f, kCTFontOrientationHorizontal, &mg, &adv, 1);
    c->advance = (adv.width > 0.5) ? (float)adv.width : (size_pt * 0.6f);
    c->valid = true;
    return c;
}

#define SHAPE_CACHE_CAP 1024
#define SHAPE_CACHE_MAX_GLYPHS 128
#define SHAPE_CACHE_MAX_BYTES (SHAPE_CACHE_MAX_GLYPHS * 3) // as many letters in Chinese, Japanese or Korean
#define SHAPE_GLYPH_POOL_CAP 32768 // 1 MB linear pool, demand-paged (vs 4.35 MB scattered inline arrays)

typedef struct {
    uint64_t hash;
    uint32_t atlas_gen;
    uint32_t pool_gen;
    uint32_t glyph_off;
    uint32_t size_q;
    int32_t  font_style;
    int32_t  utf8_len;
    float    width;
    int32_t  glyph_count;
    bool     has_glyphs;
    float    origin_f; // the glyphs' origin_frac
    char     utf8[SHAPE_CACHE_MAX_BYTES];
} ShapeCacheEntry;

static ShapeCacheEntry g_shape_cache[SHAPE_CACHE_CAP];
static DiriShapedGlyph g_shape_glyph_pool[SHAPE_GLYPH_POOL_CAP];

// Short enough to keep: by letters, so a line of Chinese is kept like a line of English.
static bool shape_cache_fits(const char *utf8, int32_t len) {
    if (len <= SHAPE_CACHE_MAX_GLYPHS) return true;
    if (len > SHAPE_CACHE_MAX_BYTES) return false;
    int32_t letters = 0;
    for (int32_t i = 0; i < len; i++) letters += ((uint8_t)utf8[i] & 0xC0) != 0x80;
    return letters <= SHAPE_CACHE_MAX_GLYPHS;
}

static void shape_cache_evict_color_glyphs(void) {
    uint32_t cur_pool_gen = atomic_load_explicit(&g_shape_pool_gen, memory_order_acquire);
    for (uint32_t i = 0; i < SHAPE_CACHE_CAP; i++) {
        ShapeCacheEntry *e = &g_shape_cache[i];
        if (!e->has_glyphs || e->atlas_gen != g_atlas_gen || e->pool_gen != cur_pool_gen) continue;
        for (int32_t k = 0; k < e->glyph_count; k++) {
            if (g_shape_glyph_pool[e->glyph_off + (uint32_t)k].u0 < -0.5f) {
                e->has_glyphs = false;
                e->atlas_gen = 0;
                break;
            }
        }
    }
}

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
// The pool: first the words of the first frames, which the startup cache keeps on disk
// (atlas_save_cache), then two halves of about 40,000 words each. When one half is full the other
// starts over: the words in use come back as they are drawn, and the rest make room.
#define RUN_POOL_BYTES (4u << 20)
#define RUN_POOL_U32 (RUN_POOL_BYTES / 4)
#define RUN_POOL_MID ((RUN_POOL_U32 + ATLAS_RUN_POOL_MAX_U32) / 2)
typedef struct { _Atomic uint64_t key; _Atomic uint64_t val; } RunCacheEntry; // key = hash ^ val; val = (offset / 4 + 1) << 32 | len << 8 | glyphs
static RunCacheEntry g_run_cache[RUN_CACHE_CAP] __attribute__((aligned(128)));
static uint32_t g_run_pool[RUN_POOL_U32];
static uint32_t g_run_pool_at = 0, g_run_pool_end = ATLAS_RUN_POOL_MAX_U32; // next free place in the part being filled, and its end
static os_unfair_lock g_run_pool_lock = OS_UNFAIR_LOCK_INIT; // for writers

// The word's glyphs, copied out: its place in the pool may be filled again at any time.
static int32_t run_cache_get(uint64_t h, int32_t len, float x[RUN_MAX_GLYPHS], CGGlyph g[RUN_MAX_GLYPHS]) {
    uint32_t base = (uint32_t)(h >> 32) & (RUN_CACHE_CAP - CACHE_WAYS);
    for (uint32_t i = 0; i < CACHE_WAYS; i++) {
        uint64_t v = atomic_load_explicit(&g_run_cache[base + i].val, memory_order_acquire);
        if ((atomic_load_explicit(&g_run_cache[base + i].key, memory_order_relaxed) ^ v) != h || (int32_t)((v >> 8) & 0xFFFF) != len) continue;
        int32_t n = (int32_t)(v & 0xFF);
        const uint32_t *at = &g_run_pool[(v >> 32) - 1];
        memcpy(x, at, sizeof(float) * (size_t)n);
        memcpy(g, at + n, sizeof(CGGlyph) * (size_t)n);
        // A half's words are forgotten before it is written again: still known means copied whole.
        atomic_thread_fence(memory_order_acquire);
        return atomic_load_explicit(&g_run_cache[base + i].val, memory_order_relaxed) == v ? n : -1;
    }
    return -1;
}

static void run_cache_insert_raw(uint64_t h, uint64_t v) {
    uint32_t base = (uint32_t)(h >> 32) & (RUN_CACHE_CAP - CACHE_WAYS), slot = (uint32_t)(h >> 20) & (CACHE_WAYS - 1);
    for (uint32_t i = 0; i < CACHE_WAYS; i++) if (atomic_load_explicit(&g_run_cache[base + i].val, memory_order_relaxed) == 0) { slot = i; break; }
    atomic_store_explicit(&g_run_cache[base + slot].key, h ^ v, memory_order_relaxed);
    atomic_store_explicit(&g_run_cache[base + slot].val, v, memory_order_release);
}

// Room for `need`, or the start of the next part with its old words forgotten. g_run_pool_lock held.
static uint32_t run_pool_take(uint32_t need) {
    if (g_run_pool_at + need > g_run_pool_end) {
        uint32_t at = g_run_pool_end == RUN_POOL_U32 ? ATLAS_RUN_POOL_MAX_U32 : g_run_pool_end;
        uint32_t end = at == RUN_POOL_MID ? RUN_POOL_U32 : RUN_POOL_MID;
        for (uint32_t i = 0; i < RUN_CACHE_CAP; i++) {
            uint64_t v = atomic_load_explicit(&g_run_cache[i].val, memory_order_relaxed);
            uint32_t o = (uint32_t)(v >> 32); // offset + 1
            if (o > at && o <= end) atomic_store_explicit(&g_run_cache[i].val, 0, memory_order_relaxed);
        }
        atomic_thread_fence(memory_order_release);
        g_run_pool_at = at;
        g_run_pool_end = end;
    }
    uint32_t at = g_run_pool_at;
    g_run_pool_at += need;
    return at;
}

static bool run_cache_restore_pool(const uint32_t *src, uint32_t count_u32) {
    if (!src || count_u32 == 0 || count_u32 > ATLAS_RUN_POOL_MAX_U32) return false;
    os_unfair_lock_lock(&g_run_pool_lock);
    bool empty = g_run_pool_at == 0;
    if (empty) {
        memcpy(g_run_pool, src, (size_t)count_u32 * sizeof(uint32_t));
        g_run_pool_at = count_u32;
    }
    os_unfair_lock_unlock(&g_run_pool_lock);
    return empty;
}

static void run_cache_copy_pool(uint32_t *dst, uint32_t count_u32) {
    if (!dst || count_u32 == 0 || count_u32 > ATLAS_RUN_POOL_MAX_U32) return;
    memcpy(dst, g_run_pool, (size_t)count_u32 * sizeof(uint32_t));
}

static void run_cache_put_arrays(uint64_t h, int32_t len, const CGGlyph *ids, const CGPoint *pos, CFIndex n) {
    if (n <= 0 || n > RUN_MAX_GLYPHS) return;
    float x[RUN_MAX_GLYPHS]; CGGlyph g[RUN_MAX_GLYPHS];
    if (run_cache_get(h, len, x, g) >= 0) return;
    for (CFIndex i = 0; i < n; i++) if (pos[i].y != 0) return;
    uint32_t need = (uint32_t)n + ((uint32_t)n + 1) / 2;
    os_unfair_lock_lock(&g_run_pool_lock);
    uint32_t at = run_pool_take(need);
    float *px = (float *)&g_run_pool[at];
    for (CFIndex i = 0; i < n; i++) px[i] = (float)pos[i].x;
    memcpy(px + n, ids, sizeof(CGGlyph) * (size_t)n);
    uint64_t v = (uint64_t)(at + 1) << 32 | (uint64_t)(uint32_t)len << 8 | (uint64_t)n;
    run_cache_insert_raw(h, v);
    os_unfair_lock_unlock(&g_run_pool_lock);
    // Record early runs into the startup mmap cache (capped at ATLAS_RUN_CACHE_MAX & 64 KB pool).
    // Only persist default system UI font runs so glyph-atlas-v3.bin never mixes custom skin glyph IDs.
    if (at + need <= ATLAS_RUN_POOL_MAX_U32 && atomic_load_explicit(&g_ui_font_hash, memory_order_relaxed) == 0) {
        uint32_t ridx = atomic_fetch_add_explicit(&g_atlas_runs_n, 1, memory_order_relaxed);
        if (ridx < ATLAS_RUN_CACHE_MAX) {
            float w = 0.0f;
            (void)width_cache_get(h, len, &w);
            g_atlas_runs[ridx] = (AtlasRunMeta){ .hash = h, .val = v, .width = w, .pad = 0 };
            uint32_t end_u32 = at + need;
            uint32_t cur_max = atomic_load_explicit(&g_atlas_runs_pool_u32, memory_order_relaxed);
            while (end_u32 > cur_max && !atomic_compare_exchange_weak_explicit(
                &g_atlas_runs_pool_u32, &cur_max, end_u32, memory_order_release, memory_order_relaxed)) {}
            g_atlas_cache_dirty = true;
        } else {
            atomic_store_explicit(&g_atlas_runs_n, ATLAS_RUN_CACHE_MAX, memory_order_relaxed);
        }
    }
}

static void run_cache_put(uint64_t h, int32_t len, CTLineRef line, CTFontRef font) {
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
    run_cache_put_arrays(h, len, ids, pos, n);
}

// Whether a word's glyphs are kept (tests and benches).
bool diri_os_run_kept(const char *utf8, int32_t len, float size_pt, int32_t style) {
    float x[RUN_MAX_GLYPHS]; CGGlyph g[RUN_MAX_GLYPHS];
    return run_cache_get(shape_hash_key(utf8, len, (uint32_t)(size_pt * 8.0f + 0.5f), style), len, x, g) >= 0;
}

// Glyphs the worker's words need (shape, size and quarter-pixel step), drawn into the atlas between
// frames: a chat's first frame otherwise draws up to 150 of them at 40 us each.
#define GLYPHS_AHEAD_CAP 4096
typedef struct { CGGlyph id; uint8_t phase, style; uint32_t ui_gen; float size_pt; } GlyphAhead;
static GlyphAhead g_ahead[GLYPHS_AHEAD_CAP];
static uint64_t g_ahead_seen[GLYPHS_AHEAD_CAP * 2];
static int32_t g_ahead_n = 0, g_ahead_drawn = 0;
static os_unfair_lock g_ahead_lock = OS_UNFAIR_LOCK_INIT; // the four above, and g_backing_scale against the worker
static bool g_ahead_running = false;
static double g_last_frame_s = 0;

static void glyphs_ahead_add(const float *x, const CGGlyph *ids, int32_t n, float size_pt, int32_t style, uint32_t ui_gen) {
    os_unfair_lock_lock(&g_ahead_lock);
    if (atomic_load_explicit(&g_ui_font_gen, memory_order_acquire) != ui_gen) {
        os_unfair_lock_unlock(&g_ahead_lock);
        return;
    }
    float sc = g_backing_scale;
    for (int32_t i = 0; i < n && g_ahead_n < GLYPHS_AHEAD_CAP; i++) {
        float px = x[i] * sc;
        uint32_t phase = (uint32_t)floorf((px - floorf(px)) * 4.0f + 0.5f) & 3u;
        uint64_t k = (uint64_t)ids[i] << 32 | (uint64_t)(uint32_t)(size_pt * 8.0f + 0.5f) << 8 | (uint64_t)(uint32_t)style << 4 | phase << 1 | 1u;
        uint32_t at = (uint32_t)((k * 11400714819323198485ull) >> 40) & (GLYPHS_AHEAD_CAP * 2 - 1);
        while (g_ahead_seen[at] && g_ahead_seen[at] != k) at = (at + 1) & (GLYPHS_AHEAD_CAP * 2 - 1);
        if (g_ahead_seen[at]) continue;
        g_ahead_seen[at] = k;
        g_ahead[g_ahead_n++] = (GlyphAhead){ ids[i], (uint8_t)phase, (uint8_t)style, ui_gen, size_pt };
    }
    os_unfair_lock_unlock(&g_ahead_lock);
}

static void glyphs_ahead_clear(void) {
    os_unfair_lock_lock(&g_ahead_lock);
    memset(g_ahead_seen, 0, sizeof g_ahead_seen);
    g_ahead_n = g_ahead_drawn = 0;
    os_unfair_lock_unlock(&g_ahead_lock);
}

// Another pixel scale puts the same glyphs on other quarter-pixel steps, in an empty atlas: the list
// starts over, and width_warm.odin goes through the chats again.
static void glyphs_ahead_rescale(float sc) {
    os_unfair_lock_lock(&g_ahead_lock);
    g_backing_scale = sc;
    memset(g_ahead_seen, 0, sizeof g_ahead_seen);
    g_ahead_n = g_ahead_drawn = 0;
    os_unfair_lock_unlock(&g_ahead_lock);
}

static bool glyphs_ahead_next(GlyphAhead *out) {
    os_unfair_lock_lock(&g_ahead_lock);
    bool any = g_ahead_drawn < g_ahead_n;
    if (any && out) *out = g_ahead[g_ahead_drawn++];
    os_unfair_lock_unlock(&g_ahead_lock);
    return any;
}

int32_t diri_os_glyphs_ahead_count(void) { return g_ahead_n; } // tests

static void glyphs_ahead_slice(void) {
    double now = CACurrentMediaTime();
    bool busy = now - g_last_frame_s < 0.05;
    if (!busy && g_atlas_tex) {
        // Half of the atlas stays free for what people open next.
        GlyphAhead a;
        uint32_t cur_ui_gen = atomic_load_explicit(&g_ui_font_gen, memory_order_acquire);
        while (g_atlas_y < ATLAS_SIZE / 2 && CACurrentMediaTime() - now < 0.0005 && glyphs_ahead_next(&a)) {
            if (font_style_is_ui(a.style) && a.ui_gen != cur_ui_gen) continue;
            FONT_REF f = font_get(a.size_pt, a.style);
            (void)rasterize_glyph(f.font, a.id, a.size_pt, a.phase);
        }
        if (!glyphs_ahead_next(NULL) || g_atlas_y >= ATLAS_SIZE / 2) { g_ahead_running = false; return; }
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, busy ? 100 * NSEC_PER_MSEC : 4 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ glyphs_ahead_slice(); });
}

void diri_os_glyphs_ahead(void) {
    if (g_ahead_running || !g_atlas_tex || !glyphs_ahead_next(NULL)) return;
    g_ahead_running = true;
    dispatch_async(dispatch_get_main_queue(), ^{ glyphs_ahead_slice(); });
}

static uint64_t shape_hash_key_ui(const char *utf8, int32_t len, uint32_t size_q, int32_t font_style, uint64_t ui_hash) {
    uint64_t h = 14695981039346656037ULL;
    h ^= (uint64_t)size_q; h *= 1099511628211ULL;
    h ^= (uint64_t)(uint32_t)font_style; h *= 1099511628211ULL;
    if (font_style == 3) { // the code font can be changed, and widths are kept on disk
        for (const char *c = g_code_font; *c; c++) { h ^= (uint8_t)*c; h *= 1099511628211ULL; }
    } else if (ui_hash != 0 && font_style_is_ui(font_style)) { // OS skins can swap the UI font family at runtime
        h ^= ui_hash; h *= 1099511628211ULL;
    }
    for (int32_t i = 0; i < len; i++) {
        h ^= (uint8_t)utf8[i];
        h *= 1099511628211ULL;
    }
    return h ? h : 1ULL;
}

static uint64_t shape_hash_key(const char *utf8, int32_t len, uint32_t size_q, int32_t font_style) {
    uint64_t ui_hash = font_style_is_ui(font_style) ? atomic_load_explicit(&g_ui_font_hash, memory_order_acquire) : 0;
    return shape_hash_key_ui(utf8, len, size_q, font_style, ui_hash);
}

// One shaped glyph at x, y (points from the line's start): rasterized if it is new.
// Where the draw origin falls inside its device pixel. Glyph phases are taken from the absolute
// position (origin + x), so a glyph lands on the same pixel however its line is cut into runs: a
// terminal row recoloured one cell at a time stays still (#1453). Exact, not rounded: quarter-pixel
// phase edges sit on any power-of-two grid, and rounding there flips a phase.
static inline float origin_frac(float origin_x) {
    float o = origin_x * g_backing_scale;
    return o - floorf(o);
}

static inline bool shaped_glyph(CTFontRef font, CGGlyph id, float x, float y, float size_pt, float f, DiriShapedGlyph *out) {
    // 4-phase horizontal subpixel positioning (0.00, 0.25, 0.50, 0.75 device px)
    // preserves exact Apple SF Pro kerning with 1:1 Retina crispness!
    float sc = g_backing_scale, gx_px = f + x * sc, ix = floorf(gx_px);
    int32_t phase = (int32_t)floorf((gx_px - ix) * 4.0f + 0.5f);
    if (phase >= 4) { phase = 0; ix += 1.0f; }
    DiriGlyph dg = rasterize_glyph(font, id, size_pt, phase);
    if (!(dg.w > 0 && dg.h > 0)) return false;
    *out = (DiriShapedGlyph){
        .u0 = dg.u0, .v0 = dg.v0, .u1 = dg.u1, .v1 = dg.v1,
        .x = ((ix - f) / sc) + dg.bearing_x, .y = -y - dg.bearing_y, .w = dg.w, .h = dg.h,
    };
    return true;
}

static void shape_entry_fill(ShapeCacheEntry *e, const char *utf8, int32_t utf8_len, uint64_t sh, uint32_t sz_q, int32_t style, float origin_f, float width, const DiriShapedGlyph *glyphs, int32_t count) {
    e->hash = sh; e->origin_f = origin_f; e->size_q = sz_q; e->font_style = style; e->utf8_len = utf8_len; e->width = width;
    memcpy(e->utf8, utf8, (size_t)utf8_len);
    e->has_glyphs = count >= 0;
    e->glyph_count = count >= 0 ? count : 0;
    e->atlas_gen = count >= 0 ? g_atlas_gen : 0;
    if (count > 0) {
        uint32_t off = atomic_fetch_add_explicit(&g_shape_pool_used, (uint32_t)count, memory_order_relaxed);
        if (off + (uint32_t)count > SHAPE_GLYPH_POOL_CAP) {
            atomic_store_explicit(&g_shape_pool_used, (uint32_t)count, memory_order_relaxed);
            atomic_fetch_add_explicit(&g_shape_pool_gen, 1, memory_order_release);
            off = 0;
        }
        e->glyph_off = off;
        e->pool_gen = atomic_load_explicit(&g_shape_pool_gen, memory_order_acquire);
        memcpy(&g_shape_glyph_pool[off], glyphs, sizeof(DiriShapedGlyph) * (size_t)count);
    } else {
        e->glyph_off = 0;
        e->pool_gen = atomic_load_explicit(&g_shape_pool_gen, memory_order_acquire);
    }
}

int32_t diri_os_shape_text(
    const char *utf8,
    int32_t utf8_len,
    float size_pt,
    int32_t font_style,
    float origin_x,
    DiriShapedGlyph *out_glyphs,
    int32_t max_glyphs,
    float *out_width
) {
    if (out_width) *out_width = 0.0f;
    if (!utf8 || utf8_len <= 0) return 0;
    float of = out_glyphs && max_glyphs > 0 ? origin_frac(origin_x) : 0.0f;

    // Ultra-fast zero-ObjC Mono ASCII path for 120Hz terminal rendering (200x faster than CTLine!)
    if (font_style == 3 || font_style == 10) {
        bool all_ascii = true;
        for (int32_t i = 0; i < utf8_len; i++) {
            unsigned char b = (unsigned char)utf8[i];
            if (b < 0x20 || b > 0x7E) { all_ascii = false; break; }
        }
        if (all_ascii) {
            const MonoAsciiCache *mc = get_mono_ascii_cache(size_pt, font_style);
            if (mc) {
                for (int32_t i = 0; i < utf8_len; i++) {
                    unsigned char b = (unsigned char)utf8[i];
                    if (b != ' ' && mc->glyphs[b - 32] == 0) { all_ascii = false; break; }
                }
            }
            if (mc && all_ascii) {
                float adv = mc->advance;
                if (out_width) *out_width = adv * (float)utf8_len;
                if (!out_glyphs || max_glyphs <= 0) return 0;
                float sc = g_backing_scale, f = of;
                int32_t count = 0;
                for (int32_t i = 0; i < utf8_len && count < max_glyphs; i++) {
                    unsigned char b = (unsigned char)utf8[i];
                    if (b == ' ') continue;
                    CGGlyph gid = mc->glyphs[b - 32];
                    if (gid == 0) continue;
                    float gx_px = f + ((float)i * adv) * sc;
                    float ix = floorf(gx_px);
                    float frac = gx_px - ix;
                    int32_t phase = (int32_t)floorf(frac * 4.0f + 0.5f);
                    if (phase >= 4) { phase = 0; ix += 1.0f; }
                    DiriGlyph dg = rasterize_glyph(mc->font, gid, size_pt, phase);
                    if (dg.w > 0 && dg.h > 0) {
                        out_glyphs[count++] = (DiriShapedGlyph){
                            .u0 = dg.u0, .v0 = dg.v0, .u1 = dg.u1, .v1 = dg.v1,
                            .x = ((ix - f) / sc) + dg.bearing_x,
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
    bool can_cache = shape_cache_fits(utf8, utf8_len) && (g_atlas_tex != nil || !out_glyphs);
    bool use_word_cache = (font_style != 10); // terminal font can change at runtime; never poison disk width cache
    uint32_t sz_q = (uint32_t)(size_pt * 8.0f + 0.5f);
    uint64_t sh = 0;
    ShapeCacheEntry *slot_e = NULL;
    if (can_cache) {
        sh = shape_hash_key(utf8, utf8_len, sz_q, font_style);
        if (use_word_cache && (!out_glyphs || max_glyphs <= 0) && width_cache_get(sh, utf8_len, out_width)) return 0;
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
                if (e->has_glyphs && e->atlas_gen == g_atlas_gen && e->origin_f == of &&
                    e->pool_gen == atomic_load_explicit(&g_shape_pool_gen, memory_order_acquire)) {
                    if (out_width) *out_width = e->width;
                    int32_t n = e->glyph_count < max_glyphs ? e->glyph_count : max_glyphs;
                    if (n > 0) memcpy(out_glyphs, &g_shape_glyph_pool[e->glyph_off], sizeof(DiriShapedGlyph) * (size_t)n);
                    return n;
                }
                if (e->has_glyphs && e->atlas_gen == g_atlas_gen && e->origin_f != of &&
                    e->pool_gen == atomic_load_explicit(&g_shape_pool_gen, memory_order_acquire)) continue; // the same text at another pixel phase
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

    if (can_cache && use_word_cache && slot_e && out_glyphs && max_glyphs > 0) {
        float rx[RUN_MAX_GLYPHS], w; CGGlyph rg[RUN_MAX_GLYPHS];
        int32_t n = run_cache_get(sh, utf8_len, rx, rg);
        if (n >= 0 && n <= max_glyphs && width_cache_get(sh, utf8_len, &w)) {
            FONT_REF f = font_get(size_pt, font_style);
            uint32_t gen = g_atlas_gen;
            int32_t count = 0;
            for (int32_t i = 0; i < n; i++) if (shaped_glyph(f.font, rg[i], rx[i], 0, size_pt, of, &out_glyphs[count])) count++;
            if (out_width) *out_width = w;
            shape_entry_fill(slot_e, utf8, utf8_len, sh, sz_q, font_style, of, w, out_glyphs, g_atlas_gen == gen ? count : -1);
            return count;
        }
    }

    // Zero-ObjC CoreFoundation shaping: reuses cached CFDictionaryRef per font and wraps utf8 without copying.
    FONT_REF fr = font_get(size_pt, font_style);
    CTFontRef base_font = fr.font;
    CFDictionaryRef base_attrs = fr.attrs;
    if (!base_font || !base_attrs) return 0;

    CFStringRef cf_str = CFStringCreateWithBytesNoCopy(
        kCFAllocatorDefault, (const UInt8 *)utf8, (CFIndex)utf8_len,
        kCFStringEncodingUTF8, false, kCFAllocatorNull
    );
    if (!cf_str) return 0;
    if (CFStringGetLength(cf_str) == 0) { CFRelease(cf_str); return 0; }
    CFAttributedStringRef cf_attr = CFAttributedStringCreate(kCFAllocatorDefault, cf_str, base_attrs);
    if (!cf_attr) { CFRelease(cf_str); return 0; }
    CTLineRef line = CTLineCreateWithAttributedString(cf_attr);
    CFRelease(cf_attr);
    if (!line) { CFRelease(cf_str); return 0; }

    double line_w = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
    if (out_width) *out_width = (float)line_w;
    bool want_glyphs = (out_glyphs && max_glyphs > 0);
    if (can_cache && use_word_cache) {
        width_cache_put(sh, utf8_len, (float)line_w);
        if (!want_glyphs) run_cache_put(sh, utf8_len, line, base_font);
    }
    if (can_cache && !want_glyphs) {
        if (!use_word_cache && slot_e) shape_entry_fill(slot_e, utf8, utf8_len, sh, sz_q, font_style, of, (float)line_w, NULL, -1);
        CFRelease(line);
        CFRelease(cf_str);
        return 0;
    }

    uint32_t gen_before = g_atlas_gen;
    int32_t count = 0;
    bool truncated = false;
    if (want_glyphs) {
        CFArrayRef runs = CTLineGetGlyphRuns(line);
        CFIndex run_count = CFArrayGetCount(runs);
        for (CFIndex ri = 0; ri < run_count; ri++) {
            CTRunRef run = (CTRunRef)CFArrayGetValueAtIndex(runs, ri);
            CFIndex g_count = CTRunGetGlyphCount(run);
            if (g_count <= 0) continue;
            CTFontRef run_font = (CTFontRef)CFDictionaryGetValue(CTRunGetAttributes(run), kCTFontAttributeName);
            run_font = fallback_font_pinned(run_font ? run_font : base_font);

            CGGlyph stack_glyphs[128];
            CGPoint stack_pos[128];
            CGGlyph *g_ptr = (g_count <= 128) ? stack_glyphs : malloc(sizeof(CGGlyph) * (size_t)g_count);
            CGPoint *p_ptr = (g_count <= 128) ? stack_pos : malloc(sizeof(CGPoint) * (size_t)g_count);
            CTRunGetGlyphs(run, CFRangeMake(0, g_count), g_ptr);
            CTRunGetPositions(run, CFRangeMake(0, g_count), p_ptr);

            if (can_cache && use_word_cache && run_count == 1 && (run_font == base_font || CFEqual(run_font, base_font))) {
                run_cache_put_arrays(sh, utf8_len, g_ptr, p_ptr, g_count);
            }

            for (CFIndex gi = 0; gi < g_count; gi++) {
                if (count >= max_glyphs) {
                    truncated = true;
                    break;
                }
                if (shaped_glyph(run_font, g_ptr[gi], (float)p_ptr[gi].x, (float)p_ptr[gi].y, size_pt, of, &out_glyphs[count])) count++;
            }
            if (g_count > 128) {
                free(g_ptr);
                free(p_ptr);
            }
            CFRelease(run_font);
        }
    }
    CFRelease(line);
    CFRelease(cf_str);

    if (can_cache && slot_e) {
        bool keep = g_atlas_tex != nil && !truncated && count <= SHAPE_CACHE_MAX_GLYPHS && g_atlas_gen == gen_before;
        shape_entry_fill(slot_e, utf8, utf8_len, sh, sz_q, font_style, of, (float)line_w, out_glyphs, keep ? count : -1);
    }
    return count;
}

// Whether a line's glyphs are kept where they were last drawn (tests).
bool diri_os_line_kept(const char *utf8, int32_t len, float size_pt, int32_t style) {
    uint64_t h = shape_hash_key(utf8, len, (uint32_t)(size_pt * 8.0f + 0.5f), style);
    for (int i = 0; i < SHAPE_CACHE_CAP; i++) {
        const ShapeCacheEntry *e = &g_shape_cache[i];
        if (e->hash == h && e->utf8_len == len && e->has_glyphs && e->atlas_gen == g_atlas_gen) return true;
    }
    return false;
}

// Measures one word into the width cache from a background thread (width_warm.odin). UI styles only.
// With glyphs, its glyphs too. Returns false when it was there already.
bool diri_os_width_warm(const char *utf8, int32_t len, float size_pt, int32_t style, bool glyphs) {
    if (!utf8 || len <= 0 || !shape_cache_fits(utf8, len) || style < 0 || style > 9 || style == 3 || style == 6 || style == 7) return false;
    static _Thread_local struct { float size; int32_t style; CTFontRef font; CFDictionaryRef attrs; } fonts[8];
    static _Thread_local int next = 0;
    static _Thread_local uint32_t tl_ui_gen = 0;
    static _Thread_local uint64_t tl_ui_hash = 0;
    static _Thread_local char tl_ui_font[256] = {0};

    uint32_t cur_gen = atomic_load_explicit(&g_ui_font_gen, memory_order_acquire);
    if (tl_ui_gen != cur_gen) {
        for (int i = 0; i < 8; i++) {
            if (fonts[i].attrs) { CFRelease(fonts[i].attrs); fonts[i].attrs = NULL; }
            if (fonts[i].font) { CFRelease(fonts[i].font); fonts[i].font = NULL; }
            fonts[i].size = 0;
            fonts[i].style = 0;
        }
        next = 0;
        os_unfair_lock_lock(&g_ui_font_lock);
        strlcpy(tl_ui_font, g_ui_font, sizeof(tl_ui_font));
        tl_ui_hash = atomic_load_explicit(&g_ui_font_hash, memory_order_relaxed);
        tl_ui_gen = atomic_load_explicit(&g_ui_font_gen, memory_order_relaxed);
        os_unfair_lock_unlock(&g_ui_font_lock);
    }

    uint64_t h = shape_hash_key_ui(utf8, len, (uint32_t)(size_pt * 8.0f + 0.5f), style, tl_ui_hash);
    float rx[RUN_MAX_GLYPHS]; CGGlyph rg[RUN_MAX_GLYPHS];
    bool measured = width_cache_get(h, len, NULL);
    int32_t kept = glyphs ? run_cache_get(h, len, rx, rg) : -1;
    if (kept > 0) glyphs_ahead_add(rx, rg, kept, size_pt, style, tl_ui_gen);
    if (measured && (!glyphs || kept > 0)) return false;
    CTFontRef font = NULL;
    CFDictionaryRef attrs = NULL;
    for (int i = 0; i < 8 && !font; i++) {
        if (fonts[i].font && fonts[i].size == size_pt && fonts[i].style == style) {
            font = fonts[i].font;
            attrs = fonts[i].attrs;
        }
    }
    if (!font) {
        @autoreleasepool {
            font = make_ui_ct_font_family(font_size_drawn(size_pt), style, tl_ui_font);
            attrs = make_font_attrs(font);
        }
        if (fonts[next].attrs) CFRelease(fonts[next].attrs);
        if (fonts[next].font) CFRelease(fonts[next].font);
        fonts[next].size = size_pt; fonts[next].style = style; fonts[next].font = font; fonts[next].attrs = attrs;
        next = (next + 1) & 7;
    }
    if (!font || !attrs) return false;
    CFStringRef cf_str = CFStringCreateWithBytesNoCopy(
        kCFAllocatorDefault, (const UInt8 *)utf8, (CFIndex)len,
        kCFStringEncodingUTF8, false, kCFAllocatorNull
    );
    if (!cf_str) return false;
    if (CFStringGetLength(cf_str) == 0) { CFRelease(cf_str); return false; }
    CFAttributedStringRef cf_attr = CFAttributedStringCreate(kCFAllocatorDefault, cf_str, attrs);
    if (!cf_attr) { CFRelease(cf_str); return false; }
    CTLineRef line = CTLineCreateWithAttributedString(cf_attr);
    CFRelease(cf_attr);
    if (!line) { CFRelease(cf_str); return false; }
    if (atomic_load_explicit(&g_ui_font_gen, memory_order_acquire) != tl_ui_gen) {
        CFRelease(line);
        CFRelease(cf_str);
        return false;
    }
    if (!measured) width_cache_put(h, len, (float)CTLineGetTypographicBounds(line, NULL, NULL, NULL));
    if (glyphs) {
        run_cache_put(h, len, line, font);
        int32_t n = run_cache_get(h, len, rx, rg);
        if (n > 0) glyphs_ahead_add(rx, rg, n, size_pt, style, tl_ui_gen);
    }
    CFRelease(line);
    CFRelease(cf_str);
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
    FONT_REF fr = font_get(size_pt, font_style);
    return (float)(CTFontGetAscent(fr.font) + CTFontGetDescent(fr.font) + CTFontGetLeading(fr.font));
}

static void set_custom_mono_font(char *dst, size_t dst_cap, int32_t style, const char *family) {
    char next[256] = {0};
    if (family && family[0]) {
        strlcpy(next, family, sizeof(next));
    }
    if (strcmp(dst, next) == 0) return;
    strlcpy(dst, next, dst_cap);
    os_unfair_lock_lock(&g_font_cache_lock);
    int out = 0;
    for (int i = 0; i < g_font_cache_count; i++) {
        if ((g_font_cache[i].key & 0xF) == (uint32_t)(style & 0xF)) font_cache_entry_release(&g_font_cache[i]);
        else g_font_cache[out++] = g_font_cache[i];
    }
    g_font_cache_count = out;
    os_unfair_lock_unlock(&g_font_cache_lock);
    font_color_cache_clear();
    for (int i = 0; i < 8; i++) {
        if (g_mono_ascii[i].style == style) {
            g_mono_ascii[i].valid = false;
            if (g_mono_ascii[i].font) CFRelease(g_mono_ascii[i].font);
            g_mono_ascii[i].font = NULL;
        }
    }
    for (int i = 0; i < SHAPE_CACHE_CAP; i++) {
        if (g_shape_cache[i].font_style == style) g_shape_cache[i].hash = 0;
    }
    if (g_atlas_tex) atlas_reset();
    diri_os_request_render();
}

void diri_os_set_terminal_font(const char *family) {
    set_custom_mono_font(g_term_font, sizeof(g_term_font), 10, family);
}

void diri_os_set_code_font(const char *family) {
    set_custom_mono_font(g_code_font, sizeof(g_code_font), 3, family);
}

void diri_os_set_ui_font(const char *family) {
    char next[256] = {0};
    if (family && family[0]) {
        strlcpy(next, family, sizeof(next));
    }
    os_unfair_lock_lock(&g_ui_font_lock);
    if (strcmp(g_ui_font, next) == 0) {
        os_unfair_lock_unlock(&g_ui_font_lock);
        return;
    }
    strlcpy(g_ui_font, next, sizeof(g_ui_font));
    atomic_store_explicit(&g_ui_font_hash, ui_font_family_hash(next), memory_order_relaxed);
    atomic_fetch_add_explicit(&g_ui_font_gen, 1, memory_order_release);
    os_unfair_lock_unlock(&g_ui_font_lock);

    os_unfair_lock_lock(&g_font_cache_lock);
    int out = 0;
    for (int i = 0; i < g_font_cache_count; i++) {
        uint32_t st = g_font_cache[i].key & 0xF;
        if (font_style_is_ui((int32_t)st)) font_cache_entry_release(&g_font_cache[i]);
        else g_font_cache[out++] = g_font_cache[i];
    }
    g_font_cache_count = out;
    os_unfair_lock_unlock(&g_font_cache_lock);
    font_color_cache_clear();
    for (int i = 0; i < SHAPE_CACHE_CAP; i++) g_shape_cache[i].hash = 0;
    for (int i = 0; i < WIDTH_CACHE_CAP; i++) atomic_store_explicit(&g_width_cache[i].val, 0, memory_order_relaxed);
    os_unfair_lock_lock(&g_run_pool_lock);
    for (int i = 0; i < RUN_CACHE_CAP; i++) atomic_store_explicit(&g_run_cache[i].val, 0, memory_order_relaxed);
    g_run_pool_at = 0;
    g_run_pool_end = ATLAS_RUN_POOL_MAX_U32;
    atomic_store_explicit(&g_atlas_runs_n, 0, memory_order_relaxed);
    atomic_store_explicit(&g_atlas_runs_pool_u32, 0, memory_order_relaxed);
    os_unfair_lock_unlock(&g_run_pool_lock);
    glyphs_ahead_clear();
    if (g_atlas_tex) atlas_reset();
    g_traffic_lights_reposition = true;
    diri_os_request_render();
}

static bool mac_font_name_looks_terminal(NSString *fam) {
    static NSArray<NSString *> *hints = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        hints = @[
            @"Mono", @"NF", @"Nerd", @"Powerline", @"Meslo", @"Hack", @"Iosevka", @"Fira",
            @"Code", @"Console", @"Term", @"Fixed", @"Courier", @"Cascadia", @"Caskaydia",
            @"Berkeley", @"Pragmata", @"Inconsolata", @"Input", @"Maple", @"Victor",
            @"Commit", @"Geist", @"JetBrains", @"Zed", @"Lilex", @"Blex", @"Sauce", @"Menlo", @"Monaco"
        ];
    });
    for (NSString *h in hints) {
        if ([fam rangeOfString:h options:NSCaseInsensitiveSearch].location != NSNotFound) return true;
    }
    return false;
}

static bool mac_desc_is_ascii_fixed(CTFontDescriptorRef desc) {
    CTFontRef ct = CTFontCreateWithFontDescriptor(desc, 14.0, NULL);
    if (!ct) return false;
    UniChar chars[4] = { 'i', 'M', 'l', 'W' };
    CGGlyph glyphs[4] = {0};
    CGSize advs[4] = {{0, 0}};
    bool ok = false;
    if (CTFontGetGlyphsForCharacters(ct, chars, glyphs, 4) &&
        glyphs[0] && glyphs[1] && glyphs[2] && glyphs[3]) {
        CTFontGetAdvancesForGlyphs(ct, kCTFontOrientationHorizontal, glyphs, advs, 4);
        ok = advs[1].width > 1.0 &&
             fabs(advs[0].width - advs[1].width) < 0.08 &&
             fabs(advs[2].width - advs[3].width) < 0.08;
    }
    CFRelease(ct);
    return ok;
}

int32_t diri_os_list_fonts(char *out_buf, int32_t cap) {
    if (!out_buf || cap <= 1) return 0;
    @autoreleasepool {
        CTFontCollectionRef coll = CTFontCollectionCreateFromAvailableFonts(NULL);
        if (!coll) { out_buf[0] = '\0'; return 0; }
        CFArrayRef descs = CTFontCollectionCreateMatchingFontDescriptors(coll);
        CFRelease(coll);
        if (!descs) { out_buf[0] = '\0'; return 0; }

        NSMutableDictionary<NSString *, NSNumber *> *isMono = [NSMutableDictionary dictionaryWithCapacity:256];
        NSMutableDictionary<NSString *, id> *sampleDesc = [NSMutableDictionary dictionaryWithCapacity:256];
        CFIndex n = CFArrayGetCount(descs);
        for (CFIndex i = 0; i < n; i++) {
            CTFontDescriptorRef d = (CTFontDescriptorRef)CFArrayGetValueAtIndex(descs, i);
            CFStringRef cfFam = CTFontDescriptorCopyAttribute(d, kCTFontFamilyNameAttribute);
            if (!cfFam) continue;
            NSString *fam = (__bridge_transfer NSString *)cfFam;
            if (fam.length == 0 || [fam hasPrefix:@"."]) continue;
            bool mono = false;
            CFDictionaryRef traits = CTFontDescriptorCopyAttribute(d, kCTFontTraitsAttribute);
            if (traits) {
                CFNumberRef sym = CFDictionaryGetValue(traits, kCTFontSymbolicTrait);
                uint32_t mask = 0;
                if (sym && CFNumberGetValue(sym, kCFNumberSInt32Type, &mask)) {
                    mono = (mask & kCTFontTraitMonoSpace) != 0;
                }
                CFRelease(traits);
            }
            NSNumber *prev = isMono[fam];
            if (!prev) {
                isMono[fam] = @(mono);
                if (!mono) sampleDesc[fam] = (__bridge id)d;
            } else if (mono && !prev.boolValue) {
                isMono[fam] = @YES;
                [sampleDesc removeObjectForKey:fam];
            }
        }
        // Catch Nerd Fonts / Powerline fonts whose OpenType isFixedPitch is 0 due to wide icon glyphs.
        for (NSString *fam in sampleDesc) {
            if (!mac_font_name_looks_terminal(fam)) continue;
            CTFontDescriptorRef d = (__bridge CTFontDescriptorRef)sampleDesc[fam];
            if (mac_desc_is_ascii_fixed(d)) isMono[fam] = @YES;
        }
        CFRelease(descs);

        NSArray<NSString *> *sorted = [[isMono allKeys] sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
        int32_t pos = 0;
        for (NSString *fam in sorted) {
            const char *u = [fam UTF8String];
            if (!u || !u[0]) continue;
            int32_t ulen = (int32_t)strlen(u);
            if (pos + 2 + ulen + 1 >= cap) break;
            out_buf[pos++] = isMono[fam].boolValue ? 'M' : 'P';
            out_buf[pos++] = '\t';
            memcpy(out_buf + pos, u, (size_t)ulen);
            pos += ulen;
            out_buf[pos++] = '\n';
        }
        out_buf[pos] = '\0';
        return pos;
    }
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

#include "icons.inc.h"

bool diri_os_agent_logo(int32_t logo_id, float size_pt, DiriGlyph *out_glyph) {
    if (!out_glyph || !g_atlas_tex || size_pt < 4.0f) return false;
    atlas_ensure_nonvolatile();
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
    uint8_t *r8 = malloc(npix * ATLAS_BPP);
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
            r8[p * 2] = r8[p * 2 + 1] = (uint8_t)(255 - ((77 * r + 150 * g + 29 * b) >> 8)); // one shape for either ink
        }
        [g_atlas_tex replaceRegion:MTLRegionMake2D((NSUInteger)g_atlas_x, (NSUInteger)g_atlas_y, (NSUInteger)px, (NSUInteger)px)
                       mipmapLevel:0
                         withBytes:r8
                       bytesPerRow:(NSUInteger)px * ATLAS_BPP];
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

    // Re-probe insert slot in case atlas_reset() or atlas_evict_color_glyphs() mutated g_glyphs.
    slot = glyph_table_slot(key);
    for (int i = 0; i < 64; i++) {
        uint32_t idx = (slot + (uint32_t)i) & (GLYPH_TABLE_CAP - 1);
        if (!g_glyphs[idx].occupied || g_glyphs[idx].key == key) {
            slot = idx;
            break;
        }
    }
    bool was_occupied = g_glyphs[slot].occupied;
    g_glyphs[slot].key = key;
    g_glyphs[slot].glyph = out;
    g_glyphs[slot].last_used = g_frame_serial;
    g_glyphs[slot].occupied = true;
    if (!was_occupied) g_atlas_count++;
    atlas_meta_record_raw(key, out);
    *out_glyph = out;
    return true;
}

bool diri_os_ui_icon(int32_t icon_id, float size_pt, DiriGlyph *out_glyph) {
    if (!out_glyph || !g_atlas_tex || size_pt < 4.0f) return false;
    atlas_ensure_nonvolatile();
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
    uint8_t *r8 = malloc(npix * ATLAS_BPP);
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
            r8[p * 2] = r8[p * 2 + 1] = (uint8_t)(255 - ((77 * r + 150 * g + 29 * b) >> 8)); // one shape for either ink
        }
        [g_atlas_tex replaceRegion:MTLRegionMake2D((NSUInteger)g_atlas_x, (NSUInteger)g_atlas_y, (NSUInteger)px, (NSUInteger)px)
                       mipmapLevel:0
                         withBytes:r8
                       bytesPerRow:(NSUInteger)px * ATLAS_BPP];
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

    // Re-probe insert slot in case atlas_reset() or atlas_evict_color_glyphs() mutated g_glyphs.
    slot = glyph_table_slot(key);
    for (int i = 0; i < 64; i++) {
        uint32_t idx = (slot + (uint32_t)i) & (GLYPH_TABLE_CAP - 1);
        if (!g_glyphs[idx].occupied || g_glyphs[idx].key == key) {
            slot = idx;
            break;
        }
    }
    bool was_occupied = g_glyphs[slot].occupied;
    g_glyphs[slot].key = key;
    g_glyphs[slot].glyph = out;
    g_glyphs[slot].last_used = g_frame_serial;
    g_glyphs[slot].occupied = true;
    if (!was_occupied) g_atlas_count++;
    atlas_meta_record_raw(key, out);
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
        case 47: return DIRI_KEY_PERIOD;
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
        case 3: return DIRI_KEY_F;
        case 5: return DIRI_KEY_G;
        case 1: return DIRI_KEY_S;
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

// Same extensions as attachment_is_image / attachment_is_video (agent_runner.odin).
static bool drag_path_is_image(NSString *path) {
    NSString *ext = path.pathExtension.lowercaseString;
    return [@[@"png", @"jpg", @"jpeg", @"webp", @"gif", @"bmp", @"heic"] containsObject:ext];
}

static bool drag_path_is_video(NSString *path) {
    NSString *ext = path.pathExtension.lowercaseString;
    return [@[@"mp4", @"mov", @"m4v", @"webm", @"mkv"] containsObject:ext];
}

static DiriDragPayload drag_payload_from_pasteboard(NSPasteboard *pb, bool from_chat) {
    DiriDragPayload pl = {.from_chat = from_chat};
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
        if (++n > 128) break; // composer caps at 100 attachments; the rest only count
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
        } else if (drag_path_is_video(u.path)) {
            if (warmed < 8) {
                diri_os_image_slot(u.path.UTF8String, NULL, NULL, NULL, NULL, NULL, NULL);
                warmed++;
            }
        }
    }
    return pl;
}

// Only the pointer image comes from the atlas (including a video's poster).
// Reading the file again here could stall the drag on a large screenshot.
static NSImage *media_drag_preview(NSString *path) {
    img_atlas_ensure_nonvolatile();
    for (int i = 0; g_img_tex && i < MAX_CACHED_IMAGES; i++) {
        ImageCacheEntry *im = &g_img_cache[i];
        if (im->state != 2 || strcmp(im->url, path.UTF8String) != 0) continue;
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
            pixelsWide:im->pw pixelsHigh:im->ph bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES
            isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:im->pw * 4 bitsPerPixel:32];
        if (!rep.bitmapData) break;
        [g_img_tex getBytes:rep.bitmapData bytesPerRow:rep.bytesPerRow
                 fromRegion:MTLRegionMake2D(im->px, im->py, im->pw, im->ph) mipmapLevel:0];
        return [[NSImage alloc] initWithCGImage:rep.CGImage size:NSZeroSize];
    }
    return [NSWorkspace.sharedWorkspace iconForFile:path]; // still loading, or no playable poster
}

// Called only for a left-button drag. The path belongs to the press in media_drag.odin.
extern const char *diri_media_drag_path(float x, float y);
static NSDraggingItem *media_drag_item(NSPoint point) {
    const char *file = diri_media_drag_path(point.x / g_ui_zoom, point.y / g_ui_zoom);
    if (!file) return nil;
    NSString *path = [NSString stringWithUTF8String:file];
    if (!path) return nil;
    NSDraggingItem *item = [[NSDraggingItem alloc] initWithPasteboardWriter:[NSURL fileURLWithPath:path isDirectory:NO]];
    NSImage *preview = media_drag_preview(path);
    NSSize size = preview.size;
    CGFloat scale = fmin(1, 112 / fmax(1, fmax(size.width, size.height)));
    CGFloat w = fmax(1, round(size.width * scale)), h = fmax(1, round(size.height * scale));
    [item setDraggingFrame:NSMakeRect(point.x - w / 2, point.y - h / 2, w, h) contents:preview];
    return item;
}

// Archived rows crumbling (archive_dissolve.odin): Uniforms in shader.metal. The app sets them for
// the frame it just built; with no row dissolving dissolve_n is 0 and the shader does one compare.
#define DIRI_DISSOLVE_MAX 16
typedef struct {
    float viewport[2];
    float scale;
    float dissolve_n;
    float origin[2];
    float sharp_fade[2];
    float sharp_fade_top[4]; // y_end, ramp_h, retina (glyph ink, shader.metal glyph_ink), 0
    float ember[4];
    float dissolve[DIRI_DISSOLVE_MAX][8];
} DiriUniforms;
static float g_dissolve[DIRI_DISSOLVE_MAX][8];
static float g_dissolve_ember[4];
static int32_t g_dissolve_n;

void diri_os_dissolve_set(const float *rows, int32_t n, const float *ember) {
    if (n < 0) n = 0;
    if (n > DIRI_DISSOLVE_MAX) n = DIRI_DISSOLVE_MAX;
    if (n > 0) memcpy(g_dissolve, rows, sizeof(float) * 8 * (size_t)n);
    if (ember) memcpy(g_dissolve_ember, ember, sizeof(g_dissolve_ember));
    g_dissolve_n = n;
}

static DiriUniforms diri_uniforms(float logical_w, float logical_h, float sc) {
    DiriUniforms u = {{logical_w, logical_h}, sc, (float)g_dissolve_n, {0, 0}, {0, 0}, {0, 0, sc >= 1.5f ? 1.0f : 0.0f, 0}, {0, 0, 0, 0}, {{0}}};
    if (g_dissolve_n > 0) {
        memcpy(u.ember, g_dissolve_ember, sizeof(u.ember));
        memcpy(u.dissolve, g_dissolve, sizeof(float) * 8 * (size_t)g_dissolve_n);
    }
    return u;
}

bool diri_metal_build_cached_psos(id<MTLDevice> dev, const char *tag, const unsigned char *metallib_bytes, unsigned int metallib_len, MTLRenderPipelineDescriptor * const *descs, id<MTLRenderPipelineState> __strong *out_psos, int count);
static void bind_quad_pipeline(id<MTLRenderCommandEncoder> enc, id<MTLBuffer> quad_buf, const DiriUniforms *uniforms, id<MTLTexture> vtex) {
    [enc setRenderPipelineState:g_pipeline];
    [enc setVertexBuffer:quad_buf offset:0 atIndex:0];
    [enc setVertexBytes:uniforms length:sizeof(*uniforms) atIndex:1];
    [enc setFragmentTexture:g_atlas_tex atIndex:0];
    [enc setFragmentSamplerState:g_sampler atIndex:0];
    [enc setFragmentTexture:(g_img_tex ? g_img_tex : g_img_placeholder_tex) atIndex:1];
    [enc setFragmentTexture:(g_snap_tex ? g_snap_tex : g_img_placeholder_tex) atIndex:2];
    [enc setFragmentTexture:(vtex ? vtex : g_img_placeholder_tex) atIndex:3];
    [enc setFragmentSamplerState:g_img_sampler atIndex:1];
    [enc setFragmentTexture:(g_zoom_tex ? g_zoom_tex : g_img_placeholder_tex) atIndex:4];
    [enc setFragmentSamplerState:(g_zoom_sampler ? g_zoom_sampler : g_img_sampler) atIndex:2];
}

#include "big_quads.inc.m"
#include "over_pages.inc.m"

// The app's quads into `target`, then whatever `over` adds in the same pass.
static void encode_quads(id<MTLCommandBuffer> cb, id<MTLTexture> target, MTLClearColor clear, id<MTLBuffer> quad_buf, int32_t quad_count, float logical_w, float logical_h, float sc, void (^over)(id<MTLRenderCommandEncoder>)) {
    id<MTLTexture> vtex = diri_os_video_texture();
    id<MTLTexture> img_tex = g_img_tex ? g_img_tex : g_img_placeholder_tex;
    id<MTLTexture> snap_tex = g_snap_tex ? g_snap_tex : g_img_placeholder_tex;
    id<MTLTexture> vid_tex = vtex ? vtex : g_img_placeholder_tex;
    id<MTLTexture> zoom_tex = g_zoom_tex ? g_zoom_tex : g_img_placeholder_tex;
    id<MTLSamplerState> zoom_samp = g_zoom_sampler ? g_zoom_sampler : g_img_sampler;

    // Progressive bottom blur behind scrolled chat composers (composer_blur_bridge.m):
    // encode tiny strip-only prepasses BEFORE starting the main drawable render pass so the
    // main swapchain stays single-pass and framebufferOnly = YES.
    int32_t blur_n = 0;
    if (quad_count > 0 && diri_cblur_count() > 0) {
        uint64_t blur_tex_gen = vtex ? 0ULL : ((((uint64_t)g_atlas_gen << 32) | (uint64_t)g_atlas_count) ^ ((uint64_t)g_img_gen << 17) ^ 1ULL);
        if (diri_cblur_encode_prepasses(cb, g_device, g_pipeline, quad_buf,
                                        g_atlas_tex, g_sampler, img_tex, g_img_sampler,
                                        snap_tex, vid_tex, zoom_tex, zoom_samp, sc, blur_tex_gen)) {
            blur_n = diri_cblur_count();
        }
    }

    // Pure single-pass Metal Liquid Glass backdrops (glass_bridge.m):
    // encodes tiny 0.5x/0.25x-logical private blur backdrops into the SAME async command buffer
    // before the main pass starts, then draws glass surfaces in exact painter's order below.
    int32_t glass_n = 0;
    if (quad_count > 0 && diri_glass_surface_count() > 0) {
        const DiriQuad *quads_ptr = (const DiriQuad *)[quad_buf contents];
        glass_n = diri_glass_encode_backdrops(cb, g_device, g_pipeline, quad_buf,
                                              quads_ptr, quad_count,
                                              g_atlas_tex, g_sampler, img_tex, g_img_sampler,
                                              snap_tex, vid_tex, zoom_tex, zoom_samp,
                                              clear, logical_w, logical_h, sc, g_dark_chrome);
    }

    // A send that turned into something (surprise_bridge.m): the composer and the message into pictures of
    // their own; the window draws around them.
    const DiriSurFrame *sur = quad_count > 0 ? diri_sur_frame() : NULL;
    if (sur) {
        const DiriUniforms su = diri_uniforms(logical_w, logical_h, sc);
        if (!diri_sur_encode_pre(cb, g_device, sc, ^(id<MTLRenderCommandEncoder> e, const float *r, int32_t q0, int32_t q1) {
                DiriUniforms u = su;
                u.viewport[0] = r[2];
                u.viewport[1] = r[3];
                u.origin[0] = r[0];
                u.origin[1] = r[1];
                bind_quad_pipeline(e, quad_buf, &u, vtex);
                draw_quads_plain(e, q0, q1);
            })) sur = NULL;
    }

    int32_t soft[20][2], soft_n = 0;
    bool soft_fits = blur_n <= 16;
    for (int32_t i = 0; i < blur_n && soft_fits; i++) {
        const DiriComposerBlurRegion *r = diri_cblur_region(i);
        if (r) { soft[soft_n][0] = r->q0; soft[soft_n++][1] = r->q1; }
    }
    if (sur) { // drawn from its picture, and not where it lies: it hides nothing
        soft[soft_n][0] = sur->box0; soft[soft_n++][1] = sur->box1;
        soft[soft_n][0] = sur->note0; soft[soft_n++][1] = sur->note1;
    }
    big_plan((const DiriQuad *)[quad_buf contents], soft_fits ? quad_count : 0, target.width, target.height, sc, soft, soft_n);

    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = clear;
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    if (quad_count > 0) {
        DiriUniforms uniforms = diri_uniforms(logical_w, logical_h, sc);
        bind_quad_pipeline(enc, quad_buf, &uniforms, vtex);
        g_span = (QuadSpan){ .sur = sur, .buf = quad_buf, .vtex = vtex, .u = &uniforms };
        if (blur_n <= 0 && glass_n <= 0) {
            draw_quad_span(enc, 0, quad_count);
        } else {
            // Interleave progressive composer-blur regions [r->q0, r->q1) and Liquid Glass
            // surfaces (sorted by q_at) in exact painter's order inside the single main pass.
            int32_t cursor = 0;
            int32_t bi = 0;
            int32_t gi = 0;
            while (bi < blur_n || gi < glass_n) {
                const DiriComposerBlurRegion *br = (bi < blur_n) ? diri_cblur_region(bi) : NULL;
                const DiriGlassSurface *gs = (gi < glass_n) ? diri_glass_surface_at(gi) : NULL;
                int32_t next_b = br ? br->q0 : (quad_count + 1);
                int32_t next_g = gs ? gs->q_at : (quad_count + 1);

                if (br && next_b <= next_g) {
                    // Group consecutive blur regions sharing the same chat quad range [q0, q1)
                    // (e.g., top header progressive blur + bottom composer blur on the same pane).
                    int32_t bi_end = bi + 1;
                    while (bi_end < blur_n) {
                        const DiriComposerBlurRegion *nb = diri_cblur_region(bi_end);
                        if (!nb || nb->q0 != br->q0 || nb->q1 != br->q1) break;
                        bi_end++;
                    }
                    int32_t q0 = br->q0 < cursor ? cursor : (br->q0 > quad_count ? quad_count : br->q0);
                    int32_t q1 = br->q1 < q0 ? q0 : (br->q1 > quad_count ? quad_count : br->q1);
                    if (q0 > cursor) {
                        draw_quad_span(enc, cursor, q0);
                        cursor = q0;
                    }
                    if (q1 > cursor) {
                        DiriUniforms cu = uniforms;
                        for (int32_t k = bi; k < bi_end; k++) {
                            const DiriComposerBlurRegion *kr = diri_cblur_region(k);
                            if (!kr) continue;
                            if (kr->top_strength > 0.001f) {
                                cu.sharp_fade_top[0] = kr->draw[1] + kr->draw[3];
                                cu.sharp_fade_top[1] = kr->crossfade_h;
                            } else {
                                cu.sharp_fade[0] = kr->draw[1];
                                cu.sharp_fade[1] = kr->crossfade_h;
                            }
                        }
                        [enc setVertexBytes:&cu length:sizeof(cu) atIndex:1];
                        g_span.u = &cu;
                        while (gi < glass_n) {
                            const DiriGlassSurface *igs = diri_glass_surface_at(gi);
                            if (!igs || igs->q_at >= q1) break;
                            int32_t gq = igs->q_at < cursor ? cursor : igs->q_at;
                            if (gq > cursor) {
                                draw_quad_span(enc, cursor, gq);
                                cursor = gq;
                            }
                            diri_glass_draw_surface(enc, gi, logical_w, logical_h, g_dark_chrome);
                            bind_quad_pipeline(enc, quad_buf, &cu, vtex);
                            gi++;
                        }
                        if (q1 > cursor) {
                            draw_quad_span(enc, cursor, q1);
                            cursor = q1;
                        }
                        g_span.u = &uniforms;
                    }
                    for (int32_t k = bi; k < bi_end; k++) {
                        diri_cblur_draw_composite(enc, k, logical_w, logical_h);
                    }
                    if (cursor < quad_count || bi_end < blur_n || gi < glass_n) {
                        bind_quad_pipeline(enc, quad_buf, &uniforms, vtex);
                    }
                    bi = bi_end;
                } else if (gs) {
                    int32_t q_at = gs->q_at < cursor ? cursor : (gs->q_at > quad_count ? quad_count : gs->q_at);
                    if (q_at > cursor) {
                        draw_quad_span(enc, cursor, q_at);
                        cursor = q_at;
                    }
                    diri_glass_draw_surface(enc, gi, logical_w, logical_h, g_dark_chrome);
                    if (cursor < quad_count || bi < blur_n || gi + 1 < glass_n) {
                        bind_quad_pipeline(enc, quad_buf, &uniforms, vtex);
                    }
                    gi++;
                } else {
                    break;
                }
            }
            if (quad_count > cursor) {
                draw_quad_span(enc, cursor, quad_count);
            }
        }
        sur_layers(enc, INT32_MAX);
        g_span = (QuadSpan){0};
    }
    if (over) over(enc);
    [enc endEncoding];
}

// One frame of the window. Straight to `target`, unless the welcome's closing wave is out
// (wave_bridge.m): it keeps the welcome's last frame, then draws the app through a picture.
static void encode_frame(id<MTLCommandBuffer> cb, id<MTLTexture> target, MTLClearColor clear, id<MTLBuffer> quad_buf, int32_t quad_count, float logical_w, float logical_h, float sc) {
    if (diri_wave_mode() == DIRI_WAVE_OFF) {
        // A moment of the screensaver (ribbon_fx_bridge.m): the ribbon into a picture, the moment draws the window.
        id<MTLTexture> ribbon = diri_ribbon_fx_picture(g_device, target.width, target.height);
        if (ribbon) {
            encode_quads(cb, ribbon, clear, quad_buf, quad_count, logical_w, logical_h, sc, nil);
            encode_quads(cb, target, clear, quad_buf, 0, logical_w, logical_h, sc, ^(id<MTLRenderCommandEncoder> enc) { diri_ribbon_fx_draw(enc); });
            return;
        }
        // A file drag's lens (drop_lens_bridge.m): the app into a picture, the lens draws the window.
        id<MTLTexture> lens = diri_lens_picture(g_device, target.width, target.height);
        if (lens) {
            encode_quads(cb, lens, clear, quad_buf, quad_count, logical_w, logical_h, sc, nil);
            NSUInteger LW = target.width, LH = target.height;
            encode_quads(cb, target, MTLClearColorMake(0, 0, 0, 0), quad_buf, 0, logical_w, logical_h, sc, ^(id<MTLRenderCommandEncoder> enc) { diri_lens_draw(enc, LW, LH, logical_w); });
            return;
        }
        encode_quads(cb, target, clear, quad_buf, quad_count, logical_w, logical_h, sc, nil);
        return;
    }
    NSUInteger W = target.width, H = target.height;
    id<MTLTexture> picture = diri_wave_picture(g_device, W, H);
    if (picture) {
        encode_quads(cb, picture, clear, quad_buf, quad_count, logical_w, logical_h, sc, nil);
        diri_wave_picture_done(cb);
    }
    int mode = diri_wave_mode(); // taking the picture can end the wave
    if (mode == DIRI_WAVE_PICTURES) {
        encode_quads(cb, target, MTLClearColorMake(0, 0, 0, 0), quad_buf, 0, logical_w, logical_h, sc, ^(id<MTLRenderCommandEncoder> enc) { diri_wave_draw(g_device, enc, W, H); });
    } else if (mode == DIRI_WAVE_COLOUR) {
        encode_quads(cb, target, clear, quad_buf, quad_count, logical_w, logical_h, sc, ^(id<MTLRenderCommandEncoder> enc) { diri_wave_draw(g_device, enc, W, H); });
    } else {
        encode_quads(cb, target, clear, quad_buf, quad_count, logical_w, logical_h, sc, nil);
    }
    diri_wave_frame_done();
}

#define DIRI_MAX_SEAMS 16
static float g_seams[DIRI_MAX_SEAMS][5];
static int g_seam_count = 0;

void diri_os_wave_prepare(void) { diri_wave_prepare(g_device); }
void diri_os_ribbon_fx_prepare(void) { diri_ribbon_fx_prepare(g_device); }
void diri_os_surprise_prepare(const int32_t *progs, int32_t n) { diri_sur_prepare(g_device, progs, n); }
void diri_os_lens_prepare(void) { diri_lens_prepare(g_device); }


@interface DiriMetalView : NSView <NSTextInputClient, NSDraggingDestination, NSDraggingSource> {
    CAMetalLayer *_layer;
    DiriEvQueue _evq;          // events since the last frame took them
    CADisplayLink *_link;      // vsync-aligned frames for animation, scroll and pointer streams
    int32_t _link_fps;
    BOOL _anim_on;             // last frame asked for more animation frames
    BOOL _needs_frame;         // input/data arrived; render on the next vsync
    int32_t _trigger;          // what drove the frame being rendered (DIRI_TRIGGER_*)
    BOOL _drain;               // sit out the next link tick: the drawable queue is full
    double _last_drain_ms;
    double _last_frame_ms;     // when the last frame ran: paces the link
    double _frame_s;           // the last frame's own time, diri_os_media_time's clock: what dt is measured on
    double _vsync_s;           // the link tick driving the next frame (CADisplayLink.timestamp); 0: none is
    NSString *_marked_text;
    NSRange _marked_selected_range;
    float _last_ime_rect[4];
    BOOL _handled_ime_text;
    BOOL _ime_passed_command; // the input method committed text and then asked for the key's own command
    BOOL _hidden_tick_pending; // window off screen: run app_frame without presenting
    double _last_input_ms;     // last scroll/pointer/drag event (holds the link at full rate)
    int32_t _display_fps;      // screen's maximum refresh rate (120 on ProMotion)
    BOOL _input_render_pending; // a direct input render is scheduled for the next vsync slot
    BOOL _data_frame;          // the pending frame is for streamed data or a timer, not for input
    BOOL _idle_relief_pending; // debounced malloc_zone_pressure_relief when the display link pauses
    double _last_relief_ms;
}
- (void)renderNow:(double)input_start_ms;
- (void)renderPendingInput;
- (void)dispatchSyntheticKey:(int32_t)key mods:(uint32_t)mods;
- (void)dispatchSyntheticKey:(int32_t)key mods:(uint32_t)mods phase:(int32_t)phase;
- (void)pushEvent:(DiriEvent)ev;
- (void)commitComposition;
- (bool)runFrame:(BOOL)again w:(float)w h:(float)h quads:(DiriQuad *)quads count:(int32_t *)count bg:(float *)bg dark:(bool *)dark;
- (bool)drawFrame:(BOOL)again w:(float)w h:(float)h quads:(DiriQuad *)quads count:(int32_t *)count bg:(float *)bg dark:(bool *)dark;
- (void)requestInputFrame;
- (void)requestFrame;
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
        _frame_s = CACurrentMediaTime();
        _marked_text = @"";
        _marked_selected_range = NSMakeRange(0, 0);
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

- (NSDragOperation)draggingSession:(NSDraggingSession *)session sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
    return NSDragOperationCopy; // both inside Diri and out, even on the same volume
}

- (BOOL)ignoreModifierKeysForDraggingSession:(NSDraggingSession *)session { return YES; }

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    DiriDragPayload pl = drag_payload_from_pasteboard(sender.draggingPasteboard, sender.draggingSource == self);
    if (pl.items <= 0) return NSDragOperationNone;
    g_drag_payload = pl;
    g_drag_gen++;
    NSPoint p = [self convertPoint:[sender draggingLocation] fromView:nil];
    DiriEvent ev = { .kind = DIRI_EV_DRAG_UPDATE, .x = (float)(p.x / g_ui_zoom), .y = (float)(p.y / g_ui_zoom), .key = (int32_t)pl.items };
    [self pushEvent:ev];
    [self renderNow:now_ms()]; // synchronous: AppKit wants the answer now, and the frame finds it (g_drop_accept)
    return g_drop_accept ? NSDragOperationCopy : NSDragOperationNone;
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender {
    NSPoint p = [self convertPoint:[sender draggingLocation] fromView:nil];
    float lx = (float)(p.x / g_ui_zoom);
    float ly = (float)(p.y / g_ui_zoom);
    DiriEvent *last = diri_evq_last(&_evq, DIRI_EV_DRAG_UPDATE);
    if (last) {
        last->x = lx;
        last->y = ly;
        last->timestamp_s = CACurrentMediaTime();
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
    [self requestInputFrame]; // exited and ended come together: one frame
}

- (void)draggingEnded:(id<NSDraggingInfo>)sender {
    (void)sender;
    DiriEvent ev = { .kind = DIRI_EV_DRAG_LEAVE };
    [self pushEvent:ev];
    [self requestInputFrame]; // exited and ended come together: one frame
}

- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)sender {
    if (sender.draggingSource == self) {
        // The last update may still be queued for vsync. Resolve the actual row at release.
        [self draggingUpdated:sender];
        [self renderNow:now_ms()];
    }
    return g_drop_accept;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    if (!g_drop_accept) {
        DiriEvent ev = { .kind = DIRI_EV_DRAG_LEAVE };
        [self pushEvent:ev];
        [self requestInputFrame];
        return NO;
    }
    NSArray<NSString *> *paths = extract_pasteboard_paths([sender draggingPasteboard], default_attachments_dir(), "drop");
    if (paths.count == 0) {
        DiriEvent ev = { .kind = DIRI_EV_DRAG_LEAVE };
        [self pushEvent:ev];
        [self requestInputFrame];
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
    [self requestInputFrame];
    return YES;
}

- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)resignFirstResponder {
    [self commitComposition];
    return [super resignFirstResponder];
}
- (BOOL)isFlipped { return YES; }

- (void)pushEvent:(DiriEvent)ev {
    DiriEvent *e = diri_evq_push(&_evq, ev.kind);
    if (ev.timestamp_s <= 0) ev.timestamp_s = e->timestamp_s;
    *e = ev;
}

- (void)dealloc {
    free(_evq.buf[0]);
    free(_evq.buf[1]);
}

// app_frame over what arrived since the last one. `again`: the same frame once more, after it changed
// its own zoom or filled the glyph atlas; no time has passed for it and it takes no events.
// Events that arrive while it runs (a file panel's modal loop, opened from a click) wait in the
// queue: renderNow: and tickOffScreen ask for the frame that takes them.
- (bool)runFrame:(BOOL)again w:(float)w h:(float)h quads:(DiriQuad *)quads count:(int32_t *)count bg:(float *)bg dark:(bool *)dark {
    double now = _vsync_s > 0 ? _vsync_s : CACurrentMediaTime();
    _vsync_s = 0;
    if (again || now < _frame_s) now = _frame_s; // a late link tick names a vsync before the last direct frame
    // An animation below 60 fps is ambient (the working marks): it reads its own clock and owes no time.
    float dt = again ? 0 : diri_pacing_dt(now - _frame_s, _anim_on && g_anim_fps >= 60, [self displayFps]);
    _frame_s = now;
    int32_t n = 0;
    const DiriEvent *events = again ? NULL : diri_evq_take(&_evq, &n);
    g_frame_depth++;
    g_frame_s = now;
    bool want_anim = g_frame_fn(events, n, w, h, dt, quads, MAX_QUADS, count, bg, dark, g_ime_rect);
    g_frame_s = 0;
    g_frame_depth--;
    return want_anim;
}

// runFrame:, and again when the glyph atlas filled up and started over while it ran: what it drew
// before that points at wiped glyphs. From an empty atlas, so that only a screen too big for a whole one
// fills it again; that one is shown as it is.
- (bool)drawFrame:(BOOL)again w:(float)w h:(float)h quads:(DiriQuad *)quads count:(int32_t *)count bg:(float *)bg dark:(bool *)dark {
    uint32_t atlas_gen = g_atlas_gen, restarts = g_atlas_restarts;
    bool want_anim = [self runFrame:again w:w h:h quads:quads count:count bg:bg dark:dark];
    if (g_atlas_gen == atlas_gen) return want_anim;
    if (g_atlas_restarts != restarts) atlas_reset(); // not when only images moved
    *count = 0;
    return [self runFrame:YES w:w h:h quads:quads count:count bg:bg dark:dark];
}

// Something arrived while a frame ran, after the link's last look at it.
- (void)frameForWhatCameMeanwhile {
    if (_evq.n == 0 && !_needs_frame) return;
    _needs_frame = YES;
    if (_evq.n > 0) _data_frame = NO;
    [self ensureLink];
    [self applyLinkRate:[self displayFps]];
    _link.paused = NO;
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
// stream continues so a running ambient animation never paces it. When waking from an idle
// paused display link, render immediately so the first frame hits the very next scanout.
- (void)requestInputFrame {
    double now = now_ms();
    _last_input_ms = now;
    if (![self isOffScreen] && !_input_render_pending && g_frame_depth == 0) {
        int32_t disp = [self displayFps];
        BOOL running = _link != nil && !_link.paused;
        if (diri_pacing_wake_immediate(running, disp, now - _last_frame_ms)) {
            [self ensureLink];
            [self applyLinkRate:disp];
            _link.paused = NO;
            _needs_frame = YES;
            _data_frame = NO;
            [self renderPendingInput];
            return;
        }
    }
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
    _last_frame_ms = now_ms();
    int32_t quad_count = 0;
    float bg[4] = {0};
    bool dark = g_dark_chrome;
    if (g_frame_depth > 0) return;
    int32_t quad_slot = quad_buf_acquire();
    if (quad_slot < 0) return;
    (void)[self runFrame:NO w:(float)sz.width / g_ui_zoom h:(float)sz.height / g_ui_zoom
                   quads:(DiriQuad *)[g_quad_bufs[quad_slot] contents] count:&quad_count bg:bg dark:&dark];
    quad_buf_release(quad_slot);
    if (_evq.n > 0) [self requestFrame];
}

- (void)onLink:(CADisplayLink *)l {
    if (_drain) { _drain = NO; return; }
    double t = now_ms();
    // If setFrameSize: (or another direct renderNow:) already rendered on this vsync, skip
    // emitting a duplicate animation frame in the same refresh interval (prevents 2x frames
    // and CAMetalLayer nextDrawable timeouts when an animation runs during live resize).
    double min_gap_ms = (1000.0 / (double)[self displayFps]) * 0.45;
    if (!_needs_frame && (t - _last_frame_ms) < min_gap_ms) {
        return;
    }
    int32_t tick = diri_pacing_on_tick(_needs_frame, _anim_on, g_anim_fps, [self displayFps], t - _last_frame_ms);
    if (tick == DIRI_TICK_PAUSE) {
        l.paused = YES; // 0 Hz when idle
        if (!_idle_relief_pending && (t - _last_relief_ms) > 5000.0) {
            _idle_relief_pending = YES;
            __weak DiriMetalView *weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                DiriMetalView *s = weakSelf;
                if (!s) return;
                s->_idle_relief_pending = NO;
                if (s->_link && s->_link.paused && !s->_needs_frame && !s->_anim_on) {
                    s->_last_relief_ms = now_ms();
                    diri_os_composer_blur_release();
                    metal_mark_atlases_volatile_if_idle([s isOffScreen]);
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                        malloc_zone_pressure_relief(NULL, 0);
                    });
                }
            });
        }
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
    _vsync_s = l.timestamp;
    [self renderNow:t];
    _vsync_s = 0; // in case it drew nothing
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
        _needs_frame = NO;
        _data_frame = NO;
        [self renderNow:now_ms()]; // synchronous: a live resize shows the window at this size as soon as this returns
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
    NSPoint p = [self localPt:e];
    uint32_t mods = translate_mods(e.modifierFlags);
    // Coalesce consecutive mouse moves so 240Hz trackpad/mouse polling never stalls Metal nextDrawable!
    DiriEvent ev = { .kind = DIRI_EV_MOUSE_MOVE, .x = (float)p.x, .y = (float)p.y, .mods = mods, .timestamp_s = e.timestamp };
    DiriEvent *last = diri_evq_last(&_evq, DIRI_EV_MOUSE_MOVE);
    if (last) *last = ev;
    else [self pushEvent:ev];
    [self requestInputFrame];
}

- (void)mouseDragged:(NSEvent *)e {
    NSDraggingItem *item = media_drag_item([self convertPoint:e.locationInWindow fromView:nil]);
    if (!item) { [self mouseMoved:e]; return; }
    [self requestInputFrame]; // a drag from the large view uncovers the chat
    NSDraggingSession *session = [self beginDraggingSessionWithItems:@[item] event:e source:self];
    session.animatesToStartingPositionsOnCancelOrFail = YES;
}

- (void)mouseExited:(NSEvent *)e {
    if (NSEvent.pressedMouseButtons != 0) return;
    DiriEvent ev = { .kind = DIRI_EV_MOUSE_MOVE, .x = -1000.0f, .y = -1000.0f, .mods = translate_mods(e.modifierFlags), .timestamp_s = e.timestamp };
    [self pushEvent:ev];
    [self requestInputFrame];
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
    [self dispatchSyntheticKey:key mods:mods phase:0];
}

- (void)dispatchSyntheticKey:(int32_t)key mods:(uint32_t)mods phase:(int32_t)phase {
    double t0 = now_ms();
    DiriEvent ev = { .kind = DIRI_EV_KEY_DOWN, .key = key, .mods = mods, .phase = phase };
    [self pushEvent:ev];
    // Held shortcut auto-repeats (e.g. holding ⌘T for the radial menu) must ride the display link
    // rather than calling synchronous renderNow: off-vsync, which contends for the 2-slot Metal
    // drawable queue and triggers _drain frame drops while moving the pointer.
    if ((phase & DIRI_KEY_PHASE_REPEAT) != 0) {
        [self requestInputFrame];
    } else {
        [self renderNow:t0];
    }
}

// DIRI_KEY_PHASE_* for a key down: held when a real key is behind it (its key up follows), repeat
// when that key is auto-repeating. A menu item clicked with the mouse has neither.
// The key of the shortcut held now: only its release is sent (DIRI_EV_KEY_UP), so typing costs nothing.
static int g_shortcut_keycode = -1;
static uint32_t g_prev_mod_flags = 0;
static bool g_watch_shift = false;
// Shift sends no key of its own: while watched, it arrives as a mouse move with the new modifiers.
void diri_os_watch_shift(bool on) { g_watch_shift = on; }
static bool g_watch_cmd = false;
// While a list is stepped through with ⌘ held, its release is sent even after the key itself came up.
void diri_os_watch_cmd(bool on) { g_watch_cmd = on; }

static int32_t key_phase_of(NSEvent *e) {
    if (!e || e.type != NSEventTypeKeyDown) return 0;
    uint32_t m = translate_mods(e.modifierFlags);
    g_prev_mod_flags = m;
    if (e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl)) g_shortcut_keycode = e.keyCode;
    return DIRI_KEY_PHASE_HELD | (e.isARepeat ? DIRI_KEY_PHASE_REPEAT : 0);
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

// Presses, releases and keys draw in their own handler, not at the next vsync: up to a whole refresh
// sooner on screen, and a press has to: the app says in that frame whether it was on the title bar.
- (void)mouseDown:(NSEvent *)e {
    double t0 = now_ms();
    [self.window makeFirstResponder:self];
    [self commitComposition];
    NSPoint p = [self localPt:e];
    uint32_t mods = translate_mods(e.modifierFlags);
    // Support macOS Ctrl+Click as right-click!
    int32_t kind = (mods & 2) ? DIRI_EV_RIGHT_MOUSE_DOWN : DIRI_EV_MOUSE_DOWN;
    DiriEvent ev = { .kind = kind, .x = (float)p.x, .y = (float)p.y, .key = (int32_t)e.clickCount, .mods = mods, .timestamp_s = e.timestamp };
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
            [self requestInputFrame]; // the press has just drawn: not a second frame in the same refresh
        }
    }
}

- (void)rightMouseDown:(NSEvent *)e {
    double t0 = now_ms();
    [self.window makeFirstResponder:self];
    [self commitComposition];
    NSPoint p = [self localPt:e];
    DiriEvent ev = { .kind = DIRI_EV_RIGHT_MOUSE_DOWN, .x = (float)p.x, .y = (float)p.y, .key = (int32_t)e.clickCount, .mods = translate_mods(e.modifierFlags), .timestamp_s = e.timestamp };
    [self pushEvent:ev];
    [self renderNow:t0];
}

// Middle button: one event on release, only when it was pressed in the same place (as browsers do).
static NSPoint g_middle_down;
- (void)otherMouseDown:(NSEvent *)e {
    if (e.buttonNumber == 2) {
        [self commitComposition];
        g_middle_down = [self localPt:e];
    }
}

- (void)otherMouseUp:(NSEvent *)e {
    if (e.buttonNumber != 2) return;
    double t0 = now_ms();
    NSPoint p = [self localPt:e];
    if (fabs(p.x - g_middle_down.x) > 6 || fabs(p.y - g_middle_down.y) > 6) return;
    DiriEvent ev = { .kind = DIRI_EV_MIDDLE_CLICK, .x = (float)p.x, .y = (float)p.y, .mods = translate_mods(e.modifierFlags), .timestamp_s = e.timestamp };
    [self pushEvent:ev];
    [self renderNow:t0];
}

- (void)mouseUp:(NSEvent *)e {
    double t0 = now_ms();
    NSPoint p = [self localPt:e];
    DiriEvent ev = { .kind = DIRI_EV_MOUSE_UP, .x = (float)p.x, .y = (float)p.y, .mods = translate_mods(e.modifierFlags), .timestamp_s = e.timestamp };
    [self pushEvent:ev];
    [self renderNow:t0];
}

- (void)scrollWheel:(NSEvent *)e {
    NSPoint p = [self localPt:e];
    int32_t precise = e.hasPreciseScrollingDeltas ? 1 : 0;
    // A trackpad's deltas are points already: content moves exactly as far as the fingers, at any
    // zoom. Mouse wheels give discrete line notches (* 28 pt).
    float mult = (precise ? 1.0f : 28.0f) / g_ui_zoom;
    float dx = (float)e.scrollingDeltaX * mult;
    float dy = (float)e.scrollingDeltaY * mult;
    // Trackpad gesture phase, for swipes on sidebar rows (sidebar_swipe.odin). MayBegin (fingers
    // resting) and Stationary carry no movement and read as Changed.
    int32_t phase = DIRI_SCROLL_PHASE_NONE;
    if (e.momentumPhase != NSEventPhaseNone) phase = DIRI_SCROLL_PHASE_MOMENTUM;
    else if (e.phase & NSEventPhaseBegan) phase = DIRI_SCROLL_PHASE_BEGAN;
    else if (e.phase & NSEventPhaseEnded) phase = DIRI_SCROLL_PHASE_ENDED;
    else if (e.phase & NSEventPhaseCancelled) phase = DIRI_SCROLL_PHASE_CANCELLED;
    else if (e.phase != NSEventPhaseNone) phase = DIRI_SCROLL_PHASE_CHANGED;
    else if (!precise) phase = DIRI_SCROLL_PHASE_NOTCH;
    // Coalesce consecutive scroll events already queued before next frame, never across a phase change
    DiriEvent *last = diri_evq_last(&_evq, DIRI_EV_SCROLL);
    if (last && last->key == precise && last->phase == phase) {
        last->dx += dx;
        last->dy += dy;
        last->x = (float)p.x;
        last->y = (float)p.y;
        last->timestamp_s = e.timestamp;
    } else {
        DiriEvent ev = {
            .kind = DIRI_EV_SCROLL,
            .x = (float)p.x,
            .y = (float)p.y,
            .dx = dx,
            .dy = dy,
            .key = precise,
            .mods = translate_mods(e.modifierFlags),
            .phase = phase,
            .timestamp_s = e.timestamp,
        };
        [self pushEvent:ev];
    }
    // Scroll streams render on the next vsync via the display link: even frame pacing at the
    // display's full rate (120 Hz on ProMotion) instead of an 8 ms gate + 15 ms coalesce timer.
    [self requestInputFrame];
}

// Trackpad pinch (canvas.odin). Deltas between frames add up as factors; phase bits are OR-ed so a
// pinch that begins and ends between two frames is still seen whole.
- (void)magnifyWithEvent:(NSEvent *)e {
    NSPoint p = [self localPt:e];
    int32_t phase = 0;
    if (e.phase & NSEventPhaseBegan) phase |= 1;
    if (e.phase & NSEventPhaseChanged) phase |= 2;
    if (e.phase & (NSEventPhaseEnded | NSEventPhaseCancelled)) phase |= 4;
    float m = (float)e.magnification;
    DiriEvent *last = diri_evq_last(&_evq, DIRI_EV_MAGNIFY);
    if (last && !(last->key & 4)) {
        last->dx = (1.0f + last->dx) * (1.0f + m) - 1.0f;
        last->key |= phase;
        last->x = (float)p.x;
        last->y = (float)p.y;
        last->timestamp_s = e.timestamp;
    } else {
        DiriEvent ev = { .kind = DIRI_EV_MAGNIFY, .x = (float)p.x, .y = (float)p.y, .dx = m, .key = phase, .mods = translate_mods(e.modifierFlags), .timestamp_s = e.timestamp };
        [self pushEvent:ev];
    }
    [self requestInputFrame];
}

// Two-finger double tap: in and out of the canvas.
- (void)smartMagnifyWithEvent:(NSEvent *)e {
    NSPoint p = [self localPt:e];
    DiriEvent ev = { .kind = DIRI_EV_MAGNIFY, .x = (float)p.x, .y = (float)p.y, .key = 8, .mods = translate_mods(e.modifierFlags), .timestamp_s = e.timestamp };
    [self pushEvent:ev];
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
    BOOL web = [self webHasFocus];
    if (!web && (mods & (2 | 8))) [self commitComposition]; // menu shortcuts (⌘V, ⌘W, ...) never reach keyDown:
    // Standard menu shortcuts (⌘C/⌘V/⌘X/⌘A/⌘Z/⌘K/...) are left to NSMenu: the Edit items reach the
    // first responder (this view, or a focused WKWebView). App-global keys including ⌘W go straight
    // to keyDown: so a web page can never swallow them. See diri_key_equivalent_route.
    if (diri_key_equivalent_route(key, mods, c, web) == 1) {
        [self keyDown:e];
        return YES;
    }
    return [super performKeyEquivalent:e];
}

static size_t clamp_utf8_prefix(const char *s, size_t len, size_t max_bytes) {
    if (!s || len == 0 || max_bytes == 0) return 0;
    if (len <= max_bytes) return len;
    size_t n = max_bytes;
    // Step back past any UTF-8 continuation bytes so we never split a multi-byte codepoint.
    while (n > 0 && ((unsigned char)s[n] & 0xC0) == 0x80) n--;
    return n;
}

static bool is_macos_function_pua(NSString *s) {
    if (s.length == 0) return false;
    unichar c = [s characterAtIndex:0];
    return c >= 0xF700 && c <= 0xF8FF;
}

// Whether keyDown: should forward the raw key after giving the macOS input method a turn.
// Never leak raw keys while composing or after an IME consumed/ended a composition (candidate
// paging with -/=/Tab/arrows, Pinyin Enter/Space/1-9 commit, Esc cancel).
// Exception: Korean commits a syllable on Enter/Esc/Tab/arrow and then passes the control key
// through doCommandBySelector: once _marked_text is empty.
static bool ime_should_forward_key(
    bool route_to_ime, bool was_marked, bool now_marked,
    bool handled_ime_text, bool ic_handled, bool ime_passed_command,
    bool is_control_key
) {
    if (!route_to_ime) return true;
    if (now_marked) return false;
    if (ime_passed_command && is_control_key) return true;
    return !was_marked && !handled_ime_text && !ic_handled;
}

- (void)pushUtf8TextEvents:(const char *)utf8 mods:(uint32_t)mods phase:(int32_t)phase {
    if (!utf8) return;
    size_t total = strlen(utf8);
    size_t off = 0;
    size_t cap = sizeof(((DiriEvent *)0)->text) - 1;
    while (off < total) {
        size_t chunk = clamp_utf8_prefix(utf8 + off, total - off, cap);
        if (chunk == 0) chunk = (total - off < cap) ? (total - off) : cap;
        DiriEvent ev = { .kind = DIRI_EV_TEXT, .mods = mods, .phase = phase };
        memcpy(ev.text, utf8 + off, chunk);
        ev.text_len = (int32_t)chunk;
        [self pushEvent:ev];
        off += chunk;
    }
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
    if (has_cmd_or_ctrl) [self commitComposition];
    BOOL was_marked = (_marked_text.length > 0);
    _handled_ime_text = NO;
    _ime_passed_command = NO;
    BOOL route_to_ime = !has_cmd_or_ctrl && (was_marked || !is_control_key);
    BOOL ic_handled = NO;
    if (route_to_ime) {
        NSTextInputContext *ic = self.inputContext;
        if (ic) {
            ic_handled = [ic handleEvent:e];
        } else {
            [self interpretKeyEvents:@[e]];
        }
    }
    BOOL now_marked = (_marked_text.length > 0);
    BOOL send_key = ime_should_forward_key(
        route_to_ime, was_marked, now_marked,
        _handled_ime_text, ic_handled, _ime_passed_command,
        is_control_key
    );
    // Seen once (2026-12-30): macOS said it had handled Space, and typed nothing, for some seconds. With
    // a plain keyboard layout Space always types something, so it is typed here.
    if (!send_key && key == DIRI_KEY_SPACE && ic_handled && !was_marked && !now_marked && !_handled_ime_text && !_ime_passed_command &&
        [self.inputContext.selectedKeyboardInputSource containsString:@".keylayout."]) {
        send_key = YES;
        NSLog(@"diri: macOS took a Space and typed nothing; typed it");
    }
    if (send_key) {
        if (is_control_key || has_cmd_or_ctrl) {
            DiriEvent ev = { .kind = DIRI_EV_KEY_DOWN, .key = key, .mods = mods, .phase = key_phase_of(e), .timestamp_s = e.timestamp };
            // Also include unshifted character for Ctrl+<letter> so terminal PTYs get every Ctrl+A..Z!
            NSString *raw_chars = e.charactersIgnoringModifiers;
            if (raw_chars.length > 0) {
                const char *u = [raw_chars UTF8String];
                if (u) {
                    size_t n = clamp_utf8_prefix(u, strlen(u), sizeof(ev.text) - 1);
                    memcpy(ev.text, u, n);
                    ev.text_len = (int32_t)n;
                }
            }
            [self pushEvent:ev];
        } else if (e.characters.length > 0 && !is_macos_function_pua(e.characters)) {
            const char *utf8 = [e.characters UTF8String];
            if (utf8 && (unsigned char)utf8[0] >= 0x20) {
                [self pushUtf8TextEvents:utf8 mods:mods phase:(e.isARepeat ? DIRI_KEY_PHASE_REPEAT : 0)];
            }
        }
    }
    if (e.isARepeat && has_cmd_or_ctrl) {
        [self requestInputFrame];
    } else {
        [self renderNow:t0];
    }
}

// ── NSTextInputClient (Native macOS IME for Chinese Pinyin, Korean, Japanese & dead keys) ──
- (void)insertText:(id)string replacementRange:(NSRange)replacementRange {
    (void)replacementRange;
    NSString *s = [string isKindOfClass:[NSAttributedString class]] ? [(NSAttributedString *)string string] : (NSString *)string;
    BOOL had_marked = (_marked_text.length > 0);
    _marked_text = @"";
    _marked_selected_range = NSMakeRange(0, 0);
    _handled_ime_text = YES;
    if (s.length > 0) {
        const char *utf8 = [s UTF8String];
        NSEvent *from = NSApp.currentEvent;
        int32_t phase = from.type == NSEventTypeKeyDown && from.isARepeat ? DIRI_KEY_PHASE_REPEAT : 0;
        [self pushUtf8TextEvents:utf8 mods:0 phase:phase];
    } else if (had_marked) {
        DiriEvent ev = { .kind = DIRI_EV_IME_MARKED, .text_len = 0 };
        [self pushEvent:ev];
    }
    [self.inputContext invalidateCharacterCoordinates];
}

- (void)setMarkedText:(id)string selectedRange:(NSRange)selectedRange replacementRange:(NSRange)replacementRange {
    NSString *s = [string isKindOfClass:[NSAttributedString class]] ? [(NSAttributedString *)string string] : (NSString *)string;
    s = s ?: @"";
    if (replacementRange.location != NSNotFound && _marked_text.length > 0) {
        NSUInteger loc = replacementRange.location <= _marked_text.length ? replacementRange.location : _marked_text.length;
        NSUInteger max_len = _marked_text.length - loc;
        NSUInteger len = replacementRange.length <= max_len ? replacementRange.length : max_len;
        _marked_text = [_marked_text stringByReplacingCharactersInRange:NSMakeRange(loc, len) withString:s];
    } else {
        _marked_text = s;
    }
    if (_marked_text.length > 0) {
        NSUInteger sel_loc = selectedRange.location == NSNotFound ? _marked_text.length : selectedRange.location;
        if (sel_loc > _marked_text.length) sel_loc = _marked_text.length;
        NSUInteger sel_len = selectedRange.location == NSNotFound ? 0 : selectedRange.length;
        if (sel_loc + sel_len > _marked_text.length) sel_len = _marked_text.length - sel_loc;
        _marked_selected_range = NSMakeRange(sel_loc, sel_len);
    } else {
        _marked_selected_range = NSMakeRange(0, 0);
    }
    const char *utf8 = [_marked_text UTF8String];
    DiriEvent ev = { .kind = DIRI_EV_IME_MARKED };
    size_t n = utf8 ? clamp_utf8_prefix(utf8, strlen(utf8), sizeof(ev.text) - 1) : 0;
    if (n > 0) memcpy(ev.text, utf8, n);
    ev.text_len = (int32_t)n;
    [self pushEvent:ev];
    _handled_ime_text = YES;
    [self.inputContext invalidateCharacterCoordinates];
}

// A shortcut or a click acts on the text before it, so an unfinished composition is committed first.
// Left alone it would land after the shortcut (한 then Ctrl+C: "한" on the next prompt) or in the tab
// the click switched to.
- (void)commitComposition {
    if (_marked_text.length == 0) return;
    NSString *s = _marked_text;
    _marked_text = @"";
    _marked_selected_range = NSMakeRange(0, 0);
    [self.inputContext discardMarkedText]; // the input method starts over instead of committing it again
    [self insertText:s replacementRange:NSMakeRange(NSNotFound, 0)];
    [self requestInputFrame];
}

- (void)unmarkText {
    _marked_text = @"";
    _marked_selected_range = NSMakeRange(0, 0);
    DiriEvent ev = { .kind = DIRI_EV_IME_MARKED, .text_len = 0 };
    [self pushEvent:ev];
    _handled_ime_text = YES;
    [self.inputContext invalidateCharacterCoordinates];
}

// Never return NSNotFound: Apple Pinyin / Sogou / WeType / Rime query selectedRange between
// consecutive keystrokes and auto-commit or break composition if it reports NSNotFound.
- (NSRange)selectedRange {
    return _marked_text.length > 0 ? _marked_selected_range : NSMakeRange(0, 0);
}
- (NSRange)markedRange { return _marked_text.length > 0 ? NSMakeRange(0, _marked_text.length) : NSMakeRange(NSNotFound, 0); }
- (BOOL)hasMarkedText { return _marked_text.length > 0; }
- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
    if (_marked_text.length == 0) return nil;
    NSRange clipped = NSIntersectionRange(range, NSMakeRange(0, _marked_text.length));
    if (clipped.length == 0) return nil;
    if (actualRange) *actualRange = clipped;
    return [[NSAttributedString alloc] initWithString:[_marked_text substringWithRange:clipped]];
}
- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText { return @[]; }
- (NSUInteger)characterIndexForPoint:(NSPoint)point { (void)point; return 0; }
- (void)doCommandBySelector:(SEL)selector {
    if (selector != @selector(noop:)) _ime_passed_command = YES;
}

- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
    (void)range; (void)actualRange;
    NSRect local = NSMakeRect(g_ime_rect[0] * g_ui_zoom, g_ime_rect[1] * g_ui_zoom, g_ime_rect[2] * g_ui_zoom, g_ime_rect[3] * g_ui_zoom);
    NSRect winRect = [self convertRect:local toView:nil];
    return [self.window convertRectToScreen:winRect];
}

#ifdef DIRI_WINDOW_BENCH
static int wb_frame_begin(void);
static void wb_frame_present(id<CAMetalDrawable> d, int i);
static void wb_frame_present_now(int i);
static void wb_frame_cost(int i, double cpu_ms);
static void wb_start(void);
#endif

- (void)renderNow:(double)input_start_ms {
    @autoreleasepool {
    if (!g_frame_fn || !self.window) return;
    if (g_frame_depth > 0) { _needs_frame = YES; return; } // re-entered from a modal inside app_frame
    atlas_ensure_nonvolatile();
    img_atlas_ensure_nonvolatile();
    if (fabsf(g_target_ui_zoom - g_ui_zoom) > 0.001f || g_traffic_lights_reposition) {
        g_ui_zoom = g_target_ui_zoom;
        g_traffic_lights_reposition = false;
        if (self.window) position_traffic_lights(self.window);
    } else if (self.window && ((self.window.styleMask & NSWindowStyleMaskFullScreen) == 0)) {
        NSButton *cb = [self.window standardWindowButton:NSWindowCloseButton];
        if (cb && cb.frame.origin.x < 12.0) position_traffic_lights(self.window);
    }
    double t_start = now_ms();
#ifdef DIRI_WINDOW_BENCH
    int wb_i = wb_frame_begin();
#endif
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

    // Zero-copy write into an idle slot of the Apple Silicon unified MTLBuffer ring,
    // so the CPU never overwrites quads that an in-flight GPU frame is still reading.
    int32_t quad_slot = quad_buf_acquire();
    if (quad_slot < 0) return;
    id<MTLBuffer> quad_buf = g_quad_bufs[quad_slot];
    DiriQuad *quads = (DiriQuad *)[quad_buf contents];
    int32_t quad_count = 0;
    float bg[4] = {0.98f, 0.98f, 0.98f, 1.0f};
    bool dark = false;

    double t_app0 = now_ms();
    bool want_anim = [self drawFrame:NO w:logical_w h:logical_h quads:quads count:&quad_count bg:bg dark:&dark];
    if (fabsf(g_target_ui_zoom - g_ui_zoom) > 0.001f) {
        // The frame changed the zoom (⌘+): what it drew is at the old scale. Draw it again at the new
        // one instead of showing it for a refresh.
        g_ui_zoom = g_target_ui_zoom;
        position_traffic_lights(self.window);
        sc = base_sc * g_ui_zoom;
        set_backing_scale(sc);
        logical_w = (float)sz.width / g_ui_zoom;
        logical_h = (float)sz.height / g_ui_zoom;
        quad_count = 0;
        want_anim = [self drawFrame:YES w:logical_w h:logical_h quads:quads count:&quad_count bg:bg dark:&dark];
    }
    if (_marked_text.length > 0 && memcmp(_last_ime_rect, g_ime_rect, sizeof(_last_ime_rect)) != 0) {
        memcpy(_last_ime_rect, g_ime_rect, sizeof(_last_ime_rect));
        [self.inputContext invalidateCharacterCoordinates];
    } else {
        memcpy(_last_ime_rect, g_ime_rect, sizeof(_last_ime_rect));
    }
    double t_app1 = now_ms();
    double t_drawable_wait = 0.0;

    if (dark != g_dark_chrome) {
        g_dark_chrome = dark;
        NSWindow *win = self.window;
        dispatch_async(dispatch_get_main_queue(), ^{
            bool d = g_dark_chrome;
            win.appearance = [NSAppearance appearanceNamed:(d ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua)];
            if (g_vev) {
                g_vev.material = d ? NSVisualEffectMaterialHUDWindow : NSVisualEffectMaterialSidebar;
            }
            // Flush AppKit's appearance re-tile synchronously via displayIfNeeded, THEN re-seat
            // traffic lights so NSTitlebarView never snaps them back to (9, 9) / y=16pt.
            [win displayIfNeeded];
            position_traffic_lights(win);
            [self requestFrame];
        });
    }

    @autoreleasepool {
        double t_dw0 = now_ms();
        id<CAMetalDrawable> drawable = [_layer nextDrawable];
        t_drawable_wait = now_ms() - t_dw0;
        id<MTLCommandBuffer> cb = drawable ? [g_queue commandBuffer] : nil;
        if (drawable && cb) {
            // Premultiplied clear color so subtle frosted glass composites cleanly over NSVisualEffectView!
            MTLClearColor clear = MTLClearColorMake(bg[0] * bg[3], bg[1] * bg[3], bg[2] * bg[3], bg[3]);
            encode_frame(cb, drawable.texture, clear, quad_buf, quad_count, logical_w, logical_h, sc);
#ifdef DIRI_WINDOW_BENCH
            wb_frame_present(drawable, wb_i);
#endif
            [cb presentDrawable:drawable];
            id<CAMetalDrawable> over[OVER_PAGES_MAX] = { nil };
            int over_n = over_pages_encode(self, cb, quad_buf, base_sc, sc, over);
            quad_buf_track_cb(quad_slot, cb);
            [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
                double g = (done.GPUEndTime - done.GPUStartTime) * 1000.0;
                if (g >= 0.0 && g < 1000.0) g_last_gpu_ms = (float)g;
                quad_buf_finish_cb(quad_slot, done);
            }];
            [cb commit];
            over_pages_present(cb, over, over_n);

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
        } else {
            quad_buf_release(quad_slot);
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
    [self frameForWhatCameMeanwhile];
    }
}

// Tests: frames of a real view, without a window (AppKit makes those on the main thread only).
static DiriMetalView *g_test_view;
static bool (*g_test_view_fn)(const DiriEvent *, int32_t, float);
static int32_t g_test_view_events;
static bool test_view_frame_fn(const DiriEvent *ev, int32_t n, float w, float h, float dt, DiriQuad *q, int32_t max, int32_t *count, float *bg, bool *dark, float *ime) {
    (void)w; (void)h; (void)q; (void)max; (void)bg; (void)dark; (void)ime;
    *count = 0;
    g_test_view_events = n;
    return g_test_view_fn(ev, n, dt);
}
bool diri_os_test_view_open(float w, float h) {
    g_test_view = [[DiriMetalView alloc] initWithFrame:NSMakeRect(0, 0, w, h)];
    return g_test_view != nil;
}
void diri_os_test_view_close(void) { g_test_view = nil; }
void diri_os_test_view_push(int32_t kind) { [g_test_view pushEvent:(DiriEvent){.kind = kind}]; }
int32_t diri_os_test_view_frame(bool (*fn)(const DiriEvent *, int32_t, float)) {
    DiriFrameFn was = g_frame_fn;
    int32_t count = 0;
    float bg[4] = {0};
    bool dark = false;
    g_test_view_fn = fn;
    g_frame_fn = test_view_frame_fn;
    g_test_view->_anim_on = [g_test_view drawFrame:NO w:100 h:100 quads:NULL count:&count bg:bg dark:&dark];
    g_frame_fn = was;
    return g_test_view_events;
}
bool diri_os_test_view_wants_frame(void) { return g_test_view->_evq.n > 0; }

// Exercise the real dragging item and inbound file reader without a window or the user's clipboard.
bool diri_os_test_media_drag(float x, float y, DiriDragPayload *out) {
    @autoreleasepool {
        NSDraggingItem *item = media_drag_item(NSMakePoint(x * g_ui_zoom, y * g_ui_zoom));
        if (!item || !item.imageComponents.count) return false;
        NSSize size = item.draggingFrame.size;
        if (size.width <= 0 || size.height <= 0 || MAX(size.width, size.height) > 112) return false;
        NSPasteboard *pb = [NSPasteboard pasteboardWithUniqueName];
        BOOL wrote = [pb writeObjects:@[item.item]];
        if (wrote) {
            *out = drag_payload_from_pasteboard(pb, true);
            g_dropped_paths = [extract_pasteboard_paths(pb, nil, "test") mutableCopy];
        }
        [pb releaseGlobally];
        return wrote && g_dropped_paths.count == 1;
    }
}

@end

// Tests: macOS's side of a key press, saying it handled the key and doing nothing with it.
@interface DiriSwallowingInput : NSTextInputContext
@property(copy) NSString *source;
@end
@implementation DiriSwallowingInput
- (BOOL)handleEvent:(NSEvent *)e { (void)e; return YES; }
- (NSTextInputSourceIdentifier)selectedKeyboardInputSource { return self.source; }
- (void)invalidateCharacterCoordinates {} // main thread only
@end
@interface DiriSwallowedKeyView : DiriMetalView
@property(strong) DiriSwallowingInput *input;
- (int32_t)waiting;
@end
@implementation DiriSwallowedKeyView
- (NSTextInputContext *)inputContext { return self.input; }
- (int32_t)waiting { return _evq.n; }
@end
// What is typed when macOS swallows this key with this input source selected; what was being composed
// before it, or "". -1: no view.
int32_t diri_os_test_swallowed_key(uint16_t key_code, const char *chars, const char *source, const char *composing) {
    DiriSwallowedKeyView *v = [[DiriSwallowedKeyView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
    if (!v) return -1;
    v.input = [[DiriSwallowingInput alloc] initWithClient:v];
    v.input.source = @(source);
    if (composing[0]) [v setMarkedText:@(composing) selectedRange:NSMakeRange(NSNotFound, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
    int32_t before = v.waiting;
    [v keyDown:[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil
                              characters:@(chars) charactersIgnoringModifiers:@(chars) isARepeat:NO keyCode:key_code]];
    return v.waiting - before;
}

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
    if (!g_big_pso[0] && g_big_lib) big_prepare(g_device, g_big_lib, g_big_desc, true); // no run loop to hand them over
    return g_device != nil && g_pipeline != nil;
}

// As the app does it: images load in the background and draw a placeholder until then.
void diri_os_headless_images_async(void) { g_headless_images_inline = false; }

DiriQuad *diri_os_headless_quad_buf(int32_t *out_cap) {
    if (out_cap) *out_cap = MAX_QUADS;
    return g_quad_bufs[0] ? (DiriQuad *)[g_quad_bufs[0] contents] : NULL;
}

int32_t diri_os_headless_quad_ring_count(void) { return QUAD_BUF_COUNT; }

int32_t diri_os_headless_quad_acquire(DiriQuad **out_quads, int32_t *out_cap) {
    int32_t slot = quad_buf_acquire();
    if (slot < 0) return -1;
    if (out_quads) *out_quads = (DiriQuad *)[g_quad_bufs[slot] contents];
    if (out_cap) *out_cap = MAX_QUADS;
    return slot;
}

void diri_os_headless_quad_release(int32_t slot) { quad_buf_release(slot); }

void diri_os_headless_atlas_reset(void) {
    if (g_atlas_tex) atlas_reset();
}

typedef struct {
    void *tex; // CFBridgingRetain(id<MTLTexture>)
    void *cb;  // CFBridgingRetain(id<MTLCommandBuffer>)
    NSUInteger w, h;
} DiriHeadlessAsync;

// Submits a frame from `slot` without waiting for GPU completion, releasing `slot` in Metal's
// completion handler just like renderNow:. Used by tests to overlap CPU writes with GPU reads.
// A headless frame has no window to say which theme it is in; its backdrop does (glyph ink).
static void headless_ink_from_bg(const float *bg) {
    if (bg) g_dark_chrome = bg[0] * 0.2126f + bg[1] * 0.7152f + bg[2] * 0.0722f < 0.5f;
}

void *diri_os_headless_submit_async(int32_t slot, int32_t quad_count, float logical_w, float logical_h, const float *bg) {
    headless_ink_from_bg(bg);
    if (!g_device || slot < 0 || slot >= QUAD_BUF_COUNT || logical_w < 1 || logical_h < 1) {
        quad_buf_release(slot);
        return NULL;
    }
    @autoreleasepool {
        float sc = g_backing_scale;
        NSUInteger W = (NSUInteger)lround(logical_w * sc), H = (NSUInteger)lround(logical_h * sc);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = cpu_texture_mode();
        id<MTLTexture> tex = [g_device newTextureWithDescriptor:td];
        id<MTLCommandBuffer> cb = tex ? [g_queue commandBuffer] : nil;
        if (!tex || !cb) {
            quad_buf_release(slot);
            return NULL;
        }
        float a = bg ? bg[3] : 1.0f;
        float r = bg ? bg[0] : 0.1f, g = bg ? bg[1] : 0.1f, b = bg ? bg[2] : 0.1f;
        MTLClearColor clear = MTLClearColorMake(r * a + 0.08 * (1 - a), g * a + 0.08 * (1 - a), b * a + 0.09 * (1 - a), 1.0);
        encode_frame(cb, tex, clear, g_quad_bufs[slot], quad_count, logical_w, logical_h, sc);
        if (td.storageMode == MTLStorageModeManaged) {
            id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
            [be synchronizeResource:tex];
            [be endEncoding];
        }
        quad_buf_track_cb(slot, cb);
        [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
            quad_buf_finish_cb(slot, done);
        }];
        [cb commit];
        DiriHeadlessAsync *h = calloc(1, sizeof(*h));
        h->tex = (void *)CFBridgingRetain(tex);
        h->cb = (void *)CFBridgingRetain(cb);
        h->w = W;
        h->h = H;
        return h;
    }
}

// Whether the GPU is through with the frame, so its slot may be handed out again.
bool diri_os_headless_async_done(void *handle) {
    if (!handle) return false;
    id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)((DiriHeadlessAsync *)handle)->cb;
    return cb.status >= MTLCommandBufferStatusCompleted;
}

bool diri_os_headless_async_finish(void *handle, uint8_t *out_bgra, int32_t out_cap_bytes, int32_t *out_w, int32_t *out_h, const char *png_path) {
    if (!handle) return false;
    DiriHeadlessAsync *h = (DiriHeadlessAsync *)handle;
    @autoreleasepool {
        id<MTLTexture> tex = CFBridgingRelease(h->tex);
        id<MTLCommandBuffer> cb = CFBridgingRelease(h->cb);
        NSUInteger W = h->w, H = h->h;
        free(h);
        [cb waitUntilCompleted];
        if (out_w) *out_w = (int32_t)W;
        if (out_h) *out_h = (int32_t)H;
        size_t row = W * 4;
        size_t bytes = row * H;
        uint8_t *px = NULL;
        bool allocated = false;
        if (out_bgra && (size_t)out_cap_bytes >= bytes) {
            px = out_bgra;
        } else {
            px = malloc(bytes);
            allocated = true;
        }
        if (!px) return false;
        [tex getBytes:px bytesPerRow:row fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        bool ok = true;
        if (png_path && png_path[0] != '\0') {
            CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            CGContextRef ctx = CGBitmapContextCreate(px, W, H, 8, row, cs, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
            CGImageRef img = ctx ? CGBitmapContextCreateImage(ctx) : NULL;
            ok = false;
            if (img) {
                CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)png_path, (CFIndex)strlen(png_path), false);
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
        }
        if (allocated) free(px);
        return ok;
    }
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
            DiriUniforms uniforms = diri_uniforms(logical_w, logical_h, sc);
            [enc setRenderPipelineState:g_pipeline];
            [enc setVertexBuffer:g_quad_bufs[0] offset:0 atIndex:0];
            [enc setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:1];
            [enc setFragmentTexture:g_atlas_tex atIndex:0];
            [enc setFragmentSamplerState:g_sampler atIndex:0];
            [enc setFragmentTexture:(g_img_tex ? g_img_tex : g_img_placeholder_tex) atIndex:1];
            [enc setFragmentTexture:(g_snap_tex ? g_snap_tex : g_img_placeholder_tex) atIndex:2];
            id<MTLTexture> vtex2 = diri_os_video_texture();
            [enc setFragmentTexture:(vtex2 ? vtex2 : g_img_placeholder_tex) atIndex:3];
            [enc setFragmentSamplerState:g_img_sampler atIndex:1];
            [enc setFragmentTexture:(g_zoom_tex ? g_zoom_tex : g_img_placeholder_tex) atIndex:4];
            [enc setFragmentSamplerState:(g_zoom_sampler ? g_zoom_sampler : g_img_sampler) atIndex:2];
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
        encode_frame(cb, tex, MTLClearColorMake(bg[0] * bg[3], bg[1] * bg[3], bg[2] * bg[3], bg[3]), g_quad_bufs[0], quad_count, logical_w, logical_h, sc);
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
        headless_ink_from_bg(bg);
        // Opaque backdrop stands in for the window's NSVisualEffectView glass.
        float a = bg ? bg[3] : 1.0f;
        float r = bg ? bg[0] : 0.1f, g = bg ? bg[1] : 0.1f, b = bg ? bg[2] : 0.1f;
        MTLClearColor clear = MTLClearColorMake(r * a + 0.08 * (1 - a), g * a + 0.08 * (1 - a), b * a + 0.09 * (1 - a), 1.0);
        if (g_headless_glass) clear = MTLClearColorMake(r * a, g * a, b * a, a);
        id<MTLCommandBuffer> cb = [g_queue commandBuffer];
        encode_frame(cb, tex, clear, g_quad_bufs[0], quad_count, logical_w, logical_h, sc);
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

bool diri_metal_build_cached_psos(
    id<MTLDevice> dev,
    const char *tag,
    const unsigned char *metallib_bytes,
    unsigned int metallib_len,
    MTLRenderPipelineDescriptor * const *descs,
    id<MTLRenderPipelineState> __strong *out_psos,
    int count
) {
    if (!dev || !tag || !metallib_bytes || !descs || !out_psos || count <= 0) return false;
    for (int i = 0; i < count; i++) out_psos[i] = nil;

    // Disk-cached MTLBinaryArchive skips AGX shader ISA compilation on warm launches.
    char pso_path[PATH_MAX] = {0};
    bool pso_loaded = false;
    if ([dev respondsToSelector:@selector(newBinaryArchiveWithDescriptor:error:)]) {
        char dir[PATH_MAX];
        if (diri_ensure_cache_dir(dir, sizeof(dir))) {
            uint64_t h = 14695981039346656037ULL;
            for (unsigned int i = 0; i < metallib_len; i++) {
                h ^= metallib_bytes[i];
                h *= 1099511628211ULL;
            }
            uint64_t reg = dev.registryID;
            h ^= reg; h *= 1099511628211ULL;
            char osv[48]; diri_os_version_str(osv);
            for (int i = 0; osv[i]; i++) { h ^= (uint8_t)osv[i]; h *= 1099511628211ULL; }
            snprintf(pso_path, sizeof(pso_path), "%s/%s-%016llx.metallibcache", dir, tag, (unsigned long long)h);
            if (access(pso_path, R_OK) == 0) {
                MTLBinaryArchiveDescriptor *bad = [[MTLBinaryArchiveDescriptor alloc] init];
                bad.url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:pso_path]];
                NSError *aerr = nil;
                id<MTLBinaryArchive> arch = [dev newBinaryArchiveWithDescriptor:bad error:&aerr];
                if (arch) {
                    NSArray<id<MTLBinaryArchive>> *archives = @[ arch ];
                    for (int i = 0; i < count; i++) descs[i].binaryArchives = archives;
                    pso_loaded = true;
                }
            }
        }
    }

    bool all_ok = true;
    NSError *err = nil;
    for (int i = 0; i < count; i++) {
        out_psos[i] = [dev newRenderPipelineStateWithDescriptor:descs[i] error:&err];
        if (!out_psos[i]) { all_ok = false; break; }
    }
    if (!all_ok && pso_loaded) {
        pso_loaded = false;
        all_ok = true;
        for (int i = 0; i < count; i++) {
            descs[i].binaryArchives = nil;
            out_psos[i] = [dev newRenderPipelineStateWithDescriptor:descs[i] error:&err];
            if (!out_psos[i]) { all_ok = false; break; }
        }
    }

    if (!pso_loaded && pso_path[0] && all_ok && !getenv("DIRI_NO_PSO_SAVE") && // the tests: each has a new HOME to fill
        [dev respondsToSelector:@selector(newBinaryArchiveWithDescriptor:error:)]) {
        NSString *dst_str = [NSString stringWithUTF8String:pso_path];
        NSString *tmp_str = [NSString stringWithFormat:@"%s.tmp.%d", pso_path, (int)getpid()];
        NSMutableArray<MTLRenderPipelineDescriptor *> *pd_copies = [NSMutableArray arrayWithCapacity:(NSUInteger)count];
        for (int i = 0; i < count; i++) {
            MTLRenderPipelineDescriptor *c = [descs[i] copy];
            c.binaryArchives = nil;
            [pd_copies addObject:c];
        }
        // One at a time: Metal double-frees when two archives are serialized at once, which took the
        // process down on a launch with no cache (the first after an update).
        dispatch_once(&g_pso_save_group_once, ^{
            g_pso_save_group = dispatch_group_create();
            g_pso_save_queue = dispatch_queue_create("diri.pso-save", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        });
        dispatch_group_async(g_pso_save_group, g_pso_save_queue, ^{
            @autoreleasepool {
                if (atomic_load(&g_pso_save_stop)) return;
                MTLBinaryArchiveDescriptor *bad = [[MTLBinaryArchiveDescriptor alloc] init];
                NSError *aerr = nil;
                id<MTLBinaryArchive> arch = [dev newBinaryArchiveWithDescriptor:bad error:&aerr];
                if (arch) {
                    bool added = true;
                    for (MTLRenderPipelineDescriptor *c in pd_copies) {
                        if (![arch addRenderPipelineFunctionsWithDescriptor:c error:&aerr]) {
                            added = false;
                            break;
                        }
                    }
                    if (added) {
                        NSURL *tmp_url = [NSURL fileURLWithPath:tmp_str];
                        if ([arch serializeToURL:tmp_url error:&aerr]) {
                            rename(tmp_str.UTF8String, dst_str.UTF8String);
                        } else {
                            unlink(tmp_str.UTF8String);
                        }
                    }
                }
            }
        });
    }
    return all_ok;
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
    pd.fragmentFunction = [lib newFunctionWithName:@"diri_fs" constantValues:[[MTLFunctionConstantValues alloc] init] error:nil]; // every kind
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    pd.colorAttachments[0].blendingEnabled = YES;
    pd.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
    pd.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
    pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne; // Premultiplied!
    pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
    pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;

    MTLRenderPipelineDescriptor *main_descs[1] = { pd };
    id<MTLRenderPipelineState> main_psos[1] = { nil };
    (void)diri_metal_build_cached_psos(g_device, "pso", DIRI_SHADER_METALLIB, DIRI_SHADER_METALLIB_LEN, main_descs, main_psos, 1);
    g_pipeline = main_psos[0];
    g_big_lib = lib;
    g_big_desc = pd;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool { big_prepare(g_device, lib, pd, false); }
    });

    // Prewarm composer-blur & liquid-glass PSOs off the main thread using disk MTLBinaryArchives
    // so Frame 1 never blocks on synchronous AGX shader compilation.
    id<MTLDevice> prewarm_dev = g_device;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            diri_cblur_prepare(prewarm_dev);
            diri_glass_prepare_pipelines(prewarm_dev);
        }
    });
    for (int i = 0; i < QUAD_BUF_COUNT; i++) {
        g_quad_bufs[i] = [g_device newBufferWithLength:(sizeof(DiriQuad) * MAX_QUADS)
                                               options:MTLResourceStorageModeShared];
    }
    g_quad_sem = dispatch_semaphore_create(QUAD_BUF_COUNT);
    atomic_store_explicit(&g_quad_free_mask, (1u << QUAD_BUF_COUNT) - 1u, memory_order_release);

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm
                                                                                  width:ATLAS_SIZE
                                                                                 height:ATLAS_SIZE
                                                                              mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead;
    td.storageMode = cpu_texture_mode();
    g_atlas_tex = [g_device newTextureWithDescriptor:td];
    atlas_init_empty();
    (void)atlas_load_cache();
    static dispatch_once_t atlas_atexit_once;
    dispatch_once(&atlas_atexit_once, ^{ atexit(atlas_save_cache_atexit); });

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

// ── macOS Memory Pressure listener & process-tree RSS sampler (memory_pressure.odin) ──
static _Atomic int32_t g_mem_pressure_level = 0;
static _Atomic uint32_t g_mem_pressure_seq = 0;

void diri_os_mem_pressure_start(void) {
    static dispatch_once_t once;
    static dispatch_source_t mem_src = nil;
    dispatch_once(&once, ^{
        dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
        mem_src = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_MEMORYPRESSURE,
            0,
            DISPATCH_MEMORYPRESSURE_NORMAL | DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
            q);
        if (!mem_src) return;
        dispatch_source_set_event_handler(mem_src, ^{
            unsigned long flags = dispatch_source_get_data(mem_src);
            int32_t lvl = 0;
            if (flags & DISPATCH_MEMORYPRESSURE_CRITICAL) lvl = 2;
            else if (flags & DISPATCH_MEMORYPRESSURE_WARN) lvl = 1;
            int32_t prev = atomic_exchange_explicit(&g_mem_pressure_level, lvl, memory_order_acq_rel);
            if (lvl != prev || lvl > 0) {
                atomic_fetch_add_explicit(&g_mem_pressure_seq, 1, memory_order_release);
                diri_os_request_render();
            }
        });
        dispatch_resume(mem_src);
    });
}

int32_t diri_os_mem_pressure_poll(uint32_t *out_seq) {
    if (out_seq) *out_seq = atomic_load_explicit(&g_mem_pressure_seq, memory_order_acquire);
    return atomic_load_explicit(&g_mem_pressure_level, memory_order_acquire);
}

static uint64_t proc_single_rss_bytes(pid_t pid) {
    struct rusage_info_v4 ri;
    if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&ri) == 0 && ri.ri_phys_footprint > 0) {
        return (uint64_t)ri.ri_phys_footprint;
    }
    struct proc_taskinfo ti;
    if (proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &ti, (int)sizeof(ti)) == (int)sizeof(ti)) {
        return (uint64_t)ti.pti_resident_size;
    }
    return 0;
}

typedef struct {
    pid_t pid;
    pid_t ppid;
} DiriProcNode;

// Samples resident/physical memory footprint for each root PID and all its descendants.
// Runs off the main thread only during warning/critical memory pressure.
uint64_t diri_os_proc_tree_rss_bytes(const int32_t *root_pids, int32_t count, uint64_t *out_rss_bytes) {
    if (!root_pids || !out_rss_bytes || count <= 0) return 0;
    for (int32_t i = 0; i < count; i++) out_rss_bytes[i] = 0;

    int bytes = proc_listpids(PROC_ALL_PIDS, 0, NULL, 0);
    if (bytes <= 0) return 0;
    int cap = (bytes / (int)sizeof(pid_t)) + 64;
    pid_t *pids = (pid_t *)calloc((size_t)cap, sizeof(pid_t));
    if (!pids) return 0;
    int got = proc_listpids(PROC_ALL_PIDS, 0, pids, cap * (int)sizeof(pid_t));
    int npids = got > 0 ? (got / (int)sizeof(pid_t)) : 0;

    uid_t my_uid = getuid();
    DiriProcNode *nodes = (DiriProcNode *)calloc((size_t)(npids > 0 ? npids : 1), sizeof(DiriProcNode));
    uint8_t *visited = (uint8_t *)calloc((size_t)(npids > 0 ? npids : 1), sizeof(uint8_t));
    pid_t *queue = (pid_t *)calloc((size_t)(npids > 0 ? npids + 1 : 2), sizeof(pid_t));
    if (!nodes || !visited || !queue) {
        free(pids); free(nodes); free(visited); free(queue);
        return 0;
    }

    int nn = 0;
    for (int i = 0; i < npids; i++) {
        pid_t p = pids[i];
        if (p <= 1) continue;
        struct proc_bsdinfo bi;
        if (proc_pidinfo(p, PROC_PIDTBSDINFO, 0, &bi, (int)sizeof(bi)) != (int)sizeof(bi)) continue;
        if (bi.pbi_uid != my_uid) continue;
        nodes[nn].pid = p;
        nodes[nn].ppid = (pid_t)bi.pbi_ppid;
        nn++;
    }

    uint64_t grand_total = 0;
    for (int32_t r = 0; r < count; r++) {
        pid_t root = (pid_t)root_pids[r];
        if (root <= 1) continue;
        memset(visited, 0, (size_t)nn);
        int qh = 0, qt = 0;
        queue[qt++] = root;
        for (int i = 0; i < nn; i++) {
            if (nodes[i].pid == root) { visited[i] = 1; break; }
        }
        uint64_t sum = 0;
        while (qh < qt) {
            pid_t cur = queue[qh++];
            sum += proc_single_rss_bytes(cur);
            for (int i = 0; i < nn; i++) {
                if (!visited[i] && nodes[i].ppid == cur && qt < npids + 1) {
                    visited[i] = 1;
                    queue[qt++] = nodes[i].pid;
                }
            }
        }
        out_rss_bytes[r] = sum;
        grand_total += sum;
    }

    free(pids);
    free(nodes);
    free(visited);
    free(queue);
    return grand_total;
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
double diri_os_frame_time(void) { return g_frame_s > 0 ? g_frame_s : CACurrentMediaTime(); }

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
@class DiriMarkLayer;
static NSMutableArray<DiriMarkLayer *> *g_film_layers; // film_layers.inc.m

static void marks_host_ready(NSView *v) {
    if (!g_marks_host || g_marks_host.superlayer != v.layer) {
        [g_marks_host removeFromSuperlayer];
        g_marks_host = [CALayer layer];
        g_marks_host.anchorPoint = CGPointMake(0, 0);
        g_marks_host.zPosition = 1;
        g_mark_layers = [NSMutableDictionary dictionary];
        g_sprite_layers = [NSMutableDictionary dictionary];
        g_film_layers = nil;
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

// What a mark or sprite layer was last built from, kept on the layer. Rounded the way it is seen, so
// a hair of float noise does not rebuild it. Compared whole: zero it first (padding).
typedef struct { int32_t v[12]; uint32_t atlas; uint64_t screen, curve; const void *keys; } LayerLook;
@interface DiriMarkLayer : CALayer { @public LayerLook look; bool built; } @end
@implementation DiriMarkLayer @end
static int32_t look_fix(float v, float steps) { return (int32_t)lroundf(v * steps); }
static bool layer_look_is(DiriMarkLayer *l, const LayerLook *now) {
    if (l->built && memcmp(&l->look, now, sizeof *now) == 0) return true;
    l->look = *now;
    l->built = true;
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
        DiriMarkLayer *box = (DiriMarkLayer *)g_mark_layers[key];
        if (box) {
            [g_mark_layers removeObjectForKey:key];
        } else {
            box = [DiriMarkLayer layer];
            box.anchorPoint = CGPointMake(0, 0);
            [g_marks_host addSublayer:box];
        }
        next[key] = box;
        LayerLook look;
        memset(&look, 0, sizeof look);
        const int32_t mv[] = { look_fix(m->dot, 100), look_fix(m->gap, 100), look_fix(m->r, 1000), look_fix(m->g, 1000), look_fix(m->b, 1000), look_fix(m->a, 1000), look_fix(m->speed, 100), look_fix(z, 100) };
        memcpy(look.v, mv, sizeof mv);
        look.keys = m->keys;
        if (!layer_look_is(box, &look)) {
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

// Mirrors shader.metal's glyph_ink(rgb, retina) so CALayer sprites match Metal bit-for-bit.
static inline float srgb_to_lin_ch_f(float c) {
    return c <= 0.04045f ? c * (1.0f / 12.92f) : powf((c + 0.055f) * (1.0f / 1.055f), 2.4f);
}
static inline float smoothstep_f(float e0, float e1, float x) {
    float t = fminf(fmaxf((x - e0) / (e1 - e0), 0.0f), 1.0f);
    return t * t * (3.0f - 2.0f * t);
}
static float glyph_ink_share(float r, float g, float b, float scale) {
    float lum = 0.2126f * srgb_to_lin_ch_f(r)
              + 0.7152f * srgb_to_lin_ch_f(g)
              + 0.0722f * srgb_to_lin_ch_f(b);
    float s1 = smoothstep_f(0.120f, 0.126f, lum);
    float s2 = smoothstep_f(0.370f, 0.378f, lum);
    float s3 = smoothstep_f(0.620f, 0.628f, lum);
    float s4 = smoothstep_f(0.870f, 0.878f, lum);
    return scale >= 1.5f ? (0.48f * s1 + 0.46f * s2 + 0.06f * s3) : 0.25f * (s1 + s2 + s3 + s4);
}

// A glyph atlas region tinted the way the shader tints it.
static CGImageRef sprite_glyph_image(const DiriSprite *s, CGColorSpaceRef cs) {
    NSUInteger x = (NSUInteger)lroundf(s->u0 * ATLAS_SIZE), y = (NSUInteger)lroundf(s->v0 * ATLAS_SIZE);
    NSUInteger w = (NSUInteger)lroundf((s->u1 - s->u0) * ATLAS_SIZE), h = (NSUInteger)lroundf((s->v1 - s->v0) * ATLAS_SIZE);
    if (!g_atlas_tex || w < 1 || h < 1 || w > 512 || h > 512 || x + w > ATLAS_SIZE || y + h > ATLAS_SIZE) return NULL;
    uint8_t *cov = malloc(w * h * ATLAS_BPP), *px = malloc(w * h * 4);
    [g_atlas_tex getBytes:cov bytesPerRow:w * ATLAS_BPP fromRegion:MTLRegionMake2D(x, y, w, h) mipmapLevel:0];
    float t = glyph_ink_share(s->r, s->g, s->b, g_backing_scale);
    for (NSUInteger i = 0; i < w * h; i++) {
        float a = (float)cov[i * 2] * (1.0f - t) + (float)cov[i * 2 + 1] * t;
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
        DiriMarkLayer *box = (DiriMarkLayer *)g_sprite_layers[@(k)];
        if (box) [g_sprite_layers removeObjectForKey:@(k)];
        else { box = [DiriMarkLayer layer]; box.anchorPoint = CGPointMake(0, 0); [g_marks_host addSublayer:box]; }
        next[@(k)] = box;
        uint64_t curve = 1469598103934665603ull;
        for (int32_t j = 0; j <= s->steps; j++) {
            uint32_t b[4]; memcpy(&b[0], &s->opacity[j], 4); memcpy(&b[1], &s->dx[j], 4); memcpy(&b[2], &s->dy[j], 4); memcpy(&b[3], &s->angle[j], 4);
            for (int q = 0; q < 4; q++) curve = (curve ^ b[q]) * 1099511628211ull;
        }
        LayerLook look;
        memset(&look, 0, sizeof look);
        const int32_t sv[] = { look_fix(s->w, 100), look_fix(s->h, 100), look_fix(s->r, 1000), look_fix(s->g, 1000), look_fix(s->b, 1000), look_fix(s->a, 1000), look_fix(s->radius, 100), s->glyph, look_fix(s->u0, 100000), look_fix(s->v0, 100000), look_fix(s->period, 1000), look_fix(z, 100) };
        memcpy(look.v, sv, sizeof sv);
        look.atlas = s->glyph ? g_atlas_gen : 0;
        look.screen = screen;
        look.curve = curve;
        if (!layer_look_is(box, &look)) {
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
            CAKeyframeAnimation *r = sprite_anim(@"transform.rotation.z", s->angle, s->steps, 1, s->period, begin);
            if (r) [l addAnimation:r forKey:@"r"];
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

#include "film_layers.inc.m"

// Tests: host marks on a real (flipped) DiriMetalView of w x h points that is in no window, or
// drop it (w <= 0) together with every mark layer.
void diri_os_marks_test_attach(float w, float h) {
    [g_marks_host removeFromSuperlayer];
    g_marks_host = nil;
    g_mark_layers = nil;
    g_sprite_layers = nil;
    g_film_layers = nil;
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
        g_img_gen++;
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
        if (w->streaming || w->closing) { os_unfair_lock_unlock(&w->lock); break; } // stream thread or unwatch owns the fd
        BOOL stop = w->eof || (w->len - w->head) >= PTY_PENDING_CAP;
        if (!w->eof && stop) extra_suspend(w); // back-pressure: diri_os_fd_take resumes below half
        os_unfair_lock_unlock(&w->lock);
        if (stop) break;
        ssize_t n = read(w->fd, chunk, sizeof chunk);
        if (n > 0) {
            os_unfair_lock_lock(&w->lock);
            if (w->closing) { os_unfair_lock_unlock(&w->lock); break; }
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
        if (!w->closing) extra_suspend(w);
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
        dispatch_source_cancel(w->src);
        dispatch_sync(g_pty_q, ^{}); // a handler already running finishes before we resume and release the source
        os_unfair_lock_lock(&w->lock);
        extra_resume(w);
        os_unfair_lock_unlock(&w->lock);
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

static void open_url(const char *url, bool background) {
    if (!url || !url[0]) return;
    @autoreleasepool {
        NSString *s = [NSString stringWithUTF8String:url];
        if (!s || s.length == 0) return;
        NSURL *u = nil;
        if ([s hasPrefix:@"http://"] || [s hasPrefix:@"https://"] || [s hasPrefix:@"mailto:"] || [s hasPrefix:@"file://"] ||
            [s hasPrefix:@"slack://"] || [s hasPrefix:@"linear://"] || [s hasPrefix:@"notion://"] || [s hasPrefix:@"figma://"] ||
            [s hasPrefix:@"vscode://"] || [s hasPrefix:@"cursor://"] || [s hasPrefix:@"zed://"]) {
            u = [NSURL URLWithString:s];
        } else if ([s hasPrefix:@"/"]) {
            u = [NSURL fileURLWithPath:s];
        }
        if (!u) return;
        NSWorkspaceOpenConfiguration *config = [NSWorkspaceOpenConfiguration configuration];
        config.activates = !(background && !u.isFileURL);
        [[NSWorkspace sharedWorkspace] openURL:u configuration:config completionHandler:nil];
    }
}

void diri_os_open_url(const char *url) { open_url(url, false); }
void diri_os_open_url_background(const char *url) { open_url(url, true); }

// The name of the app that opens web links, as the person knows it. 0 = none found.
int32_t diri_os_default_browser_name(char *out, int32_t cap) {
    if (!out || cap <= 1) return 0;
    @autoreleasepool {
        NSURL *app = [NSWorkspace.sharedWorkspace URLForApplicationToOpenURL:[NSURL URLWithString:@"https://example.com"]];
        if (!app) return 0;
        NSBundle *b = [NSBundle bundleWithURL:app];
        id name = [b objectForInfoDictionaryKey:@"CFBundleDisplayName"];
        if (![name isKindOfClass:NSString.class] || [name length] == 0) name = [b objectForInfoDictionaryKey:@"CFBundleName"];
        if (![name isKindOfClass:NSString.class] || [name length] == 0) name = app.lastPathComponent.stringByDeletingPathExtension;
        if (![name getCString:out maxLength:(NSUInteger)cap encoding:NSUTF8StringEncoding]) return 0;
        return (int32_t)strlen(out);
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

void diri_os_clipboard_set(const char *utf8, int32_t len) { diri_os_clipboard_set_rich(utf8, len, NULL, 0); }

void diri_os_clipboard_set_rich(const char *utf8, int32_t len, const char *html, int32_t html_len) {
    if (!utf8 || len <= 0) return;
    @autoreleasepool {
        NSString *s = [[NSString alloc] initWithBytes:utf8 length:(NSUInteger)len encoding:NSUTF8StringEncoding];
        if (s) {
            NSPasteboard *pb = diri_pb();
            [pb clearContents];
            [pb setString:s forType:NSPasteboardTypeString];
            if (html && html_len > 0) [pb setData:[NSData dataWithBytes:html length:(NSUInteger)html_len] forType:NSPasteboardTypeHTML];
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

// ── Clipboard peek (clip_peek.odin) ──────────────────────────────────────────
// A small picture of the image on the clipboard, asked for when the window gets the keys. The
// clipboard is only read; nothing is written to it, to disk or to a log.

int64_t diri_os_clipboard_change(void) { return (int64_t)diri_pb().changeCount; }

#define PEEK_TEX_W 288 // one size for every picture, so the atlas gives them all the same place
#define PEEK_TEX_H 128
#define PEEK_MAX_BYTES (96u << 20)
static os_unfair_lock g_peek_lock = OS_UNFAIR_LOCK_INIT; // over the four below
static uint8_t *g_peek_rgba = NULL; // PEEK_TEX_W x PEEK_TEX_H, while a peek is up
static int32_t g_peek_w = 0;        // how much of its width the picture takes; all of its height
static int32_t g_peek_state = 0;    // 0: being read, 1: ready, -1: not a picture
static uint32_t g_peek_seq = 0;

// Any thread. The picture scaled to PEEK_TEX_H, and cut about its middle when it is very wide or tall.
static uint8_t *peek_draw(CGImageSourceRef src, int32_t *out_w) {
    if (!src || CGImageSourceGetCount(src) < 1) return NULL;
    NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
    CGFloat iw = [props[(__bridge id)kCGImagePropertyPixelWidth] doubleValue];
    CGFloat ih = [props[(__bridge id)kCGImagePropertyPixelHeight] doubleValue];
    if (iw < 1 || ih < 1) return NULL;
    // Enough pixels that the side which fills the height is still sharp.
    CGFloat longest = fmin(fmax(iw, ih) / fmin(iw, ih) * PEEK_TEX_W, 4096);
    NSDictionary *opt = @{(__bridge id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                          (__bridge id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                          (__bridge id)kCGImageSourceThumbnailMaxPixelSize: @(longest)};
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opt);
    if (!cg) return NULL;
    CGFloat w = CGImageGetWidth(cg), h = CGImageGetHeight(cg); // turned upright by now
    CGFloat aspect = fmin(fmax(w / h, 0.7), (CGFloat)PEEK_TEX_W / PEEK_TEX_H);
    int32_t pw = (int32_t)lround(PEEK_TEX_H * aspect);
    uint8_t *rgba = calloc((size_t)PEEK_TEX_W * PEEK_TEX_H, 4);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB(); // as the other pictures in the atlas
    CGContextRef ctx = rgba ? CGBitmapContextCreate(rgba, PEEK_TEX_W, PEEK_TEX_H, 8, PEEK_TEX_W * 4, cs,
                                                    (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big)) : NULL;
    CGColorSpaceRelease(cs);
    if (ctx) {
        CGFloat k = fmax(pw / w, PEEK_TEX_H / h);
        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
        CGContextClipToRect(ctx, CGRectMake(0, 0, pw, PEEK_TEX_H));
        CGContextDrawImage(ctx, CGRectMake((pw - w * k) * 0.5, (PEEK_TEX_H - h * k) * 0.5, w * k, h * k), cg);
        CGContextRelease(ctx);
        *out_w = pw;
    } else {
        free(rgba);
        rgba = NULL;
    }
    CGImageRelease(cg);
    return rgba;
}

void diri_os_clipboard_peek_end(void) {
    os_unfair_lock_lock(&g_peek_lock);
    g_peek_seq++; // a picture still being read is dropped when it comes
    free(g_peek_rgba);
    g_peek_rgba = NULL;
    g_peek_state = 0;
    os_unfair_lock_unlock(&g_peek_lock);
}

// Starts reading the picture. False: the clipboard has something else, or macOS would ask the person
// about it. The picture itself is read here, and made small on another thread.
bool diri_os_clipboard_peek_begin(void) {
    diri_os_clipboard_peek_end();
    @autoreleasepool {
        NSPasteboard *pb = diri_pb();
        if (@available(macOS 15.4, *)) {
            if (pb != g_private_pb && pb.accessBehavior != NSPasteboardAccessBehaviorAlwaysAllow) return false;
        }
        NSArray<NSPasteboardType> *types = pb.types;
        // Passwords and the like, by the marks apps agree on (nspasteboard.org).
        for (NSString *t in @[@"org.nspasteboard.ConcealedType", @"org.nspasteboard.TransientType"])
            if ([types containsObject:t]) return false;
        NSData *data = nil;
        NSURL *file = nil;
        if ([types containsObject:NSPasteboardTypeFileURL]) {
            // Finder also leaves the file's name as text and its icon as a picture.
            if (pb.pasteboardItems.count != 1) return false;
            NSString *s = [pb stringForType:NSPasteboardTypeFileURL];
            file = s ? [NSURL URLWithString:s].filePathURL : nil;
            if (!file.path || !drag_path_is_image(file.path)) return false;
            if (diri_os_probe_path(file.path.fileSystemRepresentation) != 1) return false; // gone, or only in iCloud
        } else {
            // Words copied from a spreadsheet or a document bring a picture of themselves along.
            if ([types containsObject:NSPasteboardTypeString]) return false;
            NSPasteboardType t = [pb availableTypeFromArray:@[NSPasteboardTypePNG, NSPasteboardTypeTIFF]];
            data = t ? [pb dataForType:t] : nil;
            if (data.length == 0 || data.length > PEEK_MAX_BYTES) return false;
        }
        uint32_t seq = g_peek_seq;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                CGImageSourceRef src = data ? CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL)
                                            : CGImageSourceCreateWithURL((__bridge CFURLRef)file, NULL);
                int32_t w = 0;
                uint8_t *rgba = peek_draw(src, &w);
                if (src) CFRelease(src);
                os_unfair_lock_lock(&g_peek_lock);
                bool wanted = seq == g_peek_seq;
                if (wanted) {
                    g_peek_rgba = rgba;
                    g_peek_w = w;
                    g_peek_state = rgba ? 1 : -1;
                }
                os_unfair_lock_unlock(&g_peek_lock);
                if (wanted) diri_os_request_render();
                else free(rgba);
            }
        });
        return true;
    }
}

// 1: ready, with where it is in the atlas and its width over its height. 0: still being read. -1: not a picture.
int32_t diri_os_clipboard_peek_tex(float *aspect, float *u0, float *v0, float *u1, float *v1) {
    os_unfair_lock_lock(&g_peek_lock);
    int32_t state = g_peek_state;
    os_unfair_lock_unlock(&g_peek_lock);
    if (state != 1) return state; // once ready, only the main thread touches it
    static const char *key = "diri:clipboard-peek";
    static uint32_t uploaded = 0;
    int slot = -1;
    for (int i = 0; i < MAX_CACHED_IMAGES && slot < 0; i++)
        if (g_img_cache[i].state == 2 && strcmp(g_img_cache[i].url, key) == 0) slot = i;
    if (slot >= 0 && uploaded == g_peek_seq) { // drawn before, and the atlas hasn't started over since
        *u0 = g_img_cache[slot].u0; *v0 = g_img_cache[slot].v0;
        *u1 = g_img_cache[slot].u1; *v1 = g_img_cache[slot].v1;
    } else {
        if (diri_os_image_update_rgba(key, g_peek_rgba, PEEK_TEX_W, PEEK_TEX_H, u0, v0, u1, v1) != 1) return -1;
        uploaded = g_peek_seq;
    }
    *u1 = *u0 + (*u1 - *u0) * (float)g_peek_w / PEEK_TEX_W;
    *aspect = (float)g_peek_w / PEEK_TEX_H;
    return 1;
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

int32_t diri_os_pick_folder(char *out_buf, int32_t cap) { return diri_os_pick_folder_from(NULL, out_buf, cap); }

int32_t diri_os_pick_folder_from(const char *start, char *out_buf, int32_t cap) {
    if (!out_buf || cap <= 1) return 0;
    @autoreleasepool {
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        panel.canChooseFiles = NO;
        panel.canChooseDirectories = YES;
        panel.allowsMultipleSelection = NO;
        panel.canCreateDirectories = YES;
        panel.prompt = @"Select";
        if (start && start[0]) panel.directoryURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:start] isDirectory:YES];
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

int32_t diri_os_save_file(const char *default_name, const char *ext, char *out_buf, int32_t cap) {
    (void)ext;
    if (!out_buf || cap <= 1) return 0;
    @autoreleasepool {
        NSSavePanel *panel = [NSSavePanel savePanel];
        panel.canCreateDirectories = YES;
        if (default_name && default_name[0]) {
            panel.nameFieldStringValue = [NSString stringWithUTF8String:default_name];
        }
        panel.prompt = @"Save";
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

int32_t diri_os_pick_file(const char *ext, char *out_buf, int32_t cap) {
    (void)ext;
    if (!out_buf || cap <= 1) return 0;
    @autoreleasepool {
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        panel.canChooseFiles = YES;
        panel.canChooseDirectories = NO;
        panel.allowsMultipleSelection = NO;
        panel.prompt = @"Open";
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
    if (vb_w * sc > IMG_ATLAS_MAX_W) sc = IMG_ATLAS_MAX_W / vb_w;
    if (vb_h * sc > IMG_ATLAS_MAX_H) sc = fmin(sc, IMG_ATLAS_MAX_H / vb_h);
    int32_t pw = (int32_t)fmax(24.0, round(vb_w * sc));
    int32_t ph = (int32_t)fmax(24.0, round(vb_h * sc));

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
                FONT_REF fr = font_get((float)fsz, 1);
                CGColorRef cgcol = CGColorCreateGenericRGB(tr, tg, tb, 1.0);
                NSDictionary *attrs = @{
                    (__bridge NSString *)kCTFontAttributeName: (__bridge id)fr.font,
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
    int32_t ax = 1, ay = 1;
    if (!img_atlas_alloc(pw, ph, &ax, &ay)) { free(rgba); return false; }
    [g_img_tex replaceRegion:MTLRegionMake2D((NSUInteger)ax, (NSUInteger)ay, (NSUInteger)pw, (NSUInteger)ph)
                 mipmapLevel:0
                   withBytes:rgba
                 bytesPerRow:(NSUInteger)(pw * 4)];
    free(rgba);

    g_img_cache[slot_idx].px = ax;
    g_img_cache[slot_idx].py = ay;
    g_img_cache[slot_idx].pw = pw;
    g_img_cache[slot_idx].ph = ph;
    g_img_cache[slot_idx].last_used = ++g_img_use_serial;
    g_img_cache[slot_idx].nat_w = (float)vb_w;
    g_img_cache[slot_idx].nat_h = (float)vb_h;
    g_img_cache[slot_idx].u0 = (float)ax / (float)IMG_ATLAS_SIZE;
    g_img_cache[slot_idx].v0 = (float)ay / (float)IMG_ATLAS_SIZE;
    g_img_cache[slot_idx].u1 = (float)(ax + pw) / (float)IMG_ATLAS_SIZE;
    g_img_cache[slot_idx].v1 = (float)(ay + ph) / (float)IMG_ATLAS_SIZE;
    g_img_cache[slot_idx].state = 2;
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
    if (!img) return out;
    CGImageRef cg = [img CGImageForProposedRect:NULL context:nil hints:nil];
    if (!cg) return out;
    // Pixel size, not point size: a Retina screenshot keeps its full detail.
    CGFloat nat_w = (CGFloat)CGImageGetWidth(cg);
    CGFloat nat_h = (CGFloat)CGImageGetHeight(cg);
    if (nat_w <= 0 || nat_h <= 0) return out;
    CGFloat sc = 1.0;
    if (nat_w > IMG_ATLAS_MAX_W) sc = fmin(sc, IMG_ATLAS_MAX_W / nat_w);
    if (nat_h > IMG_ATLAS_MAX_H) sc = fmin(sc, IMG_ATLAS_MAX_H / nat_h);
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
        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
        CGContextDrawImage(ctx, CGRectMake(0, 0, pw, ph), cg);
        CGContextRelease(ctx);
    }
    return (DecodedImage){ rgba, pw, ph, (float)nat_w, (float)nat_h };
}

// Main thread: puts a decoded image (or an SVG's data) in the atlas and takes its pixels.
uint32_t diri_os_image_gen(void) { return g_img_gen; } // changes whenever an image finishes loading

static void upload_decoded_image_to_slot(int slot_idx, NSData *svg, DecodedImage im) {
    g_img_gen++;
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
    int32_t ax = 1, ay = 1;
    if (!img_atlas_alloc(pw, ph, &ax, &ay)) {
        free(rgba);
        g_img_cache[slot_idx].state = -1;
        return;
    }

    [g_img_tex replaceRegion:MTLRegionMake2D((NSUInteger)ax, (NSUInteger)ay, (NSUInteger)pw, (NSUInteger)ph)
                 mipmapLevel:0
                   withBytes:rgba
                 bytesPerRow:(NSUInteger)(pw * 4)];
    free(rgba);

    g_img_cache[slot_idx].px = ax;
    g_img_cache[slot_idx].py = ay;
    g_img_cache[slot_idx].pw = pw;
    g_img_cache[slot_idx].ph = ph;
    g_img_cache[slot_idx].last_used = ++g_img_use_serial;
    g_img_cache[slot_idx].nat_w = (float)nat_w;
    g_img_cache[slot_idx].nat_h = (float)nat_h;
    g_img_cache[slot_idx].u0 = (float)ax / (float)IMG_ATLAS_SIZE;
    g_img_cache[slot_idx].v0 = (float)ay / (float)IMG_ATLAS_SIZE;
    g_img_cache[slot_idx].u1 = (float)(ax + pw) / (float)IMG_ATLAS_SIZE;
    g_img_cache[slot_idx].v1 = (float)(ay + ph) / (float)IMG_ATLAS_SIZE;
    g_img_cache[slot_idx].state = 2;
}

// ── Full-size attachment (attachment_zoom.odin) ─────────────────────────────
// The atlas caps images at 1280x960, too soft for a full-window view. The one open image is decoded
// again at up to the screen's pixel size into its own mipmapped texture (mips keep it clean while it
// is small mid-flight), and released when the view closes.
static char g_zoom_path[1024];
static int32_t g_zoom_state = 0; // 0 none, 1 loading, 2 ready, -1 failed
static uint32_t g_zoom_gen = 0;
static float g_zoom_nat_w = 0, g_zoom_nat_h = 0;

static DecodedImage decode_image_max(NSData *data, CGFloat max_side) {
    DecodedImage out = {0};
    if (!data || data.length == 0) return out;
    NSImage *img = [[NSImage alloc] initWithData:data];
    if (!img) return out;
    CGImageRef cg = [img CGImageForProposedRect:NULL context:nil hints:nil];
    if (!cg) return out;
    if (data_is_svg(data) || img.representations.firstObject.pixelsWide <= 0) {
        // Drawn, not stored, pixels (SVG, PDF): as sharp as the largest it will show.
        CGFloat k = max_side / fmax(fmax(img.size.width, img.size.height), 1.0);
        NSRect big = NSMakeRect(0, 0, round(img.size.width * k), round(img.size.height * k));
        CGImageRef sharp = [img CGImageForProposedRect:&big context:nil hints:nil];
        if (sharp) cg = sharp;
    }
    // Pixel size, not point size: a Retina screenshot keeps its full detail.
    CGFloat nat_w = (CGFloat)CGImageGetWidth(cg), nat_h = (CGFloat)CGImageGetHeight(cg);
    if (nat_w <= 0 || nat_h <= 0) return out;
    // More than the screen holds, for zooming in: a long page stays readable. 24 million pixels at
    // most (about 128 MB with mips), while it is open.
    CGFloat sc = fmin(1.0, fmin(16384.0 / fmax(nat_w, nat_h), sqrt(24e6 / (nat_w * nat_h))));
    int32_t pw = (int32_t)fmax(1.0, round(nat_w * sc)), ph = (int32_t)fmax(1.0, round(nat_h * sc));
    uint8_t *rgba = calloc((size_t)pw * (size_t)ph * 4, 1);
    if (!rgba) return out;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(rgba, (size_t)pw, (size_t)ph, 8, (size_t)pw * 4, cs,
                                             (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big));
    CGColorSpaceRelease(cs);
    if (!ctx) { free(rgba); return out; }
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, pw, ph), cg);
    CGContextRelease(ctx);
    // Natural size in points, like the atlas reports it.
    return (DecodedImage){ rgba, pw, ph, (float)img.size.width, (float)img.size.height };
}

static void zoom_upload(DecodedImage im) {
    if (!im.rgba || !g_device || !g_queue) { free(im.rgba); g_zoom_state = -1; return; }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:(NSUInteger)im.pw
                                                                                 height:(NSUInteger)im.ph
                                                                              mipmapped:YES];
    td.usage = MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> tex = [g_device newTextureWithDescriptor:td];
    MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:(NSUInteger)im.pw
                                                                                 height:(NSUInteger)im.ph
                                                                              mipmapped:NO];
    sd.storageMode = cpu_texture_mode();
    id<MTLTexture> staging = [g_device newTextureWithDescriptor:sd];
    if (!tex || !staging) { free(im.rgba); g_zoom_state = -1; return; }
    [staging replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger)im.pw, (NSUInteger)im.ph)
               mipmapLevel:0
                 withBytes:im.rgba
               bytesPerRow:(NSUInteger)im.pw * 4];
    free(im.rgba);
    id<MTLCommandBuffer> cb = [g_queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:staging sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake((NSUInteger)im.pw, (NSUInteger)im.ph, 1)
                toTexture:tex destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit generateMipmapsForTexture:tex];
    [blit endEncoding];
    [cb commit]; // queued ahead of the next frame's draw on the same queue
    if (!g_zoom_sampler) {
        MTLSamplerDescriptor *zsd = [[MTLSamplerDescriptor alloc] init];
        zsd.minFilter = MTLSamplerMinMagFilterLinear;
        zsd.magFilter = MTLSamplerMinMagFilterLinear;
        zsd.mipFilter = MTLSamplerMipFilterLinear;
        zsd.sAddressMode = MTLSamplerAddressModeClampToEdge;
        zsd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        g_zoom_sampler = [g_device newSamplerStateWithDescriptor:zsd];
    }
    g_zoom_tex = tex;
    g_zoom_nat_w = im.nat_w;
    g_zoom_nat_h = im.nat_h;
    g_zoom_state = 2;
}

static NSURLRequest *image_request(NSURL *nsurl) {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:nsurl
                                                       cachePolicy:NSURLRequestUseProtocolCachePolicy
                                                   timeoutInterval:6.0];
    [req setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Diri/2.0" forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"image/png,image/jpeg,image/webp,image/gif,image/svg+xml,*/*;q=0.8" forHTTPHeaderField:@"Accept"];
    return req;
}

// An inline image already loaded. Use the original bytes if cached, otherwise
// keep the atlas copy. Opening a preview never sends another HTTP request.
static NSData *zoom_image_data(NSString *source) {
    if ([source hasPrefix:@"https://"] || [source hasPrefix:@"http://"]) {
        NSURL *url = [NSURL URLWithString:source];
        return url ? [[NSURLCache sharedURLCache] cachedResponseForRequest:image_request(url)].data : nil;
    }
    NSString *path = [source hasPrefix:@"file://"] ? [[NSURL URLWithString:source] path] : source;
    return path ? [NSData dataWithContentsOfFile:path] : nil;
}

bool diri_os_clipboard_set_picture(const char *path) {
    if (!path || !path[0]) return false;
    @autoreleasepool {
        NSString *ps = [NSString stringWithUTF8String:path];
        NSData *data = ps ? zoom_image_data(ps) : nil;
        NSImage *img = data.length > 0 ? [[NSImage alloc] initWithData:data] : nil;
        if (!img) return false;
        static const uint8_t png_sig[4] = {0x89, 'P', 'N', 'G'};
        NSData *png = nil;
        if (data.length > 4 && memcmp(data.bytes, png_sig, 4) == 0) {
            png = data;
        } else {
            CGImageRef cg = [img CGImageForProposedRect:NULL context:nil hints:nil];
            if (cg) png = [[[NSBitmapImageRep alloc] initWithCGImage:cg] representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        }
        if (!png) return false;
        // One item with both, so an app pastes one thing: the picture, or the file.
        NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
        [item setData:png forType:NSPasteboardTypePNG];
        if ([ps hasPrefix:@"/"]) [item setString:[NSURL fileURLWithPath:ps].absoluteString forType:NSPasteboardTypeFileURL];
        NSPasteboard *pb = diri_pb();
        [pb clearContents];
        return [pb writeObjects:@[item]];
    }
}

// 1 = ready (sizes out), 0 = loading, -1 = unavailable. NULL or "" releases the texture.
int32_t diri_os_zoom_image(const char *path, float *out_w, float *out_h) {
    if (!path || !path[0]) {
        if (g_zoom_state != 0 || g_zoom_tex) { g_zoom_tex = nil; g_zoom_state = 0; g_zoom_path[0] = 0; g_zoom_gen++; }
        return 0;
    }
    if (!g_device) return -1;
    if (g_zoom_state != 0 && strcmp(g_zoom_path, path) == 0) {
        if (g_zoom_state == 2) {
            if (out_w) *out_w = g_zoom_nat_w;
            if (out_h) *out_h = g_zoom_nat_h;
            return 1;
        }
        return g_zoom_state == 1 ? 0 : -1;
    }
    if (strlen(path) >= sizeof(g_zoom_path)) return -1;
    strcpy(g_zoom_path, path);
    g_zoom_tex = nil;
    g_zoom_state = 1;
    uint32_t gen = ++g_zoom_gen;
    NSString *ps = [NSString stringWithUTF8String:path];
    NSScreen *scr = NSScreen.mainScreen;
    CGFloat max_side = scr ? fmax(scr.frame.size.width, scr.frame.size.height) * scr.backingScaleFactor : 4096.0;
    max_side = fmin(fmax(max_side, 1024.0), 4096.0);
    if (g_headless_images_inline) {
        zoom_upload(decode_image_max(zoom_image_data(ps), max_side));
        return diri_os_zoom_image(path, out_w, out_h);
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        DecodedImage im = decode_image_max(zoom_image_data(ps), max_side);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gen != g_zoom_gen) { free(im.rgba); return; } // closed or replaced meanwhile
            zoom_upload(im);
            DiriMetalView *v = g_active_view;
            if (v) [v requestDataFrame];
        });
    });
    return 0;
}

static void load_image_file_now(int slot, NSString *path) {
    if (path && drag_path_is_video(path)) {
        DecodedImage im = {0};
        (void)diri_video_decode_poster(path.UTF8String, (float)IMG_ATLAS_MAX_W, (float)IMG_ATLAS_MAX_H,
                                       &im.rgba, &im.pw, &im.ph, &im.nat_w, &im.nat_h);
        upload_decoded_image_to_slot(slot, nil, im);
        return;
    }
    NSData *data = path ? [NSData dataWithContentsOfFile:path] : nil;
    bool svg = data_is_svg(data);
    upload_decoded_image_to_slot(slot, svg ? data : nil, svg ? (DecodedImage){0} : decode_image(data));
}

// Tests: local images asked for from now on stay "loading"; off finishes them.
void diri_os_headless_images_hold(bool on) {
    g_headless_images_held = on;
    for (int i = 0; !on && i < MAX_CACHED_IMAGES; i++) {
        if (g_img_cache[i].state == 1 && g_img_cache[i].url[0] == '/') load_image_file_now(i, [NSString stringWithUTF8String:g_img_cache[i].url]);
    }
}

// Tests, while held: the picture asked for first arrives, as they do in the app, one after the other.
bool diri_os_headless_images_arrive(void) {
    int first = -1;
    for (int i = 0; i < MAX_CACHED_IMAGES; i++) {
        if (g_img_cache[i].state != 1 || g_img_cache[i].url[0] != '/') continue;
        if (first < 0 || g_img_cache[i].last_used < g_img_cache[first].last_used) first = i;
    }
    if (first >= 0) load_image_file_now(first, [NSString stringWithUTF8String:g_img_cache[first].url]);
    return first >= 0;
}

// All taken: the one nobody has drawn for longest, if that is a while. Its place in the atlas stays as
// it is until the atlas starts over. -1: all are in use.
static int image_slot_reuse(double now) {
    int oldest = -1;
    for (int i = 0; i < MAX_CACHED_IMAGES; i++) {
        if (g_img_cache[i].state == 1 || now - g_img_cache[i].used < 2.0) continue;
        if (oldest < 0 || g_img_cache[i].used < g_img_cache[oldest].used) oldest = i;
    }
    if (oldest >= 0) memset(&g_img_cache[oldest], 0, sizeof g_img_cache[oldest]);
    return oldest;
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
    double now = CACurrentMediaTime();
    for (int i = 0; i < MAX_CACHED_IMAGES; i++) {
        if (g_img_cache[i].state != 0 && strcmp(g_img_cache[i].url, url) == 0) {
            g_img_cache[i].used = now;
            g_img_cache[i].last_used = ++g_img_use_serial;
            g_img_cache[i].last_frame = g_frame_serial;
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
    if (free_slot < 0) free_slot = image_slot_reuse(now);
    if (free_slot < 0) return -1;
    g_img_cache[free_slot].used = now;
    g_img_cache[free_slot].last_used = ++g_img_use_serial;
    g_img_cache[free_slot].last_frame = g_frame_serial;

    strncpy(g_img_cache[free_slot].url, url, sizeof(g_img_cache[free_slot].url) - 1);
    g_img_cache[free_slot].url[sizeof(g_img_cache[free_slot].url) - 1] = '\0';
    g_img_cache[free_slot].state = 1; // loading

    NSString *url_str = [NSString stringWithUTF8String:url];
    if (!url_str) { g_img_cache[free_slot].state = -1; return -1; }

    int slot = free_slot;
    if ([url_str hasPrefix:@"http://"] || [url_str hasPrefix:@"https://"]) {
        NSURL *nsurl = [NSURL URLWithString:url_str];
        if (!nsurl) { g_img_cache[slot].state = -1; return -1; }
        if (drag_path_is_video(nsurl.path)) { // its first frame; only the parts needed are fetched
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                DecodedImage im = {0};
                (void)diri_video_decode_poster(url_str.UTF8String, (float)IMG_ATLAS_MAX_W, (float)IMG_ATLAS_MAX_H,
                                               &im.rgba, &im.pw, &im.ph, &im.nat_w, &im.nat_h);
                dispatch_async(dispatch_get_main_queue(), ^{
                    upload_decoded_image_to_slot(slot, nil, im);
                    DiriMetalView *v = g_active_view;
                    if (v) [v requestDataFrame];
                });
            });
            return 0;
        }
        NSURLRequest *req = image_request(nsurl);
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
        bool is_vid = fpath && drag_path_is_video(fpath);
        if (g_headless_images_held) return 0;
        if (g_headless_images_inline) {
            // Headless renders have no main run loop to finish an async load: decode inline.
            load_image_file_now(slot, fpath);
            return diri_os_image_slot(url, out_w, out_h, out_u0, out_v0, out_u1, out_v1);
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSData *svg_data = nil;
            DecodedImage im = {0};
            if (is_vid) {
                (void)diri_video_decode_poster(fpath.UTF8String, (float)IMG_ATLAS_MAX_W, (float)IMG_ATLAS_MAX_H,
                                               &im.rgba, &im.pw, &im.ph, &im.nat_w, &im.nat_h);
            } else {
                NSData *data = fpath ? [NSData dataWithContentsOfFile:fpath] : nil;
                if (data_is_svg(data)) svg_data = data;
                else im = decode_image(data);
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                upload_decoded_image_to_slot(slot, svg_data, im);
                DiriMetalView *v = g_active_view;
                if (v) [v requestDataFrame]; // several images finish together: one frame
            });
        });
        return 0;
    }
}

// ── Animated images in the atlas (whats_new.odin) ────────────────────────────
// A GIF keeps the place diri_os_image_slot gave its first frame; each later frame is decoded at
// that size on a background queue and written over it. One decode per image at a time: a slow
// one skips frames rather than queueing them. Nothing runs unless a frame is asked for.
#define MAX_ANIM_IMAGES 8
#define MAX_ANIM_FRAMES 600
typedef struct {
    char path[512];
    int32_t count;       // frames; 1 = a still
    float *delays;       // ms, `count` of them
    CGImageSourceRef src;
    int32_t shown;       // frame in the atlas now
    bool busy;
    uint32_t used;
} AnimEntry;
static AnimEntry g_anim[MAX_ANIM_IMAGES];
static uint32_t g_anim_tick = 0;
static dispatch_queue_t g_anim_queue;

static AnimEntry *anim_entry(const char *path, bool make) {
    AnimEntry *free_e = NULL, *old = NULL;
    for (int i = 0; i < MAX_ANIM_IMAGES; i++) {
        AnimEntry *e = &g_anim[i];
        if (e->path[0] && strcmp(e->path, path) == 0) { e->used = ++g_anim_tick; return e; }
        if (!e->path[0] && !free_e) free_e = e;
        if (e->path[0] && !e->busy && (!old || e->used < old->used)) old = e;
    }
    if (!make || strlen(path) >= sizeof(g_anim[0].path)) return NULL;
    AnimEntry *e = free_e ? free_e : old;
    if (!e) return NULL;
    if (e->src) CFRelease(e->src);
    free(e->delays);
    memset(e, 0, sizeof *e);
    strcpy(e->path, path);
    e->used = ++g_anim_tick;
    NSURL *u = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path] ?: @""];
    CGImageSourceRef src = u ? CGImageSourceCreateWithURL((__bridge CFURLRef)u, NULL) : NULL;
    size_t n = src ? CGImageSourceGetCount(src) : 0;
    if (n > MAX_ANIM_FRAMES) n = MAX_ANIM_FRAMES;
    e->count = n > 0 ? (int32_t)n : 1;
    if (n > 1) {
        e->src = src;
        e->delays = calloc(n, sizeof(float));
        for (size_t i = 0; i < n && e->delays; i++) {
            float d = 100.0f;
            CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, i, NULL);
            if (props) {
                CFDictionaryRef gif = CFDictionaryGetValue(props, kCGImagePropertyGIFDictionary);
                CFDictionaryRef png = CFDictionaryGetValue(props, kCGImagePropertyPNGDictionary);
                CFNumberRef num = NULL;
                if (gif) {
                    num = CFDictionaryGetValue(gif, kCGImagePropertyGIFUnclampedDelayTime);
                    if (!num) num = CFDictionaryGetValue(gif, kCGImagePropertyGIFDelayTime);
                } else if (png) {
                    num = CFDictionaryGetValue(png, kCGImagePropertyAPNGUnclampedDelayTime);
                    if (!num) num = CFDictionaryGetValue(png, kCGImagePropertyAPNGDelayTime);
                }
                double sec = 0;
                if (num && CFNumberGetValue(num, kCFNumberDoubleType, &sec) && sec > 0.0) d = (float)(sec * 1000.0);
                CFRelease(props);
            }
            // Browsers draw 0 and 10 ms frames at 100 ms; so does this.
            e->delays[i] = d <= 10.0f ? 100.0f : d;
        }
    } else if (src) {
        CFRelease(src);
    }
    return e;
}

int32_t diri_os_image_frames(const char *path, float *out_delays_ms, int32_t cap) {
    if (!path || !path[0]) return 0;
    AnimEntry *e = anim_entry(path, true);
    if (!e) return 1;
    for (int32_t i = 0; out_delays_ms && e->delays && i < cap && i < e->count; i++) out_delays_ms[i] = e->delays[i];
    return e->count;
}

// Draws frame `idx` of `src` into a pw x ph bitmap, as decode_image draws the first.
static uint8_t *anim_decode(CGImageSourceRef src, int32_t idx, int32_t pw, int32_t ph) {
    CGImageRef cg = CGImageSourceCreateImageAtIndex(src, (size_t)idx, NULL);
    if (!cg) return NULL;
    uint8_t *rgba = calloc((size_t)pw * (size_t)ph * 4, 1);
    if (rgba) {
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(rgba, (size_t)pw, (size_t)ph, 8, (size_t)pw * 4, cs,
                                                 (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big));
        CGColorSpaceRelease(cs);
        if (ctx) {
            CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
            CGContextDrawImage(ctx, CGRectMake(0, 0, pw, ph), cg);
            CGContextRelease(ctx);
        }
    }
    CGImageRelease(cg);
    return rgba;
}

int32_t diri_os_image_show_frame(const char *path, int32_t idx) {
    if (!path || !path[0]) return -1;
    AnimEntry *e = anim_entry(path, false);
    if (!e || !e->src || e->count < 2) return 0;
    idx = ((idx % e->count) + e->count) % e->count;
    if (idx == e->shown || e->busy) return e->shown;
    int slot = -1;
    for (int i = 0; i < MAX_CACHED_IMAGES; i++) {
        if (g_img_cache[i].state == 2 && strcmp(g_img_cache[i].url, path) == 0) { slot = i; break; }
    }
    if (slot < 0 || !g_img_tex) return e->shown;
    int32_t pw = g_img_cache[slot].pw;
    int32_t ph = g_img_cache[slot].ph;
    if (pw <= 0 || ph <= 0) return e->shown;
    CGImageSourceRef src = (CGImageSourceRef)CFRetain(e->src);
    char *want = strdup(e->path); // freed by `put`, which runs once
    if (!want) { CFRelease(src); return e->shown; }
    void (^put)(uint8_t *) = ^(uint8_t *rgba) {
        AnimEntry *now = anim_entry(want, false);
        if (now) now->busy = false;
        img_atlas_ensure_nonvolatile();
        // Still the same file at the same decoded size (it may have moved during compaction).
        bool same = rgba && now && g_img_tex && g_img_cache[slot].state == 2 && strcmp(g_img_cache[slot].url, want) == 0 &&
                    g_img_cache[slot].pw == pw && g_img_cache[slot].ph == ph;
        if (same) {
            [g_img_tex replaceRegion:MTLRegionMake2D((NSUInteger)g_img_cache[slot].px, (NSUInteger)g_img_cache[slot].py, (NSUInteger)pw, (NSUInteger)ph)
                         mipmapLevel:0
                           withBytes:rgba
                         bytesPerRow:(NSUInteger)pw * 4];
            g_img_gen++;
            now->shown = idx;
        }
        free(rgba);
        free(want);
    };
    e->busy = true;
    if (g_headless_images_inline) {
        put(anim_decode(src, idx, pw, ph));
        CFRelease(src);
        return e->shown;
    }
    if (!g_anim_queue) g_anim_queue = dispatch_queue_create("diri.anim", DISPATCH_QUEUE_SERIAL);
    dispatch_async(g_anim_queue, ^{
        uint8_t *rgba = anim_decode(src, idx, pw, ph);
        CFRelease(src);
        dispatch_async(dispatch_get_main_queue(), ^{
            put(rgba);
            DiriMetalView *v = g_active_view;
            if (v) [v requestDataFrame];
        });
    });
    return e->shown;
}

// Reuses a single atlas region for a live RGBA8 surface (e.g. Phone pane frames) with zero
// per-frame texture reallocation. Returns 1 on success, -1 on failure.
int32_t diri_os_image_update_rgba(
    const char *key,
    const uint8_t *rgba,
    int32_t w,
    int32_t h,
    float *out_u0,
    float *out_v0,
    float *out_u1,
    float *out_v1
) {
    if (!key || !key[0] || !rgba || w < 1 || h < 1 || !g_device) return -1;
    if (w > (int32_t)IMG_ATLAS_MAX_W || h > (int32_t)IMG_ATLAS_MAX_H) return -1;
    ensure_img_atlas();
    if (!g_img_tex) return -1;

    int slot = -1;
    int free_slot = -1;
    for (int i = 0; i < MAX_CACHED_IMAGES; i++) {
        if (g_img_cache[i].state != 0 && strcmp(g_img_cache[i].url, key) == 0) {
            slot = i;
            break;
        }
        if (g_img_cache[i].state == 0 && free_slot < 0) free_slot = i;
    }
    if (slot < 0 && free_slot < 0) free_slot = image_slot_reuse(CACurrentMediaTime());
    if (slot < 0) slot = free_slot;
    if (slot < 0) return -1;

    int32_t ax = 0, ay = 0;
    bool reuse_rect = false;
    if (g_img_cache[slot].state == 2 && strcmp(g_img_cache[slot].url, key) == 0 &&
        g_img_cache[slot].pw == w && g_img_cache[slot].ph == h &&
        g_img_cache[slot].px >= 0 && g_img_cache[slot].py >= 0 &&
        g_img_cache[slot].px + w <= g_img_atlas_size && g_img_cache[slot].py + h <= g_img_atlas_h) {
        ax = g_img_cache[slot].px;
        ay = g_img_cache[slot].py;
        reuse_rect = true;
    }

    if (!reuse_rect) {
        if (!img_atlas_alloc(w, h, &ax, &ay)) return -1;
        // Compaction may have evicted the old slot if it was cold; re-claim a free slot if needed.
        if (g_img_cache[slot].state == 0 && free_slot >= 0) slot = free_slot;
        strncpy(g_img_cache[slot].url, key, sizeof(g_img_cache[slot].url) - 1);
        g_img_cache[slot].url[sizeof(g_img_cache[slot].url) - 1] = '\0';
        g_img_cache[slot].px = ax;
        g_img_cache[slot].py = ay;
        g_img_cache[slot].pw = w;
        g_img_cache[slot].ph = h;
        g_img_cache[slot].u0 = (float)ax / (float)IMG_ATLAS_SIZE;
        g_img_cache[slot].v0 = (float)ay / (float)IMG_ATLAS_SIZE;
        g_img_cache[slot].u1 = (float)(ax + w) / (float)IMG_ATLAS_SIZE;
        g_img_cache[slot].v1 = (float)(ay + h) / (float)IMG_ATLAS_SIZE;
    }

    [g_img_tex replaceRegion:MTLRegionMake2D((NSUInteger)ax, (NSUInteger)ay, (NSUInteger)w, (NSUInteger)h)
                 mipmapLevel:0
                   withBytes:rgba
                 bytesPerRow:(NSUInteger)w * 4];
    g_img_gen++;
    g_img_cache[slot].nat_w = (float)w;
    g_img_cache[slot].nat_h = (float)h;
    g_img_cache[slot].state = 2;
    g_img_cache[slot].used = CACurrentMediaTime();
    g_img_cache[slot].last_used = ++g_img_use_serial;
    g_img_cache[slot].last_frame = g_frame_serial;

    if (out_u0) *out_u0 = g_img_cache[slot].u0;
    if (out_v0) *out_v0 = g_img_cache[slot].v0;
    if (out_u1) *out_u1 = g_img_cache[slot].u1;
    if (out_v1) *out_v1 = g_img_cache[slot].v1;
    return 1;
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
    // As far in from the sheet's left edge as from its top (traffic_lights_left, window_chrome.odin).
    CGFloat x0 = target_top - 7.0;
    CGFloat xs[3] = { x0, x0 + 20.0, x0 + 40.0 };
    for (int i = 0; i < 3; i++) {
        if (!btns[i]) continue;
        NSRect f = btns[i].frame;
        f.origin.x = xs[i];
        f.origin.y = round(local_pt.y - f.size.height * 0.5);
        [btns[i] setFrameOrigin:f.origin];
        // Use CoreAnimation layer opacity instead of NSView.alphaValue: setting alphaValue on
        // NSWindowCloseButton triggers NSTitlebarView to snap the button back to (9, 9) on macOS 26.
        btns[i].wantsLayer = YES;
        btns[i].hidden = g_hide_traffic_lights ? YES : NO;
        btns[i].layer.opacity = g_custom_traffic_lights ? 0.001f : 1.0f;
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

void diri_os_set_custom_traffic_lights(bool custom) {
    if (g_custom_traffic_lights == custom) return;
    g_custom_traffic_lights = custom;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_main_window) position_traffic_lights(g_main_window);
        if (g_active_view) [g_active_view requestFrame];
    });
}

void diri_os_set_hide_traffic_lights(bool hide) {
    if (g_hide_traffic_lights == hide) return;
    g_hide_traffic_lights = hide;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_main_window) position_traffic_lights(g_main_window);
        if (g_active_view) [g_active_view requestFrame];
    });
}

void diri_os_window_caption_action(int32_t action) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSWindow *win = g_main_window;
        if (!win) return;
        switch (action) {
        case 1: [win performMiniaturize:nil]; break;
        case 2: [win performZoom:nil]; break;
        case 3: [win performClose:nil]; break;
        default: break;
        }
    });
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
    atlas_save_cache();
    if (g_will_quit_fn) g_will_quit_fn(NULL);
}

- (void)menuDispatchKey:(NSMenuItem *)sender {
    NSInteger tag = sender.tag;
    int32_t key = (int32_t)(tag & 0xFFFF);
    uint32_t mods = (uint32_t)((tag >> 16) & 0xFFFF);
    uint32_t from_menu = key == DIRI_KEY_MENU_WELCOME || key == DIRI_KEY_MENU_WHATS_NEW ? 0 : 0x100; // MOD_MENU: keybindings.odin maps it to the command's key now
    if (key == DIRI_KEY_W && (!g_main_window || !g_main_window.isVisible)) {
        return;
    }
    if (g_main_window && (!g_main_window.isVisible || g_main_window.isMiniaturized)) {
        show_and_focus_main_window();
    }
    DiriMetalView *v = g_active_view;
    if (v) {
        // A key equivalent (⌘T held) repeats through here: say so, so a press stays one action.
        [v dispatchSyntheticKey:key mods:mods | from_menu phase:key_phase_of(NSApp.currentEvent)];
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

static NSMenuItem *find_key_menu_item(NSMenu *menu, NSInteger tag) {
    for (NSMenuItem *it in menu.itemArray) {
        if (it.action == @selector(menuDispatchKey:) && it.tag == tag) return it;
        if (it.submenu) {
            NSMenuItem *f = find_key_menu_item(it.submenu, tag);
            if (f) return f;
        }
    }
    return nil;
}

void diri_os_menu_set_key(int32_t key, uint32_t mods, const char *equiv, uint32_t equiv_mods, bool as_made) {
    NSInteger tag = ((NSInteger)(mods & 0xFFFF) << 16) | (NSInteger)(key & 0xFFFF);
    NSMenuItem *it = find_key_menu_item([NSApp mainMenu], tag);
    if (!it) return;
    if (!it.representedObject) { // the shortcut it was made with, to put back
        it.representedObject = @[ it.keyEquivalent ?: @"", @(it.keyEquivalentModifierMask) ];
    }
    if (as_made) {
        NSArray *orig = it.representedObject;
        it.keyEquivalent = orig[0];
        it.keyEquivalentModifierMask = [orig[1] unsignedIntegerValue];
        return;
    }
    NSEventModifierFlags m = 0;
    if (equiv_mods & 1) m |= NSEventModifierFlagShift;
    if (equiv_mods & 2) m |= NSEventModifierFlagControl;
    if (equiv_mods & 4) m |= NSEventModifierFlagOption;
    if (equiv_mods & 8) m |= NSEventModifierFlagCommand;
    it.keyEquivalent = (equiv && equiv[0]) ? [NSString stringWithUTF8String:equiv] : @"";
    it.keyEquivalentModifierMask = m;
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
    add_key_menu_item(file_menu, @"New Terminal in Split", @"j", NSEventModifierFlagCommand, DIRI_KEY_J, 8);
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
    add_key_menu_item(help_menu, @"What's New", @"", 0, DIRI_KEY_MENU_WHATS_NEW, 0);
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
    if (g_frame_depth > 0) return; // renderNow: draws this frame again at the new zoom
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
        // Key ups, for the hold of ⌘T (launch_ring.odin). AppKit never sends keyUp: to the view
        // while ⌘ is down, so a local monitor reads them on their way through the app.
        [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyUp handler:^NSEvent *(NSEvent *e) {
            DiriMetalView *v = g_active_view;
            if (v && e.window == v.window && e.keyCode == g_shortcut_keycode) {
                g_shortcut_keycode = -1;
                DiriEvent ev = { .kind = DIRI_EV_KEY_UP, .key = translate_key(e.keyCode), .mods = translate_mods(e.modifierFlags), .timestamp_s = e.timestamp };
                [v pushEvent:ev];
                [v renderNow:now_ms()];
            }
            return e;
        }];
        // Clicking inside a native WKWebView subview skips DiriMetalView.mouseDown:; request one
        // render after AppKit moves firstResponder so a split tab focuses that browser pane right away.
        [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown handler:^NSEvent *(NSEvent *e) {
            DiriMetalView *v = g_active_view;
            if (v && v.superview && e.window == v.window && v.subviews.count > 0) {
                NSPoint p = [v.superview convertPoint:e.locationInWindow fromView:nil];
                NSView *hit = [v hitTest:p];
                if (hit && hit != v && [hit isDescendantOf:v]) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        diri_os_request_render();
                    });
                }
            }
            return e;
        }];
        // Modifier release: Ctrl commits the Ctrl+Tab MRU switcher (mru_switcher.odin), and ⌘
        // release commits/releases a held shortcut like ⌘T (launch_ring.odin) if ⌘ comes up first.
        [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskFlagsChanged handler:^NSEvent *(NSEvent *e) {
            DiriMetalView *v = g_active_view;
            uint32_t mods = translate_mods(e.modifierFlags);
            bool ctrl_released = (g_prev_mod_flags & 2) != 0 && (mods & 2) == 0;
            bool cmd_released = (g_prev_mod_flags & 8) != 0 && (mods & 8) == 0 && (g_shortcut_keycode >= 0 || g_watch_cmd);
            bool shift_changed = g_watch_shift && ((g_prev_mod_flags ^ mods) & 1) != 0;
            g_prev_mod_flags = mods;
            if (shift_changed && v && v.window == e.window) {
                NSPoint p = [v localPt:e];
                DiriEvent ev = { .kind = DIRI_EV_MOUSE_MOVE, .x = (float)p.x, .y = (float)p.y, .mods = mods, .timestamp_s = e.timestamp };
                [v pushEvent:ev];
                [v renderNow:now_ms()];
            }
            if ((ctrl_released || cmd_released) && v && (!e.window || e.window == v.window)) {
                if (cmd_released) g_shortcut_keycode = -1;
                DiriEvent ev = { .kind = DIRI_EV_KEY_UP, .key = DIRI_KEY_UNKNOWN, .mods = mods, .phase = DIRI_KEY_PHASE_MOD_RELEASE, .timestamp_s = e.timestamp };
                [v pushEvent:ev];
                [v renderNow:now_ms()];
            }
            return e;
        }];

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

        // Reclaim cached Malloc Large pages from startup temp_allocator arenas (~45 MB) once boot settles.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.5 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            malloc_zone_pressure_relief(NULL, 0);
        });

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

uint32_t diri_os_window_number(void) {
    return g_main_window ? (uint32_t)g_main_window.windowNumber : 0;
}

static BOOL diri_alerts_live(void) {
    return NSApp != nil && g_main_window != nil;
}

bool diri_os_alerts_live(void) {
    return diri_alerts_live();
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
            metal_mark_atlases_volatile_if_idle(true);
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
            // Refresh status; if the user missed or dismissed a background prompt and status
            // is still NotDetermined, release the latch so "Allow now" in Settings works.
            UNUserNotificationCenter *cc = diri_notify_center();
            if (cc) {
                [cc getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *st) {
                    int32_t s = (int32_t)st.authorizationStatus;
                    bool muted = (st.soundSetting == UNNotificationSettingDisabled);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        g_notify_auth = s;
                        g_notify_sound_setting_off = muted;
                        if (s == UNAuthorizationStatusNotDetermined) g_notify_auth_requested = NO;
                        diri_notify_wake();
                    });
                }];
            } else {
                diri_os_notify_refresh_status();
            }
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

// Opens the exact System Settings > Privacy & Security pane directly (no blocking prompt).
// 0 = Accessibility, 1 = Screen Recording, 2 = Microphone, 3 = Speech Recognition.
void diri_os_open_privacy_settings(int32_t which) {
    if (!diri_alerts_live()) return;
    NSString *page = @"Privacy_Accessibility";
    switch (which) {
        case 0: page = @"Privacy_Accessibility"; break;
        case 1: page = @"Privacy_ScreenCapture"; break;
        case 2: page = @"Privacy_Microphone"; break;
        case 3: page = @"Privacy_SpeechRecognition"; break;
        default: break;
    }
    NSString *u = [@"x-apple.systempreferences:com.apple.preference.security?" stringByAppendingString:page];
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:u]];
}

// Brings Diri back to the front (e.g. right after macOS or the browser finishes a setup step).
void diri_os_activate_app(void) {
    if (!diri_alerts_live()) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (@available(macOS 14.0, *)) {
            [NSApp activate];
        } else {
            [NSApp activateIgnoringOtherApps:YES];
        }
        [NSApp.mainWindow makeKeyAndOrderFront:nil];
    });
}

// Registers Diri in macOS's privacy list and opens System Settings without stacking a blocking
// TCC alert on top of System Settings. 0 = Accessibility, 1 = Screen Recording.
void diri_os_allow_computer_use(int32_t which) {
    if (!diri_alerts_live()) return;
    static bool ax_prompted = false;
    static bool sr_prompted = false;
    if (which == 1) {
        if (!sr_prompted) {
            sr_prompted = true;
            CGRequestScreenCaptureAccess();
            // CGRequestScreenCaptureAccess() is a no-op if already denied/registered; open Settings
            // cleanly after a brief beat so the user always lands on the toggle.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(180 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                diri_os_open_privacy_settings(1);
            });
        } else {
            diri_os_open_privacy_settings(1);
        }
    } else {
        if (!ax_prompted) {
            ax_prompted = true;
            // First time: trigger macOS's native Accessibility prompt (which registers Diri in
            // the list and offers "Open System Settings") without popping System Settings over it.
            AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @YES});
        } else {
            diri_os_open_privacy_settings(0);
        }
    }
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

bool diri_os_window_is_shown(void) {
    NSWindow *w = g_main_window;
    if (!w) return !g_hl_occluded; // headless / tests
    return w.isVisible && !w.isMiniaturized;
}

bool diri_os_window_is_seen(void) {
    return diri_os_window_is_shown() && (!g_main_window || (g_main_window.occlusionState & NSWindowOcclusionStateVisible) != 0);
}

void diri_os_request_attention(void) {
    if (!diri_alerts_live() || NSApp.isActive) return;
    [NSApp requestUserAttention:NSInformationalRequest];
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

// haptics.odin: one tap on a Force Touch trackpad, played when the frame being built has been drawn,
// so it lands on the frame that shows the moment. AppKit applies the trackpad's own settings.
void diri_os_haptic(int32_t pattern) {
    [[NSHapticFeedbackManager defaultPerformer] performFeedbackPattern:(NSHapticFeedbackPattern)pattern
                                                       performanceTime:NSHapticFeedbackPerformanceTimeDrawCompleted];
}

// ── Per-App Audio Muting (macOS 14.2+ CoreAudio Process Tap CATapMuted) ──────
// Silences every CoreAudio process matching a target bundle ID (e.g. Apple Device Hub
// `com.apple.dt.Devices`) at coreaudiod's mixer without affecting system volume or any
// other app. Watches `kAudioHardwarePropertyProcessObjectList` while active so if the
// app launches or restarts later it is muted automatically with zero polling.

#define DIRI_MAX_MUTED_BUNDLES 8
#define DIRI_MAX_BUNDLE_TAPS   16

typedef struct {
    bool                active;
    int32_t             pid;
    AudioObjectID       proc_obj;
    AudioObjectID       tap_id;
    AudioObjectID       agg_id;
    AudioDeviceIOProcID io_proc_id;
} DiriBundleTapSlot;

typedef struct {
    bool active;
    char bundle_id[128];
} DiriMutedDesired;

typedef struct {
    bool              active;
    char              bundle_id[128];
    DiriBundleTapSlot taps[DIRI_MAX_BUNDLE_TAPS];
} DiriMutedBundle;

// g_diri_mute_mu guards only g_diri_mute_desired (never held across CoreAudio HAL calls).
// All CoreAudio HAL work, g_diri_muted_bundles taps, and g_diri_mute_listener* live solely on
// diri_mute_queue() so toggling mute never blocks the main UI thread on coreaudiod IPC.
static pthread_mutex_t  g_diri_mute_mu = PTHREAD_MUTEX_INITIALIZER;
static DiriMutedDesired g_diri_mute_desired[DIRI_MAX_MUTED_BUNDLES];
static DiriMutedBundle  g_diri_muted_bundles[DIRI_MAX_MUTED_BUNDLES];
static dispatch_queue_t g_diri_mute_io_q = nil;
static dispatch_queue_t g_diri_mute_watch_q = nil;
static AudioObjectPropertyListenerBlock g_diri_mute_listener = nil;
static bool             g_diri_mute_listener_on = false;

static dispatch_queue_t diri_mute_queue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        g_diri_mute_watch_q = dispatch_queue_create("com.diri.audio_mute_watch", attr);
    });
    return g_diri_mute_watch_q;
}

static void diri_mute_copy_err(char *buf, int32_t cap, const char *msg) {
    if (!buf || cap <= 0) return;
    strlcpy(buf, msg ? msg : "", (size_t)cap);
}

static void diri_mute_teardown_tap_locked(DiriBundleTapSlot *t) {
    if (!t || !t->active) return;
    if (@available(macOS 14.2, *)) {
        if (t->io_proc_id != NULL && t->agg_id != kAudioObjectUnknown) {
            AudioDeviceStop(t->agg_id, t->io_proc_id);
            AudioDeviceDestroyIOProcID(t->agg_id, t->io_proc_id);
        }
        if (t->agg_id != kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(t->agg_id);
        }
        if (t->tap_id != kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(t->tap_id);
        }
    }
    memset(t, 0, sizeof(*t));
}

static bool diri_mute_attach_tap_locked(DiriBundleTapSlot *slot, int32_t pid, AudioObjectID procObj, char *err_buf, int32_t err_cap) {
    if (!slot || procObj == kAudioObjectUnknown) return false;
    if (@available(macOS 14.2, *)) {
        @autoreleasepool {
            static dispatch_once_t qOnce;
            dispatch_once(&qOnce, ^{
                g_diri_mute_io_q = dispatch_queue_create("com.diri.audio_mute_io", DISPATCH_QUEUE_SERIAL);
            });

            CATapDescription *desc = [[CATapDescription alloc] initStereoMixdownOfProcesses:@[@(procObj)]];
            NSUUID *tapUUID = [NSUUID UUID];
            desc.UUID = tapUUID;
            desc.name = @"DiriAppAudioMute";
            desc.muteBehavior = CATapMuted;
            desc.privateTap = YES;

            AudioObjectID tapID = kAudioObjectUnknown;
            OSStatus err = AudioHardwareCreateProcessTap(desc, &tapID);
            if (err != noErr || tapID == kAudioObjectUnknown) {
                if (err == kAudioHardwareNotReadyError || err == kAudioHardwareIllegalOperationError || err == -66748) {
                    diri_mute_copy_err(err_buf, err_cap, "Allow System Audio Recording in System Settings to mute Device Hub.");
                } else if (err_buf && err_cap > 0) {
                    snprintf(err_buf, (size_t)err_cap, "Could not mute app audio (CoreAudio error %d).", (int)err);
                }
                return false;
            }

            NSString *aggUID = [NSString stringWithFormat:@"com.diri.app.mute.%d.%@", (int)pid, [NSUUID UUID].UUIDString];
            NSDictionary *aggDesc = @{
                @kAudioAggregateDeviceNameKey: @"DiriAppMuteAgg",
                @kAudioAggregateDeviceUIDKey: aggUID,
                @kAudioAggregateDeviceIsPrivateKey: @YES,
                @kAudioAggregateDeviceIsStackedKey: @NO,
                @kAudioAggregateDeviceTapAutoStartKey: @YES,
                @kAudioAggregateDeviceTapListKey: @[
                    @{
                        @kAudioSubTapDriftCompensationKey: @NO,
                        @kAudioSubTapUIDKey: tapUUID.UUIDString,
                    }
                ],
            };

            AudioObjectID aggID = kAudioObjectUnknown;
            err = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)aggDesc, &aggID);
            if (err != noErr || aggID == kAudioObjectUnknown) {
                AudioHardwareDestroyProcessTap(tapID);
                if (err_buf && err_cap > 0) {
                    snprintf(err_buf, (size_t)err_cap, "Could not create mute audio device (error %d).", (int)err);
                }
                return false;
            }

            AudioDeviceIOProcID ioProcID = NULL;
            err = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggID, g_diri_mute_io_q,
                ^(const AudioTimeStamp *inNow, const AudioBufferList *inInputData, const AudioTimeStamp *inInputTime,
                  AudioBufferList *outOutputData, const AudioTimeStamp *inOutputTime) {
                    (void)inNow; (void)inInputData; (void)inInputTime; (void)outOutputData; (void)inOutputTime;
                });
            if (err != noErr || ioProcID == NULL) {
                AudioHardwareDestroyAggregateDevice(aggID);
                AudioHardwareDestroyProcessTap(tapID);
                if (err_buf && err_cap > 0) {
                    snprintf(err_buf, (size_t)err_cap, "Could not start mute audio tap (error %d).", (int)err);
                }
                return false;
            }

            err = AudioDeviceStart(aggID, ioProcID);
            if (err != noErr) {
                AudioDeviceDestroyIOProcID(aggID, ioProcID);
                AudioHardwareDestroyAggregateDevice(aggID);
                AudioHardwareDestroyProcessTap(tapID);
                if (err_buf && err_cap > 0) {
                    snprintf(err_buf, (size_t)err_cap, "Could not start mute audio device (error %d).", (int)err);
                }
                return false;
            }

            slot->active = true;
            slot->pid = pid;
            slot->proc_obj = procObj;
            slot->tap_id = tapID;
            slot->agg_id = aggID;
            slot->io_proc_id = ioProcID;
            return true;
        }
    }
    diri_mute_copy_err(err_buf, err_cap, "Per-app audio muting requires macOS 14.2 or newer.");
    return false;
}

static bool diri_mute_sync_bundle_locked(DiriMutedBundle *b, char *err_buf, int32_t err_cap) {
    if (!b || !b->active) return true;
    if (@available(macOS 14.2, *)) {
        @autoreleasepool {
            NSString *wantBundle = [NSString stringWithUTF8String:b->bundle_id];
            if (!wantBundle || wantBundle.length == 0) return true;

            AudioObjectID matchedObjs[DIRI_MAX_BUNDLE_TAPS];
            int32_t matchedPids[DIRI_MAX_BUNDLE_TAPS];
            int matchedCount = 0;

            // 1. Scan CoreAudio's process object list by bundle ID.
            AudioObjectPropertyAddress laddr = {
                kAudioHardwarePropertyProcessObjectList,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            UInt32 listSize = 0;
            if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &laddr, 0, NULL, &listSize) == noErr && listSize > 0) {
                UInt32 count = listSize / (UInt32)sizeof(AudioObjectID);
                AudioObjectID *objs = (AudioObjectID *)calloc(count, sizeof(AudioObjectID));
                if (objs) {
                    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &laddr, 0, NULL, &listSize, objs) == noErr) {
                        count = listSize / (UInt32)sizeof(AudioObjectID);
                        AudioObjectPropertyAddress baddr = {
                            kAudioProcessPropertyBundleID,
                            kAudioObjectPropertyScopeGlobal,
                            kAudioObjectPropertyElementMain
                        };
                        AudioObjectPropertyAddress paddr = {
                            kAudioProcessPropertyPID,
                            kAudioObjectPropertyScopeGlobal,
                            kAudioObjectPropertyElementMain
                        };
                        for (UInt32 i = 0; i < count && matchedCount < DIRI_MAX_BUNDLE_TAPS; i++) {
                            CFStringRef cfBid = NULL;
                            UInt32 bsz = (UInt32)sizeof(cfBid);
                            if (AudioObjectGetPropertyData(objs[i], &baddr, 0, NULL, &bsz, &cfBid) == noErr && cfBid) {
                                NSString *bid = (__bridge_transfer NSString *)cfBid;
                                if ([bid caseInsensitiveCompare:wantBundle] == NSOrderedSame) {
                                    pid_t pid = 0;
                                    UInt32 psz = (UInt32)sizeof(pid);
                                    AudioObjectGetPropertyData(objs[i], &paddr, 0, NULL, &psz, &pid);
                                    matchedObjs[matchedCount] = objs[i];
                                    matchedPids[matchedCount] = (int32_t)pid;
                                    matchedCount++;
                                }
                            }
                        }
                    }
                    free(objs);
                }
            }

            // 2. Also resolve any running NSRunningApplication PIDs matching the bundle ID.
            NSArray<NSRunningApplication *> *apps = [NSRunningApplication runningApplicationsWithBundleIdentifier:wantBundle];
            AudioObjectPropertyAddress taddr = {
                kAudioHardwarePropertyTranslatePIDToProcessObject,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            for (NSRunningApplication *app in apps) {
                if (matchedCount >= DIRI_MAX_BUNDLE_TAPS) break;
                pid_t pid = app.processIdentifier;
                if (pid <= 0) continue;
                AudioObjectID obj = kAudioObjectUnknown;
                UInt32 osz = (UInt32)sizeof(obj);
                if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &taddr, (UInt32)sizeof(pid), &pid, &osz, &obj) == noErr &&
                    obj != kAudioObjectUnknown) {
                    bool dup = false;
                    for (int k = 0; k < matchedCount; k++) {
                        if (matchedObjs[k] == obj) { dup = true; break; }
                    }
                    if (!dup) {
                        matchedObjs[matchedCount] = obj;
                        matchedPids[matchedCount] = (int32_t)pid;
                        matchedCount++;
                    }
                }
            }

            // 3. Tear down taps whose process object disappeared.
            for (int i = 0; i < DIRI_MAX_BUNDLE_TAPS; i++) {
                DiriBundleTapSlot *t = &b->taps[i];
                if (!t->active) continue;
                bool stillPresent = false;
                for (int k = 0; k < matchedCount; k++) {
                    if (matchedObjs[k] == t->proc_obj) { stillPresent = true; break; }
                }
                if (!stillPresent) {
                    diri_mute_teardown_tap_locked(t);
                }
            }

            // 4. Attach taps to any newly matched process objects.
            bool ok = true;
            for (int k = 0; k < matchedCount; k++) {
                bool already = false;
                int freeIdx = -1;
                for (int i = 0; i < DIRI_MAX_BUNDLE_TAPS; i++) {
                    if (b->taps[i].active) {
                        if (b->taps[i].proc_obj == matchedObjs[k]) { already = true; break; }
                    } else if (freeIdx < 0) {
                        freeIdx = i;
                    }
                }
                if (already || freeIdx < 0) continue;
                if (!diri_mute_attach_tap_locked(&b->taps[freeIdx], matchedPids[k], matchedObjs[k], err_buf, err_cap)) {
                    ok = false;
                }
            }
            return ok;
        }
    }
    diri_mute_copy_err(err_buf, err_cap, "Per-app audio muting requires macOS 14.2 or newer.");
    return false;
}

static void diri_mute_reconcile_on_queue(void);

static void diri_mute_update_listener_on_queue(void) {
    if (@available(macOS 14.2, *)) {
        bool any = false;
        for (int i = 0; i < DIRI_MAX_MUTED_BUNDLES; i++) {
            if (g_diri_muted_bundles[i].active) { any = true; break; }
        }
        AudioObjectPropertyAddress addr = {
            kAudioHardwarePropertyProcessObjectList,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        dispatch_queue_t q = diri_mute_queue();
        if (any && !g_diri_mute_listener_on) {
            if (!g_diri_mute_listener) {
                g_diri_mute_listener = ^(UInt32 inNumberAddresses, const AudioObjectPropertyAddress *inAddresses) {
                    (void)inNumberAddresses; (void)inAddresses;
                    diri_mute_reconcile_on_queue();
                };
            }
            if (AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &addr, q, g_diri_mute_listener) == noErr) {
                g_diri_mute_listener_on = true;
            }
        } else if (!any && g_diri_mute_listener_on && g_diri_mute_listener) {
            AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &addr, q, g_diri_mute_listener);
            g_diri_mute_listener_on = false;
        }
    }
}

static void diri_mute_reconcile_on_queue(void) {
    DiriMutedDesired desired[DIRI_MAX_MUTED_BUNDLES];
    pthread_mutex_lock(&g_diri_mute_mu);
    memcpy(desired, g_diri_mute_desired, sizeof(desired));
    pthread_mutex_unlock(&g_diri_mute_mu);

    // Tear down taps for any bundle no longer in the desired set.
    for (int i = 0; i < DIRI_MAX_MUTED_BUNDLES; i++) {
        DiriMutedBundle *b = &g_diri_muted_bundles[i];
        if (!b->active) continue;
        bool wanted = false;
        for (int j = 0; j < DIRI_MAX_MUTED_BUNDLES; j++) {
            if (desired[j].active && strcasecmp(desired[j].bundle_id, b->bundle_id) == 0) {
                wanted = true;
                break;
            }
        }
        if (!wanted) {
            for (int k = 0; k < DIRI_MAX_BUNDLE_TAPS; k++) {
                diri_mute_teardown_tap_locked(&b->taps[k]);
            }
            b->active = false;
            b->bundle_id[0] = '\0';
        }
    }

    // Ensure every desired bundle has an active slot and synced CoreAudio process taps.
    for (int j = 0; j < DIRI_MAX_MUTED_BUNDLES; j++) {
        if (!desired[j].active) continue;
        int existing = -1, freeIdx = -1;
        for (int i = 0; i < DIRI_MAX_MUTED_BUNDLES; i++) {
            if (g_diri_muted_bundles[i].active) {
                if (strcasecmp(g_diri_muted_bundles[i].bundle_id, desired[j].bundle_id) == 0) existing = i;
            } else if (freeIdx < 0) {
                freeIdx = i;
            }
        }
        int idx = (existing >= 0) ? existing : freeIdx;
        if (idx < 0) continue;
        DiriMutedBundle *b = &g_diri_muted_bundles[idx];
        if (!b->active) {
            memset(b, 0, sizeof(*b));
            b->active = true;
            strlcpy(b->bundle_id, desired[j].bundle_id, sizeof(b->bundle_id));
        }
        (void)diri_mute_sync_bundle_locked(b, NULL, 0);
    }

    diri_mute_update_listener_on_queue();
}

static void diri_mute_cleanup_all(void) {
    pthread_mutex_lock(&g_diri_mute_mu);
    memset(g_diri_mute_desired, 0, sizeof(g_diri_mute_desired));
    pthread_mutex_unlock(&g_diri_mute_mu);
    if (g_diri_mute_watch_q) {
        dispatch_sync(g_diri_mute_watch_q, ^{
            diri_mute_reconcile_on_queue();
        });
    }
}

bool diri_os_set_bundle_audio_muted(const char *bundle_id, bool muted, char *err_buf, int32_t err_cap) {
    if (err_buf && err_cap > 0) err_buf[0] = '\0';
    if (!bundle_id || !bundle_id[0]) {
        diri_mute_copy_err(err_buf, err_cap, "Missing bundle identifier.");
        return false;
    }

    if (muted) {
        if (@available(macOS 14.2, *)) {
            // Supported; CoreAudio taps attach asynchronously on diri_mute_queue().
        } else {
            diri_mute_copy_err(err_buf, err_cap, "Per-app audio muting requires macOS 14.2 or newer.");
            return false;
        }
    }

    static dispatch_once_t exitOnce;
    dispatch_once(&exitOnce, ^{
        atexit(diri_mute_cleanup_all);
    });

    pthread_mutex_lock(&g_diri_mute_mu);
    int existing = -1;
    int freeIdx = -1;
    for (int i = 0; i < DIRI_MAX_MUTED_BUNDLES; i++) {
        if (g_diri_mute_desired[i].active) {
            if (strcasecmp(g_diri_mute_desired[i].bundle_id, bundle_id) == 0) existing = i;
        } else if (freeIdx < 0) {
            freeIdx = i;
        }
    }

    if (!muted) {
        if (existing >= 0) {
            g_diri_mute_desired[existing].active = false;
            g_diri_mute_desired[existing].bundle_id[0] = '\0';
        }
        pthread_mutex_unlock(&g_diri_mute_mu);
        dispatch_async(diri_mute_queue(), ^{
            diri_mute_reconcile_on_queue();
        });
        return true;
    }

    int idx = (existing >= 0) ? existing : freeIdx;
    if (idx < 0) {
        pthread_mutex_unlock(&g_diri_mute_mu);
        diri_mute_copy_err(err_buf, err_cap, "Too many muted apps.");
        return false;
    }
    g_diri_mute_desired[idx].active = true;
    strlcpy(g_diri_mute_desired[idx].bundle_id, bundle_id, sizeof(g_diri_mute_desired[idx].bundle_id));
    pthread_mutex_unlock(&g_diri_mute_mu);

    dispatch_async(diri_mute_queue(), ^{
        diri_mute_reconcile_on_queue();
    });
    return true;
}

bool diri_os_is_bundle_audio_muted(const char *bundle_id) {
    if (!bundle_id || !bundle_id[0]) return false;
    pthread_mutex_lock(&g_diri_mute_mu);
    bool res = false;
    for (int i = 0; i < DIRI_MAX_MUTED_BUNDLES; i++) {
        if (g_diri_mute_desired[i].active && strcasecmp(g_diri_mute_desired[i].bundle_id, bundle_id) == 0) {
            res = true;
            break;
        }
    }
    pthread_mutex_unlock(&g_diri_mute_mu);
    return res;
}

#ifdef DIRI_WINDOW_BENCH
#include "window_bench.inc.m"
#endif
