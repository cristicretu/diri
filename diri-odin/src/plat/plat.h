// The seams inside the Linux and Windows halves of the app (platform.h is the seam to Odin).
// plat_common.c sits on three small backends:
//   text    plat_text_ft.c (FreeType, HarfBuzz, fontconfig)   plat_text_dw.cpp (DirectWrite)
//   pixels  plat_gl.c (EGL, GLES 3)                           plat_d3d.cpp (Direct3D 11)
//   window  plat_linux.c (X11)                                plat_win32.c
#ifndef DIRI_PLAT_H
#define DIRI_PLAT_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

#include "../platform.h" // C: plat_d3d.cpp calls diri_os_request_render
#include "../composer_blur_bridge.h"
#include "../surprise_bridge.h" // its four calls are in plat_gl.c and plat_d3d.cpp

#define PLAT_ATLAS 2048
#define PLAT_IMG_ATLAS 4096
#define PLAT_MAX_QUADS 16384

// ── Text ─────────────────────────────────────────────────────────────────────
typedef struct { uint32_t face, id; float x, y; } PlatGlyph; // points from the line's start, y up

typedef struct {
    int32_t left, top; // device pixels from the pen to the bitmap's left edge, and up to its top row
    int32_t w, h;
    bool color;        // px is straight-alpha RGBA; else one coverage byte a pixel
    uint8_t *px;       // malloc'd, the caller frees
} PlatBitmap;

// Opens the system's fonts on another thread, so they are ready when the device is. Once.
void txt_warm(void);
// Shapes one line. Returns the glyph count (never more than cap). Any thread.
int32_t txt_shape(const char *utf8, int32_t len, float pt, int32_t style, PlatGlyph *out, int32_t cap, float *width);
// phase: quarter pixels to the right.
bool txt_raster(uint32_t face, uint32_t id, float pt, float scale, int32_t phase, PlatBitmap *out);
float txt_line_height(float pt, int32_t style);
bool txt_set_terminal_font(const char *family); // true when the family changed
bool txt_set_code_font(const char *family);     // true when the family changed
bool txt_set_ui_font(const char *family);       // true when the skin UI family changed
int32_t txt_list_fonts(char *out_buf, int32_t cap);

// ── Pixels ───────────────────────────────────────────────────────────────────
bool gfx_init(void);               // the device, without a window
bool gfx_attach(void *window);     // draws into this window from now on
void gfx_upload(int32_t tex, int32_t x, int32_t y, int32_t w, int32_t h, const void *px); // tex 0: coverage, 1: RGBA
bool gfx_staged(void);              // glyphs were put before the device was made; gfx_init uploads them
bool gfx_images(int32_t size);     // the RGBA texture is size x size from now on, with what the smaller one held
// part (pixels x y w h, from the top left): only that differs from the frame before; NULL: anything may.
void gfx_frame(const DiriQuad *q, int32_t n, float lw, float lh, float scale, const float bg[4], int32_t pw, int32_t ph, const int32_t part[4]);
bool gfx_read(const DiriQuad *q, int32_t n, float lw, float lh, float scale, const float bg[4], int32_t pw, int32_t ph, uint8_t *rgba);
// The blur behind the composer, the header and the pickers (plat_blur.h). gfx_frame and gfx_read draw
// g_blur's regions, which count the quads they are given.
extern DiriComposerBlurRegion g_blur[DIRI_COMPOSER_BLUR_MAX];
extern int32_t g_blur_n;
// Linux: a picture with a texture of its own, drawn by kinds 12 (a video's frame) and 14 (a picture at
// full size). NULL lets it go. False: it is too large here.
enum { GFX_VIDEO, GFX_WHOLE };
bool gfx_picture(int32_t which, int32_t w, int32_t h, const uint8_t *premultiplied);
bool gfx_blurs(void);              // false: the window is drawn in software, where a blur costs too much
void gfx_blur_drop(void);          // frees its pictures
int32_t gfx_blur_bytes(void);

// ── Window ───────────────────────────────────────────────────────────────────
void win_wake(void);                       // any thread: the main loop looks at its queues
bool plat_is_main_thread(void);
void plat_set_main_thread(void);
void plat_quit(void);                      // Linux: as if the window was closed
void plat_crash_loop(bool idle);           // plat_crash.c: the main loop is about to sleep, or is up again

// ── plat_common.c, for the window backends ───────────────────────────────────
void plat_set_scale(float device_scale);   // the monitor's; zoom is applied here
float plat_zoom(void);
DiriEvent *plat_event(int32_t kind);       // queued; moves and scrolls join the one before
extern double g_plat_event_s; // when the message being handled happened, on plat_now_ms's clock in seconds (0: now)
extern bool g_text_repeat; // the key being handled is repeating while held: marks the text it types
void plat_text_event(const char *utf8, int32_t len);
bool plat_render(int32_t pw, int32_t ph);  // draws a frame now; false when there is no window yet
// Runs due timers, finished background work and the pumps; true when a frame is due. *wait_ms is
// how long the loop may sleep (-1: until something happens).
bool plat_tick(double *wait_ms);
void plat_gfx_lost(void);                  // the textures are gone: draw into new ones
void plat_set_key(bool key);
void plat_set_shown(bool shown);
void plat_will_quit(void);
double plat_now_ms(void);
const float *plat_ime_rect(void);          // logical points
int32_t plat_cursor(void);
bool plat_dark(void);
extern DiriFrameFn g_plat_frame_fn;
const char *plat_home(void);
bool plat_load_frame(DiriScreenRect *r, bool *zoomed, bool *full);
void plat_save_frame(DiriScreenRect r, bool zoomed, bool full);
int32_t plat_seam_at(float x, float y);    // 0 none, 1 drags sideways, 2 up and down
int32_t plat_caption_at(float x, float y); // 0, or the window button under the pointer
void plat_caption_state(int32_t hover, int32_t pressed); // -1: as it was
int32_t plat_caption_pressed(void);
bool plat_take_drag(void);                 // the app asked to move the window with this press
bool plat_windowed(void);
int32_t plat_click_count(float x, float y, double double_ms, float slop); // of the press happening now
uint8_t *plat_resize_rgba(const uint8_t *px, int32_t w, int32_t h, int32_t pw, int32_t ph);
uint8_t *plat_image_read(const char *path, int32_t *w, int32_t *h); // RGBA, malloc'd, or NULL
bool plat_has_gfx(void);
bool plat_images_now(void);                // tests and renders: pictures are read where they are asked for
bool plat_is_video(const char *path);      // plat_media.c, from the name
uint8_t *plat_video_poster(const char *path, int32_t *w, int32_t *h); // plat_media.c: its first frame
bool plat_clip_picture(uint8_t *png, int32_t len, const char *path); // takes png; path: the file it is, or NULL
uint8_t *plat_png(const uint8_t *rgba, int32_t w, int32_t h, int32_t *len); // malloc'd
int32_t plat_http_get(const char *url, uint8_t **out); // plat_events.c: bytes, or -1
void plat_drop_paths(char **paths, int32_t n); // takes the strings
void plat_clip_private(bool on);

// System clipboard (window backends). get: malloc'd UTF-8 or NULL.
uint64_t win_clip_revision(void);
void win_clip_set(const char *utf8, int32_t len);
void win_clip_picture(uint8_t *png, int32_t len, const char *path); // Linux; takes png
char *win_clip_get(int32_t *len);
uint8_t *win_clip_image(int32_t *len, const char **ext); // an encoded image, malloc'd
void win_set_cursor(int32_t kind);
void win_caption(DiriCaption *out);        // style, count, order, left, maximized, active
void win_run(const char *title, int32_t w, int32_t h);
void plat_gfx_start(void); // the graphics device and the glyph atlas; exits without them
void plat_prelayout(int32_t pw, int32_t ph); // lays out one frame before there is a device (Windows)
int32_t win_clip_files(char *out, int32_t cap);
bool win_system_dark(void);
void win_open_url(const char *url);
int32_t win_pick(bool folder, char *out, int32_t cap); // newline separated
void win_notify(const char *title, const char *body, const char *thread_id);

// A pair of connected descriptors diri_fd_poll can wait on (daemon_posix.c / daemon_win32.c).
bool plat_wake_pair(int32_t out[2]);
int32_t diri_fd_poll(const int32_t *fds, int32_t count, int32_t timeout_ms, uint8_t *out_ready);
int32_t diri_fd_read_nonblock(int32_t fd, uint8_t *buf, int32_t cap);
int32_t diri_fd_write_all(int32_t fd, const uint8_t *buf, int32_t len);
void diri_fd_close(int32_t fd);
int32_t diri_posix_mkdir_0700(const char *path);
int32_t diri_atomic_write_file(const char *path, const uint8_t *data, int32_t len);
void diri_sleep_ms(int32_t ms);

// plat_icons.c: coverage of an icon or a logo, px x px.
void icons_raster(bool logo, int32_t id, int32_t px, uint8_t *out);
// plat_svg.c: a project's .svg icon.
uint8_t *svg_raster(const char *data, size_t len, int32_t *w, int32_t *h);

#ifdef __cplusplus
}
#endif
#endif
