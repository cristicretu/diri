// The Windows window's pixels: Direct3D 11, one instanced draw a frame. Without a graphics driver
// (a virtual machine, a remote session) Windows draws it in software.

#include "win_io.h"
#include "plat.h"
#include "plat_blur.h"

#include <d3d11_1.h>
#include <dxgi1_3.h>
#include <wincodec.h>
#pragma comment(lib, "windowscodecs.lib")
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "quad_vs.h" // build_windows.ps1 makes them from quad.shader: g_vs_main, g_ps_main
#include "quad_ps.h"
#include "blur_vs.h" // and from blur.shader: g_blur_vs, g_down_ps, g_axis_ps, g_comp_ps
#include "down_ps.h"
#include "axis_ps.h"
#include "comp_ps.h"

static ID3D11Device *g_dev;
static ID3D11DeviceContext *g_ctx;
static ID3D11DeviceContext1 *g_ctx1; // clears a part of the window; NULL: it is always drawn whole
static IDXGISwapChain2 *g_chain;
static ID3D11RenderTargetView *g_rtv;
static ID3D11Buffer *g_vbo, *g_cb;
static ID3D11Texture2D *g_tex[2], *g_off, *g_off_read;
static ID3D11ShaderResourceView *g_srv[2];
static ID3D11VertexShader *g_vs, *g_blur_v;
static ID3D11PixelShader *g_ps, *g_down, *g_axis, *g_comp;
static uint64_t g_puts; // writes to the textures so far
static bool g_software; // Windows draws on the processor: WARP, or a machine without a graphics driver
static HWND g_hwnd;
static int32_t g_w, g_h, g_off_w, g_off_h, g_img_size;
static int32_t g_shown; // frames on their way to the screen since the buffers were made, at most BUFFERS
#define BUFFERS 2
static HANDLE g_ready;
static bool g_slot; // g_ready was taken for the next Present: the swap chain has room for one frame
static HANDLE g_dev_thread; // making the first device (diri_os_warm_gfx); until it is joined, only it touches the device
static bool g_dev_built;
static uint8_t *g_stage; // the glyphs laid out before the device was made (plat_prelayout), uploaded whole by gfx_init
extern "C" { double g_gfx_min_frame_ms; } // a hidden window's frames aren't held back by the screen
extern "C" double g_plat_frame_wait_ms;    // plat_common.c: how long this frame waited for the screen

template <class T> static void drop(T *&p) { if (p) { p->Release(); p = NULL; } }

// Read frame zero through the Windows Imaging Component's system codec.
// The atlas takes malloc'd, straight-alpha RGBA just as it does from stb.
extern "C" uint8_t *plat_webp(const uint8_t *data, size_t len, int *w, int *h) {
    HRESULT init = CoInitializeEx(NULL, COINIT_MULTITHREADED);
    if (FAILED(init) && init != RPC_E_CHANGED_MODE) return NULL;
    IWICImagingFactory *factory = NULL;
    IWICStream *stream = NULL;
    IWICBitmapDecoder *decoder = NULL;
    IWICBitmapFrameDecode *frame = NULL;
    IWICFormatConverter *rgba = NULL;
    UINT width = 0, height = 0;
    uint8_t *px = NULL;
    if (SUCCEEDED(CoCreateInstance(CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory))) &&
        SUCCEEDED(factory->CreateStream(&stream)) &&
        SUCCEEDED(stream->InitializeFromMemory((BYTE *)data, (DWORD)len)) &&
        SUCCEEDED(factory->CreateDecoderFromStream(stream, NULL, WICDecodeMetadataCacheOnDemand, &decoder)) &&
        SUCCEEDED(decoder->GetFrame(0, &frame)) && SUCCEEDED(frame->GetSize(&width, &height)) &&
        width && height && (uint64_t)width * height <= (16 << 20) &&
        SUCCEEDED(factory->CreateFormatConverter(&rgba)) &&
        SUCCEEDED(rgba->Initialize(frame, GUID_WICPixelFormat32bppRGBA, WICBitmapDitherTypeNone, NULL, 0, WICBitmapPaletteTypeCustom))) {
        UINT bytes = width * height * 4;
        px = (uint8_t *)malloc(bytes);
        if (px && FAILED(rgba->CopyPixels(NULL, width * 4, bytes, px))) { free(px); px = NULL; }
        *w = (int)width;
        *h = (int)height;
    }
    drop(rgba); drop(frame); drop(decoder); drop(stream); drop(factory);
    if (SUCCEEDED(init)) CoUninitialize();
    return px;
}

static bool texture(int i, UINT size, ID3D11Texture2D **t, ID3D11ShaderResourceView **v) {
    D3D11_TEXTURE2D_DESC d = {};
    d.Width = d.Height = size;
    d.MipLevels = d.ArraySize = 1;
    d.Format = i ? DXGI_FORMAT_R8G8B8A8_UNORM : DXGI_FORMAT_R8_UNORM;
    d.SampleDesc.Count = 1;
    d.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    if (FAILED(g_dev->CreateTexture2D(&d, NULL, t))) return false;
    if (SUCCEEDED(g_dev->CreateShaderResourceView(*t, NULL, v))) return true;
    drop(*t);
    return false;
}

extern "C" bool gfx_images(int32_t size) {
    ID3D11Texture2D *t = NULL;
    ID3D11ShaderResourceView *v = NULL;
    if (g_dev_thread || !g_dev || !texture(1, (UINT)size, &t, &v)) return false;
    if (g_tex[1]) g_ctx->CopySubresourceRegion(t, 0, 0, 0, 0, g_tex[1], 0, NULL);
    drop(g_tex[1]); drop(g_srv[1]);
    g_tex[1] = t;
    g_srv[1] = v;
    g_puts++;
    g_img_size = size;
    g_ctx->PSSetShaderResources(0, 2, g_srv);
    return true;
}

static bool device_create(D3D_DRIVER_TYPE type, ID3D11Device **dev, ID3D11DeviceContext **ctx) {
    static const D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_0};
    return SUCCEEDED(D3D11CreateDevice(NULL, type, NULL, D3D11_CREATE_DEVICE_SINGLETHREADED, levels, 3, D3D11_SDK_VERSION, dev, NULL, ctx));
}

// The shaders, buffers, atlas and states of g_dev.
static bool device_setup(void) {
    ID3D11InputLayout *lay = NULL;
    D3D11_INPUT_ELEMENT_DESC in[7];
    for (UINT i = 0; i < 7; i++) in[i] = {"TEXCOORD", i, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, i * 16, D3D11_INPUT_PER_INSTANCE_DATA, 1};
    if (FAILED(g_dev->CreateVertexShader(g_vs_main, sizeof g_vs_main, NULL, &g_vs)) || FAILED(g_dev->CreatePixelShader(g_ps_main, sizeof g_ps_main, NULL, &g_ps)) ||
        FAILED(g_dev->CreateVertexShader(g_blur_vs, sizeof g_blur_vs, NULL, &g_blur_v)) || FAILED(g_dev->CreatePixelShader(g_down_ps, sizeof g_down_ps, NULL, &g_down)) ||
        FAILED(g_dev->CreatePixelShader(g_axis_ps, sizeof g_axis_ps, NULL, &g_axis)) || FAILED(g_dev->CreatePixelShader(g_comp_ps, sizeof g_comp_ps, NULL, &g_comp)) ||
        FAILED(g_dev->CreateInputLayout(in, 7, g_vs_main, sizeof g_vs_main, &lay))) return false;

    D3D11_BUFFER_DESC b = {};
    b.Usage = D3D11_USAGE_DYNAMIC;
    b.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    b.ByteWidth = sizeof(DiriQuad) * PLAT_MAX_QUADS;
    b.BindFlags = D3D11_BIND_VERTEX_BUFFER;
    g_dev->CreateBuffer(&b, NULL, &g_vbo);
    b.ByteWidth = sizeof(BlurUniforms); // the quads' 48 bytes, or a blur's
    b.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    g_dev->CreateBuffer(&b, NULL, &g_cb);

    if (!texture(0, PLAT_ATLAS, &g_tex[0], &g_srv[0])) return false; // the images' texture comes with the first image
    for (int i = 0; i < 2; i++) {
        D3D11_SAMPLER_DESC s = {};
        s.Filter = i ? D3D11_FILTER_MIN_MAG_MIP_LINEAR : D3D11_FILTER_MIN_MAG_MIP_POINT;
        s.AddressU = s.AddressV = s.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
        s.MaxLOD = D3D11_FLOAT32_MAX;
        ID3D11SamplerState *ss = NULL;
        g_dev->CreateSamplerState(&s, &ss);
        g_ctx->PSSetSamplers((UINT)i, 1, &ss);
        drop(ss);
    }

    D3D11_BLEND_DESC bl = {};
    bl.RenderTarget[0] = {TRUE, D3D11_BLEND_ONE, D3D11_BLEND_INV_SRC_ALPHA, D3D11_BLEND_OP_ADD, D3D11_BLEND_ONE, D3D11_BLEND_INV_SRC_ALPHA, D3D11_BLEND_OP_ADD, D3D11_COLOR_WRITE_ENABLE_ALL};
    ID3D11BlendState *bs = NULL;
    g_dev->CreateBlendState(&bl, &bs);
    D3D11_RASTERIZER_DESC rd = {};
    rd.FillMode = D3D11_FILL_SOLID;
    rd.CullMode = D3D11_CULL_NONE;
    rd.DepthClipEnable = TRUE;
    rd.ScissorEnable = TRUE;
    ID3D11RasterizerState *rs = NULL;
    g_dev->CreateRasterizerState(&rd, &rs);

    UINT stride = sizeof(DiriQuad), off = 0;
    g_ctx->IASetInputLayout(lay);
    g_ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
    g_ctx->IASetVertexBuffers(0, 1, &g_vbo, &stride, &off);
    g_ctx->VSSetShader(g_vs, NULL, 0);
    g_ctx->PSSetShader(g_ps, NULL, 0);
    g_ctx->VSSetConstantBuffers(0, 1, &g_cb);
    g_ctx->PSSetConstantBuffers(0, 1, &g_cb);
    g_ctx->PSSetShaderResources(0, 2, g_srv);
    g_ctx->OMSetBlendState(bs, NULL, 0xFFFFFFFF);
    g_ctx->RSSetState(rs);
    drop(lay); drop(bs); drop(rs);
    D3D11_FEATURE_DATA_D3D11_OPTIONS o = {};
    if (SUCCEEDED(g_dev->CheckFeatureSupport(D3D11_FEATURE_D3D11_OPTIONS, &o, sizeof o)) && o.ClearView) g_ctx->QueryInterface(__uuidof(ID3D11DeviceContext1), (void **)&g_ctx1);
    return true;
}

static void device_drop(void) {
    if (g_ctx) g_ctx->ClearState();
    gfx_blur_drop();
    drop(g_vs); drop(g_ps); drop(g_blur_v); drop(g_down); drop(g_axis); drop(g_comp);
    drop(g_rtv); drop(g_chain); drop(g_vbo); drop(g_cb); drop(g_off); drop(g_off_read);
    for (int i = 0; i < 2; i++) { drop(g_tex[i]); drop(g_srv[i]); }
    drop(g_ctx1); drop(g_ctx); drop(g_dev);
    if (g_ready) { CloseHandle(g_ready); g_ready = NULL; }
    g_slot = false;
    g_w = g_h = g_off_w = g_off_h = g_img_size = g_shown = 0;
}

// The graphics card's device, or Windows' software one (WARP) without a driver.
static bool device_build(void) {
    bool ok = device_create(D3D_DRIVER_TYPE_HARDWARE, &g_dev, &g_ctx) || device_create(D3D_DRIVER_TYPE_WARP, &g_dev, &g_ctx);
    if (!ok) return false;
    IDXGIDevice *d = NULL; // without a driver the "hardware" device is the Basic Render Driver, WARP too
    IDXGIAdapter *a = NULL;
    DXGI_ADAPTER_DESC is = {};
    g_software = FAILED(g_dev->QueryInterface(__uuidof(IDXGIDevice), (void **)&d)) || FAILED(d->GetAdapter(&a)) || FAILED(a->GetDesc(&is)) || (is.VendorId == 0x1414 && is.DeviceId == 0x8C);
    drop(a); drop(d);
    if (device_setup()) return true;
    device_drop();
    return false;
}

// The driver takes most of a launch to make its device: 225 ms of a 330 ms launch on an RTX 2070
// (D3D12 is no faster, and WARP, Windows' software device, draws a 4K window too slowly to stand in).
// So it is made on its own thread from the top of main, while the app loads, the window is made and
// the first frame is laid out (win_run); nothing touches it until device_make has joined the thread.
static void draw(ID3D11RenderTargetView *to, const DiriQuad *q, int32_t n, float lw, float lh, float scale, const float bg[4], int32_t pw, int32_t ph, const RECT *part, const DiriComposerBlurRegion *blur, int32_t blur_n);
// One small draw off screen: the driver finishes the pipeline (its shaders) here, not in the first frame.
static void device_warm(void) {
    D3D11_TEXTURE2D_DESC d = {};
    d.Width = d.Height = 64;
    d.MipLevels = d.ArraySize = 1;
    d.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    d.SampleDesc.Count = 1;
    d.BindFlags = D3D11_BIND_RENDER_TARGET;
    ID3D11Texture2D *t = NULL;
    ID3D11RenderTargetView *v = NULL;
    if (SUCCEEDED(g_dev->CreateTexture2D(&d, NULL, &t)) && SUCCEEDED(g_dev->CreateRenderTargetView(t, NULL, &v))) {
        DiriQuad q = {};
        float *f = (float *)&q, bg[4] = {0, 0, 0, 1};
        f[2] = f[3] = 32; // a size, so pixels are drawn
        DiriComposerBlurRegion r = {}; // its own: the app may be laying out g_blur
        r.q0 = r.q1 = 1;
        r.strip[2] = r.strip[3] = r.draw[2] = r.draw[3] = 32;
        r.veil = r.blur_scale = 1;
        draw(v, &q, 1, 64, 64, 1, bg, 64, 64, NULL, &r, g_software ? 0 : 1);
        gfx_blur_drop();
        g_ctx->OMSetRenderTargets(0, NULL, NULL);
        g_ctx->Flush();
    }
    drop(v); drop(t);
}
static DWORD WINAPI device_thread(void *) {
    g_dev_built = device_build();
    if (g_dev_built) device_warm();
    return 0;
}
extern "C" void diri_os_warm_gfx(void) {
    if (!g_dev && !g_dev_thread) g_dev_thread = CreateThread(NULL, 0, device_thread, NULL, 0, NULL);
}
static bool device_make(void) {
    if (!g_dev_thread) return device_build();
    WaitForSingleObject(g_dev_thread, INFINITE);
    CloseHandle(g_dev_thread);
    g_dev_thread = NULL;
    return g_dev_built;
}

extern "C" bool gfx_init(void) {
    txt_warm();
    bool ok = g_dev_thread ? device_make() : (g_dev || device_build());
    if (g_stage) {
        if (ok) g_ctx->UpdateSubresource(g_tex[0], 0, NULL, g_stage, PLAT_ATLAS, 0);
        free(g_stage);
        g_stage = NULL;
    }
    return ok;
}

extern "C" bool gfx_staged(void) { return g_stage != NULL; }

static bool chain_make(void) {
    IDXGIDevice *d = NULL;
    IDXGIAdapter *a = NULL;
    IDXGIFactory2 *f = NULL;
    IDXGISwapChain1 *c = NULL;
    RECT r;
    GetClientRect(g_hwnd, &r);
    DXGI_SWAP_CHAIN_DESC1 s = {};
    s.Width = (UINT)(r.right > 0 ? r.right : 1);
    s.Height = (UINT)(r.bottom > 0 ? r.bottom : 1);
    s.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    s.SampleDesc.Count = 1;
    s.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    s.BufferCount = BUFFERS;
    s.Scaling = DXGI_SCALING_NONE;
    s.SwapEffect = DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL; // keeps what a buffer held, so a spinner redraws only itself
    s.AlphaMode = DXGI_ALPHA_MODE_IGNORE;
    s.Flags = DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT;
    bool ok = SUCCEEDED(g_dev->QueryInterface(__uuidof(IDXGIDevice), (void **)&d)) && SUCCEEDED(d->GetAdapter(&a)) && SUCCEEDED(a->GetParent(__uuidof(IDXGIFactory2), (void **)&f)) &&
        SUCCEEDED(f->CreateSwapChainForHwnd(g_dev, g_hwnd, &s, NULL, NULL, &c)) && SUCCEEDED(c->QueryInterface(__uuidof(IDXGISwapChain2), (void **)&g_chain));
    if (ok) {
        f->MakeWindowAssociation(g_hwnd, DXGI_MWA_NO_ALT_ENTER | DXGI_MWA_NO_WINDOW_CHANGES);
        g_chain->SetMaximumFrameLatency(1); // a key's letter is on the next refresh, not the one after
        g_ready = g_chain->GetFrameLatencyWaitableObject();
        g_slot = false;
        g_shown = 0;
        g_w = (int32_t)s.Width;
        g_h = (int32_t)s.Height;
    }
    drop(c); drop(f); drop(a); drop(d);
    return ok;
}

extern "C" bool gfx_attach(void *window) { g_hwnd = *(HWND *)window; return chain_make(); }

// The window's loop waits for the swap chain's room together with its messages, so typing and
// clicks are taken while the screen catches up; gfx_frame waits only when called outside it.
// Each signal of g_ready is taken once (g_slot) and spent by one Present.
extern "C" void *gfx_wait_handle(void) { return g_chain && g_ready && !g_slot ? g_ready : NULL; }
extern "C" void gfx_took_slot(void) { g_slot = true; } // the loop's wait took g_ready
extern "C" bool gfx_slot_ready(void) { // without waiting
    if (g_slot || !g_chain || !g_ready) return true;
    if (WaitForSingleObjectEx(g_ready, 0, FALSE) == WAIT_OBJECT_0) g_slot = true;
    return g_slot;
}
extern "C" void gfx_slot_give_up(void) { g_slot = true; } // it never came: present anyway, as a timed out wait did

extern "C" void gfx_upload(int32_t tex, int32_t x, int32_t y, int32_t w, int32_t h, const void *px) {
    if (g_dev_thread) { // the device is still being made: nothing may touch it
        if (tex == 0) {
            if (!g_stage && !(g_stage = (uint8_t *)calloc((size_t)PLAT_ATLAS * PLAT_ATLAS, 1))) return;
            for (int32_t r = 0; r < h; r++) {
                uint8_t *to = g_stage + (size_t)(y + r) * PLAT_ATLAS + x;
                if (px) memcpy(to, (const uint8_t *)px + (size_t)r * w, (size_t)w); else memset(to, 0, (size_t)w);
            }
        }
        return;
    }
    if (!g_ctx || !g_tex[tex]) return;
    g_puts++;
    void *zero = px ? NULL : calloc((size_t)w * (size_t)h, tex ? 4 : 1);
    D3D11_BOX b = {(UINT)x, (UINT)y, 0, (UINT)(x + w), (UINT)(y + h), 1};
    g_ctx->UpdateSubresource(g_tex[tex], 0, &b, px ? px : zero, (UINT)(w * (tex ? 4 : 1)), 0);
    free(zero);
}

// ── Blur (plat_blur.h) ───────────────────────────────────────────────────────

typedef struct { ID3D11Texture2D *tex; ID3D11RenderTargetView *rtv; ID3D11ShaderResourceView *srv; int32_t w, h; } Pic;
static Pic g_blur_a[DIRI_COMPOSER_BLUR_MAX], g_blur_h[DIRI_COMPOSER_BLUR_MAX], g_blur_tmp;
static BlurSlot g_blur_slot[DIRI_COMPOSER_BLUR_MAX];
static float g_view[12]; // the window's, as quad.shader reads it
static const DiriComposerBlurRegion *g_drawing;

// Before the device is made nobody knows; a first frame blurred in software is only a slower one.
extern "C" bool gfx_blurs(void) { return g_dev_thread || !g_dev || !g_software; }

static void pic_drop(Pic *p) { drop(p->srv); drop(p->rtv); drop(p->tex); p->w = p->h = 0; }
static bool pic_make(Pic *p, DXGI_FORMAT fmt, int32_t w, int32_t h) {
    if (p->tex && p->w == w && p->h == h) return true;
    pic_drop(p);
    D3D11_TEXTURE2D_DESC d = {};
    d.Width = (UINT)w;
    d.Height = (UINT)h;
    d.MipLevels = d.ArraySize = 1;
    d.Format = fmt;
    d.SampleDesc.Count = 1;
    d.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
    if (SUCCEEDED(g_dev->CreateTexture2D(&d, NULL, &p->tex)) && SUCCEEDED(g_dev->CreateRenderTargetView(p->tex, NULL, &p->rtv)) && SUCCEEDED(g_dev->CreateShaderResourceView(p->tex, NULL, &p->srv))) {
        p->w = w;
        p->h = h;
        return true;
    }
    pic_drop(p);
    return false;
}
static void slot_drop(int32_t i) {
    pic_drop(&g_blur_a[i]);
    pic_drop(&g_blur_h[i]);
    g_blur_slot[i].ok = false;
}
extern "C" void gfx_blur_drop(void) {
    for (int32_t i = 0; i < DIRI_COMPOSER_BLUR_MAX; i++) slot_drop(i);
    pic_drop(&g_blur_tmp);
}
extern "C" int32_t gfx_blur_bytes(void) {
    int32_t n = g_blur_tmp.w * g_blur_tmp.h * 8;
    for (int32_t i = 0; i < DIRI_COMPOSER_BLUR_MAX; i++) n += g_blur_a[i].w * g_blur_a[i].h * 4 + g_blur_h[i].w * g_blur_h[i].h * 8;
    return n;
}

static void uniforms(const void *u, size_t size) {
    D3D11_MAPPED_SUBRESOURCE m;
    if (FAILED(g_ctx->Map(g_cb, 0, D3D11_MAP_WRITE_DISCARD, 0, &m))) return;
    memcpy(m.pData, u, size);
    g_ctx->Unmap(g_cb, 0);
}
static void target(ID3D11RenderTargetView *to, int32_t w, int32_t h, const D3D11_RECT *only) {
    D3D11_VIEWPORT v = {0, 0, (float)w, (float)h, 0, 1};
    D3D11_RECT all = {0, 0, w, h};
    g_ctx->OMSetRenderTargets(1, &to, NULL);
    g_ctx->RSSetViewports(1, &v);
    g_ctx->RSSetScissorRects(1, only ? only : &all);
}
static void quads_on(void) {
    g_ctx->VSSetShader(g_vs, NULL, 0);
    g_ctx->PSSetShader(g_ps, NULL, 0);
    g_ctx->PSSetShaderResources(0, 2, g_srv);
}
static const float k_clear[4] = {0, 0, 0, 0};

static void blur_into(const Pic *to, int32_t w, int32_t h, ID3D11PixelShader *ps, const BlurUniforms *u, const Pic *from) {
    ID3D11ShaderResourceView *v[2] = {NULL, NULL}; // a picture can't be read while it is drawn to
    g_ctx->PSSetShaderResources(0, 2, v);
    target(to->rtv, w, h, NULL);
    g_ctx->ClearRenderTargetView(to->rtv, k_clear);
    g_ctx->PSSetShaderResources(0, 1, &from->srv);
    g_ctx->VSSetShader(g_blur_v, NULL, 0);
    g_ctx->PSSetShader(ps, NULL, 0);
    uniforms(u, sizeof *u);
    g_ctx->DrawInstanced(4, 1, 0, 0);
}

// The regions' pictures, for the quads in g_vbo.
static void blur_pictures(const DiriComposerBlurRegion *blur, int32_t blur_n, const DiriQuad *q, int32_t n) {
    for (int32_t i = blur_n; i < DIRI_COMPOSER_BLUR_MAX; i++) slot_drop(i);
    for (int32_t i = 0; i < blur_n; i++) {
        const DiriComposerBlurRegion *r = &blur[i];
        BlurSlot *s = &g_blur_slot[i];
        int32_t w, h;
        if (!blur_size(r, n, &w, &h)) { s->ok = false; continue; }
        uint64_t hash = blur_hash(r, q, g_puts);
        if (s->ok && s->hash == hash && s->w == w && s->h == h) continue;
        int32_t hw = w / 2, hh = h / 2, tw = g_blur_tmp.w > hw ? g_blur_tmp.w : hw, th = g_blur_tmp.h > hh ? g_blur_tmp.h : hh;
        s->ok = pic_make(&g_blur_a[i], DXGI_FORMAT_R8G8B8A8_UNORM, w, h) && // 8 bits shows steps in a wide, dark blur
            pic_make(&g_blur_h[i], DXGI_FORMAT_R16G16B16A16_FLOAT, hw, hh) && pic_make(&g_blur_tmp, DXGI_FORMAT_R16G16B16A16_FLOAT, tw, th);
        if (!s->ok) continue;
        s->hash = hash;
        s->w = w;
        s->h = h;

        D3D11_RECT used = {BLUR_RIM, BLUR_RIM, BLUR_RIM + (LONG)ceilf(r->strip[2]), BLUR_RIM + (LONG)ceilf(r->strip[3])};
        float u[12];
        blur_quads_view(r, s, g_view[3], u);
        quads_on(); // and the picture is no longer read
        target(g_blur_a[i].rtv, w, h, &used);
        g_ctx->ClearRenderTargetView(g_blur_a[i].rtv, k_clear);
        uniforms(u, sizeof u);
        g_ctx->DrawInstanced(4, (UINT)(r->q1 - blur_from(r)), 0, (UINT)blur_from(r));

        BlurUniforms b = blur_down(s);
        blur_into(&g_blur_h[i], hw, hh, g_down, &b, &g_blur_a[i]);
        b = blur_axis(r, s, false, tw, th);
        blur_into(&g_blur_tmp, hw, hh, g_axis, &b, &g_blur_h[i]);
        b = blur_axis(r, s, true, tw, th);
        blur_into(&g_blur_h[i], hw, hh, g_axis, &b, &g_blur_tmp);
    }
}

static void blur_span(int32_t from, int32_t to, const float cut[4]) {
    memcpy(g_view + 4, cut, sizeof(float) * 4);
    uniforms(g_view, sizeof g_view);
    g_ctx->DrawInstanced(4, (UINT)(to - from), 0, (UINT)from);
}
static void blur_over(int32_t i) {
    if (!g_blur_slot[i].ok) return;
    ID3D11ShaderResourceView *v[2] = {g_blur_a[i].srv, g_blur_h[i].srv};
    BlurUniforms b = blur_comp(&g_drawing[i], &g_blur_slot[i], g_view[0], g_view[1]);
    g_ctx->VSSetShader(g_blur_v, NULL, 0);
    g_ctx->PSSetShader(g_comp, NULL, 0);
    g_ctx->PSSetShaderResources(0, 2, v);
    uniforms(&b, sizeof b);
    g_ctx->DrawInstanced(4, 1, 0, 0);
    quads_on();
}

// part: only there, and the rest stays as it was (needs g_ctx1); NULL: everywhere.
static void draw(ID3D11RenderTargetView *to, const DiriQuad *q, int32_t n, float lw, float lh, float scale, const float bg[4], int32_t pw, int32_t ph, const RECT *part, const DiriComposerBlurRegion *blur, int32_t blur_n) {
    if (n > PLAT_MAX_QUADS) n = PLAT_MAX_QUADS;
    float view[12] = {lw, lh, scale, g_img_size ? (float)PLAT_IMG_ATLAS / (float)g_img_size : 1};
    memcpy(g_view, view, sizeof view);
    g_drawing = blur;
    D3D11_MAPPED_SUBRESOURCE m;
    bool some = n > 0 && SUCCEEDED(g_ctx->Map(g_vbo, 0, D3D11_MAP_WRITE_DISCARD, 0, &m));
    if (some) {
        memcpy(m.pData, q, sizeof(DiriQuad) * (size_t)n);
        g_ctx->Unmap(g_vbo, 0);
        blur_pictures(blur, blur_n, q, n);
    }
    quads_on();
    target(to, pw, ph, part);
    if (part) g_ctx1->ClearView(to, bg, part, 1);
    else g_ctx->ClearRenderTargetView(to, bg);
    if (some) blur_walk(blur, blur_n, n, blur_span, blur_over);
}

extern "C" void gfx_frame(const DiriQuad *q, int32_t n, float lw, float lh, float scale, const float bg[4], int32_t pw, int32_t ph, const int32_t part[4]) {
    static int64_t frame, whole; // whole: the last one that could differ anywhere
    if (!g_chain) return;
    frame++;
    if (!part) whole = frame;
    if (g_ready && !g_slot) { // drawn from inside a message (a resize, a press): wait here, briefly
        LARGE_INTEGER f, a, b;
        QueryPerformanceFrequency(&f);
        QueryPerformanceCounter(&a);
        WaitForSingleObjectEx(g_ready, 50, FALSE);
        QueryPerformanceCounter(&b);
        g_plat_frame_wait_ms += (double)(b.QuadPart - a.QuadPart) * 1000.0 / (double)f.QuadPart;
        g_slot = true; // taken, or given up on as before
    }
    if (pw != g_w || ph != g_h) {
        g_ctx->OMSetRenderTargets(0, NULL, NULL);
        drop(g_rtv);
        g_chain->ResizeBuffers(0, (UINT)pw, (UINT)ph, DXGI_FORMAT_UNKNOWN, DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT);
        g_w = pw;
        g_h = ph;
        g_shown = 0;
    }
    if (!g_rtv) {
        ID3D11Texture2D *back = NULL;
        if (SUCCEEDED(g_chain->GetBuffer(0, __uuidof(ID3D11Texture2D), (void **)&back))) g_dev->CreateRenderTargetView(back, NULL, &g_rtv);
        drop(back);
        if (!g_rtv) { g_shown = 0; return; }
    }
    // The buffer holds the frame drawn BUFFERS presents ago. When only `part` has changed since,
    // only `part` is drawn: a spinner costs its own pixels, not the window's.
    RECT box = {};
    if (part) box = {part[0], part[1], part[0] + part[2], part[1] + part[3]};
    bool few = part && g_ctx1 && g_shown >= BUFFERS && frame - BUFFERS >= whole;
    draw(g_rtv, q, n, lw, lh, scale, bg, pw, ph, few ? &box : NULL, g_blur, g_blur_n);
    g_slot = false; // this Present spends it
    DXGI_PRESENT_PARAMETERS how = {};
    if (part && g_shown > 0) { how.DirtyRectsCount = 1; how.pDirtyRects = &box; } // the desktop is put together again only there
    HRESULT r = g_chain->Present1(1, 0, &how);
    g_shown = r != S_OK ? 0 : g_shown < BUFFERS ? g_shown + 1 : BUFFERS; // covered or failed: the buffers may not have moved on
    g_gfx_min_frame_ms = r == DXGI_STATUS_OCCLUDED ? 200 : 0;
    if (r == DXGI_ERROR_DEVICE_REMOVED || r == DXGI_ERROR_DEVICE_RESET) { // the driver was updated, or the card went away
        device_drop();
        if (device_make() && chain_make()) plat_gfx_lost();
    }
}

extern "C" bool gfx_read(const DiriQuad *q, int32_t n, float lw, float lh, float scale, const float bg[4], int32_t pw, int32_t ph, uint8_t *rgba) {
    if (g_dev_thread || !g_dev) return false;
    if (pw != g_off_w || ph != g_off_h) {
        drop(g_off); drop(g_off_read);
        D3D11_TEXTURE2D_DESC t = {};
        t.Width = (UINT)pw;
        t.Height = (UINT)ph;
        t.MipLevels = t.ArraySize = 1;
        t.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
        t.SampleDesc.Count = 1;
        t.BindFlags = D3D11_BIND_RENDER_TARGET;
        g_dev->CreateTexture2D(&t, NULL, &g_off);
        t.BindFlags = 0;
        t.Usage = D3D11_USAGE_STAGING;
        t.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
        g_dev->CreateTexture2D(&t, NULL, &g_off_read);
        g_off_w = pw;
        g_off_h = ph;
    }
    ID3D11RenderTargetView *rtv = NULL;
    if (!g_off || !g_off_read || FAILED(g_dev->CreateRenderTargetView(g_off, NULL, &rtv))) return false;
    draw(rtv, q, n, lw, lh, scale, bg, pw, ph, NULL, g_blur, g_blur_n);
    drop(rtv);
    g_ctx->CopyResource(g_off_read, g_off);
    D3D11_MAPPED_SUBRESOURCE m;
    if (FAILED(g_ctx->Map(g_off_read, 0, D3D11_MAP_READ, 0, &m))) return false;
    for (int32_t y = 0; y < ph; y++) memcpy(rgba + (size_t)y * (size_t)pw * 4, (uint8_t *)m.pData + (size_t)y * m.RowPitch, (size_t)pw * 4);
    g_ctx->Unmap(g_off_read, 0);
    return true;
}
