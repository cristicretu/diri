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

// The ice at Christmas (screensaver_christmas.odin). Its cells exist only while the window is frozen.
#define ICE_KIND 5
#define ICE_CELL 2.0f         // points, larger in a window that would need more than
#define ICE_CELLS 260000.0f   // this many
#define ICE_STEPS_A_SEC 600.0f
#define ICE_STEPS_MOST 60     // in a frame, after a slow one
typedef struct { uint32_t cells[2]; uint32_t step; float thaw, salt; float pad[3]; } IceU; // ribbon_fx.metal
static id<MTLComputePipelineState> g_light_pipe, g_freeze_pipe;
static id<MTLTexture> g_ice[2], g_light;
static uint32_t g_ice_step; // steps taken
static float g_ice_t;       // of the last frame seen: an earlier one means a new winter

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
        id<MTLFunction> light = [lib newFunctionWithName:@"fx_light"], freeze = [lib newFunctionWithName:@"fx_freeze"];
        g_light_pipe = light ? [dev newComputePipelineStateWithFunction:light error:NULL] : nil;
        g_freeze_pipe = freeze ? [dev newComputePipelineStateWithFunction:freeze error:NULL] : nil;
        g_pipe = [dev newRenderPipelineStateWithDescriptor:pd error:NULL];
        if (g_pipe && g_light_pipe && g_freeze_pipe) atomic_store(&g_ready, true);
    });
}

void diri_os_ribbon_fx(const DiriRibbonFx *f) {
    g_on = f != NULL;
    if (f) g_fx = *f;
    else g_pic = nil; // a command buffer still reading it keeps it until it's done
    if (!f || f->kind != ICE_KIND) g_ice[0] = g_ice[1] = g_light = nil;
}

void diri_os_ribbon_fx_release(void) {
    diri_os_ribbon_fx(NULL);
    if (!g_making) return;
    dispatch_group_t making = g_making;
    g_making = nil;
    dispatch_group_wait(making, DISPATCH_TIME_FOREVER); // its block writes g_pipe
    atomic_store(&g_ready, false);
    g_pipe = nil;
    g_light_pipe = g_freeze_pipe = nil;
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

static id<MTLTexture> ice_texture(id<MTLDevice> dev, MTLPixelFormat format, NSUInteger w, NSUInteger h, bool mips) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:mips];
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    td.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:td];
}

static void run_cells(id<MTLComputeCommandEncoder> enc, id<MTLComputePipelineState> pipe, NSUInteger w, NSUInteger h) {
    NSUInteger tw = pipe.threadExecutionWidth, th = pipe.maxTotalThreadsPerThreadgroup / tw;
    [enc dispatchThreadgroups:MTLSizeMake((w + tw - 1) / tw, (h + th - 1) / th, 1) threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
}

void diri_ribbon_fx_step(id<MTLCommandBuffer> cb) {
    if (g_fx.kind != ICE_KIND || !g_pic || !g_freeze_pipe) return;
    float w = g_fx.size[0], h = g_fx.size[1], cell = fmaxf(ICE_CELL, sqrtf(w * h / ICE_CELLS));
    NSUInteger W = (NSUInteger)fmaxf(ceilf(w / cell), 8), H = (NSUInteger)fmaxf(ceilf(h / cell), 8);
    if (!g_ice[0] || g_ice[0].width != W || g_ice[0].height != H || g_fx.t < g_ice_t) { // a resized window freezes anew
        for (int i = 0; i < 2; i++) g_ice[i] = ice_texture(cb.device, MTLPixelFormatRGBA16Float, W, H, false);
        g_light = ice_texture(cb.device, MTLPixelFormatRGBA8Unorm, W, H, true);
        g_ice_step = 0;
        g_ice_t = g_fx.t;
    }
    if (!g_ice[0] || !g_ice[1] || !g_light) return;
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:g_light_pipe];
    [enc setTexture:g_pic atIndex:0];
    [enc setTexture:g_light atIndex:1];
    run_cells(enc, g_light_pipe, W, H);
    [enc endEncoding];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit generateMipmapsForTexture:g_light];
    [blit endEncoding];
    int steps = g_ice_step == 0 ? 1 : (int)fminf(roundf((g_fx.t - g_ice_t) * ICE_STEPS_A_SEC), ICE_STEPS_MOST);
    g_ice_t = g_fx.t;
    enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:g_freeze_pipe];
    [enc setTexture:g_light atIndex:2];
    for (int i = 0; i < steps; i++) {
        IceU u = {{(uint32_t)W, (uint32_t)H}, g_ice_step++, g_fx.front_out, g_fx.x};
        [enc setBytes:&u length:sizeof(u) atIndex:0];
        [enc setTexture:g_ice[0] atIndex:0];
        [enc setTexture:g_ice[1] atIndex:1];
        run_cells(enc, g_freeze_pipe, W, H);
        id<MTLTexture> last = g_ice[0]; // the newest is always g_ice[0]
        g_ice[0] = g_ice[1];
        g_ice[1] = last;
    }
    [enc endEncoding];
}

void diri_ribbon_fx_draw(id<MTLRenderCommandEncoder> enc) {
    if (!g_pipe || !g_pic) return;
    [enc setRenderPipelineState:g_pipe];
    [enc setFragmentBytes:&g_fx length:sizeof(g_fx) atIndex:0];
    [enc setFragmentTexture:g_pic atIndex:0];
    [enc setFragmentTexture:(g_ice[0] ?: g_pic) atIndex:1];
    [enc setFragmentTexture:(g_light ?: g_pic) atIndex:2];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
}
