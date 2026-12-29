// Tooltips and hover cards over a web page (over_pages.odin): each gets a small Metal layer above the
// page's view. Drawn in the window's own command buffer, only when its pixels would differ, and gone
// when nothing is on it. A bare layer, not a view: the page under it keeps the pointer.

#define OVER_PAGES_MAX 2

typedef struct {
    CAMetalLayer *layer;
    uint64_t look; // what it shows, hashed; 0 = nothing yet
} OverPage;

static OverPage g_over_page[OVER_PAGES_MAX];
static float g_over_rects[OVER_PAGES_MAX][4];
static int32_t g_over_spans[OVER_PAGES_MAX][2];
static int32_t g_over_n = 0;

// For the frame being built: where each one is (logical units) and its quads in the frame's buffer.
void diri_os_over_pages_set(const float *rects, const int32_t *spans, int32_t n) {
    g_over_n = n < 0 ? 0 : (n > OVER_PAGES_MAX ? OVER_PAGES_MAX : n);
    if (g_over_n == 0) return;
    memcpy(g_over_rects, rects, sizeof(float) * 4 * (size_t)g_over_n);
    memcpy(g_over_spans, spans, sizeof(int32_t) * 2 * (size_t)g_over_n);
}

static uint64_t over_hash(uint64_t h, const void *p, size_t bytes) {
    const uint32_t *w = p;
    for (size_t i = 0; i < bytes / 4; i++) h = (h ^ w[i]) * 0x100000001b3ULL;
    return h;
}

// Quads [from, to) into `target`, whose top-left is at `origin` in the window.
static void over_encode(id<MTLCommandBuffer> cb, id<MTLTexture> target, id<MTLBuffer> quad_buf, int32_t from, int32_t to, float ox, float oy, float sc) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    DiriUniforms u = diri_uniforms((float)target.width / sc, (float)target.height / sc, sc);
    u.dissolve_n = 0; // those are rows of the window, by index
    u.origin[0] = ox;
    u.origin[1] = oy;
    bind_quad_pipeline(enc, quad_buf, &u, nil);
    draw_quads_plain(enc, from, to);
    [enc endEncoding];
}

// Encodes what changed into `cb`; over_pages_present, once `cb` is committed, shows it. One transaction
// spans both, so a layer that moved never shows its old picture in the new place.
static int over_pages_encode(NSView *view, id<MTLCommandBuffer> cb, id<MTLBuffer> quad_buf, float base_sc, float sc, id<CAMetalDrawable> __strong out[OVER_PAGES_MAX]) {
    int made = 0;
    const DiriQuad *quads = (const DiriQuad *)[quad_buf contents];
    CGFloat vw = view.bounds.size.width * base_sc, vh = view.bounds.size.height * base_sc;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (int i = 0; i < OVER_PAGES_MAX; i++) {
        OverPage *o = &g_over_page[i];
        // On whole pixels, inside the window.
        CGFloat x0 = 0, y0 = 0, x1 = 0, y1 = 0;
        if (i < g_over_n) {
            const float *r = g_over_rects[i];
            x0 = fmax(0, floor(r[0] * sc));
            y0 = fmax(0, floor(r[1] * sc));
            x1 = fmin(vw, ceil((r[0] + r[2]) * sc));
            y1 = fmin(vh, ceil((r[1] + r[3]) * sc));
        }
        CGFloat w = floor(x1 - x0), h = floor(y1 - y0);
        if (w < 1 || h < 1) {
            [o->layer removeFromSuperlayer];
            o->layer = nil;
            o->look = 0;
            continue;
        }
        int32_t from = g_over_spans[i][0], to = g_over_spans[i][1];
        float at[6] = {(float)x0, (float)y0, (float)w, (float)h, sc, base_sc};
        uint32_t gens[2] = {g_atlas_gen, (uint32_t)g_img_gen};
        uint64_t look = over_hash(0xcbf29ce484222325ULL, at, sizeof(at));
        look = over_hash(look, gens, sizeof(gens));
        look = over_hash(look, quads + from, sizeof(DiriQuad) * (size_t)(to - from)) | 1;
        if (o->layer && look == o->look) continue;
        if (!o->layer) {
            CAMetalLayer *l = [CAMetalLayer layer];
            l.device = g_device;
            l.pixelFormat = MTLPixelFormatBGRA8Unorm;
            l.opaque = NO;
            l.framebufferOnly = YES;
            l.maximumDrawableCount = 2;
            l.presentsWithTransaction = YES;
            l.anchorPoint = CGPointMake(0, 0);
            l.zPosition = 100 + i; // above the pages and the working marks
            [view.layer addSublayer:l];
            o->layer = l;
        }
        CAMetalLayer *l = o->layer;
        l.contentsScale = base_sc;
        l.drawableSize = CGSizeMake(w, h);
        l.bounds = CGRectMake(0, 0, w / base_sc, h / base_sc);
        l.position = CGPointMake(x0 / base_sc, y0 / base_sc);
        id<CAMetalDrawable> d = [l nextDrawable];
        if (!d) {
            o->look = 0; // the next frame tries again
            continue;
        }
        over_encode(cb, d.texture, quad_buf, from, to, (float)x0 / sc, (float)y0 / sc, sc);
        o->look = look;
        out[made++] = d;
    }
    return made;
}

static void over_pages_present(id<MTLCommandBuffer> cb, id<CAMetalDrawable> __strong *made, int n) {
    if (n > 0) [cb waitUntilScheduled];
    for (int i = 0; i < n; i++) [made[i] present];
    [CATransaction commit];
}
