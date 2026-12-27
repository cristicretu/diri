// The agent's cursor, a small arrow with a soft light of the agent's colour, on Hyprland.
// Private to linux_cua_shim.c, after linux_wayland.h.
//
// One layer-shell surface over the window's monitor, above fullscreen windows. It takes no pointer
// or keyboard input, and window captures don't contain it. The surface is a stretched clear pixel
// and the cursor a small subsurface of it, so a frame redraws only the cursor.
// Everything, the connection included, exists only from an agent's first action until a few
// seconds after its last, and nothing is drawn while the cursor rests.
#include <sys/eventfd.h>

#define OV_NAMESPACE "diri-cua" // hypr_layer in linux_wayland.h skips it
#define OV_LANES 8
#define OV_CURSOR 68 // the cursor's surface, in logical pixels; buffers are twice that
#define OV_TIP 25
#define OV_GLOW 22 // how far the light reaches
#define OV_FRAMES 4

static const int OV_REST_MS = 6000; // how long it stays after the last action: an agent thinks between them
static const int OV_FADE_MS = 500;
static const int OV_PULSE_MS = 480;

typedef struct {
    bool wanted, hide;
    uint32_t rgba;
    char address[64];
    CuaTrackRect win;
    double x, y; // the point, in layout coordinates
    int kind;
    int64_t at;
} OvAsk;

typedef struct {
    uint32_t surface, sub, view, buffers[OV_FRAMES];
    uint8_t *pixels;
    size_t bytes;
    int w, h;
    bool busy[OV_FRAMES]; // the compositor may still be reading it
} OvPart;

typedef struct {
    bool live, mapped, hidden;
    uint32_t base, view, layer, clear;
    WayOutput out;
    OvPart cursor;
    uint32_t rgba;
    char address[64];
    CuaTrackRect win;
    double from_x, from_y, x, y;
    int64_t move_at, last_at, pulse_at, born_at;
    int move_ms;
    float drawn_alpha;
} OvLane;

static struct {
    pthread_mutex_t mu;
    OvAsk asks[OV_LANES];
    int wake;
    bool running, quit;
    // The rest belongs to the loop's thread.
    Way way;
    bool open;
    OvLane lanes[OV_LANES];
    int count;
    float *shape, *halo; // coverage of the arrow, its outline and its light, made once
} g_ov = {.mu = PTHREAD_MUTEX_INITIALIZER, .wake = -1};

static float ov_smooth(float a, float b, float v) {
    float t = fminf(1, fmaxf(0, (v - a) / (b - a)));
    return t * t * (3 - 2 * t);
}

// Distance to the arrow's outline, negative inside: a small arrowhead with round corners.
static float ov_arrow(float px, float py) {
    static const float v[][2] = {{1.6f, 1.6f}, {6.1f, 14.4f}, {8.5f, 8.5f}, {14.4f, 6.1f}};
    const int n = sizeof(v) / sizeof(*v);
    float d = 1e9f, s = 1;
    for (int i = 0, j = n - 1; i < n; j = i++) {
        float ex = v[j][0] - v[i][0], ey = v[j][1] - v[i][1], wx = px - v[i][0], wy = py - v[i][1];
        float t = fminf(1, fmaxf(0, (wx * ex + wy * ey) / (ex * ex + ey * ey)));
        float bx = wx - ex * t, by = wy - ey * t;
        d = fminf(d, bx * bx + by * by);
        bool a = py >= v[i][1], b = py < v[j][1], c = ex * wy > ey * wx;
        if ((a && b && c) || (!a && !b && !c)) s = -s;
    }
    return s * sqrtf(d) - 1.3f;
}

static uint32_t ov_premul(uint32_t rgba, float a) {
    a = fminf(1, fmaxf(0, a));
    uint32_t r = (rgba >> 24) * a + .5f, g = ((rgba >> 16) & 255) * a + .5f, b = ((rgba >> 8) & 255) * a + .5f;
    return (uint32_t)(a * 255 + .5f) << 24 | r << 16 | g << 8 | b;
}
// `top` over `under`, both premultiplied.
static uint32_t ov_over(uint32_t top, uint32_t under) {
    uint32_t k = 255 - (top >> 24), out = 0;
    for (int s = 0; s < 32; s += 8) out |= (((top >> s) & 255) + (((under >> s) & 255) * k + 127) / 255) << s;
    return out;
}

static bool ov_string_request(Way *w, uint32_t *req, unsigned n, const char *text) {
    size_t len = strlen(text) + 1;
    req[n] = len;
    memset(req + n + 1, 0, (len + 3) / 4 * 4);
    memcpy(req + n + 1, text, len);
    return way_send(w, req, 4 * (n + 1 + (len + 3) / 4), -1);
}

static uint32_t ov_surface(Way *w) {
    uint32_t s = ++w->last;
    WAY_SEND(w, w->compositor, 0, s);
    uint32_t region = ++w->last; // empty: the pointer goes through
    WAY_SEND(w, w->compositor, 1, region);
    WAY_SEND(w, s, 5, region);
    WAY_SEND(w, region, 0);
    return s;
}
static uint32_t ov_viewport(Way *w, uint32_t surface, int width, int height) {
    uint32_t v = ++w->last;
    WAY_SEND(w, w->viewporter, 1, v, surface);
    WAY_SEND(w, v, 2, width, height);
    return v;
}
static bool ov_pixels(Way *w, OvPart *p, int width, int height, int frames) {
    p->w = width;
    p->h = height;
    size_t one = (size_t)width * height * 4;
    p->bytes = one * frames;
    int fd = way_file(p->bytes);
    if (fd < 0) return false;
    p->pixels = mmap(NULL, p->bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (p->pixels == MAP_FAILED) {
        p->pixels = NULL;
        close(fd);
        return false;
    }
    uint32_t pool = ++w->last, req[] = {w->shm, 0, pool, (uint32_t)p->bytes};
    way_send(w, req, sizeof(req), fd);
    close(fd);
    for (int i = 0; i < frames; i++) {
        p->buffers[i] = ++w->last;
        WAY_SEND(w, pool, 0, p->buffers[i], (uint32_t)(one * i), width, height, width * 4, 0);
    }
    return WAY_SEND(w, pool, 1);
}
static bool ov_part(Way *w, OvPart *p, uint32_t parent, int bw, int bh, int width, int height, int frames) {
    p->surface = ov_surface(w);
    p->sub = ++w->last;
    WAY_SEND(w, w->subcompositor, 1, p->sub, p->surface, parent);
    p->view = ov_viewport(w, p->surface, width, height);
    return ov_pixels(w, p, bw, bh, frames);
}
static void ov_show(Way *w, OvPart *p, int frame) {
    p->busy[frame] = true;
    WAY_SEND(w, p->surface, 1, p->buffers[frame], 0, 0);
    WAY_SEND(w, p->surface, 9, 0, 0, p->w, p->h);
    WAY_SEND(w, p->surface, 6);
}

static void ov_shapes(void) {
    if (g_ov.shape) return;
    const int n = OV_CURSOR * 2;
    g_ov.shape = malloc(sizeof(float) * n * n);
    g_ov.halo = malloc(sizeof(float) * n * n);
    if (!g_ov.shape || !g_ov.halo) return;
    for (int y = 0; y < n; y++)
        for (int x = 0; x < n; x++) {
            float d = ov_arrow((x + .5f) / 2 - OV_TIP, (y + .5f) / 2 - OV_TIP);
            g_ov.shape[y * n + x] = d;
            // Close and soft, gone before the edge of the surface.
            float out = fmaxf(0, d);
            g_ov.halo[y * n + x] = (.5f * expf(-out * out / 22) + .3f * expf(-out * out / 130)) * (1 - ov_smooth(OV_GLOW * .6f, OV_GLOW, out));
        }
}

// False when the compositor still has every buffer: the next step tries again.
static bool ov_draw_cursor(Way *w, OvLane *l, float alpha, int64_t now) {
    if (!g_ov.shape || !g_ov.halo || !l->cursor.pixels) return true;
    const int n = OV_CURSOR * 2;
    int frame = 0;
    while (frame < OV_FRAMES && l->cursor.busy[frame]) frame++;
    if (frame == OV_FRAMES) return false;
    uint32_t *out = (uint32_t *)(void *)(l->cursor.pixels + (size_t)n * n * 4 * frame);
    float pulse = l->pulse_at && now >= l->pulse_at ? (float)(now - l->pulse_at) / OV_PULSE_MS : -1;
    if (pulse >= 1) {
        l->pulse_at = 0;
        pulse = -1;
    }
    float ring = pulse >= 0 ? 4 + 16 * (1 - (1 - pulse) * (1 - pulse)) : 0;
    for (int i = 0, y = 0; y < n; y++)
        for (int x = 0; x < n; x++, i++) {
            float d = g_ov.shape[i];
            uint32_t c = ov_premul(l->rgba, g_ov.halo[i] * alpha);
            if (pulse >= 0) {
                float rx = (x + .5f) / 2 - OV_TIP, ry = (y + .5f) / 2 - OV_TIP;
                float off = fabsf(sqrtf(rx * rx + ry * ry) - ring);
                if (off < 1.5f) c = ov_over(ov_premul(l->rgba, .8f * (1 - ov_smooth(.4f, 1.5f, off)) * (1 - pulse) * alpha), c);
            }
            if (d < 1.6f) {
                c = ov_over(ov_premul(0xFFFFFFFF, (1 - ov_smooth(.8f, 1.6f, d)) * alpha), c);
                c = ov_over(ov_premul(l->rgba | 255, (1 - ov_smooth(-.4f, .4f, d)) * alpha), c);
            }
            out[i] = c;
        }
    ov_show(w, &l->cursor, frame);
    return true;
}

static void ov_part_free(Way *w, OvPart *p) {
    if (p->surface) {
        WAY_SEND(w, p->view, 0);
        WAY_SEND(w, p->sub, 0);
        WAY_SEND(w, p->surface, 0);
    }
    if (p->pixels) munmap(p->pixels, p->bytes);
    for (int i = 0; i < OV_FRAMES; i++)
        if (p->buffers[i]) WAY_SEND(w, p->buffers[i], 0);
    memset(p, 0, sizeof(*p));
}
static void ov_drop(OvLane *l) {
    if (!l->live) return;
    Way *w = &g_ov.way;
    ov_part_free(w, &l->cursor);
    if (l->clear) WAY_SEND(w, l->clear, 0);
    WAY_SEND(w, l->view, 0);
    WAY_SEND(w, l->layer, 7);
    WAY_SEND(w, l->base, 0);
    memset(l, 0, sizeof(*l));
    __atomic_sub_fetch(&g_ov.count, 1, __ATOMIC_RELAXED);
}

static bool ov_open(void) {
    if (g_ov.open) return !g_ov.way.bad;
    way_ui = true;
    bool ok = way_open(&g_ov.way, true);
    way_ui = false;
    if (!ok) return false;
    Way *w = &g_ov.way;
    if (!w->shm || !w->compositor || !w->subcompositor || !w->layers || !w->viewporter) {
        close(w->fd);
        return false;
    }
    g_ov.open = true;
    ov_shapes();
    return true;
}
static void ov_close(void) {
    if (!g_ov.open) return;
    for (int i = 0; i < OV_LANES; i++) ov_drop(&g_ov.lanes[i]);
    close(g_ov.way.fd);
    g_ov.open = false;
}

static void ov_take(OvLane *l, const OvAsk *a, int64_t now) {
    if (a->hide) {
        if (l->live) l->last_at = now - OV_REST_MS;
        return;
    }
    if (!ov_open()) return;
    Way *w = &g_ov.way;
    WayOutput *o = way_output(w, a->x, a->y);
    if (!o) return;
    if (l->live && (l->out.global != o->global)) ov_drop(l);
    bool fresh = !l->live;
    if (fresh) {
        *l = (OvLane){.live = true, .out = *o, .born_at = now, .drawn_alpha = -1};
        __atomic_add_fetch(&g_ov.count, 1, __ATOMIC_RELAXED);
        l->base = ov_surface(w);
        l->view = ov_viewport(w, l->base, o->w, o->h);
        l->layer = ++w->last;
        uint32_t req[16] = {w->layers, 0, l->layer, l->base, o->output, 3};
        ov_string_request(w, req, 6, OV_NAMESPACE);
        WAY_SEND(w, l->layer, 1, 15);
        WAY_SEND(w, l->layer, 2, -1); // over the bars, without moving them
        WAY_SEND(w, l->layer, 4, 0);
        WAY_SEND(w, l->base, 6);
        ov_part(w, &l->cursor, l->base, OV_CURSOR * 2, OV_CURSOR * 2, OV_CURSOR, OV_CURSOR, OV_FRAMES);
        l->x = a->win.x + a->win.w / 2;
        l->y = a->win.y + a->win.h / 2;
    }
    double t = l->move_ms > 0 ? fmin(1, (double)(now - l->move_at) / l->move_ms) : 1;
    double k = t * t * t * (10 - 15 * t + 6 * t * t);
    l->from_x = fresh ? l->x : l->from_x + (l->x - l->from_x) * k;
    l->from_y = fresh ? l->y : l->from_y + (l->y - l->from_y) * k;
    l->x = a->x;
    l->y = a->y;
    double far = hypot(l->x - l->from_x, l->y - l->from_y);
    l->move_at = now;
    l->move_ms = far < 1 ? 0 : (int)fmin(110, 50 + far * .05);
    l->last_at = now;
    l->rgba = a->rgba;
    l->win = a->win;
    l->hidden = false;
    copy_str(l->address, sizeof(l->address), a->address);
    if (a->kind != CUA_MOTION_MOVE) l->pulse_at = now + l->move_ms;
    l->drawn_alpha = -1;
}

// The person moved, hid or closed the window: the cursor goes with it.
static void ov_follow(void) {
    char *clients = hypr_request("j/clients"), *monitors = hypr_request("j/monitors");
    for (int i = 0; clients && i < OV_LANES; i++) {
        OvLane *l = &g_ov.lanes[i];
        if (!l->live) continue;
        bool found = false;
        for (const char *p = way_first(clients); p; p = way_next(p)) {
            const char *end = way_end(p);
            char addr[64] = {0};
            float x, y, ww, wh;
            if (!end || !json_find_str(p, end, "address", addr, sizeof(addr)) || strcmp(addr, l->address)) continue;
            found = hypr_visible(p, monitors);
            if (json_find_pair(p, end, "at", &x, &y) && json_find_pair(p, end, "size", &ww, &wh) &&
                (x != l->win.x || y != l->win.y || ww != l->win.w || wh != l->win.h)) {
                l->x += x - l->win.x;
                l->y += y - l->win.y;
                l->from_x = l->x;
                l->from_y = l->y;
                l->move_ms = 0;
                l->win = (CuaTrackRect){x, y, ww, wh};
                l->drawn_alpha = -1;
            }
            break;
        }
        // Its surface belongs to one monitor. On another, the next action draws it again.
        WayOutput *on = way_output(&g_ov.way, (int)l->x, (int)l->y);
        if (on && on->global != l->out.global) {
            ov_drop(l);
            continue;
        }
        if (l->hidden == found) {
            l->hidden = !found;
            l->drawn_alpha = -1;
        }
    }
    free(clients);
    free(monitors);
}

// Draws what changed. Returns how long the lane can sleep, in ms.
static int ov_step(OvLane *l, int64_t now) {
    Way *w = &g_ov.way;
    int64_t idle = now - l->last_at;
    if (idle >= OV_REST_MS + OV_FADE_MS) {
        ov_drop(l);
        return 0;
    }
    if (!l->mapped) return 100; // the compositor answers with the size first
    float alpha = fminf(1, (now - l->born_at) / 160.f);
    if (idle > OV_REST_MS) alpha *= 1 - (float)(idle - OV_REST_MS) / OV_FADE_MS;
    if (l->hidden) alpha = 0;
    bool moving = now < l->move_at + l->move_ms, pulsing = l->pulse_at && now >= l->pulse_at;
    if (alpha == l->drawn_alpha && !moving && !pulsing && !(l->move_ms && now >= l->move_at)) {
        if (l->pulse_at) return 8;
        return idle < OV_REST_MS ? (int)(OV_REST_MS - idle) + 1 : 16;
    }
    double t = l->move_ms > 0 ? fmin(1, (double)(now - l->move_at) / l->move_ms) : 1;
    double k = t * t * t * (10 - 15 * t + 6 * t * t);
    double x = l->from_x + (l->x - l->from_x) * k, y = l->from_y + (l->y - l->from_y) * k;
    if (t >= 1) l->move_ms = 0;
    WAY_SEND(w, l->cursor.sub, 1, (int)lround(x - l->out.x) - OV_TIP, (int)lround(y - l->out.y) - OV_TIP);
    if ((alpha == l->drawn_alpha && !l->pulse_at) || ov_draw_cursor(w, l, alpha, now)) l->drawn_alpha = alpha;
    WAY_SEND(w, l->base, 6);
    return 16;
}

static bool ov_read(void) {
    Way *w = &g_ov.way;
    struct pollfd p = {.fd = w->fd, .events = POLLIN};
    while (poll(&p, 1, 0) > 0) {
        WayEvent e;
        if (!way_event(w, &e, now_ms_monotonic() + 1000)) return false;
        for (int i = 0; i < OV_LANES; i++) {
            OvLane *l = &g_ov.lanes[i];
            if (!l->live) continue;
            for (int b = 0; b < OV_FRAMES; b++)
                if (e.id == l->cursor.buffers[b] && !e.op) l->cursor.busy[b] = false;
            if (e.id != l->layer) continue;
            if (e.op == 1) {
                ov_drop(l);
                continue;
            }
            WAY_SEND(w, l->layer, 6, e.args[0]);
            if (e.args[1] && e.args[2]) WAY_SEND(w, l->view, 2, e.args[1], e.args[2]);
            if (!l->mapped) {
                OvPart clear = {0};
                if (!ov_pixels(w, &clear, 1, 1, 1)) return false;
                l->clear = clear.buffers[0];
                munmap(clear.pixels, clear.bytes); // zeroes: a clear pixel
                WAY_SEND(w, l->base, 1, l->clear, 0, 0);
                l->mapped = true;
                l->drawn_alpha = -1;
            }
            WAY_SEND(w, l->base, 6);
        }
    }
    return !w->bad;
}

static bool ov_wanted(void) {
    const char *off = getenv("DIRI_CUA_NO_CURSOR");
    if (off && *off) return false;
    LinuxRoutes r;
    linux_detect_routes(&r);
    return r.wm == LINUX_WM_HYPRLAND && r.input == LINUX_IN_WAYLAND;
}

static void ov_loop(void) {
    pthread_mutex_lock(&g_ov.mu);
    g_ov.wake = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
    __atomic_store_n(&g_ov.running, g_ov.wake >= 0, __ATOMIC_RELEASE);
    pthread_mutex_unlock(&g_ov.mu);
    (void)atspi_is_available(); // asked once a process; better here than in the first action
    int64_t followed = 0;
    int sleep_ms = 0; // an action may have come before the loop
    while (g_ov.wake >= 0) {
        struct pollfd p[2] = {{.fd = g_ov.wake, .events = POLLIN}, {.fd = g_ov.open ? g_ov.way.fd : -1, .events = POLLIN}};
        poll(p, 2, sleep_ms);
        uint64_t rung;
        if (read(g_ov.wake, &rung, sizeof(rung)) < 0 && errno != EAGAIN && errno != EINTR) break;
        OvAsk asks[OV_LANES];
        pthread_mutex_lock(&g_ov.mu);
        bool quit = g_ov.quit;
        memcpy(asks, g_ov.asks, sizeof(asks));
        memset(g_ov.asks, 0, sizeof(g_ov.asks));
        pthread_mutex_unlock(&g_ov.mu);
        if (quit) break;
        int64_t now = now_ms_monotonic();
        for (int i = 0; i < OV_LANES; i++)
            if (asks[i].wanted) ov_take(&g_ov.lanes[i], &asks[i], now);
        sleep_ms = -1;
        if (!g_ov.open) continue;
        if (!ov_read()) {
            ov_close(); // the compositor hung up; the next action starts over
            continue;
        }
        if (now - followed >= 250) {
            ov_follow();
            followed = now;
        }
        int live = 0;
        sleep_ms = 250;
        for (int i = 0; i < OV_LANES; i++) {
            if (!g_ov.lanes[i].live) continue;
            int ms = ov_step(&g_ov.lanes[i], now);
            if (g_ov.lanes[i].live) live++;
            if (ms < sleep_ms) sleep_ms = ms;
        }
        if (!live || g_ov.way.bad) {
            ov_close();
            sleep_ms = -1;
        }
    }
    ov_close();
    pthread_mutex_lock(&g_ov.mu);
    __atomic_store_n(&g_ov.running, false, __ATOMIC_RELEASE);
    if (g_ov.wake >= 0) close(g_ov.wake);
    g_ov.wake = -1;
    pthread_mutex_unlock(&g_ov.mu);
}

// On the caller's thread, which owns the window cache.
static void ov_ask(const CuaCursorOverlayEvent *ev) {
    if (!ev || ev->agent_slot >= OV_LANES) return;
    OvAsk a = {.wanted = true, .hide = ev->kind == CUA_MOTION_HIDE, .rgba = ev->rgba | 255, .kind = ev->kind, .at = now_ms_monotonic()};
    if (!a.hide) {
        CuaWindowInfo info;
        if (!cua_hal_get_window_info(ev->window_id, &info)) return;
        const WlWindowEntry *e = wl_find_cached(ev->window_id);
        if (!e || !e->tile_visible) return;
        copy_str(a.address, sizeof(a.address), e->native_handle);
        a.win = (CuaTrackRect){info.x, info.y, info.w, info.h};
        a.x = info.x + way_pixel(ev->norm_x, info.w);
        a.y = info.y + way_pixel(ev->norm_y, info.h);
    }
    pthread_mutex_lock(&g_ov.mu);
    g_ov.asks[ev->agent_slot] = a;
    uint64_t one = 1;
    if (g_ov.wake >= 0 && write(g_ov.wake, &one, sizeof(one)) < 0) { /* already rung */ }
    pthread_mutex_unlock(&g_ov.mu);
}
static void ov_quit(void) {
    pthread_mutex_lock(&g_ov.mu);
    g_ov.quit = true;
    uint64_t one = 1;
    if (g_ov.wake >= 0 && write(g_ov.wake, &one, sizeof(one)) < 0) { /* already rung */ }
    pthread_mutex_unlock(&g_ov.mu);
}
