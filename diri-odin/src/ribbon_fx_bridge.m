// The GPU side of the screensaver's moments (screensaver_moments.odin computes every frame,
// ribbon_fx.metal draws it). The pipeline is compiled in the background when the screensaver comes on
// and dropped when it goes; the window's picture exists only during a moment. Until the pipeline is
// in, frames are drawn as usual.
#import <Metal/Metal.h>
#include <stdatomic.h>
#include "ribbon_fx_bridge.h"
#include "../build/ribbon_fx_src.h"

static DiriRibbonFx g_fx;
static bool g_on;
static id<MTLRenderPipelineState> g_pipe;
static dispatch_group_t g_making;
static atomic_bool g_ready;
static id<MTLTexture> g_pic;

void diri_ribbon_fx_prepare(id<MTLDevice> dev) {
    if (g_making || !dev) return;
    atomic_store(&g_ready, false);
    g_making = dispatch_group_create();
    dispatch_group_async(g_making, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        dispatch_data_t data = dispatch_data_create(DIRI_RIBBON_FX_METALLIB, DIRI_RIBBON_FX_METALLIB_LEN, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        id<MTLLibrary> lib = [dev newLibraryWithData:data error:NULL];
        if (!lib) return;
        MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
        pd.vertexFunction = [lib newFunctionWithName:@"fx_vs"];
        pd.fragmentFunction = [lib newFunctionWithName:@"fx_fs"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        g_pipe = [dev newRenderPipelineStateWithDescriptor:pd error:NULL];
        if (g_pipe) atomic_store(&g_ready, true);
    });
}

void diri_os_ribbon_fx(const DiriRibbonFx *f) {
    g_on = f != NULL;
    if (f) g_fx = *f;
    else g_pic = nil; // a command buffer still reading it keeps it until it's done
}

void diri_os_ribbon_fx_release(void) {
    diri_os_ribbon_fx(NULL);
    if (!g_making) return;
    dispatch_group_t making = g_making;
    g_making = nil;
    dispatch_group_wait(making, DISPATCH_TIME_FOREVER); // its block writes g_pipe
    atomic_store(&g_ready, false);
    g_pipe = nil;
}

// The picture the ribbon is drawn into this frame, or nil when it goes straight to the window.
id<MTLTexture> diri_ribbon_fx_picture(id<MTLDevice> dev, NSUInteger w, NSUInteger h) {
    if (!g_on || !atomic_load(&g_ready)) return nil;
    if (!g_pic || g_pic.width != w || g_pic.height != h) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        g_pic = [dev newTextureWithDescriptor:td];
    }
    return g_pic;
}

void diri_ribbon_fx_draw(id<MTLRenderCommandEncoder> enc) {
    if (!g_pipe || !g_pic) return;
    [enc setRenderPipelineState:g_pipe];
    [enc setFragmentBytes:&g_fx length:sizeof(g_fx) atIndex:0];
    [enc setFragmentTexture:g_pic atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
}
