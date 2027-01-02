// What macOS has and these systems don't yet: updates, the browser, speech, the welcome's sound and
// closing wave, Slack's socket, login items, QR codes, badges and system sounds; and on Windows crash
// reports (Linux: plat_crash.c), videos and full-size pictures (Linux: plat_media.c).
// The app asks HAS_* (platform.odin) and leaves the control out.

#include "plat.h"
#include <stdlib.h>
#include <string.h>

#ifndef DIRI_VERSION
#define DIRI_VERSION "2.0.0"
#endif
#ifndef DIRI_BUILD_LABEL
#define DIRI_BUILD_LABEL "dev"
#endif

static int32_t put(const char *s, char *out, int32_t cap) {
    int32_t n = (int32_t)strlen(s);
    if (!out || cap <= 1) return 0;
    if (n >= cap) n = cap - 1;
    memcpy(out, s, (size_t)n);
    out[n] = 0;
    return n;
}

int32_t diri_os_app_version(char *out, int32_t cap) { return put(DIRI_VERSION, out, cap); }
#ifndef DIRI_BUILD
#define DIRI_BUILD "0"
#endif
// The commit it was built from (build_linux.sh, build_windows.ps1): "Updated" shows once per new build.
int32_t diri_os_app_build(char *out, int32_t cap) { return put(DIRI_BUILD, out, cap); }
int32_t diri_os_app_build_label(char *out, int32_t cap) { return put(DIRI_BUILD_LABEL, out, cap); }
int32_t diri_bundle_string(const char *app, const char *key, char *out, int32_t cap) { (void)app; (void)key; return put("", out, cap); }
int32_t diri_os_main_bundle(char *out, int32_t cap) { return put("", out, cap); }
bool diri_os_other_copy(const char *id, const char *exe, int32_t action) { (void)id; (void)exe; (void)action; return false; }
int32_t diri_os_take_open(char *out, int32_t cap) { (void)out; (void)cap; return 0; }

// Updates
void diri_os_updater_init(void) {}
bool diri_os_updater_has_sparkle(void) { return false; }
void diri_os_updater_check_for_updates(void) {}
void diri_os_updater_menu_check(void) {}
void diri_os_updater_menu_restart(void) {}
void diri_os_updater_install_available(void) {}
void diri_os_updater_install_now(void) {}
void diri_os_updater_warm(void) {}
int32_t diri_os_updater_staged(char *out, int32_t cap) { return put("", out, cap); }
int32_t diri_os_updater_state(char *out, int32_t cap) { put("", out, cap); return 0; }
bool diri_os_updater_take_about(void) { return false; }
bool diri_os_updater_auto_checks(void) { return false; }
bool diri_os_updater_check_in_background(void) { return false; }
bool diri_os_updater_take_restart(void) { return false; }
int32_t diri_os_updater_fetch_appcast(const char *url, char *out, int32_t cap) { (void)url; put("", out, cap); return -1; }

#ifdef _WIN32 // Linux: plat_crash.c
// Crash reports
void diri_crash_arm(const char *dir, const char *kind) { (void)dir; (void)kind; }
void diri_crash_arm_signals(void) {}
int32_t diri_crash_lock(const char *path) { (void)path; return -1; }
void diri_crash_set_screen(int32_t screen) { (void)screen; }
int32_t diri_crash_system_symbol(const char *uuid, const char *image, uint64_t off, char *out, int32_t cap) { (void)uuid; (void)image; (void)off; return put("", out, cap); }
void diri_crash_test(const char *how) { (void)how; }
void diri_crash_watch_main(double slice) { (void)slice; }
uint32_t diri_crash_watch_wakes(void) { return 0; }
#endif

// The browser
int32_t diri_os_browser_create(const char *url) { (void)url; return -1; }
void diri_os_browser_destroy(int32_t s) { (void)s; }
void diri_os_browser_navigate(int32_t s, const char *url) { (void)s; (void)url; }
void diri_os_browser_reload(int32_t s) { (void)s; }
void diri_os_browser_stop(int32_t s) { (void)s; }
void diri_os_browser_go_back(int32_t s) { (void)s; }
void diri_os_browser_go_forward(int32_t s) { (void)s; }
void diri_os_browser_set_frame(int32_t s, float x, float y, float w, float h, bool v) { (void)s; (void)x; (void)y; (void)w; (void)h; (void)v; }
void diri_os_browser_set_corners(int32_t s, float r, bool a, bool b) { (void)s; (void)r; (void)a; (void)b; }
void diri_os_browser_hide_all(void) {}
void diri_os_over_pages_set(const float *r, const int32_t *s, int32_t n) { (void)r; (void)s; (void)n; } // no native page views here
void diri_os_browser_hide_all_except(int32_t a, int32_t b, int32_t c, int32_t d) { (void)a; (void)b; (void)c; (void)d; }
bool diri_os_browser_get_state(int32_t s, DiriBrowserState *out) { (void)s; (void)out; return false; }
int32_t diri_os_browser_take_link(char *out, int32_t cap) { (void)out; (void)cap; return 0; }
void diri_os_focus_take(void) {} // no web page can have the keys
void diri_os_focus_return(void) {}
int32_t diri_os_browser_focused_slot(void) { return -1; }
void diri_os_browser_blur(void) {}
int32_t diri_os_browser_obscure(int32_t s) { (void)s; return -1; }
int32_t diri_os_default_browser_name(char *out, int32_t cap) { (void)out; (void)cap; return 0; }
bool diri_os_browser_read_page(int32_t s) { (void)s; return false; } // no web view: title and address only
int32_t diri_os_browser_page_poll(int32_t s, char *out, int32_t cap) { (void)s; (void)out; (void)cap; return -1; }
bool diri_os_browser_annot_begin(int32_t s) { (void)s; return false; }
void diri_os_browser_annot_end(int32_t s) { (void)s; }
bool diri_os_browser_annot_hit(int32_t s, float x, float y) { (void)s; (void)x; (void)y; return false; }
int32_t diri_os_browser_annot_hit_poll(int32_t s, char *out, int32_t cap) { (void)s; (void)out; (void)cap; return -1; }
bool diri_os_browser_annot_save(int32_t s, float w, float h, const float *crop, const void *marks, int32_t n, const float *pts, int32_t npts, const char *text, int32_t ntext, const char *dir) { (void)s; (void)w; (void)h; (void)crop; (void)marks; (void)n; (void)pts; (void)npts; (void)text; (void)ntext; (void)dir; return false; }
int32_t diri_os_browser_annot_save_poll(char *out, int32_t cap) { (void)out; (void)cap; return -1; }
bool diri_os_browser_annot_compose_file(const char *src, const char *dst, float w, float h, const float *crop, const void *marks, int32_t n, const float *pts, int32_t npts, const char *text, int32_t ntext) { (void)src; (void)dst; (void)w; (void)h; (void)crop; (void)marks; (void)n; (void)pts; (void)npts; (void)text; (void)ntext; return false; }
void diri_os_browser_set_ephemeral(bool on) { (void)on; }
bool diri_os_browser_cookie_set(const char *d, int32_t dn, const char *p, int32_t pn, const char *k, int32_t kn, const char *v, int32_t vn, int64_t expires, bool secure, bool http_only) { (void)d; (void)dn; (void)p; (void)pn; (void)k; (void)kn; (void)v; (void)vn; (void)expires; (void)secure; (void)http_only; return false; }
int32_t diri_os_favicon_request(int32_t s, const char *key) { (void)s; (void)key; return -1; }
int32_t diri_os_account_icon(const char *domain, const char *at, bool fetch) { (void)domain; (void)at; (void)fetch; return -1; }
bool diri_os_account_icon_make(const char *from, const char *to) { (void)from; (void)to; return false; }
int32_t diri_os_favicon_poll(int32_t r) { (void)r; return -1; }
int32_t diri_os_favicon_key(const char *url, char *out, int32_t cap) { (void)url; return put("", out, cap); }

// Speech
void diri_os_tts_speak(const char *s, float r) { (void)s; (void)r; }
void diri_os_tts_enqueue(const char *s, float r) { (void)s; (void)r; }
void diri_os_tts_speak_with_voice(const char *s, float r, const char *v) { (void)s; (void)r; (void)v; }
bool diri_os_tts_pcm_play(const float *s, int32_t f, double sr, bool i) { (void)s; (void)f; (void)sr; (void)i; return false; }
void diri_os_tts_stop(void) {}
bool diri_os_tts_is_speaking(void) { return false; }
bool diri_os_stt_start(void) { return false; }
void diri_os_stt_stop(void) {}
bool diri_os_stt_is_listening(void) { return false; }
float diri_os_stt_audio_level(void) { return 0; }
int32_t diri_os_stt_poll_transcript(char *out, int32_t cap, bool *fin) { if (fin) *fin = false; return put("", out, cap); }
int32_t diri_os_stt_last_error(char *out, int32_t cap) { return put("", out, cap); }
void diri_os_voice_permission_status(bool *mic, bool *speech) { if (mic) *mic = false; if (speech) *speech = false; }
void diri_os_voice_permission_states(int32_t *mic, int32_t *speech) { if (mic) *mic = 0; if (speech) *speech = 0; }

// The welcome's sound and its closing wave
bool diri_os_audio_play(const float *s, int32_t n, double rate, float vol) { (void)s; (void)n; (void)rate; (void)vol; return false; }
void diri_os_audio_set_volume(float v) { (void)v; }
void diri_os_audio_stop(void) {}
bool diri_os_sfx_play(const float *s, int32_t n, double rate, float vol) { (void)s; (void)n; (void)rate; (void)vol; return false; }
void diri_os_ribbon_fx_prepare(void) {}
void diri_os_ribbon_fx(const void *f) { (void)f; }
void diri_os_ribbon_fx_release(void) {}
void diri_os_wave_prepare(void) {}
void diri_os_wave_frame(const DiriWaveFrame *f) { (void)f; }
void diri_os_wave_release(void) {}
void diri_os_wave_drop(void) {}
bool diri_os_wave_lost(void) { return true; }
int32_t diri_os_wave_bytes(void) { return 0; }
bool diri_os_film_ready(uint64_t look) { (void)look; return false; }
bool diri_os_film_make(uint64_t look, const DiriQuad *q, int32_t n, int32_t w, int32_t h, int32_t steps) { (void)look; (void)q; (void)n; (void)w; (void)h; (void)steps; return false; }
void diri_os_films_set(const DiriFilm *f, int32_t n) { (void)f; (void)n; }
void diri_os_marks_test_attach(float w, float h) { (void)w; (void)h; }
int32_t diri_os_marks_frames(float *r, uint64_t *k, int32_t cap, int32_t *b) { (void)r; (void)k; (void)cap; if (b) *b = 0; return 0; }

// Slack's socket, login items, the phone's QR code, screen readers, system sounds
bool diri_slack_socket_start(const char *app, const char *bot) { (void)app; (void)bot; return false; }
void diri_slack_socket_stop(void) {}
int32_t diri_slack_socket_poll_event(char *out, int32_t cap) { return put("", out, cap); }
int32_t diri_slack_socket_status(char *err, int32_t cap) { put("", err, cap); return 0; }
int32_t diri_os_login_item_status(const char *plist) { (void)plist; return -1; }
int32_t diri_os_login_item_set(const char *plist, bool on, char *err, int32_t cap) { (void)plist; (void)on; put("", err, cap); return -1; }
void diri_os_login_items_open_settings(void) {}
int32_t diri_os_qr_modules(const uint8_t *s, int32_t len, uint8_t *out, int32_t cap) { (void)s; (void)len; (void)out; (void)cap; return 0; }
void diri_os_announce(const char *text) { (void)text; }
void diri_os_open_privacy_settings(int32_t which) { (void)which; }
void diri_os_activate_app(void) {}
void diri_os_allow_computer_use(int32_t which) { (void)which; }
bool diri_os_set_bundle_audio_muted(const char *bundle_id, bool muted, char *err_buf, int32_t err_cap) {
    (void)bundle_id;
    put("", err_buf, err_cap);
    if (!muted) return true;
    put("Per-app audio muting is only supported on macOS.", err_buf, err_cap);
    return false;
}
bool diri_os_is_bundle_audio_muted(const char *bundle_id) { (void)bundle_id; return false; }
int32_t diri_os_bundle_location_kind(void) { return 0; }
bool diri_os_move_to_applications(char *err_buf, int32_t cap) { put("", err_buf, cap); return false; }
void diri_os_play_sound(const char *name) { (void)name; }
void diri_os_play_alert_sound(void) {}
bool diri_os_alert_pcm_play(const float *s, int32_t n, double rate, float vol) { (void)s; (void)n; (void)rate; (void)vol; return false; }
void diri_os_set_dock_badge(int32_t n) { (void)n; }
void diri_os_request_attention(void) {} // no Dock to bounce; the notice above is the signal
void diri_os_menu_set_key(int32_t key, uint32_t mods, const char *equiv, uint32_t equiv_mods, bool as_made) { (void)key; (void)mods; (void)equiv; (void)equiv_mods; (void)as_made; }
void diri_os_popup_edit_menu(float x, float y, int32_t flags) { (void)x; (void)y; (void)flags; }

// Notices work (win_notify); there is no permission to ask for and nothing to take back.
bool diri_os_notify_setup(bool ask) { (void)ask; return plat_windowed(); }
void diri_os_notify_post(const char *ident, const char *thread, const char *title, const char *body) { (void)ident; if (plat_windowed()) win_notify(title, body, thread); }
void diri_os_notify_remove(const char *ident) { (void)ident; }
void diri_os_notify_request_auth(void) {}
void diri_os_notify_refresh_status(void) {}
int32_t diri_os_notify_auth_status(void) { return plat_windowed() ? 2 : -2; } // 2: allowed
bool diri_os_notify_sound_muted_by_system(void) { return false; }
void diri_os_open_notification_settings(void) {}
void diri_os_show_notice(const char *title, const char *body) { if (plat_windowed()) win_notify(title, body, ""); }

// Where macOS puts its own buttons (window_chrome.odin has the numbers for these systems)
float diri_os_titlebar_center_y(void) { return 26; }
float diri_os_traffic_lights_right(void) { return 0; }
float diri_os_window_corner(void) { return 0; }

#ifdef _WIN32 // Linux: plat_media.c
// Computer use recordings play on macOS only; their player stays closed here.
bool diri_os_video_open(const char *path) { (void)path; return false; }
void diri_os_video_close(void) {}
uint32_t diri_os_video_frames(void) { return 0; }
double diri_os_video_length_ms(const char *path) { (void)path; return 0; }
void diri_os_video_set_playing(bool playing) { (void)playing; }
void diri_os_video_seek_ms(double ms) { (void)ms; }
void diri_os_video_set_rate(float rate) { (void)rate; }
void diri_os_video_set_muted(bool muted) { (void)muted; }
bool diri_os_video_poll(double *out_time_ms, double *out_dur_ms, float *out_w, float *out_h, bool *out_playing) {
    (void)out_time_ms; (void)out_dur_ms; (void)out_w; (void)out_h; (void)out_playing;
    return false;
}
// Audio files open in the system's player.
bool diri_os_afile_open(const char *path) { (void)path; return false; }
void diri_os_afile_close(void) {}
void diri_os_afile_play(bool on) { (void)on; }
void diri_os_afile_seek_ms(double ms) { (void)ms; }
void diri_os_afile_poll(double *at_ms, double *dur_ms, bool *playing, bool *ended, bool *failed) { *at_ms = *dur_ms = 0; *playing = *ended = *failed = false; }
uint64_t diri_os_afile_id(const char *path) { (void)path; return 0; }
int32_t diri_os_afile_wave(const char *path, uint8_t *out, double *ms) { (void)path; (void)out; *ms = 0; return -1; }
#endif

// "Show in Finder": the folder it is in, in the system's file manager.
void diri_os_reveal_in_finder(const char *path) {
    if (!path || !path[0]) return;
    size_t n = strlen(path);
    char *dir = malloc(n + 1);
    if (!dir) return;
    memcpy(dir, path, n + 1);
    for (size_t i = n; i > 0; i--) {
        if (dir[i - 1] == '/' || dir[i - 1] == '\\') { dir[i > 1 ? i - 1 : i] = 0; break; }
    }
    win_open_url(dir);
    free(dir);
}

#ifdef _WIN32
// The attachment zoom view's full-size texture (attachment_zoom.odin): the atlas copy stands in.
bool diri_os_clipboard_set_picture(const char *path) { (void)path; return false; }
int32_t diri_os_zoom_image(const char *path, float *w, float *h) { (void)path; (void)w; (void)h; return -1; }
#endif
bool diri_os_clipboard_peek_begin(void) { return false; }
void diri_os_clipboard_peek_end(void) {}
int32_t diri_os_clipboard_peek_tex(float *aspect, float *u0, float *v0, float *u1, float *v1) { (void)aspect; (void)u0; (void)v0; (void)u1; (void)v1; return -1; }
int32_t diri_os_image_update_rgba(const char *key, const uint8_t *rgba, int32_t w, int32_t h, float *u0, float *v0, float *u1, float *v1) {
    (void)key; (void)rgba; (void)w; (void)h; (void)u0; (void)v0; (void)u1; (void)v1;
    return -1;
}

// Native Phone pane bridge stubs on Linux/Windows (macOS-only iOS Simulator & iPhone Mirroring).
int32_t diri_os_phone_list_windows(uint8_t *out_json, int32_t cap) {
    if (out_json && cap >= 3) { out_json[0] = '['; out_json[1] = ']'; out_json[2] = '\0'; return 2; }
    return 0;
}
int32_t diri_os_phone_capture_window(uint32_t wid, float cx, float cy, float cw, float ch, uint8_t *rgba, int32_t max_bytes, int32_t *w, int32_t *h, uint64_t prev_hash, uint64_t *out_hash) {
    (void)wid; (void)cx; (void)cy; (void)cw; (void)ch; (void)rgba; (void)max_bytes; (void)w; (void)h; (void)prev_hash; (void)out_hash;
    return 0;
}
int32_t diri_os_phone_decode_bytes(const uint8_t *bytes, int32_t byte_len, uint8_t *rgba, int32_t max_bytes, int32_t *w, int32_t *h, uint64_t prev_hash, uint64_t *out_hash) {
    (void)bytes; (void)byte_len; (void)rgba; (void)max_bytes; (void)w; (void)h; (void)prev_hash; (void)out_hash;
    return 0;
}
bool diri_os_phone_save_crop_png(const uint8_t *rgba, int32_t w, int32_t h, float nx, float ny, float nw, float nh, const char *out_path) {
    (void)rgba; (void)w; (void)h; (void)nx; (void)ny; (void)nw; (void)nh; (void)out_path;
    return false;
}
bool diri_os_phone_post_click(uint32_t wid, float wx, float wy) { (void)wid; (void)wx; (void)wy; return false; }
bool diri_os_phone_post_swipe(uint32_t wid, float x0, float y0, float x1, float y1, int32_t dur) { (void)wid; (void)x0; (void)y0; (void)x1; (void)y1; (void)dur; return false; }
bool diri_os_phone_post_text(uint32_t wid, const char *utf8) { (void)wid; (void)utf8; return false; }
bool diri_os_phone_post_shortcut(uint32_t wid, uint16_t keycode, uint32_t mods) { (void)wid; (void)keycode; (void)mods; return false; }
int32_t diri_os_capture_window_ax(uint32_t wid, int32_t pid, int32_t img_w, int32_t img_h, float cx, float cy, float cw, float ch, uint8_t *out_json, int32_t cap) {
    (void)wid; (void)pid; (void)img_w; (void)img_h; (void)cx; (void)cy; (void)cw; (void)ch; (void)out_json; (void)cap;
    return 0;
}
