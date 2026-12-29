// "Diri Bench.app" only (scripts/bench/window_app.sh compiles with -DDIRI_WINDOW_BENCH): drives the
// real window and times every frame by when the display showed it. Included by platform_macos.m, so
// it goes through the same keyDown:, frame scheduling and Metal presenting as a person's input.
//
// The window never becomes key and the app never activates: it opens behind the other windows. Pass
// commands on stdin, one per line; each answers with one JSON line on stdout.
//   stat                     footprint, CPU seconds, frames presented, covered or not
//   type <n> <gap_ms>        n letters; ms from each key to the display showing it
//   clear                    select all, delete
//   text <words>             puts words in the focused field
//   combo <keycode> <mods>   one key (mods: 8 = command); ms to the first frame and the last one before a 150 ms pause
//   scroll <x> <y> <dy> <n>  n trackpad events, one per display refresh
//   click <x> <y>            one left click (window points, from the top left)
//   move <x> <y>             the pointer there, nothing pressed
//   watch <ms>               only records the frames shown meanwhile
//   resize <w> <h> <n>       grows or shrinks the window to w x h in n steps, one per refresh
//   front | back | quit

typedef struct { double start, shown, cpu; } WbFrame;
static WbFrame g_wb[200000];
static _Atomic int g_wb_n;
static _Atomic int g_wb_shown;
static double g_wb_first_shown;

static double wb_now(void) { return CACurrentMediaTime() * 1000.0; }

static int wb_frame_begin(void) {
    int i = atomic_fetch_add(&g_wb_n, 1) % 200000;
    g_wb[i] = (WbFrame){ .start = wb_now() };
    return i;
}

static void wb_frame_present(id<CAMetalDrawable> d, int i) {
    [d addPresentedHandler:^(id<MTLDrawable> done) {
        double t = done.presentedTime * 1000.0;
        g_wb[i].shown = t;
        if (t > 0) { if (g_wb_first_shown == 0) g_wb_first_shown = t; atomic_fetch_add(&g_wb_shown, 1); }
    }];
}

static void wb_frame_cost(int i, double cpu_ms) { g_wb[i].cpu = cpu_ms; }

static int wb_cmp(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return (x > y) - (x < y); }
static double wb_pct(double *v, int n, double q) { if (n <= 0) return -1; int i = (int)(q * (n - 1) + 0.5); return v[i]; }

static double wb_cpu_s(void) {
    struct rusage r; getrusage(RUSAGE_SELF, &r);
    return r.ru_utime.tv_sec + r.ru_stime.tv_sec + (r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1e6;
}

static void wb_say(NSString *s) { fprintf(stdout, "%s\n", s.UTF8String); fflush(stdout); }

// Frames started in [from, now): how evenly the display showed them and what they cost.
static void wb_report(NSString *name, int from, NSString *extra) {
    int n = atomic_load(&g_wb_n) - from, m = 0, w = 0, late = 0;
    double *iv = calloc((size_t)n + 1, sizeof(double)), *cpu = calloc((size_t)n + 1, sizeof(double)), *age = calloc((size_t)n + 1, sizeof(double));
    double prev = 0, refresh = 1000.0 / [g_active_view displayFps], first = 0, last = 0;
    for (int k = 0; k < n; k++) {
        WbFrame f = g_wb[(from + k) % 200000];
        cpu[k] = f.cpu;
        if (f.shown <= 0) continue;
        age[w++] = f.shown - f.start;
        if (prev > 0) { iv[m++] = f.shown - prev; if (f.shown - prev > refresh * 1.5) late++; }
        if (first == 0) first = f.shown;
        prev = last = f.shown;
    }
    qsort(iv, (size_t)m, sizeof(double), wb_cmp); qsort(cpu, (size_t)n, sizeof(double), wb_cmp); qsort(age, (size_t)w, sizeof(double), wb_cmp);
    wb_say([NSString stringWithFormat:@"{\"cmd\":\"%@\",\"frames\":%d,\"shown\":%d,\"fps\":%.1f,\"interval_p50\":%.2f,\"interval_p95\":%.2f,\"interval_max\":%.2f,\"late\":%d,\"frame_ms_p50\":%.2f,\"frame_ms_p95\":%.2f,\"frame_ms_max\":%.2f,\"start_to_glass_p50\":%.2f%@}",
        name, n, w, last > first ? (w - 1) * 1000.0 / (last - first) : 0, wb_pct(iv, m, .5), wb_pct(iv, m, .95), wb_pct(iv, m, 1), late,
        wb_pct(cpu, n, .5), wb_pct(cpu, n, .95), wb_pct(cpu, n, 1), wb_pct(age, w, .5), extra ?: @""]);
    free(iv); free(cpu); free(age);
}

static void wb_next(void);
static void wb_after(double ms, dispatch_block_t b) { dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ms * 1e6)), dispatch_get_main_queue(), b); }

static NSEvent *wb_key(unsigned short code, NSString *ch, uint32_t mods) {
    NSEventModifierFlags f = 0;
    if (mods & 1) f |= NSEventModifierFlagShift;
    if (mods & 2) f |= NSEventModifierFlagControl;
    if (mods & 4) f |= NSEventModifierFlagOption;
    if (mods & 8) f |= NSEventModifierFlagCommand;
    return [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:f timestamp:CACurrentMediaTime()
                        windowNumber:g_main_window.windowNumber context:nil characters:ch charactersIgnoringModifiers:ch isARepeat:NO keyCode:code];
}

static double g_wb_key_ms[4096];
static void wb_type(int i, int n, double gap, int from) {
    if (i == n) {
        wb_after(120, ^{
            double *v = calloc((size_t)n, sizeof(double)); int m = 0, total = atomic_load(&g_wb_n);
            for (int k = 0; k < n; k++) {
                for (int f = from; f < total; f++) {
                    if (g_wb[f % 200000].start >= g_wb_key_ms[k] && g_wb[f % 200000].shown > 0) { v[m++] = g_wb[f % 200000].shown - g_wb_key_ms[k]; break; }
                }
            }
            qsort(v, (size_t)m, sizeof(double), wb_cmp);
            wb_report(@"type", from, [NSString stringWithFormat:@",\"keys\":%d,\"key_to_glass_p50\":%.2f,\"key_to_glass_p95\":%.2f,\"key_to_glass_max\":%.2f", m, wb_pct(v, m, .5), wb_pct(v, m, .95), wb_pct(v, m, 1)]);
            free(v); wb_next();
        });
        return;
    }
    unichar c = (unichar)('a' + i % 26);
    g_wb_key_ms[i] = wb_now();
    [g_active_view keyDown:wb_key(0, [NSString stringWithCharacters:&c length:1], 0)];
    wb_after(gap + (double)(arc4random_uniform(1000)) / 100.0, ^{ wb_type(i + 1, n, gap, from); }); // jitter: keys land anywhere in a refresh
}

// After one key: the first frame shown, and the last before the picture stayed still for 150 ms.
static void wb_settle(double t0, int from, int tries) {
    int total = atomic_load(&g_wb_n); double first = 0, last = t0;
    for (int f = from; f < total; f++) { double s = g_wb[f % 200000].shown; if (s <= 0) continue; if (first == 0) first = s; if (s > last) last = s; }
    if ((first > 0 && wb_now() - last > 150) || tries > 250) {
        wb_report(@"combo", from, [NSString stringWithFormat:@",\"first_ms\":%.2f,\"settled_ms\":%.2f", first - t0, last - t0]);
        wb_next();
        return;
    }
    wb_after(20, ^{ wb_settle(t0, from, tries + 1); });
}

@interface DiriWbLink : NSObject
@property (nonatomic, copy) BOOL (^tick)(void);
@property (nonatomic, strong) CADisplayLink *link;
- (void)fire:(CADisplayLink *)l;
@end
@implementation DiriWbLink
- (void)fire:(CADisplayLink *)l { if (!self.tick()) { [l invalidate]; self.link = nil; } }
@end

// Runs tick once per display refresh until it answers NO.
static void wb_each_refresh(BOOL (^tick)(void)) {
    static DiriWbLink *s_link;
    s_link = [DiriWbLink new]; s_link.tick = tick;
    s_link.link = [g_active_view displayLinkWithTarget:s_link selector:@selector(fire:)];
    float hz = (float)[g_active_view displayFps];
    s_link.link.preferredFrameRateRange = CAFrameRateRangeMake(hz, hz, hz);
    [s_link.link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

// What the window server shows for this window (a process may always read its own windows).
static CGImageRef wb_shot(void) {
    static CGImageRef (*grab)(CGRect, uint32_t, uint32_t, uint32_t);
    if (!grab) grab = (CGImageRef (*)(CGRect, uint32_t, uint32_t, uint32_t))dlsym(RTLD_DEFAULT, "CGWindowListCreateImage");
    return grab ? grab(CGRectNull, 1u << 3, (uint32_t)g_main_window.windowNumber, 1u << 0) : NULL;
}
static BOOL wb_save(CGImageRef im, NSString *path) {
    if (!im) return NO;
    NSBitmapImageRep *r = [[NSBitmapImageRep alloc] initWithCGImage:im];
    CGImageRelease(im);
    return [[r representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES];
}

static NSMutableArray<NSString *> *g_wb_lines;
static BOOL g_wb_busy;

static void wb_run(NSString *line) {
    NSArray<NSString *> *a = [line componentsSeparatedByString:@" "];
    NSString *c = a[0];
    double (^num)(NSUInteger) = ^double(NSUInteger i) { return i < a.count ? a[i].doubleValue : 0; };
    int from = atomic_load(&g_wb_n);
    if ([c isEqualToString:@"stat"]) {
        wb_say([NSString stringWithFormat:@"{\"cmd\":\"stat\",\"footprint_mb\":%.1f,\"cpu_s\":%.3f,\"frames\":%d,\"covered\":%d,\"hz\":%d,\"first_shown_ms\":%.1f,\"first_frame_ms\":%.1f,\"t_ms\":%.0f}",
            current_rss_mb(), wb_cpu_s(), from, [g_active_view isOffScreen] ? 1 : 0, [g_active_view displayFps],
            g_wb_first_shown > 0 ? g_wb_first_shown - (wb_now() - elapsed_since_start_ms()) : -1, g_first_frame_ms, wb_now()]);
        wb_next();
    } else if ([c isEqualToString:@"type"]) {
        wb_type(0, (int)MIN(num(1), 4096), num(2), from);
    } else if ([c isEqualToString:@"clear"]) {
        [g_active_view keyDown:wb_key(0, @"a", 8)];
        [g_active_view keyDown:wb_key(51, @"\x7f", 0)];
        wb_after(100, ^{ wb_say(@"{\"cmd\":\"clear\"}"); wb_next(); });
    } else if ([c isEqualToString:@"text"]) {
        [g_active_view insertText:[line substringFromIndex:5] replacementRange:NSMakeRange(NSNotFound, 0)];
        [g_active_view requestInputFrame];
        wb_after(60, ^{ wb_say(@"{\"cmd\":\"text\"}"); wb_next(); });
    } else if ([c isEqualToString:@"combo"]) {
        double t0 = wb_now();
        static NSDictionary<NSNumber *, NSString *> *ch; if (!ch) ch = @{ @17: @"t", @18: @"1", @19: @"2", @20: @"3", @21: @"4", @23: @"5", @22: @"6", @36: @"\r", @53: @"\x1b", @40: @"k", @38: @"j", @11: @"b", @43: @",", @2: @"d", @13: @"w", @37: @"l" };
        [g_active_view keyDown:wb_key((unsigned short)num(1), ch[@((int)num(1))] ?: @"", (uint32_t)num(2))];
        wb_settle(t0, from, 0);
    } else if ([c isEqualToString:@"scroll"]) {
        __block int left = (int)num(4);
        float x = (float)num(1), y = (float)num(2), dy = (float)num(3);
        wb_each_refresh(^BOOL{
            if (left-- <= 0) { wb_after(150, ^{ wb_report(@"scroll", from, nil); wb_next(); }); return NO; }
            [g_active_view pushEvent:(DiriEvent){ .kind = DIRI_EV_SCROLL, .x = x, .y = y, .dy = dy, .key = 1 }];
            [g_active_view requestInputFrame];
            return YES;
        });
    } else if ([c isEqualToString:@"click"]) {
        for (int k = 0; k < 3; k++) {
            [g_active_view pushEvent:(DiriEvent){ .kind = k == 0 ? DIRI_EV_MOUSE_MOVE : k == 1 ? DIRI_EV_MOUSE_DOWN : DIRI_EV_MOUSE_UP, .x = (float)num(1), .y = (float)num(2), .key = k ? 1 : 0 }];
            [g_active_view requestInputFrame];
        }
        wb_settle(wb_now(), from, 0);
    } else if ([c isEqualToString:@"move"]) {
        [g_active_view pushEvent:(DiriEvent){ .kind = DIRI_EV_MOUSE_MOVE, .x = (float)num(1), .y = (float)num(2) }];
        [g_active_view requestInputFrame];
        wb_after(60, ^{ wb_say(@"{\"cmd\":\"move\"}"); wb_next(); });
    } else if ([c isEqualToString:@"watch"]) {
        wb_after(num(1), ^{ wb_report(@"watch", from, nil); wb_next(); });
    } else if ([c isEqualToString:@"resize"]) {
        NSRect f0 = g_main_window.frame; __block int i = 0; int n = MAX(1, (int)num(3)); double w = num(1), h = num(2);
        wb_each_refresh(^BOOL{
            if (++i > n) { wb_after(150, ^{ wb_report(@"resize", from, nil); wb_next(); }); return NO; }
            double k = (double)i / n;
            [g_main_window setFrame:NSMakeRect(f0.origin.x, f0.origin.y, f0.size.width + (w - f0.size.width) * k, f0.size.height + (h - f0.size.height) * k) display:YES];
            const char *dir = getenv("WB_RESIZE_SHOTS");
            if (dir && i >= 40 && i < 46) {
                CGImageRef im = wb_shot(); NSString *f = [NSString stringWithFormat:@"%s/r%d-%.0f.png", dir, i, w];
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ wb_save(im, f); });
            }
            return YES;
        });
    } else if ([c isEqualToString:@"shot"]) {
        BOOL ok = wb_save(wb_shot(), [line substringFromIndex:5]);
        wb_say([NSString stringWithFormat:@"{\"cmd\":\"shot\",\"ok\":%d}", ok]); wb_next();
    } else if ([c isEqualToString:@"front"]) { [g_main_window orderFrontRegardless]; wb_after(80, ^{ wb_next(); });
    } else if ([c isEqualToString:@"back"]) { [g_main_window orderBack:nil]; wb_after(80, ^{ wb_next(); });
    } else if ([c isEqualToString:@"quit"]) { [NSApp terminate:nil];
    } else { wb_say(@"{\"error\":\"unknown command\"}"); wb_next(); }
}

static void wb_next(void) {
    g_wb_busy = NO;
    if (g_wb_lines.count == 0) return;
    NSString *l = g_wb_lines[0]; [g_wb_lines removeObjectAtIndex:0];
    g_wb_busy = YES;
    wb_run(l);
}

static void wb_start(void) {
    g_wb_lines = [NSMutableArray array];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char buf[8192];
        while (fgets(buf, sizeof buf, stdin)) {
            buf[strcspn(buf, "\r\n")] = 0;
            NSString *l = @(buf);
            if (l.length == 0) continue;
            dispatch_async(dispatch_get_main_queue(), ^{ [g_wb_lines addObject:l]; if (!g_wb_busy) wb_next(); });
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; }); // the script is gone
    });
}
