// The Linux and Windows halves share everything that isn't a window, a renderer or a font library:
// the glyph and image atlases, the event queue, timers, background work, descriptor watches and the
// off-screen renderer. platform_macos.m is the same list on macOS.

#include "plat.h"
#include "plat_thread.h"
#ifdef _WIN32
#include "win_io.h"
#endif

#include <ctype.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>

#include "../native_shared.inc.h"

#define STBI_NO_HDR
#define STBI_NO_LINEAR
#define STBI_NO_PSD
#define STBI_NO_PIC
#define STBI_NO_PNM
#define STBI_NO_TGA
#define STB_IMAGE_STATIC
#define STB_IMAGE_IMPLEMENTATION
#include "stb_image.h"
#define STB_IMAGE_RESIZE_STATIC
#define STB_IMAGE_RESIZE_IMPLEMENTATION
#include "stb_image_resize2.h"
#define STB_IMAGE_WRITE_STATIC
#define STB_IMAGE_WRITE_IMPLEMENTATION
#include "stb_image_write.h"

#define TABLE_BITS 14
#define TABLE_CAP (1 << TABLE_BITS)

// ── Clock, scale ─────────────────────────────────────────────────────────────

static double g_start_ms;
static float g_dev_scale = 1.0f, g_zoom = 1.0f, g_zoom_next = 1.0f, g_scale = 1.0f;
static uint32_t g_serial;
static void atlas_reset(void);

double plat_now_ms(void) {
#ifdef _WIN32
    static LARGE_INTEGER f;
    if (!f.QuadPart) QueryPerformanceFrequency(&f);
    LARGE_INTEGER t;
    QueryPerformanceCounter(&t);
    return (double)t.QuadPart * 1000.0 / (double)f.QuadPart;
#else
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec * 1000.0 + (double)t.tv_nsec / 1e6;
#endif
}

__attribute__((constructor)) static void start_clock(void) { g_start_ms = plat_now_ms(); }

double diri_os_uptime_ms(void) { return plat_now_ms() - g_start_ms; }
double diri_os_media_time(void) { return plat_now_ms() / 1000.0; }
static double g_frame_s; // the frame being built; 0 outside one
double diri_os_frame_time(void) { return g_frame_s > 0 ? g_frame_s : diri_os_media_time(); }

static void rescale(void) {
    float s = g_dev_scale * g_zoom;
    if (fabsf(s - g_scale) < 0.0001f) return;
    g_scale = s;
    atlas_reset(); // glyphs and icons are drawn for one pixel scale
}

void plat_set_scale(float s) { g_dev_scale = s > 0 ? s : 1.0f; rescale(); }
float plat_zoom(void) { return g_zoom; }
float diri_os_pixel_scale(void) { return g_scale; }
float diri_os_get_ui_zoom(void) { return g_zoom_next; }
void diri_os_set_ui_zoom(float z) {
    z = z < 0.7f ? 0.7f : z > 1.6f ? 1.6f : z;
    if (fabsf(z - g_zoom_next) < 0.001f) return;
    g_zoom_next = z;
    diri_os_request_render();
}

// ── Atlases ──────────────────────────────────────────────────────────────────

typedef struct { uint64_t key; DiriGlyph glyph; } GlyphEntry;
typedef struct { int32_t x, y, row_h; } Shelf;

#define GLYPHS_MAX (TABLE_CAP * 3 / 4)
// Glyphs lie in the order they were first drawn, so the few hundred in use share a few pages
// instead of being spread over 768 KB.
static GlyphEntry g_glyphs[GLYPHS_MAX];
static uint16_t g_glyph_at[TABLE_CAP]; // by the key's hash: 1 + where it is in g_glyphs, 0 for none
static uint32_t g_glyph_count, g_gen = 1;
static Shelf g_shelf = {1, 1, 0};
#define MAX_IMG_SHELVES 128
typedef struct { int32_t y, h, x; } ImgShelf;
typedef struct { ImgShelf s[MAX_IMG_SHELVES]; int32_t n, top; } ImgShelfSet;
static ImgShelfSet g_img_shelves = { .n = 0, .top = 1 };
static uint64_t g_img_use_serial = 0;
static bool g_gfx;
static bool g_prelaying; // plat_prelayout: glyphs are made, and kept until the device takes them
static int32_t g_img_size; // the image texture's side now: 0 until there is an image, then 1024, doubled when full

static bool shelf_put(Shelf *s, int32_t w, int32_t h, int32_t gap, int32_t limit) { // false: it started over
    bool ok = true;
    if (s->x + w + gap >= limit) { s->x = 1; s->y += s->row_h + gap; s->row_h = 0; }
    if (s->y + h + gap >= limit) { *s = (Shelf){1, 1, 0}; ok = false; }
    return ok;
}

static void shelf_took(Shelf *s, int32_t w, int32_t h, int32_t gap) {
    s->x += w + gap;
    if (h > s->row_h) s->row_h = h;
}

static void atlas_reset(void) {
    memset(g_glyph_at, 0, sizeof g_glyph_at);
    g_glyph_count = 0;
    g_shelf = (Shelf){1, 1, 0};
    g_gen++;
    if (g_gfx) gfx_upload(0, 0, 0, PLAT_ATLAS, PLAT_ATLAS, NULL);
}

uint32_t diri_os_atlas_gen(void) { return g_gen; }

// Where the place of `key` is written, 0 if it has none yet.
static uint16_t *glyph_slot(uint64_t key) {
    uint32_t i = (uint32_t)((key * 11400714819323198485ULL) >> (64 - TABLE_BITS));
    for (;; i++) {
        uint16_t *at = &g_glyph_at[i & (TABLE_CAP - 1)];
        if (!*at || g_glyphs[*at - 1].key == key) return at;
    }
}

static const DiriGlyph *glyph_find(uint64_t key) {
    uint16_t at = *glyph_slot(key);
    return at ? &g_glyphs[at - 1].glyph : NULL;
}

static DiriGlyph glyph_fill(uint64_t key, DiriGlyph g) {
    uint16_t *at = glyph_slot(key);
    if (!*at) *at = (uint16_t)++g_glyph_count;
    g_glyphs[*at - 1] = (GlyphEntry){key, g};
    return g;
}

static DiriGlyph coverage_put(const uint8_t *px, int32_t w, int32_t h) {
    if (!shelf_put(&g_shelf, w, h, 1, PLAT_ATLAS)) atlas_reset();
    gfx_upload(0, g_shelf.x, g_shelf.y, w, h, px);
    DiriGlyph g = {
        .u0 = (float)g_shelf.x / PLAT_ATLAS, .v0 = (float)g_shelf.y / PLAT_ATLAS,
        .u1 = (float)(g_shelf.x + w) / PLAT_ATLAS, .v1 = (float)(g_shelf.y + h) / PLAT_ATLAS,
        .w = (float)w / g_scale, .h = (float)h / g_scale,
    };
    shelf_took(&g_shelf, w, h, 1);
    return g;
}

static bool img_shelves_alloc(ImgShelfSet *set, int32_t pw, int32_t ph, int32_t limit, int32_t *ox, int32_t *oy) {
    if (pw + 3 >= limit || ph + 3 >= limit) return false;
    int best = -1;
    int32_t best_diff = 0x7fffffff;
    int32_t tight_cap = ph <= 64 ? 96 : ph * 2;
    for (int i = 0; i < set->n; i++) {
        ImgShelf *sh = &set->s[i];
        if (sh->h >= ph && sh->h <= tight_cap && sh->x + pw + 2 < limit) {
            int32_t diff = sh->h - ph;
            if (diff < best_diff) { best_diff = diff; best = i; }
        }
    }
    if (best >= 0) {
        ImgShelf *sh = &set->s[best];
        *ox = sh->x;
        *oy = sh->y;
        sh->x += pw + 2;
        return true;
    }
    if (set->n < MAX_IMG_SHELVES && set->top + ph + 2 < limit) {
        ImgShelf *sh = &set->s[set->n++];
        sh->y = set->top;
        sh->h = ph;
        sh->x = 1 + pw + 2;
        set->top += ph + 2;
        *ox = 1;
        *oy = sh->y;
        return true;
    }
    for (int i = 0; i < set->n; i++) {
        ImgShelf *sh = &set->s[i];
        if (sh->h >= ph && sh->x + pw + 2 < limit) {
            int32_t diff = sh->h - ph;
            if (diff < best_diff) { best_diff = diff; best = i; }
        }
    }
    if (best >= 0) {
        ImgShelf *sh = &set->s[best];
        *ox = sh->x;
        *oy = sh->y;
        sh->x += pw + 2;
        return true;
    }
    return false;
}

static bool images_compact_for(int32_t new_w, int32_t new_h, int32_t *out_x, int32_t *out_y);
static void images_forget_ready(void);
static bool g_images_lost; // an image was put in the atlas before there was a device (plat_prelayout)

// Room for w x h in the image atlas: a bigger texture while there is one to have, since 4096 x 4096
// is 64 MB and a few project icons need 1. Places are fractions of the full size at every size, so
// what was drawn stays where it was. false: there is no room.
static bool image_room(int32_t w, int32_t h, int32_t *ax, int32_t *ay) {
    for (;;) {
        if (g_img_size > 0 && img_shelves_alloc(&g_img_shelves, w, h, g_img_size, ax, ay)) return true;
        int32_t size = g_img_size ? g_img_size * 2 : 1024;
        if (size > PLAT_IMG_ATLAS || !gfx_images(size)) return false;
        g_img_size = size;
    }
}

// Allocates a spot in the shared image atlas. When full, compacts by evicting only cold LRU
// images and re-uploading the surviving ones in place so active images never flash to placeholders.
static void image_put(const uint8_t *rgba, int32_t w, int32_t h, float uv[4]) {
    if (!g_gfx) g_images_lost = true;
    int32_t ax = 1, ay = 1;
    if (!image_room(w, h, &ax, &ay)) {
        if (!images_compact_for(w, h, &ax, &ay)) {
            g_img_shelves = (ImgShelfSet){ .n = 0, .top = 1 };
            images_forget_ready();
            atlas_reset();
            (void)img_shelves_alloc(&g_img_shelves, w, h, g_img_size ? g_img_size : PLAT_IMG_ATLAS, &ax, &ay);
        }
    }
    gfx_upload(1, ax, ay, w, h, rgba);
    uv[0] = (float)ax / PLAT_IMG_ATLAS;
    uv[1] = (float)ay / PLAT_IMG_ATLAS;
    uv[2] = (float)(ax + w) / PLAT_IMG_ATLAS;
    uv[3] = (float)(ay + h) / PLAT_IMG_ATLAS;
}

static DiriGlyph glyph_get(uint32_t face, uint32_t id, float pt, int32_t phase) {
    uint64_t size_q = (uint64_t)(pt * 8.0f + 0.5f) & 0xFFF;
    uint64_t key = ((uint64_t)(face & 0xFFF) << 46) | ((uint64_t)(id & 0xFFFFFFF) << 18) | (size_q << 6) | (uint64_t)(phase & 3);
    const DiriGlyph *have = glyph_find(key);
    if (have) return *have;
    if (g_glyph_count >= GLYPHS_MAX) atlas_reset(); // before its picture goes in
    PlatBitmap b = {0};
    DiriGlyph g = {0};
    if (txt_raster(face, id, pt, g_scale, phase, &b) && b.w > 0 && b.h > 0 && b.px) {
        if (b.color) {
            float uv[4];
            image_put(b.px, b.w, b.h, uv);
            // u0 below zero marks a colour glyph: it lives in the image atlas.
            g = (DiriGlyph){.u0 = -(uv[0] + 1.0f), .v0 = uv[1], .u1 = uv[2], .v1 = uv[3], .w = (float)b.w / g_scale, .h = (float)b.h / g_scale};
        } else {
            g = coverage_put(b.px, b.w, b.h);
        }
        g.bearing_x = (float)b.left / g_scale;
        g.bearing_y = (float)b.top / g_scale;
    }
    free(b.px);
    return glyph_fill(key, g);
}

static bool icon_get(bool logo, int32_t id, float pt, DiriGlyph *out) {
    if (!out || !(g_gfx || g_prelaying) || pt < 4.0f) return false;
    uint64_t size_q = (uint64_t)(pt * 8.0f + 0.5f) & 0xFFF;
    uint64_t key = (1ULL << 62) | (logo ? 1ULL << 61 : 0) | ((uint64_t)(id & 0xFF) << 18) | (size_q << 6);
    const DiriGlyph *have = glyph_find(key);
    if (have) { *out = *have; return true; }
    if (g_glyph_count >= GLYPHS_MAX) atlas_reset();
    int32_t px = (int32_t)ceilf(pt * g_scale);
    px = px < 8 ? 8 : px > 128 ? 128 : px;
    uint8_t *cov = malloc((size_t)(px * px));
    if (!cov) return false;
    icons_raster(logo, id, px, cov);
    *out = glyph_fill(key, coverage_put(cov, px, px));
    free(cov);
    return true;
}

bool diri_os_agent_logo(int32_t id, float pt, DiriGlyph *out) { return icon_get(true, id, pt, out); }
bool diri_os_ui_icon(int32_t id, float pt, DiriGlyph *out) { return icon_get(false, id, pt, out); }

// ── Text ─────────────────────────────────────────────────────────────────────
// Shaped lines, found again by their bytes, size and style. Widths are asked for from any thread
// (wrapping, width_warm.odin), glyphs on the main one; one lock covers both.

#define LINE_CAP 8192
#define SHORT_LINE 128

typedef struct {
    uint64_t hash;
    int32_t len, n;    // n: -1 = only the width is known
    float width;
    PlatGlyph *glyphs; // n of them
} Line;

static Line g_lines[LINE_CAP];
static plat_mutex g_text_mu = PLAT_MUTEX_INIT;
static uint32_t g_term_font_gen = 1;
static uint32_t g_code_font_gen = 1;
static uint32_t g_ui_font_gen = 1;

static uint64_t line_hash(const char *s, int32_t len, float pt, int32_t style) {
    uint64_t h = 14695981039346656037ULL;
    h = (h ^ (uint64_t)(uint32_t)(pt * 8.0f + 0.5f)) * 1099511628211ULL;
    h = (h ^ (uint64_t)(uint32_t)style) * 1099511628211ULL;
    if (style == 10) h = (h ^ (uint64_t)g_term_font_gen) * 1099511628211ULL;
    else if (style == 3) h = (h ^ (uint64_t)g_code_font_gen) * 1099511628211ULL;
    else if (style != 6 && style != 7) h = (h ^ (uint64_t)g_ui_font_gen) * 1099511628211ULL;
    for (int32_t i = 0; i < len; i++) h = (h ^ (uint8_t)s[i]) * 1099511628211ULL;
    return h ? h : 1;
}

// Under g_text_mu. The glyphs stay valid until the next call.
static int32_t line_get(const char *s, int32_t len, float pt, int32_t style, const PlatGlyph **glyphs, float *width) {
    static PlatGlyph *big;
    static int32_t big_cap;
    uint64_t h = line_hash(s, len, pt, style);
    Line *e = NULL;
    if (len <= SHORT_LINE) {
        uint32_t base = (uint32_t)(h ^ (h >> 32));
        for (uint32_t i = 0; i < 4; i++) {
            Line *c = &g_lines[(base + i) & (LINE_CAP - 1)];
            if (c->hash == h && c->len == len) { *glyphs = c->glyphs; *width = c->width; return c->n; }
            if (!e || (e->hash && !c->hash)) e = c;
        }
        if (e->hash) e = &g_lines[(base + (g_serial & 3)) & (LINE_CAP - 1)];
    }
    if (big_cap < len * 2 + 16) {
        big_cap = len * 2 + 64;
        free(big);
        big = malloc(sizeof(PlatGlyph) * (size_t)big_cap);
    }
    int32_t n = txt_shape(s, len, pt, style, big, big_cap, width);
    *glyphs = big;
    if (e) {
        free(e->glyphs);
        *e = (Line){h, len, n, *width, malloc(sizeof(PlatGlyph) * (size_t)(n > 0 ? n : 1))};
        if (n > 0) memcpy(e->glyphs, big, sizeof(PlatGlyph) * (size_t)n);
        *glyphs = e->glyphs;
    }
    return n;
}

int32_t diri_os_shape_text(const char *s, int32_t len, float pt, int32_t style, float origin_x, DiriShapedGlyph *out, int32_t cap, float *out_width) {
    if (out_width) *out_width = 0;
    if (!s || len <= 0) return 0;
    const PlatGlyph *g;
    float w = 0;
    plat_lock(&g_text_mu);
    int32_t n = line_get(s, len, pt, style, &g, &w);
    if (out_width) *out_width = w;
    int32_t count = 0;
    if (out && cap > 0 && (g_gfx || g_prelaying)) {
        // The phase comes from the absolute position (platform.h): where the origin falls in its pixel.
        float o = origin_x * g_scale, f = o - floorf(o);
        for (int32_t i = 0; i < n && count < cap; i++) {
            float px = f + g[i].x * g_scale, ix = floorf(px); // quarter-pixel steps keep the kerning
            int32_t phase = (int32_t)floorf((px - ix) * 4.0f + 0.5f);
            if (phase >= 4) { phase = 0; ix += 1.0f; }
            DiriGlyph d = glyph_get(g[i].face, g[i].id, pt, phase);
            if (d.w <= 0 || d.h <= 0) continue;
            out[count++] = (DiriShapedGlyph){d.u0, d.v0, d.u1, d.v1, (ix - f) / g_scale + d.bearing_x, -g[i].y - d.bearing_y, d.w, d.h};
        }
    }
    plat_unlock(&g_text_mu);
    return count;
}

bool diri_os_width_warm(const char *s, int32_t len, float pt, int32_t style, bool glyphs) {
    (void)glyphs;
    if (!s || len <= 0 || len > SHORT_LINE) return false;
    const PlatGlyph *g;
    float w;
    plat_lock(&g_text_mu);
    line_get(s, len, pt, style, &g, &w);
    plat_unlock(&g_text_mu);
    return true;
}

float diri_os_line_height(float pt, int32_t style) { return txt_line_height(pt, style); }

void diri_os_set_terminal_font(const char *family) {
    plat_lock(&g_text_mu);
    bool changed = txt_set_terminal_font(family);
    if (changed) {
        g_term_font_gen++;
        atlas_reset();
    }
    plat_unlock(&g_text_mu);
    if (changed) diri_os_request_render();
}

void diri_os_set_code_font(const char *family) {
    plat_lock(&g_text_mu);
    bool changed = txt_set_code_font(family);
    if (changed) {
        g_code_font_gen++;
        atlas_reset();
    }
    plat_unlock(&g_text_mu);
    if (changed) diri_os_request_render();
}

void diri_os_set_ui_font(const char *family) {
    plat_lock(&g_text_mu);
    bool changed = txt_set_ui_font(family);
    if (changed) {
        g_ui_font_gen++;
        atlas_reset();
    }
    plat_unlock(&g_text_mu);
    if (changed) diri_os_request_render();
}
bool diri_os_add_ui_font(const void *data, int32_t len) { (void)data; (void)len; return false; } // the family must be installed here
void diri_os_set_custom_traffic_lights(bool custom) { (void)custom; }
void diri_os_set_hide_traffic_lights(bool hide) { (void)hide; }
void diri_os_window_caption_action(int32_t action) { (void)action; }

int32_t diri_os_list_fonts(char *out_buf, int32_t cap) {
    return txt_list_fonts(out_buf, cap);
}
// Shaping here costs microseconds a word, so nothing is drawn ahead or kept on disk.
void diri_os_glyphs_ahead(void) {}
int32_t diri_os_widths_load(const char *path) { (void)path; return 0; }
bool diri_os_widths_save(const char *path, int32_t min_new) { (void)path; (void)min_new; return false; }

// ── Background work and the main queue ───────────────────────────────────────

void diri_bg_temp_prepare(void); // bg_temp.odin
void *diri_bg_temp_detach(void);
void diri_bg_temp_release(void *p);

typedef struct Job { DiriVoidFn fn, done; void *ctx, *held; struct Job *next; } Job;
typedef struct { Job *head, *tail; } Jobs;

static plat_mutex g_job_mu = PLAT_MUTEX_INIT;
static plat_cond g_job_cv = PLAT_COND_INIT;
static Jobs g_jobs[2], g_main_jobs; // [1]: low priority
static int32_t g_workers, g_idle_workers;
static bool g_window_loop;
static plat_mutex g_hl_mu = PLAT_MUTEX_INIT;
static plat_cond g_hl_cv = PLAT_COND_INIT;
static bool g_hl_woken;

static void wake(void) {
    if (g_window_loop) { win_wake(); return; }
    plat_lock(&g_hl_mu);
    g_hl_woken = true;
    plat_signal(&g_hl_cv);
    plat_unlock(&g_hl_mu);
}

static void jobs_push(Jobs *q, Job *j) {
    j->next = NULL;
    if (q->tail) q->tail->next = j;
    else q->head = j;
    q->tail = j;
}

static Job *jobs_pop(Jobs *q) {
    Job *j = q->head;
    if (j && !(q->head = j->next)) q->tail = NULL;
    return j;
}

static PLAT_THREAD_FN worker(void *arg) {
    (void)arg;
    plat_lock(&g_job_mu);
    for (;;) {
        Job *j = jobs_pop(&g_jobs[0]);
        if (!j) j = jobs_pop(&g_jobs[1]);
        if (!j) {
            g_idle_workers++;
            bool signaled = plat_wait(&g_job_cv, &g_job_mu, 10000);
            g_idle_workers--;
            if (!signaled && !g_jobs[0].head && !g_jobs[1].head) break;
            continue;
        }
        plat_unlock(&g_job_mu);
        diri_bg_temp_prepare();
        j->fn(j->ctx);
        j->held = diri_bg_temp_detach();
        if (j->done) {
            plat_lock(&g_job_mu);
            jobs_push(&g_main_jobs, j);
            plat_unlock(&g_job_mu);
            wake();
        } else {
            diri_bg_temp_release(j->held);
            free(j);
        }
        plat_lock(&g_job_mu);
    }
    g_workers--;
    plat_unlock(&g_job_mu);
    return PLAT_THREAD_END;
}

static void dispatch(int32_t low, DiriVoidFn fn, DiriVoidFn done, void *ctx) {
    if (!fn) return;
    Job *j = calloc(1, sizeof *j);
    *j = (Job){fn, done, ctx, NULL, NULL};
    plat_lock(&g_job_mu);
    jobs_push(&g_jobs[low], j);
    bool start = g_idle_workers == 0 && g_workers < 32;
    if (start) g_workers++;
    else plat_signal(&g_job_cv);
    plat_unlock(&g_job_mu);
    if (start) plat_thread(worker, NULL);
}

void diri_os_dispatch_async_bg(DiriVoidFn fn, DiriVoidFn done, void *ctx) { dispatch(0, fn, done, ctx); }
void diri_os_dispatch_async_low(DiriVoidFn fn, DiriVoidFn done, void *ctx) { dispatch(1, fn, done, ctx); }

static void run_main_jobs(void) {
    for (;;) {
        plat_lock(&g_job_mu);
        Job *j = jobs_pop(&g_main_jobs);
        plat_unlock(&g_job_mu);
        if (!j) return;
        j->done(j->ctx);
        diri_bg_temp_release(j->held);
        free(j);
    }
}

// ── Descriptor watches ───────────────────────────────────────────────────────
// One thread sleeps on the daemon's socket and every terminal's. Terminal output is read there and
// kept until a frame takes it, so a chatty program never waits for the window.

#define MAX_WATCHES 32
#define PENDING_CAP (4u << 20)

typedef struct { int32_t fd; bool eof; uint8_t *buf; size_t head, len, cap; } Watch;

static Watch g_watch[MAX_WATCHES];
static plat_mutex g_watch_mu = PLAT_MUTEX_INIT;
static int32_t g_watch_wake[2] = {-1, -1};
static int32_t g_main_fd = -1;
static bool g_main_armed, g_main_ready, g_term_ready; // under g_watch_mu
static int32_t g_reading = -1;                        // the fd being read with the lock let go
static DiriPumpFn g_pump_fn, g_term_pump_fn;

void diri_os_set_pump_fn(DiriPumpFn fn) { g_pump_fn = fn; }
void diri_os_set_term_pump_fn(DiriPumpFn fn) { g_term_pump_fn = fn; }

static Watch *watch_find(int32_t fd) {
    for (int i = 0; i < MAX_WATCHES; i++) if (g_watch[i].cap && g_watch[i].fd == fd) return &g_watch[i];
    return NULL;
}

static bool watch_append(Watch *w, const uint8_t *p, size_t n) {
    if (w->head && w->len + n > w->cap) {
        memmove(w->buf, w->buf + w->head, w->len - w->head);
        w->len -= w->head;
        w->head = 0;
    }
    if (w->len + n > w->cap) {
        size_t cap = w->cap * 2;
        while (cap < w->len + n) cap *= 2;
        uint8_t *b = realloc(w->buf, cap);
        if (!b) return false;
        w->buf = b;
        w->cap = cap;
    }
    memcpy(w->buf + w->len, p, n);
    w->len += n;
    return true;
}

static PLAT_THREAD_FN watch_main(void *arg) {
    (void)arg;
    static uint8_t chunk[65536];
    for (;;) {
        int32_t fds[MAX_WATCHES + 2], n = 0;
        uint8_t ready[MAX_WATCHES + 2];
        plat_lock(&g_watch_mu);
        fds[n++] = g_watch_wake[0];
        int32_t main_at = -1;
        if (g_main_fd >= 0 && g_main_armed) { main_at = n; fds[n++] = g_main_fd; }
        for (int i = 0; i < MAX_WATCHES; i++)
            if (g_watch[i].cap && !g_watch[i].eof && g_watch[i].len - g_watch[i].head < PENDING_CAP) fds[n++] = g_watch[i].fd;
        plat_unlock(&g_watch_mu);
        if (diri_fd_poll(fds, n, -1, ready) < 0) { diri_sleep_ms(5); continue; }
        if (ready[0]) diri_fd_read_nonblock(fds[0], chunk, sizeof chunk);
        bool tell = false;
        for (int32_t i = 1; i < n; i++) {
            if (!ready[i]) continue;
            plat_lock(&g_watch_mu);
            if (i == main_at) {
                if (g_main_fd == fds[i]) { g_main_armed = false; g_main_ready = true; tell = true; }
                plat_unlock(&g_watch_mu);
                continue;
            }
            for (;;) {
                Watch *w = watch_find(fds[i]);
                if (!w || w->eof || w->len - w->head >= PENDING_CAP) { plat_unlock(&g_watch_mu); break; }
                g_reading = fds[i];
                plat_unlock(&g_watch_mu);
                int32_t got = diri_fd_read_nonblock(fds[i], chunk, sizeof chunk);
                plat_lock(&g_watch_mu);
                g_reading = -1;
                w = watch_find(fds[i]);
                if (!w) { plat_unlock(&g_watch_mu); break; }
                if (got > 0) {
                    if (!watch_append(w, chunk, (size_t)got)) {
                        w->eof = true;
                        g_term_ready = true;
                        tell = true;
                        plat_unlock(&g_watch_mu);
                        break;
                    }
                    g_term_ready = true;
                    tell = true;
                    continue;
                }
                if (got < 0) { w->eof = true; g_term_ready = true; tell = true; }
                plat_unlock(&g_watch_mu);
                break;
            }
        }
        if (tell) wake();
    }
    return PLAT_THREAD_END;
}

static void watch_kick(void) {
    if (g_watch_wake[0] < 0) {
        if (!plat_wake_pair(g_watch_wake)) return;
        plat_thread(watch_main, NULL);
    }
    uint8_t b = 1;
    diri_fd_write_all(g_watch_wake[1], &b, 1);
}

void diri_os_watch_fd(int32_t fd) {
    plat_lock(&g_watch_mu);
    g_main_fd = fd;
    g_main_armed = fd >= 0;
    g_main_ready = false;
    plat_unlock(&g_watch_mu);
    watch_kick();
}

void diri_os_fd_watches_rearm(void) {
    plat_lock(&g_watch_mu);
    bool kick = g_main_fd >= 0 && !g_main_armed;
    if (kick) g_main_armed = true;
    plat_unlock(&g_watch_mu);
    if (kick) watch_kick();
}

void diri_os_watch_extra_fd(int32_t fd) {
    if (fd < 0) return;
    plat_lock(&g_watch_mu);
    if (!watch_find(fd)) {
        for (int i = 0; i < MAX_WATCHES; i++) if (!g_watch[i].cap) {
            g_watch[i] = (Watch){.fd = fd, .buf = malloc(65536), .cap = 65536};
            break;
        }
    }
    plat_unlock(&g_watch_mu);
    watch_kick();
}

void diri_os_unwatch_extra_fd(int32_t fd) {
    for (;;) {
        plat_lock(&g_watch_mu);
        if (g_reading == fd && fd >= 0) { plat_unlock(&g_watch_mu); diri_sleep_ms(1); continue; } // the caller closes it next
        Watch *w = watch_find(fd);
        if (w) { free(w->buf); *w = (Watch){.fd = -1}; }
        plat_unlock(&g_watch_mu);
        if (w) watch_kick();
        return;
    }
}

int32_t diri_os_fd_take(int32_t fd, uint8_t *out, int32_t cap) {
    plat_lock(&g_watch_mu);
    Watch *w = watch_find(fd);
    int32_t r = -2;
    bool kick = false;
    if (w) {
        size_t live = w->len - w->head, n = live < (size_t)(cap > 0 ? cap : 0) ? live : (size_t)(cap > 0 ? cap : 0);
        if (live == 0) {
            r = w->eof ? -1 : 0;
            w->head = w->len = 0;
            if (w->cap > (1u << 20)) { free(w->buf); w->buf = malloc(65536); w->cap = 65536; }
        } else {
            memcpy(out, w->buf + w->head, n);
            w->head += n;
            r = (int32_t)n;
            kick = live >= PENDING_CAP && live - n < PENDING_CAP;
        }
    }
    plat_unlock(&g_watch_mu);
    if (kick) watch_kick();
    return r;
}

int32_t diri_os_fd_pending(int32_t fd) {
    plat_lock(&g_watch_mu);
    Watch *w = watch_find(fd);
    int32_t n = w ? (int32_t)(w->len - w->head) : 0;
    plat_unlock(&g_watch_mu);
    return n;
}

bool diri_os_fd_ready(int32_t fd) {
    plat_lock(&g_watch_mu);
    Watch *w = watch_find(fd);
    bool r = w && (w->len > w->head || w->eof);
    plat_unlock(&g_watch_mu);
    return r;
}

int32_t diri_os_fd_watch_pump(int32_t fd) { // what the thread would do on its next wake, now
    static uint8_t chunk[65536];
    for (;;) {
        plat_lock(&g_watch_mu);
        if (g_reading != fd || fd < 0) break;
        plat_unlock(&g_watch_mu);
        diri_sleep_ms(1);
    }
    Watch *w = watch_find(fd);
    int32_t total = w ? 0 : -1, got = 0;
    while (w && !w->eof && w->len - w->head < PENDING_CAP && (got = diri_fd_read_nonblock(fd, chunk, sizeof chunk)) != 0) {
        if (got < 0 || !watch_append(w, chunk, (size_t)got)) { w->eof = true; break; }
        total += got;
    }
    plat_unlock(&g_watch_mu);
    return total;
}

int32_t diri_os_fd_write(int32_t fd, const uint8_t *buf, int32_t len) { return diri_fd_write_all(fd, buf, len); }

// ── Events and frames ────────────────────────────────────────────────────────

DiriFrameFn g_plat_frame_fn;
static DiriEvQueue g_events;
double g_plat_event_s; // when the message being handled happened (0: now)
static DiriQuad *g_quads;
static int32_t g_last_quads;
static bool g_dirty = true, g_want_anim, g_key = true, g_shown = true, g_dark, g_in_frame;
static double g_last_frame_ms, g_render_at, g_pump_at, g_first_frame_ms = -1;
static float g_ime[4] = {0, 0, 2, 16};
static int32_t g_anim_fps = 60, g_cursor;
int32_t g_plat_display_hz = 60;  // the window's screen (plat_win32.c reads it; Linux probes from vsync intervals)
double g_plat_frame_wait_ms;     // waited for the screen before this frame could go: the loop's wait and gfx_frame's
extern double g_gfx_min_frame_ms; // plat_d3d.cpp, plat_gl.c: what one frame must last when the screen doesn't pace them
// Below this an animation is paced by the loop's timer (the working mark's 30); at it and above,
// every turn of the loop draws and the screen's swap paces it, whatever the screen's rate.
#define PLAT_TIMER_FPS 60
static DiriFrameStats g_stats;
static DiriMetrics g_metrics;
static DiriVoidFn g_first_cb, g_quit_fn;
static void *g_first_ctx;
static int32_t g_wakes_render, g_wakes_after;
static double anims_rest(double now);
static int32_t g_timer_fires; // timed wakes that came due (headless live counts, as platform_macos.m's hl_wake(1))

// Tests: only this thread's requests count, as the others belong to tests running beside it.
static bool g_owner_only;
static _Thread_local bool g_wake_owner;
void diri_os_wake_owner_only(bool on) {
    if (on) { g_wake_owner = true; g_render_at = 0; }
    __atomic_store_n(&g_owner_only, on, __ATOMIC_SEQ_CST);
}
static bool wake_foreign(void) { return __atomic_load_n(&g_owner_only, __ATOMIC_RELAXED) && !g_wake_owner; }

int32_t diri_os_image_file_size(const char *path, int32_t *w, int32_t *h) {
    int c;
    return path && path[0] && stbi_info(path, w, h, &c) ? 1 : 0;
}

void diri_os_request_render(void) {
    if (wake_foreign()) return;
    __atomic_store_n(&g_dirty, true, __ATOMIC_SEQ_CST);
    __atomic_fetch_add(&g_wakes_render, 1, __ATOMIC_RELAXED);
    if (!g_window_loop || !plat_is_main_thread()) wake();
}

void diri_os_request_render_after(double ms) {
    if (wake_foreign()) return;
    double at = plat_now_ms() + (ms < 1 ? 1 : ms);
    if (g_render_at > plat_now_ms() && g_render_at <= at + 0.5) return;
    g_render_at = at;
    g_wakes_after++;
    if (!g_window_loop || !plat_is_main_thread()) wake();
}

void diri_os_request_term_pump_after(double ms) {
    double at = plat_now_ms() + (ms < 1 ? 1 : ms);
    if (g_pump_at > plat_now_ms() && g_pump_at <= at + 0.5) return;
    g_pump_at = at;
}

DiriEvent *plat_event(int32_t kind) {
    g_dirty = true;
    bool joins = kind == DIRI_EV_MOUSE_MOVE || kind == DIRI_EV_SCROLL || kind == DIRI_EV_DRAG_UPDATE || kind == DIRI_EV_RESIZE;
    DiriEvent *e = joins ? diri_evq_last(&g_events, kind) : NULL;
    if (!e) e = diri_evq_push(&g_events, kind);
    e->timestamp_s = g_plat_event_s > 0 ? g_plat_event_s : diri_os_media_time();
    return e;
}

bool g_text_repeat;

void plat_text_event(const char *s, int32_t len) { // long text goes in pieces, never inside a character
    while (len > 0) {
        int32_t n = len < 63 ? len : 63;
        while (n < len && n > 0 && ((uint8_t)s[n] & 0xC0) == 0x80) n--;
        DiriEvent *e = plat_event(DIRI_EV_TEXT);
        memcpy(e->text, s, (size_t)n);
        e->text_len = n;
        e->phase = g_text_repeat ? DIRI_KEY_PHASE_REPEAT : 0;
        s += n;
        len -= n;
    }
}

// ── Loops: the working marks, the breathing logo, typing dots ────────────────
// On macOS the window server runs them (ca_marks.odin, ca_sprites.odin). Here the last frame's quads
// are drawn again with the loops moved on, and only where the loops are: the app builds no frame and
// the rest of the window isn't touched.

#define LOOP_FPS 30 // a mark steps 36 times a cycle of 1.2 s or more: every step shows
#define MAX_LOOPS 64

static DiriMark g_marks[MAX_LOOPS];
static DiriSprite g_sprites[MAX_LOOPS];
static int32_t g_mark_n, g_sprite_n;
static double g_loops_ms;           // when they were last drawn
static bool g_loops_due;            // the frame asked for is only theirs
static struct { int32_t n, pw, ph; uint32_t gen; float clear[4]; bool ok; } g_built; // the app's last frame, still in g_quads

// The blur's regions, as the app laid them out with the frame in g_quads.
DiriComposerBlurRegion g_blur[DIRI_COMPOSER_BLUR_MAX];
int32_t g_blur_n;
void diri_os_composer_blur_set(const DiriComposerBlurRegion *r, int32_t n) {
    static int32_t idle;
    g_blur_n = n < 0 || !r ? 0 : n > DIRI_COMPOSER_BLUR_MAX ? DIRI_COMPOSER_BLUR_MAX : n;
    if (g_blur_n) memcpy(g_blur, r, sizeof *r * (size_t)g_blur_n);
    idle = g_blur_n ? 0 : idle < 61 ? idle + 1 : 61;
    if (idle == 60) gfx_blur_drop();
}
void diri_os_composer_blur_release(void) { gfx_blur_drop(); }
int32_t diri_os_composer_blur_bytes(void) { return gfx_blur_bytes(); }
bool diri_os_composer_blur_ready(void) { // DIRI_BLUR=1 blurs in software too, 0 never
    static int8_t want = -1;
    if (want < 0) { const char *e = getenv("DIRI_BLUR"); want = !e || !*e ? 2 : *e != '0'; }
    return want == 2 ? gfx_blurs() : want;
}

bool diri_os_marks_supported(void) { return g_window_loop; }
void diri_os_marks_set(const DiriMark *m, int32_t n) {
    g_mark_n = n < 0 ? 0 : n > MAX_LOOPS ? MAX_LOOPS : n;
    if (g_mark_n) memcpy(g_marks, m, sizeof *m * (size_t)g_mark_n);
}
void diri_os_sprites_set(const DiriSprite *s, int32_t n) {
    g_sprite_n = n < 0 ? 0 : n > MAX_LOOPS ? MAX_LOOPS : n;
    if (g_sprite_n) memcpy(g_sprites, s, sizeof *s * (size_t)g_sprite_n);
}
int32_t diri_os_sprites_count(void) { return g_sprite_n; }

static float loop_at(const float *v, int32_t steps, double u) { // u: 0..1 through the cycle
    double f = u * steps;
    int32_t k = (int32_t)f;
    if (k >= steps) k = steps - 1;
    return v[k] + (v[k + 1] - v[k]) * (float)(f - k);
}

static void box_add(float box[4], float x, float y, float w, float h, const float clip[4]) {
    float r = x + w, b = y + h;
    if (clip[2] > 0 && clip[3] > 0) { x = fmaxf(x, clip[0]); y = fmaxf(y, clip[1]); r = fminf(r, clip[0] + clip[2]); b = fminf(b, clip[1] + clip[3]); }
    if (r <= x || b <= y) return;
    box[0] = fminf(box[0], x); box[1] = fminf(box[1], y); box[2] = fmaxf(box[2], r); box[3] = fmaxf(box[3], b);
}

// Puts the loops after the app's n quads as they stand at `now` (seconds, the app's loader clock).
// Returns the count with them; part: the pixels they can touch over a whole cycle, w 0 = none.
static int32_t loops_add(int32_t n, double now, int32_t pw, int32_t ph, int32_t part[4]) {
    float box[4] = {1e9f, 1e9f, -1e9f, -1e9f};
    for (int32_t i = 0; i < g_mark_n; i++) {
        const DiriMark *m = &g_marks[i];
        double cycle = m->period / (m->speed > 0.01f ? m->speed : 1), u = fmod(now, cycle) / cycle;
        float step = m->dot + m->gap, side = m->dot * 3 + m->gap * 2, x = m->cx - side * 0.5f, y = m->cy - side * 0.5f;
        box_add(box, x, y, side, side, m->clip);
        for (int32_t d = 0; d < 9 && n < PLAT_MAX_QUADS; d++)
            g_quads[n++] = (DiriQuad){
                .x = x + (float)(d % 3) * step, .y = y + (float)(d / 3) * step, .w = m->dot, .h = m->dot,
                .r = m->r, .g = m->g, .b = m->b, .a = m->a * loop_at(m->keys + d * (m->steps + 1), m->steps, u),
                .corner_radius = 0.36f * m->dot, // MARK_ROUND
                .clip_x = m->clip[0], .clip_y = m->clip[1], .clip_w = m->clip[2], .clip_h = m->clip[3],
                .fade_y0 = m->fade[0], .fade_y1 = m->fade[1], .fade_size = m->fade[2], .fade_ab = m->fade[3],
            };
    }
    for (int32_t i = 0; i < g_sprite_n && n < PLAT_MAX_QUADS; i++) {
        const DiriSprite *s = &g_sprites[i];
        double u = fmod(now, s->period) / s->period;
        box_add(box, s->tx, s->ty, s->tw, s->th, s->clip);
        g_quads[n++] = (DiriQuad){
            .x = s->x + loop_at(s->dx, s->steps, u), .y = s->y + loop_at(s->dy, s->steps, u), .w = s->w, .h = s->h,
            .r = s->r, .g = s->g, .b = s->b, .a = s->a * loop_at(s->opacity, s->steps, u), .corner_radius = s->radius, .kind = s->glyph ? 1 : 0,
            .u0 = s->u0, .v0 = s->v0, .u1 = s->u1, .v1 = s->v1,
            .clip_x = s->clip[0], .clip_y = s->clip[1], .clip_w = s->clip[2], .clip_h = s->clip[3],
            .fade_y0 = s->fade[0], .fade_y1 = s->fade[1], .fade_size = s->fade[2], .fade_ab = s->fade[3],
        };
    }
    // Whole pixels, and two around for soft edges and glyphs that sit between pixels.
    int32_t x0 = (int32_t)fmaxf(0, floorf(box[0] * g_scale) - 2), y0 = (int32_t)fmaxf(0, floorf(box[1] * g_scale) - 2);
    int32_t x1 = (int32_t)fminf((float)pw, ceilf(box[2] * g_scale) + 2), y1 = (int32_t)fminf((float)ph, ceilf(box[3] * g_scale) + 2);
    bool some = x1 > x0 && y1 > y0;
    part[0] = some ? x0 : 0; part[1] = some ? y0 : 0; part[2] = some ? x1 - x0 : 0; part[3] = some ? y1 - y0 : 0;
    return n;
}

// Only the loops moved since the app's last frame, and it can be drawn again as it was.
static bool loops_alone(void) {
    return g_mark_n + g_sprite_n > 0 && g_built.ok && !g_dirty && !g_want_anim && g_built.gen == g_gen && g_zoom == g_zoom_next;
}

// `again`: the same frame once more, after it changed its own zoom or filled the glyph atlas. No time has
// passed for it, and it takes no events: those that came in meanwhile wait for the next one, still due.
static void build_frame(float lw, float lh, float bg[4], int32_t *count, bool again) {
    double now = again ? g_last_frame_ms : plat_now_ms();
    // An animation paced by the loop's timer (PLAT_TIMER_FPS) reads its own clock: it owes no time.
    float dt = again ? 0 : diri_pacing_dt((now - g_last_frame_ms) / 1000.0, g_want_anim && g_anim_fps >= PLAT_TIMER_FPS, g_plat_display_hz);
    g_last_frame_ms = now;
    g_frame_s = now / 1000.0;
    g_serial++;
    if (!again) g_dirty = false;
    int32_t n = 0;
    const DiriEvent *events = again ? NULL : diri_evq_take(&g_events, &n);
    bool dark = false;
    g_in_frame = true;
    g_want_anim = g_plat_frame_fn(events, n, lw, lh, dt, g_quads, PLAT_MAX_QUADS, count, bg, &dark, g_ime);
    g_in_frame = false;
    g_frame_s = 0;
    g_dark = dark;
}

// build_frame, and again when the glyph atlas filled up and started over while it ran: what it drew
// before that points at wiped glyphs. From an empty atlas, so that only a screen too big for a whole one
// fills it again; that one is shown as it is.
static void build_whole_frame(float lw, float lh, float bg[4], int32_t *count, bool again) {
    uint32_t gen = g_gen;
    build_frame(lw, lh, bg, count, again);
    if (g_gen == gen) return;
    atlas_reset();
    *count = 0;
    build_frame(lw, lh, bg, count, true);
}

bool plat_render(int32_t pw, int32_t ph) {
    if (!g_plat_frame_fn || !g_quads || pw < 1 || ph < 1) return false;
    if (g_in_frame) { g_dirty = true; return false; }
    int32_t part[4];
    bool loops = g_loops_due && loops_alone() && pw == g_built.pw && ph == g_built.ph;
    g_loops_due = false;
    if (loops) {
        g_loops_ms = plat_now_ms();
        int32_t n = loops_add(g_built.n, g_loops_ms / 1000, pw, ph, part);
        if (part[2] <= 0) g_mark_n = g_sprite_n = 0; // all clipped away: nothing to move until the app draws again
        else gfx_frame(g_quads, n, (float)pw / g_scale, (float)ph / g_scale, g_scale, g_built.clear, pw, ph, part);
        g_plat_frame_wait_ms = 0;
        return true;
    }
    if (g_zoom != g_zoom_next) { g_zoom = g_zoom_next; rescale(); }
    double t0 = plat_now_ms(), prev = g_stats.t_start_ms;
    bool was_anim = g_want_anim && g_shown;
    int32_t was_fps = g_anim_fps, hz = g_plat_display_hz > 0 ? g_plat_display_hz : 60;
    double waited_before = g_plat_frame_wait_ms; // in the loop, before this frame started
    float lw = (float)pw / g_scale, lh = (float)ph / g_scale;
    float bg[4] = {0.98f, 0.98f, 0.98f, 1};
    int32_t count = 0;
    build_whole_frame(lw, lh, bg, &count, false);
    if (g_zoom != g_zoom_next) { // the frame changed the zoom (Ctrl+=): what it drew is at the old scale
        g_zoom = g_zoom_next;
        rescale();
        lw = (float)pw / g_scale;
        lh = (float)ph / g_scale;
        count = 0;
        build_whole_frame(lw, lh, bg, &count, true);
    }
    double t1 = plat_now_ms();
    g_last_quads = count;
    // The window is opaque: what macOS shows through its glass is this backdrop.
    float back = g_dark ? 0.08f : 0.94f;
    float clear[4] = {bg[0] * bg[3] + back * (1 - bg[3]), bg[1] * bg[3] + back * (1 - bg[3]), bg[2] * bg[3] + back * (1 - bg[3]), 1};
    g_loops_ms = t1;
    g_built.n = count;
    g_built.pw = pw;
    g_built.ph = ph;
    g_built.gen = g_gen;
    g_built.ok = true;
    memcpy(g_built.clear, clear, sizeof clear);
    gfx_frame(g_quads, loops_add(count, diri_os_media_time(), pw, ph, part), lw, lh, g_scale, clear, pw, ph, NULL);
    double t2 = plat_now_ms(), wait = g_plat_frame_wait_ms, waited_in = wait - waited_before;
    g_plat_frame_wait_ms = 0;
    // As platform_macos.m: an animation the timer paces (the working mark drawn by frames) is
    // judged against its own period, not the refresh.
    float interval = prev > 0 ? (float)(t0 - prev) : 0;
    // Only an interval the animation itself set counts: not one after a frame drawn while the
    // window was hidden or covered (its frames are held back on purpose, g_gfx_min_frame_ms), nor
    // one in which the animation changed pace.
    static bool held_last = true;
    static int32_t fps_last;
    bool steady = was_anim && !held_last && fps_last == was_fps;
#ifndef _WIN32
    static DiriHzProbe g_hz_probe;
    if (steady && was_fps >= PLAT_TIMER_FPS && g_gfx_min_frame_ms <= 0 && interval > 0) {
        g_plat_display_hz = diri_pacing_probe_hz(&g_hz_probe, interval, g_plat_display_hz);
        hz = g_plat_display_hz > 0 ? g_plat_display_hz : 60;
    } else {
        g_hz_probe.n = 0;
    }
#endif
    float budget = 1000.0f / (float)hz;
    float period = was_anim && was_fps < PLAT_TIMER_FPS && was_fps > 0 ? 1000.0f / (float)was_fps : budget;
    held_last = !g_shown || g_gfx_min_frame_ms > budget; // gfx_frame's Present has just said
    fps_last = was_fps;
    int32_t missed = steady && interval > period * 1.5f ? (int32_t)(interval / period + 0.5f) - 1 : 0;
    g_stats = (DiriFrameStats){
        .serial = g_serial, .t_start_ms = t0, .interval_ms = interval, .budget_ms = budget,
        .cpu_ms = (float)(t2 - t0 + waited_before), .app_ms = (float)(t1 - t0), .drawable_wait_ms = (float)wait, .encode_ms = (float)(t2 - t1 - waited_in),
        .missed = missed, .continuous = was_anim ? 1 : 0, .display_hz = hz, .quads = (uint32_t)count,
    };
    g_metrics.frame_ms = g_stats.cpu_ms;
    g_metrics.quad_count = (uint32_t)count;
    g_metrics.atlas_glyphs = g_glyph_count;
    if (g_first_frame_ms < 0) {
        g_first_frame_ms = plat_now_ms() - g_start_ms;
        g_metrics.first_frame_ms = (float)g_first_frame_ms;
        if (getenv("DIRI_BENCH_STARTUP")) {
            printf("DIRI_BENCH_STARTUP first_frame_ms=%.2f quads=%d rss_mb=%.1f\n", g_first_frame_ms, count, diri_os_footprint_mb());
            fflush(stdout);
            exit(0);
        }
        if (g_first_cb) { DiriVoidFn cb = g_first_cb; g_first_cb = NULL; cb(g_first_ctx); }
    }
    return true;
}

bool plat_tick(double *wait_ms) {
    run_main_jobs();
    plat_lock(&g_watch_mu);
    bool main_ready = g_main_ready, term_ready = g_term_ready;
    g_main_ready = g_term_ready = false;
    plat_unlock(&g_watch_mu);
    double now = plat_now_ms();
    if (g_pump_at && now >= g_pump_at) { g_pump_at = 0; term_ready = true; }
    // Take what arrived now; draw only if something on screen changed.
    if (main_ready && (!g_pump_fn || g_pump_fn())) g_dirty = true;
    if (term_ready && (!g_term_pump_fn || g_term_pump_fn())) g_dirty = true;
    if (g_render_at && now >= g_render_at) { g_render_at = 0; g_dirty = true; g_timer_fires++; }
    now = plat_now_ms();
    bool due = g_dirty;
    double wait = -1;
    if (g_want_anim && g_shown) {
        double left = g_last_frame_ms + 1000.0 / (g_anim_fps > 0 ? g_anim_fps : 60) - now - 0.5;
        if (g_anim_fps >= PLAT_TIMER_FPS || left <= 0) due = true; // every turn: the screen's swap paces it
        else wait = left;
    }
    if (!due && g_shown && loops_alone()) {
        double left = g_loops_ms + 1000.0 / LOOP_FPS - now - 0.5;
        if (left <= 0) g_loops_due = due = true;
        else if (wait < 0 || left < wait) wait = left;
    }
    if (g_render_at && (wait < 0 || g_render_at - now < wait)) wait = g_render_at - now;
    if (g_pump_at && (wait < 0 || g_pump_at - now < wait)) wait = g_pump_at - now;
    double rest = anims_rest(now);
    if (rest >= 0 && (wait < 0 || rest < wait)) wait = rest;
    if (wait >= 0 && wait < 0.5) wait = 0.5;
    if (due && !g_shown) { // nobody sees it, but alerts and the badge still come from the frame
        double left = g_last_frame_ms + 200 - now;
        if (left > 0) { due = false; if (wait < 0 || left < wait) wait = left; }
    }
    if (wait_ms) *wait_ms = due ? 0 : wait;
    return due;
}

void diri_os_run(const char *title, int32_t w, int32_t h, DiriFrameFn fn) {
    g_plat_frame_fn = fn;
    g_quads = calloc(PLAT_MAX_QUADS, sizeof(DiriQuad));
    g_window_loop = true;
    plat_set_main_thread();
#ifndef _WIN32 // Windows: win_run calls it once the window is made, so the device is made meanwhile
    plat_gfx_start();
#endif
    win_run(title, w, h);
}

void plat_gfx_start(void) {
    bool staged = gfx_staged();
    g_gfx = gfx_init();
    if (!g_gfx) { fprintf(stderr, "diri: no graphics device\n"); exit(1); }
    bool images_lost = g_images_lost;
    g_images_lost = false;
    if (images_lost) plat_gfx_lost(); // it went nowhere: every glyph and image is put again
    else if (!staged) atlas_reset();  // the glyphs laid out before are in the device now (gfx_init)
}

// The first frame's layout while the device is still being made (win_run): text is shaped and
// rasterized once, so the frame that is shown costs a few milliseconds instead of 35. Its glyphs
// are kept in memory and uploaded with the device (gfx_init).
void plat_prelayout(int32_t pw, int32_t ph) {
    if (!g_plat_frame_fn || !g_quads || g_gfx || pw < 1 || ph < 1) return;
    if (g_zoom != g_zoom_next) { g_zoom = g_zoom_next; rescale(); }
    float bg[4] = {0.98f, 0.98f, 0.98f, 1};
    int32_t count = 0;
    atlas_reset();
    g_prelaying = true;
    build_frame((float)pw / g_scale, (float)ph / g_scale, bg, &count, false);
    g_prelaying = false;
    g_dirty = true;
}

void plat_set_key(bool on) { if (g_key != on) { g_key = on; g_dirty = true; } }
void plat_set_shown(bool on) { if (g_shown != on) { g_shown = on; g_dirty = true; } }
void plat_will_quit(void) { if (g_quit_fn) { DiriVoidFn f = g_quit_fn; g_quit_fn = NULL; f(NULL); } }
const float *plat_ime_rect(void) { return g_ime; }
int32_t plat_cursor(void) { return g_cursor; }
bool plat_dark(void) { return g_dark; }

void diri_os_set_will_quit_fn(DiriVoidFn fn) { g_quit_fn = fn; }
void diri_os_set_after_first_frame_cb(DiriVoidFn cb, void *ctx) { g_first_cb = cb; g_first_ctx = ctx; }
float diri_os_first_frame_ms(void) { return (float)g_first_frame_ms; }
void diri_os_get_metrics(DiriMetrics *out) { if (out) *out = g_metrics; }
void diri_os_last_frame_stats(DiriFrameStats *out) { if (out) *out = g_stats; }
void diri_os_set_anim_fps(int32_t fps) { g_anim_fps = fps < 1 ? 1 : fps; }
int32_t diri_os_anim_fps(void) { return g_anim_fps; }
bool diri_os_window_is_key(void) { return g_key; }
bool diri_os_app_is_active(void) { return g_key; }
bool diri_os_window_is_shown(void) { return g_shown; }
bool diri_os_window_is_seen(void) { return g_shown && g_gfx_min_frame_ms < 200; } // plat_d3d.cpp: 200 while covered
bool diri_os_scroller_overlay(void) { return true; }
void diri_os_set_cursor(int32_t kind) {
    if (kind == g_cursor) return;
    g_cursor = kind;
    if (g_window_loop) win_set_cursor(kind);
}
bool diri_os_system_is_dark(void) { return win_system_dark(); }
void diri_os_open_url(const char *url) { if (url && url[0]) win_open_url(url); }

// ── Seams: the app's resize handles, so the window gives them their cursor at once ────────────

static float g_seams[16][5];
static int32_t g_seam_count;
void diri_os_set_seams(const float *r, int32_t n) {
    g_seam_count = n < 0 ? 0 : n > 16 ? 16 : n;
    if (g_seam_count) memcpy(g_seams, r, sizeof(float) * 5 * (size_t)g_seam_count);
}
int32_t plat_seam_at(float x, float y) {
    for (int32_t i = 0; i < g_seam_count; i++) {
        const float *s = g_seams[i];
        if (x >= s[0] && x < s[0] + s[2] && y >= s[1] && y < s[1] + s[3]) return s[4] > 0.5f ? 2 : 1;
    }
    return 0;
}

// ── The window's own buttons, and moving it by the toolbar ───────────────────

static float g_cap[4][4];
static int32_t g_cap_n, g_cap_hover, g_cap_pressed;
static bool g_drag_asked;

bool plat_windowed(void) { return g_window_loop; }

void diri_os_caption(DiriCaption *out) {
    *out = (DiriCaption){0};
    if (!g_window_loop) return;
    win_caption(out);
    out->hover = g_cap_hover;
    out->pressed = g_cap_pressed;
}
void diri_os_set_caption_rects(const float *r, int32_t n) {
    g_cap_n = n < 0 ? 0 : n > 4 ? 4 : n;
    if (g_cap_n) memcpy(g_cap, r, sizeof(float) * 4 * (size_t)g_cap_n);
}
int32_t plat_caption_at(float x, float y) {
    DiriCaption c;
    if (!g_cap_n) return 0;
    win_caption(&c);
    for (int32_t i = 0; i < g_cap_n && i < c.count; i++)
        if (x >= g_cap[i][0] && x < g_cap[i][0] + g_cap[i][2] && y >= g_cap[i][1] && y < g_cap[i][1] + g_cap[i][3]) return c.order[i];
    return 0;
}
void plat_caption_state(int32_t hover, int32_t pressed) {
    if (hover >= 0 && hover != g_cap_hover) { g_cap_hover = hover; g_dirty = true; }
    if (pressed >= 0 && pressed != g_cap_pressed) { g_cap_pressed = pressed; g_dirty = true; }
}
int32_t plat_caption_pressed(void) { return g_cap_pressed; }

void diri_os_begin_titlebar_drag(void) { g_drag_asked = true; }
bool plat_take_drag(void) { bool r = g_drag_asked; g_drag_asked = false; return r; }

int32_t plat_click_count(float x, float y, double double_ms, float slop) {
    static double at;
    static float px, py;
    static int32_t n;
    double now = plat_now_ms();
    n = n && now - at <= double_ms && fabsf(x - px) <= slop && fabsf(y - py) <= slop ? n + 1 : 1;
    at = now;
    px = x;
    py = y;
    return n;
}

// ── Off screen: tests, benches and the images in the docs ────────────────────

static bool g_inline_images, g_keep_alpha;

bool diri_os_headless_init(float scale, float zoom) {
    plat_set_main_thread();
    if (!g_gfx) g_gfx = gfx_init();
    if (!g_quads) g_quads = calloc(PLAT_MAX_QUADS, sizeof(DiriQuad));
    g_inline_images = true;
    g_zoom = g_zoom_next = zoom > 0 ? zoom : 1;
    g_dev_scale = scale > 0 ? scale : 2;
    g_scale = g_dev_scale * g_zoom;
    atlas_reset();
    return g_gfx;
}

void diri_os_headless_images_async(void) { g_inline_images = false; }
bool plat_images_now(void) { return g_inline_images; }
bool plat_has_gfx(void) { return g_gfx; }
DiriQuad *diri_os_headless_quad_buf(int32_t *cap) { if (cap) *cap = PLAT_MAX_QUADS; return g_quads; }
void diri_os_headless_frame_tick(void) { g_serial++; }
void diri_os_headless_keep_alpha(bool on) { g_keep_alpha = on; }

bool diri_os_headless_render_png(const char *path, int32_t n, float lw, float lh, const float *bg) {
    int32_t w = (int32_t)lroundf(lw * g_scale), h = (int32_t)lroundf(lh * g_scale);
    uint8_t *px = malloc((size_t)w * (size_t)h * 4);
    float a = bg[3], back = g_keep_alpha ? 0 : 0.08f; // opaque over a backdrop, as on macOS
    float clear[4] = {bg[0] * a + back * (1 - a), bg[1] * a + back * (1 - a), bg[2] * a + back * (1 - a), g_keep_alpha ? a : 1};
    bool ok = px && g_gfx && gfx_read(g_quads, n, lw, lh, g_scale, clear, w, h, px) && stbi_write_png(path, w, h, 4, px, w * 4) != 0;
    free(px);
    return ok;
}

double diri_os_headless_gpu_ms(int32_t n, float lw, float lh, float sx, float sy, float sw, float sh, int32_t reps) {
    (void)n; (void)lw; (void)lh; (void)sx; (void)sy; (void)sw; (void)sh; (void)reps;
    return -1;
}
double diri_os_headless_frame_gpu_ms(int32_t n, float lw, float lh, const float *bg) { (void)n; (void)lw; (void)lh; (void)bg; return -1; }

static bool hl_wait(double ms) {
    plat_lock(&g_hl_mu);
    if (!g_hl_woken) plat_wait(&g_hl_cv, &g_hl_mu, ms < 0 ? 0 : (int32_t)ceil(ms));
    bool w = g_hl_woken;
    g_hl_woken = false;
    plat_unlock(&g_hl_mu);
    return w;
}

void diri_os_headless_run_loop(double seconds) {
    double end = plat_now_ms() + seconds * 1000;
    do {
        double wait;
        plat_tick(&wait);
        double left = end - plat_now_ms();
        if (left > 0) hl_wait(wait > 0 && wait < left ? wait : left < 5 ? left : 5);
    } while (plat_now_ms() < end);
}

void diri_os_headless_live(bool on, bool occluded, bool key) { (void)on; g_shown = !occluded; g_key = key; }
bool diri_os_headless_wait(double seconds) { hl_wait(seconds * 1000); return plat_tick(NULL); }
double diri_os_headless_timer_in_ms(void) { return g_render_at ? fmax(0, g_render_at - plat_now_ms()) : -1; }
bool diri_os_headless_take_timer(void) {
    if (!g_render_at || g_render_at > plat_now_ms()) return false;
    g_render_at = 0;
    return true;
}
// w4 by kind: request, timer, socket, pty. The timer's is counted where plat_tick takes it, so a
// wait that sleeps past the deadline (diri_os_headless_wait) still reports the timed wake.
void diri_os_headless_live_counts(int32_t *w4, int32_t *loops) {
    if (w4) { memset(w4, 0, 16); w4[1] = g_timer_fires; }
    if (loops) *loops = 0;
}
void diri_os_wake_counts(int32_t *render, int32_t *after) {
    if (render) *render = g_wakes_render;
    if (after) *after = g_wakes_after;
}

uint8_t *plat_resize_rgba(const uint8_t *px, int32_t w, int32_t h, int32_t pw, int32_t ph) {
    uint8_t *out = malloc((size_t)pw * (size_t)ph * 4);
    if (out) stbir_resize_uint8_srgb(px, w, h, 0, out, pw, ph, 0, STBIR_RGBA);
    return out;
}

// ── Images ───────────────────────────────────────────────────────────────────

typedef struct {
    char url[512];
    int32_t state;
    float w, h, uv[4];
    uint8_t *px; // retained while state == 2 for zero-flash compaction
    int32_t pw, ph;
    double used_ms;
    uint64_t last_used;
    uint32_t last_frame;
} ImageSlot;
static ImageSlot g_images[64]; // state: 0 free, 1 loading, 2 ready, -1 failed

static uint8_t *file_read(const char *path, size_t *len) {
#ifdef _WIN32
    wchar_t *wide = win_wide_path(path);
    FILE *f = wide ? _wfopen(wide, L"rb") : NULL;
    free(wide);
#else
    FILE *f = fopen(path, "rb");
#endif
    if (!f) return NULL;
    uint8_t *b = NULL;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    if (n > 0 && n < (64 << 20) && (b = malloc((size_t)n))) {
        fseek(f, 0, SEEK_SET);
        if (fread(b, 1, (size_t)n, f) != (size_t)n) { free(b); b = NULL; }
    }
    fclose(f);
    *len = b ? (size_t)n : 0;
    return b;
}

uint8_t *plat_image_read(const char *path, int32_t *w, int32_t *h) {
    size_t len = 0;
    int c;
    uint8_t *d = file_read(path, &len), *px = d ? stbi_load_from_memory(d, (int)len, w, h, &c, 4) : NULL;
    free(d);
    return px;
}

uint8_t *plat_png(const uint8_t *rgba, int32_t w, int32_t h, int32_t *len) {
    int n = 0;
    uint8_t *p = stbi_write_png_to_mem(rgba, w * 4, w, h, 4, &n);
    *len = n;
    return p;
}

// ── Project icons: PNG, JPEG, BMP and .ico, fitted into a 64 pixel PNG ────────────────────────

static uint32_t le(const uint8_t *p, int n) { uint32_t v = 0; while (n--) v = v << 8 | p[n]; return v; }

// The largest picture of an .ico: a PNG, or a bitmap with a mask under it.
static uint8_t *ico_load(const uint8_t *d, size_t len, int *w, int *h) {
    uint32_t n = len > 22 && le(d, 4) == 0x10000 ? le(d + 4, 2) : 0, best = 0, off = 0, size = 0;
    for (uint32_t i = 0; i < n && 22 + i * 16 <= len; i++) {
        const uint8_t *e = d + 6 + i * 16;
        uint32_t rank = (e[0] ? e[0] : 256) * 64 + le(e + 6, 2);
        if (rank > best && (uint64_t)le(e + 12, 4) + le(e + 8, 4) <= len) { best = rank; size = le(e + 8, 4); off = le(e + 12, 4); }
    }
    const uint8_t *b = d + off;
    int c;
    if (size < 40) return NULL;
    if (memcmp(b, "\x89PNG", 4) == 0) return stbi_load_from_memory(b, (int)size, w, h, &c, 4);
    uint32_t head = le(b, 4), bw = le(b + 4, 4), bh = le(b + 8, 4) / 2, bits = le(b + 14, 2), used = le(b + 32, 4);
    if (head < 40 || head > 124 || le(b + 16, 4) || !bw || !bh || bw > 1024 || bh > 1024 || !(bits == 1 || bits == 4 || bits == 8 || bits == 24 || bits == 32)) return NULL;
    uint32_t colors = bits > 8 ? 0 : used && used <= (1u << bits) ? used : 1u << bits, row = (bw * bits + 31) / 32 * 4, mask_row = (bw + 31) / 32 * 4;
    if ((uint64_t)head + colors * 4 + (uint64_t)row * bh > size) return NULL;
    const uint8_t *pal = b + head, *px = pal + colors * 4, *mask = px + row * bh;
    bool masked = (uint64_t)(mask - b) + (uint64_t)mask_row * bh <= size, alpha = false;
    uint8_t *out = malloc((size_t)bw * bh * 4);
    for (uint32_t y = 0; out && y < bh; y++) for (uint32_t x = 0; x < bw; x++) {
        const uint8_t *r = px + (bh - 1 - y) * row, *q;
        uint8_t *o = out + (y * bw + x) * 4;
        if (bits >= 24) q = r + x * bits / 8;
        else {
            uint32_t v = r[x * bits / 8] >> (8 - bits - x * bits % 8) & ((1u << bits) - 1);
            q = pal + (v < colors ? v : 0) * 4;
        }
        o[0] = q[2]; o[1] = q[1]; o[2] = q[0];
        o[3] = bits == 32 ? q[3] : 255;
        alpha |= bits == 32 && q[3];
    }
    if (out && masked && !alpha) for (uint32_t y = 0; y < bh; y++) for (uint32_t x = 0; x < bw; x++)
        out[(y * bw + x) * 4 + 3] = mask[(bh - 1 - y) * mask_row + x / 8] >> (7 - x % 8) & 1 ? 0 : 255;
    *w = (int)bw;
    *h = (int)bh;
    return out;
}

int32_t diri_os_icon_bytes_to_png(const uint8_t *d, int32_t len, const char *dst) {
    int w = 0, h = 0, c;
    uint8_t *px = len > 0 ? stbi_load_from_memory(d, len, &w, &h, &c, 4) : NULL;
    if (!px && len > 0) px = ico_load(d, (size_t)len, &w, &h);
    if (!px) return 0;
    float k = 64.0f / (float)(w > h ? w : h);
    int32_t fw = (int32_t)fmaxf(1, roundf((float)w * k)), fh = (int32_t)fmaxf(1, roundf((float)h * k)), n = 0;
    uint8_t *fit = plat_resize_rgba(px, w, h, fw, fh), *box = calloc(64 * 64, 4);
    for (int32_t y = 0; fit && box && y < fh; y++) memcpy(box + ((y + (64 - fh) / 2) * 64 + (64 - fw) / 2) * 4, fit + y * fw * 4, (size_t)fw * 4);
    uint8_t *png = fit && box ? plat_png(box, 64, 64, &n) : NULL;
    int32_t ok = png && diri_atomic_write_file(dst, png, n) == 0;
    free(png);
    free(box);
    free(fit);
    free(px);
    return ok;
}

int32_t diri_os_icon_file_to_png(const char *src, const char *dst) {
    size_t len = 0;
    uint8_t *d = file_read(src, &len);
    int32_t ok = d ? diri_os_icon_bytes_to_png(d, (int32_t)len, dst) : 0;
    free(d);
    return ok;
}

static bool image_slot_is_active(const ImageSlot *s) {
    return g_serial > 0 && s->last_frame > 0 && s->last_frame + 1 >= g_serial;
}

static void image_slot_clear(ImageSlot *s) {
    free(s->px);
    *s = (ImageSlot){0};
}

static void images_forget_ready(void) {
    for (int i = 0; i < 64; i++) if (g_images[i].state == 2) image_slot_clear(&g_images[i]);
    g_dirty = true;
}

typedef struct {
    int32_t idx; // -1 = new rect
    int32_t pw, ph;
    int32_t nx, ny;
    uint64_t last_used;
} PlatPackItem;

static int plat_pack_cmp(const void *a, const void *b) {
    const PlatPackItem *pa = (const PlatPackItem *)a;
    const PlatPackItem *pb = (const PlatPackItem *)b;
    if (pa->ph != pb->ph) return (pb->ph > pa->ph) ? 1 : -1;
    if (pa->idx != pb->idx) {
        if (pa->idx == -1) return -1;
        if (pb->idx == -1) return 1;
    }
    if (pa->last_used != pb->last_used) return (pb->last_used > pa->last_used) ? 1 : -1;
    return pa->idx - pb->idx;
}

static bool images_compact_for(int32_t new_w, int32_t new_h, int32_t *out_x, int32_t *out_y) {
    int32_t limit = g_img_size ? g_img_size : PLAT_IMG_ATLAS;
    bool evict[64] = {0};
    PlatPackItem items[65];
    ImgShelfSet packed = {0};
    int32_t item_n = 0;

    for (;;) {
        item_n = 0;
        items[item_n++] = (PlatPackItem){ .idx = -1, .pw = new_w, .ph = new_h, .last_used = UINT64_MAX };
        for (int32_t i = 0; i < 64; i++) {
            if (g_images[i].state != 2 || evict[i]) continue;
            if (!g_images[i].px || g_images[i].pw <= 0 || g_images[i].ph <= 0) { evict[i] = true; continue; }
            items[item_n++] = (PlatPackItem){
                .idx = i, .pw = g_images[i].pw, .ph = g_images[i].ph, .last_used = g_images[i].last_used,
            };
        }
        qsort(items, (size_t)item_n, sizeof(PlatPackItem), plat_pack_cmp);
        packed = (ImgShelfSet){ .n = 0, .top = 1 };
        bool fit = true;
        for (int32_t i = 0; i < item_n; i++) {
            if (!img_shelves_alloc(&packed, items[i].pw, items[i].ph, limit, &items[i].nx, &items[i].ny)) {
                fit = false;
                break;
            }
        }
        if (fit) {
            if (packed.top > limit / 4) {
                int32_t cold_vic = -1;
                uint64_t cold_used = UINT64_MAX;
                for (int32_t i = 0; i < 64; i++) {
                    if (g_images[i].state != 2 || evict[i] || image_slot_is_active(&g_images[i])) continue;
                    if (g_images[i].last_used < cold_used) { cold_used = g_images[i].last_used; cold_vic = i; }
                }
                if (cold_vic >= 0) { evict[cold_vic] = true; continue; }
            }
            break;
        }

        int32_t vic = -1;
        uint64_t vic_used = UINT64_MAX;
        for (int32_t i = 0; i < 64; i++) {
            if (g_images[i].state != 2 || evict[i] || image_slot_is_active(&g_images[i])) continue;
            if (g_images[i].last_used < vic_used) { vic_used = g_images[i].last_used; vic = i; }
        }
        if (vic >= 0) { evict[vic] = true; continue; }

        for (;;) {
            vic = -1;
            vic_used = UINT64_MAX;
            for (int32_t i = 0; i < 64; i++) {
                if (g_images[i].state != 2 || evict[i]) continue;
                if (g_images[i].last_used < vic_used) { vic_used = g_images[i].last_used; vic = i; }
            }
            if (vic < 0) return false;
            evict[vic] = true;
            item_n = 0;
            items[item_n++] = (PlatPackItem){ .idx = -1, .pw = new_w, .ph = new_h, .last_used = UINT64_MAX };
            for (int32_t i = 0; i < 64; i++) {
                if (g_images[i].state != 2 || evict[i]) continue;
                items[item_n++] = (PlatPackItem){
                    .idx = i, .pw = g_images[i].pw, .ph = g_images[i].ph, .last_used = g_images[i].last_used,
                };
            }
            qsort(items, (size_t)item_n, sizeof(PlatPackItem), plat_pack_cmp);
            packed = (ImgShelfSet){ .n = 0, .top = 1 };
            fit = true;
            for (int32_t i = 0; i < item_n; i++) {
                if (!img_shelves_alloc(&packed, items[i].pw, items[i].ph, limit, &items[i].nx, &items[i].ny)) {
                    fit = false;
                    break;
                }
            }
            if (fit && packed.top <= limit / 4) break;
        }
        if (fit) break;
    }

    for (int32_t i = 0; i < 64; i++) {
        if (evict[i] && g_images[i].state == 2) image_slot_clear(&g_images[i]);
    }
    for (int32_t i = 0; i < item_n; i++) {
        PlatPackItem *it = &items[i];
        if (it->idx == -1) {
            *out_x = it->nx;
            *out_y = it->ny;
        } else {
            ImageSlot *s = &g_images[it->idx];
            gfx_upload(1, it->nx, it->ny, s->pw, s->ph, s->px);
            s->uv[0] = (float)it->nx / PLAT_IMG_ATLAS;
            s->uv[1] = (float)it->ny / PLAT_IMG_ATLAS;
            s->uv[2] = (float)(it->nx + s->pw) / PLAT_IMG_ATLAS;
            s->uv[3] = (float)(it->ny + s->ph) / PLAT_IMG_ATLAS;
        }
    }
    g_img_shelves = packed;
    bool has_color = false;
    for (uint32_t i = 0; i < g_glyph_count; i++) {
        if (g_glyphs[i].glyph.u0 < -0.5f) { has_color = true; break; }
    }
    if (has_color) atlas_reset();
    g_dirty = true;
    return true;
}

void plat_gfx_lost(void) {
    atlas_reset();
    g_img_shelves = (ImgShelfSet){ .n = 0, .top = 1 };
    g_img_size = 0; // a new device has no image texture
    images_forget_ready();
}

// stb_image has no WebP reader. Use an installed system codec when
// available, without requiring headers, a linked library or a helper process.
#ifdef _WIN32
extern uint8_t *plat_webp(const uint8_t *, size_t, int *, int *);
#else
#include <dlfcn.h>
static uint8_t *plat_webp(const uint8_t *data, size_t len, int *w, int *h) {
    void *lib = dlopen("libwebp.so.7", RTLD_LOCAL | RTLD_NOW);
    if (!lib) return NULL;
    int (*info)(const uint8_t *, size_t, int *, int *) = dlsym(lib, "WebPGetInfo");
    uint8_t *(*decode)(const uint8_t *, size_t, uint8_t *, size_t, int) = dlsym(lib, "WebPDecodeRGBAInto");
    uint8_t *px = NULL;
    if (info && decode && info(data, len, w, h) && *w > 0 && *h > 0 && (int64_t)*w * *h <= (16 << 20)) {
        size_t bytes = (size_t)*w * *h * 4;
        px = malloc(bytes);
        if (px && !decode(data, len, px, bytes, *w * 4)) { free(px); px = NULL; }
    }
    dlclose(lib);
    return px;
}
#endif

static void image_decode(void *ctx) {
    ImageSlot *s = ctx;
    uint8_t *data = NULL;
    size_t len = 0;
    int w = 0, h = 0, c;
    uint8_t *px = NULL;
#ifndef _WIN32
    if (plat_is_video(s->url)) px = plat_video_poster(s->url, &w, &h);
    else
#endif
    if (strncmp(s->url, "http://", 7) == 0 || strncmp(s->url, "https://", 8) == 0) {
        int32_t n = plat_http_get(s->url, &data);
        len = n > 0 ? (size_t)n : 0;
    } else {
        data = file_read(strncmp(s->url, "file://", 7) == 0 ? s->url + 7 : s->url, &len);
    }
    if (data && len >= 12 && !memcmp(data, "RIFF", 4) && !memcmp(data + 8, "WEBP", 4))
        px = plat_webp(data, len, &w, &h);
    else if (data && len) px = stbi_load_from_memory(data, (int)len, &w, &h, &c, 4);
    free(data);
    if (!px) return;
    s->w = (float)w;
    s->h = (float)h;
    float sc = fminf(1, fminf(1280.0f / (float)w, 960.0f / (float)h));
    s->pw = (int32_t)fmaxf(16, roundf((float)w * sc));
    s->ph = (int32_t)fmaxf(16, roundf((float)h * sc));
    if (s->pw != w || s->ph != h) {
        uint8_t *small = plat_resize_rgba(px, w, h, s->pw, s->ph);
        free(px);
        px = small;
    }
    s->px = px;
}

static uint32_t g_img_gen;
uint32_t diri_os_image_gen(void) { return g_img_gen; } // changes whenever an image finishes loading
int32_t diri_os_img_atlas_size(void) { return g_img_size; }

static void image_done(void *ctx) {
    ImageSlot *s = ctx;
    g_img_gen++;
    if (s->px) {
        image_put(s->px, s->pw, s->ph, s->uv); // before it is ready: compaction only moves ready slots
        s->last_used = ++g_img_use_serial;
        s->state = 2;
    } else {
        s->state = -1;
    }
    diri_os_request_render();
}

// Tests: images asked for from now on stay "loading"; off finishes them.
static bool g_held_images;
void diri_os_headless_images_hold(bool on) {
    g_held_images = on;
    for (int i = 0; !on && i < 64; i++) if (g_images[i].state == 1) { image_decode(&g_images[i]); image_done(&g_images[i]); }
}

bool diri_os_headless_images_arrive(void) {
    ImageSlot *s = NULL;
    for (int i = 0; i < 64; i++) if (g_images[i].state == 1 && (!s || g_images[i].last_used < s->last_used)) s = &g_images[i];
    if (!s) return false;
    image_decode(s);
    image_done(s);
    return true;
}

int32_t diri_os_image_slot(const char *url, float *w, float *h, float *u0, float *v0, float *u1, float *v1) {
    if (!url || !url[0] || !g_gfx) return -1;
    ImageSlot *s = NULL, *old = NULL; // the one nobody has drawn for longest, if that is a while
    double now = plat_now_ms();
    for (int i = 0; i < 64; i++) {
        if (g_images[i].state && strcmp(g_images[i].url, url) == 0) { s = &g_images[i]; break; }
        if (!g_images[i].state && !s) s = &g_images[i];
        if (g_images[i].state != 1 && now - g_images[i].used_ms > 2000 && (!old || g_images[i].used_ms < old->used_ms)) old = &g_images[i];
    }
    if (!s && old) { // all taken: its place in the atlas stays as it is until the atlas compacts
        s = old;
        image_slot_clear(s);
    }
    if (!s) return -1;
    s->used_ms = now;
    s->last_used = ++g_img_use_serial;
    s->last_frame = g_serial;
    if (!s->state) {
        if (strlen(url) >= sizeof s->url) return -1;
        strcpy(s->url, url);
        s->state = 1;
        if (g_held_images) {}
        else if (g_inline_images) { image_decode(s); image_done(s); }
        else diri_os_dispatch_async_bg(image_decode, image_done, s);
    }
    if (s->state != 2) return s->state == 1 ? 0 : -1;
    if (w) *w = s->w;
    if (h) *h = s->h;
    if (u0) *u0 = s->uv[0];
    if (v0) *v0 = s->uv[1];
    if (u1) *u1 = s->uv[2];
    if (v1) *v1 = s->uv[3];
    return 1;
}

// ── Animated GIFs (whats_new.odin, media_paths.odin) ─────────────────────────
// A GIF keeps the place diri_os_image_slot gave its first frame; each later frame is decoded at that size
// in the background and written over it. One decode per image at a time: a slow one skips frames rather
// than queueing them. Only the frame at hand is in memory, never all of them, and that goes a few seconds
// after the last was asked for.

#define ANIMS 32
#define ANIM_FRAMES 600
#define ANIM_IDLE_MS 5000
typedef struct {
    stbi__context s;
    stbi__gif g;
    uint8_t *data, *last, *before; // the file; the two frames before the next, when it takes one back
    size_t len;
    bool takes_back;
    int32_t at; // the frame in g.out, or -1
} GifWalk;
typedef struct {
    char path[512];
    int32_t state; // 0 free, 1 being read, 2 ready
    int32_t count; // frames; 1: a still
    float *delays; // ms
    GifWalk *walk; // the job's while busy
    int32_t shown;
    bool busy;
    double used_ms;
    uint32_t used_frame;
    int32_t want, pw, ph; // the job: this frame, at this size
    uint8_t *px;
} Anim;
static Anim g_anim[ANIMS];
static bool g_anim_walks; // one of them holds a file

static void walk_rewind(GifWalk *k) {
    free(k->g.out);
    free(k->g.background);
    free(k->g.history);
    memset(&k->g, 0, sizeof k->g);
    stbi__start_mem(&k->s, k->data, (int)k->len);
    k->at = -1;
}
static void walk_free(GifWalk *k) {
    if (!k) return;
    walk_rewind(k);
    free(k->last);
    free(k->before);
    free(k->data);
    free(k);
}

// Its frames' delays from the blocks of the file, without decoding a pixel. The number of frames.
static int32_t gif_scan(const uint8_t *d, size_t n, float *delays, bool *takes_back) {
    if (n < 13 || memcmp(d, "GIF8", 4) != 0) return 0;
    size_t at = 13 + (d[10] & 0x80 ? 3u << ((d[10] & 7) + 1) : 0);
    int32_t count = 0;
    float delay = 100;
    while (at < n && count < ANIM_FRAMES) {
        uint8_t kind = d[at++];
        if (kind == 0x21 && at + 6 < n) {
            if (d[at] == 0xF9 && d[at + 1] == 4) {
                float ms = (float)le(d + at + 3, 2) * 10;
                delay = ms <= 10 ? 100 : ms; // browsers draw 0 and 10 ms frames at 100 ms; so does this
                *takes_back |= (d[at + 2] >> 2 & 7) == 3;
            }
            at++;
        } else if (kind == 0x2C && at + 10 < n) {
            at += 9 + (d[at + 8] & 0x80 ? 3u << ((d[at + 8] & 7) + 1) : 0) + 1;
            delays[count++] = delay;
            delay = 100;
        } else break;
        while (at < n && d[at]) at += d[at] + 1u;
        at++;
    }
    return count;
}

static void anim_read(void *ctx) {
    Anim *a = ctx;
    size_t len = 0;
    uint8_t *d = file_read(a->path, &len);
    float delays[ANIM_FRAMES];
    bool takes_back = false;
    int32_t n = d ? gif_scan(d, len, delays, &takes_back) : 0;
    a->count = n > 1 ? n : 1;
    if (n > 1 && (a->delays = malloc((size_t)n * sizeof(float)))) memcpy(a->delays, delays, (size_t)n * sizeof(float));
    else a->count = 1;
    free(d);
}
static void anim_read_done(void *ctx) {
    Anim *a = ctx;
    a->state = 2;
    diri_os_request_render();
}

static void anim_decode(void *ctx) {
    Anim *a = ctx;
    if (!a->walk) {
        GifWalk *k = calloc(1, sizeof *k);
        float delays[ANIM_FRAMES];
        if (!k) return;
        if (!(k->data = file_read(a->path, &k->len)) || gif_scan(k->data, k->len, delays, &k->takes_back) < 2) { free(k->data); free(k); return; }
        k->at = -1;
        walk_rewind(k);
        a->walk = k;
    }
    GifWalk *k = a->walk;
    if (a->want < k->at) walk_rewind(k);
    while (k->at < a->want) {
        int c;
        uint8_t *px = stbi__gif_load_next(&k->s, &k->g, &c, 4, k->takes_back && k->at >= 1 ? k->before : NULL);
        if (!px || px == (uint8_t *)&k->s) { walk_rewind(k); return; } // cut short
        k->at++;
        if (!k->takes_back) continue;
        size_t size = (size_t)k->g.w * (size_t)k->g.h * 4;
        uint8_t *t = k->before ? k->before : malloc(size);
        if (!t) { walk_rewind(k); return; }
        k->before = k->last;
        k->last = t;
        memcpy(t, px, size);
    }
    a->px = a->pw == k->g.w && a->ph == k->g.h ? malloc((size_t)a->pw * (size_t)a->ph * 4) : plat_resize_rgba(k->g.out, k->g.w, k->g.h, a->pw, a->ph);
    if (a->px && a->pw == k->g.w && a->ph == k->g.h) memcpy(a->px, k->g.out, (size_t)a->pw * (size_t)a->ph * 4);
}
static void anim_decode_done(void *ctx) {
    Anim *a = ctx;
    a->busy = false;
    g_anim_walks |= a->walk != NULL;
    // Still the same picture at the same size; it may have moved in the atlas meanwhile.
    for (int i = 0; a->px && i < 64; i++) {
        ImageSlot *s = &g_images[i];
        if (s->state != 2 || s->pw != a->pw || s->ph != a->ph || strcmp(s->url, a->path) != 0) continue;
        gfx_upload(1, (int32_t)lroundf(s->uv[0] * PLAT_IMG_ATLAS), (int32_t)lroundf(s->uv[1] * PLAT_IMG_ATLAS), s->pw, s->ph, a->px);
        free(s->px);
        s->px = a->px;
        a->px = NULL;
        diri_os_request_render();
        break;
    }
    a->shown = a->want; // a frame that can't be read isn't tried again until its turn comes round
    free(a->px);
    a->px = NULL;
}

static Anim *anim_of(const char *path, bool make) {
    Anim *old = NULL;
    double now = plat_now_ms();
    for (int i = 0; i < ANIMS; i++) {
        Anim *a = &g_anim[i];
        if (a->state && strcmp(a->path, path) == 0) { a->used_ms = now; a->used_frame = g_serial; return a; }
        // Not one that is in view: it would be asked for again, and take the next one's place in turn.
        if (a->state && g_serial - a->used_frame < 2) continue;
        if (a->state != 1 && !a->busy && (!old || a->used_ms < old->used_ms)) old = a;
    }
    if (!make || !old || strlen(path) >= sizeof old->path) return NULL;
    walk_free(old->walk);
    free(old->delays);
    *old = (Anim){.state = 1, .used_ms = now, .used_frame = g_serial};
    strcpy(old->path, path);
    if (g_inline_images) { anim_read(old); anim_read_done(old); }
    else diri_os_dispatch_async_bg(anim_read, anim_read_done, old);
    return old;
}

// How long until files nobody has asked for lately can go: -1 when none is held. Lets them go when due.
static double anims_rest(double now) {
    if (!g_anim_walks) return -1;
    double wait = -1;
    for (int i = 0; i < ANIMS; i++) {
        Anim *a = &g_anim[i];
        if (!a->walk && !a->busy) continue;
        double left = a->used_ms + ANIM_IDLE_MS - now;
        if (left <= 0 && !a->busy) { walk_free(a->walk); a->walk = NULL; continue; }
        if (left < 100) left = 100;
        if (wait < 0 || left < wait) wait = left;
    }
    g_anim_walks = wait >= 0;
    return wait;
}

int32_t diri_os_image_frames(const char *path, float *delays, int32_t cap) {
    if (!path || !path[0]) return 0;
    Anim *a = anim_of(path, true);
    if (!a) return 1;
    if (a->state != 2) return 0;
    for (int32_t i = 0; delays && a->delays && i < cap && i < a->count; i++) delays[i] = a->delays[i];
    return a->count;
}

int32_t diri_os_image_show_frame(const char *path, int32_t idx) {
    if (!path || !path[0]) return -1;
    Anim *a = anim_of(path, false);
    if (!a || a->state != 2 || a->count < 2) return 0;
    idx = ((idx % a->count) + a->count) % a->count;
    if (idx == a->shown || a->busy) return a->shown;
    ImageSlot *s = NULL;
    for (int i = 0; i < 64 && !s; i++) if (g_images[i].state == 2 && strcmp(g_images[i].url, path) == 0) s = &g_images[i];
    if (!s) return a->shown;
    a->want = idx;
    a->pw = s->pw;
    a->ph = s->ph;
    a->busy = true;
    if (g_inline_images) { anim_decode(a); anim_decode_done(a); }
    else diri_os_dispatch_async_bg(anim_decode, anim_decode_done, a);
    return a->shown;
}

// ── Clipboard, dropped and picked files ──────────────────────────────────────

static bool g_private_clip;
static char *g_private_text, *g_private_file; // the file of a picture copied
static uint64_t g_private_revision;

int64_t diri_os_clipboard_change(void) {
    return !g_private_clip && g_window_loop ? win_clip_revision() : g_private_revision;
}

void plat_clip_private(bool on) { g_private_clip = on; }
static void private_clear(void) {
    free(g_private_text);
    free(g_private_file);
    g_private_text = g_private_file = NULL;
}
void diri_os_clipboard_use_private(bool on) { g_private_clip = on; private_clear(); }

static char *clip_text(int32_t *len) {
    if (!g_private_clip && g_window_loop) return win_clip_get(len);
    *len = g_private_text ? (int32_t)strlen(g_private_text) : 0;
    return g_private_text ? strdup(g_private_text) : NULL;
}

void diri_os_clipboard_set(const char *s, int32_t len) {
    if (!s || len < 0) return;
    if (!g_private_clip && g_window_loop) { win_clip_set(s, len); return; }
    g_private_revision++;
    private_clear();
    g_private_text = malloc((size_t)len + 1);
    memcpy(g_private_text, s, (size_t)len);
    g_private_text[len] = 0;
}

void diri_os_clipboard_set_rich(const char *s, int32_t len, const char *html, int32_t html_len) { (void)html; (void)html_len; diri_os_clipboard_set(s, len); }

int32_t diri_os_clipboard_text_len(void) { int32_t n = 0; free(clip_text(&n)); return n; }

int32_t diri_os_clipboard_get(char *out, int32_t cap) {
    int32_t n = 0;
    char *s = clip_text(&n);
    if (!s || !out || cap <= 1) { free(s); return 0; }
    if (n >= cap) {
        n = cap - 1;
        while (n > 0 && ((uint8_t)s[n] & 0xC0) == 0x80) n--;
    }
    memcpy(out, s, (size_t)n);
    out[n] = 0;
    free(s);
    return n;
}

bool diri_os_clipboard_has_content(void) { return g_private_file || diri_os_clipboard_text_len() > 0; }

static int64_t wall_ms(void) { struct timespec t; timespec_get(&t, TIME_UTC); return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000; }

#ifndef _WIN32
bool plat_clip_picture(uint8_t *png, int32_t len, const char *path) {
    if (!g_private_clip && g_window_loop) { win_clip_picture(png, len, path); return true; }
    free(png);
    g_private_revision++;
    private_clear();
    if (path) g_private_file = strdup(path);
    return true;
}
#endif

int32_t diri_os_clipboard_extract_files(const char *dir, char *out, int32_t cap) {
    if (!out || cap <= 1) return 0;
    if (g_private_clip || !g_window_loop) return g_private_file ? (int32_t)snprintf(out, (size_t)cap, "%s", g_private_file) : 0;
    int32_t n = win_clip_files(out, cap);
    if (n > 0) return n;
    int32_t len = 0;
    const char *ext = "png";
    uint8_t *img = win_clip_image(&len, &ext);
    if (!img) return 0;
    static uint32_t seq;
    char path[1100], own[1024];
    if (!dir || !dir[0]) {
        snprintf(own, sizeof own, "%s/.diri-odin", plat_home());
        diri_posix_mkdir_0700(own);
        snprintf(own, sizeof own, "%s/.diri-odin/attachments", plat_home());
        dir = own;
    }
    diri_posix_mkdir_0700(dir);
    n = snprintf(path, sizeof path, "%s/clip-%lld-%u.%s", dir, (long long)wall_ms(), ++seq, ext);
    bool ok = n > 0 && n < cap && diri_atomic_write_file(path, img, len) == 0;
    free(img);
    if (!ok) return 0;
    memcpy(out, path, (size_t)n + 1);
    return n;
}

static char **g_dropped;
static int32_t g_dropped_n;
static DiriDragPayload g_drag;
static uint32_t g_drag_gen;

void diri_os_clear_dropped_paths(void) {
    for (int32_t i = 0; i < g_dropped_n; i++) free(g_dropped[i]);
    free(g_dropped);
    g_dropped = NULL;
    g_dropped_n = 0;
}

void plat_drop_paths(char **paths, int32_t n) {
    diri_os_clear_dropped_paths();
    g_dropped = paths;
    g_dropped_n = n;
    g_drag = (DiriDragPayload){.items = n};
    g_drag_gen++;
}

int32_t diri_os_take_dropped_path(int32_t i, char *out, int32_t cap) {
    if (i < 0 || i >= g_dropped_n || !out || cap <= 1) return 0;
    return (int32_t)snprintf(out, (size_t)cap, "%s", g_dropped[i]);
}

uint32_t diri_os_drag_payload(DiriDragPayload *out) { if (out) *out = g_drag; return g_drag_gen; }
void diri_os_set_drop_accept(bool on) { (void)on; }
int32_t diri_os_pick_files(char *out, int32_t cap) { return g_window_loop ? win_pick(false, out, cap) : 0; }
int32_t diri_os_pick_folder(char *out, int32_t cap) { return g_window_loop ? win_pick(true, out, cap) : 0; }
int32_t diri_os_pick_folder_from(const char *start, char *out, int32_t cap) { (void)start; return diri_os_pick_folder(out, cap); }
int32_t diri_os_pick_file(const char *ext, char *out, int32_t cap) {
    (void)ext;
    if (!g_window_loop || !out || cap <= 1) return 0;
    int32_t n = win_pick(false, out, cap);
    if (n <= 0) return 0;
    for (int32_t i = 0; i < n; i++) {
        if (out[i] == '\n') { out[i] = '\0'; return i; }
    }
    return n;
}
int32_t diri_os_save_file(const char *default_name, const char *ext, char *out, int32_t cap) {
    (void)ext;
    if (!g_window_loop || !out || cap <= 1) return 0;
    char dir[1024];
    int32_t n = win_pick(true, dir, (int32_t)sizeof dir);
    if (n <= 0) return 0;
    while (n > 1 && (dir[n - 1] == '/' || dir[n - 1] == '\\')) dir[--n] = '\0';
    const char *name = (default_name && default_name[0]) ? default_name : "diri-backup.diri-backup";
    int r = snprintf(out, (size_t)cap, "%s/%s", dir, name);
    return (r > 0 && r < cap) ? (int32_t)r : 0;
}

// ── The window's frame between launches ──────────────────────────────────────

const char *plat_home(void) {
    const char *h = getenv("HOME");
#ifdef _WIN32
    if (!h || !h[0]) h = getenv("USERPROFILE");
#endif
    return h ? h : "";
}

static bool frame_path(char *out, size_t cap) {
    const char *h = plat_home();
    return h[0] && snprintf(out, cap, "%s/.diri-odin/window.json", h) < (int)cap;
}

bool plat_load_frame(DiriScreenRect *r, bool *zoomed, bool *full) {
    char path[1024];
    size_t n;
    if (!frame_path(path, sizeof path)) return false;
    char *d = (char *)file_read(path, &n);
    if (!d) return false;
    char buf[512] = {0};
    memcpy(buf, d, n < sizeof buf - 1 ? n : sizeof buf - 1);
    free(d);
    return diri_parse_window_frame_json(buf, r, zoomed, full);
}

void plat_save_frame(DiriScreenRect r, bool zoomed, bool full) {
    char path[1024], dir[1024], buf[256];
    if (!frame_path(path, sizeof path)) return;
    snprintf(dir, sizeof dir, "%s/.diri-odin", plat_home());
    diri_posix_mkdir_0700(dir);
    int32_t n = diri_format_window_frame_json(r, zoomed, full, buf, sizeof buf);
    if (n > 0) diri_atomic_write_file(path, (const uint8_t *)buf, n);
}
