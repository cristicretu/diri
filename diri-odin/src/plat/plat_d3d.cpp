// The Windows window's pixels: Direct3D 11, one instanced draw a frame. Without a graphics driver
// (a virtual machine, a remote session) Windows draws it in software.

#include "win_io.h"
#include "plat.h"

#include <d3d11_1.h>
#include <dxgi1_3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "quad_vs.h" // build_windows.ps1 makes them from quad.shader: g_vs_main, g_ps_main
#include "quad_ps.h"

struct D3DDevice {
    ID3D11Device *dev;
    ID3D11DeviceContext *ctx;
    ID3D11DeviceContext1 *ctx1; // clears a part of the window; NULL: it is always drawn whole
    ID3D11Buffer *vbo, *cb;
    ID3D11Texture2D *tex[2], *off, *off_read;
    ID3D11ShaderResourceView *srv[2];
    int32_t off_w, off_h, img_size;
    bool warp;
};

static D3DDevice g_d;  // active device (main thread only)
static D3DDevice g_hw; // background hardware device (owned by g_hw_thread until joined)
static bool g_hw_built;
static HANDLE g_hw_thread; // making the hardware device in parallel with launch (diri_os_warm_gfx)
static IDXGISwapChain2 *g_chain;
static ID3D11RenderTargetView *g_rtv;
static HWND g_hwnd;
static int32_t g_w, g_h;
static int32_t g_shown; // frames on their way to the screen since the buffers were made, at most BUFFERS
#define BUFFERS 2
static HANDLE g_ready;
static bool g_slot; // g_ready was taken for the next Present: the swap chain has room for one frame
static bool g_promoted_frame; // next Present is the first on the newly promoted hardware swap chain
static bool g_had_images;     // an image/emoji texture was used on temporary WARP before hardware took over
static uint8_t *g_stage;      // CPU shadow of tex[0] before hardware takes over (prelayout + temporary WARP)
extern "C" { double g_gfx_min_frame_ms; } // a hidden window's frames aren't held back by the screen
extern "C" double g_plat_frame_wait_ms;    // plat_common.c: how long this frame waited for the screen

template <class T> static void drop(T *&p) { if (p) { p->Release(); p = NULL; } }

static bool texture(D3DDevice *d, int i, UINT size, ID3D11Texture2D **t, ID3D11ShaderResourceView **v) {
    D3D11_TEXTURE2D_DESC desc = {};
    desc.Width = desc.Height = size;
    desc.MipLevels = desc.ArraySize = 1;
    desc.Format = i ? DXGI_FORMAT_R8G8B8A8_UNORM : DXGI_FORMAT_R8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    if (FAILED(d->dev->CreateTexture2D(&desc, NULL, t))) return false;
    if (SUCCEEDED(d->dev->CreateShaderResourceView(*t, NULL, v))) return true;
    drop(*t);
    return false;
}

extern "C" bool gfx_images(int32_t size) {
    ID3D11Texture2D *t = NULL;
    ID3D11ShaderResourceView *v = NULL;
    if (!g_d.dev || !texture(&g_d, 1, (UINT)size, &t, &v)) return false;
    if (g_d.tex[1]) g_d.ctx->CopySubresourceRegion(t, 0, 0, 0, 0, g_d.tex[1], 0, NULL);
    drop(g_d.tex[1]); drop(g_d.srv[1]);
    g_d.tex[1] = t;
    g_d.srv[1] = v;
    g_d.img_size = size;
    g_d.ctx->PSSetShaderResources(0, 2, g_d.srv);
    if (g_hw_thread) g_had_images = true;
    return true;
}

static bool device_create(D3D_DRIVER_TYPE type, ID3D11Device **dev, ID3D11DeviceContext **ctx) {
    static const D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_0};
    return SUCCEEDED(D3D11CreateDevice(NULL, type, NULL, D3D11_CREATE_DEVICE_SINGLETHREADED, levels, 3, D3D11_SDK_VERSION, dev, NULL, ctx));
}

// The shaders, buffers, atlas and states of d->dev.
static bool device_setup(D3DDevice *d) {
    ID3D11VertexShader *vs = NULL;
    ID3D11PixelShader *ps = NULL;
    ID3D11InputLayout *lay = NULL;
    D3D11_INPUT_ELEMENT_DESC in[7];
    for (UINT i = 0; i < 7; i++) in[i] = {"TEXCOORD", i, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, i * 16, D3D11_INPUT_PER_INSTANCE_DATA, 1};
    if (FAILED(d->dev->CreateVertexShader(g_vs_main, sizeof g_vs_main, NULL, &vs)) || FAILED(d->dev->CreatePixelShader(g_ps_main, sizeof g_ps_main, NULL, &ps)) ||
        FAILED(d->dev->CreateInputLayout(in, 7, g_vs_main, sizeof g_vs_main, &lay))) {
        drop(vs); drop(ps); drop(lay);
        return false;
    }

    D3D11_BUFFER_DESC b = {};
    b.Usage = D3D11_USAGE_DYNAMIC;
    b.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    b.ByteWidth = sizeof(DiriQuad) * PLAT_MAX_QUADS;
    b.BindFlags = D3D11_BIND_VERTEX_BUFFER;
    d->dev->CreateBuffer(&b, NULL, &d->vbo);
    b.ByteWidth = 16;
    b.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    d->dev->CreateBuffer(&b, NULL, &d->cb);

    if (!d->vbo || !d->cb || !texture(d, 0, PLAT_ATLAS, &d->tex[0], &d->srv[0])) {
        drop(vs); drop(ps); drop(lay);
        return false; // the images' texture comes with the first image
    }
    for (int i = 0; i < 2; i++) {
        D3D11_SAMPLER_DESC s = {};
        s.Filter = i ? D3D11_FILTER_MIN_MAG_MIP_LINEAR : D3D11_FILTER_MIN_MAG_MIP_POINT;
        s.AddressU = s.AddressV = s.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
        s.MaxLOD = D3D11_FLOAT32_MAX;
        ID3D11SamplerState *ss = NULL;
        d->dev->CreateSamplerState(&s, &ss);
        d->ctx->PSSetSamplers((UINT)i, 1, &ss);
        drop(ss);
    }

    D3D11_BLEND_DESC bl = {};
    bl.RenderTarget[0] = {TRUE, D3D11_BLEND_ONE, D3D11_BLEND_INV_SRC_ALPHA, D3D11_BLEND_OP_ADD, D3D11_BLEND_ONE, D3D11_BLEND_INV_SRC_ALPHA, D3D11_BLEND_OP_ADD, D3D11_COLOR_WRITE_ENABLE_ALL};
    ID3D11BlendState *bs = NULL;
    d->dev->CreateBlendState(&bl, &bs);
    D3D11_RASTERIZER_DESC rd = {};
    rd.FillMode = D3D11_FILL_SOLID;
    rd.CullMode = D3D11_CULL_NONE;
    rd.DepthClipEnable = TRUE;
    rd.ScissorEnable = TRUE;
    ID3D11RasterizerState *rs = NULL;
    d->dev->CreateRasterizerState(&rd, &rs);

    UINT stride = sizeof(DiriQuad), off = 0;
    d->ctx->IASetInputLayout(lay);
    d->ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
    d->ctx->IASetVertexBuffers(0, 1, &d->vbo, &stride, &off);
    d->ctx->VSSetShader(vs, NULL, 0);
    d->ctx->PSSetShader(ps, NULL, 0);
    d->ctx->VSSetConstantBuffers(0, 1, &d->cb);
    d->ctx->PSSetConstantBuffers(0, 1, &d->cb);
    d->ctx->PSSetShaderResources(0, 2, d->srv);
    d->ctx->OMSetBlendState(bs, NULL, 0xFFFFFFFF);
    d->ctx->RSSetState(rs);
    drop(vs); drop(ps); drop(lay); drop(bs); drop(rs);
    D3D11_FEATURE_DATA_D3D11_OPTIONS o = {};
    if (SUCCEEDED(d->dev->CheckFeatureSupport(D3D11_FEATURE_D3D11_OPTIONS, &o, sizeof o)) && o.ClearView)
        d->ctx->QueryInterface(__uuidof(ID3D11DeviceContext1), (void **)&d->ctx1);
    return true;
}

static void swap_drop(void) {
    if (g_d.ctx) g_d.ctx->OMSetRenderTargets(0, NULL, NULL);
    drop(g_rtv);
    drop(g_chain);
    if (g_ready) { CloseHandle(g_ready); g_ready = NULL; }
    g_slot = false;
    g_w = g_h = g_shown = 0;
}

static void device_drop(D3DDevice *d) {
    if (d->ctx) {
        d->ctx->ClearState();
        d->ctx->Flush(); // ensures any released flip-model swap chain detaches from g_hwnd before another attaches
    }
    drop(d->vbo); drop(d->cb); drop(d->off); drop(d->off_read);
    for (int i = 0; i < 2; i++) { drop(d->tex[i]); drop(d->srv[i]); }
    drop(d->ctx1); drop(d->ctx); drop(d->dev);
    d->off_w = d->off_h = d->img_size = 0;
    d->warp = false;
}

static bool device_build_kind(D3DDevice *d, D3D_DRIVER_TYPE type) {
    if (!device_create(type, &d->dev, &d->ctx)) return false;
    d->warp = type == D3D_DRIVER_TYPE_WARP;
    if (device_setup(d)) return true;
    device_drop(d);
    return false;
}

// The graphics card's device, or Windows' software one (WARP) without a driver.
static bool device_build_any(D3DDevice *d) {
    return device_build_kind(d, D3D_DRIVER_TYPE_HARDWARE) || device_build_kind(d, D3D_DRIVER_TYPE_WARP);
}

// The driver takes most of a launch to make its hardware device (~225 ms on an RTX 2070).
// So hardware creation runs on its own thread from the top of main (alongside DirectWrite).
// If it isn't ready when the window wants Frame 0, a fast WARP device (~15 ms) opens and paints
// the window immediately; once hardware finishes in the background, gfx_promote() swaps it in
// and uploads the shadow coverage atlas with no visible break.
static void draw(D3DDevice *d, ID3D11RenderTargetView *to, const DiriQuad *q, int32_t n, float lw, float lh, float scale, const float bg[4], int32_t pw, int32_t ph, const RECT *part);
// One small draw off screen: the driver finishes the pipeline (its shaders) here, not in the first frame.
static void device_warm(D3DDevice *d) {
    D3D11_TEXTURE2D_DESC desc = {};
    desc.Width = desc.Height = 64;
    desc.MipLevels = desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.BindFlags = D3D11_BIND_RENDER_TARGET;
    ID3D11Texture2D *t = NULL;
    ID3D11RenderTargetView *v = NULL;
    if (SUCCEEDED(d->dev->CreateTexture2D(&desc, NULL, &t)) && SUCCEEDED(d->dev->CreateRenderTargetView(t, NULL, &v))) {
        DiriQuad q = {};
        float *f = (float *)&q, bg[4] = {0, 0, 0, 1};
        f[2] = f[3] = 32; // a size, so pixels are drawn
        draw(d, v, &q, 1, 64, 64, 1, bg, 64, 64, NULL);
        d->ctx->OMSetRenderTargets(0, NULL, NULL);
        d->ctx->Flush();
    }
    drop(v); drop(t);
}
static DWORD WINAPI hw_thread(void *) {
    g_hw_built = device_build_kind(&g_hw, D3D_DRIVER_TYPE_HARDWARE);
    if (g_hw_built) device_warm(&g_hw);
    win_wake();
    return 0;
}
extern "C" void diri_os_warm_gfx(void) {
    txt_warm(); // DirectWrite + UI font faces warm in parallel with app_init and hardware D3D11
    if (!g_d.dev && !g_hw_thread) g_hw_thread = CreateThread(NULL, 0, hw_thread, NULL, 0, NULL);
}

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
    bool ok = SUCCEEDED(g_d.dev->QueryInterface(__uuidof(IDXGIDevice), (void **)&d)) && SUCCEEDED(d->GetAdapter(&a)) && SUCCEEDED(a->GetParent(__uuidof(IDXGIFactory2), (void **)&f)) &&
        SUCCEEDED(f->CreateSwapChainForHwnd(g_d.dev, g_hwnd, &s, NULL, NULL, &c)) && SUCCEEDED(c->QueryInterface(__uuidof(IDXGISwapChain2), (void **)&g_chain));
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

extern "C" bool gfx_init(void) {
    txt_warm();
    if (g_d.dev) return true;
    bool ok = false;
    if (g_hw_thread) {
        if (WaitForSingleObject(g_hw_thread, 0) == WAIT_OBJECT_0) {
            CloseHandle(g_hw_thread);
            g_hw_thread = NULL;
            if (g_hw_built) {
                g_d = g_hw;
                g_hw = {};
                ok = true;
            } else {
                ok = device_build_kind(&g_d, D3D_DRIVER_TYPE_WARP);
            }
        } else {
            // Hardware is still initializing: open on WARP now and keep g_stage as a shadow for gfx_promote.
            ok = device_build_kind(&g_d, D3D_DRIVER_TYPE_WARP);
            if (!ok) {
                WaitForSingleObject(g_hw_thread, INFINITE);
                CloseHandle(g_hw_thread);
                g_hw_thread = NULL;
                if (g_hw_built) { g_d = g_hw; g_hw = {}; ok = true; }
            }
        }
    } else {
        ok = device_build_any(&g_d);
    }
    if (g_stage) {
        if (ok) g_d.ctx->UpdateSubresource(g_d.tex[0], 0, NULL, g_stage, PLAT_ATLAS, 0);
        if (!g_hw_thread) { free(g_stage); g_stage = NULL; }
    }
    return ok;
}

// Non-blocking: when the background hardware device is ready, swaps it in for temporary WARP.
// Returns true when the swap chain was replaced and needs a fresh frame presented.
extern "C" bool gfx_promote(void) {
    if (!g_hw_thread || WaitForSingleObject(g_hw_thread, 0) != WAIT_OBJECT_0) return false;
    CloseHandle(g_hw_thread);
    g_hw_thread = NULL;
    if (!g_hw_built || !g_d.warp || !g_hwnd) {
        if (g_hw_built) device_drop(&g_hw);
        free(g_stage);
        g_stage = NULL;
        g_had_images = false;
        return false;
    }
    swap_drop();
    device_drop(&g_d);
    g_d = g_hw;
    g_hw = {};
    if (g_stage) {
        g_d.ctx->UpdateSubresource(g_d.tex[0], 0, NULL, g_stage, PLAT_ATLAS, 0);
        free(g_stage);
        g_stage = NULL;
    }
    bool lost_images = g_had_images;
    g_had_images = false;
    if (!chain_make()) {
        swap_drop();
        device_drop(&g_d);
        if (device_build_kind(&g_d, D3D_DRIVER_TYPE_WARP) && chain_make()) plat_gfx_lost();
        g_promoted_frame = true;
        return true;
    }
    if (lost_images) plat_gfx_lost();
    g_promoted_frame = true;
    return true;
}

extern "C" bool gfx_staged(void) { return g_stage != NULL; }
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
    if (tex == 0 && (!g_d.dev || g_hw_thread)) {
        if (x >= 0 && y >= 0 && w > 0 && h > 0 && x + w <= PLAT_ATLAS && y + h <= PLAT_ATLAS) {
            if (!g_stage) g_stage = (uint8_t *)calloc((size_t)PLAT_ATLAS * PLAT_ATLAS, 1);
            if (g_stage) {
                for (int32_t r = 0; r < h; r++) {
                    uint8_t *to = g_stage + (size_t)(y + r) * PLAT_ATLAS + x;
                    if (px) memcpy(to, (const uint8_t *)px + (size_t)r * w, (size_t)w); else memset(to, 0, (size_t)w);
                }
            }
        }
        if (!g_d.dev) return;
    }
    if (!g_d.ctx || !g_d.tex[tex]) return;
    void *zero = px ? NULL : calloc((size_t)w * (size_t)h, tex ? 4 : 1);
    D3D11_BOX b = {(UINT)x, (UINT)y, 0, (UINT)(x + w), (UINT)(y + h), 1};
    g_d.ctx->UpdateSubresource(g_d.tex[tex], 0, &b, px ? px : zero, (UINT)(w * (tex ? 4 : 1)), 0);
    free(zero);
}

// part: only there, and the rest stays as it was (needs d->ctx1); NULL: everywhere.
static void draw(D3DDevice *d, ID3D11RenderTargetView *to, const DiriQuad *q, int32_t n, float lw, float lh, float scale, const float bg[4], int32_t pw, int32_t ph, const RECT *part) {
    D3D11_VIEWPORT v = {0, 0, (float)pw, (float)ph, 0, 1};
    d->ctx->OMSetRenderTargets(1, &to, NULL);
    d->ctx->RSSetViewports(1, &v);
    D3D11_RECT all = {0, 0, pw, ph};
    d->ctx->RSSetScissorRects(1, part ? part : &all);
    if (part) d->ctx1->ClearView(to, bg, part, 1);
    else d->ctx->ClearRenderTargetView(to, bg);
    if (n <= 0) return;
    if (n > PLAT_MAX_QUADS) n = PLAT_MAX_QUADS;
    D3D11_MAPPED_SUBRESOURCE m;
    if (FAILED(d->ctx->Map(d->cb, 0, D3D11_MAP_WRITE_DISCARD, 0, &m))) return;
    float u[4] = {lw, lh, scale, d->img_size ? (float)PLAT_IMG_ATLAS / (float)d->img_size : 1};
    memcpy(m.pData, u, sizeof u);
    d->ctx->Unmap(d->cb, 0);
    if (FAILED(d->ctx->Map(d->vbo, 0, D3D11_MAP_WRITE_DISCARD, 0, &m))) return;
    memcpy(m.pData, q, sizeof(DiriQuad) * (size_t)n);
    d->ctx->Unmap(d->vbo, 0);
    d->ctx->DrawInstanced(4, (UINT)n, 0, 0);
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
        g_d.ctx->OMSetRenderTargets(0, NULL, NULL);
        drop(g_rtv);
        g_chain->ResizeBuffers(0, (UINT)pw, (UINT)ph, DXGI_FORMAT_UNKNOWN, DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT);
        g_w = pw;
        g_h = ph;
        g_shown = 0;
    }
    if (!g_rtv) {
        ID3D11Texture2D *back = NULL;
        if (SUCCEEDED(g_chain->GetBuffer(0, __uuidof(ID3D11Texture2D), (void **)&back))) g_d.dev->CreateRenderTargetView(back, NULL, &g_rtv);
        drop(back);
        if (!g_rtv) { g_shown = 0; return; }
    }
    // The buffer holds the frame drawn BUFFERS presents ago. When only `part` has changed since,
    // only `part` is drawn: a spinner costs its own pixels, not the window's.
    RECT box = {};
    if (part) box = {part[0], part[1], part[0] + part[2], part[1] + part[3]};
    bool few = part && g_d.ctx1 && g_shown >= BUFFERS && frame - BUFFERS >= whole;
    draw(&g_d, g_rtv, q, n, lw, lh, scale, bg, pw, ph, few ? &box : NULL);
    g_slot = false; // this Present spends it
    DXGI_PRESENT_PARAMETERS how = {};
    if (part && g_shown > 0) { how.DirtyRectsCount = 1; how.pDirtyRects = &box; } // the desktop is put together again only there
    // Frame 0 (hidden window before ShowWindow) and the one-time hardware handoff skip vblank wait.
    UINT sync = !IsWindowVisible(g_hwnd) || g_promoted_frame ? 0 : 1;
    g_promoted_frame = false;
    HRESULT r = g_chain->Present1(sync, 0, &how);
    g_shown = r != S_OK ? 0 : g_shown < BUFFERS ? g_shown + 1 : BUFFERS; // covered or failed: the buffers may not have moved on
    g_gfx_min_frame_ms = r == DXGI_STATUS_OCCLUDED ? 200 : 0;
    if (r == DXGI_ERROR_DEVICE_REMOVED || r == DXGI_ERROR_DEVICE_RESET) { // the driver was updated, or the card went away
        swap_drop();
        device_drop(&g_d);
        if (device_build_any(&g_d) && chain_make()) plat_gfx_lost();
    }
}

extern "C" bool gfx_read(const DiriQuad *q, int32_t n, float lw, float lh, float scale, const float bg[4], int32_t pw, int32_t ph, uint8_t *rgba) {
    if (!g_d.dev) return false;
    if (pw != g_d.off_w || ph != g_d.off_h) {
        drop(g_d.off); drop(g_d.off_read);
        D3D11_TEXTURE2D_DESC t = {};
        t.Width = (UINT)pw;
        t.Height = (UINT)ph;
        t.MipLevels = t.ArraySize = 1;
        t.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
        t.SampleDesc.Count = 1;
        t.BindFlags = D3D11_BIND_RENDER_TARGET;
        g_d.dev->CreateTexture2D(&t, NULL, &g_d.off);
        t.BindFlags = 0;
        t.Usage = D3D11_USAGE_STAGING;
        t.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
        g_d.dev->CreateTexture2D(&t, NULL, &g_d.off_read);
        g_d.off_w = pw;
        g_d.off_h = ph;
    }
    ID3D11RenderTargetView *rtv = NULL;
    if (!g_d.off || !g_d.off_read || FAILED(g_d.dev->CreateRenderTargetView(g_d.off, NULL, &rtv))) return false;
    draw(&g_d, rtv, q, n, lw, lh, scale, bg, pw, ph, NULL);
    drop(rtv);
    g_d.ctx->CopyResource(g_d.off_read, g_d.off);
    D3D11_MAPPED_SUBRESOURCE m;
    if (FAILED(g_d.ctx->Map(g_d.off_read, 0, D3D11_MAP_READ, 0, &m))) return false;
    for (int32_t y = 0; y < ph; y++) memcpy(rgba + (size_t)y * (size_t)pw * 4, (uint8_t *)m.pData + (size_t)y * m.RowPitch, (size_t)pw * 4);
    g_d.ctx->Unmap(g_d.off_read, 0);
    return true;
}
