// The GPU side of what a send can turn into (surprise.odin computes every frame, surprise.shader draws it).
//
// Everything here exists only around one: the programs of the one that is next are made while its
// message is being typed, the pictures of the composer and the message on its first frame, and
// diri_os_surprise_frame(NULL) drops them all. A frame without one costs one branch in platform_macos.m.
#import <Metal/Metal.h>
#include <math.h>
#include <stdatomic.h>
#include <string.h>
#include "composer_blur_bridge.h" // diri_metal_build_cached_psos
#include "surprise_bridge.h"
#include "../build/surprise_src.h"

#define SUR_LOW 0.32f // clouds are soft: they are drawn this small

// In the order of Sur_Prog in surprise.odin.
static const char *const PROGS[][2] = {
    {"card_vs", "card_fs"}, {"spots_vs", "spots_fs"}, {"screen_vs", "low_fs"},
    {"screen_vs", "flood_tank"}, {"card_vs", "flood_card"}, {"spots_vs", "flood_bub"}, {"screen_vs", "flood_jet"},
    {"screen_vs", "zero_blob"}, {"screen_vs", "zero_drop"},
    {"screen_vs", "snow_bank"}, {"spin_vs", "snow_ball"}, {"disc_vs", "snow_clump"},
    {"screen_vs", "cloud_sky"},
    {"screen_vs", "foil_skin"}, {"cord_vs", "cord_fs"},
    {"grass_vs", "grass_fs"}, {"sheet_vs", "sheet_fs"},
    {"screen_vs", "falls_water"}, {"card_vs", "falls_card"}, {"spray_vs", "spray_fs"},
    {"stem_vs", "stem_fs"}, {"seed_vs", "seed_fs"}, {"core_vs", "core_fs"}, {"card_vs", "plate_fs"}, {"word_vs", "word_fs"},
    {"leaf_vs", "leaf_fs"}, {"card_vs", "leaf_note"}, {"screen_vs", "leaf_press"},
    {"lamp_vs", "lamp_fs"}, {"card_vs", "lamp_box"}, {"screen_vs", "lamp_halo"}, {"screen_vs", "lamp_note"},
};
#define PROG_N ((int32_t)(sizeof PROGS / sizeof PROGS[0]))
#define PROG_PRESS 27

static id<MTLRenderPipelineState> g_pipe[PROG_N];
static dispatch_group_t g_making;
static atomic_bool g_ready;
static DiriSurFrame g_frame;
static bool g_on;
static NSMutableData *g_draws, *g_inst;
static id<MTLTexture> g_box, g_note, g_words, g_low[2], g_vol, g_leaf;
static id<MTLBuffer> g_inst_buf;
static bool g_pressed;

void diri_sur_prepare(id<MTLDevice> dev, const int32_t *progs, int32_t n) {
    if (g_making || !dev || n <= 0 || n > PROG_N) return;
    int32_t want[PROG_N];
    memcpy(want, progs, sizeof(int32_t) * (size_t)n);
    NSData *list = [NSData dataWithBytes:want length:sizeof(int32_t) * (size_t)n];
    atomic_store(&g_ready, false);
    g_making = dispatch_group_create();
    dispatch_group_async(g_making, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        dispatch_data_t data = dispatch_data_create(DIRI_SURPRISE_METALLIB, DIRI_SURPRISE_METALLIB_LEN, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        id<MTLLibrary> lib = [dev newLibraryWithData:data error:NULL];
        if (!lib) return;
        const int32_t *p = (const int32_t *)list.bytes;
        MTLRenderPipelineDescriptor *descs[PROG_N];
        id<MTLRenderPipelineState> made[PROG_N];
        for (int32_t i = 0; i < n; i++) {
            if (p[i] < 0 || p[i] >= PROG_N) return;
            MTLRenderPipelineDescriptor *d = [[MTLRenderPipelineDescriptor alloc] init];
            d.vertexFunction = [lib newFunctionWithName:@(PROGS[p[i]][0])];
            d.fragmentFunction = [lib newFunctionWithName:@(PROGS[p[i]][1])];
            MTLRenderPipelineColorAttachmentDescriptor *ca = d.colorAttachments[0];
            ca.pixelFormat = MTLPixelFormatBGRA8Unorm;
            if (p[i] != PROG_PRESS) { // premultiplied
                ca.blendingEnabled = YES;
                ca.sourceRGBBlendFactor = ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
                ca.destinationRGBBlendFactor = ca.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            }
            if (!d.vertexFunction || !d.fragmentFunction) return;
            descs[i] = d;
        }
        char tag[32];
        snprintf(tag, sizeof tag, "surprise-%d", p[n - 1]); // each one ends in a program of its own
        if (!diri_metal_build_cached_psos(dev, tag, DIRI_SURPRISE_METALLIB, DIRI_SURPRISE_METALLIB_LEN, descs, made, n)) return;
        for (int32_t i = 0; i < n; i++) g_pipe[p[i]] = made[i];
        atomic_store(&g_ready, true);
    });
}

bool diri_os_surprise_can(void) { return true; }
bool diri_os_surprise_ready(void) { return atomic_load(&g_ready); }

void diri_os_surprise_frame(const DiriSurFrame *f) {
    g_on = f != NULL && atomic_load(&g_ready);
    if (g_on) {
        g_frame = *f;
        g_draws = [NSMutableData dataWithBytes:f->draws length:sizeof(DiriSurDraw) * (size_t)f->draw_n];
        g_inst = [NSMutableData dataWithBytes:f->inst length:sizeof(float) * (size_t)f->inst_n];
        return;
    }
    if (f) return;
    if (g_making) dispatch_group_wait(g_making, DISPATCH_TIME_FOREVER); // its block writes g_pipe
    g_making = nil;
    atomic_store(&g_ready, false);
    for (int32_t i = 0; i < PROG_N; i++) g_pipe[i] = nil;
    g_box = g_note = g_words = g_low[0] = g_low[1] = g_vol = g_leaf = nil; // a command buffer still reading them keeps them until it's done
    g_draws = g_inst = nil;
    g_inst_buf = nil;
    g_pressed = false;
}

int32_t diri_os_surprise_bytes(void) {
    NSUInteger n = 0;
    id<MTLTexture> all[] = { g_box, g_note, g_words, g_low[0], g_low[1], g_vol, g_leaf };
    for (int i = 0; i < 7; i++) n += all[i].allocatedSize;
    for (int32_t i = 0; i < PROG_N; i++) if (g_pipe[i]) n += 1; // a program alone still counts as something held
    return (int32_t)n;
}

const DiriSurFrame *diri_sur_frame(void) { return g_on ? &g_frame : NULL; }

static id<MTLTexture> picture(id<MTLDevice> dev, id<MTLTexture> t, NSUInteger w, NSUInteger h, bool mips) {
    if (w < 1) w = 1;
    if (h < 1) h = 1;
    if (t && t.width == w && t.height == h) return t;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:mips];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:td];
}

static id<MTLRenderCommandEncoder> pass_into(id<MTLCommandBuffer> cb, id<MTLTexture> t) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = t;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    return [cb renderCommandEncoderWithDescriptor:rp];
}

static void draw_all(id<MTLRenderCommandEncoder> enc, int32_t layer, const float *common) {
    const DiriSurDraw *d = (const DiriSurDraw *)g_draws.bytes;
    bool bound = false;
    for (int32_t i = 0; i < g_frame.draw_n; i++) {
        if (d[i].layer != layer || d[i].prog < 0 || d[i].prog >= PROG_N || !g_pipe[d[i].prog] || d[i].count <= 0) continue;
        if (!bound) {
            bound = true;
            [enc setVertexBytes:common length:sizeof(float) * DIRI_SUR_COMMON_FLOATS atIndex:0];
            [enc setFragmentBytes:common length:sizeof(float) * DIRI_SUR_COMMON_FLOATS atIndex:0];
            [enc setFragmentTexture:g_box atIndex:0];
            [enc setFragmentTexture:(g_note ? g_note : g_box) atIndex:1];
            [enc setFragmentTexture:(g_words ? g_words : g_box) atIndex:2];
            [enc setFragmentTexture:g_vol atIndex:4];
            [enc setFragmentTexture:(g_leaf ? g_leaf : g_box) atIndex:5];
        }
        [enc setRenderPipelineState:g_pipe[d[i].prog]];
        [enc setVertexBytes:d[i].k length:sizeof d[i].k atIndex:1];
        [enc setFragmentBytes:d[i].k length:sizeof d[i].k atIndex:1];
        [enc setFragmentTexture:(layer < 2 && g_low[d[i].low & 1] ? g_low[d[i].low & 1] : g_box) atIndex:3];
        if (g_inst_buf) [enc setVertexBuffer:g_inst_buf offset:sizeof(float) * (NSUInteger)d[i].first atIndex:2];
        [enc drawPrimitives:(d[i].strip ? MTLPrimitiveTypeTriangleStrip : MTLPrimitiveTypeTriangle) vertexStart:0 vertexCount:(NSUInteger)d[i].verts instanceCount:(NSUInteger)d[i].count];
    }
}

// The pictures this frame's draws read: the composer, the message, its words, and what is drawn small.
// False: something is missing, and the frame is drawn as if there were no surprise.
bool diri_sur_encode_pre(id<MTLCommandBuffer> cb, id<MTLDevice> dev, float sc, DiriSurQuads quads) {
    if (!g_on) return false;
    const DiriSurFrame *f = &g_frame;
    const bool note = f->note1 > f->note0;
    g_box = picture(dev, g_box, (NSUInteger)lroundf(f->box_rect[2] * sc), (NSUInteger)lroundf(f->box_rect[3] * sc), true);
    if (note) {
        NSUInteger w = (NSUInteger)lroundf(f->note_rect[2] * sc), h = (NSUInteger)lroundf(f->note_rect[3] * sc);
        g_note = picture(dev, g_note, w, h, true);
        g_words = picture(dev, g_words, w, h, true);
    }
    if (!g_box || (note && (!g_note || !g_words))) return false;
    if (!g_vol) {
        MTLTextureDescriptor *td = [[MTLTextureDescriptor alloc] init];
        td.textureType = MTLTextureType3D;
        td.pixelFormat = MTLPixelFormatR8Unorm;
        td.width = td.height = td.depth = 32;
        g_vol = [dev newTextureWithDescriptor:td];
        static uint8_t noise[32 * 32 * 32];
        uint32_t s = 2463534242u;
        for (size_t i = 0; i < sizeof noise; i++) { s ^= s << 13; s ^= s >> 17; s ^= s << 5; noise[i] = (uint8_t)(s >> 11); }
        [g_vol replaceRegion:MTLRegionMake3D(0, 0, 0, 32, 32, 32) mipmapLevel:0 slice:0 withBytes:noise bytesPerRow:32 bytesPerImage:32 * 32];
    }
    NSUInteger bytes = g_inst.length;
    g_inst_buf = bytes ? [dev newBufferWithBytes:g_inst.bytes length:bytes options:MTLResourceStorageModeShared] : nil;

    struct { id<MTLTexture> t; const float *r; int32_t q0, q1; } shot[3] = {
        { g_box, f->box_rect, f->box0, f->box1 }, { g_note, f->note_rect, f->note0, f->note1 }, { g_words, f->note_rect, f->words0, f->note1 },
    };
    for (int i = 0; i < (note ? 3 : 1); i++) {
        id<MTLRenderCommandEncoder> enc = pass_into(cb, shot[i].t);
        if (shot[i].q1 > shot[i].q0) quads(enc, shot[i].r, shot[i].q0, shot[i].q1);
        [enc endEncoding];
    }
    if (g_pipe[PROG_PRESS] && !g_pressed) {
        g_leaf = picture(dev, nil, 1024, 256, true);
        id<MTLRenderCommandEncoder> enc = pass_into(cb, g_leaf);
        [enc setRenderPipelineState:g_pipe[PROG_PRESS]];
        [enc setVertexBytes:f->common length:sizeof f->common atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];
    }
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    for (int i = 0; i < (note ? 3 : 1); i++) if (shot[i].t.mipmapLevelCount > 1) [blit generateMipmapsForTexture:shot[i].t];
    if (g_leaf && !g_pressed) [blit generateMipmapsForTexture:g_leaf];
    g_pressed = g_leaf != nil;
    [blit endEncoding];

    const DiriSurDraw *d = (const DiriSurDraw *)g_draws.bytes;
    for (int32_t k = 0; k < 2; k++) {
        bool any = false;
        for (int32_t i = 0; i < f->draw_n; i++) any |= d[i].layer == 2 + k;
        if (!any) continue;
        float common[DIRI_SUR_COMMON_FLOATS];
        memcpy(common, f->common, sizeof common);
        const float s = sc * SUR_LOW;
        common[32] = s; // U.dpr
        g_low[k] = picture(dev, g_low[k], (NSUInteger)ceilf(common[28] * s), (NSUInteger)ceilf(common[29] * s), false);
        if (!g_low[k]) return false;
        id<MTLRenderCommandEncoder> enc = pass_into(cb, g_low[k]);
        [enc setViewport:(MTLViewport){0, 0, common[28] * s, common[29] * s, 0, 1}];
        draw_all(enc, 2 + k, common);
        [enc endEncoding];
    }
    return true;
}

void diri_sur_draw_layer(id<MTLRenderCommandEncoder> enc, int32_t layer) { draw_all(enc, layer, g_frame.common); }
