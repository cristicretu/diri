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
#include "veil_vs.h" // from veil.shader: g_blur_vs, g_blur_ps
#include "veil_ps.h"

static ID3D11Device *g_dev;
static ID3D11DeviceContext *g_ctx;
static ID3D11DeviceContext1 *g_ctx1; // clears a part of the window; NULL: it is always drawn whole
static IDXGISwapChain2 *g_chain;
static ID3D11RenderTargetView *g_rtv;
static ID3D11Buffer *g_vbo, *g_cb;
static ID3D11Texture2D *g_tex[2], *g_off, *g_off_read;
static ID3D11ShaderResourceView *g_srv[2];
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
    g_img_size = size;
    g_ctx->PSSetShaderResources(0, 2, g_srv);
    return true;
}

// ── The blurred page under the names (veil.shader, plat.h) ───────────────────

struct Target { ID3D11Texture2D *t; ID3D11RenderTargetView *to; ID3D11ShaderResourceView *from; int32_t w, h; };
static struct { Target page, half; uint64_t key; } g_veil[PLAT_VEILS]; // page: one texel a point; half: blurred
static Target g_veil_tmp;
static ID3D11VertexShader *g_vs, *g_veil_vs; // the quads', the veil's
static ID3D11PixelShader *g_ps, *g_veil_ps;
static ID3D11InputLayout *g_lay;
static ID3D11BlendState *g_blend;
static ID3D11Buffer *g_veil_cb;
static bool g_veil_any;
struct VeilU { float rect[4], view[4], sheet[4], bg[4], step[4]; };

static void target_drop(Target *t) { drop(t->from); drop(t->to); drop(t->t); t->w = t->h = 0; }
static bool target(Target *t, int32_t w, int32_t h, DXGI_FORMAT f) {
    if (t->t && t->w == w && t->h == h) return true;
    target_drop(t);
    D3D11_TEXTURE2D_DESC d = {};
    d.Width = (UINT)w;
    d.Height = (UINT)h;
    d.MipLevels = d.ArraySize = 1;
    d.Format = f;
    d.SampleDesc.Count = 1;
    d.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET;
    if (FAILED(g_dev->CreateTexture2D(&d, NULL, &t->t)) || FAILED(g_dev->CreateRenderTargetView(t->t, NULL, &t->to)) || FAILED(g_dev->CreateShaderResourceView(t->t, NULL, &t->from))) {
        target_drop(t);
        return false;
    }
    t->w = w;
    t->h = h;
    return true;
}

static void veils_free(void) {
    for (int i = 0; i < PLAT_VEILS; i++) { target_drop(&g_veil[i].page); target_drop(&g_veil[i].half); g_veil[i].key = 0; }
    target_drop(&g_veil_tmp);
    g_veil_any = false;
}

static bool veils_init(void) {
    if (g_veil_cb) return true;
    if (!g_veil_vs && FAILED(g_dev->CreateVertexShader(g_blur_vs, sizeof g_blur_vs, NULL, &g_veil_vs))) return false;
    if (!g_veil_ps && FAILED(g_dev->CreatePixelShader(g_blur_ps, sizeof g_blur_ps, NULL, &g_veil_ps))) return false;
    D3D11_SAMPLER_DESC s = {};
    s.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
    s.AddressU = s.AddressV = s.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    s.MaxLOD = D3D11_FLOAT32_MAX;
    ID3D11SamplerState *ss = NULL;
    if (FAILED(g_dev->CreateSamplerState(&s, &ss))) return false;
    g_ctx->PSSetSamplers(2, 1, &ss);
    drop(ss);
    D3D11_BUFFER_DESC b = {};
    b.Usage = D3D11_USAGE_DYNAMIC;
    b.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    b.ByteWidth = sizeof(VeilU);
    b.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    if (FAILED(g_dev->CreateBuffer(&b, NULL, &g_veil_cb))) return false;
    g_ctx->VSSetConstantBuffers(1, 1, &g_veil_cb);
    g_ctx->PSSetConstantBuffers(1, 1, &g_veil_cb);
    return true;
}

static bool put(ID3D11Buffer *b, const void *p, size_t n) {
    D3D11_MAPPED_SUBRESOURCE m;
    if (FAILED(g_ctx->Map(b, 0, D3D11_MAP_WRITE_DISCARD, 0, &m))) return false;
    memcpy(m.pData, p, n);
    g_ctx->Unmap(b, 0);
    return true;
}

static void use_quads(void) {
    g_ctx->IASetInputLayout(g_lay);
    g_ctx->VSSetShader(g_vs, NULL, 0);
    g_ctx->PSSetShader(g_ps, NULL, 0);
}

static void use_veil(void) {
    g_ctx->IASetInputLayout(NULL); // its corners come from their number
    g_ctx->VSSetShader(g_veil_vs, NULL, 0);
    g_ctx->PSSetShader(g_veil_ps, NULL, 0);
}

static void aim(ID3D11RenderTargetView *to, float x, float y, float w, float h, int32_t tw, int32_t th) {
    D3D11_VIEWPORT v = {x, y, w, h, 0, 1};
    D3D11_RECT all = {0, 0, tw, th};
    g_ctx->OMSetRenderTargets(1, &to, NULL);
    g_ctx->RSSetViewports(1, &v);
    g_ctx->RSSetScissorRects(1, &all);
}

static void veil_pass(const Target *to, const Target *from, float mode, float dx, float dy, float sigma) {
    ID3D11ShaderResourceView *none = NULL;
    g_ctx->PSSetShaderResources(2, 1, &none); // it may be what is drawn into next
    aim(to->to, 0, 0, (float)to->w, (float)to->h, to->w, to->h);
    g_ctx->PSSetShaderResources(2, 1, &from->from);
    VeilU u = {{0, 0, 1, 1}, {1, 1, 0, mode}, {}, {}, {dx, dy, sigma, 0}};
    put(g_veil_cb, &u, sizeof u);
    g_ctx->Draw(4, 0);
}

// The page under each veil, blurred, unless it is the one there already. The quads are in g_vbo.
static bool veils_make(float lw, float lh) {
    if (!g_plat_veil_n) {
        if (g_veil_any) veils_free();
        return true;
    }
    if (!veils_init()) return false;
    g_veil_any = true;
    for (int32_t i = 0; i < g_plat_veil_n; i++) {
        const DiriComposerBlurRegion *r = &g_plat_veils[i].r;
        if (g_veil[i].key == g_plat_veils[i].key) continue;
        int32_t w = (int32_t)(r->strip[2] + 0.5f), h = (int32_t)(r->strip[3] + 0.5f), hw = (w + 1) / 2, hh = (h + 1) / 2;
        Target *page = &g_veil[i].page, *half = &g_veil[i].half;
        if (!target(page, w, h, DXGI_FORMAT_R8G8B8A8_UNORM) || !target(half, hw, hh, DXGI_FORMAT_R16G16B16A16_FLOAT) || !target(&g_veil_tmp, hw, hh, DXGI_FORMAT_R16G16B16A16_FLOAT)) return false;
        // The page at one texel a point, whatever the screen's scale.
        ID3D11ShaderResourceView *none = NULL;
        g_ctx->PSSetShaderResources(2, 1, &none);
        aim(page->to, -r->strip[0], -r->strip[1], lw, lh, w, h);
        const float clear[4] = {0, 0, 0, 0};
        g_ctx->ClearRenderTargetView(page->to, clear);
        float u[4] = {lw, lh, 1, g_img_size ? (float)PLAT_IMG_ATLAS / (float)g_img_size : 1};
        if (!put(g_cb, u, sizeof u)) return false;
        use_quads();
        g_ctx->DrawInstanced(4, (UINT)r->q0, 0, 0);
        use_veil();
        g_ctx->OMSetBlendState(NULL, NULL, 0xFFFFFFFF);
        float sigma = r->blur_scale * 0.5f; // points to half-size texels
        veil_pass(half, page, 0, 1.0f / (float)w, 1.0f / (float)h, 0);
        veil_pass(&g_veil_tmp, half, 1, 1.0f / (float)hw, 0, sigma);
        veil_pass(half, &g_veil_tmp, 1, 0, 1.0f / (float)hh, sigma);
        g_ctx->OMSetBlendState(g_blend, NULL, 0xFFFFFFFF);
        g_veil[i].key = g_plat_veils[i].key;
    }
    return true;
}

static void veil_lay(int32_t i, float lw, float lh) {
    const DiriComposerBlurRegion *r = &g_plat_veils[i].r;
    VeilU u = {{r->strip[0], r->strip[1], r->strip[2], r->strip[3]}, {lw, lh, r->sheet_radius, 2}, {r->sheet[0], r->sheet[1], r->sheet[2], r->sheet[3]},
        {r->bg_rgb[0], r->bg_rgb[1], r->bg_rgb[2], r->veil}, {}};
    use_veil();
    g_ctx->PSSetShaderResources(2, 1, &g_veil[i].half.from);
    put(g_veil_cb, &u, sizeof u);
    g_ctx->Draw(4, 0);
    use_quads();
}

static bool device_create(D3D_DRIVER_TYPE type, ID3D11Device **dev, ID3D11DeviceContext **ctx) {
    static const D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_0};
    return SUCCEEDED(D3D11CreateDevice(NULL, type, NULL, D3D11_CREATE_DEVICE_SINGLETHREADED, levels, 3, D3D11_SDK_VERSION, dev, NULL, ctx));
}

// The shaders, buffers, atlas and states of g_dev.
static bool device_setup(void) {

    ID3D11VertexShader *vs = NULL;
    ID3D11PixelShader *ps = NULL;
    ID3D11InputLayout *lay = NULL;
    D3D11_INPUT_ELEMENT_DESC in[7];
    for (UINT i = 0; i < 7; i++) in[i] = {"TEXCOORD", i, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, i * 16, D3D11_INPUT_PER_INSTANCE_DATA, 1};
    if (FAILED(g_dev->CreateVertexShader(g_vs_main, sizeof g_vs_main, NULL, &vs)) || FAILED(g_dev->CreatePixelShader(g_ps_main, sizeof g_ps_main, NULL, &ps)) ||
        FAILED(g_dev->CreateInputLayout(in, 7, g_vs_main, sizeof g_vs_main, &lay))) return false;

    D3D11_BUFFER_DESC b = {};
    b.Usage = D3D11_USAGE_DYNAMIC;
    b.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    b.ByteWidth = sizeof(DiriQuad) * PLAT_MAX_QUADS;
    b.BindFlags = D3D11_BIND_VERTEX_BUFFER;
    g_dev->CreateBuffer(&b, NULL, &g_vbo);
    b.ByteWidth = 16;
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
    g_ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
    g_ctx->IASetVertexBuffers(0, 1, &g_vbo, &stride, &off);
    g_vs = vs; g_ps = ps; g_lay = lay; g_blend = bs; // kept: the blur draws with others in between
    use_quads();
    g_ctx->VSSetConstantBuffers(0, 1, &g_cb);
    g_ctx->PSSetConstantBuffers(0, 1, &g_cb);
    g_ctx->PSSetShaderResources(0, 2, g_srv);
    g_ctx->OMSetBlendState(bs, NULL, 0xFFFFFFFF);
    g_ctx->RSSetState(rs);
    drop(rs);
    D3D11_FEATURE_DATA_D3D11_OPTIONS o = {};
    if (SUCCEEDED(g_dev->CheckFeatureSupport(D3D11_FEATURE_D3D11_OPTIONS, &o, sizeof o)) && o.ClearView) g_ctx->QueryInterface(__uuidof(ID3D11DeviceContext1), (void **)&g_ctx1);
    return true;
}

static void device_drop(void) {
    if (g_ctx) g_ctx->ClearState();
    veils_free();
    drop(g_veil_cb); drop(g_veil_vs); drop(g_veil_ps); drop(g_vs); drop(g_ps); drop(g_lay); drop(g_blend);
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
    if (device_setup()) return true;
    device_drop();
    return false;
}

// The driver takes most of a launch to make its device: 225 ms of a 330 ms launch on an RTX 2070
// (D3D12 is no faster, and WARP, Windows' software device, draws a 4K window too slowly to stand in).
// So it is made on its own thread from the top of main, while the app loads, the window is made and
// the first frame is laid out (win_run); nothing touches it until device_make has joined the thread.
static void draw(ID3D11RenderTargetView *to, const DiriQuad *q, int32_t n, float lw, float lh, float scale, const float bg[4], int32_t pw, int32_t ph, const RECT *part, bool warm = false);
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
        draw(v, &q, 1, 64, 64, 1, bg, 64, 64, NULL, true);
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
    for (int i = 0; i < PLAT_VEILS; i++) g_veil[i].key = 0;
    void *zero = px ? NULL : calloc((size_t)w * (size_t)h, tex ? 4 : 1);
    D3D11_BOX b = {(UINT)x, (UINT)y, 0, (UINT)(x + w), (UINT)(y + h), 1};
    g_ctx->UpdateSubresource(g_tex[tex], 0, &b, px ? px : zero, (UINT)(w * (tex ? 4 : 1)), 0);
    free(zero);
}

// part: only there, and the rest stays as it was (needs g_ctx1); NULL: everywhere.
static void draw(ID3D11RenderTargetView *to, const DiriQuad *q, int32_t n, float lw, float lh, float scale, const float bg[4], int32_t pw, int32_t ph, const RECT *part, bool warm) {
    if (n > PLAT_MAX_QUADS) n = PLAT_MAX_QUADS;
    if (n > 0 && !put(g_vbo, q, sizeof(DiriQuad) * (size_t)n)) return;
    int32_t veils = warm ? 0 : g_plat_veil_n;
    if (!warm && !veils_make(lw, lh)) { // the app dims the page from its next frame on
        g_plat_veils_fail = true;
        veils = g_plat_veil_n = 0;
        g_ctx->OMSetBlendState(g_blend, NULL, 0xFFFFFFFF);
        use_quads();
        diri_os_request_render();
    }
    aim(to, 0, 0, (float)pw, (float)ph, pw, ph);
    if (part) g_ctx->RSSetScissorRects(1, part);
    if (part) g_ctx1->ClearView(to, bg, part, 1);
    else g_ctx->ClearRenderTargetView(to, bg);
    if (n <= 0) return;
    float u[4] = {lw, lh, scale, g_img_size ? (float)PLAT_IMG_ATLAS / (float)g_img_size : 1};
    if (!put(g_cb, u, sizeof u)) return;
    int32_t from = 0;
    for (int32_t i = 0; i < veils; i++) {
        int32_t at = g_plat_veils[i].r.q0;
        if (at > from) g_ctx->DrawInstanced(4, (UINT)(at - from), 0, (UINT)from);
        veil_lay(i, lw, lh);
        if (at > from) from = at;
    }
    if (n > from) g_ctx->DrawInstanced(4, (UINT)(n - from), 0, (UINT)from);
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
    draw(g_rtv, q, n, lw, lh, scale, bg, pw, ph, few ? &box : NULL);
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
    draw(rtv, q, n, lw, lh, scale, bg, pw, ph, NULL);
    drop(rtv);
    g_ctx->CopyResource(g_off_read, g_off);
    D3D11_MAPPED_SUBRESOURCE m;
    if (FAILED(g_ctx->Map(g_off_read, 0, D3D11_MAP_READ, 0, &m))) return false;
    for (int32_t y = 0; y < ph; y++) memcpy(rgba + (size_t)y * (size_t)pw * 4, (uint8_t *)m.pData + (size_t)y * m.RowPitch, (size_t)pw * 4);
    g_ctx->Unmap(g_off_read, 0);
    return true;
}
