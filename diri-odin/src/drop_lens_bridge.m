// The file drop lens's GPU side (drop_lens.odin computes every frame, drop_lens.metal draws it).
//
// Everything here exists only while a lens is out: the pipeline is compiled in the background when a
// drag first reaches a pane that takes it, the window's picture is made on the next frame, and
// diri_os_lens_release drops both when the lens has relaxed or its ripple has settled. Until the
// pipeline is in, frames are drawn as usual. A frame with no lens costs one branch in
// platform_macos.m.
#import <Metal/Metal.h>
#include <stdatomic.h>
#include "drop_lens_bridge.h"
#include "../build/drop_lens_src.h"

// Matches LensU in drop_lens.metal.
typedef struct {
    float px_per_pt;
    float x, y;
    float clip_x, clip_y, clip_w, clip_h;
    float radius, bulge, aberration, blur;
    float ring_r, ring_w, ring_amp;
    float rim_r, rim_g, rim_b, rim_a;
    float tex_w, tex_h;
} LensU;

static DiriLensFrame g_frame;
static id<MTLRenderPipelineState> g_pipe;
static dispatch_group_t g_making;
static atomic_bool g_ready;
static id<MTLTexture> g_pic;

void diri_lens_prepare(id<MTLDevice> dev) {
    if (g_making || !dev) return;
    atomic_store(&g_ready, false);
    g_making = dispatch_group_create();
    dispatch_group_async(g_making, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        dispatch_data_t data = dispatch_data_create(DIRI_LENS_METALLIB, DIRI_LENS_METALLIB_LEN, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        id<MTLLibrary> lib = [dev newLibraryWithData:data error:NULL];
        if (!lib) return;
        MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
        pd.vertexFunction = [lib newFunctionWithName:@"lens_vs"];
        pd.fragmentFunction = [lib newFunctionWithName:@"lens_fs"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        g_pipe = [dev newRenderPipelineStateWithDescriptor:pd error:NULL];
        if (g_pipe) atomic_store(&g_ready, true);
    });
}

void diri_os_lens_frame(const DiriLensFrame *f) {
    if (f) g_frame = *f;
    else g_frame.on = 0;
}

void diri_os_lens_release(void) {
    if (g_making) dispatch_group_wait(g_making, DISPATCH_TIME_FOREVER); // its block writes g_pipe
    g_making = nil;
    atomic_store(&g_ready, false);
    g_pipe = nil;
    g_pic = nil; // a command buffer still reading it keeps it until it's done
    g_frame.on = 0;
}

int32_t diri_os_lens_bytes(void) {
    NSUInteger n = g_pic.allocatedSize;
    if (g_pipe) n += 1; // a pipeline alone still counts as something held
    return (int32_t)n;
}

// The picture the app draws its quads into this frame, or nil when they go straight to the window.
id<MTLTexture> diri_lens_picture(id<MTLDevice> dev, NSUInteger w, NSUInteger h) {
    if (!g_frame.on || !atomic_load(&g_ready)) return nil;
    if (!g_pic || g_pic.width != w || g_pic.height != h) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        g_pic = [dev newTextureWithDescriptor:td];
    }
    return g_pic;
}

void diri_lens_draw(id<MTLRenderCommandEncoder> enc, NSUInteger w, NSUInteger h, float logical_w) {
    if (!g_pipe || !g_pic) return;
    const DiriLensFrame *f = &g_frame;
    LensU u = {
        .px_per_pt = (float)w / fmaxf(logical_w, 1.0f),
        .x = f->x, .y = f->y,
        .clip_x = f->clip[0], .clip_y = f->clip[1], .clip_w = f->clip[2], .clip_h = f->clip[3],
        .radius = f->radius, .bulge = f->bulge, .aberration = f->aberration, .blur = f->blur,
        .ring_r = f->ring_r, .ring_w = fmaxf(f->ring_w, 1.0f), .ring_amp = f->ring_amp,
        .rim_r = f->rim[0], .rim_g = f->rim[1], .rim_b = f->rim[2], .rim_a = f->rim[3],
        .tex_w = (float)w, .tex_h = (float)h,
    };
    (void)h;
    [enc setRenderPipelineState:g_pipe];
    [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
    [enc setFragmentTexture:g_pic atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
}
