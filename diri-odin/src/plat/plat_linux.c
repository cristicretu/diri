// The Linux window: X11, which Wayland desktops run too (XWayland). The app draws its own title bar,
// with the desktop's buttons on the desktop's side; a window manager that frames the window anyway
// is left to it, and ours go away.

#define _GNU_SOURCE
#include "plat.h"
#include "plat_thread.h"

#include <X11/XKBlib.h>
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xresource.h>
#include <X11/Xutil.h>
#include <X11/cursorfont.h>
#include <ctype.h>
#include <fcntl.h>
#include <locale.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#define EGL_PLATFORM_X11 0x31D5

int32_t plat_gl_visual(void);
extern double g_gfx_min_frame_ms; // plat_gl.c: what one frame must last when the driver doesn't wait

static Display *g_x;
static Window g_win;
static int g_screen;
static XIM g_im;
static XIC g_ic;
static int32_t g_pw, g_ph, g_wx, g_wy;
static bool g_maximized, g_fullscreen, g_focused, g_framed, g_quit, g_mapped;
static float g_device_scale = 1;
static Time g_time;
static int g_wake_fd[2] = {-1, -1};
static Cursor g_cursors[8];

#define ATOMS(X) X(WM_PROTOCOLS) X(WM_DELETE_WINDOW) X(_NET_WM_NAME) X(_NET_WM_PID) X(_NET_WM_STATE) \
    X(_NET_WM_STATE_MAXIMIZED_VERT) X(_NET_WM_STATE_MAXIMIZED_HORZ) X(_NET_WM_STATE_FULLSCREEN) X(_NET_WM_STATE_HIDDEN) \
    X(_NET_WM_MOVERESIZE) X(_NET_FRAME_EXTENTS) X(_NET_WM_WINDOW_TYPE) X(_NET_WM_WINDOW_TYPE_NORMAL) X(_MOTIF_WM_HINTS) \
    X(_NET_WORKAREA) X(_GTK_SHOW_WINDOW_MENU) X(CLIPBOARD) X(TARGETS) X(UTF8_STRING) X(INCR) X(DIRI_SELECTION) X(DIRI_DROP) \
    X(XdndAware) X(XdndEnter) X(XdndPosition) X(XdndStatus) X(XdndLeave) X(XdndDrop) X(XdndFinished) X(XdndSelection) \
    X(XdndActionCopy) X(XdndTypeList)
#define X(n) static Atom n;
ATOMS(X)
#undef X
static Atom URI_LIST, IMAGE_PNG, IMAGE_JPEG;

static pthread_t g_main_thread;
void plat_set_main_thread(void) { g_main_thread = pthread_self(); }
bool plat_is_main_thread(void) { return pthread_equal(pthread_self(), g_main_thread) != 0; }

bool plat_wake_pair(int32_t out[2]) {
    int fds[2];
    if (pipe2(fds, O_CLOEXEC | O_NONBLOCK) != 0) return false;
    out[0] = fds[0];
    out[1] = fds[1];
    return true;
}

float diri_os_footprint_mb(void) {
    FILE *f = fopen("/proc/self/statm", "r");
    long size = 0, rss = 0, shared = 0;
    if (f) { if (fscanf(f, "%ld %ld %ld", &size, &rss, &shared) < 3) rss = 0; fclose(f); }
    return (float)((double)(rss - shared) * (double)sysconf(_SC_PAGESIZE) / 1048576.0);
}

static void error_quiet(void) {}
static int x_error(Display *d, XErrorEvent *e) { (void)d; (void)e; error_quiet(); return 0; } // a window that closed while we wrote to it

// ── What the desktop is set to ───────────────────────────────────────────────

static char g_ui_font[128];
static bool g_system_dark, g_still;
static int32_t g_order[4] = {1, 2, 3, 0}, g_order_n = 3;
static bool g_buttons_left;

// A program started to be read later (run_take), so several run side by side.
typedef struct { pid_t pid; int fd; } Run;

static Run run_start(char *const argv[]) {
    int fds[2];
    if (pipe2(fds, O_CLOEXEC) != 0) return (Run){-1, -1};
    pid_t pid = fork();
    if (pid == 0) {
        int null = open("/dev/null", O_RDWR);
        dup2(null, 0);
        dup2(fds[1], 1);
        dup2(null, 2);
        execvp(argv[0], argv);
        _exit(127);
    }
    close(fds[1]);
    if (pid < 0) { close(fds[0]); return (Run){-1, -1}; }
    return (Run){pid, fds[0]};
}

// What it printed, or -1 when it failed. Never waits longer than ms. Every started one is taken.
static int32_t run_take(Run run, char *out, int32_t cap, int32_t ms) {
    out[0] = 0;
    if (run.pid < 0) return -1;
    int32_t n = 0;
    double end = plat_now_ms() + ms;
    bool late = false;
    for (;;) {
        struct pollfd p = {run.fd, POLLIN, 0};
        double left = end - plat_now_ms();
        if (ms >= 0 && (left <= 0 || poll(&p, 1, (int)left) == 0)) { late = true; break; }
        if (ms < 0) poll(&p, 1, -1);
        ssize_t r = read(run.fd, out + n, (size_t)(cap - 1 - n));
        if (r <= 0) break;
        n += (int32_t)r;
        if (n >= cap - 1) break;
    }
    out[n] = 0;
    close(run.fd);
    if (late) kill(run.pid, SIGKILL);
    int st = 0;
    waitpid(run.pid, &st, 0);
    return WIFEXITED(st) && WEXITSTATUS(st) == 0 ? n : -1;
}

static int32_t run_read(char *const argv[], char *out, int32_t cap, int32_t ms) { return run_take(run_start(argv), out, cap, ms); }

static void order_add(int32_t b) {
    for (int32_t i = 0; i < g_order_n; i++) if (g_order[i] == b) return;
    if (g_order_n < 3) g_order[g_order_n++] = b;
}

// "close,minimize,maximize:" (GNOME, Cinnamon, MATE). Both sides: close decides.
static void buttons_from_words(const char *v) {
    const char *colon = strchr(v, ':'), *close = strstr(v, "close");
    if (!colon || !close) return;
    g_buttons_left = close < colon;
    g_order_n = 0;
    const char *a = g_buttons_left ? v : colon + 1, *b = g_buttons_left ? colon : v + strlen(v);
    while (a < b) {
        while (a < b && !isalpha((unsigned char)*a)) a++;
        if (b - a >= 8 && strncmp(a, "minimize", 8) == 0) order_add(1);
        else if (b - a >= 8 && strncmp(a, "maximize", 8) == 0) order_add(2);
        else if (b - a >= 5 && strncmp(a, "close", 5) == 0) order_add(3);
        while (a < b && isalpha((unsigned char)*a)) a++;
    }
}

// One letter a button: KWin (I A X) and Xfce (H M C, sides split by |).
static void buttons_from_letters(const char *left, int32_t ln, const char *right, int32_t rn, const char *min_max_close) {
    for (int side = 0; side < 2; side++) {
        const char *s = side ? right : left;
        int32_t n = side ? rn : ln;
        if (!memchr(s, min_max_close[2], (size_t)n)) continue;
        g_buttons_left = side == 0;
        g_order_n = 0;
        for (int32_t i = 0; i < n; i++)
            for (int32_t b = 0; b < 3; b++) if (s[i] == min_max_close[b]) order_add(b + 1);
        return;
    }
}

static char *ini_value(char *text, const char *group, const char *key) { // a pointer into text, ended at the line
    char want[96];
    snprintf(want, sizeof want, "[%s]", group);
    bool in = false;
    for (char *line = text; line;) {
        char *end = strchr(line, '\n');
        if (line[0] == '[') in = strncmp(line, want, strlen(want)) == 0;
        size_t k = strlen(key);
        if (in && strncmp(line, key, k) == 0 && line[k] == '=') { if (end) *end = 0; return line + k + 1; }
        line = end ? end + 1 : NULL;
    }
    return NULL;
}

static void read_kde(void) {
    char path[1024];
    static char text[65536];
    const char *conf = getenv("XDG_CONFIG_HOME");
    const char *names[2] = {"kdeglobals", "kwinrc"};
    for (int i = 0; i < 2; i++) {
        if (conf && conf[0]) snprintf(path, sizeof path, "%s/%s", conf, names[i]);
        else snprintf(path, sizeof path, "%s/.config/%s", plat_home(), names[i]);
        FILE *f = fopen(path, "r");
        if (!f) continue;
        size_t n = fread(text, 1, sizeof text - 1, f);
        fclose(f);
        text[n] = 0;
        static char copy[65536];
        if (i == 0) {
            memcpy(copy, text, n + 1);
            char *v = ini_value(copy, "Colors:Window", "BackgroundNormal");
            int r, g, b;
            if (v && sscanf(v, "%d,%d,%d", &r, &g, &b) == 3) g_system_dark = r + g + b < 384;
            memcpy(copy, text, n + 1);
            v = ini_value(copy, "General", "font");
            if (v) { char *c = strchr(v, ','); if (c) *c = 0; snprintf(g_ui_font, sizeof g_ui_font, "%s", v); }
        } else {
            memcpy(copy, text, n + 1);
            char *l = ini_value(copy, "org.kde.kdecoration2", "ButtonsOnLeft");
            char left[32], right[32];
            snprintf(left, sizeof left, "%s", l ? l : "MS");
            char *r = ini_value(text, "org.kde.kdecoration2", "ButtonsOnRight");
            snprintf(right, sizeof right, "%s", r ? r : "HIAX");
            buttons_from_letters(left, (int32_t)strlen(left), right, (int32_t)strlen(right), "IAX");
        }
    }
}

static char *unquote(char *s) {
    while (*s == ' ' || *s == '\'') s++;
    size_t n = strlen(s);
    while (n && (s[n - 1] == '\n' || s[n - 1] == '\'' || s[n - 1] == ' ')) s[--n] = 0;
    return s;
}

// The questions read_desktop asks, all asked at once: one after the other they held up the window.
typedef struct { bool kde, xfce; Run scheme, font, anim, layout; } Desk;

static Desk desk_ask(void) {
    const char *d = getenv("XDG_CURRENT_DESKTOP");
    if (!d) d = "";
    Desk k = {.kde = strstr(d, "KDE") != NULL, .xfce = strstr(d, "XFCE") != NULL, .scheme = {-1, -1}, .font = {-1, -1}, .anim = {-1, -1}, .layout = {-1, -1}};
    if (k.kde) return k;
    char *scheme[] = {"gsettings", "get", "org.gnome.desktop.interface", "color-scheme", NULL};
    char *font[] = {"gsettings", "get", "org.gnome.desktop.interface", "font-name", NULL};
    char *anim[] = {"gsettings", "get", "org.gnome.desktop.interface", "enable-animations", NULL};
    char *xf[] = {"xfconf-query", "-c", "xfwm4", "-p", "/general/button_layout", NULL};
    char *layout[] = {"gsettings", "get", "org.gnome.desktop.wm.preferences", "button-layout", NULL};
    k.scheme = run_start(scheme);
    k.font = run_start(font);
    k.anim = run_start(anim);
    if (g_win) return k; // only the colours are read again: the buttons stay as the window opened
    if (k.xfce) k.layout = run_start(xf);
    else if (strstr(d, "GNOME") || strstr(d, "Unity") || strstr(d, "Cinnamon") || strstr(d, "MATE")) k.layout = run_start(layout);
    return k;
}

static void read_desktop(Desk k) {
    if (k.kde) { if (!g_win) read_kde(); return; }
    char out[512], font[512], anim[512], layout[512];
    int32_t has_scheme = run_take(k.scheme, out, sizeof out, 400), has_font = run_take(k.font, font, sizeof font, 400);
    int32_t has_anim = run_take(k.anim, anim, sizeof anim, 400), has_layout = run_take(k.layout, layout, sizeof layout, 400);
    if (has_scheme < 0) {
        const char *gtk = getenv("GTK_THEME");
        g_system_dark = gtk && strstr(gtk, "dark");
        return; // no GNOME settings here: the defaults stand
    }
    g_system_dark = strstr(out, "prefer-dark") != NULL;
    if (has_font > 0) {
        char *v = unquote(font), *sp = strrchr(v, ' '); // "Adwaita Sans 11"
        if (sp && isdigit((unsigned char)sp[1])) *sp = 0;
        snprintf(g_ui_font, sizeof g_ui_font, "%s", v);
    }
    if (has_anim > 0) g_still = strstr(anim, "false") != NULL;
    if (has_layout <= 0) return;
    char *v = unquote(layout), *bar = strchr(v, '|');
    if (!k.xfce) buttons_from_words(v);
    else if (bar) buttons_from_letters(v, (int32_t)(bar - v), bar + 1, (int32_t)strlen(bar + 1), "HMC");
}

static Desk g_desk; // asked before the display and the driver are opened, read once they are
static void dark_bg(void *ctx) { (void)ctx; read_desktop(desk_ask()); }
static void dark_done(void *ctx) { (void)ctx; diri_os_request_render(); }

const char *plat_ui_font(void) { return g_ui_font; }
bool win_system_dark(void) { return g_system_dark; }
bool diri_os_reduce_motion(void) { return g_still; }

// ── Pixels' side of the window ───────────────────────────────────────────────

void *plat_native_display(int32_t *platform) {
    *platform = EGL_PLATFORM_X11;
    if (!plat_windowed()) return NULL;
    if (!g_x) {
        setlocale(LC_ALL, "");
        XInitThreads();
        g_desk = desk_ask();
        g_x = XOpenDisplay(NULL);
        if (!g_x) { fprintf(stderr, "diri: can't open the display %s\n", getenv("DISPLAY") ? getenv("DISPLAY") : "(DISPLAY is not set)"); exit(1); }
        g_screen = DefaultScreen(g_x);
    }
    return g_x;
}

static float display_scale(void) {
    const char *env = getenv("GDK_SCALE");
    float s = env ? (float)atof(env) : 0;
    if (s >= 1) return s;
    char *res = XResourceManagerString(g_x);
    const char *dpi = res ? strstr(res, "Xft.dpi:") : NULL;
    s = dpi ? (float)atof(dpi + 8) / 96.0f : 1;
    return s < 1 ? 1 : s > 4 ? 4 : s;
}

void win_wake(void) { uint8_t b = 1; if (g_wake_fd[1] >= 0) (void)!write(g_wake_fd[1], &b, 1); }
void diri_os_quit(void) { g_quit = true; win_wake(); } // as closing the window does

void win_set_cursor(int32_t kind) {
    static const unsigned shapes[8] = {XC_left_ptr, XC_hand2, XC_xterm, XC_sb_h_double_arrow, XC_sb_v_double_arrow};
    if (!g_win || kind < 0 || kind > 4) return;
    if (!g_cursors[kind]) g_cursors[kind] = XCreateFontCursor(g_x, shapes[kind]);
    XDefineCursor(g_x, g_win, g_cursors[kind]);
}

void win_caption(DiriCaption *c) {
    c->style = 2;
    c->count = g_framed || g_fullscreen ? 0 : g_order_n;
    memcpy(c->order, g_order, sizeof g_order);
    c->left = g_buttons_left;
    c->maximized = g_maximized;
    c->active = g_focused;
}

static void root_message(Atom type, long a, long b, long c, long d, long e) {
    XEvent ev = {0};
    ev.xclient.type = ClientMessage;
    ev.xclient.window = g_win;
    ev.xclient.message_type = type;
    ev.xclient.format = 32;
    long v[5] = {a, b, c, d, e};
    memcpy(ev.xclient.data.l, v, sizeof v);
    XSendEvent(g_x, DefaultRootWindow(g_x), False, SubstructureNotifyMask | SubstructureRedirectMask, &ev);
    XFlush(g_x);
}

static void toggle_maximize(void) { root_message(_NET_WM_STATE, 2, (long)_NET_WM_STATE_MAXIMIZED_VERT, (long)_NET_WM_STATE_MAXIMIZED_HORZ, 1, 0); }

static void move_resize(int dir, int rx, int ry) { // 0-7 the edges clockwise from top left, 8 move
    XUngrabPointer(g_x, CurrentTime);
    root_message(_NET_WM_MOVERESIZE, rx, ry, dir, 1, 1);
}

static bool window_prop(Window w, Atom prop, Atom type, unsigned char **data, unsigned long *n) {
    Atom got;
    int fmt;
    unsigned long left;
    *data = NULL;
    *n = 0;
    return XGetWindowProperty(g_x, w, prop, 0, 1 << 22, False, type, &got, &fmt, n, &left, data) == Success && *data;
}

static void read_state(void) {
    unsigned char *d;
    unsigned long n;
    int v = 0, h = 0, f = 0, hidden = 0;
    if (window_prop(g_win, _NET_WM_STATE, XA_ATOM, &d, &n)) {
        for (unsigned long i = 0; i < n; i++) {
            Atom a = ((Atom *)(void *)d)[i];
            v |= a == _NET_WM_STATE_MAXIMIZED_VERT;
            h |= a == _NET_WM_STATE_MAXIMIZED_HORZ;
            f |= a == _NET_WM_STATE_FULLSCREEN;
            hidden |= a == _NET_WM_STATE_HIDDEN;
        }
        XFree(d);
    }
    g_maximized = v && h;
    g_fullscreen = f;
    plat_set_shown(!hidden);
    g_framed = false;
    if (window_prop(g_win, _NET_FRAME_EXTENTS, XA_CARDINAL, &d, &n)) {
        g_framed = n >= 4 && ((long *)(void *)d)[2] > 8; // a title bar we asked not to have
        XFree(d);
    }
    diri_os_request_render();
}

// ── Clipboard ────────────────────────────────────────────────────────────────

static char *g_clip;
static int32_t g_clip_len;
static uint8_t *g_clip_png; // a picture instead of text, and the file it is
static int32_t g_clip_png_len;
static char *g_clip_file, *g_clip_uri;

static uint64_t g_clip_revision;

uint64_t win_clip_revision(void) {
    return XGetSelectionOwner(g_x, CLIPBOARD) == g_win ? g_clip_revision : 0;
}

static void clip_clear(void) {
    free(g_clip);
    free(g_clip_png);
    free(g_clip_file);
    free(g_clip_uri);
    g_clip = g_clip_file = g_clip_uri = NULL;
    g_clip_png = NULL;
    g_clip_len = g_clip_png_len = 0;
}

static void clip_own(void) {
    g_clip_revision++;
    XSetSelectionOwner(g_x, CLIPBOARD, g_win, g_time ? g_time : CurrentTime);
    XFlush(g_x);
}

void win_clip_set(const char *s, int32_t len) {
    clip_clear();
    g_clip = malloc((size_t)len + 1);
    memcpy(g_clip, s, (size_t)len);
    g_clip[len] = 0;
    g_clip_len = len;
    clip_own();
}

void win_clip_picture(uint8_t *png, int32_t len, const char *path) {
    clip_clear();
    g_clip_png = png;
    g_clip_png_len = len;
    clip_own();
    if (!path) return;
    g_clip_file = strdup(path);
    g_clip_uri = malloc(strlen(path) * 3 + 16);
    char *o = g_clip_uri + sprintf(g_clip_uri, "file://");
    for (const unsigned char *p = (const unsigned char *)path; *p; p++) {
        if (isalnum(*p) && *p < 128) *o++ = (char)*p;
        else if (strchr("/-_.~", *p)) *o++ = (char)*p;
        else o += sprintf(o, "%%%02X", *p);
    }
    strcpy(o, "\r\n");
}

// What we hold of the kind asked for.
static const void *clip_as(Atom target, int32_t *len) {
    if (g_clip && (target == UTF8_STRING || target == XA_STRING)) { *len = g_clip_len; return g_clip; }
    if (g_clip_png && target == IMAGE_PNG) { *len = g_clip_png_len; return g_clip_png; }
    if (g_clip_uri && target == URI_LIST) { *len = (int32_t)strlen(g_clip_uri); return g_clip_uri; }
    return NULL;
}

static void selection_answer(XSelectionRequestEvent *r) {
    XEvent e = {0};
    e.xselection = (XSelectionEvent){.type = SelectionNotify, .requestor = r->requestor, .selection = r->selection, .target = r->target, .time = r->time};
    Atom prop = r->property ? r->property : r->target;
    if (r->selection == CLIPBOARD && (g_clip || g_clip_png)) {
        int32_t len = 0, step = (int32_t)XMaxRequestSize(g_x) * 4 - 256;
        const unsigned char *d = clip_as(r->target, &len);
        if (r->target == TARGETS) {
            Atom text[3] = {TARGETS, UTF8_STRING, XA_STRING}, picture[3] = {TARGETS, IMAGE_PNG, URI_LIST};
            XChangeProperty(g_x, r->requestor, prop, XA_ATOM, 32, PropModeReplace, (unsigned char *)(g_clip ? text : picture), g_clip || g_clip_uri ? 3 : 2);
            e.xselection.property = prop;
        } else if (d) { // in pieces when it is too long for one request
            XChangeProperty(g_x, r->requestor, prop, r->target, 8, PropModeReplace, d, len < step ? len : step);
            for (int32_t at = step; at < len; at += step)
                XChangeProperty(g_x, r->requestor, prop, r->target, 8, PropModeAppend, d + at, len - at < step ? len - at : step);
            e.xselection.property = prop;
        }
    }
    XSendEvent(g_x, r->requestor, False, 0, &e);
    XFlush(g_x);
}

static Bool is_selection(Display *d, XEvent *e, XPointer arg) {
    (void)d;
    return (e->type == SelectionNotify && e->xselection.requestor == g_win) || (arg && e->type == PropertyNotify && e->xproperty.window == g_win && e->xproperty.atom == DIRI_SELECTION && e->xproperty.state == PropertyNewValue);
}

static bool wait_selection(XEvent *e, bool props, double ms) {
    double end = plat_now_ms() + ms;
    while (!XCheckIfEvent(g_x, e, is_selection, props ? (XPointer)1 : NULL)) {
        double left = end - plat_now_ms();
        if (left <= 0) return false;
        struct pollfd p = {ConnectionNumber(g_x), POLLIN, 0};
        poll(&p, 1, left < 10 ? (int)left + 1 : 10);
    }
    return true;
}

static uint8_t *selection_get(Atom sel, Atom target, int32_t *len) {
    *len = 0;
    XEvent e;
    while (XCheckIfEvent(g_x, &e, is_selection, (XPointer)1)) {}
    XDeleteProperty(g_x, g_win, DIRI_SELECTION);
    XConvertSelection(g_x, sel, target, DIRI_SELECTION, g_win, g_time ? g_time : CurrentTime);
    do { if (!wait_selection(&e, false, 600)) return NULL; } while (e.type != SelectionNotify);
    if (!e.xselection.property) return NULL;
    Atom type;
    int fmt;
    unsigned long n, left;
    unsigned char *d = NULL;
    XGetWindowProperty(g_x, g_win, DIRI_SELECTION, 0, 1 << 26, True, AnyPropertyType, &type, &fmt, &n, &left, &d);
    if (type != INCR) {
        uint8_t *out = d && fmt == 8 ? malloc(n + 1) : NULL;
        if (out) { memcpy(out, d, n); out[n] = 0; *len = (int32_t)n; }
        if (d) XFree(d);
        return out;
    }
    if (d) XFree(d);
    uint8_t *out = NULL;
    size_t total = 0;
    XFlush(g_x);
    while (wait_selection(&e, true, 2000)) {
        if (e.type != PropertyNotify) continue;
        d = NULL;
        XGetWindowProperty(g_x, g_win, DIRI_SELECTION, 0, 1 << 26, True, AnyPropertyType, &type, &fmt, &n, &left, &d);
        XFlush(g_x);
        if (n == 0) { if (d) XFree(d); break; }
        out = realloc(out, total + n + 1);
        memcpy(out + total, d, n);
        total += n;
        out[total] = 0;
        XFree(d);
    }
    *len = (int32_t)total;
    return out;
}

char *win_clip_get(int32_t *len) {
    *len = 0;
    if (XGetSelectionOwner(g_x, CLIPBOARD) == g_win) {
        *len = g_clip_len;
        return g_clip ? strdup(g_clip) : NULL;
    }
    char *s = (char *)selection_get(CLIPBOARD, UTF8_STRING, len);
    return s ? s : (char *)selection_get(CLIPBOARD, XA_STRING, len);
}

uint8_t *win_clip_image(int32_t *len, const char **ext) {
    *ext = "png";
    if (XGetSelectionOwner(g_x, CLIPBOARD) == g_win) {
        uint8_t *own = g_clip_png ? malloc((size_t)g_clip_png_len) : NULL;
        if (own) memcpy(own, g_clip_png, (size_t)g_clip_png_len);
        *len = own ? g_clip_png_len : 0;
        return own;
    }
    uint8_t *d = selection_get(CLIPBOARD, IMAGE_PNG, len);
    if (d && *len > 8 && memcmp(d, "\x89PNG", 4) == 0) return d;
    free(d); // some programs answer with their text whatever they are asked for
    *ext = "jpg";
    d = selection_get(CLIPBOARD, IMAGE_JPEG, len);
    if (d && *len > 8 && memcmp(d, "\xff\xd8\xff", 3) == 0) return d;
    free(d);
    *len = 0;
    return NULL;
}

// file:///a%20b lines to paths, newline separated
static int32_t uris_to_paths(const char *s, char *out, int32_t cap) {
    int32_t n = 0;
    while (*s) {
        const char *end = s + strcspn(s, "\r\n");
        if (strncmp(s, "file://", 7) == 0) {
            const char *p = strchr(s + 7, '/');
            if (p && p < end) {
                if (n && n < cap - 1) out[n++] = '\n';
                for (; p < end && n < cap - 1; p++) {
                    unsigned v;
                    if (*p == '%' && end - p > 2 && sscanf(p + 1, "%2x", &v) == 1) { out[n++] = (char)v; p += 2; }
                    else out[n++] = *p;
                }
            }
        }
        s = end + strspn(end, "\r\n");
    }
    out[n] = 0;
    return n;
}

int32_t win_clip_files(char *out, int32_t cap) {
    if (XGetSelectionOwner(g_x, CLIPBOARD) == g_win) return g_clip_file && access(g_clip_file, R_OK) == 0 ? (int32_t)snprintf(out, (size_t)cap, "%s", g_clip_file) : 0;
    int32_t len;
    char *s = (char *)selection_get(CLIPBOARD, URI_LIST, &len);
    int32_t n = s ? uris_to_paths(s, out, cap) : 0;
    free(s);
    return n;
}

// ── Files dropped on the window ──────────────────────────────────────────────

static Window g_drop_src;
static bool g_drop_files, g_drop_wait;
static float g_drop_x, g_drop_y;

static void drop_reply(Atom type, long a, long b, long c, long d) {
    XEvent e = {0};
    e.xclient.type = ClientMessage;
    e.xclient.window = g_drop_src;
    e.xclient.message_type = type;
    e.xclient.format = 32;
    long v[5] = {(long)g_win, a, b, c, d};
    memcpy(e.xclient.data.l, v, sizeof v);
    XSendEvent(g_x, g_drop_src, False, 0, &e);
    XFlush(g_x);
}

static void drop_message(XClientMessageEvent *m) {
    if (m->message_type == XdndEnter) {
        g_drop_src = (Window)m->data.l[0];
        g_drop_files = false;
        if (m->data.l[1] & 1) {
            unsigned char *d;
            unsigned long n;
            if (window_prop(g_drop_src, XdndTypeList, XA_ATOM, &d, &n)) {
                for (unsigned long i = 0; i < n; i++) g_drop_files |= ((Atom *)(void *)d)[i] == URI_LIST;
                XFree(d);
            }
        } else {
            for (int i = 2; i < 5; i++) g_drop_files |= (Atom)m->data.l[i] == URI_LIST;
        }
    } else if (m->message_type == XdndPosition) {
        Window child;
        int x, y;
        XTranslateCoordinates(g_x, DefaultRootWindow(g_x), g_win, (int)(m->data.l[2] >> 16), (int)(m->data.l[2] & 0xFFFF), &x, &y, &child);
        g_drop_x = (float)x / diri_os_pixel_scale();
        g_drop_y = (float)y / diri_os_pixel_scale();
        if (g_drop_files) {
            DiriEvent *e = plat_event(DIRI_EV_DRAG_UPDATE);
            e->x = g_drop_x;
            e->y = g_drop_y;
            e->key = 1; // how many comes with the drop
        }
        drop_reply(XdndStatus, g_drop_files ? 1 : 0, 0, 0, g_drop_files ? (long)XdndActionCopy : 0);
    } else if (m->message_type == XdndLeave) {
        if (g_drop_files) plat_event(DIRI_EV_DRAG_LEAVE);
    } else if (m->message_type == XdndDrop) {
        if (!g_drop_files) { drop_reply(XdndFinished, 0, 0, 0, 0); return; }
        g_drop_wait = true;
        XConvertSelection(g_x, XdndSelection, URI_LIST, DIRI_DROP, g_win, (Time)m->data.l[2]);
    }
}

static void drop_data(void) {
    g_drop_wait = false;
    unsigned char *d;
    unsigned long n;
    int32_t count = 0;
    if (window_prop(g_win, DIRI_DROP, AnyPropertyType, &d, &n)) {
        char *paths = malloc(n + 1);
        uris_to_paths((char *)d, paths, (int32_t)n + 1);
        XFree(d);
        char **list = calloc(256, sizeof(char *));
        for (char *save = NULL, *p = strtok_r(paths, "\n", &save); p && count < 256; p = strtok_r(NULL, "\n", &save)) list[count++] = strdup(p);
        free(paths);
        plat_drop_paths(list, count);
    }
    XDeleteProperty(g_x, g_win, DIRI_DROP);
    drop_reply(XdndFinished, count > 0, (long)XdndActionCopy, 0, 0);
    DiriEvent *e = plat_event(count ? DIRI_EV_DROP_FILES : DIRI_EV_DRAG_LEAVE);
    e->x = g_drop_x;
    e->y = g_drop_y;
    e->key = count;
}

// ── Other programs: files to pick, links, notices ────────────────────────────

static void detach(char *const argv[]) {
    pid_t pid = fork();
    if (pid == 0) {
        if (fork() != 0) _exit(0);
        setsid();
        int null = open("/dev/null", O_RDWR);
        dup2(null, 0); dup2(null, 1); dup2(null, 2);
        execvp(argv[0], argv);
        _exit(127);
    }
    if (pid > 0) waitpid(pid, NULL, 0);
}

void win_open_url(const char *url) { char *argv[] = {"xdg-open", (char *)url, NULL}; detach(argv); }

int32_t win_pick(bool folder, char *out, int32_t cap) {
    char *zenity[] = {"zenity", "--file-selection", "--separator=\n", folder ? "--directory" : "--multiple", NULL};
    char *kdialog_dir[] = {"kdialog", "--getexistingdirectory", NULL};
    char *kdialog[] = {"kdialog", "--getopenfilename", "--multiple", "--separate-output", NULL};
    const char *d = getenv("XDG_CURRENT_DESKTOP");
    bool kde = d && strstr(d, "KDE");
    int32_t n = -1;
    for (int i = 0; i < 2 && n < 0; i++) {
        char **argv = (i == 0) == kde ? (folder ? kdialog_dir : kdialog) : zenity;
        double t0 = plat_now_ms();
        plat_crash_loop(true); // the person is choosing: not a hang
        n = run_read(argv, out, cap, -1);
        plat_crash_loop(false);
        if (n < 0 && plat_now_ms() - t0 > 400) return 0; // cancelled, not missing
    }
    while (n > 0 && out[n - 1] == '\n') out[--n] = 0;
    return n < 0 ? 0 : n;
}

typedef struct { char title[256], body[1024], thread[64]; } Notice;

static void notice_clicked(void *arg) {
    Notice *t = arg;
    if (t->thread[0]) {
        DiriEvent *e = plat_event(DIRI_EV_NOTIFY_OPEN);
        e->text_len = (int32_t)snprintf(e->text, sizeof e->text, "%s", t->thread);
    }
    XMapRaised(g_x, g_win);
    root_message(XInternAtom(g_x, "_NET_ACTIVE_WINDOW", False), 1, (long)g_time, 0, 0, 0);
    free(t);
}
static void nothing(void *ctx) { (void)ctx; }

static PLAT_THREAD_FN notice_main(void *arg) {
    Notice *t = arg;
    char out[64];
    char *argv[] = {"notify-send", "--app-name=Diri", "--action=default=Open", t->title, t->body, NULL};
    int32_t n = run_read(argv, out, sizeof out, 10 * 60 * 1000); // ends when it is clicked or closed
    if (n > 0 && strncmp(out, "default", 7) == 0) { diri_os_dispatch_async_bg(nothing, notice_clicked, t); return PLAT_THREAD_END; }
    if (n < 0) { // a notify-send without actions
        char *plain[] = {"notify-send", "--app-name=Diri", t->title, t->body, NULL};
        run_read(plain, out, sizeof out, 5000);
    }
    free(t);
    return PLAT_THREAD_END;
}

void win_notify(const char *title, const char *body, const char *thread_id) {
    Notice *t = calloc(1, sizeof *t);
    snprintf(t->title, sizeof t->title, "%s", title ? title : "");
    snprintf(t->body, sizeof t->body, "%s", body ? body : "");
    snprintf(t->thread, sizeof t->thread, "%s", thread_id ? thread_id : "");
    if (!plat_thread(notice_main, t)) free(t);
}

// ── Keys ─────────────────────────────────────────────────────────────────────

static int32_t key_from_sym(KeySym s) {
    if (s >= XK_a && s <= XK_z) {
        static const int8_t t[26] = {['a' - 'a'] = DIRI_KEY_A, ['b' - 'a'] = DIRI_KEY_B, ['c' - 'a'] = DIRI_KEY_C, ['d' - 'a'] = DIRI_KEY_D, ['f' - 'a'] = DIRI_KEY_F, ['g' - 'a'] = DIRI_KEY_G, ['j' - 'a'] = DIRI_KEY_J,
            ['k' - 'a'] = DIRI_KEY_K, ['l' - 'a'] = DIRI_KEY_L, ['n' - 'a'] = DIRI_KEY_N, ['p' - 'a'] = DIRI_KEY_P, ['r' - 'a'] = DIRI_KEY_R, ['s' - 'a'] = DIRI_KEY_S, ['t' - 'a'] = DIRI_KEY_T,
            ['v' - 'a'] = DIRI_KEY_V, ['w' - 'a'] = DIRI_KEY_W, ['x' - 'a'] = DIRI_KEY_X, ['z' - 'a'] = DIRI_KEY_Z};
        return t[s - XK_a];
    }
    if (s >= XK_1 && s <= XK_9) return DIRI_KEY_1 + (int32_t)(s - XK_1);
    switch (s) {
    case XK_0: return DIRI_KEY_0;
    case XK_Escape: return DIRI_KEY_ESCAPE;
    case XK_Return: case XK_KP_Enter: return DIRI_KEY_ENTER;
    case XK_Tab: case XK_ISO_Left_Tab: return DIRI_KEY_TAB;
    case XK_BackSpace: return DIRI_KEY_BACKSPACE;
    case XK_Delete: case XK_KP_Delete: return DIRI_KEY_DELETE;
    case XK_Left: case XK_KP_Left: return DIRI_KEY_LEFT;
    case XK_Right: case XK_KP_Right: return DIRI_KEY_RIGHT;
    case XK_Up: case XK_KP_Up: return DIRI_KEY_UP;
    case XK_Down: case XK_KP_Down: return DIRI_KEY_DOWN;
    case XK_Home: case XK_KP_Home: return DIRI_KEY_HOME;
    case XK_End: case XK_KP_End: return DIRI_KEY_END;
    case XK_Page_Up: case XK_KP_Page_Up: return DIRI_KEY_PAGE_UP;
    case XK_Page_Down: case XK_KP_Page_Down: return DIRI_KEY_PAGE_DOWN;
    case XK_space: return DIRI_KEY_SPACE;
    case XK_comma: return DIRI_KEY_COMMA;
    case XK_period: return DIRI_KEY_PERIOD;
    case XK_slash: return DIRI_KEY_SLASH;
    case XK_backslash: return DIRI_KEY_BACKSLASH;
    case XK_bracketleft: return DIRI_KEY_LBRACKET;
    case XK_bracketright: return DIRI_KEY_RBRACKET;
    case XK_equal: case XK_plus: case XK_KP_Add: return DIRI_KEY_EQUAL;
    case XK_minus: case XK_KP_Subtract: return DIRI_KEY_MINUS;
    default: return DIRI_KEY_UNKNOWN;
    }
}

static bool is_control_key(int32_t k) {
    return (k >= DIRI_KEY_ESCAPE && k <= DIRI_KEY_END) || k == DIRI_KEY_PAGE_UP || k == DIRI_KEY_PAGE_DOWN;
}

static uint32_t mods_from_state(unsigned s) {
    return (s & ShiftMask ? 1u : 0) | (s & ControlMask ? 2u : 0) | (s & Mod1Mask ? 4u : 0);
}

// Keys down now, by keycode. Auto-repeat is detectable (XkbSetDetectableAutoRepeat), so a repeat is a
// KeyPress for a key that is already down.
static bool g_key_down[256];
static bool g_shortcut_down[256]; // went down with Ctrl: only these send their release

static int32_t key_of(XKeyEvent *k) {
    KeySym sym = XkbKeycodeToKeysym(g_x, (KeyCode)k->keycode, 0, 0);
    return key_from_sym(sym);
}

static void key_release(XKeyEvent *k) {
    g_key_down[k->keycode & 0xFF] = false;
    KeySym rel_sym = XkbKeycodeToKeysym(g_x, (KeyCode)k->keycode, 0, 0);
    if (rel_sym == XK_Control_L || rel_sym == XK_Control_R) {
        DiriEvent *e = plat_event(DIRI_EV_KEY_UP);
        e->key = DIRI_KEY_UNKNOWN;
        e->mods = mods_from_state(k->state) & ~2u;
        e->phase = DIRI_KEY_PHASE_MOD_RELEASE;
    }
    if (!g_shortcut_down[k->keycode & 0xFF]) return;
    g_shortcut_down[k->keycode & 0xFF] = false;
    DiriEvent *e = plat_event(DIRI_EV_KEY_UP);
    e->key = key_of(k);
    e->mods = mods_from_state(k->state);
}

static void key_press(XKeyEvent *k) {
    int32_t phase = DIRI_KEY_PHASE_HELD | (g_key_down[k->keycode & 0xFF] ? DIRI_KEY_PHASE_REPEAT : 0);
    g_key_down[k->keycode & 0xFF] = true;
    char buf[512];
    KeySym sym = 0;
    Status st = 0;
    int n = g_ic ? Xutf8LookupString(g_ic, k, buf, sizeof buf - 1, &sym, &st) : XLookupString(k, buf, sizeof buf - 1, &sym, NULL);
    if (n < 0 || st == XBufferOverflow) n = 0;
    buf[n] = 0;
    uint32_t mods = mods_from_state(k->state);
    KeySym plain = XkbKeycodeToKeysym(g_x, (KeyCode)k->keycode, 0, 0);
    for (int g = 1; g < 4 && plain >= 0x100 && plain < 0xFD00; g++) { // a shortcut's letter on a layout without one
        KeySym s = XkbKeycodeToKeysym(g_x, (KeyCode)k->keycode, g, 0);
        if (s && s < 0x100) { plain = s; break; }
    }
    int32_t key = key_from_sym(is_control_key(key_from_sym(sym)) ? sym : plain);
    if (is_control_key(key) || (mods & 2)) {
        DiriEvent *e = plat_event(DIRI_EV_KEY_DOWN);
        e->key = key;
        e->mods = mods;
        e->phase = phase;
        if (mods & 2) g_shortcut_down[k->keycode & 0xFF] = true;
        if (plain >= 0x20 && plain < 0x7F) { e->text[0] = (char)plain; e->text_len = 1; }
        return;
    }
    if (n > 0 && (uint8_t)buf[0] >= 0x20 && buf[0] != 0x7F) {
        if (mods & 4) { // Alt with a letter: the terminal wants the key, not its text
            DiriEvent *e = plat_event(DIRI_EV_KEY_DOWN);
            e->key = key;
            e->mods = mods;
            if (plain >= 0x20 && plain < 0x7F) { e->text[0] = (char)plain; e->text_len = 1; }
            return;
        }
        g_text_repeat = (phase & DIRI_KEY_PHASE_REPEAT) != 0;
        plat_text_event(buf, n);
        g_text_repeat = false;
    }
}

// What an input method shows while a word is being composed.
static char g_pre[256];
static int32_t pre_at(int32_t chars) { int32_t i = 0; while (chars > 0 && g_pre[i]) { i++; while (((uint8_t)g_pre[i] & 0xC0) == 0x80) i++; chars--; } return i; }
static void pre_tell(void) {
    DiriEvent *e = plat_event(DIRI_EV_IME_MARKED);
    int32_t n = (int32_t)strlen(g_pre);
    if (n > 63) { n = 63; while (n && ((uint8_t)g_pre[n] & 0xC0) == 0x80) n--; }
    memset(e->text, 0, sizeof e->text);
    memcpy(e->text, g_pre, (size_t)n);
    e->text_len = n;
}
static int pre_start(XIC ic, XPointer a, XPointer b) { (void)ic; (void)a; (void)b; g_pre[0] = 0; return -1; }
static void pre_done(XIC ic, XPointer a, XPointer b) { (void)ic; (void)a; (void)b; g_pre[0] = 0; pre_tell(); }
static void pre_draw(XIC ic, XPointer a, XIMPreeditDrawCallbackStruct *d) {
    (void)ic; (void)a;
    const char *s = d->text ? d->text->string.multi_byte : "";
    if (!s) return; // only the style changed
    int32_t from = pre_at(d->chg_first), to = pre_at(d->chg_first + d->chg_length);
    char next[256];
    snprintf(next, sizeof next, "%.*s%s%s", from, g_pre, s, g_pre + to);
    memcpy(g_pre, next, sizeof g_pre);
    pre_tell();
}
static void pre_caret(XIC ic, XPointer a, XPointer b) { (void)ic; (void)a; (void)b; }

static void input_method(void) {
    XSetLocaleModifiers("");
    g_im = XOpenIM(g_x, NULL, NULL, NULL);
    if (!g_im) { XSetLocaleModifiers("@im=none"); g_im = XOpenIM(g_x, NULL, NULL, NULL); }
    if (!g_im) return;
    XIMCallback start = {NULL, (XIMProc)(void *)pre_start}, done = {NULL, (XIMProc)pre_done}, draw = {NULL, (XIMProc)(void *)pre_draw}, caret = {NULL, (XIMProc)pre_caret};
    XPoint spot = {0, 0};
    XVaNestedList pre = XVaCreateNestedList(0, XNPreeditStartCallback, &start, XNPreeditDoneCallback, &done, XNPreeditDrawCallback, &draw, XNPreeditCaretCallback, &caret, XNSpotLocation, &spot, NULL);
    g_ic = XCreateIC(g_im, XNInputStyle, XIMPreeditCallbacks | XIMStatusNothing, XNClientWindow, g_win, XNFocusWindow, g_win, XNPreeditAttributes, pre, NULL);
    XFree(pre);
    if (!g_ic) g_ic = XCreateIC(g_im, XNInputStyle, XIMPreeditNothing | XIMStatusNothing, XNClientWindow, g_win, XNFocusWindow, g_win, NULL);
}

static void ime_spot(void) { // the candidates open under the caret
    static XPoint last;
    const float *r = plat_ime_rect();
    float s = diri_os_pixel_scale();
    XPoint p = {(short)(r[0] * s), (short)((r[1] + r[3]) * s)};
    if (!g_ic || (p.x == last.x && p.y == last.y)) return;
    last = p;
    XVaNestedList a = XVaCreateNestedList(0, XNSpotLocation, &p, NULL);
    XSetICValues(g_ic, XNPreeditAttributes, a, NULL);
    XFree(a);
}

// ── The window's loop ────────────────────────────────────────────────────────

static int edge_at(int x, int y) { // -1, or a _NET_WM_MOVERESIZE direction
    if (g_maximized || g_fullscreen || g_framed) return -1;
    int b = (int)lroundf(5 * g_device_scale), c = b * 3;
    bool l = x < b, r = x >= g_pw - b, t = y < b, bt = y >= g_ph - b;
    if (!l && !r && !t && !bt) return -1;
    l = x < c; r = x >= g_pw - c; t = y < c; bt = y >= g_ph - c;
    if (t && l) return 0;
    if (t && r) return 2;
    if (bt && r) return 4;
    if (bt && l) return 6;
    return t && y < b ? 1 : r && x >= g_pw - b ? 3 : bt && y >= g_ph - b ? 5 : 7;
}

static int g_edge = -1;
static void edge_cursor(int edge) {
    static const unsigned shapes[8] = {XC_top_left_corner, XC_top_side, XC_top_right_corner, XC_right_side, XC_bottom_right_corner, XC_bottom_side, XC_bottom_left_corner, XC_left_side};
    static Cursor c[8];
    if (edge == g_edge) return;
    g_edge = edge;
    if (edge < 0) { win_set_cursor(plat_cursor()); return; }
    if (!c[edge]) c[edge] = XCreateFontCursor(g_x, shapes[edge]);
    XDefineCursor(g_x, g_win, c[edge]);
}

static bool g_press_drag;
static int g_press_x, g_press_y;

static void mouse_event(int32_t kind, int x, int y, unsigned state, int32_t key) {
    DiriEvent *e = plat_event(kind);
    float s = diri_os_pixel_scale();
    e->x = (float)x / s;
    e->y = (float)y / s;
    e->mods = mods_from_state(state);
    e->key = key;
}

static void button_press(XButtonEvent *b) {
    float s = diri_os_pixel_scale(), x = (float)b->x / s, y = (float)b->y / s;
    if (b->button >= 4 && b->button <= 7) {
        DiriEvent *e = plat_event(DIRI_EV_SCROLL);
        float step = 28.0f / plat_zoom();
        e->x = x;
        e->y = y;
        if (b->button < 6 && (b->state & ShiftMask)) e->dx += b->button == 4 ? step : -step;
        else if (b->button < 6) e->dy += b->button == 4 ? step : -step;
        else e->dx += b->button == 6 ? step : -step;
        e->mods = mods_from_state(b->state);
        e->key = 0;
        return;
    }
    int32_t cap = plat_caption_at(x, y);
    int edge = edge_at(b->x, b->y);
    if (b->button == 1 && edge >= 0 && !(cap && edge != 1 && edge != 2)) { move_resize(edge, b->x_root, b->y_root); return; }
    if (cap) {
        if (b->button == 1) plat_caption_state(cap, cap);
        return;
    }
    if (b->button == 3) { mouse_event(DIRI_EV_RIGHT_MOUSE_DOWN, b->x, b->y, b->state, 1); return; }
    if (b->button != 1) { g_press_x = b->x; g_press_y = b->y; return; }
    int32_t clicks = plat_click_count(x, y, 400, 5);
    mouse_event(DIRI_EV_MOUSE_DOWN, b->x, b->y, b->state, clicks);
    plat_take_drag();
    plat_render(g_pw, g_ph); // the app says in this frame whether the press was on its title bar
    g_press_x = b->x;
    g_press_y = b->y;
    g_press_drag = plat_take_drag();
    if (g_press_drag && clicks == 2) { g_press_drag = false; toggle_maximize(); }
}

static void button_release(XButtonEvent *b) {
    float s = diri_os_pixel_scale();
    if (b->button == 1) {
        int32_t was = plat_caption_pressed(), at = plat_caption_at((float)b->x / s, (float)b->y / s);
        plat_caption_state(at, 0);
        if (was) {
            if (was == at && was == 1) XIconifyWindow(g_x, g_win, g_screen);
            if (was == at && was == 2) toggle_maximize();
            if (was == at && was == 3) g_quit = true;
            return;
        }
        g_press_drag = false;
        mouse_event(DIRI_EV_MOUSE_UP, b->x, b->y, b->state, 0);
    } else if (b->button == 2 && fabsf((float)(b->x - g_press_x)) <= 6 * s && fabsf((float)(b->y - g_press_y)) <= 6 * s) {
        mouse_event(DIRI_EV_MIDDLE_CLICK, b->x, b->y, b->state, 1);
    }
}

static void motion(XMotionEvent *m) {
    if (g_press_drag && (abs(m->x - g_press_x) > 3 || abs(m->y - g_press_y) > 3)) {
        g_press_drag = false;
        move_resize(8, m->x_root, m->y_root);
        mouse_event(DIRI_EV_MOUSE_UP, m->x, m->y, m->state, 0); // the window manager has the rest of this press
        return;
    }
    float s = diri_os_pixel_scale();
    if (!(m->state & Button1Mask)) edge_cursor(edge_at(m->x, m->y));
    int32_t cap = plat_caption_at((float)m->x / s, (float)m->y / s);
    plat_caption_state(cap, -1);
    if (cap && g_edge < 0) win_set_cursor(0);
    mouse_event(DIRI_EV_MOUSE_MOVE, m->x, m->y, m->state, 0);
}

// X stamps input with the server's monotonic clock in milliseconds, 32 bits of it: the clock
// plat_now_ms reads when the server runs here. A server elsewhere has its own: the event is now then.
static double event_s(Time t) {
    double now = plat_now_ms();
    uint32_t age = (uint32_t)(uint64_t)now - (uint32_t)t;
    return t != CurrentTime && age < 10000 ? (now - age) / 1000.0 : now / 1000.0;
}

static double time_of(const XEvent *e) {
    switch (e->type) {
    case KeyPress: case KeyRelease: return event_s(e->xkey.time);
    case ButtonPress: case ButtonRelease: return event_s(e->xbutton.time);
    case MotionNotify: return event_s(e->xmotion.time);
    case LeaveNotify: return event_s(e->xcrossing.time);
    }
    return 0;
}

static void handle(XEvent *e) {
    switch (e->type) {
    case Expose: diri_os_request_render(); break;
    case ConfigureNotify: {
        if (e->xconfigure.width != g_pw || e->xconfigure.height != g_ph) {
            g_pw = e->xconfigure.width;
            g_ph = e->xconfigure.height;
            plat_event(DIRI_EV_RESIZE);
        }
        Window child;
        XTranslateCoordinates(g_x, g_win, DefaultRootWindow(g_x), 0, 0, &g_wx, &g_wy, &child);
        break;
    }
    case MapNotify: g_mapped = true; plat_set_shown(true); break;
    case UnmapNotify: g_mapped = false; plat_set_shown(false); break;
    case VisibilityNotify: if (g_mapped) plat_set_shown(e->xvisibility.state != VisibilityFullyObscured); break;
    case FocusIn:
        if (e->xfocus.mode == NotifyGrab || e->xfocus.mode == NotifyUngrab) break;
        g_focused = true;
        if (g_ic) XSetICFocus(g_ic);
        plat_set_key(true);
        diri_os_dispatch_async_low(dark_bg, dark_done, NULL); // it may have gone dark while we were away
        break;
    case FocusOut:
        if (e->xfocus.mode == NotifyGrab || e->xfocus.mode == NotifyUngrab) break;
        g_focused = false;
        if (g_ic) XUnsetICFocus(g_ic);
        plat_set_key(false);
        memset(g_key_down, 0, sizeof g_key_down); // their releases go to another window
        memset(g_shortcut_down, 0, sizeof g_shortcut_down);
        break;
    case PropertyNotify:
        if (e->xproperty.atom == _NET_WM_STATE || e->xproperty.atom == _NET_FRAME_EXTENTS) read_state();
        break;
    case KeyPress: g_time = e->xkey.time; key_press(&e->xkey); break;
    case KeyRelease: key_release(&e->xkey); break;
    case ButtonPress: g_time = e->xbutton.time; button_press(&e->xbutton); break;
    case ButtonRelease: button_release(&e->xbutton); break;
    case MotionNotify: motion(&e->xmotion); break;
    case LeaveNotify:
        if (e->xcrossing.mode != NotifyNormal) break;
        plat_caption_state(0, -1);
        if (!(e->xcrossing.state & Button1Mask)) mouse_event(DIRI_EV_MOUSE_MOVE, -1000, -1000, 0, 0);
        break;
    case SelectionRequest: selection_answer(&e->xselectionrequest); break;
    case SelectionClear: if (e->xselectionclear.selection == CLIPBOARD) clip_clear(); break;
    case SelectionNotify: if (g_drop_wait && e->xselection.selection == XdndSelection) drop_data(); break;
    case MappingNotify: XRefreshKeyboardMapping(&e->xmapping); break;
    case ClientMessage:
        if (e->xclient.message_type == WM_PROTOCOLS && (Atom)e->xclient.data.l[0] == WM_DELETE_WINDOW) g_quit = true;
        else drop_message(&e->xclient);
        break;
    }
}

void plat_quit(void) { g_quit = true; }

static void save_frame(void) {
    static DiriScreenRect normal;
    if (!g_maximized && !g_fullscreen) normal = (DiriScreenRect){(float)g_wx / g_device_scale, (float)g_wy / g_device_scale, (float)g_pw / g_device_scale, (float)g_ph / g_device_scale};
    if (normal.w > 0) plat_save_frame(normal, g_maximized, g_fullscreen);
}

void win_run(const char *title, int32_t w, int32_t h) {
#define X(n) n = XInternAtom(g_x, #n, False);
    ATOMS(X)
#undef X
    URI_LIST = XInternAtom(g_x, "text/uri-list", False);
    IMAGE_PNG = XInternAtom(g_x, "image/png", False);
    IMAGE_JPEG = XInternAtom(g_x, "image/jpeg", False);
    XSetErrorHandler(x_error);
    read_desktop(g_desk);
    int32_t pair[2];
    if (plat_wake_pair(pair)) { g_wake_fd[0] = pair[0]; g_wake_fd[1] = pair[1]; }

    g_device_scale = display_scale();
    plat_set_scale(g_device_scale);
    Window root = RootWindow(g_x, g_screen);
    DiriScreenRect screen = {0, 0, (float)DisplayWidth(g_x, g_screen) / g_device_scale, (float)DisplayHeight(g_x, g_screen) / g_device_scale}, f = {-1, -1, (float)w, (float)h};
    bool zoomed = false, full = false, placed = plat_load_frame(&f, &zoomed, &full);
    if (!placed) { f.x = (screen.w - f.w) / 2; f.y = (screen.h - f.h) / 2; }
    f = diri_clamp_window_frame(f, &screen, 1, 640, 420);
    g_pw = (int32_t)lroundf(f.w * g_device_scale);
    g_ph = (int32_t)lroundf(f.h * g_device_scale);
    g_wx = (int32_t)lroundf(f.x * g_device_scale);
    g_wy = (int32_t)lroundf(f.y * g_device_scale);

    XVisualInfo want = {.visualid = (VisualID)plat_gl_visual()}, *vi;
    int n = 0;
    vi = XGetVisualInfo(g_x, VisualIDMask, &want, &n);
    Visual *visual = n ? vi->visual : DefaultVisual(g_x, g_screen);
    int depth = n ? vi->depth : DefaultDepth(g_x, g_screen);
    XSetWindowAttributes a = {
        .colormap = XCreateColormap(g_x, root, visual, AllocNone), .background_pixmap = None, .border_pixel = 0, .bit_gravity = NorthWestGravity,
        .event_mask = ExposureMask | StructureNotifyMask | VisibilityChangeMask | FocusChangeMask | PropertyChangeMask | KeyPressMask | KeyReleaseMask | ButtonPressMask | ButtonReleaseMask | PointerMotionMask | LeaveWindowMask,
    };
    g_win = XCreateWindow(g_x, root, g_wx, g_wy, (unsigned)g_pw, (unsigned)g_ph, 0, depth, InputOutput, visual, CWColormap | CWBackPixmap | CWBorderPixel | CWBitGravity | CWEventMask, &a);
    if (vi) XFree(vi);

    XStoreName(g_x, g_win, title);
    XChangeProperty(g_x, g_win, _NET_WM_NAME, UTF8_STRING, 8, PropModeReplace, (const unsigned char *)title, (int)strlen(title));
    XClassHint cls = {"diri-odin", "diri-odin"};
    XSetClassHint(g_x, g_win, &cls);
    long pid = getpid(), motif[5] = {2, 0, 0, 0, 0}, dnd = 5; // MWM_HINTS_DECORATIONS, none
    XChangeProperty(g_x, g_win, _NET_WM_PID, XA_CARDINAL, 32, PropModeReplace, (unsigned char *)&pid, 1);
    XChangeProperty(g_x, g_win, _MOTIF_WM_HINTS, _MOTIF_WM_HINTS, 32, PropModeReplace, (unsigned char *)motif, 5);
    XChangeProperty(g_x, g_win, XdndAware, XA_ATOM, 32, PropModeReplace, (unsigned char *)&dnd, 1);
    XChangeProperty(g_x, g_win, _NET_WM_WINDOW_TYPE, XA_ATOM, 32, PropModeReplace, (unsigned char *)&_NET_WM_WINDOW_TYPE_NORMAL, 1);
    if (zoomed || full) {
        Atom st[2] = {full ? _NET_WM_STATE_FULLSCREEN : _NET_WM_STATE_MAXIMIZED_VERT, _NET_WM_STATE_MAXIMIZED_HORZ};
        XChangeProperty(g_x, g_win, _NET_WM_STATE, XA_ATOM, 32, PropModeReplace, (unsigned char *)st, full ? 1 : 2);
    }
    XSizeHints size = {.flags = PMinSize | (placed ? USPosition | USSize : PSize), .min_width = (int)(640 * g_device_scale), .min_height = (int)(420 * g_device_scale), .x = g_wx, .y = g_wy, .width = g_pw, .height = g_ph};
    XSetWMNormalHints(g_x, g_win, &size);
    XSetWMProtocols(g_x, g_win, &WM_DELETE_WINDOW, 1);
    XkbSetDetectableAutoRepeat(g_x, True, NULL);
    win_set_cursor(0);
    input_method();
    if (!gfx_attach(&g_win)) { fprintf(stderr, "diri: can't draw in the window\n"); exit(1); }
    plat_crash_loop(false); // from here on it is watched
    // The first frame's work (layout, glyphs, textures) is done before the window is up: the Expose that
    // mapping brings draws it again from what is ready. Mapped first, it showed empty for that long.
    plat_render(g_pw, g_ph);
    XMapWindow(g_x, g_win);
    XFlush(g_x);

    double last = 0;
    DiriScreenRect seen = {0};
    double save_at = 0;
    while (!g_quit) {
        plat_crash_loop(false); // each turn is progress: while something moves, the loop never sleeps
        while (XPending(g_x)) {
            XEvent e;
            XNextEvent(g_x, &e);
            if (XFilterEvent(&e, None)) continue;
            g_plat_event_s = time_of(&e);
            handle(&e);
            g_plat_event_s = 0;
        }
        DiriScreenRect now_at = {(float)g_wx, (float)g_wy, (float)g_pw, (float)g_ph};
        if (memcmp(&now_at, &seen, sizeof seen) != 0) { seen = now_at; save_at = plat_now_ms() + 600; }
        double wait = 0;
        bool due = plat_tick(&wait);
        double now = plat_now_ms();
        if (due && now - last < g_gfx_min_frame_ms) { due = false; wait = g_gfx_min_frame_ms - (now - last); }
        if (due) {
            last = now;
            plat_render(g_pw, g_ph);
            ime_spot();
            continue;
        }
        if (save_at) {
            if (now >= save_at) { save_at = 0; save_frame(); }
            else if (wait < 0 || save_at - now < wait) wait = save_at - now;
        }
        if (XEventsQueued(g_x, QueuedAfterFlush) > 0) continue;
        struct pollfd p[2] = {{ConnectionNumber(g_x), POLLIN, 0}, {g_wake_fd[0], POLLIN, 0}};
        plat_crash_loop(true);
        poll(p, 2, wait < 0 ? -1 : (int)ceil(wait));
        plat_crash_loop(false);
        if (p[1].revents) { uint8_t drain[256]; while (read(g_wake_fd[0], drain, sizeof drain) > 0) {} }
    }
    save_frame();
    plat_will_quit();
    XDestroyWindow(g_x, g_win);
    XCloseDisplay(g_x);
    exit(0);
}
