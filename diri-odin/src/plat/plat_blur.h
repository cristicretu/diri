// What the two blurs share (plat_gl.c, plat_d3d.cpp): which pictures a region needs, what its passes
// are told, and the order the window is drawn in. composer_blur_bridge.m is the Mac's.
//
// A region's quads are drawn again into `a`, a picture of one texel a point; that is halved into `h`,
// blurred along x into `tmp` and along y back into `h`. The window then draws its quads as ever, with
// the region laid over them at its place in the order. A region whose quads are the same as in the
// frame before keeps its pictures.
#ifndef DIRI_PLAT_BLUR_H
#define DIRI_PLAT_BLUR_H

#include "plat.h"
#include <math.h>
#include <string.h>

#define BLUR_RIM 2 // clear texels round a picture: reads past its edge find nothing

typedef struct { float u[6][4]; } BlurUniforms;
typedef struct { bool ok; uint64_t hash; int32_t w, h; } BlurSlot; // w, h: of `a`, even; `h` is half

static int32_t blur_from(const DiriComposerBlurRegion *r) { return r->veil > 0 ? r->veil_q0 : r->q0; }

// False: nothing to blur. w, h are rounded up, so dragging a window's edge makes few new pictures.
static bool blur_size(const DiriComposerBlurRegion *r, int32_t n, int32_t *w, int32_t *h) {
    if (blur_from(r) < 0 || r->q1 > n || r->q1 <= blur_from(r) || r->strip[2] < 2 || r->strip[3] < 2) return false;
    *w = ((int32_t)ceilf(r->strip[2]) + BLUR_RIM * 2 + 127) & ~127;
    *h = ((int32_t)ceilf(r->strip[3]) + BLUR_RIM * 2 + 63) & ~63;
    return *w <= 8192 && *h <= 8192;
}

// puts: how many times the atlases were written to.
static uint64_t blur_hash(const DiriComposerBlurRegion *r, const DiriQuad *q, uint64_t puts) {
    uint64_t h = 1469598103934665603ull ^ puts, v;
    const char *p = (const char *)(q + blur_from(r));
    for (size_t left = sizeof(DiriQuad) * (size_t)(r->q1 - blur_from(r)); left >= 8; left -= 8, p += 8) {
        memcpy(&v, p, 8);
        h = (h ^ v) * 0x9E3779B97F4A7C15ull;
        h ^= h >> 29;
    }
    float of[6] = {r->strip[0], r->strip[1], r->strip[2], r->strip[3], r->blur_scale, r->veil > 0 ? 1.0f : 0.0f};
    for (int i = 0; i < 6; i += 2) { memcpy(&v, of + i, 8); h = (h ^ v) * 0x9E3779B97F4A7C15ull; h ^= h >> 29; }
    return h;
}

// quad.shader's uniforms, for `a`.
static void blur_quads_view(const DiriComposerBlurRegion *r, const BlurSlot *s, float img_k, float u[12]) {
    float v[12] = {(float)s->w, (float)s->h, 1, img_k, 0, 0, 0, 0, r->strip[0] - BLUR_RIM, r->strip[1] - BLUR_RIM, 0, 0};
    memcpy(u, v, sizeof v);
}

static BlurUniforms blur_pass(void) { // covers its target whole
    BlurUniforms b;
    memset(&b, 0, sizeof b);
    b.u[0][0] = b.u[0][1] = b.u[1][2] = b.u[1][3] = 1;
    return b;
}
static BlurUniforms blur_down(const BlurSlot *s) {
    BlurUniforms b = blur_pass();
    b.u[2][0] = 1 / (float)s->w;
    b.u[2][1] = 1 / (float)s->h;
    return b;
}
// y: the second pass, which reads `tmp` (tw x th, at least as large as `h`).
static BlurUniforms blur_axis(const DiriComposerBlurRegion *r, const BlurSlot *s, bool y, int32_t tw, int32_t th) {
    BlurUniforms b = blur_pass();
    float hw = (float)(s->w / 2), hh = (float)(s->h / 2);
    b.u[2][y ? 1 : 0] = 1 / (y ? (float)th : hw);
    b.u[2][2] = r->blur_scale > 0.05f ? r->blur_scale : 1;
    b.u[2][3] = r->veil > 0 ? r->blur_scale * 0.5f : 0; // points to half-size texels
    b.u[3][0] = y ? hw / (float)tw : 1;
    b.u[3][1] = y ? hh / (float)th : 1;
    return b;
}
static BlurUniforms blur_comp(const DiriComposerBlurRegion *r, const BlurSlot *s, float lw, float lh) {
    BlurUniforms b = {{
        {lw, lh, r->sheet_radius, r->crossfade_h},
        {r->draw[0], r->draw[1], r->draw[2], r->draw[3]},
        {r->strip[0] - BLUR_RIM, r->strip[1] - BLUR_RIM, (float)s->w, (float)s->h},
        {r->sheet[0], r->sheet[1], r->sheet[2], r->sheet[3]},
        {r->stack_y0, r->box_y0, r->box_y1, r->top_strength},
        {r->bg_rgb[0], r->bg_rgb[1], r->bg_rgb[2], r->veil},
    }};
    return b;
}

// Draws the window's n quads in order, each region over the quads it blurs. cut: where the sharp
// page stops, as its blur comes in (from y, over a height; then the same at the top).
static void blur_walk(const DiriComposerBlurRegion *r, int32_t rn, int32_t n, void (*span)(int32_t from, int32_t to, const float cut[4]), void (*over)(int32_t i)) {
    static const float none[4] = {0, 0, 0, 0};
    int32_t at = 0;
    for (int32_t i = 0, j; i < rn; i = j) {
        float cut[4] = {0, 0, 0, 0};
        for (j = i; j < rn && r[j].q0 == r[i].q0 && r[j].q1 == r[i].q1; j++) { // a page's header and its composer
            bool top = r[j].top_strength > 0.001f;
            cut[top ? 2 : 0] = top ? r[j].draw[1] + r[j].draw[3] : r[j].draw[1];
            cut[top ? 3 : 1] = r[j].crossfade_h;
        }
        int32_t a = r[i].q0 < at ? at : r[i].q0 > n ? n : r[i].q0, b = r[i].q1 < a ? a : r[i].q1 > n ? n : r[i].q1;
        if (a > at) span(at, a, none);
        if (b > a) span(a, b, cut);
        for (int32_t k = i; k < j; k++) over(k);
        at = b;
    }
    if (n > at) span(at, n, none);
}

#endif
