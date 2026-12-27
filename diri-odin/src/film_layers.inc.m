// Skin loops played by layers (ca_film.odin; included by platform_macos.m after the sprites).
//
// A film is one tall picture, a cell per step of the cycle, drawn once by the window's own pipeline. Its
// layer shows a cell at a time through `contentsRect`, phase-locked to the clock frames use.

#define FILM_CAP 12
#define FILM_BYTES_MAX (48 << 20)
typedef struct { uint64_t look; uint32_t screen; int32_t steps; id image; double used; size_t bytes; bool shown; } Film; // shown: a layer plays it
static Film g_film_sheets[FILM_CAP];
static int32_t g_film_builds = 0;

static uint32_t film_screen(void) {
    return [marks_view().window.screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
}
static Film *film_find(uint64_t look) {
    uint32_t screen = film_screen();
    for (int i = 0; i < FILM_CAP; i++) if (g_film_sheets[i].image && g_film_sheets[i].look == look && g_film_sheets[i].screen == screen) return &g_film_sheets[i];
    return NULL;
}
bool diri_os_film_ready(uint64_t look) {
    Film *s = film_find(look);
    if (s) s->used = CACurrentMediaTime(); // this frame counts on it: making another must not let it go
    return s != NULL;
}

// Sheets nothing has shown for a while are let go: a bar that stops for a scroll keeps its own.
static void film_forget(double older_than_s) {
    double now = CACurrentMediaTime();
    for (int i = 0; i < FILM_CAP; i++) if (g_film_sheets[i].image && !g_film_sheets[i].shown && now - g_film_sheets[i].used >= older_than_s) g_film_sheets[i] = (Film){0};
}
static void film_forget_later(void) {
    static bool waits = false;
    if (waits) return;
    waits = true;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(21 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        waits = false;
        film_forget(20.0);
        for (int i = 0; i < FILM_CAP; i++) if (g_film_sheets[i].image && !g_film_sheets[i].shown) { film_forget_later(); break; }
    });
}

bool diri_os_film_make(uint64_t look, const DiriQuad *quads, int32_t n, int32_t w, int32_t h, int32_t steps) {
    NSView *v = marks_view();
    if (!v || !g_device || !g_pipeline || n <= 0 || w < 1 || h < 1 || h * steps > 16384 || w > 4096) return false;
    @autoreleasepool {
        NSUInteger W = (NSUInteger)w, H = (NSUInteger)(h * steps);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = cpu_texture_mode();
        id<MTLTexture> tex = [g_device newTextureWithDescriptor:td];
        id<MTLBuffer> buf = [g_device newBufferWithBytes:quads length:sizeof(DiriQuad) * (size_t)n options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = tex && buf ? [g_queue commandBuffer] : nil;
        if (!cb) return false;
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = tex;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
        float sc = g_backing_scale;
        DiriUniforms u = diri_uniforms((float)W / sc, (float)H / sc, sc);
        u.dissolve_n = 0; // rows of the window's own list
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        bind_quad_pipeline(enc, buf, &u, nil);
        draw_quads_plain(enc, 0, n);
        [enc endEncoding];
        if (td.storageMode == MTLStorageModeManaged) {
            id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
            [be synchronizeResource:tex];
            [be endEncoding];
        }
        [cb commit];
        [cb waitUntilCompleted];
        NSMutableData *px = [NSMutableData dataWithLength:W * H * 4];
        if (!px || cb.status != MTLCommandBufferStatusCompleted) return false;
        [tex getBytes:px.mutableBytes bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        CGColorSpaceRef cs = marks_color_space(v);
        CGDataProviderRef dp = CGDataProviderCreateWithCFData((__bridge CFDataRef)px);
        CGImageRef im = CGImageCreate(W, H, 8, 32, W * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little, dp, NULL, false, kCGRenderingIntentDefault);
        CGDataProviderRelease(dp);
        CGColorSpaceRelease(cs);
        if (!im) return false;
        film_forget(20.0);
        double now = CACurrentMediaTime();
        for (;;) { // the least recently used go first, but none this frame counts on
            size_t sum = W * H * 4;
            int old = -1;
            for (int i = 0; i < FILM_CAP; i++) {
                const Film *s = &g_film_sheets[i];
                if (!s->image) continue;
                sum += s->bytes;
                if (!s->shown && now - s->used > 0.05 && (old < 0 || s->used < g_film_sheets[old].used)) old = i;
            }
            if (sum <= FILM_BYTES_MAX || old < 0) break;
            g_film_sheets[old] = (Film){0};
        }
        int at = 0; // a free place, or the one unused longest
        for (int i = 1; i < FILM_CAP && g_film_sheets[at].image; i++) if (!g_film_sheets[i].image || g_film_sheets[i].used < g_film_sheets[at].used) at = i;
        g_film_sheets[at] = (Film){ look, film_screen(), steps, (__bridge_transfer id)im, now, W * H * 4, false };
        g_film_builds++;
        film_forget_later();
        return true;
    }
}

static void film_layer_build(DiriMarkLayer *l, const DiriFilm *f, id image) {
    l.contents = image;
    l.contentsGravity = kCAGravityResize;
    l.magnificationFilter = kCAFilterNearest;
    l.minificationFilter = kCAFilterNearest;
    NSMutableArray *vals = [NSMutableArray arrayWithCapacity:(NSUInteger)f->steps];
    NSMutableArray *times = [NSMutableArray arrayWithCapacity:(NSUInteger)f->steps + 1];
    for (int32_t i = 0; i < f->steps; i++) {
        [vals addObject:[NSValue valueWithRect:NSMakeRect(0, (double)i / f->steps, 1, 1.0 / f->steps)]];
        [times addObject:@((double)i / f->steps)];
    }
    [times addObject:@1.0];
    l.contentsRect = CGRectMake(0, 0, 1, 1.0 / f->steps);
    CAKeyframeAnimation *a = [CAKeyframeAnimation animationWithKeyPath:@"contentsRect"];
    a.values = vals; a.keyTimes = times; a.calculationMode = kCAAnimationDiscrete;
    a.duration = f->period; a.repeatCount = HUGE_VALF; a.removedOnCompletion = NO;
    double now = CACurrentMediaTime();
    a.beginTime = now - fmod(now, f->period);
    [l removeAllAnimations];
    [l addAnimation:a forKey:@"film"];
}

void diri_os_films_set(const DiriFilm *films, int32_t n) {
    NSView *v = marks_view();
    if (!v || !v.layer) return;
    if (n <= 0 && g_film_layers.count == 0) return;
    static MarksSeen seen;
    static int32_t seen_builds = -1;
    double t = CACurrentMediaTime();
    for (int i = 0; i < FILM_CAP; i++) g_film_sheets[i].shown = false;
    for (int32_t i = 0; i < n; i++) { Film *s = film_find(films[i].look); if (s) { s->used = t; s->shown = true; } }
    bool rebuilt = seen_builds != g_film_builds; // the same films, but not the same pictures
    seen_builds = g_film_builds;
    if (!rebuilt && marks_unchanged(&seen, films, sizeof(DiriFilm) * (size_t)(n > 0 ? n : 0), v) && (int32_t)g_film_layers.count == n) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    marks_host_ready(v);
    if (!g_film_layers) g_film_layers = [NSMutableArray array];
    while ((int32_t)g_film_layers.count > n) { [g_film_layers.lastObject removeFromSuperlayer]; [g_film_layers removeLastObject]; }
    float z = g_ui_zoom;
    for (int32_t i = 0; i < n; i++) {
        const DiriFilm *f = &films[i];
        if (i >= (int32_t)g_film_layers.count) {
            DiriMarkLayer *l = [DiriMarkLayer layer];
            l.anchorPoint = CGPointMake(0, 0);
            [g_film_layers addObject:l];
        }
        DiriMarkLayer *l = g_film_layers[(NSUInteger)i];
        if (l.superlayer != g_marks_host) [g_marks_host addSublayer:l];
        Film *s = film_find(f->look);
        l.hidden = s == NULL;
        if (!s) continue;
        LayerLook look;
        memset(&look, 0, sizeof look);
        look.v[0] = f->steps; look.v[1] = look_fix(f->period, 10000);
        look.screen = s->screen; look.curve = f->look;
        if (!layer_look_is(l, &look)) film_layer_build(l, f, s->image);
        l.bounds = CGRectMake(0, 0, f->w * z, f->h * z);
        l.position = CGPointMake(f->x * z, f->y * z);
        layer_edge_mask(l, CGRectMake(f->x, f->y, f->w, f->h), f->clip, f->fade, z);
    }
    [CATransaction commit];
    if (n <= 0) film_forget_later(); // the last one stopped: its pictures go once it is clear it isn't coming back
}

// Tests: what the layers show at `at` seconds of the media clock, drawn by Core Animation's own renderer.
bool diri_os_films_test_render(double at, uint8_t *out_bgra, int32_t w, int32_t h) {
    NSView *v = marks_view();
    if (!v || !g_marks_host || w < 1 || h < 1) return false;
    @autoreleasepool {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:(NSUInteger)w height:(NSUInteger)h mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = cpu_texture_mode();
        id<MTLTexture> tex = [g_device newTextureWithDescriptor:td];
        CGColorSpaceRef cs = marks_color_space(v);
        CARenderer *r = [CARenderer rendererWithMTLTexture:tex options:@{ kCARendererColorSpace: (__bridge id)cs, kCARendererMetalCommandQueue: g_queue }];
        CGColorSpaceRelease(cs);
        CALayer *root = [CALayer layer], *was = g_marks_host.superlayer;
        root.anchorPoint = CGPointMake(0, 0);
        root.bounds = CGRectMake(0, 0, w, h);
        root.geometryFlipped = YES;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        CATransform3D old = g_marks_host.transform;
        g_marks_host.transform = CATransform3DMakeScale(g_backing_scale / g_ui_zoom, g_backing_scale / g_ui_zoom, 1);
        [root addSublayer:g_marks_host];
        r.layer = root;
        r.bounds = root.bounds;
        [CATransaction commit];
        [CATransaction flush];
        [r beginFrameAtTime:at timeStamp:NULL];
        [r addUpdateRect:r.bounds];
        [r render];
        [r endFrame];
        id<MTLCommandBuffer> cb = [g_queue commandBuffer];
        [cb commit];
        [cb waitUntilCompleted];
        [tex getBytes:out_bgra bytesPerRow:(NSUInteger)w * 4 fromRegion:MTLRegionMake2D(0, 0, (NSUInteger)w, (NSUInteger)h) mipmapLevel:0];
        // Core Animation draws into a texture from the bottom row up.
        for (int32_t y = 0; y < h / 2; y++) for (size_t x = 0, m = (size_t)w * 4; x < m; x++) {
            uint8_t *a = out_bgra + (size_t)y * m + x, *b = out_bgra + (size_t)(h - 1 - y) * m + x, was_a = *a;
            *a = *b; *b = was_a;
        }
        r.layer = nil;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        g_marks_host.transform = old;
        if (was) [was addSublayer:g_marks_host]; else [g_marks_host removeFromSuperlayer];
        [CATransaction commit];
        return true;
    }
}
int32_t diri_os_films_builds(void) { return g_film_builds; }
void diri_os_films_test_age(double seconds) { for (int i = 0; i < FILM_CAP; i++) g_film_sheets[i].used -= seconds; }
