#ifndef DIRI_CUA_SHIMS_H
#define DIRI_CUA_SHIMS_H

#include <stdbool.h>
#include <stdint.h>
#include "cua_overlay_track.h"

#ifdef __cplusplus
extern "C" {
#endif

// ── Cross-Platform HAL Structures (C ABI shared by macOS / Linux / Windows) ──

typedef struct {
    bool accessibility;
    bool screen_recording;
    bool skylight;
} CuaPermissions;

typedef struct {
    uint32_t window_id;
    int32_t  pid;
    float    x, y, w, h;
    int32_t  layer;
    bool     is_onscreen;
    bool     is_iphone_mirror;
    bool     is_off_space;
    bool     is_chromium;
    char     app_name[128];
    char     title[256];
    char     bundle_id[128];
} CuaWindowInfo;

enum {
    CUA_ROLE_GENERIC     = 0,
    CUA_ROLE_BUTTON      = 1,
    CUA_ROLE_LINK        = 2,
    CUA_ROLE_TEXT_FIELD  = 3,
    CUA_ROLE_CHECKBOX    = 4,
    CUA_ROLE_SELECT      = 5,
    CUA_ROLE_TAB         = 6,
    CUA_ROLE_MENU_ITEM   = 7,
    CUA_ROLE_IMAGE       = 8,
    CUA_ROLE_STATIC_TEXT = 9,
    CUA_ROLE_SCROLL_AREA = 10,
    CUA_ROLE_SLIDER      = 11,
    CUA_ROLE_SWITCH      = 12,
    CUA_ROLE_TABLE       = 13,
    CUA_ROLE_ROW         = 14,
    CUA_ROLE_CELL        = 15,
    CUA_ROLE_MENU        = 16,
    CUA_ROLE_DISCLOSURE  = 17,
    CUA_ROLE_DIALOG      = 18,
};

enum {
    CUA_FLAG_FOCUSABLE     = 1 << 0,
    CUA_FLAG_FOCUSED       = 1 << 1,
    CUA_FLAG_ENABLED       = 1 << 2,
    CUA_FLAG_CHECKED       = 1 << 3,
    CUA_FLAG_EDITABLE      = 1 << 4,
    CUA_FLAG_SCROLLABLE    = 1 << 5,
    CUA_FLAG_OCR_DERIVED   = 1 << 6,
    CUA_FLAG_EXPANDED      = 1 << 7,
    CUA_FLAG_SELECTED      = 1 << 8,
    CUA_FLAG_SECURE         = 1 << 9,
    CUA_FLAG_WINDOW_CHROME  = 1 << 10,
    CUA_FLAG_MENU_COLLAPSED = 1 << 11,
};

// Structured action delivery outcomes (stolen from agent-desktop + cua-driver).
enum {
    CUA_ACT_FAILED         = 0,
    CUA_ACT_OK_VERIFIED    = 1,
    CUA_ACT_OK_UNVERIFIED  = 2,
    CUA_ACT_STALE_REF      = 3,
    CUA_ACT_POLICY_REFUSED      = 4,
    CUA_ACT_UNCERTAIN           = 5,
    CUA_ACT_WEB_EDITOR_PRESERVE = 6,
};

// Pre-action Act-Time Target Guard outcomes (O(1) AX fingerprint & micro-crop checks).
enum {
    CUA_GUARD_OK                = 0,
    CUA_GUARD_GONE              = 1,
    CUA_GUARD_ROLE_CHANGED      = 2,
    CUA_GUARD_RELABELLED        = 3,
    CUA_GUARD_MOVED             = 4,
    CUA_GUARD_RESIZED           = 5,
    CUA_GUARD_HIT_TEST_MISMATCH = 6,
    CUA_GUARD_WINDOW_MISMATCH   = 7,
    CUA_GUARD_PIXEL_CHANGED     = 8,
    CUA_GUARD_UNSUPPORTED       = 9,
};

typedef struct {
    int32_t  status;        // CUA_GUARD_*
    uint8_t  live_role;     // CUA_ROLE_*
    bool     live_enabled;
    float    live_x, live_y, live_w, live_h; // Normalized 0..1 relative to window
    float    pos_delta;     // Max center shift in normalized viewport units
    float    size_delta;    // Max relative size delta
    uint32_t live_window_id;
    char     live_label[160];
    char     detail[160];
} CuaAxVerifyResult;

typedef struct {
    bool     valid;
    uint64_t dhash;         // 64-bit difference hash computed on the 16x16 luma grid
    uint8_t  luma[256];     // 16x16 downsampled Rec.709 luma from crop_px x crop_px patch
    float    norm_x, norm_y;
    float    crop_w_norm, crop_h_norm;
} CuaMicroCrop;

typedef struct {
    uint64_t native_id;
    uint16_t parent_idx;
    uint16_t flags;
    uint8_t  role;
    uint8_t  _pad;
    float    x, y, w, h; // Normalized 0..1 relative to window/surface viewport
    char     label[160];
    char     value[160];
    char     automation_id[64];
    char     url[128];
} CuaRawNode;

typedef struct {
    char udid[64];
    char name[128];
    char runtime[64];
    bool booted;
} CuaSimInfo;

enum {
    CUA_MOTION_MOVE   = 0,
    CUA_MOTION_CLICK  = 1,
    CUA_MOTION_FILL   = 2,
    CUA_MOTION_SCROLL = 3,
    CUA_MOTION_SWIPE  = 4,
    CUA_MOTION_HIDE   = 5,
    CUA_MOTION_DRAG   = 6,
};

typedef struct {
    uint32_t agent_slot;
    uint8_t  kind;
    uint32_t window_id;                          // target CGWindowID; 0 = use win_* below
    float    win_x, win_y, win_w, win_h;         // target frame (CG top-left points) when window_id == 0
    float    norm_x, norm_y;                     // action point, 0..1 within the target
    float    target_x, target_y, target_w, target_h; // element rect, 0..1 within the target
    uint32_t rgba; // 0xRRGGBBAA
    char     agent_label[32];                    // "" = no label
    char     action_callout[48];                 // "" = no callout tag
} CuaCursorOverlayEvent;

typedef struct {
    float    x, y, w, h; // Normalized 0..1 in window
    uint16_t ref;
} CuaSomBox;

// ── Platform HAL (macOS implemented now; Linux / Windows drop into same ABI) ─

CuaPermissions cua_hal_check_permissions(void);
uint64_t       cua_hal_process_rss_bytes(void);
bool           cua_hal_skylight_available(void);
double         cua_hal_hid_typing_idle_sec(void);
bool           cua_hal_wait_hid_typing_quiet(int32_t quiet_ms, int32_t max_wait_ms);
bool           cua_hal_is_security_prompt_pid(int32_t pid);
bool           cua_hal_is_screen_locked(void);
int32_t        cua_hal_locked_on_screen_siblings(int32_t pid, uint32_t target_window_id, bool *out_target_onscreen);

// Structured return codes for locked-screen keys-only delivery.
enum {
    CUA_LOCKED_DELIVER_OK              = 0,
    CUA_LOCKED_DELIVER_FAILED          = 1,
    CUA_LOCKED_DELIVER_UNLOCKED_ABORT  = 2,
    CUA_LOCKED_DELIVER_OFFSCREEN_ABORT = 3,
    CUA_LOCKED_DELIVER_SIBLING_ABORT   = 4,
    CUA_LOCKED_DELIVER_POLICY_REFUSED  = 5,
};

bool           cua_hal_pid_protects_typing(int32_t pid);
bool           cua_hal_security_prompt_showing(void);
void           cua_hal_restore_web_ax(void);

// Event-driven NSWorkspace focus-steal guard (0 ms idle overhead, instant snap-back).
uint64_t cua_hal_focus_watch_begin(int32_t prior_pid, int32_t target_pid);
// Names the app a watch begun with target 0 is about, and keeps the watch for keep_ms.
void     cua_hal_focus_watch_target(uint64_t watch_id, int32_t target_pid, int32_t keep_ms);
// Reports the watch, which stays armed for tail_ms more.
void     cua_hal_focus_watch_end(uint64_t watch_id, int32_t tail_ms, bool *out_taken, bool *out_restored);
// Blocks until no watch is armed, for at most max_ms: for a process about to exit.
void     cua_hal_focus_watch_settle(int32_t max_ms);

int32_t cua_hal_list_windows(CuaWindowInfo *out, int32_t cap);
bool    cua_hal_get_window_info(uint32_t window_id, CuaWindowInfo *out);
int32_t cua_hal_read_ax_tree(
    int32_t pid,
    uint32_t window_id,
    CuaRawNode *out,
    int32_t cap,
    int32_t max_depth,
    int32_t timeout_ms
);
int32_t cua_hal_read_ax_tree_ex(
    int32_t pid,
    uint32_t window_id,
    CuaRawNode *out,
    int32_t cap,
    int32_t max_depth,
    int32_t timeout_ms,
    const char *query
);
bool    cua_hal_ax_press(int32_t pid, uint64_t native_id);
bool    cua_hal_ax_set_value(int32_t pid, uint64_t native_id, const char *value);
int32_t cua_hal_ax_click(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    bool is_right,
    bool is_double,
    char *method_out,
    int32_t method_cap
);
int32_t cua_hal_ax_set_value_verified(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    const char *value,
    bool clear_only,
    char *method_out,
    int32_t method_cap
);
int32_t cua_hal_ax_select(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    const char *option,
    char *method_out,
    int32_t method_cap
);
// Non-destructive Accessibility text insertion: mode 1=insert at current caret, 2=start, 3=end.
int32_t cua_hal_ax_insert_text(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    const char *text,
    int32_t mode,
    char *method_out,
    int32_t method_cap
);
// Selects `needle` inside an AX text area/field (and replaces only it when `replacement` != NULL && replacement[0] != 0).
int32_t cua_hal_ax_select_text(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    const char *needle,
    const char *replacement,
    int32_t nth,
    char *method_out,
    int32_t method_cap
);
int32_t cua_hal_ax_scroll(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    float norm_x,
    float norm_y,
    float dx,
    float dy,
    char *method_out,
    int32_t method_cap
);
int32_t cua_hal_ax_scroll_to(int32_t pid, uint64_t native_id);
int32_t cua_hal_ax_hover(int32_t pid, uint32_t window_id, uint64_t native_id, float norm_x, float norm_y);
int32_t cua_hal_ax_read_value(int32_t pid, uint64_t native_id, char *buf, int32_t cap);
// O(1) single-element pre-action AX target guard (no full tree walk).
int32_t cua_hal_ax_verify_target(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    uint8_t expected_role,
    const char *expected_label,
    float exp_x,
    float exp_y,
    float exp_w,
    float exp_h,
    float move_thresh,
    float resize_thresh,
    bool check_hit_test,
    CuaAxVerifyResult *out
);
int32_t cua_hal_ax_invoke_menu(int32_t pid, const char *menu_path, char *err_out, int32_t err_cap);
int32_t cua_hal_ax_invoke_shortcut(int32_t pid, uint32_t window_id, const char *key_char, uint32_t mods, char *method_out, int32_t method_cap);
int32_t cua_hal_list_menu_commands(
    int32_t pid,
    const char *filter,
    CuaRawNode *out,
    int32_t cap,
    int32_t timeout_ms
);
bool    cua_hal_close_window_or_app(int32_t pid, uint32_t window_id, bool close_app, char *err_out, int32_t err_cap);

// Captures a single window via ScreenCaptureKit (works even when occluded; falls back to
// SkyLight SLSHWCaptureWindowList for off-Space windows) and runs Apple Vision OCR on ANE.
int32_t cua_hal_capture_window_ocr(
    uint32_t window_id,
    int32_t max_w,
    int32_t max_h,
    CuaRawNode *out,
    int32_t cap
);
int32_t cua_hal_capture_window_ocr_region(
    uint32_t window_id,
    int32_t max_w,
    int32_t max_h,
    float crop_x,
    float crop_y,
    float crop_w,
    float crop_h,
    CuaRawNode *out,
    int32_t cap
);
int32_t cua_hal_capture_window_ocr_region_fast(
    uint32_t window_id,
    int32_t max_w,
    int32_t max_h,
    float crop_x,
    float crop_y,
    float crop_w,
    float crop_h,
    CuaRawNode *out,
    int32_t cap
);
// Asynchronously warms the Vision ANE model once per process (zero-blocking).
void cua_hal_warm_ocr_async(void);
// Ultra-fast (<0.3ms) pixel fingerprint of a cropped window region (ignoring top status bar)
// so wait(text) polling skips redundant Vision OCR when the mirrored video frame is unchanged.
uint64_t cua_hal_window_frame_hash(uint32_t window_id, float crop_x, float crop_y, float crop_w, float crop_h);
// Captures a single crop_px x crop_px (e.g. 64x64) micro-crop around (norm_x, norm_y) as 16x16 luma + 64-bit dHash.
bool cua_hal_capture_micro_crop(uint32_t window_id, float norm_x, float norm_y, int32_t crop_px, CuaMicroCrop *out);
// Batched read-time micro-crop capture from a single window frame for OCR / canvas / mirror targets.
int32_t cua_hal_capture_micro_crops_batch(
    uint32_t window_id,
    const float *norm_xs,
    const float *norm_ys,
    int32_t count,
    int32_t crop_px,
    CuaMicroCrop *out
);

// ── ScreenCaptureKit DamageSignal (first-repaint settle) ─────────────────────

enum {
    CUA_DAMAGE_UNAVAILABLE = -1,
    CUA_DAMAGE_TIMEOUT     =  0,
    CUA_DAMAGE_CHANGED     =  1,
};

typedef struct {
    bool     active;
    bool     stream_ready;
    bool     permission_granted;
    bool     armed;
    uint32_t window_id;
    uint64_t armed_token;
    uint64_t latest_digest;
    uint64_t frame_count;
    uint32_t dirty_rect_count;
    int64_t  last_activity_ms;
    int64_t  last_change_ms;
} CuaDamageStats;

// Lazily starts a lightweight 256px-wide ScreenCaptureKit SCStream damage watcher
// in the background only when Screen Recording is already granted (never prompts TCC).
// window_id == 0 monitors the main display excluding our own cursor overlay windows.
bool     cua_hal_damage_warm(uint32_t window_id);
// Arms first-repaint detection and returns a non-zero token when the watcher is warm,
// or 0 if Screen Recording is not granted / stream is not warm yet (falls back cleanly).
uint64_t cua_hal_damage_arm(uint32_t window_id);
// Blocks until the first repainted frame after `token` arrives, or `timeout_ms` expires.
int32_t  cua_hal_damage_wait(uint32_t window_id, uint64_t token, int32_t timeout_ms);
// Reads current watcher state for diagnostics / tests.
bool     cua_hal_damage_stats(uint32_t window_id, CuaDamageStats *out);
// Stops all active DamageSignal streams immediately.
void     cua_hal_damage_shutdown(void);
// Overrides idle auto-stop timeout (default 30000 ms).
void     cua_hal_damage_set_idle_timeout_ms(int32_t idle_ms);

// Captures a single window as a resized JPEG (optional Set-of-Marks boxes). Caller frees with cua_hal_free_bytes.
int32_t cua_hal_capture_window_jpeg(
    uint32_t window_id,
    int32_t max_dim,
    int32_t quality,
    const CuaSomBox *som_boxes,
    int32_t som_count,
    uint8_t **out_bytes,
    int32_t *out_w,
    int32_t *out_h
);
// Captures a cropped region of `window_id` (optionally auto-trimming uniform Device Hub canvas margins
// around a mirrored phone bezel) as JPEG, remapping `som_boxes` from full-window 0..1 into crop space.
int32_t cua_hal_capture_window_jpeg_region(
    uint32_t window_id,
    int32_t max_dim,
    int32_t quality,
    float crop_x,
    float crop_y,
    float crop_w,
    float crop_h,
    bool trim_canvas,
    const CuaSomBox *som_boxes,
    int32_t som_count,
    uint8_t **out_bytes,
    int32_t *out_w,
    int32_t *out_h
);
// Captures `frame_count` (2..4) cropped frames spaced by `interval_ms` (150..2000) and stitches
// them side-by-side into one compact horizontal JPEG filmstrip with frame index badges ("1", "2", ...).
int32_t cua_hal_capture_window_filmstrip_jpeg(
    uint32_t window_id,
    int32_t max_width,
    int32_t quality,
    float crop_x,
    float crop_y,
    float crop_w,
    float crop_h,
    bool trim_canvas,
    int32_t frame_count,
    int32_t interval_ms,
    uint8_t **out_bytes,
    int32_t *out_w,
    int32_t *out_h
);
// Returns the last auto-detected tight phone bezel rectangle (0..1 full-window coords) for `window_id`.
bool cua_hal_get_mirror_phone_rect(uint32_t window_id, float *out_x, float *out_y, float *out_w, float *out_h);
void cua_hal_free_bytes(uint8_t *ptr);

// Reads UTF-8 plain text and optional HTML from the macOS pasteboard. Caller frees non-NULL buffers with cua_hal_free_bytes.
int32_t cua_hal_clipboard_read(uint8_t **out_text, uint8_t **out_html, int32_t *out_html_len);
// Writes UTF-8 plain text to the macOS general pasteboard.
bool    cua_hal_clipboard_write(const char *utf8_text);
// Pastes local files/images into a background window via NSPasteboard file URLs + Edit > Paste (restores user's pasteboard).
bool    cua_hal_paste_files(int32_t pid, uint32_t window_id, const char *const *paths, int32_t count, bool physical_keycode_only);
// Atomically pastes UTF-8 text into a background window via NSPasteboard + Edit > Paste (restores user's pasteboard).
bool    cua_hal_paste_text(int32_t pid, uint32_t window_id, const char *utf8_text, bool physical_keycode_only);
// Extracts UTF-8 text from a local file path or HTTP(S) PDF URL using Apple PDFKit (caller frees out_text with cua_hal_free_bytes).
int32_t cua_hal_extract_pdf_text(const char *path_or_url, uint8_t **out_text, int32_t max_chars);

// Targeted background input (SkyLight SLEventPostToPid + full window/click fields)
bool cua_hal_prime_window(int32_t pid, uint32_t window_id, bool make_key);
bool cua_hal_post_mouse(int32_t pid, uint32_t window_id, float norm_x, float norm_y, bool is_right, bool is_double);
bool cua_hal_post_mouse_ex(int32_t pid, uint32_t window_id, float norm_x, float norm_y, bool is_right, bool is_double, bool is_chromium, char *method_out, int32_t method_cap);
bool cua_hal_post_scroll(int32_t pid, uint32_t window_id, float norm_x, float norm_y, float dx, float dy);
bool cua_hal_post_key(int32_t pid, uint16_t keycode, uint32_t mods);
bool cua_hal_post_key_named(int32_t pid, uint32_t window_id, const char *key_name, uint32_t mods, bool physical_keycode_only, char *method_out, int32_t method_cap);
bool cua_hal_post_text(int32_t pid, const char *utf8_text);
bool cua_hal_post_text_ex(int32_t pid, uint32_t window_id, const char *utf8_text, bool physical_keycode_only, char *method_out, int32_t method_cap);
int32_t cua_hal_post_key_locked_only(int32_t pid, uint32_t window_id, const char *key_name, uint32_t mods, bool physical_keycode_only, char *method_out, int32_t method_cap);
int32_t cua_hal_post_text_locked_only(int32_t pid, uint32_t window_id, const char *utf8_text, bool physical_keycode_only, char *method_out, int32_t method_cap);
bool cua_hal_post_swipe(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms);
// Swipe with explicit inertia control: inertia=true flicks (FYP/edge back), inertia=false eases to zero velocity + pre-up dwell for dead-stop list scrolling.
bool cua_hal_post_swipe_ex(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms, bool inertia);
void cua_hal_set_motor(int32_t mode);
int32_t cua_hal_get_motor(void);
bool cua_hal_post_drag(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms);
bool cua_hal_post_drag_ex(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms, uint32_t mods);

// Native trackpad gestures (pinch/rotate/smart_zoom/pan/swipe) with SkyLight background targeting.
enum {
    CUA_GESTURE_PINCH      = 1,
    CUA_GESTURE_ROTATE     = 2,
    CUA_GESTURE_SMART_ZOOM = 3,
    CUA_GESTURE_PAN        = 4,
    CUA_GESTURE_SWIPE      = 5,
};
int cua_hal_post_trackpad_gesture(
    uint32_t wid,
    int pid,
    int kind,
    double x,
    double y,
    double value,
    double dx,
    double dy,
    int steps,
    int duration_ms
);
int cua_hal_validate_trackpad_gesture(int kind);

// ── Agent cursor overlay (shims/macos_cua_overlay.m) ─────────────────────────
bool    cua_hal_gui_session_available(void);
int32_t cua_hal_default_browser_path(char *out, int32_t cap);
void    cua_hal_overlay_run_main_loop(void);   // main thread only; returns after quit
void    cua_hal_overlay_quit_main_loop(void);  // any thread
bool    cua_hal_overlay_loop_running(void);
void    cua_hal_cursor_overlay(const CuaCursorOverlayEvent *ev);
int32_t cua_hal_overlay_confirm_pill(
    uint32_t agent_slot,
    uint32_t window_id,
    float norm_x, float norm_y,
    float target_x, float target_y, float target_w, float target_h,
    uint32_t rgba,
    const char *action_label,
    int32_t timeout_ms
);
bool    cua_hal_overlay_render_confirm_png(const char *path, bool dark);
int32_t cua_hal_overlay_window_count(void);     // any thread; live lane windows
int32_t cua_hal_overlay_describe_lane(uint32_t slot, char *out, int32_t cap);
void    cua_hal_overlay_track_init(CuaTrackState *st, double x, double y, double w, double h, bool onscreen, double now_sec);
CuaTrackAction cua_hal_overlay_track_step(
    CuaTrackState *st,
    double now_sec,
    bool exists,
    bool onscreen,
    double x, double y, double w, double h,
    bool mouse_down,
    bool reduce_motion
);
int32_t cua_hal_overlay_selftest_track(char *out, int32_t cap);
bool    cua_hal_overlay_render_png(const char *path, bool dark, int32_t lanes, const uint32_t *rgba, const char *const *labels);
// The edge light: stills and GIF frames (scene 0 one window, 1 three agents), GPU ms per frame,
// and whether its GPU state is held (only while a lane shows it).
bool    cua_hal_rim_render_png(const char *path, int32_t scene, bool dark, bool rim, float motion, float alive, float reveal, float cursor_alpha);
double  cua_hal_rim_gpu_ms(int32_t w_px, int32_t h_px, int32_t frames);
bool    cua_hal_rim_gpu_alive(void);

// ── Background-first focus control ───────────────────────────────────────────

typedef struct {
    bool    ok;
    int32_t pid;           // app that received the open (0 if unknown)
    char    app_name[128];
    char    error[160];
} CuaOpenResult;

typedef struct {
    uint32_t window_id;
    int32_t  pid;
    char     app_name[128];
    char     title[256];
    char     bundle_id[128];
} CuaMruWindow;

typedef struct {
    bool         ok;
    int32_t      frontmost_pid;
    uint32_t     frontmost_window_id;
    char         frontmost_app[128];
    char         frontmost_bundle_id[128];
    char         frontmost_title[256];
    char         focused_role[64];
    char         focused_label[160];
    char         selected_text[2048];
    int32_t      caret_location; // -1 when unknown
    int32_t      caret_length;   // 0 when collapsed caret, >0 when selection active
    int32_t      mru_count;      // 0..3 top MRU open windows
    CuaMruWindow mru_windows[3];
} CuaActiveContext;

int32_t       cua_hal_frontmost_pid(void);
bool          cua_hal_read_active_context(CuaActiveContext *out);
bool          cua_hal_activate_pid(int32_t pid);
CuaOpenResult cua_hal_open(const char *target, const char *app, bool activate);
bool          cua_hal_app_is_active(int32_t pid);
int32_t       cua_hal_app_name(int32_t pid, char *out, int32_t cap);
int32_t       cua_hal_parent_pid(int32_t pid);
bool          cua_hal_app_bundle_info(int32_t pid, char *bundle_id, int32_t bid_cap, char *name, int32_t name_cap, char *version, int32_t ver_cap);
bool          cua_hal_resolve_installed_app(const char *query, char *bundle_id, int32_t bid_cap, char *name, int32_t name_cap, char *version, int32_t ver_cap);

// ── Per-process audio muting (macOS 14.2+ CoreAudio Process Tap CATapMuted) ─
bool          cua_hal_set_pid_audio_muted(int32_t pid, bool muted, char *err_buf, int32_t err_cap);
bool          cua_hal_is_pid_audio_muted(int32_t pid);

// ── Session-Owned Virtual Displays (macOS CGVirtualDisplay; stubs elsewhere) ─

typedef struct {
    uint32_t display_id;
    int32_t  width;       // logical width in points
    int32_t  height;      // logical height in points
    float    origin_x;    // CGDisplayBounds origin.x
    float    origin_y;    // CGDisplayBounds origin.y
    bool     hi_dpi;
    char     name[128];
} CuaVirtualDisplayInfo;

bool    cua_hal_virtual_display_available(void);
bool    cua_hal_virtual_display_create(
    int32_t width,
    int32_t height,
    const char *name,
    CuaVirtualDisplayInfo *out_info,
    char *err_buf,
    int32_t err_cap
);
int32_t cua_hal_virtual_display_list(CuaVirtualDisplayInfo *out, int32_t cap);
bool    cua_hal_virtual_display_remove(uint32_t display_id, char *err_buf, int32_t err_cap);
void    cua_hal_virtual_display_remove_all(void);
bool    cua_hal_move_window_to_display(
    int32_t pid,
    uint32_t window_id,
    uint32_t display_id,
    char *err_buf,
    int32_t err_cap
);

// ── Native H.264 Chaptered QA Session Recorder (AVFoundation / VideoToolbox) ─

void *cua_rec_open(const char *mp4_path, int32_t width, int32_t height, int32_t fps);
bool  cua_rec_append_jpeg(void *handle, const uint8_t *jpeg_bytes, int32_t jpeg_len, int64_t pts_ms, float cursor_x, float cursor_y, bool click_ring, const char *poster_path);
void *cua_rec_grab_window(void *handle, uint32_t window_id);
void  cua_rec_free_grab(void *grab);
bool  cua_rec_grab_changed(void *handle, void *grab, float cursor_x, float cursor_y, bool click_ring);
bool  cua_rec_append_grab(void *handle, void *grab, int64_t pts_ms, float cursor_x, float cursor_y, bool click_ring, const char *poster_path);
bool  cua_rec_append_solid_frame(void *handle, uint32_t rgba, int64_t pts_ms, const char *poster_path);
bool  cua_rec_close(void *handle, int64_t end_pts_ms);

// ── iOS Simulator HAL (Headless CoreSimulator / simctl + Vision OCR) ─────────

int32_t cua_sim_list(CuaSimInfo *out, int32_t cap);
bool    cua_sim_any_booted(void);
bool    cua_sim_boot_headless(const char *udid);
int32_t cua_sim_observe_ocr(const char *udid, CuaRawNode *out, int32_t cap);
int32_t cua_sim_capture_jpeg(const char *udid, int32_t max_dim, int32_t quality, uint8_t **out_bytes, int32_t *out_w, int32_t *out_h);
bool    cua_sim_tap(const char *udid, float norm_x, float norm_y);
bool    cua_sim_swipe(const char *udid, float x0, float y0, float x1, float y1, uint16_t duration_ms);
bool    cua_sim_type_text(const char *udid, const char *utf8_text);
bool    cua_sim_open_url(const char *udid, const char *url);

// ── Local System-1 Inference Shim (Cross-platform dlopen libllama.cpp) ───────

typedef struct {
    bool  ok;
    bool  available;
    float confidence; // Geometric mean probability (0.0 .. 1.0) of emitted action tokens
    float latency_ms;
    char  output[128];
    char  error[160];
} CuaLlamaResult;

bool           cua_llama_is_available(void);
bool           cua_llama_load_model(const char *gguf_path, int32_t n_ctx, int32_t n_gpu_layers);
void           cua_llama_unload_model(void);
bool           cua_llama_is_loaded(void);
CuaLlamaResult cua_llama_infer_constrained(
    const char *prompt,
    const char *gbnf_grammar,
    int32_t max_tokens
);

// ── Embedded Persistent JS REPL (macOS JavaScriptCore.framework) ─────────────

typedef char *(*cua_js_host_call_fn)(const char *op, const char *arg_json, void *userdata);

typedef struct {
    bool  ok;
    char *value_json; // heap UTF-8; caller frees with cua_hal_free_bytes
    char *logs;       // heap UTF-8; caller frees with cua_hal_free_bytes
    char *error;      // heap UTF-8; caller frees with cua_hal_free_bytes
} CuaJsEvalResult;

char           *cua_js_strdup(const char *s, int32_t len);
void           *cua_js_create(const char *prelude_js, cua_js_host_call_fn cb, void *userdata);
void            cua_js_destroy(void *ctx);
bool            cua_js_reset(void *ctx, const char *prelude_js);
CuaJsEvalResult cua_js_eval(void *ctx, const char *code, int32_t timeout_ms);

#ifdef __cplusplus
}
#endif

#endif // DIRI_CUA_SHIMS_H
