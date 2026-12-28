// Standalone unit + live-IPC test suite for `shims/linux_cua_shim.c`:
//   - Unified `LinuxRoutes` compositor precedence (Umbriel, niri, Hyprland, Sway, KWin, GNOME, Wayland, X11)
//   - niri multi-output tiled window geometry parser (`outputs` + `workspaces` + `windows`) + CLI stubs
//   - Live AF_UNIX `UMBRIEL_SOCKET` IPC server E2E (list_windows, screenshot JPEG, click, move, scroll, key, type, drag, focus, close)
//   - KDE KWin Wayland (`kdotool` + `spectacle` / `ScreenShot2` route) + Hyprland + X11 zero-regression checks
//
// Run on macOS or Linux:
//   cc -O2 -Wall -Wextra -Werror -I../shims tests/linux_routes_test.c -o /tmp/linux_routes_test -lm -lpthread && /tmp/linux_routes_test

#if !__has_include(<stb_image_write.h>)
#define DIRI_ROUTES_ONLY
#endif
#include "../shims/linux_cua_shim.c"

#undef NDEBUG  // These fixture setup assertions must also run under zig cc -O2.
#include <assert.h>
#include <pthread.h>

static int g_pass = 0;
static int g_fail = 0;

#define CHECK(cond, msg) do { \
    if (cond) { g_pass++; } \
    else { g_fail++; fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, (msg)); } \
} while (0)

static void clear_desktop_env(void) {
    unsetenv("UMBRIEL_SOCKET");
    unsetenv("NIRI_SOCKET");
    unsetenv("HYPRLAND_INSTANCE_SIGNATURE");
    unsetenv("SWAYSOCK");
    unsetenv("KDE_FULL_SESSION");
    unsetenv("XDG_CURRENT_DESKTOP");
    unsetenv("DESKTOP_SESSION");
    unsetenv("WAYLAND_DISPLAY");
    unsetenv("DISPLAY");
    unsetenv("XDG_RUNTIME_DIR");
    g_wl_cache_count = 0;
}

static void write_stub_script(const char *dir, const char *name, const char *body) {
    char path[512];
    snprintf(path, sizeof(path), "%s/%s", dir, name);
    FILE *f = fopen(path, "w");
    assert(f != NULL);
    fputs("#!/bin/sh\n", f);
    fputs(body, f);
    fclose(f);
    assert(chmod(path, 0755) == 0);
}

static void rm_tree_shallow(const char *dir) {
    DIR *d = opendir(dir);
    if (!d) return;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
        char p[512];
        snprintf(p, sizeof(p), "%s/%s", dir, de->d_name);
        unlink(p);
    }
    closedir(d);
    rmdir(dir);
}

// ── Test 1: LinuxRoutes Precedence Matrix ────────────────────────────────────

static void test_linux_routes_precedence(const char *stub_dir, const char *sock_path) {
    char saved_path[4096] = {0};
    const char *orig_path = getenv("PATH");
    if (orig_path) copy_str(saved_path, (int32_t)sizeof(saved_path), orig_path);
    setenv("PATH", stub_dir, 1);

    LinuxRoutes r;

    // 1. Umbriel wins over everything when UMBRIEL_SOCKET exists on disk.
    clear_desktop_env();
    setenv("UMBRIEL_SOCKET", sock_path, 1);
    setenv("NIRI_SOCKET", "/tmp/niri.sock", 1);
    setenv("HYPRLAND_INSTANCE_SIGNATURE", "abc", 1);
    setenv("WAYLAND_DISPLAY", "wayland-0", 1);
    setenv("DISPLAY", ":0", 1);
    linux_detect_routes(&r);
    CHECK(r.compositor == LINUX_COMP_UMBRIEL, "Umbriel has highest precedence when socket exists");
    CHECK(r.wm == LINUX_WM_UMBRIEL, "Umbriel WM route");
    CHECK(r.capture == LINUX_CAP_UMBRIEL, "Umbriel capture route");
    CHECK(r.input == LINUX_IN_UMBRIEL, "Umbriel input route");

    // 2. Stale non-existent UMBRIEL_SOCKET is ignored; falls through cleanly to niri.
    clear_desktop_env();
    setenv("UMBRIEL_SOCKET", "/tmp/definitely-does-not-exist-umbriel.sock", 1);
    setenv("NIRI_SOCKET", "/tmp/niri-wayland-1.sock", 1);
    setenv("WAYLAND_DISPLAY", "wayland-1", 1);
    linux_detect_routes(&r);
    CHECK(r.compositor == LINUX_COMP_NIRI, "Stale Umbriel falls through to niri");
    CHECK(r.wm == LINUX_WM_NIRI, "niri WM route");
    CHECK(r.capture == LINUX_CAP_NIRI, "niri capture route");
    CHECK(r.input == LINUX_IN_YDOTOOL, "Wayland prefers ydotool input");

    // 3. Hyprland detection via HYPRLAND_INSTANCE_SIGNATURE.
    clear_desktop_env();
    setenv("WAYLAND_DISPLAY", "wayland-0", 1);
    setenv("HYPRLAND_INSTANCE_SIGNATURE", "hypr-1234", 1);
    linux_detect_routes(&r);
    CHECK(r.compositor == LINUX_COMP_HYPRLAND, "Hyprland compositor detected");
    CHECK(r.wm == LINUX_WM_HYPRLAND, "Hyprland WM route");
    CHECK(r.capture == LINUX_CAP_WAYLAND && r.input == LINUX_IN_WAYLAND, "Hyprland uses native Wayland");

    // 4. Sway detection via SWAYSOCK.
    clear_desktop_env();
    setenv("WAYLAND_DISPLAY", "wayland-0", 1);
    setenv("SWAYSOCK", "/run/user/1000/sway-ipc.sock", 1);
    linux_detect_routes(&r);
    CHECK(r.compositor == LINUX_COMP_SWAY, "Sway compositor detected");
    CHECK(r.wm == LINUX_WM_SWAY, "Sway WM route");
    CHECK(r.capture == LINUX_CAP_WAYLAND && r.input == LINUX_IN_WAYLAND, "Sway uses native Wayland");

    // 5. KDE KWin Wayland detection via XDG_CURRENT_DESKTOP=KDE.
    clear_desktop_env();
    setenv("WAYLAND_DISPLAY", "wayland-0", 1);
    setenv("XDG_CURRENT_DESKTOP", "KDE", 1);
    setenv("KDE_FULL_SESSION", "true", 1);
    linux_detect_routes(&r);
    CHECK(r.compositor == LINUX_COMP_KWIN, "KDE KWin Wayland detected");
    CHECK(r.wm == LINUX_WM_KWIN, "KWin WM route");
    CHECK(r.capture == LINUX_CAP_KWIN_DBUS, "KWin selects ScreenShot2 D-Bus capture route");

    // 6. GNOME Wayland detection via XDG_CURRENT_DESKTOP=ubuntu:GNOME.
    clear_desktop_env();
    setenv("WAYLAND_DISPLAY", "wayland-0", 1);
    setenv("XDG_CURRENT_DESKTOP", "ubuntu:GNOME", 1);
    linux_detect_routes(&r);
    CHECK(r.compositor == LINUX_COMP_GNOME, "GNOME Wayland detected");
    CHECK(r.wm == LINUX_WM_GNOME, "GNOME WM route");
    CHECK(r.capture == LINUX_CAP_GNOME_DBUS, "GNOME selects Shell.Screenshot D-Bus capture route");

    // 7. X11 fallback when WAYLAND_DISPLAY is absent.
    clear_desktop_env();
    setenv("DISPLAY", ":99", 1);
    linux_detect_routes(&r);
    CHECK(r.compositor == LINUX_COMP_X11, "X11 detected when Wayland absent");
    CHECK(r.wm == LINUX_WM_X11, "X11 WM route");
    CHECK(r.capture == LINUX_CAP_X11_IMPORT, "X11 selects ImageMagick import");
    CHECK(r.input == LINUX_IN_XDOTOOL, "X11 selects xdotool input");

    if (saved_path[0]) setenv("PATH", saved_path, 1);
}

// ── Test 2: niri Multi-Output Tiled Geometry Parser & CLI Actions ────────────

static void test_niri_parser_and_cli(const char *stub_dir) {
    static const char *OUT_JSON =
        "{"
        "  \"DP-1\": {\"name\":\"DP-1\",\"logical\":{\"x\":0,\"y\":0,\"width\":1920,\"height\":1080,\"scale\":1.0}},"
        "  \"HDMI-A-1\": {\"name\":\"HDMI-A-1\",\"logical\":{\"x\":1920,\"y\":0,\"width\":2560,\"height\":1440,\"scale\":1.0}}"
        "}";
    static const char *WS_JSON =
        "["
        "  {\"id\":1,\"idx\":1,\"output\":\"DP-1\",\"is_active\":true,\"is_focused\":true},"
        "  {\"id\":2,\"idx\":2,\"output\":\"HDMI-A-1\",\"is_active\":true,\"is_focused\":false},"
        "  {\"id\":3,\"idx\":3,\"output\":\"DP-1\",\"is_active\":false,\"is_focused\":false}"
        "]";
    static const char *WIN_JSON =
        "["
        "  {\"id\":41,\"title\":\"Terminal — zsh\",\"app_id\":\"Alacritty\",\"pid\":1001,\"workspace_id\":1,"
        "   \"is_focused\":true,\"is_floating\":false,"
        "   \"layout\":{\"tile_size\":[960.0,1040.0],\"window_size\":[944,1024],"
        "               \"tile_pos_in_workspace_view\":[16.0,20.0],\"window_offset_in_tile\":[8.0,8.0]}},"
        "  {\"id\":42,\"title\":\"Chromium — Docs\",\"app_id\":\"chromium\",\"pid\":1002,\"workspace_id\":2,"
        "   \"is_focused\":false,\"is_floating\":false,"
        "   \"layout\":{\"tile_size\":[1280.0,1400.0],\"window_size\":[1264,1384],"
        "               \"tile_pos_in_workspace_view\":[640.0,20.0],\"window_offset_in_tile\":[8.0,8.0]}},"
        "  {\"id\":43,\"title\":\"Off-workspace Editor\",\"app_id\":\"zed\",\"pid\":1003,\"workspace_id\":3,"
        "   \"is_focused\":false,\"is_floating\":false,"
        "   \"layout\":{\"tile_size\":[900.0,1000.0],\"window_size\":[884,984],"
        "               \"tile_pos_in_workspace_view\":null,\"window_offset_in_tile\":[8.0,8.0]}}"
        "]";

    CuaWindowInfo wins[8];
    int32_t n = niri_parse_state(OUT_JSON, WS_JSON, WIN_JSON, wins, 8);
    CHECK(n == 3, "niri parsed all 3 windows");
    if (n == 3) {
        // Window 41 on DP-1: x = 0 + 16 + 8 = 24, y = 0 + 20 + 8 = 28, w = 944, h = 1024
        CHECK(wins[0].window_id == 41 && wins[0].pid == 1001, "niri win 41 id/pid");
        CHECK(fabsf(wins[0].x - 24.0f) < 0.1f && fabsf(wins[0].y - 28.0f) < 0.1f, "niri DP-1 tiled global x/y");
        CHECK(fabsf(wins[0].w - 944.0f) < 0.1f && fabsf(wins[0].h - 1024.0f) < 0.1f, "niri DP-1 window_size");
        CHECK(wins[0].is_onscreen && !wins[0].is_off_space, "niri win 41 onscreen");

        // Window 42 on HDMI-A-1: x = 1920 + 640 + 8 = 2568, y = 0 + 20 + 8 = 28, is_chromium = true
        CHECK(wins[1].window_id == 42 && wins[1].is_chromium, "niri win 42 chromium detection");
        CHECK(fabsf(wins[1].x - 2568.0f) < 0.1f && fabsf(wins[1].y - 28.0f) < 0.1f, "niri HDMI-A-1 multi-output global x/y");
        const WlWindowEntry *e42 = wl_find_cached(42);
        CHECK(e42 != NULL && e42->wm == LINUX_WM_NIRI && strcmp(e42->output_name, "HDMI-A-1") == 0,
              "niri cache stores output_name HDMI-A-1");

        // Window 43 off-workspace with null tile_pos_in_workspace_view
        CHECK(wins[2].window_id == 43 && !wins[2].is_onscreen && wins[2].is_off_space, "niri off-space window flagged");
        const WlWindowEntry *e43 = wl_find_cached(43);
        CHECK(e43 != NULL && !e43->tile_visible && strcmp(e43->output_name, "DP-1") == 0,
              "niri off-screen tile triggers output fallback capture");
    }

    // Exercise real `cua_hal_list_windows`, `cua_hal_frontmost_pid`, `cua_hal_activate_pid`,
    // `cua_hal_capture_window_jpeg`, and `cua_hal_close_window_or_app` against niri + grim stubs.
    char saved_path[4096] = {0};
    const char *orig_path = getenv("PATH");
    if (orig_path) copy_str(saved_path, (int32_t)sizeof(saved_path), orig_path);
    setenv("PATH", stub_dir, 1);
    clear_desktop_env();
    setenv("WAYLAND_DISPLAY", "wayland-0", 1);
    setenv("NIRI_SOCKET", "/tmp/niri-test.sock", 1);

    int32_t ln = cua_hal_list_windows(wins, 8);
    CHECK(ln == 2, "cua_hal_list_windows dispatches niri stub");
    CHECK(cua_hal_frontmost_pid() == 1001, "niri focused-window pid");
    CHECK(cua_hal_activate_pid(1002), "niri focus-window action");
    CHECK(cua_linux_front_window() == 41 && cua_linux_focus_window(42), "niri focus by window");

    uint8_t *jpg = NULL;
    int32_t cw = 0, ch = 0;
    int32_t jn = cua_hal_capture_window_jpeg(42, 1280, 75, NULL, 0, &jpg, &cw, &ch);
    CHECK(jn > 4 && jpg != NULL && jpg[0] == 0xFF && jpg[1] == 0xD8, "niri capture returns JPEG");
    CHECK(cw == 1264 && ch == 1384, "niri capture dimensions match tiled window");
    if (jpg) cua_hal_free_bytes(jpg);

    char cerr[128] = {0};
    CHECK(cua_hal_close_window_or_app(0, 42, false, cerr, (int32_t)sizeof(cerr)), "niri close-window action");

    if (saved_path[0]) setenv("PATH", saved_path, 1);
}

// ── Test 3: Live AF_UNIX `UMBRIEL_SOCKET` IPC E2E ────────────────────────────

typedef struct {
    int  listen_fd;
    int  served;
    bool stop;
} MockUmbrielServer;

static void *mock_umbriel_thread(void *arg) {
    MockUmbrielServer *srv = (MockUmbrielServer *)arg;
    // Tiny valid JPEG SOI..EOI payload base64-encoded: "/9j/2wBDAP//////////////////////////////////////////////////////////////////////////////////////wgALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/aAAgBAQABPxA="
    static const char *TINY_JPG_B64 = "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AVN//2Q==";
    while (!srv->stop) {
        struct pollfd pfd = { .fd = srv->listen_fd, .events = POLLIN, .revents = 0 };
        int pr = poll(&pfd, 1, 50);
        if (pr <= 0) continue;
        int cfd = accept(srv->listen_fd, NULL, NULL);
        if (cfd < 0) continue;
        char req[2048] = {0};
        ssize_t n = read(cfd, req, sizeof(req) - 1);
        if (n > 0) {
            srv->served++;
            char resp[4096] = {0};
            if (strstr(req, "\"list_windows\"")) {
                snprintf(resp, sizeof(resp),
                    "{\"ok\":true,\"windows\":[{\"id\":777,\"pid\":4242,\"x\":10,\"y\":20,\"width\":1280,\"height\":800,\"app_id\":\"firefox\",\"title\":\"Umbriel Browser\",\"output\":\"UMB-0\"}]}\n");
            } else if (strstr(req, "\"screenshot\"")) {
                snprintf(resp, sizeof(resp),
                    "{\"ok\":true,\"width\":1280,\"height\":800,\"data\":\"%s\"}\n", TINY_JPG_B64);
            } else if (strstr(req, "\"active_window\"")) {
                snprintf(resp, sizeof(resp), "{\"ok\":true,\"id\":777,\"pid\":4242}\n");
            } else {
                snprintf(resp, sizeof(resp), "{\"ok\":true}\n");
            }
            (void)write(cfd, resp, strlen(resp));
        }
        close(cfd);
    }
    return NULL;
}

static void test_umbriel_live_ipc(const char *sock_path) {
    unlink(sock_path);
    int lfd = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(lfd >= 0);
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strcpy(addr.sun_path, sock_path);
    assert(bind(lfd, (struct sockaddr *)&addr, sizeof(addr)) == 0);
    assert(listen(lfd, 8) == 0);

    MockUmbrielServer srv = { .listen_fd = lfd, .served = 0, .stop = false };
    pthread_t th;
    assert(pthread_create(&th, NULL, mock_umbriel_thread, &srv) == 0);

    clear_desktop_env();
    setenv("UMBRIEL_SOCKET", sock_path, 1);

    CuaPermissions perms = cua_hal_check_permissions();
    CHECK(perms.accessibility && perms.screen_recording && perms.skylight, "Umbriel reports full permissions");

    CuaWindowInfo wins[4];
    int32_t wn = cua_hal_list_windows(wins, 4);
    CHECK(wn == 1 && wins[0].window_id == 777 && wins[0].pid == 4242, "Umbriel list_windows over AF_UNIX");
    CHECK(strcmp(wins[0].app_name, "firefox") == 0, "Umbriel app_id parsed");

    uint8_t *jpg = NULL;
    int32_t cw = 0, ch = 0;
    int32_t jn = cua_hal_capture_window_jpeg(777, 1280, 72, NULL, 0, &jpg, &cw, &ch);
    CHECK(jn > 20 && jpg != NULL && jpg[0] == 0xFF && jpg[1] == 0xD8, "Umbriel screenshot decodes real JPEG");
    CHECK(cw == 1280 && ch == 800, "Umbriel screenshot dimensions");
    if (jpg) cua_hal_free_bytes(jpg);

    char method[64] = {0};
    CHECK(cua_hal_post_mouse_ex(4242, 777, 0.5f, 0.5f, false, false, false, method, (int32_t)sizeof(method)),
          "Umbriel click succeeds");
    CHECK(strcmp(method, "wayland_umbriel") == 0, "Umbriel click reports wayland_umbriel");
    CHECK(cua_hal_ax_hover(4242, 777, 0, 0.25f, 0.75f) == CUA_ACT_OK_UNVERIFIED, "Umbriel hover succeeds");
    CHECK(cua_hal_post_scroll(4242, 777, 0.5f, 0.5f, 0.0f, 120.0f), "Umbriel scroll succeeds");
    CHECK(cua_hal_post_key_named(4242, 777, "Enter", 2, false, method, (int32_t)sizeof(method)), "Umbriel key succeeds");
    CHECK(cua_hal_post_text_ex(4242, 777, "Hello \"Umbriel\"\nLine2", false, method, (int32_t)sizeof(method)),
          "Umbriel text with JSON escaping succeeds");
    CHECK(cua_hal_post_drag(4242, 777, 0.1f, 0.2f, 0.8f, 0.7f, 150), "Umbriel drag succeeds");
    CHECK(cua_hal_frontmost_pid() == 4242, "Umbriel active_window pid");
    CHECK(cua_hal_activate_pid(4242), "Umbriel focus pid");
    char err[64] = {0};
    CHECK(cua_hal_close_window_or_app(0, 777, false, err, (int32_t)sizeof(err)), "Umbriel close window");
    CHECK(srv.served >= 10, "All Umbriel RPC operations actually hit the AF_UNIX server");

    srv.stop = true;
    pthread_join(th, NULL);
    close(lfd);
    unlink(sock_path);
}

// ── Test 4: KDE KWin Wayland Stub E2E (`kdotool` + `spectacle` fallback) ─────

static void test_kwin_cli_flow(const char *stub_dir) {
    char saved_path[4096] = {0};
    const char *orig_path = getenv("PATH");
    if (orig_path) copy_str(saved_path, (int32_t)sizeof(saved_path), orig_path);
    setenv("PATH", stub_dir, 1);

    clear_desktop_env();
    setenv("WAYLAND_DISPLAY", "wayland-0", 1);
    setenv("XDG_CURRENT_DESKTOP", "KDE", 1);
    setenv("KDE_FULL_SESSION", "true", 1);

    CuaWindowInfo wins[4];
    int32_t n = cua_hal_list_windows(wins, 4);
    CHECK(n == 1 && wins[0].pid == 5150 && strcmp(wins[0].app_name, "konsole") == 0,
          "KWin kdotool window listing works");
    CHECK(cua_hal_frontmost_pid() == 5150, "KWin kdotool active pid works");
    CHECK(cua_hal_activate_pid(5150), "KWin kdotool windowactivate works");
    CHECK(cua_linux_focus_window(wins[0].window_id), "KWin focus by window");

    uint8_t *jpg = NULL;
    int32_t cw = 0, ch = 0;
    int32_t jn = cua_hal_capture_window_jpeg(wins[0].window_id, 1280, 75, NULL, 0, &jpg, &cw, &ch);
    CHECK(jn > 4 && jpg != NULL && jpg[0] == 0xFF && jpg[1] == 0xD8, "KWin capture returns JPEG via ScreenShot2/spectacle");
    if (jpg) cua_hal_free_bytes(jpg);

    char err[64] = {0};
    CHECK(cua_hal_close_window_or_app(0, wins[0].window_id, false, err, (int32_t)sizeof(err)), "KWin windowclose works");

    if (saved_path[0]) setenv("PATH", saved_path, 1);
}

// An app that hands its window over and ends leaves it in the session it was started in.
static void test_opened_app_session(void) {
    int fds[2];
    CHECK(pipe(fds) == 0, "pipe");
    g_app_classes[0] = 0;
    pid_t started = fork();
    if (started == 0) {
        setsid();
        pid_t window = fork();
        if (window == 0) {
            close(fds[0]);
            close(fds[1]);
            pause();
            _exit(0);
        }
        if (write(fds[1], &window, sizeof(window)) != (ssize_t)sizeof(window)) _exit(1);
        _exit(0);
    }
    pid_t window = 0;
    CHECK(read(fds[0], &window, sizeof(window)) == (ssize_t)sizeof(window) && window > 0, "window process");
    waitpid(started, NULL, 0);
    close(fds[0]);
    close(fds[1]);
    CHECK(cua_linux_opened_app_owns(window, "unknown", started), "still the opened app's after its starter ended");
    CHECK(!cua_linux_opened_app_owns(getpid(), "unknown", started), "a stranger's window is not");
    if (window > 0) kill(window, SIGKILL);
}

// Two windows of one process: the focus goes to the one asked for, not to the first.
static void test_focus_by_window(const char *dir) {
    char saved[4096], old_cwd[1024];
    copy_str(saved, sizeof(saved), getenv("PATH"));
    CHECK(getcwd(old_cwd, sizeof(old_cwd)) && chdir(dir) == 0, "stub folder");
    clear_desktop_env();
    setenv("PATH", dir, 1);
    setenv("WAYLAND_DISPLAY", "missing", 1);
    setenv("XDG_RUNTIME_DIR", dir, 1);
    setenv("HYPRLAND_INSTANCE_SIGNATURE", "fixture", 1);
    write_stub_script(dir, "hyprctl",
        "read front < front; read raises < raises; read pointer < pointer\n"
        "case \"$1\" in\n"
        " clients) echo '[{\"address\":\"0xa1\",\"at\":[0,0],\"size\":[400,300],\"pid\":32,\"workspace\":{\"id\":1}},"
        "{\"address\":\"0xb2\",\"at\":[400,0],\"size\":[400,300],\"pid\":32,\"workspace\":{\"id\":1}}]' ;;\n"
        " monitors) echo '[{\"activeWorkspace\":{\"id\":1}}]' ;;\n"
        " activewindow) echo \"{\\\"address\\\":\\\"$front\\\",\\\"pid\\\":32}\" ;;\n"
        " cursorpos) echo \"$pointer\" ;;\n"
        " getoption) echo \"{\\\"int\\\":$raises}\" ;;\n"
        " dispatch) case \"$2\" in 'focuswindow address:'*) echo \"${2#*address:}\" > front; echo ok ;; *) exit 1 ;; esac ;;\n"
        "esac\n");
#define STUB(name, value) do { FILE *sf = fopen(name, "w"); assert(sf); fputs(value "\n", sf); fclose(sf); } while (0)
    STUB("front", "0xa1");
    STUB("raises", "0");
    STUB("pointer", "{\"x\":10,\"y\":10}");
    CuaWindowInfo win[4];
    CHECK(cua_hal_list_windows(win, 4) == 2, "Hyprland windows");
    CHECK(cua_linux_front_window() == win[0].window_id, "Hyprland front window");
    CHECK(cua_linux_focus_window(win[1].window_id) && cua_linux_front_window() == win[1].window_id, "Hyprland second window of one app");
    cua_linux_open_begins();
    CHECK(cua_linux_person_chose(win[1].window_id), "an app can't raise its window there by default");
    STUB("raises", "1");
    CHECK(!cua_linux_person_chose(win[1].window_id), "raised without the pointer");
    STUB("pointer", "{\"x\":600,\"y\":150}");
    CHECK(!cua_linux_person_chose(win[1].window_id), "the desktop moved the pointer to its middle");
    STUB("pointer", "{\"x\":700,\"y\":100}");
    CHECK(cua_linux_person_chose(win[1].window_id), "the pointer went to it");
    CHECK(!cua_linux_person_chose(win[0].window_id), "the pointer went to another window");

    clear_desktop_env();
    setenv("DISPLAY", ":99", 1);
    write_stub_script(dir, "xwininfo",
        "echo 'xwininfo: Window id: 0x2 \"Mail\"'; echo 'Absolute upper-left X:  400'; echo 'Absolute upper-left Y:  0'\n"
        "echo 'Width: 400'; echo 'Height: 300'\n");
    write_stub_script(dir, "xdotool",
        "read front < front; read pointer < pointer\n"
        "case \"$1\" in\n"
        " getactivewindow) echo \"$front\" ;;\n"
        " windowactivate) echo \"$2\" > front ;;\n"
        " getwindowpid) echo 32 ;;\n"
        " getmouselocation) echo \"X=$pointer\"; echo Y=100; echo SCREEN=0 ;;\n"
        "esac\n");
    STUB("front", "7001");
    STUB("pointer", "10");
    CHECK(cua_linux_front_window() == 7001, "X11 front window");
    CHECK(cua_linux_focus_window(7002) && cua_linux_front_window() == 7002, "X11 window by id");
    cua_linux_open_begins();
    CHECK(!cua_linux_person_chose(7002), "X11 raised without the pointer");
    STUB("pointer", "700");
    CHECK(cua_linux_person_chose(7002), "X11 the pointer went to it");
#undef STUB
    CHECK(chdir(old_cwd) == 0, "back");
    clear_desktop_env();
    setenv("PATH", saved, 1);
}

static void test_wayland(const char *dir) {
    char saved[4096];
    copy_str(saved, sizeof(saved), getenv("PATH"));
    clear_desktop_env();
    setenv("PATH", dir, 1);
    setenv("WAYLAND_DISPLAY", "missing", 1);
    setenv("XDG_RUNTIME_DIR", dir, 1);
    setenv("HYPRLAND_INSTANCE_SIGNATURE", "fixture", 1);
    setenv("DIRI_CUA_BROWSER", "/bin/sh", 1);
    CuaPermissions p = cua_hal_check_permissions();
    CHECK(!p.accessibility && !p.screen_recording && !p.skylight, "a browser and missing sockets grant nothing");
    unsetenv("DIRI_CUA_BROWSER");

    write_stub_script(dir, "hyprctl",
        "case \"$1\" in\n"
        " clients) echo '[{\"address\":\"0xdead\",\"at\":[-10,15],\"size\":[120,90],\"pid\":32,\"workspace\":{\"id\":1}},"
        "{\"address\":\"0xbeef\",\"at\":[0,10],\"size\":[150,90],\"pid\":33,\"workspace\":{\"id\":2}}]' ;;\n"
        " monitors) echo '[{\"activeWorkspace\":{\"id\":1}}]' ;;\n"
        " devices) echo '{\"keyboards\":[{\"main\":true,\"layout\":\"us,ru\",\"variant\":\",\",\"active_layout_index\":1}]}' ;;\n"
        " getoption) [ \"$2\" = \"input:follow_mouse\" ] && [ \"$3\" = \"-j\" ] && echo '{\"int\":1}' ;;\n"
        " dispatch) case \"$2\" in\n"
        "  'focuswindow address:0xdead'|'closewindow address:0xdead'|'sendshortcut CTRL,code:38,address:0xbeef') echo ok ;;\n"
        "  *) exit 1 ;; esac ;;\n"
        "esac\n");
    CuaWindowInfo win[4];
    int n = cua_hal_list_windows(win, 4);
    CHECK(n == 2, "Hyprland listed both workspaces");
    if (n == 2) {
        CHECK(win[0].is_onscreen && win[1].is_off_space, "Hyprland uses active workspace");
        CHECK(cua_hal_activate_pid(32), "legacy focus uses exact address");
        CHECK(cua_hal_close_window_or_app(32, win[0].window_id, false, NULL, 0), "legacy close uses exact address");
        CHECK(cua_hal_post_key_named(33, win[1].window_id, "a", 8, false, NULL, 0), "legacy Ctrl+A when Russian active");
        CHECK(!cua_hal_post_mouse(33, win[1].window_id, .5, .5, false, false) &&
              strstr(cua_linux_input_error(), "workspace"), "hidden click refused");
        CHECK(!cua_hal_post_text_ex(33, win[1].window_id, "Ж", false, NULL, 0) &&
              strstr(cua_linux_input_error(), "workspace"), "hidden Unicode never changes workspaces");
        CHECK(!cua_hal_post_key_named(32, win[1].window_id, "a", 8, false, NULL, 0), "stale PID refused");
    }
    CHECK(hypr_follow() == 1, "hyprctl fallback preserves option arg with -j");
    CHECK(!hypr_address("0xdead\");") && !hypr_address("0x") && !hypr_address("0x0"), "only hex addresses");
    CHECK(!way_named("code:38", 0).code && !way_named("a\")", 0).code, "no raw key selectors");
    CHECK(way_pixel(1, 773) == 772 && way_pixel(0, 773) == 0, "edge pixels stay in the window");
    CHECK(way_ascii('?').code == 61 && way_ascii('?').mods == 1, "US punctuation");
    for (unsigned c = 32; c < 127; ++c) CHECK(way_ascii(c).code, "printable US key");
    const char *name = "ArrowDown";
    uint32_t mods = 9;
    linux_mods(&name, &mods);
    CHECK(mods == 3 && !strcmp(name, "End"), "Cmd+Shift+Down maps to Ctrl+Shift+End");
    const char *utf = "Ж😀";
    uint32_t cp;
    CHECK(way_utf8(&utf, &cp) && cp == 0x416 && way_utf8(&utf, &cp) && cp == 0x1f600 && !*utf, "UTF-8");
    utf = "\xed\xa0\x80";
    CHECK(!way_utf8(&utf, &cp), "reject UTF-8 surrogate");
    uint8_t rgb[3], px[] = {17, 33, 99, 255};
    way_rgb(way_format(1), px, rgb);
    CHECK(rgb[0] == 99 && rgb[1] == 33 && rgb[2] == 17, "XRGB8888");
    way_rgb(way_format(WAY_FOURCC('B','G','2','4')), px, rgb);
    CHECK(rgb[0] == 17 && rgb[2] == 99, "BGR888");
    uint32_t ten = (101u << 22) | (67u << 12) | (34u << 2);
    way_rgb(way_format(WAY_FOURCC('A','B','3','0')), (uint8_t *)&ten, rgb);
    CHECK(rgb[0] == 34 && rgb[1] == 67 && rgb[2] == 101, "ABGR2101010");
    g_wl_cache_count = 0;
    sway_walk("{\"type\":\"root\",\"nodes\":[{\"type\":\"con\",\"id\":42,\"pid\":19,\"visible\":true,"
              "\"rect\":{\"x\":-900,\"y\":5,\"width\":500,\"height\":300},"
              "\"window_rect\":{\"x\":2,\"y\":20,\"width\":496,\"height\":278}}]}", 0, false);
    const WlWindowEntry *e = wl_find_cached(42);
    CHECK(e && e->info.x == -898 && e->info.y == 25 && e->info.w == 496, "Sway excludes borders and title bar");
    clear_desktop_env();
    setenv("PATH", saved, 1);
}

// ── Apps by the names people use ─────────────────────────────────────────────

static void write_entry(const char *dir, const char *file, const char *body) {
    char path[512];
    snprintf(path, sizeof(path), "%s/%s", dir, file);
    FILE *f = fopen(path, "w");
    assert(f != NULL);
    fprintf(f, "[Desktop Entry]\nType=Application\n%s", body);
    fclose(f);
}
static void test_apps_by_name(void) {
    char root[] = "/tmp/diri-apps-XXXXXX", dir[256];
    assert(mkdtemp(root) != NULL);
    snprintf(dir, sizeof(dir), "%s/applications", root);
    assert(mkdir(dir, 0700) == 0);
    write_entry(dir, "com.chat.desktop.desktop", "Name=Chatter Desktop\nExec=env A=1 sh -- %U\nKeywords=tg;telegram;\nStartupWMClass=Chatter\n[Desktop Action q]\nName=Quit\nExec=sh -quit\n");
    write_entry(dir, "code.desktop", "Name=Visual Studio Code\nExec=sh \"two words\" %F\n");
    write_entry(dir, "code-url.desktop", "Name=Visual Studio Code - URL Handler\nExec=sh --open-url %U\nNoDisplay=true\n");
    write_entry(dir, "org.files.desktop", "Name=Files\nName[ru]=Файлы\nExec=sh --new %U\nMimeType=text/plain;inode/directory;\n");
    write_entry(dir, "gone.desktop", "Name=Gone\nExec=sh\nTryExec=no-such-program-here\n");
    write_entry(dir, "hidden.desktop", "Name=Secret\nExec=sh\nHidden=true\n");
    write_entry(dir, "spaced.desktop", "Name = Spaced App\nExec=sh\n");
    write_entry(dir, "cli.desktop", "Name=TermTool\nExec=sh -c true\nTerminal=true\n");
    char *home = getenv("HOME") ? strdup(getenv("HOME")) : NULL, *old = getenv("XDG_DATA_DIRS") ? strdup(getenv("XDG_DATA_DIRS")) : NULL;
    setenv("HOME", root, 1);
    setenv("XDG_DATA_HOME", root, 1);
    setenv("XDG_DATA_DIRS", root, 1);
    DeskApp a;
    CHECK(app_find("Telegram", &a) && !strcmp(a.id, "com.chat.desktop"), "found by keyword, id keeps its own .desktop");
    CHECK(app_find("visual studio code", &a) && !strcmp(a.id, "code"), "the app, not its link handler");
    CHECK(app_find("ФАЙЛЫ", &a) && !strcmp(a.id, "org.files"), "found by its Russian name in capitals");
    CHECK(app_find("проводник", &a) && !strcmp(a.id, "org.files"), "found by what it is for");
    CHECK(app_find("Spaced App", &a) && !strcmp(a.name, "Spaced App"), "Name with spaces around '=' is kept");
    CHECK(!app_find("Gone", &a) && !app_find("Secret", &a) && !app_find("x", &a), "missing, hidden and one-letter queries");
    if (!app_find("terminal", &a)) {
        CuaOpenResult no_term = app_open(NULL, "TermTool");
        CHECK(!no_term.ok && strstr(no_term.error, "terminal"), "Terminal=true refuses to run headless without a terminal");
    }
    write_entry(dir, "term.desktop", "Name=Terminal\nExec=sh -c true\nCategories=TerminalEmulator;\n");
    CuaOpenResult with_term = app_open(NULL, "TermTool");
    CHECK(with_term.ok && with_term.pid > 0, "Terminal=true wraps with multi-arg terminal Exec");
    char *true_argv[] = {"sh", "-c", "true", NULL};
    CuaOpenResult first = app_start(true_argv, NULL, "true");
    CHECK(first.ok && first.pid > 0, "app_start launches child");
    usleep(100000);
    CuaOpenResult second = app_start(true_argv, NULL, "true");
    CHECK(second.ok && second.pid > 0, "second launch reaps finished child");
    for (int i = 0; i < 20 && waitpid(first.pid, NULL, WNOHANG) == 0; i++) {
        usleep(50000);
        app_reap(0);
    }
    CHECK(waitpid(first.pid, NULL, WNOHANG) < 0 && errno == ECHILD, "first child was reaped, no zombie");
    for (int i = 0; i < 20 && waitpid(with_term.pid, NULL, WNOHANG) == 0; i++) usleep(50000);
    for (int i = 0; i < 20 && waitpid(second.pid, NULL, WNOHANG) == 0; i++) usleep(50000);
    app_reap(0);
    char buf[512];
    char *argv[16];
    CHECK(app_find("code", &a) && app_argv(&a, "/tmp/a b;c", buf, sizeof(buf), argv, 16) == 3 && !strcmp(argv[1], "two words") && !strcmp(argv[2], "/tmp/a b;c"),
          "quotes kept together, the file as one argument");
    CHECK(app_argv(&a, NULL, buf, sizeof(buf), argv, 16) == 2, "no file: its place is dropped");
    if (home) setenv("HOME", home, 1);
    if (old) setenv("XDG_DATA_DIRS", old, 1);
    else unsetenv("XDG_DATA_DIRS");
    unsetenv("XDG_DATA_HOME");
    free(home);
    free(old);
    rm_tree_shallow(dir);
    rmdir(root);
}

#ifndef DIRI_ROUTES_ONLY
// The compositor may read a cursor frame for as long as it likes: it is drawn over only after its
// release, and with every buffer taken the frame waits.
static void test_overlay_buffers(void) {
    int f[2];
    assert(!socketpair(AF_UNIX, SOCK_STREAM, 0, f));
    Way w = {.fd = f[0], .shm = 3, .last = 5};
    OvLane lane = {.rgba = 0x059669ff};
    ov_shapes();
    CHECK(ov_pixels(&w, &lane.cursor, OV_CURSOR * 2, OV_CURSOR * 2, OV_FRAMES), "cursor buffers");
    lane.cursor.surface = 25;
    for (int i = 0; i < OV_FRAMES; i++) CHECK(ov_draw_cursor(&w, &lane, 1, i), "a free buffer is drawn");
    CHECK(!ov_draw_cursor(&w, &lane, 1, 9), "no buffer is drawn over before its release");
    lane.cursor.busy[2] = false;
    CHECK(ov_draw_cursor(&w, &lane, 1, 9) && lane.cursor.busy[2], "a released buffer is used again");
    lane.cursor.surface = 0;
    ov_part_free(&w, &lane.cursor);
    close(f[0]);
    close(f[1]);
}
#endif

int main(void) {
#ifndef DIRI_ROUTES_ONLY
    test_overlay_buffers();
#endif
    char stub_dir[256];
    snprintf(stub_dir, sizeof(stub_dir), "/tmp/diri-linux-routes-test-%d", (int)getpid());
    mkdir(stub_dir, 0700);

    // Create minimal CLI stubs for route matrix + niri + KWin E2E.
    write_stub_script(stub_dir, "niri",
        "if [ \"$1\" = \"msg\" ] && [ \"$2\" = \"-j\" ] && [ \"$3\" = \"windows\" ]; then\n"
        "  echo '[{\"id\":41,\"title\":\"Terminal\",\"app_id\":\"Alacritty\",\"pid\":1001,\"workspace_id\":1,\"is_focused\":true,\"is_floating\":false,\"layout\":{\"tile_size\":[960,1040],\"window_size\":[944,1024],\"tile_pos_in_workspace_view\":[16,20],\"window_offset_in_tile\":[8,8]}},{\"id\":42,\"title\":\"Chromium\",\"app_id\":\"chromium\",\"pid\":1002,\"workspace_id\":2,\"is_focused\":false,\"is_floating\":false,\"layout\":{\"tile_size\":[1280,1400],\"window_size\":[1264,1384],\"tile_pos_in_workspace_view\":[640,20],\"window_offset_in_tile\":[8,8]}}]'\n"
        "elif [ \"$1\" = \"msg\" ] && [ \"$2\" = \"-j\" ] && [ \"$3\" = \"workspaces\" ]; then\n"
        "  echo '[{\"id\":1,\"output\":\"DP-1\",\"is_active\":true},{\"id\":2,\"output\":\"HDMI-A-1\",\"is_active\":true}]'\n"
        "elif [ \"$1\" = \"msg\" ] && [ \"$2\" = \"-j\" ] && [ \"$3\" = \"outputs\" ]; then\n"
        "  echo '{\"DP-1\":{\"logical\":{\"x\":0,\"y\":0,\"width\":1920,\"height\":1080}},\"HDMI-A-1\":{\"logical\":{\"x\":1920,\"y\":0,\"width\":2560,\"height\":1440}}}'\n"
        "elif [ \"$1\" = \"msg\" ] && [ \"$2\" = \"-j\" ] && [ \"$3\" = \"focused-window\" ]; then\n"
        "  echo '{\"id\":41,\"pid\":1001,\"app_id\":\"Alacritty\"}'\n"
        "elif [ \"$1\" = \"msg\" ] && [ \"$2\" = \"action\" ]; then\n"
        "  exit 0\n"
        "fi\n");
    write_stub_script(stub_dir, "grim", "printf '\\377\\330\\377\\340\\000\\020JFIF\\000\\001\\377\\331'\n");
    write_stub_script(stub_dir, "hyprctl", "exit 0\n");
    write_stub_script(stub_dir, "swaymsg", "exit 0\n");
    write_stub_script(stub_dir, "ydotool", "exit 0\n");
    write_stub_script(stub_dir, "wlrctl", "exit 0\n");
    write_stub_script(stub_dir, "xdotool", "exit 0\n");
    write_stub_script(stub_dir, "import", "exit 0\n");
    write_stub_script(stub_dir, "qdbus6", "exit 0\n");
    write_stub_script(stub_dir, "gdbus", "exit 0\n");
    write_stub_script(stub_dir, "kdotool",
        "case \"$1\" in\n"
        "  search) echo 'kwin-uuid-1' ;;\n"
        "  getwindowgeometry) printf 'Position: 100,80\\nGeometry: 1200x800\\n' ;;\n"
        "  getwindowpid) echo '5150' ;;\n"
        "  getwindowname) echo 'Konsole — bash' ;;\n"
        "  getwindowclassname) echo 'konsole' ;;\n"
        "  getactivewindow) echo '5150' ;;\n"
        "  windowactivate|windowclose) exit 0 ;;\n"
        "esac\n");
    write_stub_script(stub_dir, "spectacle",
        "out=''\n"
        "while [ $# -gt 0 ]; do\n"
        "  if [ \"$1\" = \"-o\" ]; then out=\"$2\"; shift 2; continue; fi\n"
        "  shift\n"
        "done\n"
        "if [ -n \"$out\" ]; then printf '\\377\\330\\377\\340\\000\\020JFIF\\000\\001\\377\\331' > \"$out\"; fi\n");

    char sock_path[512];
    snprintf(sock_path, sizeof(sock_path), "%s/umbriel.sock", stub_dir);
    // Create a placeholder file for precedence check before live server binds it.
    FILE *sf = fopen(sock_path, "w");
    if (sf) fclose(sf);

    test_linux_routes_precedence(stub_dir, sock_path);
    test_niri_parser_and_cli(stub_dir);
    test_umbriel_live_ipc(sock_path);
    test_kwin_cli_flow(stub_dir);

    test_wayland(stub_dir);
    test_focus_by_window(stub_dir);
    test_opened_app_session();
    rm_tree_shallow(stub_dir);

    test_apps_by_name();
    printf("linux_routes_test: %d passed, %d failed\n", g_pass, g_fail);
    return g_fail == 0 ? 0 : 1;
}
