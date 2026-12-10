// The distortion wave's GPU side (wave.odin computes every frame, wave.metal draws it).
//
// Everything here exists only around a wave: the pipelines are made when the welcome's last chapter
// opens, the two pictures when Done is pressed, and diri_os_wave_release drops them all. A frame
// with no wave costs the one branch in platform_macos.m that reads diri_wave_mode().
#import <Metal/Metal.h>
#include "platform.h"
#include "wave_bridge.h"
#include "../build/wave_src.h"

typedef struct {
    id<MTLTexture> sharp, near, far; // the picture with its mip levels, and two blurred copies
} WaveScreen;

static DiriWaveFrame g_frame;
static id<MTLRenderPipelineState> g_main, g_copy, g_blur, g_dots;
static dispatch_group_t g_making; // pipelines being compiled
static bool g_made;
static WaveScreen g_content, g_revealed;
static id<MTLTexture> g_scratch_near, g_scratch_far;
static id<MTLTexture> g_blank;
static bool g_lost;

static void make_pipelines(id<MTLDevice> dev) {
    dispatch_data_t data = dispatch_data_create(DIRI_WAVE_METALLIB, DIRI_WAVE_METALLIB_LEN, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithData:data error:&err];
    if (!lib) return;
    id<MTLRenderPipelineState> (^make)(NSString *, NSString *, bool) = ^(NSString *vs, NSString *fs, bool blend) {
        MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
        pd.vertexFunction = [lib newFunctionWithName:vs];
        pd.fragmentFunction = [lib newFunctionWithName:fs];
        MTLRenderPipelineColorAttachmentDescriptor *ca = pd.colorAttachments[0];
        ca.pixelFormat = MTLPixelFormatBGRA8Unorm;
        if (blend) { // premultiplied
            ca.blendingEnabled = YES;
            ca.sourceRGBBlendFactor = ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
            ca.destinationRGBBlendFactor = ca.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        }
        return [dev newRenderPipelineStateWithDescriptor:pd error:NULL];
    };
    g_main = make(@"wave_vs", @"wave_fs", true);
    g_copy = make(@"wave_vs", @"wave_copy_fs", false);
    g_blur = make(@"wave_vs", @"wave_blur_fs", false);
    g_dots = make(@"wave_dot_vs", @"wave_dot_fs", true);
}

void diri_wave_prepare(id<MTLDevice> dev) {
    if (g_made || !dev) return;
    g_made = true;
    g_making = dispatch_group_create();
    dispatch_group_async(g_making, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ make_pipelines(dev); });
}

static bool pipelines_ready(void) {
    if (!g_made) return false;
    if (g_making) {
        dispatch_group_wait(g_making, DISPATCH_TIME_FOREVER);
        g_making = nil;
    }
    return g_main && g_copy && g_blur && g_dots;
}

static void drop_screen(WaveScreen *s) { s->sharp = s->near = s->far = nil; }

static void drop_pictures(void) {
    drop_screen(&g_content);
    drop_screen(&g_revealed);
    g_scratch_near = g_scratch_far = nil;
}

void diri_os_wave_release(void) {
    if (!g_made) return;
    if (g_making) dispatch_group_wait(g_making, DISPATCH_TIME_FOREVER); // its block writes the pipelines
    g_making = nil;
    g_made = false;
    drop_pictures();
    g_main = g_copy = g_blur = g_dots = nil;
    g_blank = nil;
    g_lost = false;
    g_frame.mode = DIRI_WAVE_OFF;
}

void diri_os_wave_drop(void) {
    if (g_frame.mode == DIRI_WAVE_OFF) return;
    drop_pictures();
    g_frame.mode = DIRI_WAVE_OFF;
    g_lost = true;
}

bool diri_os_wave_lost(void) { return g_lost; }

void diri_os_wave_frame(const DiriWaveFrame *f) {
    if (f) g_frame = *f;
    else g_frame.mode = DIRI_WAVE_OFF;
}

int diri_wave_mode(void) { return g_frame.mode; }

int32_t diri_os_wave_bytes(void) {
    NSUInteger n = 0;
    id<MTLTexture> all[] = {g_content.sharp, g_content.near, g_content.far, g_revealed.sharp, g_revealed.near, g_revealed.far, g_scratch_near, g_scratch_far, g_blank};
    for (size_t i = 0; i < sizeof(all) / sizeof(all[0]); i++) n += all[i].allocatedSize;
    if (g_main) n += 1; // pipelines alone still count as something held
    return (int32_t)n;
}

// Downsampling before the blur keeps its kernel short: factor for a blur of `sigma_px`.
static NSUInteger blur_shrink(float sigma_px) {
    long c = lroundf(sigma_px / 5.0f);
    return c < 1 ? 1 : (NSUInteger)c;
}

static id<MTLTexture> make_texture(id<MTLDevice> dev, NSUInteger w, NSUInteger h, NSUInteger levels) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
    td.mipmapLevelCount = levels;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:td];
}

// Wave points to pixels in the picture.
static float px_per_pt(NSUInteger w) { return (float)w / fmaxf(g_frame.u.size[0], 1.0f); }

static bool make_screen(id<MTLDevice> dev, WaveScreen *s, NSUInteger w, NSUInteger h) {
    float l = px_per_pt(w);
    NSUInteger cn = blur_shrink(g_frame.u.near_blur * l), cf = blur_shrink(g_frame.blur_pt * l);
    bool fade = g_frame.u.fade >= 0.0f;
    NSUInteger levels = 1, full = 1 + (NSUInteger)floor(log2((double)(w > h ? w : h)));
    if (!fade) levels = 1 + (NSUInteger)ceil(log2((double)(cf > cn ? cf : cn)));
    s->sharp = make_texture(dev, w, h, levels > full ? full : levels);
    if (!s->sharp) return false;
    if (fade) return true;
    NSUInteger nw = MAX(1u, (NSUInteger)lround((double)w / cn)), nh = MAX(1u, (NSUInteger)lround((double)h / cn));
    NSUInteger fw = MAX(1u, (NSUInteger)lround((double)w / cf)), fh = MAX(1u, (NSUInteger)lround((double)h / cf));
    s->near = make_texture(dev, nw, nh, 1);
    s->far = make_texture(dev, fw, fh, 1);
    if (!g_scratch_near) g_scratch_near = make_texture(dev, nw, nh, 1);
    if (!g_scratch_far) g_scratch_far = make_texture(dev, fw, fh, 1);
    return s->near && s->far && g_scratch_near && g_scratch_far;
}

// The picture the app draws its quads into this frame, or nil when they go straight to the window.
id<MTLTexture> diri_wave_picture(id<MTLDevice> dev, NSUInteger w, NSUInteger h) {
    if (g_frame.mode == DIRI_WAVE_CAPTURE) {
        drop_pictures();
        if (!pipelines_ready() || !make_screen(dev, &g_content, w, h) || !make_screen(dev, &g_revealed, w, h)) {
            diri_os_wave_drop();
            return nil;
        }
        return g_content.sharp;
    }
    if (g_frame.mode != DIRI_WAVE_PICTURES) return nil;
    // Another screen, scale or size since the pictures were taken: the wave ends here.
    if (!g_revealed.sharp || g_revealed.sharp.width != w || g_revealed.sharp.height != h) {
        diri_os_wave_drop();
        return nil;
    }
    // Until the front leaves the button only the welcome shows.
    return g_frame.u.launched || g_frame.u.fade >= 0.0f ? g_revealed.sharp : nil;
}

static void pass(id<MTLCommandBuffer> cb, id<MTLTexture> into, void (^draw)(id<MTLRenderCommandEncoder>)) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = into;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    draw(enc);
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [enc endEncoding];
}

static void blur_into(id<MTLCommandBuffer> cb, id<MTLTexture> sharp, id<MTLTexture> into, id<MTLTexture> scratch, float sigma_pt) {
    float r = sigma_pt * px_per_pt(sharp.width);
    NSUInteger c = blur_shrink(r);
    float lod = log2f((float)c);
    float sigma = fmaxf(r / (float)c, 0.01f);
    pass(cb, into, ^(id<MTLRenderCommandEncoder> e) {
        [e setRenderPipelineState:g_copy];
        [e setFragmentTexture:sharp atIndex:0];
        [e setFragmentBytes:&lod length:sizeof(lod) atIndex:0];
    });
    float x[3] = {1.0f / (float)into.width, 0, sigma}, y[3] = {0, 1.0f / (float)into.height, sigma};
    const float *px = x, *py = y;
    pass(cb, scratch, ^(id<MTLRenderCommandEncoder> e) {
        [e setRenderPipelineState:g_blur];
        [e setFragmentTexture:into atIndex:0];
        [e setFragmentBytes:px length:sizeof(x) atIndex:0];
    });
    pass(cb, into, ^(id<MTLRenderCommandEncoder> e) {
        [e setRenderPipelineState:g_blur];
        [e setFragmentTexture:scratch atIndex:0];
        [e setFragmentBytes:py length:sizeof(y) atIndex:0];
    });
}

// The picture is in: its smaller levels and blurred copies, when this wave reads them.
void diri_wave_picture_done(id<MTLCommandBuffer> cb) {
    WaveScreen *s = g_frame.mode == DIRI_WAVE_CAPTURE ? &g_content : &g_revealed;
    if (g_frame.u.fade >= 0.0f || !s->near) return;
    if (g_frame.mode == DIRI_WAVE_PICTURES && g_frame.u.blur <= 0.0f) return;
    if (s->sharp.mipmapLevelCount > 1) {
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        [b generateMipmapsForTexture:s->sharp];
        [b endEncoding];
    }
    blur_into(cb, s->sharp, s->near, g_scratch_near, g_frame.u.near_blur);
    blur_into(cb, s->sharp, s->far, g_scratch_far, g_frame.blur_pt);
}

// The wave itself: the whole window when it draws the pictures, else its colour over the app.
void diri_wave_draw(id<MTLDevice> dev, id<MTLRenderCommandEncoder> enc, NSUInteger w, NSUInteger h) {
    if (!pipelines_ready()) return;
    DiriWaveU u = g_frame.u;
    u.px[0] = (float)w;
    u.px[1] = (float)h;
    float l = px_per_pt(w);
    u.dot_scale = l;
    u.dot_size = ceilf((g_frame.dot_pt + 1.0f) * l) + 2.0f;
    if (!g_blank) g_blank = make_texture(dev, 1, 1, 1);
    const WaveScreen *a = &g_content, *b = &g_revealed;
    id<MTLTexture> tex[6] = {a->sharp, a->near, a->far, b->sharp, b->near, b->far};
    [enc setRenderPipelineState:g_main];
    [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
    for (NSUInteger i = 0; i < 6; i++) [enc setFragmentTexture:(tex[i] ?: g_blank) atIndex:i];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    if (g_frame.dot_count > 0) {
        [enc setRenderPipelineState:g_dots];
        [enc setVertexBytes:g_frame.dots length:sizeof(float) * 4 * (size_t)g_frame.dot_count atIndex:0];
        [enc setVertexBytes:&u length:sizeof(u) atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:(NSUInteger)g_frame.dot_count];
    }
}

// After the frame is encoded (the command buffer keeps what it still reads).
void diri_wave_frame_done(void) {
    if (g_frame.mode == DIRI_WAVE_COLOUR) drop_pictures();
    else if (g_frame.mode == DIRI_WAVE_PICTURES && !g_frame.u.content) drop_screen(&g_content);
}
