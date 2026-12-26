// Plain C both native halves include: platform_macos.m and src/plat/plat_common.c.

// ── Frame pacing decisions (pure; unit-tested in pacing_tests.odin) ──
// Input (scroll, pointer, drag) holds the display link at the display's full rate for this long
// after the last event. Without it every input frame dropped the link back to the ambient rate
// (20 Hz for the working spinner), and the next scroll event waited for that slow vsync grid:
// scroll ran at 8 ms / 25-50 ms alternating intervals while an agent was working.
#define DIRI_INPUT_HOLD_MS 250.0

int32_t diri_pacing_link_fps(bool needs_frame, bool want_anim, int32_t anim_fps, int32_t display_fps, double ms_since_input) {
    if (!needs_frame && !want_anim) return 0; // idle: the link pauses on its next tick
    if (needs_frame || ms_since_input < DIRI_INPUT_HOLD_MS) return display_fps;
    return anim_fps < display_fps ? anim_fps : display_fps;
}

int32_t diri_pacing_on_tick(bool needs_frame, bool want_anim, int32_t anim_fps, int32_t display_fps, double ms_since_frame) {
    if (needs_frame) return DIRI_TICK_INPUT;
    if (!want_anim) return DIRI_TICK_PAUSE;
    if (anim_fps < display_fps && anim_fps > 0) {
        // The link may run at the full rate (input hold) while only an ambient animation wants
        // frames: keep that animation at its own rate instead of rendering every vsync.
        double period = 1000.0 / (double)anim_fps;
        double half_vsync = 500.0 / (double)display_fps;
        if (ms_since_frame < period - half_vsync) return DIRI_TICK_SKIP;
    }
    return DIRI_TICK_ANIM;
}

double diri_pacing_input_delay_ms(int32_t link_fps, bool link_running, int32_t display_fps, double ms_since_frame) {
    // A paused link resumes at the full rate and a full-rate link fires within one vsync.
    if (!link_running || link_fps >= display_fps) return -1.0;
    // A slow (ambient) link would make the input wait up to a whole ambient period, and a rate
    // change only takes effect after its next tick. Render directly, at most once per vsync.
    double vsync = 1000.0 / (double)(display_fps > 0 ? display_fps : 60);
    if (ms_since_frame >= vsync) return 0.0;
    return vsync - ms_since_frame;
}

// Direct interactive user input arriving while the display link is paused (idle, empty GPU queue):
// submit immediately if at least one full vsync has elapsed since the previous frame, avoiding a
// 1-vsync wake wait before CADisplayLink ticks.
bool diri_pacing_wake_immediate(bool link_running, int32_t display_fps, double ms_since_frame) {
    if (link_running) return false;
    double vsync = 1000.0 / (double)(display_fps > 0 ? display_fps : 60);
    return ms_since_frame >= vsync;
}

// Seconds the app's animations move on in this frame. Only an animation that was already running owes
// the time since the last frame. After an idle stretch, or a run of frames paced by an ambient loop
// that keeps its own clock (the working mark's 30 fps), nothing was moving: what starts now starts
// with one refresh. It used to be handed the whole gap, capped at 80 ms, and jumped 3 to 6 frames in.
float diri_pacing_dt(double since_s, bool was_animating, int32_t display_fps) {
    double step = 1.0 / (double)(display_fps > 0 ? display_fps : 60);
    if (since_s < 0.0 || since_s > 0.25) return (float)step; // the clock went back, or the app was held up
    if (!was_animating) return (float)(since_s < step ? since_s : step);
    return (float)(since_s < 0.08 ? since_s : 0.08);
}

// Estimates the display refresh rate from steady vsync-paced frame intervals (ms), for platforms
// where the window system doesn't report it (Linux under X11/XWayland). Locks on after 4 steady
// intervals agree within 12%, snapping to standard rates within 1.5%.
static int32_t diri_pacing_snap_hz(double hz) {
    static const int32_t std_hz[] = {30, 50, 60, 75, 90, 100, 120, 144, 165, 180, 240, 300, 360, 480};
    for (size_t i = 0; i < sizeof std_hz / sizeof std_hz[0]; i++) {
        if (fabs(hz - (double)std_hz[i]) <= (double)std_hz[i] * 0.015) return std_hz[i];
    }
    int32_t r = (int32_t)lround(hz);
    return r < 24 ? 24 : r > 1000 ? 1000 : r;
}

int32_t diri_pacing_probe_hz(DiriHzProbe *p, float interval_ms, int32_t current_hz) {
    if (!p || !(interval_ms >= 1.0f && interval_ms <= 42.0f)) {
        if (p) p->n = 0;
        return current_hz;
    }
    if (p->n < 0 || p->n >= 4) p->n = 0;
    if (p->n > 0) {
        float ref = p->buf[0];
        if (fabsf(interval_ms - ref) > ref * 0.12f) {
            p->buf[0] = interval_ms;
            p->n = 1;
            return current_hz;
        }
    }
    p->buf[p->n++] = interval_ms;
    if (p->n < 4) return current_hz;
    float a[4] = {p->buf[0], p->buf[1], p->buf[2], p->buf[3]};
    for (int i = 0; i < 4; i++) {
        for (int j = i + 1; j < 4; j++) {
            if (a[j] < a[i]) { float t = a[i]; a[i] = a[j]; a[j] = t; }
        }
    }
    double med = ((double)a[1] + (double)a[2]) * 0.5;
    p->n = 0;
    return diri_pacing_snap_hz(1000.0 / med);
}

// ── Events waiting for a frame (frame_clock_tests.odin) ──
#define DIRI_EVQ_FIRST 64
#define DIRI_EVQ_MAX 16384 // ~1.8 MB; reached only if frames stop for good

// What a press, a key or a drag is waiting for: losing one leaves it held down.
static bool evq_ends_something(const DiriEvent *e) {
    return e->kind == DIRI_EV_MOUSE_UP || e->kind == DIRI_EV_KEY_UP || e->kind == DIRI_EV_DRAG_LEAVE ||
           (e->kind == DIRI_EV_MAGNIFY && (e->key & 4)) ||
           (e->kind == DIRI_EV_SCROLL && (e->phase == DIRI_SCROLL_PHASE_ENDED || e->phase == DIRI_SCROLL_PHASE_CANCELLED));
}

DiriEvent *diri_evq_push(DiriEvQueue *q, int32_t kind) {
    int w = q->write;
    if (q->n >= q->cap[w]) {
        int32_t cap = q->cap[w] ? q->cap[w] * 2 : DIRI_EVQ_FIRST;
        DiriEvent *p = cap <= DIRI_EVQ_MAX ? realloc(q->buf[w], sizeof(DiriEvent) * (size_t)cap) : NULL;
        if (p) {
            q->buf[w] = p;
            q->cap[w] = cap;
        } else if (q->cap[w] == 0) {
            abort(); // out of memory for 7 KB
        } else { // full for good: the oldest that ends nothing makes room
            int32_t i = 0;
            while (i < q->n - 1 && evq_ends_something(&q->buf[w][i])) i++;
            memmove(&q->buf[w][i], &q->buf[w][i + 1], sizeof(DiriEvent) * (size_t)(q->n - 1 - i));
            q->n--;
        }
    }
    DiriEvent *e = &q->buf[w][q->n++];
    *e = (DiriEvent){.kind = kind, .timestamp_s = diri_os_media_time()};
    return e;
}

DiriEvent *diri_evq_last(DiriEvQueue *q, int32_t kind) {
    DiriEvent *e = q->n > 0 ? &q->buf[q->write][q->n - 1] : NULL;
    return e && e->kind == kind ? e : NULL;
}

const DiriEvent *diri_evq_take(DiriEvQueue *q, int32_t *n) {
    const DiriEvent *e = q->buf[q->write];
    *n = q->n;
    q->write ^= 1;
    q->n = 0;
    return e;
}

DiriEvQueue *diri_evq_new(void) { return calloc(1, sizeof(DiriEvQueue)); }
void diri_evq_free(DiriEvQueue *q) {
    if (!q) return;
    free(q->buf[0]);
    free(q->buf[1]);
    free(q);
}

bool diri_pacing_drain(double wait_ms, double work_ms, double vsync_ms, double ms_since_drain) {
    // A frame that waited for a drawable found the queue full: an earlier frame ran late and every
    // one since has been blocked here and shown a refresh later than it could be. That lasts until
    // the motion stops. Sitting out one refresh empties the queue, and the frame already queued
    // fills the gap on screen. When the work itself doesn't fit in a refresh the wait is real
    // and skipping would only lower the rate.
    return wait_ms > vsync_ms * 0.5 && work_ms < vsync_ms * 0.7 && ms_since_drain > 100.0;
}

// Where a ⌘ key equivalent goes before AppKit's menu pass. 1 = the app (keyDown on the Metal view),
// 0 = let AppKit continue: a focused web view gets its own editing keys, then the menu bar handles
// the standard shortcuts (Edit items target the first responder, so ⌘C/⌘V/⌘X/⌘A/⌘Z reach whichever
// surface has focus). Pure so it is unit-tested.
int32_t diri_key_equivalent_route(int32_t key, uint32_t mods, uint32_t ch, bool web_focused) {
    if (!(mods & 8)) return 0;
    bool app_global = (key >= DIRI_KEY_1 && key <= DIRI_KEY_9) ||
                      key == DIRI_KEY_W ||
                      key == DIRI_KEY_LBRACKET || key == DIRI_KEY_RBRACKET ||
                      key == DIRI_KEY_EQUAL || key == DIRI_KEY_MINUS || key == DIRI_KEY_0 ||
                      ch == '+' || ch == '=' || ch == '-' || ch == '_' || ch == '0' ||
                      ((mods == 8 || mods == (8 | 4)) && (key == DIRI_KEY_UP || key == DIRI_KEY_DOWN)); // previous / next session
    if (app_global) return 1;
    // ⌘. is macOS's own Cancel, and would never get here. Keys go by their place: on Dvorak this one is V.
    if (mods == 8 && key == DIRI_KEY_PERIOD && ch == '.') return 1;
    if (web_focused) return 0;
    bool text_nav = key == DIRI_KEY_ENTER || key == DIRI_KEY_BACKSPACE || key == DIRI_KEY_DELETE ||
                    key == DIRI_KEY_LEFT || key == DIRI_KEY_RIGHT || key == DIRI_KEY_UP || key == DIRI_KEY_DOWN ||
                    key == DIRI_KEY_HOME || key == DIRI_KEY_END;
    return text_nav ? 1 : 0;
}

// ── Window Frame Persistence (~/.diri-odin/window.json) & Screen Clamping ───

DiriScreenRect diri_clamp_window_frame(
    DiriScreenRect desired,
    const DiriScreenRect *screens,
    int32_t screen_count,
    float min_w,
    float min_h
) {
    DiriScreenRect out = desired;
    if (!isfinite(out.w) || out.w < min_w) out.w = min_w;
    if (!isfinite(out.h) || out.h < min_h) out.h = min_h;
    if (!isfinite(out.x)) out.x = 0.0f;
    if (!isfinite(out.y)) out.y = 0.0f;
    if (!screens || screen_count <= 0) return out;

    int32_t best_idx = -1;
    double best_area = 0.0;
    for (int32_t i = 0; i < screen_count; i++) {
        DiriScreenRect s = screens[i];
        if (s.w <= 0.0f || s.h <= 0.0f) continue;
        float ix0 = fmaxf(out.x, s.x);
        float iy0 = fmaxf(out.y, s.y);
        float ix1 = fminf(out.x + out.w, s.x + s.w);
        float iy1 = fminf(out.y + out.h, s.y + s.h);
        if (ix1 > ix0 && iy1 > iy0) {
            double area = (double)(ix1 - ix0) * (double)(iy1 - iy0);
            if (area > best_area) {
                best_area = area;
                best_idx = i;
            }
        }
    }

    if (best_idx < 0) {
        // Off-screen (e.g. unplugged external monitor): center safely on primary screen[0]!
        DiriScreenRect s = screens[0];
        if (s.w > 0.0f && out.w > s.w) out.w = s.w;
        if (s.h > 0.0f && out.h > s.h) out.h = s.h;
        out.x = floorf(s.x + (s.w - out.w) * 0.5f);
        out.y = floorf(s.y + (s.h - out.h) * 0.5f);
        return out;
    }

    DiriScreenRect target = screens[best_idx];
    if (out.w > target.w) out.w = target.w;
    if (out.h > target.h) out.h = target.h;
    if (out.x < target.x) out.x = target.x;
    if (out.y < target.y) out.y = target.y;
    if (out.x + out.w > target.x + target.w) out.x = target.x + target.w - out.w;
    if (out.y + out.h > target.y + target.h) out.y = target.y + target.h - out.h;
    out.x = floorf(out.x);
    out.y = floorf(out.y);
    out.w = floorf(out.w);
    out.h = floorf(out.h);
    return out;
}

static bool extract_json_float(const char *json, const char *key, float *out_val) {
    if (!json || !key || !out_val) return false;
    char pat[64];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *p = strstr(json, pat);
    if (!p) return false;
    p += strlen(pat);
    while (*p == ' ' || *p == '\t' || *p == ':') p++;
    char *end = NULL;
    double v = strtod(p, &end);
    if (end == p || !isfinite(v)) return false;
    *out_val = (float)v;
    return true;
}

static bool extract_json_bool(const char *json, const char *key, bool fallback) {
    if (!json || !key) return fallback;
    char pat[64];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *p = strstr(json, pat);
    if (!p) return fallback;
    p += strlen(pat);
    while (*p == ' ' || *p == '\t' || *p == ':') p++;
    if (strncmp(p, "true", 4) == 0) return true;
    if (strncmp(p, "false", 5) == 0) return false;
    return fallback;
}

bool diri_parse_window_frame_json(
    const char *json,
    DiriScreenRect *out_rect,
    bool *out_zoomed,
    bool *out_fullscreen
) {
    if (!json || !out_rect) return false;
    DiriScreenRect r = {0};
    if (!extract_json_float(json, "x", &r.x)) return false;
    if (!extract_json_float(json, "y", &r.y)) return false;
    if (!extract_json_float(json, "w", &r.w)) return false;
    if (!extract_json_float(json, "h", &r.h)) return false;
    if (r.w < 200.0f || r.h < 200.0f || r.w > 16384.0f || r.h > 16384.0f) return false;
    *out_rect = r;
    if (out_zoomed) *out_zoomed = extract_json_bool(json, "zoomed", false);
    if (out_fullscreen) *out_fullscreen = extract_json_bool(json, "fullscreen", false);
    return true;
}

int32_t diri_format_window_frame_json(
    DiriScreenRect rect,
    bool zoomed,
    bool fullscreen,
    char *out_buf,
    int32_t cap
) {
    if (!out_buf || cap <= 1) return 0;
    int n = snprintf(
        out_buf, (size_t)cap,
        "{\"x\":%.0f,\"y\":%.0f,\"w\":%.0f,\"h\":%.0f,\"zoomed\":%s,\"fullscreen\":%s}\n",
        (double)roundf(rect.x), (double)roundf(rect.y),
        (double)roundf(rect.w), (double)roundf(rect.h),
        zoomed ? "true" : "false",
        fullscreen ? "true" : "false"
    );
    if (n < 0) return 0;
    if (n >= cap) return cap - 1;
    return (int32_t)n;
}
