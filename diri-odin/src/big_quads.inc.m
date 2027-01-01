// Large quads, drawn only where they show (included by platform_macos.m).
//
// A window is a few window-sized layers under a lot of small ones: its ground, the sheet, the header, the
// composer's tray, each a material of its own under a skin. Painted in order, most of those pixels are
// shaded and then painted over. big_plan finds the large quads of a frame, and for each the parts no later
// solid quad hides; draw_quad_span draws those parts and nothing else of it. The inside of a plain solid
// rect goes through a pipeline that writes one colour without blending. Parts are cut on whole pixels, so
// every pixel ends up as it would have: big_quads_tests.odin holds the two ways of drawing to that.

#define BIG_MAX 48      // large quads in a frame; past that they are drawn the plain way
#define BIG_PIECES 24   // parts of one quad; a cover that would make more is left out
#define BIG_SHARE 64    // large = more than 1/64 of the target

typedef struct { int32_t x0, y0, x1, y1; } BigRect;
typedef struct {
    int32_t q, n;
    int32_t pso;
    bool flat;                // `inside` is one colour
    bool hides;               // `inside` is opaque: nothing under it shows
    bool hollow;              // `inside` is empty: only a border
    BigRect inside;
    BigRect piece[BIG_PIECES];
} BigQuad;

// Main thread only; nil until built. The kinds a large quad can be, each with the shader's other kinds left out.
enum { BIG_RECT, BIG_SHADOW, BIG_SURFACE, BIG_GEL, BIG_BAR, BIG_WELL, BIG_BLADES, BIG_SOLID, BIG_TINT, BIG_PSOS };
static const float BIG_KINDS[BIG_SOLID] = { 0, 2, 33, 34, 35, 36, 37 };
static id<MTLRenderPipelineState> g_big_pso[BIG_PSOS];
static id<MTLLibrary> g_big_lib = nil; // what a headless run builds them from
static MTLRenderPipelineDescriptor *g_big_desc = nil;
static bool g_big_off = false; // tests and benches: draw the plain way
static BigQuad g_big[BIG_MAX];
static int32_t g_big_n = 0;
static float g_big_sc = 1;

static inline BigRect big_and(BigRect a, BigRect b) {
    return (BigRect){ MAX(a.x0, b.x0), MAX(a.y0, b.y0), MIN(a.x1, b.x1), MIN(a.y1, b.y1) };
}
static inline bool big_none(BigRect r) { return r.x1 <= r.x0 || r.y1 <= r.y0; }
static inline int64_t big_area(BigRect r) { return big_none(r) ? 0 : (int64_t)(r.x1 - r.x0) * (r.y1 - r.y0); }

// Whole pixels touched by, or (inner) wholly within, a rect given in points.
static BigRect big_px(float x0, float y0, float x1, float y1, float sc, bool inner) {
    const float lim = 1e6f;
    x0 = fminf(fmaxf(x0 * sc, -lim), lim); y0 = fminf(fmaxf(y0 * sc, -lim), lim);
    x1 = fminf(fmaxf(x1 * sc, -lim), lim); y1 = fminf(fmaxf(y1 * sc, -lim), lim);
    return inner ? (BigRect){ (int32_t)ceilf(x0), (int32_t)ceilf(y0), (int32_t)floorf(x1), (int32_t)floorf(y1) }
                 : (BigRect){ (int32_t)floorf(x0), (int32_t)floorf(y0), (int32_t)ceilf(x1), (int32_t)ceilf(y1) };
}

// Takes `cut` out of the parts. False, and the parts as they were, when that makes too many.
static bool big_subtract(BigQuad *b, BigRect cut) {
    BigRect out[BIG_PIECES];
    int32_t n = 0;
    for (int32_t i = 0; i < b->n; i++) {
        BigRect p = b->piece[i], c = big_and(p, cut);
        if (big_none(c)) {
            if (n >= BIG_PIECES) return false;
            out[n++] = p;
            continue;
        }
        const BigRect left[4] = {
            { p.x0, p.y0, p.x1, c.y0 }, { p.x0, c.y1, p.x1, p.y1 },
            { p.x0, c.y0, c.x0, c.y1 }, { c.x1, c.y0, p.x1, c.y1 },
        };
        for (int k = 0; k < 4; k++) {
            if (big_none(left[k])) continue;
            if (n >= BIG_PIECES) return false;
            out[n++] = left[k];
        }
    }
    memcpy(b->piece, out, sizeof(BigRect) * (size_t)n);
    b->n = n;
    return true;
}

// Which quads of the frame are large, and what of each shows. Quads in [soft[i][0], soft[i][1]) fade into a
// blur (composer_blur_bridge.m), so they hide nothing.
static void big_plan(const DiriQuad *quads, int32_t count, NSUInteger W, NSUInteger H, float sc, const int32_t (*soft)[2], int32_t soft_n) {
    g_big_n = 0;
    g_big_sc = sc;
    if (g_big_off || !g_big_pso[0] || g_dissolve_n > 0) return;
    const BigRect win = { 0, 0, (int32_t)W, (int32_t)H };
    const float min_pt = (float)((double)W * (double)H / BIG_SHARE / ((double)sc * sc));
    for (int32_t i = 0; i < count; i++) {
        const DiriQuad *q = &quads[i];
        if (q->w * q->h < min_pt) continue;
        int32_t kind = (int32_t)lroundf(q->kind);
        if (fabsf(q->kind - (float)kind) > 0.001f || !(kind == 0 || kind == 2 || (kind >= 33 && kind <= 37))) continue;
        // As far as the vertex stage grows it (quad_vertex).
        float pad = kind == 0 ? 1.0f : kind == 2 ? q->shadow_blur * 2.5f + 2.0f : kind == 36 ? fmaxf(q->shadow_blur + 1.5f, 1.5f) : 1.5f;
        BigRect all = big_and(win, big_px(q->x - pad, q->y - pad, q->x + q->w + pad, q->y + q->h + pad, sc, false));
        BigRect inside = { 0, 0, 0, 0 };
        bool clipped = q->clip_w > 0 && q->clip_h > 0;
        if (clipped) all = big_and(all, big_px(q->clip_x, q->clip_y, q->clip_x + q->clip_w, q->clip_y + q->clip_h, sc, false));
        if (big_area(all) * BIG_SHARE < big_area(win)) continue;
        if (g_big_n >= BIG_MAX) { g_big_n = 0; return; }

        // The same all over but its edge: plain rects, and opaque: pinstripes, linen and bars, the coloured panel.
        int32_t mode = (int32_t)lroundf(q->u0);
        bool flat = kind == 0 && q->fade_size <= 0;
        bool opaque = q->a >= 1.0f && q->fade_size <= 0 && (kind == 0 || (kind == 33 && (mode == 0 || mode == 20 || mode == 21)) || (kind == 37 && mode == 0));
        for (int32_t s = 0; s < soft_n; s++) if (i >= soft[s][0] && i < soft[s][1]) flat = opaque = false;
        if (flat || opaque) {
            // A corner of radius r leaves the box inset by 0.293 r untouched; then the border and the soft edge.
            // The panel (kind 37) has no corners: there those fields are something else.
            float in = kind == 37 ? 1.0f : fmaxf(q->corner_radius, 0) * 0.3f + (kind == 33 && mode >= 20 ? 0 : fmaxf(q->border_width, 0)) + 1.5f;
            inside = big_and(all, big_px(q->x + in, q->y + in, q->x + q->w - in, q->y + q->h - in, sc, true));
            if (clipped) inside = big_and(inside, big_px(q->clip_x, q->clip_y, q->clip_x + q->clip_w, q->clip_y + q->clip_h, sc, true));
            if (big_area(inside) * BIG_SHARE < big_area(win)) flat = opaque = false;
        }
        if (opaque) for (int32_t k = 0; k < g_big_n; k++) (void)big_subtract(&g_big[k], inside);
        BigQuad *b = &g_big[g_big_n++];
        b->q = i;
        b->n = 1;
        b->piece[0] = all;
        b->inside = inside;
        b->hides = opaque;
        b->flat = flat;
        b->hollow = flat && q->a <= 0;
        b->pso = kind == 0 ? BIG_RECT : kind == 2 ? BIG_SHADOW : BIG_SURFACE + kind - 33;
    }
}

static void big_draw_part(id<MTLRenderCommandEncoder> enc, int32_t q, BigRect r) {
    const float cut[4] = { (float)r.x0 / g_big_sc, (float)r.y0 / g_big_sc, (float)r.x1 / g_big_sc, (float)r.y1 / g_big_sc };
    [enc setVertexBytes:cut length:sizeof cut atIndex:2];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:1 baseInstance:(NSUInteger)q];
}

static void big_draw(id<MTLRenderCommandEncoder> enc, const BigQuad *b) {
    BigQuad edge = *b;
    if (b->flat && big_subtract(&edge, b->inside) && !b->hollow) {
        [enc setRenderPipelineState:g_big_pso[b->hides ? BIG_SOLID : BIG_TINT]];
        for (int32_t i = 0; i < b->n; i++) {
            BigRect r = big_and(b->piece[i], b->inside);
            if (!big_none(r)) big_draw_part(enc, b->q, r);
        }
    }
    if (edge.n > 0) {
        [enc setRenderPipelineState:g_big_pso[b->pso]];
        for (int32_t i = 0; i < edge.n; i++) big_draw_part(enc, b->q, edge.piece[i]);
    }
    [enc setRenderPipelineState:g_pipeline];
}

static inline void draw_quads_plain(id<MTLRenderCommandEncoder> enc, int32_t from, int32_t to) {
    if (to <= from) return;
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
            vertexStart:0 vertexCount:4
          instanceCount:(NSUInteger)(to - from)
           baseInstance:(NSUInteger)from];
}

static void draw_quad_run(id<MTLRenderCommandEncoder> enc, int32_t from, int32_t to) {
    for (int32_t i = 0; i < g_big_n && from < to; i++) {
        const BigQuad *b = &g_big[i];
        if (b->q < from) continue;
        if (b->q >= to) break;
        draw_quads_plain(enc, from, b->q);
        big_draw(enc, b);
        from = b->q + 1;
    }
    draw_quads_plain(enc, from, to);
}

// What draw_quad_span needs while a send has turned into something (surprise_bridge.m).
typedef struct {
    const DiriSurFrame *sur;
    __unsafe_unretained id<MTLBuffer> buf;
    __unsafe_unretained id<MTLTexture> vtex;
    const DiriUniforms *u; // the pass's, as they are now
    bool drawn[2];
} QuadSpan;
static QuadSpan g_span;

// The layers that go in before quad `q`.
static void sur_layers(id<MTLRenderCommandEncoder> enc, int32_t q) {
    if (!g_span.sur) return;
    const int32_t at[2] = { g_span.sur->back, g_span.sur->note1 };
    for (int32_t i = 0; i < 2; i++) {
        if (g_span.drawn[i] || q < at[i]) continue;
        g_span.drawn[i] = true;
        diri_sur_draw_layer(enc, i);
        bind_quad_pipeline(enc, g_span.buf, g_span.u, g_span.vtex);
    }
}

// Quads [from, to) of the frame big_plan last looked at, in order. The composer and the message are left
// out while the surprise draws them.
static void draw_quad_span(id<MTLRenderCommandEncoder> enc, int32_t from, int32_t to) {
    const DiriSurFrame *s = g_span.sur;
    if (!s) { draw_quad_run(enc, from, to); return; }
    const int32_t mark[] = { s->back, s->box0, s->box1, s->note0, s->note1 };
    while (from < to) {
        sur_layers(enc, from);
        int32_t next = to;
        for (size_t i = 0; i < sizeof mark / sizeof mark[0]; i++) if (mark[i] > from && mark[i] < next) next = mark[i];
        bool out = (from >= s->box0 && from < s->box1) || (from >= s->note0 && from < s->note1);
        if (!out) draw_quad_run(enc, from, next);
        from = next;
    }
}

// Off the main thread at launch; the first frames are drawn the plain way if it isn't done by then.
static void big_prepare(id<MTLDevice> dev, id<MTLLibrary> lib, MTLRenderPipelineDescriptor *main, bool now) {
    MTLRenderPipelineDescriptor *descs[BIG_PSOS];
    id<MTLRenderPipelineState> psos[BIG_PSOS] = { nil };
    for (int i = 0; i < BIG_PSOS; i++) {
        MTLRenderPipelineDescriptor *d = [main copy];
        if (i < BIG_SOLID) {
            MTLFunctionConstantValues *only = [[MTLFunctionConstantValues alloc] init];
            [only setConstantValue:&BIG_KINDS[i] type:MTLDataTypeFloat atIndex:0];
            d.vertexFunction = [lib newFunctionWithName:@"diri_vs_cut"];
            d.fragmentFunction = [lib newFunctionWithName:@"diri_fs" constantValues:only error:nil];
        } else {
            d.vertexFunction = [lib newFunctionWithName:@"diri_vs_solid"];
            d.fragmentFunction = [lib newFunctionWithName:@"diri_fs_solid"];
            d.colorAttachments[0].blendingEnabled = i == BIG_TINT;
        }
        if (!d.vertexFunction || !d.fragmentFunction) return;
        descs[i] = d;
    }
    (void)diri_metal_build_cached_psos(dev, "pso-big", DIRI_SHADER_METALLIB, DIRI_SHADER_METALLIB_LEN, descs, psos, BIG_PSOS);
    for (int i = 0; i < BIG_PSOS; i++) if (!psos[i]) return;
    __strong id<MTLRenderPipelineState> *held = (__strong id<MTLRenderPipelineState> *)calloc(BIG_PSOS, sizeof(id));
    for (int i = 0; i < BIG_PSOS; i++) held[i] = psos[i];
    void (^hand)(void) = ^{
        for (int i = BIG_PSOS - 1; i >= 0; i--) { g_big_pso[i] = held[i]; held[i] = nil; } // [0] last: big_plan looks at it
        free(held);
    };
    if (now) hand(); else dispatch_async(dispatch_get_main_queue(), hand);
}

void diri_os_headless_big_quads(bool on) { g_big_off = !on; }
int32_t diri_os_headless_big_count(void) { return g_big_n; }
