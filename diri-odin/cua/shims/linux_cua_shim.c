// Linux HAL shim for diri-cua (headless Chromium + X11/Xvfb via xdotool/xwininfo/import).
// Compiles cleanly with `zig cc -target x86_64-linux-musl` or `aarch64-linux-musl` with zero
// non-libc dependencies so the remote helper is a single self-contained static binary.

#define _GNU_SOURCE
#include "cua_shims.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

static void copy_str(char *dst, int32_t cap, const char *src) {
    if (!dst || cap <= 0) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t n = strlen(src);
    if (n >= (size_t)cap) n = (size_t)cap - 1;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static bool file_executable(const char *path) {
    return path && path[0] && access(path, X_OK) == 0;
}

static const char *detect_display(char *buf, size_t cap) {
    const char *env = getenv("DISPLAY");
    if (env && env[0]) {
        copy_str(buf, (int32_t)cap, env);
        return buf;
    }
    // Auto-detect common Xvfb / desktop displays (:99, :0, :1, :10) on VPS hosts.
    static const int displays[] = { 99, 0, 1, 10, 2 };
    for (size_t i = 0; i < sizeof(displays) / sizeof(displays[0]); i++) {
        char sock[64];
        snprintf(sock, sizeof(sock), "/tmp/.X11-unix/X%d", displays[i]);
        if (access(sock, F_OK) == 0) {
            snprintf(buf, cap, ":%d", displays[i]);
            return buf;
        }
    }
    buf[0] = '\0';
    return NULL;
}

static bool find_in_path(const char *cmd, char *out, size_t cap) {
    if (!cmd || !cmd[0]) return false;
    if (cmd[0] == '/') {
        if (file_executable(cmd)) { copy_str(out, (int32_t)cap, cmd); return true; }
        return false;
    }
    static const char *dirs[] = { "/usr/local/bin", "/usr/bin", "/bin", "/snap/bin" };
    for (size_t i = 0; i < sizeof(dirs) / sizeof(dirs[0]); i++) {
        snprintf(out, cap, "%s/%s", dirs[i], cmd);
        if (file_executable(out)) return true;
    }
    const char *path = getenv("PATH");
    if (path) {
        const char *p = path;
        while (*p) {
            const char *c = strchr(p, ':');
            size_t len = c ? (size_t)(c - p) : strlen(p);
            if (len > 0 && len + strlen(cmd) + 2 < cap) {
                memcpy(out, p, len);
                out[len] = '/';
                strcpy(out + len + 1, cmd);
                if (file_executable(out)) return true;
            }
            if (!c) break;
            p = c + 1;
        }
    }
    return false;
}

// Runs argv directly via fork+execvp (never a shell) and captures stdout up to max_bytes.
static int32_t run_argv_capture(char *const argv[], const char *display, uint8_t **out_buf, size_t max_bytes) {
    if (out_buf) *out_buf = NULL;
    int pipefd[2];
    if (pipe(pipefd) != 0) return -1;
    pid_t pid = fork();
    if (pid < 0) {
        close(pipefd[0]); close(pipefd[1]);
        return -1;
    }
    if (pid == 0) {
        close(pipefd[0]);
        dup2(pipefd[1], STDOUT_FILENO);
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            dup2(devnull, STDERR_FILENO);
            if (devnull > 2) close(devnull);
        }
        close(pipefd[1]);
        if (display && display[0]) setenv("DISPLAY", display, 1);
        execvp(argv[0], argv);
        _exit(127);
    }
    close(pipefd[1]);
    size_t cap = 4096, len = 0;
    uint8_t *buf = (uint8_t *)malloc(cap);
    if (!buf) {
        close(pipefd[0]);
        waitpid(pid, NULL, 0);
        return -1;
    }
    for (;;) {
        if (len + 4096 > cap) {
            size_t ncap = cap * 2;
            if (ncap > max_bytes + 1) ncap = max_bytes + 1;
            if (ncap <= cap) break;
            uint8_t *nb = (uint8_t *)realloc(buf, ncap);
            if (!nb) break;
            buf = nb; cap = ncap;
        }
        size_t want = cap - len - 1;
        if (want == 0) break;
        ssize_t r = read(pipefd[0], buf + len, want);
        if (r < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (r == 0) break;
        len += (size_t)r;
    }
    buf[len] = '\0';
    close(pipefd[0]);
    int status = 0;
    waitpid(pid, &status, 0);
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        free(buf);
        return -1;
    }
    if (out_buf) {
        *out_buf = buf;
    } else {
        free(buf);
    }
    return (int32_t)len;
}

static bool run_argv_ok(char *const argv[], const char *display) {
    uint8_t *tmp = NULL;
    int32_t n = run_argv_capture(argv, display, &tmp, 4096);
    if (tmp) free(tmp);
    return n >= 0;
}

// ── Permissions & System Info ────────────────────────────────────────────────

CuaPermissions cua_hal_check_permissions(void) {
    CuaPermissions p = {0};
    char disp[32], tool[256];
    bool has_x11 = detect_display(disp, sizeof(disp)) != NULL;
    bool has_xdotool = find_in_path("xdotool", tool, sizeof(tool));
    bool has_import = find_in_path("import", tool, sizeof(tool));
    char br[256];
    bool has_browser = cua_hal_default_browser_path(br, (int32_t)sizeof(br)) > 0;
    p.accessibility = has_browser || (has_x11 && has_xdotool);
    p.screen_recording = has_browser || (has_x11 && has_import);
    p.skylight = has_x11 && has_xdotool;
    return p;
}

uint64_t cua_hal_process_rss_bytes(void) {
    FILE *f = fopen("/proc/self/statm", "r");
    if (!f) return 0;
    unsigned long size_p = 0, rss_p = 0;
    int n = fscanf(f, "%lu %lu", &size_p, &rss_p);
    fclose(f);
    if (n < 2) return 0;
    long ps = sysconf(_SC_PAGESIZE);
    if (ps <= 0) ps = 4096;
    return (uint64_t)rss_p * (uint64_t)ps;
}

bool cua_hal_skylight_available(void) {
    char disp[32], tool[256];
    return detect_display(disp, sizeof(disp)) != NULL && find_in_path("xdotool", tool, sizeof(tool));
}

double cua_hal_hid_typing_idle_sec(void) { return 999.0; }
bool   cua_hal_wait_hid_typing_quiet(int32_t quiet_ms, int32_t max_wait_ms) { (void)quiet_ms; (void)max_wait_ms; return true; }
bool   cua_hal_is_security_prompt_pid(int32_t pid) { (void)pid; return false; }

uint64_t cua_hal_focus_watch_begin(int32_t prior_pid, int32_t target_pid) { (void)prior_pid; (void)target_pid; return 0; }
void     cua_hal_focus_watch_end(uint64_t watch_id, bool *out_taken, bool *out_restored) {
    (void)watch_id;
    if (out_taken) *out_taken = false;
    if (out_restored) *out_restored = false;
}

// ── X11 / Xvfb Window Discovery ──────────────────────────────────────────────

static bool x11_fill_window_info(uint32_t wid, const char *disp, CuaWindowInfo *out) {
    memset(out, 0, sizeof(*out));
    out->window_id = wid;
    out->is_onscreen = true;

    char xwin[256], wid_s[32];
    snprintf(wid_s, sizeof(wid_s), "%u", wid);
    if (find_in_path("xwininfo", xwin, sizeof(xwin))) {
        char *argv[] = { xwin, "-id", wid_s, NULL };
        uint8_t *buf = NULL;
        if (run_argv_capture(argv, disp, &buf, 16384) > 0 && buf) {
            const char *s = (const char *)buf;
            const char *q1 = strchr(s, '"');
            if (q1) {
                const char *q2 = strchr(q1 + 1, '"');
                if (q2 && q2 > q1 + 1) {
                    size_t tl = (size_t)(q2 - (q1 + 1));
                    if (tl >= sizeof(out->title)) tl = sizeof(out->title) - 1;
                    memcpy(out->title, q1 + 1, tl);
                    out->title[tl] = '\0';
                }
            }
            const char *p = NULL;
            if ((p = strstr(s, "Absolute upper-left X:")) != NULL) out->x = (float)atof(p + 22);
            if ((p = strstr(s, "Absolute upper-left Y:")) != NULL) out->y = (float)atof(p + 22);
            if ((p = strstr(s, "Width:")) != NULL) out->w = (float)atof(p + 6);
            if ((p = strstr(s, "Height:")) != NULL) out->h = (float)atof(p + 7);
            free(buf);
        }
    }
    if (out->w < 40.0f || out->h < 30.0f) return false;

    char xdot[256];
    if (find_in_path("xdotool", xdot, sizeof(xdot))) {
        char *argv[] = { xdot, "getwindowpid", wid_s, NULL };
        uint8_t *buf = NULL;
        if (run_argv_capture(argv, disp, &buf, 256) > 0 && buf) {
            out->pid = atoi((const char *)buf);
            free(buf);
        }
    }
    if (out->pid > 0) {
        cua_hal_app_name(out->pid, out->app_name, (int32_t)sizeof(out->app_name));
    }
    if (!out->app_name[0]) copy_str(out->app_name, (int32_t)sizeof(out->app_name), "X11");
    if (!out->title[0]) copy_str(out->title, (int32_t)sizeof(out->title), out->app_name);
    copy_str(out->bundle_id, (int32_t)sizeof(out->bundle_id), out->app_name);
    if (strstr(out->app_name, "chrom") || strstr(out->app_name, "Chrom") || strstr(out->title, "Chromium")) {
        out->is_chromium = true;
    }
    return true;
}

int32_t cua_hal_list_windows(CuaWindowInfo *out, int32_t cap) {
    if (!out || cap <= 0) return 0;
    char disp[32], xdot[256];
    if (!detect_display(disp, sizeof(disp))) return 0;
    if (!find_in_path("xdotool", xdot, sizeof(xdot))) return 0;

    char *argv[] = { xdot, "search", "--onlyvisible", "--name", "", NULL };
    uint8_t *buf = NULL;
    int32_t n = run_argv_capture(argv, disp, &buf, 32768);
    if (n <= 0 || !buf) return 0;

    int32_t count = 0;
    char *save = NULL;
    for (char *tok = strtok_r((char *)buf, "\r\n", &save); tok && count < cap && count < 32; tok = strtok_r(NULL, "\r\n", &save)) {
        uint32_t wid = (uint32_t)strtoul(tok, NULL, 10);
        if (wid == 0) continue;
        CuaWindowInfo info;
        if (x11_fill_window_info(wid, disp, &info)) {
            out[count++] = info;
        }
    }
    free(buf);
    return count;
}

bool cua_hal_get_window_info(uint32_t window_id, CuaWindowInfo *out) {
    if (window_id == 0 || !out) return false;
    char disp[32];
    if (!detect_display(disp, sizeof(disp))) return false;
    return x11_fill_window_info(window_id, disp, out);
}

// ── AX Tree & Desktop Controls (Stubbed on Linux; Chromium uses CDP directly) ─

int32_t cua_hal_read_ax_tree(int32_t pid, uint32_t window_id, CuaRawNode *out, int32_t cap, int32_t max_depth, int32_t timeout_ms) {
    (void)pid; (void)window_id; (void)out; (void)cap; (void)max_depth; (void)timeout_ms;
    return 0;
}
bool    cua_hal_ax_press(int32_t pid, uint64_t native_id) { (void)pid; (void)native_id; return false; }
bool    cua_hal_ax_set_value(int32_t pid, uint64_t native_id, const char *value) { (void)pid; (void)native_id; (void)value; return false; }
int32_t cua_hal_ax_click(int32_t pid, uint32_t window_id, uint64_t native_id, bool is_right, bool is_double, char *method_out, int32_t method_cap) {
    (void)pid; (void)window_id; (void)native_id; (void)is_right; (void)is_double;
    copy_str(method_out, method_cap, "");
    return CUA_ACT_FAILED;
}
int32_t cua_hal_ax_set_value_verified(int32_t pid, uint32_t window_id, uint64_t native_id, const char *value, bool clear_only, char *method_out, int32_t method_cap) {
    (void)pid; (void)window_id; (void)native_id; (void)value; (void)clear_only;
    copy_str(method_out, method_cap, "");
    return CUA_ACT_FAILED;
}
int32_t cua_hal_ax_select(int32_t pid, uint32_t window_id, uint64_t native_id, const char *option, char *method_out, int32_t method_cap) {
    (void)pid; (void)window_id; (void)native_id; (void)option;
    copy_str(method_out, method_cap, "");
    return CUA_ACT_FAILED;
}
int32_t cua_hal_ax_insert_text(int32_t pid, uint32_t window_id, uint64_t native_id, const char *text, int32_t mode, char *method_out, int32_t method_cap) {
    (void)pid; (void)window_id; (void)native_id; (void)text; (void)mode;
    copy_str(method_out, method_cap, "");
    return CUA_ACT_FAILED;
}
int32_t cua_hal_ax_select_text(int32_t pid, uint32_t window_id, uint64_t native_id, const char *needle, const char *replacement, int32_t nth, char *method_out, int32_t method_cap) {
    (void)pid; (void)window_id; (void)native_id; (void)needle; (void)replacement; (void)nth;
    copy_str(method_out, method_cap, "");
    return CUA_ACT_FAILED;
}
int32_t cua_hal_ax_scroll(int32_t pid, uint32_t window_id, uint64_t native_id, float norm_x, float norm_y, float dx, float dy, char *method_out, int32_t method_cap) {
    (void)native_id;
    bool ok = cua_hal_post_scroll(pid, window_id, norm_x, norm_y, dx, dy);
    copy_str(method_out, method_cap, ok ? "x11_scroll" : "");
    return ok ? CUA_ACT_OK_UNVERIFIED : CUA_ACT_FAILED;
}
int32_t cua_hal_ax_scroll_to(int32_t pid, uint64_t native_id) { (void)pid; (void)native_id; return CUA_ACT_FAILED; }
int32_t cua_hal_ax_hover(int32_t pid, uint32_t window_id, uint64_t native_id, float norm_x, float norm_y) {
    (void)pid; (void)native_id;
    char disp[32], xdot[256];
    if (!detect_display(disp, sizeof(disp)) || !find_in_path("xdotool", xdot, sizeof(xdot))) return CUA_ACT_FAILED;
    CuaWindowInfo info;
    if (!x11_fill_window_info(window_id, disp, &info)) return CUA_ACT_FAILED;
    char xs[32], ys[32];
    snprintf(xs, sizeof(xs), "%d", (int)(info.x + info.w * norm_x));
    snprintf(ys, sizeof(ys), "%d", (int)(info.y + info.h * norm_y));
    char *argv[] = { xdot, "mousemove", "--sync", xs, ys, NULL };
    return run_argv_ok(argv, disp) ? CUA_ACT_OK_UNVERIFIED : CUA_ACT_FAILED;
}
int32_t cua_hal_ax_invoke_menu(int32_t pid, const char *menu_path, char *err_out, int32_t err_cap) {
    (void)pid; (void)menu_path;
    copy_str(err_out, err_cap, "native menu bar is not available on Linux");
    return CUA_ACT_FAILED;
}

bool cua_hal_close_window_or_app(int32_t pid, uint32_t window_id, bool close_app, char *err_out, int32_t err_cap) {
    copy_str(err_out, err_cap, "");
    if (close_app && pid > 1) {
        if (kill(pid, SIGTERM) == 0) return true;
        copy_str(err_out, err_cap, "failed to terminate process");
        return false;
    }
    char disp[32], xdot[256], wid_s[32];
    if (window_id > 0 && detect_display(disp, sizeof(disp)) && find_in_path("xdotool", xdot, sizeof(xdot))) {
        snprintf(wid_s, sizeof(wid_s), "%u", window_id);
        char *argv[] = { xdot, "windowclose", wid_s, NULL };
        if (run_argv_ok(argv, disp)) return true;
    }
    copy_str(err_out, err_cap, "could not close window");
    return false;
}

// ── Window Capture & Clipboard ───────────────────────────────────────────────

int32_t cua_hal_capture_window_ocr(uint32_t window_id, int32_t max_w, int32_t max_h, CuaRawNode *out, int32_t cap) {
    (void)window_id; (void)max_w; (void)max_h; (void)out; (void)cap;
    return 0;
}

int32_t cua_hal_capture_window_ocr_region(uint32_t window_id, int32_t max_w, int32_t max_h, float crop_x, float crop_y, float crop_w, float crop_h, CuaRawNode *out, int32_t cap) {
    (void)window_id; (void)max_w; (void)max_h;
    (void)crop_x; (void)crop_y; (void)crop_w; (void)crop_h;
    (void)out; (void)cap;
    return 0;
}

void cua_hal_warm_ocr_async(void) {}

int32_t cua_hal_capture_window_jpeg(uint32_t window_id, int32_t max_dim, int32_t quality, const CuaSomBox *som_boxes, int32_t som_count, uint8_t **out_bytes, int32_t *out_w, int32_t *out_h) {
    (void)som_boxes; (void)som_count;
    if (out_bytes) *out_bytes = NULL;
    if (out_w) *out_w = 0;
    if (out_h) *out_h = 0;
    char disp[32], imp[256], wid_s[32], q_s[16], geom[32];
    if (!detect_display(disp, sizeof(disp)) || !find_in_path("import", imp, sizeof(imp))) return 0;
    CuaWindowInfo info;
    if (!x11_fill_window_info(window_id, disp, &info)) return 0;
    snprintf(wid_s, sizeof(wid_s), "%u", window_id);
    snprintf(q_s, sizeof(q_s), "%d", quality > 0 && quality <= 100 ? quality : 72);
    snprintf(geom, sizeof(geom), "%dx%d>", max_dim > 0 ? max_dim : 1280, max_dim > 0 ? max_dim : 1280);
    char *argv[] = { imp, "-window", wid_s, "-resize", geom, "-quality", q_s, "jpeg:-", NULL };
    uint8_t *buf = NULL;
    int32_t n = run_argv_capture(argv, disp, &buf, 4 * 1024 * 1024);
    if (n <= 0 || !buf) return 0;
    if (out_bytes) *out_bytes = buf; else free(buf);
    if (out_w) *out_w = (int32_t)info.w;
    if (out_h) *out_h = (int32_t)info.h;
    return n;
}

void cua_hal_free_bytes(uint8_t *ptr) {
    if (ptr) free(ptr);
}

int32_t cua_hal_clipboard_read(uint8_t **out_text, uint8_t **out_html, int32_t *out_html_len) {
    if (out_text) *out_text = NULL;
    if (out_html) *out_html = NULL;
    if (out_html_len) *out_html_len = 0;
    char disp[32], xclip[256];
    if (!detect_display(disp, sizeof(disp)) || !find_in_path("xclip", xclip, sizeof(xclip))) return 0;
    char *argv[] = { xclip, "-o", "-selection", "clipboard", NULL };
    uint8_t *buf = NULL;
    int32_t n = run_argv_capture(argv, disp, &buf, 256 * 1024);
    if (n <= 0 || !buf) return 0;
    if (out_text) *out_text = buf; else free(buf);
    return n;
}

bool cua_hal_clipboard_write(const char *utf8_text) {
    (void)utf8_text;
    return false;
}

bool cua_hal_paste_files(int32_t pid, uint32_t window_id, const char *const *paths, int32_t count, bool physical_keycode_only) {
    (void)pid; (void)window_id; (void)paths; (void)count; (void)physical_keycode_only;
    return false;
}

bool cua_hal_paste_text(int32_t pid, uint32_t window_id, const char *utf8_text, bool physical_keycode_only) {
    (void)pid; (void)window_id; (void)utf8_text; (void)physical_keycode_only;
    return false;
}

int32_t cua_hal_extract_pdf_text(const char *path_or_url, uint8_t **out_text, int32_t max_chars) {
    (void)path_or_url; (void)max_chars;
    if (out_text) *out_text = NULL;
    return 0;
}

// ── X11 Targeted Input via xdotool ───────────────────────────────────────────

bool cua_hal_post_mouse_ex(int32_t pid, uint32_t window_id, float norm_x, float norm_y, bool is_right, bool is_double, bool is_chromium, char *method_out, int32_t method_cap) {
    (void)pid; (void)is_chromium;
    char disp[32], xdot[256];
    if (!detect_display(disp, sizeof(disp)) || !find_in_path("xdotool", xdot, sizeof(xdot))) return false;
    CuaWindowInfo info;
    if (!x11_fill_window_info(window_id, disp, &info)) return false;
    char xs[32], ys[32], btn[8], rep[8];
    snprintf(xs, sizeof(xs), "%d", (int)(info.x + info.w * norm_x));
    snprintf(ys, sizeof(ys), "%d", (int)(info.y + info.h * norm_y));
    snprintf(btn, sizeof(btn), "%d", is_right ? 3 : 1);
    snprintf(rep, sizeof(rep), "%d", is_double ? 2 : 1);
    char *argv[] = { xdot, "mousemove", "--sync", xs, ys, "click", "--repeat", rep, btn, NULL };
    bool ok = run_argv_ok(argv, disp);
    if (ok) copy_str(method_out, method_cap, "x11_xdotool");
    return ok;
}

bool cua_hal_post_mouse(int32_t pid, uint32_t window_id, float norm_x, float norm_y, bool is_right, bool is_double) {
    return cua_hal_post_mouse_ex(pid, window_id, norm_x, norm_y, is_right, is_double, false, NULL, 0);
}

bool cua_hal_post_scroll(int32_t pid, uint32_t window_id, float norm_x, float norm_y, float dx, float dy) {
    (void)pid; (void)dx;
    char disp[32], xdot[256];
    if (!detect_display(disp, sizeof(disp)) || !find_in_path("xdotool", xdot, sizeof(xdot))) return false;
    CuaWindowInfo info;
    if (!x11_fill_window_info(window_id, disp, &info)) return false;
    char xs[32], ys[32], btn[8], rep[8];
    snprintf(xs, sizeof(xs), "%d", (int)(info.x + info.w * norm_x));
    snprintf(ys, sizeof(ys), "%d", (int)(info.y + info.h * norm_y));
    snprintf(btn, sizeof(btn), "%d", dy >= 0 ? 5 : 4);
    int clicks = (int)(fabsf(dy) / 100.0f);
    if (clicks < 1) clicks = 1;
    if (clicks > 12) clicks = 12;
    snprintf(rep, sizeof(rep), "%d", clicks);
    char *argv[] = { xdot, "mousemove", "--sync", xs, ys, "click", "--repeat", rep, btn, NULL };
    return run_argv_ok(argv, disp);
}

bool cua_hal_post_key(int32_t pid, uint16_t keycode, uint32_t mods) {
    (void)pid; (void)keycode; (void)mods;
    return false;
}

static const char *map_x11_key(const char *k) {
    if (!k) return "Return";
    if (strcasecmp(k, "Enter") == 0 || strcasecmp(k, "Return") == 0) return "Return";
    if (strcasecmp(k, "Escape") == 0 || strcasecmp(k, "Esc") == 0) return "Escape";
    if (strcasecmp(k, "Backspace") == 0) return "BackSpace";
    if (strcasecmp(k, "Delete") == 0) return "Delete";
    if (strcasecmp(k, "Tab") == 0) return "Tab";
    if (strcasecmp(k, "Space") == 0) return "space";
    if (strcasecmp(k, "ArrowUp") == 0) return "Up";
    if (strcasecmp(k, "ArrowDown") == 0) return "Down";
    if (strcasecmp(k, "ArrowLeft") == 0) return "Left";
    if (strcasecmp(k, "ArrowRight") == 0) return "Right";
    return k;
}

bool cua_hal_post_key_named(int32_t pid, uint32_t window_id, const char *key_name, uint32_t mods, bool physical_keycode_only, char *method_out, int32_t method_cap) {
    (void)pid; (void)physical_keycode_only;
    char disp[32], xdot[256], wid_s[32], combo[128];
    if (!detect_display(disp, sizeof(disp)) || !find_in_path("xdotool", xdot, sizeof(xdot))) return false;
    combo[0] = '\0';
    if (mods & 1) strcat(combo, "shift+");
    if (mods & 2) strcat(combo, "ctrl+");
    if (mods & 4) strcat(combo, "alt+");
    if (mods & 8) strcat(combo, "super+");
    strncat(combo, map_x11_key(key_name), sizeof(combo) - strlen(combo) - 1);
    bool ok = false;
    if (window_id > 0) {
        snprintf(wid_s, sizeof(wid_s), "%u", window_id);
        char *argv[] = { xdot, "key", "--window", wid_s, combo, NULL };
        ok = run_argv_ok(argv, disp);
    } else {
        char *argv[] = { xdot, "key", combo, NULL };
        ok = run_argv_ok(argv, disp);
    }
    if (ok) copy_str(method_out, method_cap, "x11_xdotool");
    return ok;
}

bool cua_hal_post_text_ex(int32_t pid, uint32_t window_id, const char *utf8_text, bool physical_keycode_only, char *method_out, int32_t method_cap) {
    (void)pid; (void)physical_keycode_only;
    if (!utf8_text || !utf8_text[0]) return true;
    char disp[32], xdot[256], wid_s[32];
    if (!detect_display(disp, sizeof(disp)) || !find_in_path("xdotool", xdot, sizeof(xdot))) return false;
    bool ok = false;
    if (window_id > 0) {
        snprintf(wid_s, sizeof(wid_s), "%u", window_id);
        char *argv[] = { xdot, "type", "--window", wid_s, "--delay", "2", "--", (char *)utf8_text, NULL };
        ok = run_argv_ok(argv, disp);
    } else {
        char *argv[] = { xdot, "type", "--delay", "2", "--", (char *)utf8_text, NULL };
        ok = run_argv_ok(argv, disp);
    }
    if (ok) copy_str(method_out, method_cap, "x11_xdotool");
    return ok;
}

bool cua_hal_post_text(int32_t pid, const char *utf8_text) {
    return cua_hal_post_text_ex(pid, 0, utf8_text, false, NULL, 0);
}

bool cua_hal_post_drag(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms) {
    (void)pid; (void)duration_ms;
    char disp[32], xdot[256];
    if (!detect_display(disp, sizeof(disp)) || !find_in_path("xdotool", xdot, sizeof(xdot))) return false;
    CuaWindowInfo info;
    if (!x11_fill_window_info(window_id, disp, &info)) return false;
    char sx0[32], sy0[32], sx1[32], sy1[32];
    snprintf(sx0, sizeof(sx0), "%d", (int)(info.x + info.w * x0));
    snprintf(sy0, sizeof(sy0), "%d", (int)(info.y + info.h * y0));
    snprintf(sx1, sizeof(sx1), "%d", (int)(info.x + info.w * x1));
    snprintf(sy1, sizeof(sy1), "%d", (int)(info.y + info.h * y1));
    char *argv[] = { xdot, "mousemove", "--sync", sx0, sy0, "mousedown", "1", "mousemove", "--sync", sx1, sy1, "mouseup", "1", NULL };
    return run_argv_ok(argv, disp);
}

bool cua_hal_post_drag_ex(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms, uint32_t mods) {
    (void)mods;
    return cua_hal_post_drag(pid, window_id, x0, y0, x1, y1, duration_ms);
}

bool cua_hal_post_swipe(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms) {
    return cua_hal_post_drag(pid, window_id, x0, y0, x1, y1, duration_ms);
}

// ── Browser Discovery & App Info ─────────────────────────────────────────────

bool cua_hal_gui_session_available(void) { return false; }

int32_t cua_hal_default_browser_path(char *out, int32_t cap) {
    static const char *cands[] = {
        "/usr/bin/chromium",
        "/usr/bin/chromium-browser",
        "/usr/bin/google-chrome",
        "/usr/bin/google-chrome-stable",
        "/usr/bin/brave-browser",
        "/usr/bin/microsoft-edge",
    };
    for (size_t i = 0; i < sizeof(cands) / sizeof(cands[0]); i++) {
        if (file_executable(cands[i])) {
            copy_str(out, cap, cands[i]);
            return (int32_t)strlen(out);
        }
    }
    copy_str(out, cap, "");
    return 0;
}

void    cua_hal_overlay_run_main_loop(void) {}
void    cua_hal_overlay_quit_main_loop(void) {}
bool    cua_hal_overlay_loop_running(void) { return false; }
void    cua_hal_cursor_overlay(const CuaCursorOverlayEvent *ev) { (void)ev; }
int32_t cua_hal_overlay_window_count(void) { return 0; }
int32_t cua_hal_overlay_describe_lane(uint32_t slot, char *out, int32_t cap) { (void)slot; copy_str(out, cap, ""); return 0; }
bool    cua_hal_overlay_render_png(const char *path, bool dark, int32_t lanes, const uint32_t *rgba, const char *const *labels) {
    (void)path; (void)dark; (void)lanes; (void)rgba; (void)labels;
    return false;
}
bool    cua_hal_rim_render_png(const char *path, int32_t scene, bool dark, bool rim, float motion, float alive, float reveal, float cursor_alpha) {
    (void)path; (void)scene; (void)dark; (void)rim; (void)motion; (void)alive; (void)reveal; (void)cursor_alpha;
    return false;
}
double  cua_hal_rim_gpu_ms(int32_t w_px, int32_t h_px, int32_t frames) {
    (void)w_px; (void)h_px; (void)frames;
    return 0.0;
}
bool    cua_hal_rim_gpu_alive(void) { return false; }

int32_t cua_hal_frontmost_pid(void) { return 0; }
bool    cua_hal_activate_pid(int32_t pid) { (void)pid; return false; }
bool    cua_hal_app_is_active(int32_t pid) { (void)pid; return false; }

int32_t cua_hal_app_name(int32_t pid, char *out, int32_t cap) {
    copy_str(out, cap, "");
    if (pid <= 0) return 0;
    char p[64];
    snprintf(p, sizeof(p), "/proc/%d/comm", pid);
    FILE *f = fopen(p, "r");
    if (!f) return 0;
    char line[128] = {0};
    if (fgets(line, sizeof(line), f)) {
        size_t n = strlen(line);
        while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r')) line[--n] = '\0';
        copy_str(out, cap, line);
    }
    fclose(f);
    return (int32_t)strlen(out);
}

bool cua_hal_app_bundle_info(int32_t pid, char *bundle_id, int32_t bid_cap, char *name, int32_t name_cap, char *version, int32_t ver_cap) {
    char nm[128] = {0};
    if (cua_hal_app_name(pid, nm, (int32_t)sizeof(nm)) <= 0) return false;
    char bid[160];
    snprintf(bid, sizeof(bid), "linux.%s", nm);
    copy_str(bundle_id, bid_cap, bid);
    copy_str(name, name_cap, nm);
    copy_str(version, ver_cap, "linux");
    return true;
}

bool cua_hal_resolve_installed_app(const char *query, char *bundle_id, int32_t bid_cap, char *name, int32_t name_cap, char *version, int32_t ver_cap) {
    if (!query || !query[0]) return false;
    char found[256];
    if (!find_in_path(query, found, sizeof(found))) return false;
    char bid[160];
    snprintf(bid, sizeof(bid), "linux.%s", query);
    copy_str(bundle_id, bid_cap, bid);
    copy_str(name, name_cap, query);
    copy_str(version, ver_cap, "linux");
    return true;
}

CuaOpenResult cua_hal_open(const char *target, const char *app, bool activate) {
    (void)activate;
    CuaOpenResult res = {0};
    const char *prog = (app && app[0]) ? app : target;
    if (!prog || !prog[0]) {
        copy_str(res.error, (int32_t)sizeof(res.error), "app or target is required");
        return res;
    }
    char bin[256];
    if (!find_in_path(prog, bin, sizeof(bin))) {
        snprintf(res.error, sizeof(res.error), "program not found on Linux: %s", prog);
        return res;
    }
    char disp[32];
    detect_display(disp, sizeof(disp));
    pid_t pid = fork();
    if (pid == 0) {
        setsid();
        int dn = open("/dev/null", O_RDWR);
        if (dn >= 0) { dup2(dn, 0); dup2(dn, 1); dup2(dn, 2); if (dn > 2) close(dn); }
        if (disp[0]) setenv("DISPLAY", disp, 1);
        if (app && app[0] && target && target[0] && strcmp(app, target) != 0) {
            char *argv[] = { bin, (char *)target, NULL };
            execv(bin, argv);
        } else {
            char *argv[] = { bin, NULL };
            execv(bin, argv);
        }
        _exit(127);
    }
    if (pid > 0) {
        res.ok = true;
        res.pid = (int32_t)pid;
        copy_str(res.app_name, (int32_t)sizeof(res.app_name), prog);
    } else {
        copy_str(res.error, (int32_t)sizeof(res.error), "fork failed");
    }
    return res;
}

// ── Recorder / iOS Simulator / Llama Stubs on Linux ──────────────────────────

void *cua_rec_open(const char *mp4_path, int32_t width, int32_t height, int32_t fps) {
    (void)mp4_path; (void)width; (void)height; (void)fps;
    return NULL;
}
bool cua_rec_append_jpeg(void *handle, const uint8_t *jpeg_bytes, int32_t jpeg_len, int64_t pts_ms, float cursor_x, float cursor_y, bool click_ring, const char *poster_path) {
    (void)handle; (void)jpeg_bytes; (void)jpeg_len; (void)pts_ms; (void)cursor_x; (void)cursor_y; (void)click_ring; (void)poster_path;
    return false;
}
bool cua_rec_append_window(void *handle, uint32_t window_id, int64_t pts_ms, float cursor_x, float cursor_y, bool click_ring, const char *poster_path) {
    (void)handle; (void)window_id; (void)pts_ms; (void)cursor_x; (void)cursor_y; (void)click_ring; (void)poster_path;
    return false;
}
bool cua_rec_append_solid_frame(void *handle, uint32_t rgba, int64_t pts_ms, const char *poster_path) {
    (void)handle; (void)rgba; (void)pts_ms; (void)poster_path;
    return false;
}
bool cua_rec_close(void *handle, int64_t end_pts_ms) { (void)handle; (void)end_pts_ms; return false; }

int32_t cua_sim_list(CuaSimInfo *out, int32_t cap) { (void)out; (void)cap; return 0; }
bool    cua_sim_any_booted(void) { return false; }
bool    cua_sim_boot_headless(const char *udid) { (void)udid; return false; }
int32_t cua_sim_observe_ocr(const char *udid, CuaRawNode *out, int32_t cap) { (void)udid; (void)out; (void)cap; return 0; }
int32_t cua_sim_capture_jpeg(const char *udid, int32_t max_dim, int32_t quality, uint8_t **out_bytes, int32_t *out_w, int32_t *out_h) {
    (void)udid; (void)max_dim; (void)quality; (void)out_bytes; (void)out_w; (void)out_h;
    return 0;
}
bool cua_sim_tap(const char *udid, float norm_x, float norm_y) { (void)udid; (void)norm_x; (void)norm_y; return false; }
bool cua_sim_swipe(const char *udid, float x0, float y0, float x1, float y1, uint16_t duration_ms) {
    (void)udid; (void)x0; (void)y0; (void)x1; (void)y1; (void)duration_ms; return false;
}
bool cua_sim_type_text(const char *udid, const char *utf8_text) { (void)udid; (void)utf8_text; return false; }
bool cua_sim_open_url(const char *udid, const char *url) { (void)udid; (void)url; return false; }

bool cua_llama_is_available(void) { return false; }
bool cua_llama_load_model(const char *gguf_path, int32_t n_ctx, int32_t n_gpu_layers) { (void)gguf_path; (void)n_ctx; (void)n_gpu_layers; return false; }
void cua_llama_unload_model(void) {}
bool cua_llama_is_loaded(void) { return false; }
CuaLlamaResult cua_llama_infer_constrained(const char *prompt, const char *gbnf_grammar, int32_t max_tokens) {
    (void)prompt; (void)gbnf_grammar; (void)max_tokens;
    CuaLlamaResult r = {0};
    copy_str(r.error, (int32_t)sizeof(r.error), "local llama inference not enabled on Linux helper");
    return r;
}
