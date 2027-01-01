#ifndef DIRI_PLATFORM_H
#define DIRI_PLATFORM_H

#include <stdint.h>
#include <stdbool.h>

typedef struct {
    float x, y, w, h;
    float r, g, b, a;
    float border_r, border_g, border_b, border_a;
    float corner_radius;
    float border_width;
    float shadow_blur;
    float kind; // 0 = sdf rect, 1 = r8 glyph, 2 = analytical sdf shadow
    float u0, v0, u1, v1;
    float clip_x, clip_y, clip_w, clip_h;
    float fade_y0, fade_y1, fade_size, fade_ab; // scroll-edge alpha mask
} DiriQuad;

enum {
    DIRI_EV_NONE = 0,
    DIRI_EV_MOUSE_MOVE = 1,
    DIRI_EV_MOUSE_DOWN = 2,
    DIRI_EV_MOUSE_UP = 3,
    DIRI_EV_SCROLL = 4,
    DIRI_EV_KEY_DOWN = 5,
    DIRI_EV_TEXT = 6,
    DIRI_EV_IME_MARKED = 7,
    DIRI_EV_RESIZE = 8,
    DIRI_EV_RIGHT_MOUSE_DOWN = 9,
    DIRI_EV_DRAG_UPDATE = 10,
    DIRI_EV_DRAG_LEAVE = 11,
    DIRI_EV_DROP_FILES = 12,
    DIRI_EV_NOTIFY_OPEN = 13, /* text = thread id of a clicked system notification */
    DIRI_EV_MIDDLE_CLICK = 14, /* middle button pressed and released in place */
    DIRI_EV_MAGNIFY = 15, /* trackpad pinch: dx = magnification, key = phase bits (1 began, 4 ended, 8 smart zoom) */
    DIRI_EV_KEY_UP = 16, /* a shortcut's key let go (it went down with Cmd or Ctrl): key and mods */
};

/* .phase on DIRI_EV_KEY_DOWN; DIRI_EV_TEXT carries only DIRI_KEY_PHASE_REPEAT. 0: a key with no release to come (a menu item clicked, a synthetic key). */
enum {
    DIRI_KEY_PHASE_HELD = 1,        /* a real key press: a DIRI_EV_KEY_UP follows when it is let go */
    DIRI_KEY_PHASE_REPEAT = 2,      /* the key repeating while held */
    DIRI_KEY_PHASE_MOD_RELEASE = 4, /* a modifier key (Ctrl) was released; key = DIRI_KEY_UNKNOWN */
};

enum {
    DIRI_KEY_UNKNOWN = 0,
    DIRI_KEY_ESCAPE = 1,
    DIRI_KEY_ENTER = 2,
    DIRI_KEY_TAB = 3,
    DIRI_KEY_BACKSPACE = 4,
    DIRI_KEY_DELETE = 5,
    DIRI_KEY_LEFT = 6,
    DIRI_KEY_RIGHT = 7,
    DIRI_KEY_UP = 8,
    DIRI_KEY_DOWN = 9,
    DIRI_KEY_HOME = 10,
    DIRI_KEY_END = 11,
    DIRI_KEY_SPACE = 12,
    DIRI_KEY_A = 13,
    DIRI_KEY_K = 14,
    DIRI_KEY_L = 15,
    DIRI_KEY_N = 16,
    DIRI_KEY_COMMA = 17,
    DIRI_KEY_B = 18,
    DIRI_KEY_SLASH = 19,
    DIRI_KEY_BACKSLASH = 20,
    DIRI_KEY_C = 21,
    DIRI_KEY_T = 22,
    DIRI_KEY_W = 23,
    DIRI_KEY_Z = 24,
    DIRI_KEY_1 = 25,
    DIRI_KEY_2 = 26,
    DIRI_KEY_3 = 27,
    DIRI_KEY_4 = 28,
    DIRI_KEY_5 = 29,
    DIRI_KEY_6 = 30,
    DIRI_KEY_7 = 31,
    DIRI_KEY_8 = 32,
    DIRI_KEY_9 = 33,
    DIRI_KEY_LBRACKET = 34,
    DIRI_KEY_RBRACKET = 35,
    DIRI_KEY_V = 36,
    DIRI_KEY_J = 37,
    DIRI_KEY_X = 38,
    DIRI_KEY_EQUAL = 39,
    DIRI_KEY_MINUS = 40,
    DIRI_KEY_0 = 41,
    DIRI_KEY_P = 42,
    DIRI_KEY_D = 43,
    DIRI_KEY_PAGE_UP = 45,
    DIRI_KEY_PAGE_DOWN = 46,
    DIRI_KEY_R = 47,
    DIRI_KEY_F = 48,
    DIRI_KEY_G = 49,
    DIRI_KEY_S = 50,
    DIRI_KEY_MENU_WELCOME = 44, // Help › Welcome to Diri (menu only, no physical key)
    DIRI_KEY_MENU_WHATS_NEW = 51, // Help › What's New (menu only, no physical key)
    DIRI_KEY_PERIOD = 52,
};

typedef struct {
    int32_t kind;
    float x, y;
    float dx, dy;
    int32_t key;
    uint32_t mods; // 1=shift, 2=ctrl, 4=alt, 8=cmd
    char text[64];
    int32_t text_len;
    int32_t phase; // scroll gesture phase (DIRI_SCROLL_PHASE_*); 0 when the platform does not say
    double timestamp_s; // when it happened, on diri_os_media_time's clock (a joined event: the latest); 0: unknown
} DiriEvent;

/* Events waiting for a frame. It grows, so nothing that went down is left without its release, and
   a frame takes them by swapping buffers: what arrives while that frame runs (a file panel's modal
   loop pumps the run loop) is kept for the next one. */
typedef struct {
    DiriEvent *buf[2];
    int32_t cap[2];
    int32_t n, write; // events in buf[write]
} DiriEvQueue;
DiriEvent *diri_evq_push(DiriEvQueue *q, int32_t kind); // zeroed but for kind and timestamp_s; never NULL
DiriEvent *diri_evq_last(DiriEvQueue *q, int32_t kind); // the newest, when it is of this kind
const DiriEvent *diri_evq_take(DiriEvQueue *q, int32_t *n); // valid until the take after this one
DiriEvQueue *diri_evq_new(void); // tests
void diri_evq_free(DiriEvQueue *q);

enum {
    DIRI_SCROLL_PHASE_NONE = 0,
    DIRI_SCROLL_PHASE_BEGAN = 1,
    DIRI_SCROLL_PHASE_CHANGED = 2,
    DIRI_SCROLL_PHASE_ENDED = 3,
    DIRI_SCROLL_PHASE_CANCELLED = 4,
    DIRI_SCROLL_PHASE_MOMENTUM = 5,
    DIRI_SCROLL_PHASE_NOTCH = 6, // a mouse wheel's click (macOS): scroll_physics.odin eases it
};

typedef struct {
    float u0, v0, u1, v1;
    float w, h;
    float bearing_x, bearing_y;
    float advance;
} DiriGlyph;

typedef struct {
    float u0, v0, u1, v1;
    float x, y, w, h; // Offset from string origin (x, baseline_y)
} DiriShapedGlyph;

typedef struct {
    float frame_ms;
    float input_to_submit_ms;
    float rss_mb;
    uint32_t quad_count;
    uint32_t atlas_glyphs;
    float first_frame_ms;
} DiriMetrics;

#define DIRI_TRIGGER_DIRECT 0 /* click/key/resize rendered immediately */
#define DIRI_TRIGGER_ANIM   1 /* display link tick while animating */
#define DIRI_TRIGGER_INPUT  2 /* display link tick after scroll/pointer */
#define DIRI_TRIGGER_DATA   3 /* display link tick after streamed data or a timer */

#define DIRI_TICK_PAUSE 0 /* nothing to draw: pause the display link (0 Hz idle) */
#define DIRI_TICK_SKIP  1 /* ambient animation not due yet at this vsync */
#define DIRI_TICK_INPUT 2 /* render: input or data arrived */
#define DIRI_TICK_ANIM  3 /* render: animation frame due */
int32_t diri_os_anim_fps(void);
int32_t diri_pacing_link_fps(bool needs_frame, bool want_anim, int32_t anim_fps, int32_t display_fps, double ms_since_input);
int32_t diri_pacing_on_tick(bool needs_frame, bool want_anim, int32_t anim_fps, int32_t display_fps, double ms_since_frame);
float diri_pacing_dt(double since_s, bool was_animating, int32_t display_fps);
bool diri_pacing_drain(double wait_ms, double work_ms, double vsync_ms, double ms_since_drain);
double diri_pacing_input_delay_ms(int32_t link_fps, bool link_running, int32_t display_fps, double ms_since_frame);
typedef struct { float buf[4]; int32_t n; } DiriHzProbe;
int32_t diri_pacing_probe_hz(DiriHzProbe *p, float interval_ms, int32_t current_hz);
bool diri_pacing_wake_immediate(bool link_running, int32_t display_fps, double ms_since_frame);

/* Pacing + cost of the last rendered frame. Layout mirrored by Frame_Stats in perf_recorder.odin. */
typedef struct {
    uint64_t serial;
    double t_start_ms;
    float interval_ms;      /* since the previous rendered frame */
    float budget_ms;        /* display refresh interval (8.33 at 120 Hz) */
    float cpu_ms;           /* whole renderNow */
    float app_ms;           /* app_frame (Odin) */
    float drawable_wait_ms; /* blocked in nextDrawable */
    float encode_ms;        /* Metal encode + commit */
    float gpu_ms;           /* GPU time of the most recently completed frame */
    int32_t missed;         /* vsyncs missed before this frame (continuous streams only) */
    int32_t continuous;
    int32_t display_hz;
    int32_t trigger;
    uint32_t quads;
    float rss_mb;
} DiriFrameStats;

void diri_os_last_frame_stats(DiriFrameStats *out);
bool diri_os_headless_init(float backing_scale, float ui_zoom);
void diri_os_headless_frame_tick(void);
void diri_os_headless_run_loop(double seconds);
void diri_os_wake_counts(int32_t *render, int32_t *after);
void diri_os_headless_live(bool on, bool occluded, bool key);
bool diri_os_headless_wait(double seconds);
double diri_os_headless_timer_in_ms(void);
bool diri_os_headless_take_timer(void);
void diri_os_headless_live_counts(int32_t *out_wakes4, int32_t *out_loop_wakes);
void diri_os_proc_usage(double *out_cpu_ms, uint64_t *out_idle_wakeups, uint64_t *out_interrupt_wakeups);
float diri_os_footprint_mb(void);      // phys_footprint of this process (bench)
void diri_os_mem_pressure_start(void); // macOS DISPATCH_SOURCE_TYPE_MEMORYPRESSURE listener
int32_t diri_os_mem_pressure_poll(uint32_t *out_seq); // 0=normal, 1=warn, 2=critical (atomic)
uint64_t diri_os_proc_tree_rss_bytes(const int32_t *root_pids, int32_t count, uint64_t *out_rss_bytes);
double diri_os_uptime_ms(void);         // ms since the platform constructor ran (bench)
void *diri_vm_alloc(size_t size);       // zero-filled anonymous pages (bg_temp.odin)
void diri_vm_free(void *p, size_t size);     // hand freed-but-cached malloc pages back to the OS
bool diri_os_headless_render_png(const char *path, int32_t quad_count, float logical_w, float logical_h, const float *bg);

/* ── The welcome's closing wave (wave.odin, wave_bridge.m) ─────────────────── */
#define DIRI_WAVE_OFF      0
#define DIRI_WAVE_CAPTURE  1 /* this frame is drawn as usual and kept: what the wave leaves */
#define DIRI_WAVE_PICTURES 2 /* the app draws into a picture and the wave draws the window */
#define DIRI_WAVE_COLOUR   3 /* the app draws the window; the wave adds its colour on top */
#define DIRI_WAVE_DOTS     96

/* Matches WaveU in wave.metal and Wave_U in wave.odin: 4-byte members only. */
typedef struct {
    float size[2], px[2];
    float ox, oy, spine, radius, squash, time, energy, swell;
    float gravity, glow, clear_radius, rim, tilt, hold, hair_clear_radius;
    int32_t ring, launched, content, live;
    float fade;
    float amplitude, lens_width, aberration, blur, blur_ahead, blur_behind, near_blur;
    float lead, tail, strength;
    float rim_width, rim_softness, corner, uneven, pulse;
    float hair_w, hair_o, hair_white;
    int32_t pal_count;
    float pal[9][3], ahead[3], behind[3], lumps[7][3];
    float dot_size, dot_scale;
} DiriWaveU;

typedef struct {
    int32_t mode;
    float blur_pt; /* far blur radius, wave points */
    float dot_pt;  /* largest dot, wave points */
    int32_t dot_count;
    DiriWaveU u;   /* px, dot_size and dot_scale are filled in here */
    float dots[DIRI_WAVE_DOTS][4]; /* x, y, opacity, size */
} DiriWaveFrame;

void diri_os_wave_prepare(void);  /* compiles the pipelines in the background */
void diri_os_wave_frame(const DiriWaveFrame *f); /* for the frame being built; NULL = none */
void diri_os_wave_release(void);
void diri_os_wave_drop(void); /* ends it now: hidden, closed, or the pictures no longer fit */
bool diri_os_wave_lost(void);     /* the platform had to end it (window hidden, resized, moved) */
int32_t diri_os_wave_bytes(void); /* GPU memory held for the wave; 0 when none */

void diri_os_headless_keep_alpha(bool on); /* PNGs keep the window's alpha (default: opaque backdrop) */
double diri_os_headless_frame_gpu_ms(int32_t quad_count, float logical_w, float logical_h, const float *bg);
float diri_os_window_corner(void); /* radius of the window's corners, 0 in full screen */

typedef struct {
    float x, y, w, h;
} DiriScreenRect;

typedef void (*DiriVoidFn)(void *ctx);

// Odin exports this single entry callback; platform calls it on every event / animation tick.
// Returns true if another animation frame is requested (otherwise platform drops to 0 Hz idle!).
typedef bool (*DiriFrameFn)(
    const DiriEvent *events,
    int32_t event_count,
    float width,
    float height,
    float dt,
    DiriQuad *out_quads,
    int32_t max_quads,
    int32_t *out_quad_count,
    float *out_bg_rgba,
    bool *out_dark_chrome,
    float *out_ime_rect // x, y, w, h of focused text caret for CJK IME popup!
);

typedef struct { float cx, cy, dot, gap, r, g, b, a, speed; uint64_t key; const float *keys; int32_t steps; float period; float clip[4], fade[4]; } DiriMark; // key: owner id (thread), stable across frames; keys: brightness, 9 x (steps + 1)
// One quad that loops (ca_sprites.odin): opacity and offsets over a cycle, steps + 1 values each.
typedef struct {
    float x, y, w, h;         // at rest
    float tx, ty, tw, th;     // everything it covers while moving
    float r, g, b, a, radius;
    float u0, v0, u1, v1;     // glyph atlas, when glyph
    float clip[4], fade[4];   // the quad's: x y w h, and y0 y1 size ab (w or size 0 = none)
    uint64_t key;
    const float *opacity, *dx, *dy, *angle; // angle: radians, clockwise around its middle
    int32_t steps, glyph;
    float period;
} DiriSprite;
void diri_os_sprites_set(const DiriSprite *sprites, int32_t n);
int32_t diri_os_sprites_count(void);
typedef struct { // Film_Out in ca_film.odin
    float x, y, w, h;
    float clip[4], fade[4];
    uint64_t look; // names the sheet of pictures it plays
    int32_t steps;
    float period;
} DiriFilm;
bool diri_os_film_ready(uint64_t look);
bool diri_os_film_make(uint64_t look, const DiriQuad *quads, int32_t n, int32_t w, int32_t h, int32_t steps);
void diri_os_films_set(const DiriFilm *films, int32_t n);
bool diri_os_marks_supported(void);
double diri_os_media_time(void); // CACurrentMediaTime: the clock of frames and events, read now
double diri_os_frame_time(void); // the same clock, fixed for the frame being built (its vsync when one drove it); now outside a frame
void diri_os_headless_images_async(void);
void diri_os_headless_images_hold(bool on);
bool diri_os_headless_images_arrive(void);
double diri_os_headless_gpu_ms(int32_t quad_count, float logical_w, float logical_h, float sx, float sy, float sw, float sh, int32_t reps);
void diri_os_marks_set(const DiriMark *marks, int32_t n);
// Tooltips above web pages (over_pages.odin): n rects (x, y, w, h) and their quad spans [from, to).
void diri_os_over_pages_set(const float *rects, const int32_t *spans, int32_t n);
/* Archived rows crumbling (archive_dissolve.odin): n rows of 8 floats (x, y, w, h, q0, q1, progress,
   seed) and the ember colour, for the frame the app just built. */
void diri_os_dissolve_set(const float *rows, int32_t n, const float *ember);
void diri_os_marks_test_attach(float w, float h);
/* Tests (macOS): a view in a window never shown. push queues an event as AppKit's handlers do; frame
   runs one frame of it through `fn` without presenting and returns how many events it was given. */
bool diri_os_test_view_open(float w, float h);
void diri_os_test_view_push(int32_t kind);
int32_t diri_os_test_view_frame(bool (*fn)(const DiriEvent *ev, int32_t n, float dt));
bool diri_os_test_view_wants_frame(void);
int32_t diri_os_test_swallowed_key(uint16_t key_code, const char *chars, const char *source, const char *composing);
void diri_os_test_view_close(void);
int32_t diri_os_marks_frames(float *out_xywh, uint64_t *out_keys, int32_t cap, int32_t *out_builds);
typedef bool (*DiriPumpFn)(void);
void diri_os_set_pump_fn(DiriPumpFn fn);
void diri_os_set_term_pump_fn(DiriPumpFn fn);
void diri_os_request_term_pump_after(double delay_ms);
bool diri_os_fd_ready(int32_t fd);
bool diri_os_width_warm(const char *utf8, int32_t len, float size_pt, int32_t style, bool glyphs);
void diri_os_glyphs_ahead(void);
int32_t diri_os_widths_load(const char *path);
bool diri_os_widths_save(const char *path, int32_t min_new);
void diri_os_run(const char *title, int32_t width, int32_t height, DiriFrameFn frame_fn);
// font_style: 0=UI Regular, 1=UI Medium, 2=UI Semibold, 3=Mono Tabular, ..., 10=Terminal
// origin_x: where the text will be drawn (points). Glyph x comes back relative to it, with the
// subpixel phase taken from the absolute position, so a glyph lands on the same pixel however
// its line is split into differently coloured runs.
int32_t diri_os_shape_text(
    const char *utf8,
    int32_t utf8_len,
    float size_pt,
    int32_t font_style,
    float origin_x,
    DiriShapedGlyph *out_glyphs,
    int32_t max_glyphs,
    float *out_width
);
float diri_os_line_height(float size_pt, int32_t font_style);
// Sets the custom terminal font family (UTF-8; empty or NULL restores system monospace).
void diri_os_set_terminal_font(const char *family);
// Sets the custom code/diff monospace font family (UTF-8; empty or NULL restores system monospace).
void diri_os_set_code_font(const char *family);
// Sets the active OS skin UI font family (UTF-8; empty or NULL restores system UI font).
void diri_os_set_ui_font(const char *family);
// Adds a font file (TTF/OTF bytes, copied) that diri_os_set_ui_font can then name by its family, in
// this process only. Nothing is installed. False when the bytes are no font.
bool diri_os_add_ui_font(const void *data, int32_t len);
// Hides native OS traffic lights while keeping hit targets when an OS skin draws custom orbs.
void diri_os_set_custom_traffic_lights(bool custom);
// Completely hides native macOS traffic lights (including hit targets) when a skin draws its own caption bar.
void diri_os_set_hide_traffic_lights(bool hide);
// Performs a native window caption action: 1=minimize, 2=maximize/zoom, 3=close.
void diri_os_window_caption_action(int32_t action);
// Writes installed font families as "M\t<Family>\n" (monospace/terminal) or "P\t<Family>\n" (other).
int32_t diri_os_list_fonts(char *out_buf, int32_t cap);
void diri_os_get_metrics(DiriMetrics *out);
void diri_os_set_cursor(int32_t cursor_kind); // 0=arrow, 1=pointer, 2=ibeam, 3=ew-resize
int32_t diri_os_device_name(char *out_buf, int32_t buf_cap);
// Renders crisp Retina CoreGraphics Bezier agent brand logos into the Metal R8 atlas:
// logo_id: 0=Claude, 1=Codex/OpenAI, 2=Pi, 3=Gemini, 4=OpenCode, 5=Aider, 6=Amp
bool diri_os_agent_logo(int32_t logo_id, float size_pt, DiriGlyph *out_glyph);
bool diri_os_ui_icon(int32_t icon_id, float size_pt, DiriGlyph *out_glyph);
float diri_os_titlebar_center_y(void);
float diri_os_traffic_lights_right(void);
void diri_os_set_ui_zoom(float zoom);
// The shortcut a menu item made with (key, mods) shows; as_made puts its own back (keybindings.odin).
void diri_os_menu_set_key(int32_t key, uint32_t mods, const char *equiv, uint32_t equiv_mods, bool as_made);
float diri_os_get_ui_zoom(void);
float diri_os_pixel_scale(void); // device pixels per logical point, zoom included
uint32_t diri_os_atlas_gen(void); // bumps whenever the glyph atlas is reset
float diri_os_first_frame_ms(void);
void diri_os_begin_titlebar_drag(void);
/* The window's own buttons, where the app draws them (window_chrome.odin). macOS draws its own. */
typedef struct {
    int32_t style;     /* 0: the system draws them, 1: Windows, 2: Linux */
    int32_t count;
    int32_t order[4];  /* left to right: 1 minimize, 2 maximize, 3 close */
    int32_t hover, pressed; /* one of those, or 0 */
    bool left, maximized, active;
} DiriCaption;
void diri_os_caption(DiriCaption *out);
void diri_os_set_caption_rects(const float *xywh, int32_t count); /* in the same order */
void diri_os_set_after_first_frame_cb(DiriVoidFn cb, void *ctx);
void diri_os_dispatch_async_bg(DiriVoidFn bg_fn, DiriVoidFn main_done_fn, void *ctx);
void diri_os_dispatch_async_low(DiriVoidFn bg_fn, DiriVoidFn main_done_fn, void *ctx);
void diri_os_set_will_quit_fn(DiriVoidFn fn);
void diri_os_request_render(void);
void diri_os_request_render_after(double delay_ms); /* one-shot, main thread */
bool diri_os_scroller_overlay(void); /* NSScroller.preferredScrollerStyle == overlay, observed */
bool diri_os_window_is_key(void);
DiriScreenRect diri_clamp_window_frame(
    DiriScreenRect desired,
    const DiriScreenRect *screens,
    int32_t screen_count,
    float min_w,
    float min_h
);
bool diri_parse_window_frame_json(
    const char *json,
    DiriScreenRect *out_rect,
    bool *out_zoomed,
    bool *out_fullscreen
);
int32_t diri_format_window_frame_json(
    DiriScreenRect rect,
    bool zoomed,
    bool fullscreen,
    char *out_buf,
    int32_t cap
);
void diri_os_watch_fd(int32_t fd);
void diri_os_watch_extra_fd(int32_t fd);
void diri_os_unwatch_extra_fd(int32_t fd);
int32_t diri_os_fd_take(int32_t fd, uint8_t *out, int32_t cap);
int32_t diri_os_fd_watch_pump(int32_t fd);
int32_t diri_os_fd_pending(int32_t fd);
int32_t diri_os_fd_write(int32_t fd, const uint8_t *buf, int32_t len);
void diri_os_fd_watches_rearm(void);
void diri_os_set_anim_fps(int32_t fps);
void diri_os_open_url(const char *url);
// The name of the app that opens web links ("Safari"). Returns its length, 0 when not known.
int32_t diri_os_default_browser_name(char *out, int32_t cap);
#ifdef __APPLE__
void diri_os_open_url_background(const char *url);
#endif
void diri_os_clipboard_use_private(bool on);
bool diri_os_clipboard_has_content(void);
void diri_os_popup_edit_menu(float x, float y, int32_t flags);
int32_t diri_key_equivalent_route(int32_t key, uint32_t mods, uint32_t ch, bool web_focused);

void diri_os_clipboard_set(const char *utf8, int32_t len);
void diri_os_clipboard_set_rich(const char *utf8, int32_t len, const char *html, int32_t html_len); // the text, and the same as HTML; Linux and Windows take the text
bool diri_os_clipboard_set_picture(const char *path); // the picture, and its file when it is one
int32_t diri_os_clipboard_text_len(void);
int32_t diri_os_clipboard_get(char *out_buf, int32_t cap);
int32_t diri_os_clipboard_extract_files(const char *save_dir, char *out_buf, int32_t cap);
// clip_peek.odin. Linux and Windows track changes for paste but don't preview pictures.
int64_t diri_os_clipboard_change(void);
bool diri_os_clipboard_peek_begin(void);
void diri_os_clipboard_peek_end(void);
int32_t diri_os_clipboard_peek_tex(float *aspect, float *u0, float *v0, float *u1, float *v1);
int32_t diri_os_take_dropped_path(int32_t idx, char *out_buf, int32_t cap);

// File drag in progress (drop_overlay.odin). Counts are of the dragged items; images and folders
// count readable items only. Returns a generation that changes on every draggingEntered.
typedef struct {
    int32_t items;
    int32_t images;
    int32_t folders;
    int32_t unreadable;
    int32_t raw_image; // image data with no file behind it (saved to a file on drop)
    int32_t from_chat; // a picture or video dragged out of this window
} DiriDragPayload;
uint32_t diri_os_drag_payload(DiriDragPayload *out);
// Whether the surface under the pointer takes the drop; read by draggingUpdated/performDragOperation.
void diri_os_set_drop_accept(bool accept);

// Agent alerts (no-ops unless running as the bundled app with a main window)
bool diri_os_notify_setup(bool request_auth);
void diri_os_notify_post(const char *ident, const char *thread_id, const char *title, const char *body);
void diri_os_notify_remove(const char *ident);
void diri_os_notify_request_auth(void);
void diri_os_notify_refresh_status(void);
/* -2 unavailable (not the bundled app), -1 not read yet, else UNAuthorizationStatus */
int32_t diri_os_notify_auth_status(void);
bool diri_os_notify_sound_muted_by_system(void);
void diri_os_open_notification_settings(void);
void diri_os_open_privacy_settings(int32_t which);
void diri_os_activate_app(void);
void diri_os_allow_computer_use(int32_t which);
bool diri_os_set_bundle_audio_muted(const char *bundle_id, bool muted, char *err_buf, int32_t err_cap);
bool diri_os_is_bundle_audio_muted(const char *bundle_id);
int32_t diri_os_bundle_location_kind(void);
bool diri_os_move_to_applications(char *err_buf, int32_t cap);
void diri_os_play_sound(const char *name); /* a /System/Library/Sounds name, at alert volume */
void diri_os_play_alert_sound(void);
bool diri_os_alert_pcm_play(const float *samples, int32_t frames, double rate, float volume); /* synthesized alert PCM, at alert volume */
void diri_os_set_dock_badge(int32_t count);
bool diri_os_app_is_active(void);
bool diri_os_window_is_shown(void);   /* on screen: not hidden, not minimised */
bool diri_os_window_is_seen(void);    /* shown, and not covered by other windows as far as the system says */
void diri_os_request_attention(void); /* one Dock bounce (informational) while Diri isn't active */
void    diri_os_clear_dropped_paths(void);
int32_t diri_os_pick_files(char *out_buf, int32_t cap);
int32_t diri_os_probe_path(const char *path);
int32_t diri_os_pick_folder(char *out_buf, int32_t cap);
int32_t diri_os_pick_folder_from(const char *start, char *out_buf, int32_t cap); // opens in `start`, where the panel can
int32_t diri_os_save_file(const char *default_name, const char *ext, char *out_buf, int32_t cap);
int32_t diri_os_pick_file(const char *ext, char *out_buf, int32_t cap);
int64_t diri_os_local_day_start_unix(void);

typedef struct {
    char conversation_id[64];
    char title[160];
    char workspace_uris[512];
    char first_user[320];
    int64_t last_modified_unix;
} DiriAgyConv;

// Read-only lookup of Antigravity CLI root conversations from conversation_summaries.db
int32_t diri_os_agy_load_conversations(
    const char *db_path,
    DiriAgyConv *out_items,
    int32_t max_items
);
// Async image atlas loader for Markdown ![alt](url) previews:
// Returns 1 if ready (populates out_w/out_h/u0..v1), 0 if loading, -1 if failed.
uint32_t diri_os_image_gen(void); // changes whenever an image finishes loading
int32_t diri_os_img_atlas_size(void); // the image texture's side in pixels, 0 before the first image
int32_t diri_os_image_slot(
    const char *url,
    float *out_w,
    float *out_h,
    float *out_u0,
    float *out_v0,
    float *out_u1,
    float *out_v1
);
// The attachment zoom view's full-size image (attachment_zoom.odin): 1 ready, 0 loading, -1 none.
// NULL or "" releases it.
int32_t diri_os_zoom_image(const char *path, float *out_w, float *out_h);
// Animated images in the atlas (whats_new.odin). diri_os_image_frames: how many frames a local
// file has (1 = a still, 0 = not known yet), with each frame's delay in ms. diri_os_image_show_frame
// puts frame `idx` in the place diri_os_image_slot gave the file; returns the frame there now.
int32_t diri_os_image_frames(const char *path, float *out_delays_ms, int32_t cap);
int32_t diri_os_image_show_frame(const char *path, int32_t idx);
int32_t diri_os_image_update_rgba(
    const char *key,
    const uint8_t *rgba,
    int32_t w,
    int32_t h,
    float *out_u0,
    float *out_v0,
    float *out_u1,
    float *out_v1
);

// Native Phone pane bridge (src/phone_pane_bridge.m)
int32_t diri_os_phone_list_windows(uint8_t *out_json, int32_t cap);
int32_t diri_os_phone_capture_window(
    uint32_t wid, float crop_x, float crop_y, float crop_w, float crop_h,
    uint8_t *out_rgba, int32_t max_bytes, int32_t *out_w, int32_t *out_h,
    uint64_t prev_hash, uint64_t *out_hash
);
int32_t diri_os_phone_decode_bytes(
    const uint8_t *bytes, int32_t byte_len,
    uint8_t *out_rgba, int32_t max_bytes, int32_t *out_w, int32_t *out_h,
    uint64_t prev_hash, uint64_t *out_hash
);
bool diri_os_phone_save_crop_png(
    const uint8_t *rgba, int32_t w, int32_t h,
    float nx, float ny, float nw, float nh, const char *out_path
);
bool diri_os_phone_post_click(uint32_t wid, float wx_norm, float wy_norm);
bool diri_os_phone_post_swipe(uint32_t wid, float x0_norm, float y0_norm, float x1_norm, float y1_norm, int32_t duration_ms);
bool diri_os_phone_post_text(uint32_t wid, const char *utf8);
bool diri_os_phone_post_shortcut(uint32_t wid, uint16_t keycode, uint32_t mod_flags);

// Window screenshot Accessibility element tree bridge (src/window_ax_bridge.m)
int32_t diri_os_capture_window_ax(
    uint32_t wid, int32_t pid, int32_t img_w, int32_t img_h,
    float crop_x, float crop_y, float crop_w, float crop_h,
    uint8_t *out_json, int32_t cap
);

// Hardware-decoded AVPlayer video playback bridge (src/video_bridge.m)
bool    diri_os_video_open(const char *path);
void    diri_os_video_close(void);
uint32_t diri_os_video_frames(void); /* shown so far, for tests */
double  diri_os_video_length_ms(const char *path); /* 0 until its poster has been read */
void    diri_os_video_set_playing(bool playing);
void    diri_os_video_seek_ms(double ms);
void    diri_os_video_set_rate(float rate);
void    diri_os_video_set_muted(bool muted);
bool    diri_os_video_poll(double *out_time_ms, double *out_dur_ms, float *out_w, float *out_h, bool *out_playing);
void    diri_os_reveal_in_finder(const char *path);

// macOS Sparkle 2 dynamic bridge + NSURLSession Appcast fallback (src/sparkle_bridge.m)
void    diri_os_updater_init(void);
bool    diri_os_updater_has_sparkle(void);
void    diri_os_updater_check_for_updates(void);
bool    diri_os_updater_auto_checks(void);
bool    diri_os_updater_check_in_background(void);
void    diri_os_updater_menu_check(void);
int32_t diri_os_updater_staged(char *out_buf, int32_t cap);
void    diri_os_updater_menu_restart(void);
int32_t diri_os_updater_fetch_appcast(const char *url, char *out_buf, int32_t cap);
int32_t diri_os_app_version(char *out_buf, int32_t cap);
int32_t diri_os_app_build(char *out_buf, int32_t cap);
int32_t diri_os_app_build_label(char *out_buf, int32_t cap);

// Native macOS WKWebView Browser preview bridge (src/browser_bridge.m)
#ifndef DIRI_BROWSER_STATE_DEFINED
#define DIRI_BROWSER_STATE_DEFINED
typedef struct {
    char url[2048];
    char title[160];
    bool can_go_back;
    bool can_go_forward;
    bool is_loading;
    float progress;
    char error_text[256];
} DiriBrowserState;
/* macOS system appearance (cached; an appearance change requests a frame). */
bool diri_os_system_is_dark(void);

#endif

int32_t diri_os_browser_create(const char *initial_url);
void    diri_os_browser_destroy(int32_t slot);
void    diri_os_browser_navigate(int32_t slot, const char *url);
void    diri_os_browser_reload(int32_t slot);
void    diri_os_browser_stop(int32_t slot);
// Next link middle-clicked (or ⌘-clicked) in a web page, 0 when there is none.
int32_t diri_os_browser_take_link(char *out, int32_t cap);
// Typing goes to the app's own view until focus_return, which gives it back to the web page that had it.
void    diri_os_focus_take(void);
void    diri_os_focus_return(void);
int32_t diri_os_browser_focused_slot(void);
void    diri_os_browser_blur(void);
void    diri_os_browser_go_back(int32_t slot);
void    diri_os_browser_go_forward(int32_t slot);
void    diri_os_browser_set_frame(int32_t slot, float x, float y, float w, float h, bool visible);
void    diri_os_browser_set_corners(int32_t slot, float radius, bool left, bool right); // the page's bottom corners
void    diri_os_browser_hide_all(void);
void    diri_os_set_seams(const float *rects, int32_t count);
void    diri_os_browser_hide_all_except(int32_t active_slot_a, int32_t active_slot_b, int32_t active_slot_c, int32_t active_slot_d);
bool    diri_os_browser_get_state(int32_t slot, DiriBrowserState *out_state);
bool    diri_os_browser_read_page(int32_t slot);
int32_t diri_os_browser_page_poll(int32_t slot, char *out, int32_t cap);
bool    diri_os_browser_picker_start(int32_t slot, int32_t mode, const char *save_dir);
void    diri_os_browser_picker_stop(int32_t slot);
int32_t diri_os_browser_picker_poll(int32_t slot, char *out_json, int32_t cap);
int32_t diri_proc_stop_owned(int32_t pid);

// Native macOS Voice Bridge: AVSpeechSynthesizer TTS + SFSpeechRecognizer / AVAudioEngine STT (src/voice_bridge.m)
void    diri_os_tts_speak(const char *utf8, float rate);
void    diri_os_tts_enqueue(const char *utf8, float rate);
void    diri_os_tts_speak_with_voice(const char *utf8, float rate, const char *voice_id);
bool    diri_os_tts_pcm_play(const float *samples, int32_t frames, double sample_rate, bool interrupt_first);
void    diri_os_tts_stop(void);
bool    diri_os_tts_is_speaking(void);
bool    diri_os_stt_start(void);
void    diri_os_stt_stop(void);
bool    diri_os_stt_is_listening(void);
float   diri_os_stt_audio_level(void);
int32_t diri_os_stt_poll_transcript(char *out_buf, int32_t cap, bool *out_is_final);
int32_t diri_os_stt_last_error(char *out_buf, int32_t cap);
void    diri_os_voice_permission_status(bool *out_mic_granted, bool *out_speech_granted);
void    diri_os_voice_permission_states(int32_t *out_mic, int32_t *out_speech);

// Reactive Event Engine Bridge: Crypto HMAC, Loopback HTTP Webhook Listener, Slack Socket Mode, Outbound HTTP POST (src/events_bridge.m)
void    diri_crypto_hmac_sha256_hex(const uint8_t *secret, int32_t secret_len, const uint8_t *data, int32_t data_len, char *out_hex65);
void    diri_crypto_hmac_sha1_hex(const uint8_t *secret, int32_t secret_len, const uint8_t *data, int32_t data_len, char *out_hex41);
bool    diri_crypto_const_eq(const uint8_t *a, int32_t a_len, const uint8_t *b, int32_t b_len);

typedef struct {
    const char *method;
    const char *path;
    const char *headers_flat;
    int32_t headers_flat_len;
    const uint8_t *body;
    int32_t body_len;
} DiriWebhookRequest;

typedef struct {
    int32_t status_code;
    char body[4096];
    int32_t body_len;
} DiriWebhookResponse;

typedef void (*DiriWebhookHandlerFn)(const DiriWebhookRequest *req, DiriWebhookResponse *resp, void *ctx);

int32_t diri_webhook_server_start(int32_t port);
void    diri_webhook_server_stop(void);
int32_t diri_webhook_server_listen_fd(void);
int32_t diri_webhook_server_port(void);
int32_t diri_webhook_server_poll(DiriWebhookHandlerFn handler, void *ctx);

bool    diri_slack_socket_start(const char *app_token, const char *bot_token);
void    diri_slack_socket_stop(void);
int32_t diri_slack_socket_poll_event(char *out_buf, int32_t cap);
int32_t diri_slack_socket_status(char *out_err_buf, int32_t err_cap);

int32_t diri_http_post_json(const char *url, const char *auth_header, const char *extra_headers, const char *body, int32_t body_len, char *out_resp, int32_t resp_cap);
/* Streaming request for MCP servers: head ("name: value\n" lines, names lowercased), then the body. */
typedef void (*DiriHttpHeadFn)(void *ctx, int32_t status, const char *headers);
typedef int32_t (*DiriHttpChunkFn)(void *ctx, const char *data, int32_t len); /* 0 = stop reading */
int32_t diri_http_stream(const char *method, const char *url, const char *headers, const char *body, int32_t body_len, int32_t idle_s, DiriHttpHeadFn on_head, DiriHttpChunkFn on_chunk, void *ctx);

/* macOS system appearance (cached; an appearance change requests a frame). */
bool diri_os_system_is_dark(void);

/* integration_bridge.m */
#ifdef __OBJC__
void    diri_os_queue_open_urls(NSArray<NSURL *> *urls);
#endif
int32_t diri_os_take_open(char *out, int32_t cap);
void    diri_os_show_notice(const char *title, const char *body);
int32_t diri_os_login_item_status(const char *plist);
int32_t diri_os_login_item_set(const char *plist, bool on, char *err, int32_t err_cap);
void    diri_os_login_items_open_settings(void);
int32_t diri_bundle_string(const char *app_path, const char *key, char *out, int32_t cap);
void diri_os_quit(void); /* asks the app to quit, as its menu does */
int32_t diri_os_main_bundle(char *out_path, int32_t cap);
bool    diri_os_other_copy(const char *bundle_id, const char *exe_name, int32_t action);

#endif
