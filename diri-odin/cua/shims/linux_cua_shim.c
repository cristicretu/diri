// Linux HAL shim for diri-cua:
//   - Headless Chromium / Chrome / Brave / Edge / Playwright / Puppeteer discovery
//   - Unified `LinuxRoutes` compositor routing:
//       * Umbriel Wayland IPC socket (`UMBRIEL_SOCKET`)
//       * niri scrollable-tiling Wayland (`niri msg -j windows/workspaces/outputs` + `niri msg action ...` + multi-output capture)
//       * KDE KWin Wayland (`org.kde.KWin.ScreenShot2` D-Bus / `qdbus` / `spectacle` + `kdotool`/AT-SPI2 fallback)
//       * Hyprland / Sway (Wayland wire protocol and native compositor IPC)
//       * GNOME Wayland + X11/Xvfb (`grim` / `wlrctl` / `ydotool` / `xdotool` / `xwininfo` / `import` / `scrot`)
//   - AT-SPI2 semantic accessibility tree & actions (via lightweight python3 Atspi/pyatspi probe when available; graceful fallback)
//   - Tesseract OCR fallback when installed
// Compiles cleanly with `zig cc -target x86_64-linux-musl` or `aarch64-linux-musl` with zero
// non-libc link dependencies so the remote helper stays a single self-contained static binary.

#define _GNU_SOURCE
#include "cua_shims.h"

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#ifdef __linux__
#include <sys/syscall.h>
#endif
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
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
    struct stat st;
    if (!path || !path[0]) return false;
    if (stat(path, &st) != 0) return false;
    if (!S_ISREG(st.st_mode)) return false;
    return access(path, X_OK) == 0;
}

static uint64_t fnv1a_str64(const char *s) {
    uint64_t h = 14695981039346656037ULL;
    if (!s) return h;
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        h ^= (uint64_t)(*p);
        h *= 1099511628211ULL;
    }
    return h ? h : 1;
}

static int64_t now_ms_monotonic(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000LL);
}

static bool find_in_path(const char *cmd, char *out, size_t cap) {
    if (!cmd || !cmd[0]) return false;
    if (cmd[0] == '/') {
        if (file_executable(cmd)) { copy_str(out, (int32_t)cap, cmd); return true; }
        return false;
    }
    const char *path = getenv("PATH");
    if (path && path[0]) {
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
    static const char *dirs[] = { "/usr/local/bin", "/usr/bin", "/bin", "/snap/bin" };
    for (size_t i = 0; i < sizeof(dirs) / sizeof(dirs[0]); i++) {
        snprintf(out, cap, "%s/%s", dirs[i], cmd);
        if (file_executable(out)) return true;
    }
    return false;
}

static const char *detect_wayland(char *buf, size_t cap) {
    const char *env = getenv("WAYLAND_DISPLAY");
    if (env && env[0]) {
        copy_str(buf, (int32_t)cap, env);
        return buf;
    }
    const char *xdg = getenv("XDG_RUNTIME_DIR");
    if (xdg && xdg[0]) {
        char sock[256];
        snprintf(sock, sizeof(sock), "%s/wayland-0", xdg);
        if (access(sock, F_OK) == 0) {
            copy_str(buf, (int32_t)cap, "wayland-0");
            return buf;
        }
    }
    if (buf && cap > 0) buf[0] = '\0';
    return NULL;
}

static const char *detect_display(char *buf, size_t cap) {
    const char *env = getenv("DISPLAY");
    if (env && env[0]) {
        copy_str(buf, (int32_t)cap, env);
        return buf;
    }
    // Auto-detect common Xvfb / desktop displays (:99, :0, :1, :10, :2) on VPS hosts.
    static const int displays[] = { 99, 0, 1, 10, 2 };
    for (size_t i = 0; i < sizeof(displays) / sizeof(displays[0]); i++) {
        char sock[64];
        snprintf(sock, sizeof(sock), "/tmp/.X11-unix/X%d", displays[i]);
        if (access(sock, F_OK) == 0) {
            snprintf(buf, cap, ":%d", displays[i]);
            return buf;
        }
    }
    if (buf && cap > 0) buf[0] = '\0';
    return NULL;
}

// In a child before it becomes another program: that one can live for days, and has no use for the
// sockets this process holds open.
static void close_inherited(void) {
#if defined(__linux__) && defined(SYS_close_range)
    if (!syscall(SYS_close_range, 3u, ~0u, 0u)) return;
#endif
    for (int fd = 3; fd < 1024; fd++) close(fd);
}

// Runs argv directly via fork+execvp (never a shell), optionally feeds stdin_data, and captures
// stdout up to max_bytes within timeout_ms (default 5000 ms if <= 0).
static int32_t run_argv_io_timeout(
    char *const argv[],
    const char *display,
    const uint8_t *stdin_data,
    size_t stdin_len,
    int32_t timeout_ms,
    uint8_t **out_buf,
    size_t max_bytes
) {
    if (out_buf) *out_buf = NULL;
    if (timeout_ms <= 0) timeout_ms = 5000;

    int out_p[2] = { -1, -1 };
    int in_p[2]  = { -1, -1 };
    if (pipe(out_p) != 0) return -1;
    if (stdin_data && stdin_len > 0) {
        if (pipe(in_p) != 0) {
            close(out_p[0]); close(out_p[1]);
            return -1;
        }
    }

    pid_t pid = fork();
    if (pid < 0) {
        close(out_p[0]); close(out_p[1]);
        if (in_p[0] >= 0) { close(in_p[0]); close(in_p[1]); }
        return -1;
    }
    if (pid == 0) {
        close(out_p[0]);
        dup2(out_p[1], STDOUT_FILENO);
        close(out_p[1]);
        int devnull = open("/dev/null", O_RDWR);
        if (in_p[0] >= 0) {
            close(in_p[1]);
            dup2(in_p[0], STDIN_FILENO);
            close(in_p[0]);
        } else if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
        }
        if (devnull >= 0) {
            dup2(devnull, STDERR_FILENO);
            if (devnull > 2) close(devnull);
        }
        if (display && display[0]) setenv("DISPLAY", display, 1);
        close_inherited();
        execvp(argv[0], argv);
        _exit(127);
    }

    close(out_p[1]);
    if (in_p[0] >= 0) {
        close(in_p[0]);
        size_t off = 0;
        while (off < stdin_len) {
            ssize_t w = write(in_p[1], stdin_data + off, stdin_len - off);
            if (w < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (w == 0) break;
            off += (size_t)w;
        }
        close(in_p[1]);
    }

    size_t cap = 4096, len = 0;
    uint8_t *buf = (uint8_t *)malloc(cap);
    if (!buf) {
        close(out_p[0]);
        kill(pid, SIGKILL);
        waitpid(pid, NULL, 0);
        return -1;
    }

    int64_t deadline = now_ms_monotonic() + (int64_t)timeout_ms;
    bool timed_out = false;
    for (;;) {
        int64_t left = deadline - now_ms_monotonic();
        if (left <= 0) {
            timed_out = true;
            break;
        }
        struct pollfd pfd;
        pfd.fd = out_p[0];
        pfd.events = POLLIN;
        pfd.revents = 0;
        int pr = poll(&pfd, 1, (int)(left > 250 ? 250 : left));
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pr == 0) continue;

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
        ssize_t r = read(out_p[0], buf + len, want);
        if (r < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (r == 0) break;
        len += (size_t)r;
    }
    buf[len] = '\0';
    close(out_p[0]);

    if (timed_out) {
        kill(pid, SIGKILL);
        waitpid(pid, NULL, 0);
        free(buf);
        return -1;
    }

    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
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

static int32_t run_argv_capture(char *const argv[], const char *display, uint8_t **out_buf, size_t max_bytes) __attribute__((unused));
static int32_t run_argv_capture(char *const argv[], const char *display, uint8_t **out_buf, size_t max_bytes) {
    return run_argv_io_timeout(argv, display, NULL, 0, 5000, out_buf, max_bytes);
}

static bool run_argv_ok(char *const argv[], const char *display) {
    uint8_t *tmp = NULL;
    int32_t n = run_argv_io_timeout(argv, display, NULL, 0, 5000, &tmp, 4096);
    if (tmp) free(tmp);
    return n >= 0;
}

static bool has_wayland_wm_tool(void) {
    char tool[256];
    return find_in_path("niri", tool, sizeof(tool)) ||
           find_in_path("hyprctl", tool, sizeof(tool)) ||
           find_in_path("swaymsg", tool, sizeof(tool)) ||
           find_in_path("kdotool", tool, sizeof(tool));
}

// ── Unified Linux Wayland / X11 Compositor Router (`LinuxRoutes`) ────────────

typedef enum {
    LINUX_COMP_NONE = 0,
    LINUX_COMP_UMBRIEL,   // Dedicated Umbriel Wayland IPC socket (`UMBRIEL_SOCKET`)
    LINUX_COMP_NIRI,      // niri scrollable-tiling Wayland (`NIRI_SOCKET` / `niri`)
    LINUX_COMP_HYPRLAND,  // Hyprland Wayland (`HYPRLAND_INSTANCE_SIGNATURE` / `hyprctl`)
    LINUX_COMP_SWAY,      // Sway Wayland (`SWAYSOCK` / `swaymsg`)
    LINUX_COMP_KWIN,      // KDE Plasma KWin Wayland (`org.kde.KWin.ScreenShot2`)
    LINUX_COMP_GNOME,     // GNOME Shell Wayland (`XDG_CURRENT_DESKTOP=GNOME`)
    LINUX_COMP_WAYLAND,   // Generic wlroots / Wayland
    LINUX_COMP_X11,       // X11 / Xvfb
} LinuxCompositor;

typedef enum {
    LINUX_WM_NONE = 0,
    LINUX_WM_UMBRIEL,
    LINUX_WM_NIRI,
    LINUX_WM_HYPRLAND,
    LINUX_WM_SWAY,
    LINUX_WM_KWIN,
    LINUX_WM_GNOME,
    LINUX_WM_X11,
} LinuxWmRoute;

typedef enum {
    LINUX_CAP_NONE = 0,
    LINUX_CAP_WAYLAND,
    LINUX_CAP_UMBRIEL,
    LINUX_CAP_NIRI,
    LINUX_CAP_GRIM,
    LINUX_CAP_KWIN_DBUS,
    LINUX_CAP_GNOME_DBUS,
    LINUX_CAP_X11_IMPORT,
    LINUX_CAP_X11_SCROT,
} LinuxCaptureRoute;

typedef enum {
    LINUX_IN_NONE = 0,
    LINUX_IN_WAYLAND,
    LINUX_IN_UMBRIEL,
    LINUX_IN_YDOTOOL,
    LINUX_IN_WLRCTL,
    LINUX_IN_XDOTOOL,
} LinuxInputRoute;

typedef struct {
    LinuxCompositor   compositor;
    LinuxWmRoute      wm;
    LinuxCaptureRoute capture;
    LinuxInputRoute   input;
    bool              has_wayland;
    bool              has_x11;
    bool              has_umbriel;
    char              wayland_display[64];
    char              x11_display[64];
    char              umbriel_socket[256];
    char              niri_socket[256];
} LinuxRoutes;

static const char *detect_umbriel_socket(char *buf, size_t cap) {
    const char *env = getenv("UMBRIEL_SOCKET");
    if (!env || !env[0]) {
        if (buf && cap > 0) buf[0] = '\0';
        return NULL;
    }
    const char *path = env;
    if (strncmp(path, "unix://", 7) == 0) path += 7;
    if (!path[0] || access(path, F_OK) != 0) {
        if (buf && cap > 0) buf[0] = '\0';
        return NULL;
    }
    copy_str(buf, (int32_t)cap, path);
    return buf;
}

static bool env_contains_ci(const char *val, const char *needle) {
    if (!val || !val[0] || !needle || !needle[0]) return false;
    return strcasestr(val, needle) != NULL;
}

static bool find_qdbus_bin(char *out, size_t cap) {
    if (find_in_path("qdbus6", out, cap)) return true;
    if (find_in_path("qdbus", out, cap)) return true;
    if (find_in_path("qdbus-qt6", out, cap)) return true;
    if (find_in_path("qdbus-qt5", out, cap)) return true;
    return false;
}

static void linux_detect_routes(LinuxRoutes *r) {
    memset(r, 0, sizeof(*r));
    r->has_umbriel = detect_umbriel_socket(r->umbriel_socket, sizeof(r->umbriel_socket)) != NULL;
    r->has_wayland = detect_wayland(r->wayland_display, sizeof(r->wayland_display)) != NULL;
    r->has_x11 = detect_display(r->x11_display, sizeof(r->x11_display)) != NULL;

    const char *niri_env = getenv("NIRI_SOCKET");
    if (niri_env && niri_env[0]) copy_str(r->niri_socket, (int32_t)sizeof(r->niri_socket), niri_env);

    const char *desktop = getenv("XDG_CURRENT_DESKTOP");
    const char *session = getenv("DESKTOP_SESSION");
    const char *hypr_sig = getenv("HYPRLAND_INSTANCE_SIGNATURE");
    const char *sway_sock = getenv("SWAYSOCK");
    const char *kde_full = getenv("KDE_FULL_SESSION");

    bool env_niri  = (r->niri_socket[0] != '\0') || env_contains_ci(desktop, "niri") || env_contains_ci(session, "niri");
    bool env_hypr  = (hypr_sig && hypr_sig[0]) || env_contains_ci(desktop, "hyprland") || env_contains_ci(session, "hyprland");
    bool env_sway  = (sway_sock && sway_sock[0]) || env_contains_ci(desktop, "sway") || env_contains_ci(session, "sway");
    bool env_kde   = (kde_full && kde_full[0]) || env_contains_ci(desktop, "kde") || env_contains_ci(desktop, "plasma") ||
                     env_contains_ci(session, "plasma") || env_contains_ci(session, "kde");
    bool env_gnome = env_contains_ci(desktop, "gnome") || env_contains_ci(desktop, "ubuntu") ||
                     env_contains_ci(desktop, "pop") || env_contains_ci(session, "gnome");

    char tool[256];
    bool has_niri      = find_in_path("niri", tool, sizeof(tool));
    bool has_hyprctl   = find_in_path("hyprctl", tool, sizeof(tool));
    bool has_swaymsg   = find_in_path("swaymsg", tool, sizeof(tool));
    bool has_grim      = find_in_path("grim", tool, sizeof(tool));
    bool has_ydotool   = find_in_path("ydotool", tool, sizeof(tool));
    bool has_wlrctl    = find_in_path("wlrctl", tool, sizeof(tool));
    bool has_xdotool   = find_in_path("xdotool", tool, sizeof(tool));
    bool has_import    = find_in_path("import", tool, sizeof(tool));
    bool has_scrot     = find_in_path("scrot", tool, sizeof(tool));
    bool has_qdbus     = find_qdbus_bin(tool, sizeof(tool));
    bool has_gdbus     = find_in_path("gdbus", tool, sizeof(tool));
    bool has_spectacle = find_in_path("spectacle", tool, sizeof(tool));
    bool has_gshot     = find_in_path("gnome-screenshot", tool, sizeof(tool));
    bool has_py3       = find_in_path("python3", tool, sizeof(tool));

    // Precedence: Umbriel -> niri -> Hyprland -> Sway -> KWin -> GNOME -> Generic Wayland -> X11.
    if (r->has_umbriel) {
        r->compositor = LINUX_COMP_UMBRIEL;
    } else if (env_niri && (has_niri || r->niri_socket[0] != '\0')) {
        r->compositor = LINUX_COMP_NIRI;
    } else if (r->has_wayland && env_hypr && (hypr_sig || has_hyprctl)) {
        r->compositor = LINUX_COMP_HYPRLAND;
    } else if (r->has_wayland && env_sway && (sway_sock || has_swaymsg)) {
        r->compositor = LINUX_COMP_SWAY;
    } else if (r->has_wayland && env_kde) {
        r->compositor = LINUX_COMP_KWIN;
    } else if (r->has_wayland && env_gnome) {
        r->compositor = LINUX_COMP_GNOME;
    } else if (r->has_wayland) {
        // SSH / minimal env fallback when desktop vars are absent: preserve Hyprland -> Sway order.
        if (has_hyprctl)      r->compositor = LINUX_COMP_HYPRLAND;
        else if (has_swaymsg) r->compositor = LINUX_COMP_SWAY;
        else if (has_niri)    r->compositor = LINUX_COMP_NIRI;
        else                  r->compositor = LINUX_COMP_WAYLAND;
    } else if (r->has_x11) {
        r->compositor = LINUX_COMP_X11;
    } else {
        r->compositor = LINUX_COMP_NONE;
    }

    LinuxCaptureRoute x11_cap = has_import ? LINUX_CAP_X11_IMPORT
                              : (has_scrot ? LINUX_CAP_X11_SCROT : LINUX_CAP_NONE);

    switch (r->compositor) {
    case LINUX_COMP_UMBRIEL:
        r->wm = LINUX_WM_UMBRIEL;
        r->capture = LINUX_CAP_UMBRIEL;
        r->input = LINUX_IN_UMBRIEL;
        break;
    case LINUX_COMP_NIRI:
        r->wm = LINUX_WM_NIRI;
        r->capture = (has_grim || has_niri) ? LINUX_CAP_NIRI : (r->has_x11 ? x11_cap : LINUX_CAP_NONE);
        r->input = has_ydotool ? LINUX_IN_YDOTOOL
                 : (has_wlrctl ? LINUX_IN_WLRCTL
                 : ((r->has_x11 && has_xdotool) ? LINUX_IN_XDOTOOL : LINUX_IN_NONE));
        break;
    case LINUX_COMP_HYPRLAND:
    case LINUX_COMP_SWAY:
        r->wm = r->compositor == LINUX_COMP_HYPRLAND ? LINUX_WM_HYPRLAND : LINUX_WM_SWAY;
        r->capture = LINUX_CAP_WAYLAND;
        r->input = LINUX_IN_WAYLAND;
        break;
    case LINUX_COMP_KWIN:
        r->wm = LINUX_WM_KWIN;
        r->capture = (has_qdbus || has_gdbus || has_spectacle || has_py3) ? LINUX_CAP_KWIN_DBUS
                   : (has_grim ? LINUX_CAP_GRIM : (r->has_x11 ? x11_cap : LINUX_CAP_NONE));
        r->input = has_ydotool ? LINUX_IN_YDOTOOL
                 : (has_wlrctl ? LINUX_IN_WLRCTL
                 : ((r->has_x11 && has_xdotool) ? LINUX_IN_XDOTOOL : LINUX_IN_NONE));
        break;
    case LINUX_COMP_GNOME:
        r->wm = LINUX_WM_GNOME;
        r->capture = (has_gdbus || has_gshot) ? LINUX_CAP_GNOME_DBUS
                   : (has_grim ? LINUX_CAP_GRIM : (r->has_x11 ? x11_cap : LINUX_CAP_NONE));
        r->input = has_ydotool ? LINUX_IN_YDOTOOL
                 : (has_wlrctl ? LINUX_IN_WLRCTL
                 : ((r->has_x11 && has_xdotool) ? LINUX_IN_XDOTOOL : LINUX_IN_NONE));
        break;
    case LINUX_COMP_WAYLAND:
        r->wm = (r->has_x11 && has_xdotool) ? LINUX_WM_X11 : LINUX_WM_NONE;
        r->capture = has_grim ? LINUX_CAP_GRIM : (r->has_x11 ? x11_cap : LINUX_CAP_NONE);
        r->input = has_ydotool ? LINUX_IN_YDOTOOL
                 : (has_wlrctl ? LINUX_IN_WLRCTL
                 : ((r->has_x11 && has_xdotool) ? LINUX_IN_XDOTOOL : LINUX_IN_NONE));
        break;
    case LINUX_COMP_X11:
        r->wm = has_xdotool ? LINUX_WM_X11 : LINUX_WM_NONE;
        r->capture = x11_cap;
        r->input = has_xdotool ? LINUX_IN_XDOTOOL : LINUX_IN_NONE;
        break;
    default:
        break;
    }
}

static const char *linux_compositor_name(LinuxCompositor c) __attribute__((unused));
static const char *linux_compositor_name(LinuxCompositor c) {
    switch (c) {
    case LINUX_COMP_UMBRIEL:  return "umbriel";
    case LINUX_COMP_NIRI:     return "niri";
    case LINUX_COMP_HYPRLAND: return "hyprland";
    case LINUX_COMP_SWAY:     return "sway";
    case LINUX_COMP_KWIN:     return "kwin";
    case LINUX_COMP_GNOME:    return "gnome";
    case LINUX_COMP_WAYLAND:  return "wayland";
    case LINUX_COMP_X11:      return "x11";
    default:                  return "none";
    }
}

// ── Wayland Window Registry Cache ────────────────────────────────────────────

#define WL_CACHE_CAP 64

typedef struct {
    bool          valid;
    LinuxWmRoute  wm;
    CuaWindowInfo info;
    char          native_handle[64]; // Hyprland "0x..." address, Sway con_id, niri id, KWin uuid, Umbriel id
    char          output_name[64];   // Multi-output compositor output name (e.g. "DP-1", "HDMI-A-1")
    bool          focused, floating, xwayland;
    bool          tile_visible;      // niri: true when tile_pos_in_workspace_view is non-null or floating
} WlWindowEntry;

static _Thread_local WlWindowEntry g_wl_cache[WL_CACHE_CAP];
static _Thread_local int32_t g_wl_cache_count = 0;

static const WlWindowEntry *wl_find_cached(uint32_t wid) {
    for (int32_t i = 0; i < g_wl_cache_count; i++) {
        if (g_wl_cache[i].valid && g_wl_cache[i].info.window_id == wid) {
            return &g_wl_cache[i];
        }
    }
    return NULL;
}

static const WlWindowEntry *wl_find_cached_by_pid(int32_t pid) {
    if (pid <= 0) return NULL;
    for (int32_t i = 0; i < g_wl_cache_count; i++) {
        if (g_wl_cache[i].valid && g_wl_cache[i].info.pid == pid) {
            return &g_wl_cache[i];
        }
    }
    return NULL;
}

static void json_escape_str(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0) return;
    size_t n = 0;
    if (!src) { dst[0] = '\0'; return; }
    for (const unsigned char *p = (const unsigned char *)src; *p && n + 6 < cap; p++) {
        unsigned char c = *p;
        if (c == '"' || c == '\\') {
            dst[n++] = '\\';
            dst[n++] = (char)c;
        } else if (c == '\n') {
            dst[n++] = '\\'; dst[n++] = 'n';
        } else if (c == '\r') {
            dst[n++] = '\\'; dst[n++] = 'r';
        } else if (c == '\t') {
            dst[n++] = '\\'; dst[n++] = 't';
        } else if (c < 0x20) {
            int w = snprintf(dst + n, cap - n, "\\u%04x", (unsigned)c);
            if (w > 0) n += (size_t)w;
        } else {
            dst[n++] = (char)c;
        }
    }
    dst[n] = '\0';
}

static int32_t b64_decode_alloc(const char *src, size_t src_len, uint8_t **out_buf) {
    if (out_buf) *out_buf = NULL;
    if (!src || src_len == 0) return 0;
    static const int8_t T[256] = {
        ['A']=0,['B']=1,['C']=2,['D']=3,['E']=4,['F']=5,['G']=6,['H']=7,
        ['I']=8,['J']=9,['K']=10,['L']=11,['M']=12,['N']=13,['O']=14,['P']=15,
        ['Q']=16,['R']=17,['S']=18,['T']=19,['U']=20,['V']=21,['W']=22,['X']=23,
        ['Y']=24,['Z']=25,['a']=26,['b']=27,['c']=28,['d']=29,['e']=30,['f']=31,
        ['g']=32,['h']=33,['i']=34,['j']=35,['k']=36,['l']=37,['m']=38,['n']=39,
        ['o']=40,['p']=41,['q']=42,['r']=43,['s']=44,['t']=45,['u']=46,['v']=47,
        ['w']=48,['x']=49,['y']=50,['z']=51,['0']=52,['1']=53,['2']=54,['3']=55,
        ['4']=56,['5']=57,['6']=58,['7']=59,['8']=60,['9']=61,['+']=62,['/']=63,
    };
    size_t max_out = (src_len / 4) * 3 + 4;
    uint8_t *buf = (uint8_t *)malloc(max_out);
    if (!buf) return 0;
    size_t out_n = 0;
    uint32_t acc = 0;
    int bits = 0;
    for (size_t i = 0; i < src_len; i++) {
        unsigned char ch = (unsigned char)src[i];
        if (ch == '=' || ch == '\r' || ch == '\n' || ch == ' ' || ch == '\t') continue;
        if (ch != 'A' && T[ch] == 0) continue;
        acc = (acc << 6) | (uint32_t)T[ch];
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            buf[out_n++] = (uint8_t)((acc >> bits) & 0xFFU);
        }
    }
    if (out_n == 0) {
        free(buf);
        return 0;
    }
    if (out_buf) *out_buf = buf; else free(buf);
    return (int32_t)out_n;
}

static bool json_find_nested_obj(const char *obj, const char *end, const char *key, const char **out_start, const char **out_end) {
    char pat[96];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *p = obj;
    while (p < end) {
        const char *m = strstr(p, pat);
        if (!m || m >= end) return false;
        const char *q = m + strlen(pat);
        while (q < end && (*q == ' ' || *q == '\t' || *q == '\n' || *q == '\r')) q++;
        if (q >= end || *q != ':') { p = m + 1; continue; }
        q++;
        while (q < end && (*q == ' ' || *q == '\t' || *q == '\n' || *q == '\r')) q++;
        if (q >= end || *q != '{') return false;
        const char *s = q;
        int depth = 0;
        bool in_str = false;
        while (q < end) {
            if (*q == '"' && (q == s || *(q - 1) != '\\')) in_str = !in_str;
            else if (!in_str) {
                if (*q == '{') depth++;
                else if (*q == '}') {
                    depth--;
                    if (depth == 0) {
                        *out_start = s;
                        *out_end = q + 1;
                        return true;
                    }
                }
            }
            q++;
        }
        return false;
    }
    return false;
}

static bool json_find_float(const char *obj, const char *end, const char *key, float *out) {
    char pat[96];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *p = obj;
    while (p < end) {
        const char *m = strstr(p, pat);
        if (!m || m >= end) return false;
        const char *q = m + strlen(pat);
        while (q < end && (*q == ' ' || *q == '\t' || *q == '\n' || *q == '\r')) q++;
        if (q >= end || *q != ':') { p = m + 1; continue; }
        q++;
        while (q < end && (*q == ' ' || *q == '\t' || *q == '\n' || *q == '\r')) q++;
        if (q >= end) return false;
        if (*q == '-' || isdigit((unsigned char)*q)) {
            *out = strtof(q, NULL);
            return true;
        }
        return false;
    }
    return false;
}

// Minimal JSON field extractors for hyprctl / swaymsg output (no external JSON lib).
static bool json_find_str(const char *obj, const char *end, const char *key, char *out, int32_t cap) {
    char pat[96];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *p = obj;
    while (p < end) {
        const char *m = strstr(p, pat);
        if (!m || m >= end) return false;
        const char *q = m + strlen(pat);
        while (q < end && (*q == ' ' || *q == '\t' || *q == '\n' || *q == '\r')) q++;
        if (q >= end || *q != ':') { p = m + 1; continue; }
        q++;
        while (q < end && (*q == ' ' || *q == '\t' || *q == '\n' || *q == '\r')) q++;
        if (q >= end || *q != '"') return false;
        q++;
        int32_t n = 0;
        while (q < end && *q != '"' && n < cap - 1) {
            if (*q == '\\' && q + 1 < end) {
                q++;
                if (*q == 'n') out[n++] = ' ';
                else if (*q == 't') out[n++] = ' ';
                else out[n++] = *q;
                q++;
            } else {
                out[n++] = *q++;
            }
        }
        out[n] = '\0';
        return true;
    }
    return false;
}

static bool json_find_int(const char *obj, const char *end, const char *key, long long *out) {
    char pat[96];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *p = obj;
    while (p < end) {
        const char *m = strstr(p, pat);
        if (!m || m >= end) return false;
        const char *q = m + strlen(pat);
        while (q < end && (*q == ' ' || *q == '\t' || *q == '\n' || *q == '\r')) q++;
        if (q >= end || *q != ':') { p = m + 1; continue; }
        q++;
        while (q < end && (*q == ' ' || *q == '\t' || *q == '\n' || *q == '\r')) q++;
        if (q >= end) return false;
        if (*q == '-' || isdigit((unsigned char)*q)) {
            *out = strtoll(q, NULL, 10);
            return true;
        }
        return false;
    }
    return false;
}

static bool json_find_pair(const char *obj, const char *end, const char *key, float *a, float *b) {
    char pat[96];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *p = obj;
    while (p < end) {
        const char *m = strstr(p, pat);
        if (!m || m >= end) return false;
        const char *q = m + strlen(pat);
        while (q < end && (*q == ' ' || *q == '\t' || *q == '\n' || *q == '\r')) q++;
        if (q >= end || *q != ':') { p = m + 1; continue; }
        q++;
        while (q < end && (*q == ' ' || *q == '\t' || *q == '\n' || *q == '\r')) q++;
        if (q >= end || *q != '[') return false;
        q++;
        char *ep = NULL;
        float v1 = strtof(q, &ep);
        if (!ep || ep == q || ep >= end) return false;
        const char *comma = strchr(ep, ',');
        if (!comma || comma >= end) return false;
        float v2 = strtof(comma + 1, NULL);
        *a = v1;
        *b = v2;
        return true;
    }
    return false;
}

static bool json_find_bool(const char *obj, const char *end, const char *key, bool def_val) {
    char pat[96];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *m = strstr(obj, pat);
    if (!m || m >= end) return def_val;
    const char *q = m + strlen(pat);
    while (q < end && (*q == ' ' || *q == '\t' || *q == '\n' || *q == '\r' || *q == ':')) q++;
    if (q + 4 <= end && strncmp(q, "true", 4) == 0) return true;
    if (q + 5 <= end && strncmp(q, "false", 5) == 0) return false;
    return def_val;
}

#include "linux_wayland.h"
static int32_t wl_list_hyprland(CuaWindowInfo *out, int32_t cap) {
    return way_list(LINUX_WM_HYPRLAND, out, cap);
}

static int32_t wl_list_sway(CuaWindowInfo *out, int32_t cap) {
    return way_list(LINUX_WM_SWAY, out, cap);
}

// ── Umbriel Wayland IPC Socket Backend (`UMBRIEL_SOCKET`) ────────────────────

static int32_t umbriel_rpc(
    const char *sock_path,
    const char *req_json,
    int32_t timeout_ms,
    uint8_t **out_buf,
    size_t max_bytes
) {
    if (out_buf) *out_buf = NULL;
    if (!sock_path || !sock_path[0] || !req_json) return -1;
    if (timeout_ms <= 0) timeout_ms = 2500;

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    if (strlen(sock_path) >= sizeof(addr.sun_path)) return -1;
    addr.sun_family = AF_UNIX;
    strcpy(addr.sun_path, sock_path);

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) (void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    int64_t deadline = now_ms_monotonic() + (int64_t)timeout_ms;
    int rc = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
    if (rc < 0 && errno != EINPROGRESS) {
        close(fd);
        return -1;
    }
    if (rc < 0) {
        for (;;) {
            int64_t left = deadline - now_ms_monotonic();
            if (left <= 0) { close(fd); return -1; }
            struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
            int pr = poll(&pfd, 1, (int)(left > 250 ? 250 : left));
            if (pr < 0) {
                if (errno == EINTR) continue;
                close(fd);
                return -1;
            }
            if (pr == 0) continue;
            int so_err = 0;
            socklen_t sl = sizeof(so_err);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &sl) != 0 || so_err != 0) {
                close(fd);
                return -1;
            }
            break;
        }
    }

    // Write request + '\n'.
    size_t req_len = strlen(req_json);
    char *wire = (char *)malloc(req_len + 2);
    if (!wire) { close(fd); return -1; }
    memcpy(wire, req_json, req_len);
    wire[req_len] = '\n';
    size_t wire_len = req_len + 1;
    size_t off = 0;
    while (off < wire_len) {
        int64_t left = deadline - now_ms_monotonic();
        if (left <= 0) { free(wire); close(fd); return -1; }
        struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
        int pr = poll(&pfd, 1, (int)(left > 250 ? 250 : left));
        if (pr < 0) {
            if (errno == EINTR) continue;
            free(wire); close(fd); return -1;
        }
        if (pr == 0) continue;
        ssize_t w = write(fd, wire + off, wire_len - off);
        if (w < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
            free(wire); close(fd); return -1;
        }
        off += (size_t)w;
    }
    free(wire);

    size_t cap = 4096, len = 0;
    uint8_t *buf = (uint8_t *)malloc(cap);
    if (!buf) { close(fd); return -1; }

    for (;;) {
        int64_t left = deadline - now_ms_monotonic();
        if (left <= 0) { free(buf); close(fd); return -1; }
        struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
        int pr = poll(&pfd, 1, (int)(left > 250 ? 250 : left));
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pr == 0) continue;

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
        ssize_t r = read(fd, buf + len, want);
        if (r < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
            break;
        }
        if (r == 0) break;
        size_t prev_len = len;
        len += (size_t)r;
        // Stop on newline for JSON-lines responses (unless payload is raw binary JPEG).
        bool is_raw_jpeg = (len >= 2 && buf[0] == 0xFF && buf[1] == 0xD8);
        if (!is_raw_jpeg && memchr(buf + prev_len, '\n', (size_t)r) != NULL) break;
    }
    close(fd);
    buf[len] = '\0';
    if (len == 0) {
        free(buf);
        return -1;
    }
    if (out_buf) *out_buf = buf; else free(buf);
    return (int32_t)len;
}

static bool umbriel_resp_ok(const uint8_t *buf, int32_t n) {
    if (!buf || n <= 0) return false;
    const char *s = (const char *)buf;
    const char *end = s + n;
    if (strstr(s, "\"error\"") && !strstr(s, "\"error\":null") && !strstr(s, "\"error\":\"\"")) {
        return false;
    }
    return json_find_bool(s, end, "ok", true);
}

static int32_t umbriel_list_windows(const LinuxRoutes *routes, CuaWindowInfo *out, int32_t cap) {
    if (!routes->has_umbriel || !out || cap <= 0) return 0;
    uint8_t *buf = NULL;
    int32_t n = umbriel_rpc(routes->umbriel_socket, "{\"op\":\"list_windows\"}", 2000, &buf, 256 * 1024);
    if (n <= 0 || !buf) return 0;

    g_wl_cache_count = 0;
    int32_t count = 0;
    const char *s = (const char *)buf;
    const char *arr = strchr(s, '[');
    const char *p = arr ? arr : s;
    const char *end_all = s + n;

    while (p < end_all && count < cap && g_wl_cache_count < WL_CACHE_CAP) {
        const char *open_b = strchr(p, '{');
        if (!open_b || open_b >= end_all) break;
        int depth = 0;
        bool in_str = false;
        const char *q = open_b;
        while (q < end_all) {
            if (*q == '"' && (q == open_b || *(q - 1) != '\\')) in_str = !in_str;
            else if (!in_str) {
                if (*q == '{') depth++;
                else if (*q == '}') {
                    depth--;
                    if (depth == 0) break;
                }
            }
            q++;
        }
        if (depth != 0) break;
        const char *obj_end = q + 1;

        long long id_v = 0, pid_v = 0;
        float x = 0, y = 0, w = 0, h = 0;
        char app[128] = {0}, title[256] = {0}, handle[64] = {0}, output[64] = {0};
        (void)json_find_int(open_b, obj_end, "id", &id_v);
        if (id_v == 0) (void)json_find_int(open_b, obj_end, "window_id", &id_v);
        (void)json_find_int(open_b, obj_end, "pid", &pid_v);
        (void)json_find_float(open_b, obj_end, "x", &x);
        (void)json_find_float(open_b, obj_end, "y", &y);
        if (!json_find_float(open_b, obj_end, "width", &w)) (void)json_find_float(open_b, obj_end, "w", &w);
        if (!json_find_float(open_b, obj_end, "height", &h)) (void)json_find_float(open_b, obj_end, "h", &h);
        if (!json_find_str(open_b, obj_end, "app_id", app, (int32_t)sizeof(app))) {
            (void)json_find_str(open_b, obj_end, "app", app, (int32_t)sizeof(app));
        }
        (void)json_find_str(open_b, obj_end, "title", title, (int32_t)sizeof(title));
        (void)json_find_str(open_b, obj_end, "output", output, (int32_t)sizeof(output));
        if (!json_find_str(open_b, obj_end, "handle", handle, (int32_t)sizeof(handle)) && id_v > 0) {
            snprintf(handle, sizeof(handle), "%lld", id_v);
        }

        if (w >= 40.0f && h >= 30.0f) {
            CuaWindowInfo info;
            memset(&info, 0, sizeof(info));
            uint32_t wid = id_v > 0 ? (uint32_t)id_v
                         : (uint32_t)(fnv1a_str64(title[0] ? title : app) & 0x7FFFFFFFU);
            if (wid < 100) wid += 100;
            info.window_id = wid;
            info.pid = (int32_t)pid_v;
            info.x = x; info.y = y; info.w = w; info.h = h;
            info.is_onscreen = json_find_bool(open_b, obj_end, "visible", true);
            if (!app[0] && pid_v > 0) cua_hal_app_name((int32_t)pid_v, app, (int32_t)sizeof(app));
            copy_str(info.app_name, (int32_t)sizeof(info.app_name), app[0] ? app : "Umbriel");
            copy_str(info.title, (int32_t)sizeof(info.title), title[0] ? title : info.app_name);
            copy_str(info.bundle_id, (int32_t)sizeof(info.bundle_id), info.app_name);
            if (strcasestr(info.app_name, "chrom") || strcasestr(info.title, "chromium")) {
                info.is_chromium = true;
            }
            out[count++] = info;
            WlWindowEntry *ce = &g_wl_cache[g_wl_cache_count++];
            memset(ce, 0, sizeof(*ce));
            ce->valid = true;
            ce->wm = LINUX_WM_UMBRIEL;
            ce->info = info;
            ce->tile_visible = true;
            copy_str(ce->native_handle, (int32_t)sizeof(ce->native_handle), handle);
            copy_str(ce->output_name, (int32_t)sizeof(ce->output_name), output);
        }
        p = obj_end;
    }
    free(buf);
    return count;
}

static int32_t umbriel_capture_jpeg(
    const LinuxRoutes *routes,
    const CuaWindowInfo *info,
    int32_t max_dim,
    int32_t quality,
    uint8_t **out_bytes,
    int32_t *out_w,
    int32_t *out_h
) {
    if (!routes->has_umbriel || !info) return 0;
    char req[256];
    snprintf(req, sizeof(req),
        "{\"op\":\"screenshot\",\"window_id\":%u,\"x\":%d,\"y\":%d,\"width\":%d,\"height\":%d,\"max_dim\":%d,\"quality\":%d,\"format\":\"jpeg\"}",
        info->window_id, (int)info->x, (int)info->y, (int)info->w, (int)info->h, max_dim, quality);
    uint8_t *buf = NULL;
    int32_t n = umbriel_rpc(routes->umbriel_socket, req, 5000, &buf, 8 * 1024 * 1024);
    if (n <= 0 || !buf) return 0;

    // Raw binary JPEG fast path.
    if (n >= 2 && buf[0] == 0xFF && buf[1] == 0xD8) {
        if (out_bytes) *out_bytes = buf; else free(buf);
        if (out_w) *out_w = (int32_t)info->w;
        if (out_h) *out_h = (int32_t)info->h;
        return n;
    }

    // JSON envelope with base64 `"data"` / `"jpeg"` / `"image"`.
    const char *s = (const char *)buf;
    const char *end = s + n;
    const char *field = strstr(s, "\"data\"");
    if (!field) field = strstr(s, "\"jpeg\"");
    if (!field) field = strstr(s, "\"image\"");
    if (!field) { free(buf); return 0; }
    const char *colon = strchr(field, ':');
    if (!colon || colon >= end) { free(buf); return 0; }
    const char *q1 = strchr(colon + 1, '"');
    if (!q1 || q1 >= end) { free(buf); return 0; }
    q1++;
    const char *q2 = strchr(q1, '"');
    if (!q2 || q2 <= q1 || q2 > end) { free(buf); return 0; }

    long long rw = 0, rh = 0;
    (void)json_find_int(s, end, "width", &rw);
    (void)json_find_int(s, end, "height", &rh);

    uint8_t *jpg = NULL;
    int32_t jlen = b64_decode_alloc(q1, (size_t)(q2 - q1), &jpg);
    free(buf);
    if (jlen <= 0 || !jpg) return 0;
    if (out_bytes) *out_bytes = jpg; else free(jpg);
    if (out_w) *out_w = rw > 0 ? (int32_t)rw : (int32_t)info->w;
    if (out_h) *out_h = rh > 0 ? (int32_t)rh : (int32_t)info->h;
    return jlen;
}

static bool umbriel_post_mouse(const LinuxRoutes *routes, uint32_t wid, int px, int py, bool is_right, bool is_double) {
    char req[256];
    snprintf(req, sizeof(req),
        "{\"op\":\"click\",\"window_id\":%u,\"x\":%d,\"y\":%d,\"button\":\"%s\",\"clicks\":%d}",
        wid, px, py, is_right ? "right" : "left", is_double ? 2 : 1);
    uint8_t *buf = NULL;
    int32_t n = umbriel_rpc(routes->umbriel_socket, req, 2000, &buf, 4096);
    bool ok = umbriel_resp_ok(buf, n);
    if (buf) free(buf);
    return ok;
}

static bool umbriel_hover(const LinuxRoutes *routes, uint32_t wid, int px, int py) {
    char req[160];
    snprintf(req, sizeof(req), "{\"op\":\"move\",\"window_id\":%u,\"x\":%d,\"y\":%d}", wid, px, py);
    uint8_t *buf = NULL;
    int32_t n = umbriel_rpc(routes->umbriel_socket, req, 2000, &buf, 4096);
    bool ok = umbriel_resp_ok(buf, n);
    if (buf) free(buf);
    return ok;
}

static bool umbriel_post_scroll(const LinuxRoutes *routes, uint32_t wid, int px, int py, float dx, float dy) {
    char req[220];
    snprintf(req, sizeof(req),
        "{\"op\":\"scroll\",\"window_id\":%u,\"x\":%d,\"y\":%d,\"dx\":%.2f,\"dy\":%.2f}",
        wid, px, py, dx, dy);
    uint8_t *buf = NULL;
    int32_t n = umbriel_rpc(routes->umbriel_socket, req, 2000, &buf, 4096);
    bool ok = umbriel_resp_ok(buf, n);
    if (buf) free(buf);
    return ok;
}

static bool umbriel_post_key(const LinuxRoutes *routes, uint32_t wid, const char *key_name, uint32_t mods) {
    char k_esc[128], req[256];
    json_escape_str(k_esc, sizeof(k_esc), key_name ? key_name : "");
    snprintf(req, sizeof(req), "{\"op\":\"key\",\"window_id\":%u,\"key\":\"%s\",\"mods\":%u}", wid, k_esc, mods);
    uint8_t *buf = NULL;
    int32_t n = umbriel_rpc(routes->umbriel_socket, req, 2000, &buf, 4096);
    bool ok = umbriel_resp_ok(buf, n);
    if (buf) free(buf);
    return ok;
}

static bool umbriel_post_text(const LinuxRoutes *routes, uint32_t wid, const char *utf8_text) {
    size_t slen = strlen(utf8_text);
    size_t esc_cap = slen * 6 + 32;
    char *esc = (char *)malloc(esc_cap);
    if (!esc) return false;
    json_escape_str(esc, esc_cap, utf8_text);
    size_t req_cap = strlen(esc) + 96;
    char *req = (char *)malloc(req_cap);
    if (!req) { free(esc); return false; }
    snprintf(req, req_cap, "{\"op\":\"type\",\"window_id\":%u,\"text\":\"%s\"}", wid, esc);
    free(esc);
    uint8_t *buf = NULL;
    int32_t n = umbriel_rpc(routes->umbriel_socket, req, 3000, &buf, 4096);
    free(req);
    bool ok = umbriel_resp_ok(buf, n);
    if (buf) free(buf);
    return ok;
}

static bool umbriel_post_drag(const LinuxRoutes *routes, uint32_t wid, int x0, int y0, int x1, int y1, uint16_t dur_ms) {
    char req[256];
    snprintf(req, sizeof(req),
        "{\"op\":\"drag\",\"window_id\":%u,\"x0\":%d,\"y0\":%d,\"x1\":%d,\"y1\":%d,\"duration_ms\":%u}",
        wid, x0, y0, x1, y1, (unsigned)dur_ms);
    uint8_t *buf = NULL;
    int32_t n = umbriel_rpc(routes->umbriel_socket, req, 3000, &buf, 4096);
    bool ok = umbriel_resp_ok(buf, n);
    if (buf) free(buf);
    return ok;
}

static int32_t umbriel_frontmost_pid(const LinuxRoutes *routes) {
    uint8_t *buf = NULL;
    int32_t n = umbriel_rpc(routes->umbriel_socket, "{\"op\":\"active_window\"}", 1500, &buf, 4096);
    if (n <= 0 || !buf) return 0;
    long long pid = 0;
    bool ok = json_find_int((const char *)buf, (const char *)buf + n, "pid", &pid);
    free(buf);
    return (ok && pid > 0) ? (int32_t)pid : 0;
}

static bool umbriel_activate_pid(const LinuxRoutes *routes, int32_t pid) {
    char req[128];
    snprintf(req, sizeof(req), "{\"op\":\"focus\",\"pid\":%d}", pid);
    uint8_t *buf = NULL;
    int32_t n = umbriel_rpc(routes->umbriel_socket, req, 1500, &buf, 4096);
    bool ok = umbriel_resp_ok(buf, n);
    if (buf) free(buf);
    return ok;
}

static bool umbriel_close_window(const LinuxRoutes *routes, uint32_t wid) {
    char req[128];
    snprintf(req, sizeof(req), "{\"op\":\"close\",\"window_id\":%u}", wid);
    uint8_t *buf = NULL;
    int32_t n = umbriel_rpc(routes->umbriel_socket, req, 1500, &buf, 4096);
    bool ok = umbriel_resp_ok(buf, n);
    if (buf) free(buf);
    return ok;
}

// ── niri Scrollable-Tiling Wayland Compositor Adapter ────────────────────────

#define NIRI_MAX_OUTPUTS    16
#define NIRI_MAX_WORKSPACES 64

typedef struct {
    char  name[64];
    float x, y, w, h;
} NiriOutputGeom;

typedef struct {
    long long id;
    char      output[64];
    bool      is_active;
} NiriWorkspaceInfo;

static int32_t niri_parse_outputs(const char *json, NiriOutputGeom *out, int32_t cap) {
    if (!json || !out || cap <= 0) return 0;
    const char *p = strchr(json, '{');
    if (!p) return 0;
    p++;
    int32_t count = 0;
    while (*p && count < cap) {
        while (*p && (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r' || *p == ',')) p++;
        if (*p != '"') break;
        p++;
        char key[64] = {0};
        size_t kn = 0;
        while (*p && *p != '"' && kn + 1 < sizeof(key)) key[kn++] = *p++;
        if (*p != '"') break;
        p++;
        while (*p && (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r' || *p == ':')) p++;
        if (*p != '{') break;
        const char *obj_s = p;
        int depth = 0;
        bool in_str = false;
        while (*p) {
            if (*p == '"' && (p == obj_s || *(p - 1) != '\\')) in_str = !in_str;
            else if (!in_str) {
                if (*p == '{') depth++;
                else if (*p == '}') {
                    depth--;
                    if (depth == 0) { p++; break; }
                }
            }
            p++;
        }
        if (depth != 0) break;
        const char *obj_e = p;
        const char *log_s = NULL, *log_e = NULL;
        if (json_find_nested_obj(obj_s, obj_e, "logical", &log_s, &log_e)) {
            NiriOutputGeom g;
            memset(&g, 0, sizeof(g));
            copy_str(g.name, (int32_t)sizeof(g.name), key);
            (void)json_find_float(log_s, log_e, "x", &g.x);
            (void)json_find_float(log_s, log_e, "y", &g.y);
            (void)json_find_float(log_s, log_e, "width", &g.w);
            (void)json_find_float(log_s, log_e, "height", &g.h);
            if (g.w > 0.0f && g.h > 0.0f) {
                out[count++] = g;
            }
        }
    }
    return count;
}

static int32_t niri_parse_workspaces(const char *json, NiriWorkspaceInfo *out, int32_t cap) {
    if (!json || !out || cap <= 0) return 0;
    const char *p = json;
    int32_t count = 0;
    while (*p && count < cap) {
        const char *open_b = strchr(p, '{');
        if (!open_b) break;
        int depth = 0;
        bool in_str = false;
        const char *q = open_b;
        while (*q) {
            if (*q == '"' && (q == open_b || *(q - 1) != '\\')) in_str = !in_str;
            else if (!in_str) {
                if (*q == '{') depth++;
                else if (*q == '}') {
                    depth--;
                    if (depth == 0) break;
                }
            }
            q++;
        }
        if (depth != 0) break;
        const char *end = q + 1;
        NiriWorkspaceInfo ws;
        memset(&ws, 0, sizeof(ws));
        if (json_find_int(open_b, end, "id", &ws.id)) {
            (void)json_find_str(open_b, end, "output", ws.output, (int32_t)sizeof(ws.output));
            ws.is_active = json_find_bool(open_b, end, "is_active", false);
            out[count++] = ws;
        }
        p = end;
    }
    return count;
}

// Pure-C niri state parser combining `niri msg -j outputs`, `workspaces`, and `windows`
// into global multi-output compositor geometry.
static int32_t niri_parse_state(
    const char *outputs_json,
    const char *workspaces_json,
    const char *windows_json,
    CuaWindowInfo *out,
    int32_t cap
) {
    if (!windows_json || !out || cap <= 0) return 0;

    NiriOutputGeom outputs[NIRI_MAX_OUTPUTS];
    int32_t n_outputs = niri_parse_outputs(outputs_json, outputs, NIRI_MAX_OUTPUTS);

    NiriWorkspaceInfo workspaces[NIRI_MAX_WORKSPACES];
    int32_t n_ws = niri_parse_workspaces(workspaces_json, workspaces, NIRI_MAX_WORKSPACES);

    g_wl_cache_count = 0;
    int32_t count = 0;
    const char *p = windows_json;
    while (*p && count < cap && g_wl_cache_count < WL_CACHE_CAP) {
        const char *open_b = strchr(p, '{');
        if (!open_b) break;
        int depth = 0;
        bool in_str = false;
        const char *q = open_b;
        while (*q) {
            if (*q == '"' && (q == open_b || *(q - 1) != '\\')) in_str = !in_str;
            else if (!in_str) {
                if (*q == '{') depth++;
                else if (*q == '}') {
                    depth--;
                    if (depth == 0) break;
                }
            }
            q++;
        }
        if (depth != 0) break;
        const char *end = q + 1;

        long long id_v = 0, pid_v = 0, ws_id = 0;
        char app[128] = {0}, title[256] = {0};
        (void)json_find_int(open_b, end, "id", &id_v);
        (void)json_find_int(open_b, end, "pid", &pid_v);
        (void)json_find_int(open_b, end, "workspace_id", &ws_id);
        (void)json_find_str(open_b, end, "app_id", app, (int32_t)sizeof(app));
        (void)json_find_str(open_b, end, "title", title, (int32_t)sizeof(title));
        bool is_floating = json_find_bool(open_b, end, "is_floating", false);

        // Resolve workspace -> output -> global logical origin.
        const char *out_name = "";
        bool ws_active = true;
        float ox = 0.0f, oy = 0.0f, ow = 1920.0f, oh = 1080.0f;
        for (int32_t wi = 0; wi < n_ws; wi++) {
            if (workspaces[wi].id == ws_id) {
                out_name = workspaces[wi].output;
                ws_active = workspaces[wi].is_active;
                break;
            }
        }
        if (out_name[0]) {
            for (int32_t oi = 0; oi < n_outputs; oi++) {
                if (strcmp(outputs[oi].name, out_name) == 0) {
                    ox = outputs[oi].x; oy = outputs[oi].y;
                    ow = outputs[oi].w; oh = outputs[oi].h;
                    break;
                }
            }
        } else if (n_outputs > 0) {
            out_name = outputs[0].name;
            ox = outputs[0].x; oy = outputs[0].y;
            ow = outputs[0].w; oh = outputs[0].h;
        }

        // Extract tiled geometry from `"layout": {...}`.
        float tile_x = 0.0f, tile_y = 0.0f;
        float off_x = 0.0f, off_y = 0.0f;
        float win_w = 0.0f, win_h = 0.0f;
        float tile_w = 0.0f, tile_h = 0.0f;
        bool has_tile_pos = false;
        const char *lay_s = NULL, *lay_e = NULL;
        if (json_find_nested_obj(open_b, end, "layout", &lay_s, &lay_e)) {
            has_tile_pos = json_find_pair(lay_s, lay_e, "tile_pos_in_workspace_view", &tile_x, &tile_y);
            (void)json_find_pair(lay_s, lay_e, "window_offset_in_tile", &off_x, &off_y);
            (void)json_find_pair(lay_s, lay_e, "window_size", &win_w, &win_h);
            (void)json_find_pair(lay_s, lay_e, "tile_size", &tile_w, &tile_h);
        }

        float w = win_w >= 40.0f ? win_w : (tile_w >= 40.0f ? tile_w : ow);
        float h = win_h >= 30.0f ? win_h : (tile_h >= 30.0f ? tile_h : oh);
        float x = ox + (has_tile_pos ? tile_x : 0.0f) + off_x;
        float y = oy + (has_tile_pos ? tile_y : 0.0f) + off_y;

        if (id_v > 0 && w >= 40.0f && h >= 30.0f) {
            CuaWindowInfo info;
            memset(&info, 0, sizeof(info));
            info.window_id = (uint32_t)id_v;
            info.pid = (int32_t)pid_v;
            info.x = x; info.y = y; info.w = w; info.h = h;
            info.is_onscreen = ws_active && (has_tile_pos || is_floating);
            info.is_off_space = !ws_active;
            if (!app[0] && pid_v > 0) cua_hal_app_name((int32_t)pid_v, app, (int32_t)sizeof(app));
            copy_str(info.app_name, (int32_t)sizeof(info.app_name), app[0] ? app : "niri");
            copy_str(info.title, (int32_t)sizeof(info.title), title[0] ? title : info.app_name);
            copy_str(info.bundle_id, (int32_t)sizeof(info.bundle_id), info.app_name);
            if (strcasestr(info.app_name, "chrom") || strcasestr(info.title, "chromium")) {
                info.is_chromium = true;
            }
            out[count++] = info;

            WlWindowEntry *ce = &g_wl_cache[g_wl_cache_count++];
            memset(ce, 0, sizeof(*ce));
            ce->valid = true;
            ce->wm = LINUX_WM_NIRI;
            ce->info = info;
            ce->tile_visible = has_tile_pos || is_floating;
            snprintf(ce->native_handle, sizeof(ce->native_handle), "%lld", id_v);
            copy_str(ce->output_name, (int32_t)sizeof(ce->output_name), out_name);
        }
        p = end;
    }
    return count;
}

static int32_t wl_list_niri(CuaWindowInfo *out, int32_t cap) {
    char niri[256];
    if (!find_in_path("niri", niri, sizeof(niri))) return 0;

    char *argv_win[] = { niri, "msg", "-j", "windows", NULL };
    uint8_t *win_buf = NULL;
    int32_t wn = run_argv_io_timeout(argv_win, NULL, NULL, 0, 2000, &win_buf, 512 * 1024);
    if (wn <= 0 || !win_buf) return 0;

    char *argv_ws[] = { niri, "msg", "-j", "workspaces", NULL };
    uint8_t *ws_buf = NULL;
    (void)run_argv_io_timeout(argv_ws, NULL, NULL, 0, 1500, &ws_buf, 128 * 1024);

    char *argv_out[] = { niri, "msg", "-j", "outputs", NULL };
    uint8_t *out_buf = NULL;
    (void)run_argv_io_timeout(argv_out, NULL, NULL, 0, 1500, &out_buf, 128 * 1024);

    int32_t count = niri_parse_state(
        (const char *)out_buf, (const char *)ws_buf, (const char *)win_buf, out, cap);
    if (out_buf) free(out_buf);
    if (ws_buf) free(ws_buf);
    free(win_buf);
    return count;
}

static int32_t niri_frontmost_pid(void) {
    char niri[256];
    if (!find_in_path("niri", niri, sizeof(niri))) return 0;
    char *argv[] = { niri, "msg", "-j", "focused-window", NULL };
    uint8_t *buf = NULL;
    int32_t n = run_argv_io_timeout(argv, NULL, NULL, 0, 1200, &buf, 8192);
    if (n <= 0 || !buf) return 0;
    long long pid = 0;
    bool ok = json_find_int((const char *)buf, (const char *)buf + n, "pid", &pid);
    free(buf);
    return (ok && pid > 0) ? (int32_t)pid : 0;
}

static bool niri_activate_pid(int32_t pid) {
    char niri[256];
    if (pid <= 0 || !find_in_path("niri", niri, sizeof(niri))) return false;
    const WlWindowEntry *e = wl_find_cached_by_pid(pid);
    if (!e || e->wm != LINUX_WM_NIRI) {
        CuaWindowInfo tmp[WL_CACHE_CAP];
        (void)wl_list_niri(tmp, WL_CACHE_CAP);
        e = wl_find_cached_by_pid(pid);
    }
    if (!e || e->wm != LINUX_WM_NIRI || !e->native_handle[0]) return false;
    char *argv[] = { niri, "msg", "action", "focus-window", "--id", (char *)e->native_handle, NULL };
    return run_argv_ok(argv, NULL);
}

static bool niri_close_window(const WlWindowEntry *wl_e) {
    char niri[256];
    if (!wl_e || !wl_e->native_handle[0] || !find_in_path("niri", niri, sizeof(niri))) return false;
    char *argv[] = { niri, "msg", "action", "close-window", "--id", (char *)wl_e->native_handle, NULL };
    return run_argv_ok(argv, NULL);
}

// ── KDE KWin Wayland Adapter (`org.kde.KWin.ScreenShot2` + `kdotool`) ────────

static int32_t wl_list_kwin(CuaWindowInfo *out, int32_t cap) {
    if (!out || cap <= 0) return 0;
    char kdo[256];
    if (find_in_path("kdotool", kdo, sizeof(kdo))) {
        char *argv[] = { kdo, "search", "--name", "", NULL };
        uint8_t *buf = NULL;
        int32_t n = run_argv_io_timeout(argv, NULL, NULL, 0, 2000, &buf, 32768);
        if (n > 0 && buf) {
            g_wl_cache_count = 0;
            int32_t count = 0;
            char *save = NULL;
            for (char *uuid = strtok_r((char *)buf, "\r\n", &save);
                 uuid && count < cap && g_wl_cache_count < WL_CACHE_CAP;
                 uuid = strtok_r(NULL, "\r\n", &save)) {
                if (!uuid[0]) continue;
                CuaWindowInfo info;
                memset(&info, 0, sizeof(info));
                uint32_t wid = (uint32_t)(fnv1a_str64(uuid) & 0x7FFFFFFFU);
                if (wid < 100) wid += 100;
                info.window_id = wid;
                info.is_onscreen = true;

                // Geometry: "Position: X,Y\nGeometry: WxH"
                char *gargv[] = { kdo, "getwindowgeometry", uuid, NULL };
                uint8_t *gbuf = NULL;
                if (run_argv_io_timeout(gargv, NULL, NULL, 0, 1200, &gbuf, 1024) > 0 && gbuf) {
                    const char *gs = (const char *)gbuf;
                    const char *pos = strstr(gs, "Position:");
                    if (pos) (void)sscanf(pos + 9, " %f,%f", &info.x, &info.y);
                    const char *geo = strstr(gs, "Geometry:");
                    if (geo) (void)sscanf(geo + 9, " %fx%f", &info.w, &info.h);
                    free(gbuf);
                }
                if (info.w < 40.0f || info.h < 30.0f) continue;

                char *pargv[] = { kdo, "getwindowpid", uuid, NULL };
                uint8_t *pbuf = NULL;
                if (run_argv_io_timeout(pargv, NULL, NULL, 0, 1000, &pbuf, 128) > 0 && pbuf) {
                    info.pid = atoi((const char *)pbuf);
                    free(pbuf);
                }
                char *nargv[] = { kdo, "getwindowname", uuid, NULL };
                uint8_t *nbuf = NULL;
                if (run_argv_io_timeout(nargv, NULL, NULL, 0, 1000, &nbuf, 512) > 0 && nbuf) {
                    char *s = (char *)nbuf;
                    size_t sl = strlen(s);
                    while (sl > 0 && (s[sl - 1] == '\n' || s[sl - 1] == '\r')) s[--sl] = '\0';
                    copy_str(info.title, (int32_t)sizeof(info.title), s);
                    free(nbuf);
                }
                char *cargv[] = { kdo, "getwindowclassname", uuid, NULL };
                uint8_t *cbuf = NULL;
                if (run_argv_io_timeout(cargv, NULL, NULL, 0, 1000, &cbuf, 256) > 0 && cbuf) {
                    char *s = (char *)cbuf;
                    size_t sl = strlen(s);
                    while (sl > 0 && (s[sl - 1] == '\n' || s[sl - 1] == '\r')) s[--sl] = '\0';
                    copy_str(info.app_name, (int32_t)sizeof(info.app_name), s);
                    free(cbuf);
                }
                if (!info.app_name[0] && info.pid > 0) {
                    cua_hal_app_name(info.pid, info.app_name, (int32_t)sizeof(info.app_name));
                }
                if (!info.app_name[0]) copy_str(info.app_name, (int32_t)sizeof(info.app_name), "KWin");
                if (!info.title[0]) copy_str(info.title, (int32_t)sizeof(info.title), info.app_name);
                copy_str(info.bundle_id, (int32_t)sizeof(info.bundle_id), info.app_name);
                if (strcasestr(info.app_name, "chrom") || strcasestr(info.title, "chromium")) {
                    info.is_chromium = true;
                }
                out[count++] = info;
                WlWindowEntry *ce = &g_wl_cache[g_wl_cache_count++];
                memset(ce, 0, sizeof(*ce));
                ce->valid = true;
                ce->wm = LINUX_WM_KWIN;
                ce->info = info;
                ce->tile_visible = true;
                copy_str(ce->native_handle, (int32_t)sizeof(ce->native_handle), uuid);
            }
            free(buf);
            if (count > 0) return count;
        }
    }

    // Fallback: query KWin active screen geometry via `qdbus` / `qdbus6` + AT-SPI2 frames.
    char py[256];
    if (find_in_path("python3", py, sizeof(py))) {
        static const char *atspi_wins_py =
            "import sys\n"
            "try:\n"
            "  import gi; gi.require_version('Atspi','2.0'); from gi.repository import Atspi\n"
            "except Exception:\n"
            "  sys.exit(0)\n"
            "d = Atspi.get_desktop(0)\n"
            "if not d: sys.exit(0)\n"
            "for i in range(d.get_child_count()):\n"
            "  app = d.get_child_at_index(i)\n"
            "  if not app: continue\n"
            "  pid = 0\n"
            "  try: pid = app.get_process_id()\n"
            "  except Exception: pass\n"
            "  aname = (app.get_name() or 'Wayland').replace('\\t',' ').replace('\\n',' ')\n"
            "  for j in range(min(app.get_child_count(), 16)):\n"
            "    win = app.get_child_at_index(j)\n"
            "    if not win: continue\n"
            "    try:\n"
            "      ci = win.get_component_iface()\n"
            "      if not ci: continue\n"
            "      r = ci.get_extents(Atspi.CoordType.SCREEN)\n"
            "      if r.width < 40 or r.height < 30: continue\n"
            "      t = (win.get_name() or aname).replace('\\t',' ').replace('\\n',' ')\n"
            "      print(f'{pid}\\t{r.x}\\t{r.y}\\t{r.width}\\t{r.height}\\t{aname}\\t{t}')\n"
            "    except Exception: pass\n";
        char *argv_py[] = { py, "-c", (char *)atspi_wins_py, NULL };
        uint8_t *lines = NULL;
        int32_t ln = run_argv_io_timeout(argv_py, NULL, NULL, 0, 1500, &lines, 32768);
        if (ln > 0 && lines) {
            g_wl_cache_count = 0;
            int32_t count = 0;
            char *save = NULL;
            for (char *line = strtok_r((char *)lines, "\n", &save);
                 line && count < cap && g_wl_cache_count < WL_CACHE_CAP;
                 line = strtok_r(NULL, "\n", &save)) {
                char *cols[7] = {0};
                int nc = 0;
                char *c = line;
                while (nc < 7) {
                    cols[nc++] = c;
                    char *tab = strchr(c, '\t');
                    if (!tab) break;
                    *tab = '\0';
                    c = tab + 1;
                }
                if (nc < 7) continue;
                CuaWindowInfo info;
                memset(&info, 0, sizeof(info));
                char key[320];
                snprintf(key, sizeof(key), "kwin:%s:%s:%s", cols[0], cols[5], cols[6]);
                uint32_t wid = (uint32_t)(fnv1a_str64(key) & 0x7FFFFFFFU);
                if (wid < 100) wid += 100;
                info.window_id = wid;
                info.pid = atoi(cols[0]);
                info.x = (float)atof(cols[1]);
                info.y = (float)atof(cols[2]);
                info.w = (float)atof(cols[3]);
                info.h = (float)atof(cols[4]);
                info.is_onscreen = true;
                copy_str(info.app_name, (int32_t)sizeof(info.app_name), cols[5]);
                copy_str(info.title, (int32_t)sizeof(info.title), cols[6]);
                copy_str(info.bundle_id, (int32_t)sizeof(info.bundle_id), cols[5]);
                if (strcasestr(info.app_name, "chrom") || strcasestr(info.title, "chromium")) {
                    info.is_chromium = true;
                }
                out[count++] = info;
                WlWindowEntry *ce = &g_wl_cache[g_wl_cache_count++];
                memset(ce, 0, sizeof(*ce));
                ce->valid = true;
                ce->wm = LINUX_WM_KWIN;
                ce->info = info;
                ce->tile_visible = true;
                snprintf(ce->native_handle, sizeof(ce->native_handle), "%u", wid);
            }
            free(lines);
            return count;
        }
    }
    return 0;
}

static int32_t kwin_frontmost_pid(void) {
    char kdo[256];
    if (!find_in_path("kdotool", kdo, sizeof(kdo))) return 0;
    char *argv[] = { kdo, "getactivewindow", "getwindowpid", NULL };
    uint8_t *buf = NULL;
    int32_t n = run_argv_io_timeout(argv, NULL, NULL, 0, 1000, &buf, 128);
    if (n <= 0 || !buf) return 0;
    int32_t pid = atoi((const char *)buf);
    free(buf);
    return pid > 0 ? pid : 0;
}

static bool kwin_activate_pid(int32_t pid) {
    char kdo[256];
    if (pid <= 0 || !find_in_path("kdotool", kdo, sizeof(kdo))) return false;
    const WlWindowEntry *e = wl_find_cached_by_pid(pid);
    if (!e || e->wm != LINUX_WM_KWIN) {
        CuaWindowInfo tmp[WL_CACHE_CAP];
        (void)wl_list_kwin(tmp, WL_CACHE_CAP);
        e = wl_find_cached_by_pid(pid);
    }
    if (!e || e->wm != LINUX_WM_KWIN || !e->native_handle[0]) return false;
    char *argv[] = { kdo, "windowactivate", (char *)e->native_handle, NULL };
    return run_argv_ok(argv, NULL);
}

static bool kwin_close_window(const WlWindowEntry *wl_e) {
    char kdo[256];
    if (!wl_e || !wl_e->native_handle[0] || !find_in_path("kdotool", kdo, sizeof(kdo))) return false;
    char *argv[] = { kdo, "windowclose", (char *)wl_e->native_handle, NULL };
    return run_argv_ok(argv, NULL);
}

// ── Permissions & System Info ────────────────────────────────────────────────

CuaPermissions cua_hal_check_permissions(void) {
    CuaPermissions p = {0};
    LinuxRoutes r;
    linux_detect_routes(&r);
    if (way_native(r.wm)) {
        Way w;
        if (way_refresh(r.wm) && !way_overflow && way_open(&w, true)) {
            p.accessibility = p.skylight = w.seat && w.key_mgr && w.pointer_mgr;
            p.screen_recording = w.shm && (r.wm == LINUX_WM_HYPRLAND ? w.export_mgr : w.copy_mgr);
            close(w.fd);
        }
    } else {
        CuaWindowInfo first;
        bool listed = r.has_umbriel ? umbriel_list_windows(&r, &first, 1) == 1
                                    : r.wm != LINUX_WM_NONE && cua_hal_list_windows(&first, 1) == 1;
        p.accessibility = p.skylight = listed && r.input != LINUX_IN_NONE;
        p.screen_recording = listed && r.capture != LINUX_CAP_NONE;
    }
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
    return cua_hal_check_permissions().skylight;
}

double cua_hal_hid_typing_idle_sec(void) { return 999.0; }
bool   cua_hal_wait_hid_typing_quiet(int32_t quiet_ms, int32_t max_wait_ms) { (void)quiet_ms; (void)max_wait_ms; return true; }
bool   cua_hal_is_security_prompt_pid(int32_t pid) { (void)pid; return false; }
bool   cua_hal_is_screen_locked(void) { return false; }
int32_t cua_hal_locked_on_screen_siblings(int32_t pid, uint32_t target_window_id, bool *out_target_onscreen) {
    (void)pid; (void)target_window_id;
    if (out_target_onscreen) *out_target_onscreen = false;
    return -1;
}

typedef struct {
    int32_t prior_pid;
    int32_t target_pid;
    bool    active;
    LinuxWmRoute wm;
    char prior_id[64];
} FocusWatch;

static _Thread_local FocusWatch g_focus_watch = {0};

uint64_t cua_hal_focus_watch_begin(int32_t prior_pid, int32_t target_pid) {
    LinuxRoutes r;
    linux_detect_routes(&r);
    g_focus_watch.wm = r.wm;
    g_focus_watch.prior_id[0] = 0;
    if (way_native(r.wm)) {
        int32_t active = way_active(r.wm, g_focus_watch.prior_id);
        if (prior_pid > 0 && active != prior_pid) g_focus_watch.prior_id[0] = 0;
    }
    g_focus_watch.prior_pid = prior_pid > 0 ? prior_pid : cua_hal_frontmost_pid();
    g_focus_watch.target_pid = target_pid;
    g_focus_watch.active = g_focus_watch.prior_pid > 0 && g_focus_watch.prior_pid != target_pid;
    return g_focus_watch.active ? 1ULL : 0ULL;
}

void cua_hal_focus_watch_target(uint64_t watch_id, int32_t target_pid, int32_t keep_ms) {
    (void)keep_ms;
    if (watch_id != 0 && target_pid > 0) g_focus_watch.target_pid = target_pid;
}

void cua_hal_focus_watch_settle(int32_t max_ms) { (void)max_ms; }

void cua_hal_focus_watch_end(uint64_t watch_id, int32_t tail_ms, bool *out_taken, bool *out_restored) {
    (void)tail_ms;
    if (out_taken) *out_taken = false;
    if (out_restored) *out_restored = false;
    if (watch_id == 0 || !g_focus_watch.active) return;
    g_focus_watch.active = false;
    if (way_visit.held) return; // on purpose, until the script's next step (cua_linux_more)
    int32_t now_pid = cua_hal_frontmost_pid();
    if (now_pid > 0 && now_pid == g_focus_watch.target_pid && now_pid != g_focus_watch.prior_pid) {
        if (out_taken) *out_taken = true;
        bool restored = g_focus_watch.prior_id[0]
            ? way_control(g_focus_watch.wm, g_focus_watch.prior_id, false)
            : cua_hal_activate_pid(g_focus_watch.prior_pid);
        if (out_restored) *out_restored = restored;
    }
}

// ── X11 / Xvfb + Wayland Window Discovery ────────────────────────────────────

static bool x11_fill_window_info(uint32_t wid, const char *disp, CuaWindowInfo *out) {
    memset(out, 0, sizeof(*out));
    out->window_id = wid;
    out->is_onscreen = true;

    char xwin[256], wid_s[32];
    snprintf(wid_s, sizeof(wid_s), "%u", wid);
    if (find_in_path("xwininfo", xwin, sizeof(xwin))) {
        char *argv[] = { xwin, "-id", wid_s, NULL };
        uint8_t *buf = NULL;
        if (run_argv_io_timeout(argv, disp, NULL, 0, 2000, &buf, 16384) > 0 && buf) {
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
            if (strstr(s, "Map State: IsUnMapped") != NULL) out->is_onscreen = false;
            free(buf);
        }
    }
    if (!out->is_onscreen || out->w < 40.0f || out->h < 30.0f) return false;

    char xdot[256];
    if (find_in_path("xdotool", xdot, sizeof(xdot))) {
        char *argv[] = { xdot, "getwindowpid", wid_s, NULL };
        uint8_t *buf = NULL;
        if (run_argv_io_timeout(argv, disp, NULL, 0, 1500, &buf, 256) > 0 && buf) {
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
    if (strcasestr(out->app_name, "chrom") || strcasestr(out->title, "chromium")) {
        out->is_chromium = true;
    }
    return true;
}

int32_t cua_hal_list_windows(CuaWindowInfo *out, int32_t cap) {
    if (!out || cap <= 0) return 0;

    LinuxRoutes r;
    linux_detect_routes(&r);

    switch (r.wm) {
    case LINUX_WM_UMBRIEL: {
        int32_t n = umbriel_list_windows(&r, out, cap);
        if (n > 0) return n;
        break;
    }
    case LINUX_WM_NIRI: {
        int32_t n = wl_list_niri(out, cap);
        if (n > 0) return n;
        break;
    }
    case LINUX_WM_HYPRLAND:
    case LINUX_WM_SWAY:
        return way_list(r.wm, out, cap);
    case LINUX_WM_KWIN: {
        int32_t n = wl_list_kwin(out, cap);
        if (n > 0) return n;
        break;
    }
    case LINUX_WM_GNOME: {
        int32_t n = wl_list_kwin(out, cap); // AT-SPI2 desktop frame enumeration works on GNOME too
        if (n > 0) return n;
        break;
    }
    default:
        break;
    }

    // Secondary Wayland WM fallback if primary route returned 0.
    if (r.has_wayland) {
        if (r.wm != LINUX_WM_HYPRLAND) {
            int32_t wn = wl_list_hyprland(out, cap);
            if (wn > 0) return wn;
        }
        if (r.wm != LINUX_WM_SWAY) {
            int32_t wn = wl_list_sway(out, cap);
            if (wn > 0) return wn;
        }
    }

    char xdot[256];
    if (!r.has_x11) return 0;
    if (!find_in_path("xdotool", xdot, sizeof(xdot))) return 0;

    char *argv[] = { xdot, "search", "--onlyvisible", "--name", "", NULL };
    uint8_t *buf = NULL;
    int32_t n = run_argv_io_timeout(argv, r.x11_display, NULL, 0, 3000, &buf, 32768);
    if (n <= 0 || !buf) return 0;

    int32_t count = 0;
    char *save = NULL;
    for (char *tok = strtok_r((char *)buf, "\r\n", &save);
         tok && count < cap && count < 64;
         tok = strtok_r(NULL, "\r\n", &save)) {
        uint32_t wid = (uint32_t)strtoul(tok, NULL, 10);
        if (wid == 0) continue;
        CuaWindowInfo info;
        if (x11_fill_window_info(wid, r.x11_display, &info)) {
            out[count++] = info;
        }
    }
    free(buf);
    return count;
}

bool cua_hal_get_window_info(uint32_t window_id, CuaWindowInfo *out) {
    if (window_id == 0 || !out) return false;
    const WlWindowEntry *wl_e = wl_find_cached(window_id);
    if (wl_e && !way_native(wl_e->wm)) {
        *out = wl_e->info;
        return true;
    }
    LinuxRoutes r;
    linux_detect_routes(&r);
    if (way_native(r.wm)) {
        WlWindowEntry fresh;
        if (!way_target(r.wm, 0, window_id, &fresh)) return false;
        *out = fresh.info;
        return true;
    }
    if (r.has_umbriel || (r.has_wayland && (r.wm != LINUX_WM_NONE || has_wayland_wm_tool()))) {
        CuaWindowInfo tmp[WL_CACHE_CAP];
        (void)cua_hal_list_windows(tmp, WL_CACHE_CAP);
        wl_e = wl_find_cached(window_id);
        if (wl_e) {
            *out = wl_e->info;
            return true;
        }
    }
    if (!r.has_x11) return false;
    return x11_fill_window_info(window_id, r.x11_display, out);
}

// ── AT-SPI2 Semantic Accessibility Tree & Actions (Zero Link-Time Deps) ──────

#define ATSPI_CACHE_CAP 512

typedef struct {
    uint64_t native_id;
    char     tree_path[128]; // e.g. "0.2.1.4" child indices from app root
    float    x, y, w, h;
    uint8_t  role;
} AtspiCachedNode;

static int32_t         g_atspi_probe_state = 0; // 0=unknown, 1=available, -1=unavailable
static int32_t         g_atspi_cached_pid  = 0;
static uint32_t        g_atspi_cached_wid  = 0;
static int32_t         g_atspi_cached_cnt  = 0;
static AtspiCachedNode g_atspi_cache[ATSPI_CACHE_CAP];

static bool atspi_bus_present(void) {
    const char *atspi_env = getenv("AT_SPI_BUS_ADDRESS");
    if (atspi_env && atspi_env[0]) return true;
    const char *dbus_env = getenv("DBUS_SESSION_BUS_ADDRESS");
    if (dbus_env && dbus_env[0]) return true;
    const char *xdg = getenv("XDG_RUNTIME_DIR");
    if (xdg && xdg[0]) {
        char p[256];
        snprintf(p, sizeof(p), "%s/at-spi/bus_0", xdg);
        if (access(p, F_OK) == 0) return true;
        snprintf(p, sizeof(p), "%s/at-spi/bus", xdg);
        if (access(p, F_OK) == 0) return true;
        snprintf(p, sizeof(p), "%s/bus", xdg);
        if (access(p, F_OK) == 0) return true;
    }
    return false;
}

static bool atspi_is_available(void) {
    if (g_atspi_probe_state != 0) return g_atspi_probe_state > 0;
    if (!atspi_bus_present()) {
        g_atspi_probe_state = -1;
        return false;
    }
    char py[256];
    if (!find_in_path("python3", py, sizeof(py))) {
        g_atspi_probe_state = -1;
        return false;
    }
    char *argv[] = {
        py, "-c",
        "import os, sys\n"
        "try:\n"
        "  import gi; gi.require_version('Atspi','2.0'); from gi.repository import Atspi, Gio\n"
        // With accessibility off there is no bus, and libatspi aborts the process that asks for it.
        "  if not os.getenv('AT_SPI_BUS_ADDRESS'):\n"
        "    try:\n"
        "      bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)\n"
        "      a = bus.call_sync('org.a11y.Bus', '/org/a11y/bus', 'org.a11y.Bus', 'GetAddress', None, None, 0, 800, None)\n"
        "      if not a.unpack()[0]: sys.exit(1)\n"
        "    except Exception: sys.exit(1)\n"
        "  sys.exit(0)\n"
        "except Exception:\n"
        "  try:\n"
        "    import pyatspi; sys.exit(0)\n"
        "  except Exception:\n"
        "    sys.exit(1)\n",
        NULL
    };
    bool ok = run_argv_io_timeout(argv, NULL, NULL, 0, 1500, NULL, 256) >= 0;
    g_atspi_probe_state = ok ? 1 : -1;
    return ok;
}

// Whether windows here describe their controls at all.
bool cua_linux_elements(void) { return atspi_is_available(); }

static const AtspiCachedNode *atspi_find_cached(int32_t pid, uint64_t native_id) {
    if (native_id == 0 || (pid > 0 && g_atspi_cached_pid != pid)) return NULL;
    for (int32_t i = 0; i < g_atspi_cached_cnt; i++) {
        if (g_atspi_cache[i].native_id == native_id) return &g_atspi_cache[i];
    }
    return NULL;
}

static const char *ATSPI_DUMP_PY =
    "import os, sys, time\n"
    "local_coords = bool(os.getenv('WAYLAND_DISPLAY'))\n"
    "target_pid = int(sys.argv[1])\n"
    "win_x, win_y, win_w, win_h = map(float, sys.argv[2:6])\n"
    "max_nodes, max_depth, timeout_ms = int(sys.argv[6]), int(sys.argv[7]), int(sys.argv[8])\n"
    "query = sys.argv[9] if len(sys.argv) > 9 else ''\n"
    "terms = [t.strip().lower() for t in query.split('|') if t.strip()][:16]\n"
    "has_query = bool(terms)\n"
    "deadline = time.monotonic() + max(0.15, timeout_ms / 1000.0)\n"
    "try:\n"
    "  import gi; gi.require_version('Atspi', '2.0'); from gi.repository import Atspi\n"
    "except Exception:\n"
    "  sys.exit(0)\n"
    "ROLE_MAP = {\n"
    "  'push button':1,'button':1,'toggle button':1,'menu button':1,'link':2,'text':3,'entry':3,'password text':3,'spin button':3,\n"
    "  'check box':4,'radio button':4,'check menu item':4,'combo box':5,'page tab':6,'menu item':7,'radio menu item':7,\n"
    "  'image':8,'icon':8,'label':9,'static':9,'heading':9,'paragraph':9,'scroll pane':10,'slider':11,\n"
    "  'switch':12,'table':13,'tree table':13,'table row':14,'table cell':15,'menu':16,'menu bar':16,\n"
    "  'popup menu':16,'tree item':17,'dialog':18,'alert':18\n"
    "}\n"
    "ROLE_KW = {\n"
    "  0:'el generic',1:'btn button',2:'link a',3:'input textfield textbox searchbox textarea',\n"
    "  4:'check checkbox radio radiobutton',5:'select combobox dropdown popup',6:'tab',\n"
    "  7:'menu menuitem',8:'img image',9:'text statictext',10:'scroll scrollarea',\n"
    "  11:'slider spinbutton',12:'switch',13:'table outline list',14:'row',15:'cell gridcell',\n"
    "  16:'menugrp menu menubar',17:'toggle disclosure',18:'dialog sheet popover'\n"
    "}\n"
    "def clean(s):\n"
    "  if not s: return ''\n"
    "  return ' '.join(str(s).replace('\\t',' ').replace('\\r',' ').replace('\\n',' ').split())[:155]\n"
    "def matches_query(role, role_name, label, val, auto_id):\n"
    "  if not terms: return True\n"
    "  ll, lv, la, rk = label.lower(), val.lower(), auto_id.lower(), ROLE_KW.get(role, '')\n"
    "  for t in terms:\n"
    "    if (t in ll) or (t in lv) or (t in la) or (t in rk) or (t in role_name): return True\n"
    "  return False\n"
    "desktop = Atspi.get_desktop(0)\n"
    "if not desktop: sys.exit(0)\n"
    "app = None\n"
    "for i in range(desktop.get_child_count()):\n"
    "  if time.monotonic() > deadline: break\n"
    "  c = desktop.get_child_at_index(i)\n"
    "  if not c: continue\n"
    "  try:\n"
    "    if c.get_process_id() == target_pid:\n"
    "      app = c; break\n"
    "  except Exception: pass\n"
    "if not app: sys.exit(0)\n"
    "out = []\n"
    "visited = [0]\n"
    // Wayland clients report places inside their own window. GTK 4 leaves out CSS padding, and a
    // frame of another size is another window or counts its shadow: no place beats a wrong one.
    "gtk4 = False\n"
    "try: gtk4 = (app.get_toolkit_name() or '').upper() == 'GTK' and (app.get_toolkit_version() or '').startswith('4')\n"
    "except Exception: pass\n"
    "placed = [not local_coords]\n"
    "def frame_fits(node):\n"
    "  if gtk4: return False\n"
    "  try:\n"
    "    r = node.get_component_iface().get_extents(Atspi.CoordType.WINDOW)\n"
    "    return abs(r.width - win_w) <= 2 and abs(r.height - win_h) <= 2\n"
    "  except Exception: return False\n"
    // An app's windows are all in its tree. Take this one's, by its title and then its size; menus
    // and other nameless popups stay. When two can't be told apart, none beats the wrong one.
    "title = clean(sys.argv[10]) if len(sys.argv) > 10 else ''\n"
    "others = set()\n"
    "def role_of(n):\n"
    "  try: return (n.get_role_name() or '').lower()\n"
    "  except Exception: return ''\n"
    "def name_of(n):\n"
    "  try: return clean(n.get_name())\n"
    "  except Exception: return ''\n"
    "def shown(n):\n"
    "  try: return n.get_state_set().contains(Atspi.StateType.SHOWING)\n"
    "  except Exception: return False\n"
    "if local_coords:\n"
    "  tops = [(i, app.get_child_at_index(i)) for i in range(min(app.get_child_count(), 64))]\n"
    "  frames = [(i, n) for i, n in tops if n and role_of(n) in ('frame', 'window', 'dialog', 'alert', 'file chooser', 'color chooser') and (name_of(n) or role_of(n) != 'window')]\n"
    "  if len(frames) > 1:\n"
    "    own = [f for f in frames if title and name_of(f[1]) == title]\n"
    "    if len(own) != 1: own = [f for f in (own or frames) if frame_fits(f[1])]\n"
    "    if len(own) > 1: own = [f for f in own if shown(f[1])]\n"
    "    keep_i = own[0][0] if len(own) == 1 else -1\n"
    "    others = set(i for i, n in frames if i != keep_i)\n"
    "max_visited = 8192 if has_query else 2048\n"
    "def walk(node, parent_idx, depth, path, in_menu_bar=False):\n"
    "  if len(out) >= max_nodes or depth > max_depth or visited[0] >= max_visited or time.monotonic() > deadline: return\n"
    "  visited[0] += 1\n"
    "  if local_coords and node is not app and '.' not in path: placed[0] = frame_fits(node)\n"
    "  try:\n"
    "    st = node.get_state_set()\n"
    "  except Exception:\n"
    "    st = None\n"
    "  role_name = ''\n"
    "  try: role_name = (node.get_role_name() or '').lower()\n"
    "  except Exception: pass\n"
    "  is_menu_bar = (role_name == 'menu bar')\n"
    "  is_menu_node = (role_name in ('menu', 'popup menu', 'menu item', 'check menu item', 'radio menu item'))\n"
    "  showing = bool(st and st.contains(Atspi.StateType.SHOWING))\n"
    "  if not has_query and st and (not showing) and depth > 1 and not in_menu_bar and not is_menu_bar: return\n"
    "  role = ROLE_MAP.get(role_name, 0)\n"
    "  if in_menu_bar and role_name == 'menu': role = 7\n"
    "  flags = 0\n"
    "  if st:\n"
    "    if st.contains(Atspi.StateType.FOCUSABLE): flags |= 1\n"
    "    if st.contains(Atspi.StateType.FOCUSED): flags |= 2\n"
    "    if st.contains(Atspi.StateType.ENABLED) or st.contains(Atspi.StateType.SENSITIVE): flags |= 4\n"
    "    if st.contains(Atspi.StateType.CHECKED): flags |= 8\n"
    "    if st.contains(Atspi.StateType.EDITABLE): flags |= 16\n"
    "    if st.contains(Atspi.StateType.EXPANDED): flags |= 128\n"
    "    if st.contains(Atspi.StateType.SELECTED): flags |= 256\n"
    "  if role_name == 'password text': flags |= 512\n"
    "  label = ''\n"
    "  try: label = clean(node.get_name())\n"
    "  except Exception: pass\n"
    "  auto_id = ''\n"
    "  try:\n"
    "    if hasattr(node, 'get_accessible_id'): auto_id = clean(node.get_accessible_id())[:63]\n"
    "  except Exception: pass\n"
    "  val = ''\n"
    "  try:\n"
    "    ti = node.get_text_iface()\n"
    "    if ti:\n"
    "      cc = ti.get_character_count()\n"
    "      if cc > 0: val = clean(Atspi.Text.get_text(ti, 0, min(cc, 160)))\n"
    "  except Exception: pass\n"
    "  if not label and val and role in (1,2,7,9): label, val = val, ''\n"
    "  nx, ny, nw, nh = 0.0, 0.0, 0.0, 0.0\n"
    "  try:\n"
    "    ci = node.get_component_iface()\n"
    "    if ci and placed[0]:\n"
    "      r = ci.get_extents(Atspi.CoordType.WINDOW if local_coords else Atspi.CoordType.SCREEN)\n"
    "      ox, oy = (0, 0) if local_coords else (win_x, win_y)\n"
    "      if r.x + r.width > ox and r.y + r.height > oy and r.width > 0 and r.height > 0 and win_w > 0 and win_h > 0:\n"
    "        nx = max(0.0, min(1.0, (r.x - ox) / win_w))\n"
    "        ny = max(0.0, min(1.0, (r.y - oy) / win_h))\n"
    "        nw = max(0.0, min(1.0 - nx, r.width / win_w))\n"
    "        nh = max(0.0, min(1.0 - ny, r.height / win_h))\n"
    "  except Exception: pass\n"
    "  collapse_children = False\n"
    "  if not has_query and is_menu_node:\n"
    "    is_open = bool((flags & 128) or (flags & 256) or (not in_menu_bar and role_name in ('menu', 'popup menu') and showing))\n"
    "    if not is_open:\n"
    "      collapse_children = True\n"
    "      if in_menu_bar or role_name in ('menu', 'popup menu'): flags |= 2048\n"
    "  cur_idx = parent_idx\n"
    "  is_wrapper = is_menu_bar and not label\n"
    "  keep = (not is_wrapper) and ((role != 0) or bool(label) or bool(val))\n"
    "  if keep and (has_query or nw > 0.0 or nh > 0.0 or not placed[0] or depth <= 1 or in_menu_bar):\n"
    "    if matches_query(role, role_name, label, val, auto_id):\n"
    "      cur_idx = len(out)\n"
    "      out.append((parent_idx, role, flags, nx, ny, nw, nh, path, label, val, auto_id))\n"
    "  if collapse_children: return\n"
    "  try: cnt = node.get_child_count()\n"
    "  except Exception: cnt = 0\n"
    "  child_cap = 4096 if has_query else 256\n"
    "  for i in range(min(cnt, child_cap)):\n"
    "    if len(out) >= max_nodes or visited[0] >= max_visited or time.monotonic() > deadline: break\n"
    "    if node is app and i in others: continue\n"
    "    ch = node.get_child_at_index(i)\n"
    "    if ch: walk(ch, cur_idx, depth + (0 if is_wrapper else 1), f'{path}.{i}' if path else str(i), is_menu_bar)\n"
    "walk(app, 65535, 0, '')\n"
    "for p_idx, role, flags, nx, ny, nw, nh, path, label, val, auto_id in out:\n"
    "  print(f'{p_idx}\\t{role}\\t{flags}\\t{nx:.5f}\\t{ny:.5f}\\t{nw:.5f}\\t{nh:.5f}\\t{path}\\t{label}\\t{val}\\t{auto_id}')\n";

static bool atspi_exec_action(int32_t pid, const char *tree_path, const char *mode, const char *text_arg) {
    if (!atspi_is_available() || pid <= 0 || !tree_path || !tree_path[0]) return false;
    char py[256], pid_s[32];
    if (!find_in_path("python3", py, sizeof(py))) return false;
    snprintf(pid_s, sizeof(pid_s), "%d", pid);

    static const char *ACT_PY =
        "import sys\n"
        "pid, path, mode = int(sys.argv[1]), sys.argv[2], sys.argv[3]\n"
        "val = sys.argv[4] if len(sys.argv) > 4 else ''\n"
        "import gi; gi.require_version('Atspi','2.0'); from gi.repository import Atspi\n"
        "desktop = Atspi.get_desktop(0)\n"
        "app = None\n"
        "for i in range(desktop.get_child_count()):\n"
        "  c = desktop.get_child_at_index(i)\n"
        "  if c and c.get_process_id() == pid: app = c; break\n"
        "if not app: sys.exit(1)\n"
        "cur = app\n"
        "for seg in path.split('.'):\n"
        "  if not seg: continue\n"
        "  cur = cur.get_child_at_index(int(seg))\n"
        "  if not cur: sys.exit(1)\n"
        "if mode == 'press':\n"
        "  ai = cur.get_action_iface()\n"
        "  if ai and ai.get_n_actions() > 0 and ai.do_action(0): sys.exit(0)\n"
        "  sys.exit(1)\n"
        "elif mode == 'set_value':\n"
        "  ei = cur.get_editable_text_iface()\n"
        "  if not ei or not ei.set_text_contents(val): sys.exit(1)\n"
        "  if cur.get_role_name() == 'password text': sys.exit(0)\n"
        "  ti = cur.get_text_iface()\n"
        "  if ti and Atspi.Text.get_text(ti, 0, ti.get_character_count()) == val: sys.exit(0)\n"
        "  sys.exit(1)\n"
        "elif mode == 'insert':\n"
        "  ei = cur.get_editable_text_iface()\n"
        "  ti = cur.get_text_iface()\n"
        "  if ei:\n"
        "    pos = ti.get_caret_offset() if ti else 0\n"
        "    if pos < 0: pos = ti.get_character_count() if ti else 0\n"
        "    if ei.insert_text(pos, val, len(val)): sys.exit(0)\n"
        "  sys.exit(1)\n"
        "sys.exit(1)\n";

    char *argv[] = {
        py, "-c", (char *)ACT_PY, pid_s, (char *)tree_path, (char *)mode, (char *)(text_arg ? text_arg : ""), NULL
    };
    return run_argv_io_timeout(argv, NULL, NULL, 0, 1500, NULL, 256) >= 0;
}

int32_t cua_hal_read_ax_tree_ex(
    int32_t pid,
    uint32_t window_id,
    CuaRawNode *out,
    int32_t cap,
    int32_t max_depth,
    int32_t timeout_ms,
    const char *query
) {
    if (!out || cap <= 0 || pid <= 0) return 0;
    if (!atspi_is_available()) return 0;

    CuaWindowInfo info;
    memset(&info, 0, sizeof(info));
    if (window_id > 0) (void)cua_hal_get_window_info(window_id, &info);
    if (info.w <= 0.0f) info.w = 1280.0f;
    if (info.h <= 0.0f) info.h = 800.0f;

    char py[256], pid_s[32], wx[32], wy[32], ww[32], wh[32], cap_s[32], dep_s[32], to_s[32];
    if (!find_in_path("python3", py, sizeof(py))) return 0;
    snprintf(pid_s, sizeof(pid_s), "%d", pid);
    snprintf(wx, sizeof(wx), "%.2f", info.x);
    snprintf(wy, sizeof(wy), "%.2f", info.y);
    snprintf(ww, sizeof(ww), "%.2f", info.w);
    snprintf(wh, sizeof(wh), "%.2f", info.h);
    snprintf(cap_s, sizeof(cap_s), "%d", cap < ATSPI_CACHE_CAP ? cap : ATSPI_CACHE_CAP);
    snprintf(dep_s, sizeof(dep_s), "%d", max_depth > 0 ? max_depth : 16);
    snprintf(to_s, sizeof(to_s), "%d", timeout_ms > 0 ? timeout_ms : 450);

    char *argv[] = { py, "-c", (char *)ATSPI_DUMP_PY, pid_s, wx, wy, ww, wh, cap_s, dep_s, to_s, (char *)(query ? query : ""), info.title, NULL };
    uint8_t *buf = NULL;
    int32_t n = run_argv_io_timeout(argv, NULL, NULL, 0, (timeout_ms > 0 ? timeout_ms : 450) + 600, &buf, 256 * 1024);
    if (n <= 0 || !buf) return 0;

    g_atspi_cached_pid = pid;
    g_atspi_cached_wid = window_id;
    g_atspi_cached_cnt = 0;

    int32_t count = 0;
    char *save = NULL;
    for (char *line = strtok_r((char *)buf, "\n", &save); line && count < cap; line = strtok_r(NULL, "\n", &save)) {
        char *cols[11] = {0};
        int nc = 0;
        char *c = line;
        while (nc < 11) {
            cols[nc++] = c;
            char *tab = strchr(c, '\t');
            if (!tab) break;
            *tab = '\0';
            c = tab + 1;
        }
        if (nc < 9) continue;
        CuaRawNode node;
        memset(&node, 0, sizeof(node));
        node.parent_idx = (uint16_t)strtoul(cols[0], NULL, 10);
        node.role = (uint8_t)atoi(cols[1]);
        node.flags = (uint16_t)strtoul(cols[2], NULL, 10);
        node.x = (float)atof(cols[3]);
        node.y = (float)atof(cols[4]);
        node.w = (float)atof(cols[5]);
        node.h = (float)atof(cols[6]);
        node.native_id = fnv1a_str64(cols[7]);
        copy_str(node.label, (int32_t)sizeof(node.label), cols[8]);
        if (nc >= 10) copy_str(node.value, (int32_t)sizeof(node.value), cols[9]);
        if (nc >= 11) copy_str(node.automation_id, (int32_t)sizeof(node.automation_id), cols[10]);
        out[count++] = node;

        if (g_atspi_cached_cnt < ATSPI_CACHE_CAP) {
            AtspiCachedNode *cn = &g_atspi_cache[g_atspi_cached_cnt++];
            cn->native_id = node.native_id;
            copy_str(cn->tree_path, (int32_t)sizeof(cn->tree_path), cols[7]);
            cn->x = node.x; cn->y = node.y; cn->w = node.w; cn->h = node.h;
            cn->role = node.role;
        }
    }
    free(buf);
    return count;
}

int32_t cua_hal_read_ax_tree(int32_t pid, uint32_t window_id, CuaRawNode *out, int32_t cap, int32_t max_depth, int32_t timeout_ms) {
    return cua_hal_read_ax_tree_ex(pid, window_id, out, cap, max_depth, timeout_ms, NULL);
}

bool cua_hal_ax_press(int32_t pid, uint64_t native_id) {
    const AtspiCachedNode *cn = atspi_find_cached(pid, native_id);
    if (!cn) return false;
    return atspi_exec_action(pid, cn->tree_path, "press", "");
}

bool cua_hal_ax_set_value(int32_t pid, uint64_t native_id, const char *value) {
    const AtspiCachedNode *cn = atspi_find_cached(pid, native_id);
    if (!cn) return false;
    return atspi_exec_action(pid, cn->tree_path, "set_value", value ? value : "");
}

int32_t cua_hal_ax_click(int32_t pid, uint32_t window_id, uint64_t native_id, bool is_right, bool is_double, char *method_out, int32_t method_cap) {
    if (window_id && g_atspi_cached_wid != window_id) return CUA_ACT_STALE_REF;
    const AtspiCachedNode *cn = atspi_find_cached(pid, native_id);
    if (cn && !is_right && !is_double) {
        if (atspi_exec_action(pid, cn->tree_path, "press", "")) {
            copy_str(method_out, method_cap, "atspi2_action");
            return CUA_ACT_OK_VERIFIED;
        }
    }
    if (cn && cn->w > 0.0f && cn->h > 0.0f) {
        if (cua_hal_post_mouse_ex(pid, window_id, cn->x + cn->w * 0.5f, cn->y + cn->h * 0.5f, is_right, is_double, false, method_out, method_cap)) {
            return CUA_ACT_OK_UNVERIFIED;
        }
    }
    copy_str(method_out, method_cap, "");
    return CUA_ACT_FAILED;
}

int32_t cua_hal_ax_set_value_verified(int32_t pid, uint32_t window_id, uint64_t native_id, const char *value, bool clear_only, char *method_out, int32_t method_cap) {
    if (window_id && g_atspi_cached_wid != window_id) return CUA_ACT_STALE_REF;
    (void)window_id;
    const AtspiCachedNode *cn = atspi_find_cached(pid, native_id);
    if (cn && atspi_exec_action(pid, cn->tree_path, "set_value", clear_only ? "" : (value ? value : ""))) {
        copy_str(method_out, method_cap, "atspi2_text");
        return CUA_ACT_OK_VERIFIED;
    }
    copy_str(method_out, method_cap, "");
    return CUA_ACT_FAILED;
}

int32_t cua_hal_ax_select(int32_t pid, uint32_t window_id, uint64_t native_id, const char *option, char *method_out, int32_t method_cap) {
    (void)pid; (void)window_id; (void)native_id; (void)option;
    copy_str(method_out, method_cap, "");
    return CUA_ACT_FAILED;
}

int32_t cua_hal_ax_insert_text(int32_t pid, uint32_t window_id, uint64_t native_id, const char *text, int32_t mode, char *method_out, int32_t method_cap) {
    if (window_id && g_atspi_cached_wid != window_id) return CUA_ACT_STALE_REF;
    (void)window_id; (void)mode;
    const AtspiCachedNode *cn = atspi_find_cached(pid, native_id);
    if (cn && atspi_exec_action(pid, cn->tree_path, "insert", text ? text : "")) {
        copy_str(method_out, method_cap, "atspi2_insert");
        return CUA_ACT_OK_VERIFIED;
    }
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
    char wl[64];
    copy_str(method_out, method_cap, ok ? (detect_wayland(wl, sizeof(wl)) ? "wayland_scroll" : "x11_scroll") : "");
    return ok ? CUA_ACT_OK_UNVERIFIED : CUA_ACT_FAILED;
}

int32_t cua_hal_ax_scroll_to(int32_t pid, uint64_t native_id) { (void)pid; (void)native_id; return CUA_ACT_FAILED; }

int32_t cua_hal_ax_hover(int32_t pid, uint32_t window_id, uint64_t native_id, float norm_x, float norm_y) {
    (void)pid; (void)native_id;
    way_error = NULL;
    if (norm_x < 0 || norm_y < 0) {
        way_fail("This element's place isn't known. Take a screenshot and use x and y.");
        return CUA_ACT_FAILED;
    }
    LinuxRoutes r;
    linux_detect_routes(&r);
    if (r.input == LINUX_IN_WAYLAND) {
        bool ok = way_mouse(r.wm, pid, window_id, norm_x, norm_y, WAY_HOVER, false, 0, 0, 0);
        return ok ? CUA_ACT_OK_UNVERIFIED : CUA_ACT_FAILED;
    }
    CuaWindowInfo info;
    if (!cua_hal_get_window_info(window_id, &info)) return CUA_ACT_FAILED;
    int px = (int)(info.x + info.w * norm_x);
    int py = (int)(info.y + info.h * norm_y);

    if (r.input == LINUX_IN_UMBRIEL && umbriel_hover(&r, window_id, px, py)) {
        return CUA_ACT_OK_UNVERIFIED;
    }

    char tool[256];
    if (r.has_wayland) {
        if (find_in_path("ydotool", tool, sizeof(tool))) {
            char xs[32], ys[32];
            snprintf(xs, sizeof(xs), "%d", px);
            snprintf(ys, sizeof(ys), "%d", py);
            char *argv[] = { tool, "mousemove", "--absolute", "-x", xs, "-y", ys, NULL };
            if (run_argv_ok(argv, NULL)) return CUA_ACT_OK_UNVERIFIED;
        }
    }

    char xdot[256];
    if (!r.has_x11 || !find_in_path("xdotool", xdot, sizeof(xdot))) return CUA_ACT_FAILED;
    char xs[32], ys[32];
    snprintf(xs, sizeof(xs), "%d", px);
    snprintf(ys, sizeof(ys), "%d", py);
    char *argv[] = { xdot, "mousemove", "--sync", xs, ys, NULL };
    return run_argv_ok(argv, r.x11_display) ? CUA_ACT_OK_UNVERIFIED : CUA_ACT_FAILED;
}

int32_t cua_hal_ax_read_value(int32_t pid, uint64_t native_id, char *buf, int32_t cap) {
    (void)pid; (void)native_id;
    if (buf && cap > 0) buf[0] = '\0';
    return -1;
}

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
) {
    (void)window_id; (void)expected_role; (void)expected_label;
    (void)exp_x; (void)exp_y; (void)exp_w; (void)exp_h;
    (void)move_thresh; (void)resize_thresh; (void)check_hit_test;
    if (!out) return CUA_GUARD_UNSUPPORTED;
    memset(out, 0, sizeof(*out));
    const AtspiCachedNode *cn = atspi_find_cached(pid, native_id);
    if (!cn) {
        out->status = CUA_GUARD_GONE;
        copy_str(out->detail, sizeof(out->detail), "AT-SPI2 cached element not found");
        return out->status;
    }
    out->live_enabled = true;
    out->live_x = cn->x;
    out->live_y = cn->y;
    out->live_w = cn->w;
    out->live_h = cn->h;
    out->status = CUA_GUARD_OK;
    return out->status;
}

int32_t cua_hal_ax_invoke_menu(int32_t pid, const char *menu_path, char *err_out, int32_t err_cap) {
    (void)pid; (void)menu_path;
    copy_str(err_out, err_cap, "native menu bar is not available on Linux");
    return CUA_ACT_FAILED;
}

int32_t cua_hal_ax_invoke_shortcut(int32_t pid, uint32_t window_id, const char *key_char, uint32_t mods, char *method_out, int32_t method_cap) {
    (void)pid; (void)window_id; (void)key_char; (void)mods;
    if (method_out && method_cap > 0) method_out[0] = '\0';
    return CUA_ACT_FAILED;
}

bool cua_hal_close_window_or_app(int32_t pid, uint32_t window_id, bool close_app, char *err_out, int32_t err_cap) {
    copy_str(err_out, err_cap, "");
    if (close_app && pid > 1) {
        if (kill(pid, SIGTERM) == 0) return true;
        copy_str(err_out, err_cap, "failed to terminate process");
        return false;
    }
    LinuxRoutes r;
    linux_detect_routes(&r);
    if (r.wm == LINUX_WM_UMBRIEL && window_id > 0 && umbriel_close_window(&r, window_id)) {
        return true;
    }
    if (way_native(r.wm)) {
        WlWindowEntry e;
        if (way_target(r.wm, pid, window_id, &e) && way_control(r.wm, e.native_handle, true)) return true;
        copy_str(err_out, err_cap, "Could not close the target window.");
        return false;
    }
    const WlWindowEntry *wl_e = wl_find_cached(window_id);
    if (wl_e) {
        switch (wl_e->wm) {
        case LINUX_WM_UMBRIEL:
            if (r.has_umbriel && umbriel_close_window(&r, window_id)) return true;
            break;
        case LINUX_WM_NIRI:
            if (niri_close_window(wl_e)) return true;
            break;
        case LINUX_WM_KWIN:
            if (kwin_close_window(wl_e)) return true;
            break;
        default:
            break;
        }
    }
    char xdot[256], wid_s[32];
    if (window_id > 0 && r.has_x11 && find_in_path("xdotool", xdot, sizeof(xdot))) {
        snprintf(wid_s, sizeof(wid_s), "%u", window_id);
        char *argv[] = { xdot, "windowclose", wid_s, NULL };
        if (run_argv_ok(argv, r.x11_display)) return true;
    }
    copy_str(err_out, err_cap, "could not close window");
    return false;
}

// ── Window Capture (Umbriel / niri / KWin ScreenShot2 / GNOME / grim / X11) ──

static int32_t g_tmp_seq = 0;

static int32_t read_file_alloc_max(const char *path, size_t max_bytes, uint8_t **out_bytes) {
    if (out_bytes) *out_bytes = NULL;
    if (!path || !path[0]) return 0;
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (sz <= 0 || (size_t)sz > max_bytes) {
        fclose(f);
        return 0;
    }
    uint8_t *buf = (uint8_t *)malloc((size_t)sz);
    if (!buf || fread(buf, 1, (size_t)sz, f) != (size_t)sz) {
        if (buf) free(buf);
        fclose(f);
        return 0;
    }
    fclose(f);
    if (out_bytes) *out_bytes = buf; else free(buf);
    return (int32_t)sz;
}

static int32_t convert_image_file_to_jpeg(const char *src_path, int32_t max_dim, int32_t quality, uint8_t **out_bytes) {
    if (out_bytes) *out_bytes = NULL;
    if (!src_path || !src_path[0]) return 0;

    // If file is already JPEG (0xFF 0xD8), read directly.
    FILE *peek = fopen(src_path, "rb");
    if (!peek) return 0;
    uint8_t hdr[2] = {0, 0};
    bool is_jpg = (fread(hdr, 1, 2, peek) == 2 && hdr[0] == 0xFF && hdr[1] == 0xD8);
    fclose(peek);
    if (is_jpg) {
        return read_file_alloc_max(src_path, 6 * 1024 * 1024, out_bytes);
    }

    char q_s[16], geom[32], tool[256];
    snprintf(q_s, sizeof(q_s), "%d", quality);
    snprintf(geom, sizeof(geom), "%dx%d>", max_dim, max_dim);

    if (find_in_path("convert", tool, sizeof(tool))) {
        char *argv[] = { tool, (char *)src_path, "-resize", geom, "-quality", q_s, "jpeg:-", NULL };
        uint8_t *buf = NULL;
        int32_t n = run_argv_io_timeout(argv, NULL, NULL, 0, 5000, &buf, 6 * 1024 * 1024);
        if (n > 0 && buf) {
            if (out_bytes) *out_bytes = buf; else free(buf);
            return n;
        }
    }
    if (find_in_path("python3", tool, sizeof(tool))) {
        static const char *conv_py =
            "import sys, io\n"
            "from PIL import Image\n"
            "im = Image.open(sys.argv[1]).convert('RGB')\n"
            "md = int(sys.argv[2])\n"
            "if md > 0: im.thumbnail((md, md))\n"
            "buf = io.BytesIO()\n"
            "im.save(buf, format='JPEG', quality=int(sys.argv[3]))\n"
            "sys.stdout.buffer.write(buf.getvalue())\n";
        char md_s[16];
        snprintf(md_s, sizeof(md_s), "%d", max_dim);
        char *argv[] = { tool, "-c", (char *)conv_py, (char *)src_path, md_s, q_s, NULL };
        uint8_t *buf = NULL;
        int32_t n = run_argv_io_timeout(argv, NULL, NULL, 0, 5000, &buf, 6 * 1024 * 1024);
        if (n > 0 && buf) {
            if (out_bytes) *out_bytes = buf; else free(buf);
            return n;
        }
    }
    return 0;
}

static int32_t niri_capture_window_jpeg(
    const CuaWindowInfo *info,
    const WlWindowEntry *wl_e,
    int32_t max_dim,
    int32_t quality,
    uint8_t **out_bytes,
    int32_t *out_w,
    int32_t *out_h
) {
    char q_s[16], grim[256], niri[256];
    snprintf(q_s, sizeof(q_s), "%d", quality);

    // 1. Tiled window / multi-output capture via `grim` using niri's logical coordinates.
    if (find_in_path("grim", grim, sizeof(grim))) {
        if (info->w >= 40.0f && info->h >= 30.0f && (!wl_e || wl_e->tile_visible)) {
            char region[96];
            snprintf(region, sizeof(region), "%d,%d %dx%d", (int)info->x, (int)info->y, (int)info->w, (int)info->h);
            char *argv[] = { grim, "-g", region, "-t", "jpeg", "-q", q_s, "-", NULL };
            uint8_t *buf = NULL;
            int32_t n = run_argv_io_timeout(argv, NULL, NULL, 0, 5000, &buf, 6 * 1024 * 1024);
            if (n > 0 && buf) {
                if (out_bytes) *out_bytes = buf; else free(buf);
                if (out_w) *out_w = (int32_t)info->w;
                if (out_h) *out_h = (int32_t)info->h;
                return n;
            }
        }
        // Multi-output fallback: capture the window's specific niri output (`grim -o <output>`).
        if (wl_e && wl_e->output_name[0]) {
            char *argv[] = { grim, "-o", (char *)wl_e->output_name, "-t", "jpeg", "-q", q_s, "-", NULL };
            uint8_t *buf = NULL;
            int32_t n = run_argv_io_timeout(argv, NULL, NULL, 0, 5000, &buf, 6 * 1024 * 1024);
            if (n > 0 && buf) {
                if (out_bytes) *out_bytes = buf; else free(buf);
                if (out_w) *out_w = (int32_t)info->w;
                if (out_h) *out_h = (int32_t)info->h;
                return n;
            }
        }
    }

    // 2. Native niri action screenshot fallback (`niri msg action screenshot-window`).
    if (wl_e && wl_e->native_handle[0] && find_in_path("niri", niri, sizeof(niri))) {
        char tmp_path[128];
        snprintf(tmp_path, sizeof(tmp_path), "/tmp/diri-cua-niri-%d-%d.png", (int)getpid(), ++g_tmp_seq);
        char *argv[] = {
            niri, "msg", "action", "screenshot-window",
            "--id", (char *)wl_e->native_handle,
            "--path", tmp_path, NULL
        };
        if (run_argv_ok(argv, NULL)) {
            int32_t n = convert_image_file_to_jpeg(tmp_path, max_dim, quality, out_bytes);
            unlink(tmp_path);
            if (n > 0) {
                if (out_w) *out_w = (int32_t)info->w;
                if (out_h) *out_h = (int32_t)info->h;
                return n;
            }
        }
        unlink(tmp_path);
    }
    return 0;
}

// KDE KWin Wayland capture via `org.kde.KWin.ScreenShot2` D-Bus FD interface,
// with fallbacks to `spectacle -b -n -o` and Plasma 5 `qdbus` `/Screenshot`.
static int32_t kwin_capture_window_jpeg(
    const CuaWindowInfo *info,
    int32_t max_dim,
    int32_t quality,
    uint8_t **out_bytes,
    int32_t *out_w,
    int32_t *out_h
) {
    char py[256];
    if (find_in_path("python3", py, sizeof(py))) {
        static const char *kwin_ss2_py =
            "import os, sys, io\n"
            "x, y, w, h, md, q = map(int, sys.argv[1:7])\n"
            "try:\n"
            "  import gi; gi.require_version('Gio','2.0'); from gi.repository import Gio, GLib\n"
            "except Exception:\n"
            "  sys.exit(1)\n"
            "bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)\n"
            "r_fd, w_fd = os.pipe()\n"
            "fd_list = Gio.UnixFDList.new()\n"
            "idx = fd_list.append(w_fd)\n"
            "os.close(w_fd)\n"
            "opts = {'include-cursor': GLib.Variant('b', False), 'include-decoration': GLib.Variant('b', False)}\n"
            "try:\n"
            "  if w >= 40 and h >= 30:\n"
            "    res, _ = bus.call_with_unix_fd_list_sync(\n"
            "      'org.kde.KWin.ScreenShot2', '/org/kde/KWin/ScreenShot2', 'org.kde.KWin.ScreenShot2',\n"
            "      'CaptureArea', GLib.Variant('(iiuua{sv}h)', (x, y, w, h, opts, idx)),\n"
            "      GLib.VariantType('(a{sv})'), Gio.DBusCallFlags.NONE, 4000, fd_list, None)\n"
            "  else:\n"
            "    res, _ = bus.call_with_unix_fd_list_sync(\n"
            "      'org.kde.KWin.ScreenShot2', '/org/kde/KWin/ScreenShot2', 'org.kde.KWin.ScreenShot2',\n"
            "      'CaptureWorkspace', GLib.Variant('(a{sv}h)', (opts, idx)),\n"
            "      GLib.VariantType('(a{sv})'), Gio.DBusCallFlags.NONE, 4000, fd_list, None)\n"
            "except Exception:\n"
            "  os.close(r_fd)\n"
            "  sys.exit(1)\n"
            "meta = res.unpack()[0]\n"
            "iw, ih, stride = int(meta.get('width', w)), int(meta.get('height', h)), int(meta.get('stride', w * 4))\n"
            "chunks = []\n"
            "while True:\n"
            "  b = os.read(r_fd, 65536)\n"
            "  if not b: break\n"
            "  chunks.append(b)\n"
            "os.close(r_fd)\n"
            "raw = b''.join(chunks)\n"
            "if len(raw) < stride * ih or iw <= 0 or ih <= 0: sys.exit(1)\n"
            "from PIL import Image\n"
            "im = Image.frombytes('RGBA', (iw, ih), raw, 'raw', 'BGRA', stride, 1).convert('RGB')\n"
            "if md > 0: im.thumbnail((md, md))\n"
            "out = io.BytesIO()\n"
            "im.save(out, format='JPEG', quality=q)\n"
            "sys.stdout.buffer.write(out.getvalue())\n";
        char xs[16], ys[16], ws[16], hs[16], mds[16], qs[16];
        snprintf(xs, sizeof(xs), "%d", (int)info->x);
        snprintf(ys, sizeof(ys), "%d", (int)info->y);
        snprintf(ws, sizeof(ws), "%d", (int)info->w);
        snprintf(hs, sizeof(hs), "%d", (int)info->h);
        snprintf(mds, sizeof(mds), "%d", max_dim);
        snprintf(qs, sizeof(qs), "%d", quality);
        char *argv[] = { py, "-c", (char *)kwin_ss2_py, xs, ys, ws, hs, mds, qs, NULL };
        uint8_t *buf = NULL;
        int32_t n = run_argv_io_timeout(argv, NULL, NULL, 0, 5000, &buf, 6 * 1024 * 1024);
        if (n > 2 && buf && buf[0] == 0xFF && buf[1] == 0xD8) {
            if (out_bytes) *out_bytes = buf; else free(buf);
            if (out_w) *out_w = (int32_t)info->w;
            if (out_h) *out_h = (int32_t)info->h;
            return n;
        }
        if (buf) free(buf);
    }

    // Fallback 2: KDE `spectacle` (native ScreenShot2 client).
    char spec[256];
    if (find_in_path("spectacle", spec, sizeof(spec))) {
        char tmp_path[128];
        snprintf(tmp_path, sizeof(tmp_path), "/tmp/diri-cua-kwin-%d-%d.jpg", (int)getpid(), ++g_tmp_seq);
        char *argv[] = { spec, "-b", "-n", "-a", "-o", tmp_path, NULL };
        if (run_argv_ok(argv, NULL)) {
            int32_t n = convert_image_file_to_jpeg(tmp_path, max_dim, quality, out_bytes);
            unlink(tmp_path);
            if (n > 0) {
                if (out_w) *out_w = (int32_t)info->w;
                if (out_h) *out_h = (int32_t)info->h;
                return n;
            }
        }
        unlink(tmp_path);
    }

    // Fallback 3: `qdbus6` / `qdbus` Plasma 5 `org.kde.KWin /Screenshot`.
    char qdbus[256];
    if (find_qdbus_bin(qdbus, sizeof(qdbus))) {
        char *argv[] = { qdbus, "org.kde.KWin", "/Screenshot", "screenshotFullscreen", NULL };
        uint8_t *pbuf = NULL;
        int32_t pn = run_argv_io_timeout(argv, NULL, NULL, 0, 4000, &pbuf, 1024);
        if (pn > 0 && pbuf) {
            char *path = (char *)pbuf;
            size_t pl = strlen(path);
            while (pl > 0 && (path[pl - 1] == '\n' || path[pl - 1] == '\r' || path[pl - 1] == ' ')) path[--pl] = '\0';
            if (path[0] == '/') {
                int32_t n = convert_image_file_to_jpeg(path, max_dim, quality, out_bytes);
                unlink(path);
                free(pbuf);
                if (n > 0) {
                    if (out_w) *out_w = (int32_t)info->w;
                    if (out_h) *out_h = (int32_t)info->h;
                    return n;
                }
            } else {
                free(pbuf);
            }
        }
    }
    return 0;
}

static int32_t gnome_capture_window_jpeg(
    const CuaWindowInfo *info,
    int32_t max_dim,
    int32_t quality,
    uint8_t **out_bytes,
    int32_t *out_w,
    int32_t *out_h
) {
    char tmp_path[128];
    snprintf(tmp_path, sizeof(tmp_path), "/tmp/diri-cua-gnome-%d-%d.png", (int)getpid(), ++g_tmp_seq);

    char gdbus[256];
    if (find_in_path("gdbus", gdbus, sizeof(gdbus))) {
        char xs[16], ys[16], ws[16], hs[16];
        snprintf(xs, sizeof(xs), "%d", (int)info->x);
        snprintf(ys, sizeof(ys), "%d", (int)info->y);
        snprintf(ws, sizeof(ws), "%d", (int)info->w);
        snprintf(hs, sizeof(hs), "%d", (int)info->h);
        char *argv[] = {
            gdbus, "call", "--session",
            "--dest", "org.gnome.Shell.Screenshot",
            "--object-path", "/org/gnome/Shell/Screenshot",
            "--method", "org.gnome.Shell.Screenshot.ScreenshotArea",
            xs, ys, ws, hs, "false", tmp_path, NULL
        };
        if (run_argv_ok(argv, NULL)) {
            int32_t n = convert_image_file_to_jpeg(tmp_path, max_dim, quality, out_bytes);
            unlink(tmp_path);
            if (n > 0) {
                if (out_w) *out_w = (int32_t)info->w;
                if (out_h) *out_h = (int32_t)info->h;
                return n;
            }
        }
        unlink(tmp_path);
    }

    char gshot[256];
    if (find_in_path("gnome-screenshot", gshot, sizeof(gshot))) {
        char *argv[] = { gshot, "-w", "-f", tmp_path, NULL };
        if (run_argv_ok(argv, NULL)) {
            int32_t n = convert_image_file_to_jpeg(tmp_path, max_dim, quality, out_bytes);
            unlink(tmp_path);
            if (n > 0) {
                if (out_w) *out_w = (int32_t)info->w;
                if (out_h) *out_h = (int32_t)info->h;
                return n;
            }
        }
        unlink(tmp_path);
    }
    return 0;
}

int32_t cua_hal_capture_window_jpeg(
    uint32_t window_id,
    int32_t max_dim,
    int32_t quality,
    const CuaSomBox *som_boxes,
    int32_t som_count,
    uint8_t **out_bytes,
    int32_t *out_w,
    int32_t *out_h
) {
    (void)som_boxes; (void)som_count;
    if (out_bytes) *out_bytes = NULL;
    if (out_w) *out_w = 0;
    if (out_h) *out_h = 0;

    int q = quality > 0 && quality <= 100 ? quality : 72;
    int mdim = max_dim > 0 ? max_dim : 1280;
    char q_s[16];
    snprintf(q_s, sizeof(q_s), "%d", q);

    LinuxRoutes r;
    linux_detect_routes(&r);
    if (r.capture == LINUX_CAP_WAYLAND) {
#ifndef DIRI_ROUTES_ONLY
        return way_image(r.wm, window_id, mdim, q, out_bytes, out_w, out_h, NULL);
#else
        return 0;
#endif
    }
    CuaWindowInfo info;
    if (!cua_hal_get_window_info(window_id, &info)) return 0;

    const WlWindowEntry *wl_e = wl_find_cached(window_id);

    // Primary capture route chosen by LinuxRoutes.
    switch (r.capture) {
    case LINUX_CAP_UMBRIEL: {
        int32_t n = umbriel_capture_jpeg(&r, &info, mdim, q, out_bytes, out_w, out_h);
        if (n > 0) return n;
        break;
    }
    case LINUX_CAP_NIRI: {
        int32_t n = niri_capture_window_jpeg(&info, wl_e, mdim, q, out_bytes, out_w, out_h);
        if (n > 0) return n;
        break;
    }
    case LINUX_CAP_KWIN_DBUS: {
        int32_t n = kwin_capture_window_jpeg(&info, mdim, q, out_bytes, out_w, out_h);
        if (n > 0) return n;
        break;
    }
    case LINUX_CAP_GNOME_DBUS: {
        int32_t n = gnome_capture_window_jpeg(&info, mdim, q, out_bytes, out_w, out_h);
        if (n > 0) return n;
        break;
    }
    default:
        break;
    }

    // Generic Wayland capture fallback via `grim`.
    char grim[256];
    if (r.has_wayland && find_in_path("grim", grim, sizeof(grim))) {
        char region[96];
        snprintf(region, sizeof(region), "%d,%d %dx%d", (int)info.x, (int)info.y, (int)info.w, (int)info.h);
        char *argv[] = { grim, "-g", region, "-t", "jpeg", "-q", q_s, "-", NULL };
        uint8_t *buf = NULL;
        int32_t n = run_argv_io_timeout(argv, NULL, NULL, 0, 5000, &buf, 6 * 1024 * 1024);
        if (n > 0 && buf) {
            if (out_bytes) *out_bytes = buf; else free(buf);
            if (out_w) *out_w = (int32_t)info.w;
            if (out_h) *out_h = (int32_t)info.h;
            return n;
        }
    }

    // X11 / Xvfb capture via ImageMagick `import`.
    char imp[256], wid_s[32], geom[32];
    if (!r.has_x11) return 0;
    if (find_in_path("import", imp, sizeof(imp))) {
        snprintf(wid_s, sizeof(wid_s), "%u", window_id);
        snprintf(geom, sizeof(geom), "%dx%d>", mdim, mdim);
        char *argv[] = { imp, "-window", wid_s, "-resize", geom, "-quality", q_s, "jpeg:-", NULL };
        uint8_t *buf = NULL;
        int32_t n = run_argv_io_timeout(argv, r.x11_display, NULL, 0, 6000, &buf, 6 * 1024 * 1024);
        if (n > 0 && buf) {
            if (out_bytes) *out_bytes = buf; else free(buf);
            if (out_w) *out_w = (int32_t)info.w;
            if (out_h) *out_h = (int32_t)info.h;
            return n;
        }
    }

    // X11 fallback via `scrot`.
    char scrot[256];
    if (find_in_path("scrot", scrot, sizeof(scrot))) {
        char tmp_path[128], area[96];
        snprintf(tmp_path, sizeof(tmp_path), "/tmp/diri-cua-cap-%d-%d.jpg", (int)getpid(), ++g_tmp_seq);
        snprintf(area, sizeof(area), "%d,%d,%d,%d", (int)info.x, (int)info.y, (int)info.w, (int)info.h);
        char *argv[] = { scrot, "-a", area, "-q", q_s, "-o", tmp_path, NULL };
        if (run_argv_ok(argv, r.x11_display)) {
            int32_t n = read_file_alloc_max(tmp_path, 6 * 1024 * 1024, out_bytes);
            unlink(tmp_path);
            if (n > 0) {
                if (out_w) *out_w = (int32_t)info.w;
                if (out_h) *out_h = (int32_t)info.h;
                return n;
            }
        }
        unlink(tmp_path);
    }

    return 0;
}

static int32_t parse_tesseract_tsv(
    char *tsv,
    int32_t img_w,
    int32_t img_h,
    float crop_x,
    float crop_y,
    float crop_w,
    float crop_h,
    CuaRawNode *out,
    int32_t cap
) {
    if (!tsv || img_w <= 0 || img_h <= 0 || !out || cap <= 0) return 0;

    int32_t count = 0;
    int cur_block = -1, cur_par = -1, cur_line = -1;
    int lx0 = 0, ly0 = 0, lx1 = 0, ly1 = 0;
    char ltext[160] = {0};

    #define FLUSH_OCR_LINE() do { \
        if (ltext[0] && count < cap) { \
            float nx = (float)lx0 / (float)img_w; \
            float ny = (float)ly0 / (float)img_h; \
            float nw = (float)(lx1 - lx0) / (float)img_w; \
            float nh = (float)(ly1 - ly0) / (float)img_h; \
            float cx = nx + nw * 0.5f, cy = ny + nh * 0.5f; \
            if (cx >= crop_x && cx <= crop_x + crop_w && cy >= crop_y && cy <= crop_y + crop_h) { \
                CuaRawNode nd; \
                memset(&nd, 0, sizeof(nd)); \
                nd.parent_idx = 0xFFFF; \
                nd.role = CUA_ROLE_STATIC_TEXT; \
                nd.flags = CUA_FLAG_OCR_DERIVED | CUA_FLAG_ENABLED; \
                nd.x = nx < 0.0f ? 0.0f : (nx > 1.0f ? 1.0f : nx); \
                nd.y = ny < 0.0f ? 0.0f : (ny > 1.0f ? 1.0f : ny); \
                nd.w = nw < 0.0f ? 0.0f : (nw > 1.0f ? 1.0f : nw); \
                nd.h = nh < 0.0f ? 0.0f : (nh > 1.0f ? 1.0f : nh); \
                copy_str(nd.label, (int32_t)sizeof(nd.label), ltext); \
                char key[200]; \
                snprintf(key, sizeof(key), "%d:%d:%s", lx0, ly0, ltext); \
                nd.native_id = fnv1a_str64(key); \
                out[count++] = nd; \
            } \
        } \
        ltext[0] = '\0'; \
    } while (0)

    char *save = NULL;
    bool first = true;
    for (char *line = strtok_r(tsv, "\r\n", &save); line; line = strtok_r(NULL, "\r\n", &save)) {
        if (first) { first = false; continue; } // header row
        char *cols[12] = {0};
        int nc = 0;
        char *c = line;
        while (nc < 12) {
            cols[nc++] = c;
            char *tab = strchr(c, '\t');
            if (!tab) break;
            *tab = '\0';
            c = tab + 1;
        }
        if (nc < 12) continue;
        int level = atoi(cols[0]);
        if (level != 5) continue; // word level
        float conf = (float)atof(cols[10]);
        const char *txt = cols[11];
        while (*txt == ' ' || *txt == '\t') txt++;
        if (conf < 25.0f || !txt[0]) continue;

        int blk = atoi(cols[2]);
        int par = atoi(cols[3]);
        int ln  = atoi(cols[4]);
        int x = atoi(cols[6]);
        int y = atoi(cols[7]);
        int w = atoi(cols[8]);
        int h = atoi(cols[9]);
        if (w <= 0 || h <= 0) continue;

        if (blk != cur_block || par != cur_par || ln != cur_line || strlen(ltext) + strlen(txt) + 2 >= sizeof(ltext)) {
            FLUSH_OCR_LINE();
            cur_block = blk; cur_par = par; cur_line = ln;
            lx0 = x; ly0 = y; lx1 = x + w; ly1 = y + h;
            copy_str(ltext, (int32_t)sizeof(ltext), txt);
        } else {
            if (x < lx0) lx0 = x;
            if (y < ly0) ly0 = y;
            if (x + w > lx1) lx1 = x + w;
            if (y + h > ly1) ly1 = y + h;
            size_t cur_len = strlen(ltext);
            if (cur_len + 1 + strlen(txt) < sizeof(ltext)) {
                ltext[cur_len] = ' ';
                strcpy(ltext + cur_len + 1, txt);
            }
        }
    }
    FLUSH_OCR_LINE();
    #undef FLUSH_OCR_LINE
    return count;
}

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
) {
    if (!out || cap <= 0 || window_id == 0) return 0;
    char tess[256];
    if (!find_in_path("tesseract", tess, sizeof(tess))) return 0;

    int32_t max_dim = max_w > max_h ? max_w : max_h;
    if (max_dim <= 0) max_dim = 1280;
    uint8_t *jpg = NULL;
    int32_t img_w = 0, img_h = 0;
    int32_t jlen = cua_hal_capture_window_jpeg(window_id, max_dim, 85, NULL, 0, &jpg, &img_w, &img_h);
    if (jlen <= 0 || !jpg) return 0;

    char tmp_path[128];
    snprintf(tmp_path, sizeof(tmp_path), "/tmp/diri-cua-ocr-%d-%d.jpg", (int)getpid(), ++g_tmp_seq);
    int fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) {
        free(jpg);
        return 0;
    }
    ssize_t wr = write(fd, jpg, (size_t)jlen);
    close(fd);
    free(jpg);
    if (wr != (ssize_t)jlen) {
        unlink(tmp_path);
        return 0;
    }

    char *argv[] = { tess, tmp_path, "stdout", "--psm", "6", "tsv", NULL };
    uint8_t *tsv = NULL;
    int32_t tlen = run_argv_io_timeout(argv, NULL, NULL, 0, 8000, &tsv, 512 * 1024);
    unlink(tmp_path);
    if (tlen <= 0 || !tsv) return 0;

    // Parse actual JPEG SOF dimensions if resized, else use reported img_w/img_h.
    int32_t nodes = parse_tesseract_tsv((char *)tsv, img_w, img_h, crop_x, crop_y, crop_w, crop_h, out, cap);
    free(tsv);
    return nodes;
}

int32_t cua_hal_capture_window_ocr(uint32_t window_id, int32_t max_w, int32_t max_h, CuaRawNode *out, int32_t cap) {
    return cua_hal_capture_window_ocr_region(window_id, max_w, max_h, 0.0f, 0.0f, 1.0f, 1.0f, out, cap);
}

int32_t cua_hal_capture_window_ocr_region_fast(uint32_t window_id, int32_t max_w, int32_t max_h, float crop_x, float crop_y, float crop_w, float crop_h, CuaRawNode *out, int32_t cap) {
    return cua_hal_capture_window_ocr_region(window_id, max_w, max_h, crop_x, crop_y, crop_w, crop_h, out, cap);
}

int32_t cua_hal_capture_window_jpeg_region(
    uint32_t window_id, int32_t max_dim, int32_t quality,
    float crop_x, float crop_y, float crop_w, float crop_h, bool trim_canvas,
    const CuaSomBox *som_boxes, int32_t som_count, uint8_t **out_bytes, int32_t *out_w, int32_t *out_h
) {
    (void)crop_x; (void)crop_y; (void)crop_w; (void)crop_h; (void)trim_canvas;
    return cua_hal_capture_window_jpeg(window_id, max_dim, quality, som_boxes, som_count, out_bytes, out_w, out_h);
}

int32_t cua_hal_capture_window_filmstrip_jpeg(
    uint32_t window_id, int32_t max_width, int32_t quality,
    float crop_x, float crop_y, float crop_w, float crop_h, bool trim_canvas,
    int32_t frame_count, int32_t interval_ms, uint8_t **out_bytes, int32_t *out_w, int32_t *out_h
) {
    (void)frame_count; (void)interval_ms;
    return cua_hal_capture_window_jpeg_region(window_id, max_width, quality, crop_x, crop_y, crop_w, crop_h, trim_canvas, NULL, 0, out_bytes, out_w, out_h);
}

bool cua_hal_get_mirror_phone_rect(uint32_t window_id, float *out_x, float *out_y, float *out_w, float *out_h) {
    (void)window_id; (void)out_x; (void)out_y; (void)out_w; (void)out_h;
    return false;
}

uint64_t cua_hal_window_frame_hash(uint32_t window_id, float crop_x, float crop_y, float crop_w, float crop_h) {
    (void)window_id; (void)crop_x; (void)crop_y; (void)crop_w; (void)crop_h;
    return 0;
}

bool cua_hal_capture_micro_crop(uint32_t window_id, float norm_x, float norm_y, int32_t crop_px, CuaMicroCrop *out) {
    (void)window_id; (void)norm_x; (void)norm_y; (void)crop_px;
    if (out) memset(out, 0, sizeof(*out));
    return false;
}

int32_t cua_hal_capture_micro_crops_batch(
    uint32_t window_id,
    const float *norm_xs,
    const float *norm_ys,
    int32_t count,
    int32_t crop_px,
    CuaMicroCrop *out
) {
    (void)window_id; (void)norm_xs; (void)norm_ys; (void)crop_px;
    if (out && count > 0) memset(out, 0, (size_t)count * sizeof(CuaMicroCrop));
    return 0;
}

void cua_hal_warm_ocr_async(void) {}

void cua_hal_free_bytes(uint8_t *ptr) {
    if (ptr) free(ptr);
}

// ── Clipboard & PDF Extraction ───────────────────────────────────────────────

int32_t cua_hal_clipboard_read(uint8_t **out_text, uint8_t **out_html, int32_t *out_html_len) {
    if (out_text) *out_text = NULL;
    if (out_html) *out_html = NULL;
    if (out_html_len) *out_html_len = 0;

    char wl[64], tool[256];
    if (detect_wayland(wl, sizeof(wl)) && find_in_path("wl-paste", tool, sizeof(tool))) {
        char *argv[] = { tool, "--no-newline", NULL };
        uint8_t *buf = NULL;
        int32_t n = run_argv_io_timeout(argv, NULL, NULL, 0, 2000, &buf, 256 * 1024);
        if (n > 0 && buf) {
            if (out_text) *out_text = buf; else free(buf);
            return n;
        }
    }

    char disp[64];
    if (!detect_display(disp, sizeof(disp))) return 0;
    if (find_in_path("xclip", tool, sizeof(tool))) {
        char *argv[] = { tool, "-o", "-selection", "clipboard", NULL };
        uint8_t *buf = NULL;
        int32_t n = run_argv_io_timeout(argv, disp, NULL, 0, 2000, &buf, 256 * 1024);
        if (n > 0 && buf) {
            if (out_text) *out_text = buf; else free(buf);
            return n;
        }
    }
    if (find_in_path("xsel", tool, sizeof(tool))) {
        char *argv[] = { tool, "-ob", NULL };
        uint8_t *buf = NULL;
        int32_t n = run_argv_io_timeout(argv, disp, NULL, 0, 2000, &buf, 256 * 1024);
        if (n > 0 && buf) {
            if (out_text) *out_text = buf; else free(buf);
            return n;
        }
    }
    return 0;
}

bool cua_hal_clipboard_write(const char *utf8_text) {
    if (!utf8_text) utf8_text = "";
    size_t len = strlen(utf8_text);

    char wl[64], tool[256];
    if (detect_wayland(wl, sizeof(wl)) && find_in_path("wl-copy", tool, sizeof(tool))) {
        char *argv[] = { tool, NULL };
        return run_argv_io_timeout(argv, NULL, (const uint8_t *)utf8_text, len, 2000, NULL, 256) >= 0;
    }

    char disp[64];
    if (!detect_display(disp, sizeof(disp))) return false;
    if (find_in_path("xsel", tool, sizeof(tool))) {
        char *argv[] = { tool, "-ib", NULL };
        if (run_argv_io_timeout(argv, disp, (const uint8_t *)utf8_text, len, 2000, NULL, 256) >= 0) return true;
    }
    if (find_in_path("xclip", tool, sizeof(tool))) {
        char *argv[] = { tool, "-i", "-selection", "clipboard", NULL };
        // Note: xclip forks to serve selection; pipe close completes quickly if -loops 1 or stdin closes.
        if (run_argv_io_timeout(argv, disp, (const uint8_t *)utf8_text, len, 1500, NULL, 256) >= 0) return true;
    }
    return false;
}

bool cua_hal_paste_files(int32_t pid, uint32_t window_id, const char *const *paths, int32_t count, bool physical_keycode_only) {
    (void)pid; (void)window_id; (void)paths; (void)count; (void)physical_keycode_only;
    return false;
}

// The clipboard belongs to the seat too: from reading it to putting it back, no other agent types.
static bool way_paste(LinuxWmRoute wm, int32_t pid, uint32_t window_id, const char *text) {
    WlWindowEntry e;
    char tool[256];
    if (!way_target(wm, pid, window_id, &e) || !e.tile_visible || !find_in_path("wl-paste", tool, sizeof(tool)) ||
        !find_in_path("wl-copy", tool, sizeof(tool))) return false;
    int seat = way_seat_begin();
    uint8_t *prev = NULL, *now = NULL;
    bool ok = false;
    if (seat != -2) {
        int32_t n = cua_hal_clipboard_read(&prev, NULL, NULL);
        // Fall back to typing if the current selection cannot be restored.
        if (prev && n > 0 && n < 256 * 1024 && !memchr(prev, 0, (size_t)n) && cua_hal_clipboard_write(text)) {
            ok = way_keys_locked(wm, pid, window_id, NULL, "v", 2 /* Ctrl */, NULL, 0);
            usleep(40000);
            // Unless the person copied something meanwhile.
            n = cua_hal_clipboard_read(&now, NULL, NULL);
            if (now && n == (int32_t)strlen(text) && !memcmp(now, text, (size_t)n)) (void)cua_hal_clipboard_write((const char *)prev);
        }
    }
    free(prev);
    free(now);
    way_action_end(seat);
    return ok;
}

bool cua_hal_paste_text(int32_t pid, uint32_t window_id, const char *utf8_text, bool physical_keycode_only) {
    if (!utf8_text) return false;
    uint8_t *prev = NULL;
    LinuxRoutes routes;
    linux_detect_routes(&routes);
    if (way_native(routes.wm)) return way_paste(routes.wm, pid, window_id, utf8_text);
    int32_t prev_len = cua_hal_clipboard_read(&prev, NULL, NULL);
    if (!cua_hal_clipboard_write(utf8_text)) {
        if (prev) free(prev);
        return false;
    }
    bool ok = cua_hal_post_key_named(pid, window_id, "v", 2 /* Ctrl */, physical_keycode_only, NULL, 0);
    if (prev && prev_len >= 0) {
        usleep(40000);
        (void)cua_hal_clipboard_write((const char *)prev);
        free(prev);
    }
    return ok;
}

int32_t cua_hal_extract_pdf_text(const char *path_or_url, uint8_t **out_text, int32_t max_chars) {
    if (out_text) *out_text = NULL;
    if (!path_or_url || !path_or_url[0]) return 0;
    if (strncmp(path_or_url, "http://", 7) == 0 || strncmp(path_or_url, "https://", 8) == 0) return 0;
    char pdf[256];
    if (!find_in_path("pdftotext", pdf, sizeof(pdf))) return 0;
    size_t limit = max_chars > 0 ? (size_t)max_chars : 32000;
    char *argv[] = { pdf, "-layout", (char *)path_or_url, "-", NULL };
    uint8_t *buf = NULL;
    int32_t n = run_argv_io_timeout(argv, NULL, NULL, 0, 8000, &buf, limit);
    if (n <= 0 || !buf) return 0;
    if (out_text) *out_text = buf; else free(buf);
    return n;
}

// ── Targeted Input (Umbriel IPC + Wayland + X11) ──────

bool cua_hal_post_mouse_ex(
    int32_t pid,
    uint32_t window_id,
    float norm_x,
    float norm_y,
    bool is_right,
    bool is_double,
    bool is_chromium,
    char *method_out,
    int32_t method_cap
) {
    (void)pid; (void)is_chromium;
    way_error = NULL;
    if (norm_x < 0 || norm_y < 0) return way_fail("This element's place isn't known. Take a screenshot and use x and y.");
    LinuxRoutes r;
    linux_detect_routes(&r);
    if (r.input == LINUX_IN_WAYLAND) {
        bool ok = way_mouse(r.wm, pid, window_id, norm_x, norm_y, is_right ? WAY_RIGHT : WAY_CLICK, is_double, 0, 0, 0);
        copy_str(method_out, method_cap, ok ? "wayland_pointer" : cua_linux_input_error());
        return ok;
    }
    CuaWindowInfo info;
    if (!cua_hal_get_window_info(window_id, &info)) return false;
    int px = (int)(info.x + info.w * norm_x);
    int py = (int)(info.y + info.h * norm_y);


    // 1. Dedicated Umbriel IPC socket backend.
    if (r.input == LINUX_IN_UMBRIEL && umbriel_post_mouse(&r, window_id, px, py, is_right, is_double)) {
        copy_str(method_out, method_cap, "wayland_umbriel");
        return true;
    }

    // 2. Wayland path (ydotool / wlrctl)
    char tool[256];
    if (r.has_wayland) {
        if (find_in_path("ydotool", tool, sizeof(tool))) {
            char xs[32], ys[32];
            snprintf(xs, sizeof(xs), "%d", px);
            snprintf(ys, sizeof(ys), "%d", py);
            char *mv[] = { tool, "mousemove", "--absolute", "-x", xs, "-y", ys, NULL };
            if (run_argv_ok(mv, NULL)) {
                const char *code = is_right ? "0xC1" : "0xC0";
                char *ck[] = { tool, "click", (char *)code, NULL };
                bool ok = run_argv_ok(ck, NULL);
                if (ok && is_double) ok = run_argv_ok(ck, NULL);
                if (ok) {
                    copy_str(method_out, method_cap, "wayland_ydotool");
                    return true;
                }
            }
        }
        if (find_in_path("wlrctl", tool, sizeof(tool))) {
            const char *btn = is_right ? "right" : "left";
            char *ck[] = { tool, "pointer", "click", (char *)btn, NULL };
            bool ok = run_argv_ok(ck, NULL);
            if (ok && is_double) ok = run_argv_ok(ck, NULL);
            if (ok) {
                copy_str(method_out, method_cap, "wayland_wlrctl");
                return true;
            }
        }
    }

    // 3. X11 / Xvfb path via xdotool (targeted --window first to avoid focus steal)
    char xdot[256];
    if (!r.has_x11 || !find_in_path("xdotool", xdot, sizeof(xdot))) return false;
    char wid_s[32], rx_s[32], ry_s[32], xs[32], ys[32], btn[8], rep[8];
    snprintf(wid_s, sizeof(wid_s), "%u", window_id);
    snprintf(rx_s, sizeof(rx_s), "%d", (int)(info.w * norm_x));
    snprintf(ry_s, sizeof(ry_s), "%d", (int)(info.h * norm_y));
    snprintf(xs, sizeof(xs), "%d", px);
    snprintf(ys, sizeof(ys), "%d", py);
    snprintf(btn, sizeof(btn), "%d", is_right ? 3 : 1);
    snprintf(rep, sizeof(rep), "%d", is_double ? 2 : 1);

    if (window_id > 0) {
        char *argv_bg[] = {
            xdot, "mousemove", "--window", wid_s, "--sync", rx_s, ry_s,
            "click", "--window", wid_s, "--repeat", rep, btn, NULL
        };
        if (run_argv_ok(argv_bg, r.x11_display)) {
            copy_str(method_out, method_cap, "x11_xdotool_window");
            return true;
        }
    }
    char *argv[] = { xdot, "mousemove", "--sync", xs, ys, "click", "--repeat", rep, btn, NULL };
    bool ok = run_argv_ok(argv, r.x11_display);
    if (ok) copy_str(method_out, method_cap, "x11_xdotool");
    return ok;
}

bool cua_hal_prime_window(int32_t pid, uint32_t window_id, bool make_key) {
    (void)pid; (void)window_id; (void)make_key;
    return false;
}

static int32_t g_motor_mode = 0;
void cua_hal_set_motor(int32_t mode) { __atomic_store_n(&g_motor_mode, mode != 0 ? 1 : 0, __ATOMIC_RELAXED); }
int32_t cua_hal_get_motor(void)      { return __atomic_load_n(&g_motor_mode, __ATOMIC_RELAXED); }

bool cua_hal_post_mouse(int32_t pid, uint32_t window_id, float norm_x, float norm_y, bool is_right, bool is_double) {
    return cua_hal_post_mouse_ex(pid, window_id, norm_x, norm_y, is_right, is_double, false, NULL, 0);
}

bool cua_hal_post_scroll(int32_t pid, uint32_t window_id, float norm_x, float norm_y, float dx, float dy) {
    (void)pid;
    way_error = NULL;
    if (norm_x < 0 || norm_y < 0) {
        way_fail("This element's place isn't known. Take a screenshot and use x and y.");
        return false;
    }
    LinuxRoutes r;
    linux_detect_routes(&r);
    if (r.input == LINUX_IN_WAYLAND) {
        bool ok = way_mouse(r.wm, pid, window_id, norm_x, norm_y, WAY_SCROLL, false, dx, dy, 0);
        return ok;
    }
    CuaWindowInfo info;
    if (!cua_hal_get_window_info(window_id, &info)) return false;

    if (r.input == LINUX_IN_UMBRIEL) {
        int px = (int)(info.x + info.w * norm_x);
        int py = (int)(info.y + info.h * norm_y);
        if (umbriel_post_scroll(&r, window_id, px, py, dx, dy)) return true;
    }

    char tool[256];
    if (r.has_wayland) {
        if (find_in_path("wlrctl", tool, sizeof(tool))) {
            char dys[32];
            snprintf(dys, sizeof(dys), "%d", (int)dy);
            char *argv[] = { tool, "pointer", "scroll", dys, "0", NULL };
            if (run_argv_ok(argv, NULL)) return true;
        }
    }

    char xdot[256];
    if (!r.has_x11 || !find_in_path("xdotool", xdot, sizeof(xdot))) return false;
    char wid_s[32], rx_s[32], ry_s[32], btn[8], rep[8];
    snprintf(wid_s, sizeof(wid_s), "%u", window_id);
    snprintf(rx_s, sizeof(rx_s), "%d", (int)(info.w * norm_x));
    snprintf(ry_s, sizeof(ry_s), "%d", (int)(info.h * norm_y));
    snprintf(btn, sizeof(btn), "%d", dy >= 0 ? 5 : 4);
    int clicks = (int)(fabsf(dy) / 100.0f);
    if (clicks < 1) clicks = 1;
    if (clicks > 12) clicks = 12;
    snprintf(rep, sizeof(rep), "%d", clicks);

    if (window_id > 0) {
        char *argv_bg[] = {
            xdot, "mousemove", "--window", wid_s, "--sync", rx_s, ry_s,
            "click", "--window", wid_s, "--repeat", rep, btn, NULL
        };
        if (run_argv_ok(argv_bg, r.x11_display)) return true;
    }
    char xs[32], ys[32];
    snprintf(xs, sizeof(xs), "%d", (int)(info.x + info.w * norm_x));
    snprintf(ys, sizeof(ys), "%d", (int)(info.y + info.h * norm_y));
    char *argv[] = { xdot, "mousemove", "--sync", xs, ys, "click", "--repeat", rep, btn, NULL };
    return run_argv_ok(argv, r.x11_display);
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
    if (strcasecmp(k, "Home") == 0) return "Home";
    if (strcasecmp(k, "End") == 0) return "End";
    if (strcasecmp(k, "PageUp") == 0) return "Prior";
    if (strcasecmp(k, "PageDown") == 0) return "Next";
    return k;
}

bool cua_hal_post_key_named(
    int32_t pid,
    uint32_t window_id,
    const char *key_name,
    uint32_t mods,
    bool physical_keycode_only,
    char *method_out,
    int32_t method_cap
) {
    way_error = NULL;
    (void)pid; (void)physical_keycode_only;
    LinuxRoutes r;
    linux_detect_routes(&r);
    linux_mods(&key_name, &mods);
    if (r.input == LINUX_IN_WAYLAND)
        return way_keys(r.wm, pid, window_id, NULL, key_name, mods, method_out, method_cap);

    if (r.input == LINUX_IN_UMBRIEL && umbriel_post_key(&r, window_id, key_name, mods)) {
        copy_str(method_out, method_cap, "wayland_umbriel");
        return true;
    }

    char xdot[256], wid_s[32], combo[128];

    // X11 targeted --window key delivery (zero focus steal!)
    if (r.has_x11 && find_in_path("xdotool", xdot, sizeof(xdot))) {
        combo[0] = '\0';
        if (mods & 1) strcat(combo, "shift+");
        if (mods & 2) strcat(combo, "ctrl+");
        if (mods & 4) strcat(combo, "alt+");
        strncat(combo, map_x11_key(key_name), sizeof(combo) - strlen(combo) - 1);
        bool ok = false;
        if (window_id > 0) {
            snprintf(wid_s, sizeof(wid_s), "%u", window_id);
            char *argv[] = { xdot, "key", "--window", wid_s, combo, NULL };
            ok = run_argv_ok(argv, r.x11_display);
        } else {
            char *argv[] = { xdot, "key", combo, NULL };
            ok = run_argv_ok(argv, r.x11_display);
        }
        if (ok) {
            copy_str(method_out, method_cap, window_id > 0 ? "x11_xdotool_window" : "x11_xdotool");
            return true;
        }
    }

    // Wayland fallback via wlrctl keyboard type
    char tool[256];
    if (r.has_wayland && find_in_path("wlrctl", tool, sizeof(tool))) {
        if (mods == 0 && key_name && strlen(key_name) == 1) {
            char *argv[] = { tool, "keyboard", "type", (char *)key_name, NULL };
            if (run_argv_ok(argv, NULL)) {
                copy_str(method_out, method_cap, "wayland_wlrctl");
                return true;
            }
        }
    }
    return false;
}

bool cua_hal_post_text_ex(
    int32_t pid,
    uint32_t window_id,
    const char *utf8_text,
    bool physical_keycode_only,
    char *method_out,
    int32_t method_cap
) {
    way_error = NULL;
    (void)pid; (void)physical_keycode_only;
    if (!utf8_text || !utf8_text[0]) return true;

    LinuxRoutes r;
    linux_detect_routes(&r);
    if (r.input == LINUX_IN_WAYLAND)
        return way_keys(r.wm, pid, window_id, utf8_text, NULL, 0, method_out, method_cap);

    if (r.input == LINUX_IN_UMBRIEL && umbriel_post_text(&r, window_id, utf8_text)) {
        copy_str(method_out, method_cap, "wayland_umbriel");
        return true;
    }

    char tool[256];
    if (r.has_wayland) {
        if (find_in_path("wlrctl", tool, sizeof(tool))) {
            char *argv[] = { tool, "keyboard", "type", (char *)utf8_text, NULL };
            if (run_argv_ok(argv, NULL)) {
                copy_str(method_out, method_cap, "wayland_wlrctl");
                return true;
            }
        }
        if (find_in_path("ydotool", tool, sizeof(tool))) {
            char *argv[] = { tool, "type", "--", (char *)utf8_text, NULL };
            if (run_argv_ok(argv, NULL)) {
                copy_str(method_out, method_cap, "wayland_ydotool");
                return true;
            }
        }
    }

    char xdot[256], wid_s[32];
    if (!r.has_x11 || !find_in_path("xdotool", xdot, sizeof(xdot))) return false;
    bool ok = false;
    if (window_id > 0) {
        snprintf(wid_s, sizeof(wid_s), "%u", window_id);
        char *argv[] = { xdot, "type", "--window", wid_s, "--delay", "2", "--", (char *)utf8_text, NULL };
        ok = run_argv_ok(argv, r.x11_display);
    } else {
        char *argv[] = { xdot, "type", "--delay", "2", "--", (char *)utf8_text, NULL };
        ok = run_argv_ok(argv, r.x11_display);
    }
    if (ok) copy_str(method_out, method_cap, window_id > 0 ? "x11_xdotool_window" : "x11_xdotool");
    return ok;
}

bool cua_hal_post_text(int32_t pid, const char *utf8_text) {
    return cua_hal_post_text_ex(pid, 0, utf8_text, false, NULL, 0);
}

int32_t cua_hal_post_key_locked_only(
    int32_t pid, uint32_t window_id, const char *key_name, uint32_t mods,
    bool physical_keycode_only, char *method_out, int32_t method_cap
) {
    (void)pid; (void)window_id; (void)key_name; (void)mods; (void)physical_keycode_only;
    copy_str(method_out, method_cap, "");
    return CUA_LOCKED_DELIVER_UNLOCKED_ABORT;
}

int32_t cua_hal_post_text_locked_only(
    int32_t pid, uint32_t window_id, const char *utf8_text,
    bool physical_keycode_only, char *method_out, int32_t method_cap
) {
    (void)pid; (void)window_id; (void)utf8_text; (void)physical_keycode_only;
    copy_str(method_out, method_cap, "");
    return CUA_LOCKED_DELIVER_UNLOCKED_ABORT;
}

bool cua_hal_post_drag(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms) {
    (void)pid;
    way_error = NULL;
    LinuxRoutes r;
    linux_detect_routes(&r);
    if (r.input == LINUX_IN_WAYLAND) {
        bool ok = way_mouse(r.wm, pid, window_id, x0, y0, WAY_DRAG, false, x1, y1, duration_ms);
        return ok;
    }
    CuaWindowInfo info;
    if (!cua_hal_get_window_info(window_id, &info)) return false;
    int px0 = (int)(info.x + info.w * x0);
    int py0 = (int)(info.y + info.h * y0);
    int px1 = (int)(info.x + info.w * x1);
    int py1 = (int)(info.y + info.h * y1);

    if (r.input == LINUX_IN_UMBRIEL && umbriel_post_drag(&r, window_id, px0, py0, px1, py1, duration_ms)) {
        return true;
    }

    char xdot[256];
    if (!r.has_x11 || !find_in_path("xdotool", xdot, sizeof(xdot))) return false;
    char sx0[32], sy0[32], sx1[32], sy1[32];
    snprintf(sx0, sizeof(sx0), "%d", px0);
    snprintf(sy0, sizeof(sy0), "%d", py0);
    snprintf(sx1, sizeof(sx1), "%d", px1);
    snprintf(sy1, sizeof(sy1), "%d", py1);
    char *argv[] = { xdot, "mousemove", "--sync", sx0, sy0, "mousedown", "1", "mousemove", "--sync", sx1, sy1, "mouseup", "1", NULL };
    return run_argv_ok(argv, r.x11_display);
}

bool cua_hal_post_drag_ex(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms, uint32_t mods) {
    (void)mods;
    return cua_hal_post_drag(pid, window_id, x0, y0, x1, y1, duration_ms);
}

bool cua_hal_post_swipe(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms) {
    return cua_hal_post_drag(pid, window_id, x0, y0, x1, y1, duration_ms);
}

bool cua_hal_post_swipe_ex(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms, bool inertia) {
    (void)inertia;
    return cua_hal_post_drag(pid, window_id, x0, y0, x1, y1, duration_ms);
}

int cua_hal_validate_trackpad_gesture(int kind) {
    if (kind == CUA_GESTURE_PAN) return 0;
    if (kind < CUA_GESTURE_PINCH || kind > CUA_GESTURE_SWIPE) return -1;
    return -3;
}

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
) {
    (void)value;
    if (kind < CUA_GESTURE_PINCH || kind > CUA_GESTURE_SWIPE) return -1;
    if (kind == CUA_GESTURE_PAN) {
        int n = steps > 0 ? steps : 6;
        if (n > 20) n = 20;
        int dur = duration_ms > 0 ? duration_ms : 160;
        int step_ms = dur / n;
        float nx = (float)(x < 0.0 ? 0.0 : (x > 1.0 ? 1.0 : x));
        float ny = (float)(y < 0.0 ? 0.0 : (y > 1.0 ? 1.0 : y));
        float sdx = (float)(dx / (double)n);
        float sdy = (float)(dy / (double)n);
        bool any = false;
        for (int i = 0; i < n; i++) {
            if (cua_hal_post_scroll((int32_t)pid, wid, nx, ny, sdx, sdy)) any = true;
            if (step_ms > 0 && i + 1 < n) usleep((useconds_t)(step_ms * 1000));
        }
        return any ? 0 : -1;
    }
    return -3;
}

// ── Browser Discovery (System + Snap/Flatpak + Playwright/Puppeteer Cache) ───

static bool scan_playwright_dir(const char *root, char *out, int32_t cap) {
    if (!root || !root[0]) return false;
    DIR *d = opendir(root);
    if (!d) return false;
    struct dirent *de;
    static const char *subpaths[] = {
        "chrome-linux/chrome",
        "chrome-linux64/chrome",
        "chrome-linux/headless_shell",
        "chrome-linux64/chrome-headless-shell",
    };
    while ((de = readdir(d)) != NULL) {
        if (strncmp(de->d_name, "chromium", 8) != 0) continue;
        for (size_t i = 0; i < sizeof(subpaths) / sizeof(subpaths[0]); i++) {
            char cand[512];
            snprintf(cand, sizeof(cand), "%s/%s/%s", root, de->d_name, subpaths[i]);
            if (file_executable(cand)) {
                closedir(d);
                copy_str(out, cap, cand);
                return true;
            }
        }
    }
    closedir(d);
    return false;
}

static bool scan_puppeteer_dir(const char *root, char *out, int32_t cap) {
    if (!root || !root[0]) return false;
    char chrome_root[512];
    snprintf(chrome_root, sizeof(chrome_root), "%s/chrome", root);
    DIR *d = opendir(chrome_root);
    if (!d) return false;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (strncmp(de->d_name, "linux-", 6) != 0) continue;
        char cand[800];
        snprintf(cand, sizeof(cand), "%s/%s/chrome-linux64/chrome", chrome_root, de->d_name);
        if (file_executable(cand)) {
            closedir(d);
            copy_str(out, cap, cand);
            return true;
        }
        snprintf(cand, sizeof(cand), "%s/%s/chrome-linux/chrome", chrome_root, de->d_name);
        if (file_executable(cand)) {
            closedir(d);
            copy_str(out, cap, cand);
            return true;
        }
    }
    closedir(d);
    return false;
}


int32_t cua_hal_default_browser_path(char *out, int32_t cap) {
    const char *env_b = getenv("DIRI_CUA_BROWSER");
    if (env_b && file_executable(env_b)) {
        copy_str(out, cap, env_b);
        return (int32_t)strlen(out);
    }

    static const char *names[] = {
        "chromium",
        "chromium-browser",
        "google-chrome",
        "google-chrome-stable",
        "brave-browser",
        "brave",
        "microsoft-edge",
        "microsoft-edge-stable",
        "vivaldi",
        "vivaldi-stable",
        "helium",
        "helium-browser",
    };
    char found[512];
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
        if (find_in_path(names[i], found, sizeof(found))) {
            copy_str(out, cap, found);
            return (int32_t)strlen(out);
        }
    }

    static const char *extra_paths[] = {
        "/snap/chromium/current/bin/chromium",
        "/opt/google/chrome/chrome",
        "/opt/brave.com/brave/brave",
        "/var/lib/flatpak/exports/bin/org.chromium.Chromium",
        "/var/lib/flatpak/exports/bin/com.google.Chrome",
        "/var/lib/flatpak/exports/bin/com.brave.Browser",
    };
    for (size_t i = 0; i < sizeof(extra_paths) / sizeof(extra_paths[0]); i++) {
        if (file_executable(extra_paths[i])) {
            copy_str(out, cap, extra_paths[i]);
            return (int32_t)strlen(out);
        }
    }

    const char *pw_env = getenv("PLAYWRIGHT_BROWSERS_PATH");
    if (pw_env && scan_playwright_dir(pw_env, out, cap)) return (int32_t)strlen(out);

    const char *pup_env = getenv("PUPPETEER_CACHE_DIR");
    if (pup_env && scan_puppeteer_dir(pup_env, out, cap)) return (int32_t)strlen(out);

    const char *home = getenv("HOME");
    if (home && home[0]) {
        char p[512];
        snprintf(p, sizeof(p), "%s/.cache/ms-playwright", home);
        if (scan_playwright_dir(p, out, cap)) return (int32_t)strlen(out);

        snprintf(p, sizeof(p), "%s/.cache/puppeteer", home);
        if (scan_puppeteer_dir(p, out, cap)) return (int32_t)strlen(out);

        static const char *user_fp[] = {
            ".local/share/flatpak/exports/bin/org.chromium.Chromium",
            ".local/share/flatpak/exports/bin/com.google.Chrome",
            ".local/share/flatpak/exports/bin/com.brave.Browser",
        };
        for (size_t i = 0; i < sizeof(user_fp) / sizeof(user_fp[0]); i++) {
            snprintf(p, sizeof(p), "%s/%s", home, user_fp[i]);
            if (file_executable(p)) {
                copy_str(out, cap, p);
                return (int32_t)strlen(out);
            }
        }
    }

    copy_str(out, cap, "");
    return 0;
}

// ── The agent's cursor (linux_overlay.h) ──────────────────────────────────────

#ifdef __linux__
#include "linux_overlay.h"
bool    cua_hal_gui_session_available(void) { return ov_wanted(); }
void    cua_hal_overlay_run_main_loop(void) { ov_loop(); }
void    cua_hal_overlay_quit_main_loop(void) { ov_quit(); }
bool    cua_hal_overlay_loop_running(void) { return __atomic_load_n(&g_ov.running, __ATOMIC_ACQUIRE); }
void    cua_hal_cursor_overlay(const CuaCursorOverlayEvent *ev) { ov_ask(ev); }
int32_t cua_hal_overlay_window_count(void) { return __atomic_load_n(&g_ov.count, __ATOMIC_RELAXED); }
#else
bool    cua_hal_gui_session_available(void) { return false; }

void    cua_hal_overlay_run_main_loop(void) {}
void    cua_hal_overlay_quit_main_loop(void) {}
bool    cua_hal_overlay_loop_running(void) { return false; }
void    cua_hal_cursor_overlay(const CuaCursorOverlayEvent *ev) { (void)ev; }
int32_t cua_hal_overlay_window_count(void) { return 0; }
#endif
int32_t cua_hal_overlay_confirm_pill(uint32_t slot, uint32_t wid, float nx, float ny, float tx, float ty, float tw, float th, uint32_t rgba, const char *lbl, int32_t to_ms) {
    (void)slot; (void)wid; (void)nx; (void)ny; (void)tx; (void)ty; (void)tw; (void)th; (void)rgba; (void)lbl; (void)to_ms;
    return -1;
}
bool    cua_hal_overlay_render_confirm_png(const char *path, bool dark) { (void)path; (void)dark; return false; }
int32_t cua_hal_overlay_describe_lane(uint32_t slot, char *out, int32_t cap) { (void)slot; copy_str(out, cap, ""); return 0; }
void    cua_hal_overlay_track_init(CuaTrackState *st, double x, double y, double w, double h, bool onscreen, double now_sec) {
    CuaTrackRect r = { x, y, w, h };
    cua_track_state_init(st, r, onscreen, now_sec);
}
CuaTrackAction cua_hal_overlay_track_step(
    CuaTrackState *st, double now_sec, bool exists, bool onscreen,
    double x, double y, double w, double h, bool mouse_down, bool reduce_motion
) {
    CuaTrackRect r = { x, y, w, h };
    return cua_track_step(st, now_sec, exists, onscreen, r, mouse_down, reduce_motion);
}
int32_t cua_hal_overlay_selftest_track(char *out, int32_t cap) { copy_str(out, cap, "{\"skipped\":\"non-macos\"}"); return (int32_t)strlen(out); }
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

// ── Focus / App Info / Launch ────────────────────────────────────────────────

int32_t cua_hal_frontmost_pid(void) {
    LinuxRoutes r;
    linux_detect_routes(&r);

    if (r.wm == LINUX_WM_UMBRIEL) {
        int32_t pid = umbriel_frontmost_pid(&r);
        if (pid > 0) return pid;
    }
    if (r.wm == LINUX_WM_NIRI) {
        int32_t pid = niri_frontmost_pid();
        if (pid > 0) return pid;
    }
    if (r.wm == LINUX_WM_KWIN) {
        int32_t pid = kwin_frontmost_pid();
        if (pid > 0) return pid;
    }

    if (way_native(r.wm)) {
        char id[64];
        return way_active(r.wm, id);
    }
    char xdot[256];
    if (r.has_x11 && find_in_path("xdotool", xdot, sizeof(xdot))) {
        char *argv[] = { xdot, "getactivewindow", "getwindowpid", NULL };
        uint8_t *buf = NULL;
        int32_t n = run_argv_io_timeout(argv, r.x11_display, NULL, 0, 1000, &buf, 256);
        if (n > 0 && buf) {
            int32_t pid = atoi((const char *)buf);
            free(buf);
            if (pid > 0) return pid;
        }
    }
    return 0;
}

bool cua_hal_activate_pid(int32_t pid) {
    if (pid <= 0) return false;
    LinuxRoutes r;
    linux_detect_routes(&r);

    if (r.wm == LINUX_WM_UMBRIEL && umbriel_activate_pid(&r, pid)) return true;
    if (r.wm == LINUX_WM_NIRI && niri_activate_pid(pid)) return true;
    if (r.wm == LINUX_WM_KWIN && kwin_activate_pid(pid)) return true;

    if (way_native(r.wm)) {
        WlWindowEntry e;
        return way_target(r.wm, pid, 0, &e) && way_control(r.wm, e.native_handle, false);
    }
    char xdot[256];
    if (r.has_x11 && find_in_path("xdotool", xdot, sizeof(xdot))) {
        char pid_s[32];
        snprintf(pid_s, sizeof(pid_s), "%d", pid);
        char *sargv[] = { xdot, "search", "--onlyvisible", "--pid", pid_s, NULL };
        uint8_t *buf = NULL;
        if (run_argv_io_timeout(sargv, r.x11_display, NULL, 0, 1500, &buf, 4096) > 0 && buf) {
            uint32_t wid = (uint32_t)strtoul((const char *)buf, NULL, 10);
            free(buf);
            if (wid > 0) {
                char wid_s[32];
                snprintf(wid_s, sizeof(wid_s), "%u", wid);
                char *aargv[] = { xdot, "windowactivate", wid_s, NULL };
                return run_argv_ok(aargv, r.x11_display);
            }
        }
    }
    return false;
}

// ── The focus by window ──────────────────────────────────────────────────────
// One app can have many windows, so its process id can't say which of them the person was in.

static bool linux_run_line(char *const argv[], const char *display, char *out, size_t cap) {
    uint8_t *buf = NULL;
    int32_t n = run_argv_io_timeout(argv, display, NULL, 0, 1000, &buf, 8192);
    if (n > 0 && buf) snprintf(out, cap, "%.*s", (int)n, (const char *)buf);
    free(buf);
    return n > 0;
}

// The window in front, by its id in cua_hal_list_windows. 0 where the desktop doesn't say.
uint32_t cua_linux_front_window(void) {
    LinuxRoutes r;
    linux_detect_routes(&r);
    char tool[256], out[8192] = {0};
    if (way_native(r.wm)) {
        char id[64];
        way_active(r.wm, id);
        if (!*id) return 0;
        return r.wm == LINUX_WM_SWAY ? (uint32_t)strtoul(id, NULL, 10) : hypr_window_id(id);
    }
    if (r.wm == LINUX_WM_NIRI && find_in_path("niri", tool, sizeof(tool))) {
        char *argv[] = { tool, "msg", "-j", "focused-window", NULL };
        long long id = 0;
        if (linux_run_line(argv, NULL, out, sizeof(out))) (void)json_find_int(out, out + strlen(out), "id", &id);
        return id > 0 ? (uint32_t)id : 0;
    }
    if (r.wm == LINUX_WM_KWIN && find_in_path("kdotool", tool, sizeof(tool))) {
        char *argv[] = { tool, "getactivewindow", NULL };
        if (!linux_run_line(argv, NULL, out, sizeof(out))) return 0;
        out[strcspn(out, "\r\n")] = 0;
        return *out ? hypr_window_id(out) : 0; // both make the id from the name in the same way
    }
    if (r.wm == LINUX_WM_X11 && find_in_path("xdotool", tool, sizeof(tool))) {
        char *argv[] = { tool, "getactivewindow", NULL };
        return linux_run_line(argv, r.x11_display, out, sizeof(out)) ? (uint32_t)strtoul(out, NULL, 10) : 0;
    }
    return 0;
}

bool cua_linux_focus_window(uint32_t window_id) {
    if (!window_id) return false;
    LinuxRoutes r;
    linux_detect_routes(&r);
    char tool[256], id[32];
    snprintf(id, sizeof(id), "%u", window_id);
    if (way_native(r.wm)) {
        WlWindowEntry e;
        return way_target(r.wm, 0, window_id, &e) && way_control(r.wm, e.native_handle, false);
    }
    if (r.wm == LINUX_WM_NIRI && find_in_path("niri", tool, sizeof(tool))) {
        char *argv[] = { tool, "msg", "action", "focus-window", "--id", id, NULL };
        return run_argv_ok(argv, NULL);
    }
    if (r.wm == LINUX_WM_KWIN && find_in_path("kdotool", tool, sizeof(tool))) {
        const WlWindowEntry *e = wl_find_cached(window_id);
        if (!e || e->wm != LINUX_WM_KWIN) return false;
        char *argv[] = { tool, "windowactivate", (char *)e->native_handle, NULL };
        return run_argv_ok(argv, NULL);
    }
    if (r.wm == LINUX_WM_X11 && find_in_path("xdotool", tool, sizeof(tool))) {
        char *argv[] = { tool, "windowactivate", id, NULL };
        return run_argv_ok(argv, r.x11_display);
    }
    return false;
}

static bool linux_pointer(const LinuxRoutes *r, int *x, int *y) {
    if (r->wm == LINUX_WM_HYPRLAND) return way_cursor(x, y);
    char tool[256], out[256] = {0};
    if (r->wm != LINUX_WM_X11 || !find_in_path("xdotool", tool, sizeof(tool))) return false;
    char *argv[] = { tool, "getmouselocation", "--shell", NULL };
    return linux_run_line(argv, r->x11_display, out, sizeof(out)) && sscanf(out, "X=%d Y=%d", x, y) == 2;
}

static _Thread_local struct {
    bool known;
    int x, y;
} g_open_pointer;

// Before something is opened: where the person's pointer is.
void cua_linux_open_begins(void) {
    LinuxRoutes r;
    linux_detect_routes(&r);
    g_open_pointer.known = linux_pointer(&r, &g_open_pointer.x, &g_open_pointer.y);
}

// Whether the person put this window in front, and not its app. By default Hyprland, Sway, niri and
// KWin don't let an app raise a window that was there. Where one can, the person's pointer went to it.
// When that can't be told it is the person's, and stays.
bool cua_linux_person_chose(uint32_t window_id) {
    LinuxRoutes r;
    linux_detect_routes(&r);
    if (r.wm == LINUX_WM_HYPRLAND) {
        char *option = hypr_request("j/getoption misc:focus_on_activate");
        bool raises = option && (way_number(option, "int", 0) || way_true(option, "bool"));
        free(option);
        if (!raises) return true;
    } else if (r.wm != LINUX_WM_X11) {
        return true;
    }
    int x, y;
    CuaWindowInfo w;
    if (!g_open_pointer.known || !linux_pointer(&r, &x, &y)) return true;
    if (x == g_open_pointer.x && y == g_open_pointer.y) return false;
    if (!cua_hal_get_window_info(window_id, &w)) return true;
    // Hyprland itself moves the pointer to the middle of a window an app raises.
    if (r.wm == LINUX_WM_HYPRLAND && fabsf(x - (w.x + w.w / 2)) <= 1 && fabsf(y - (w.y + w.h / 2)) <= 1) return false;
    return way_inside(&w, x, y);
}

bool cua_hal_app_is_active(int32_t pid) {
    if (pid <= 0) return false;
    return cua_hal_frontmost_pid() == pid;
}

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

int32_t cua_hal_parent_pid(int32_t pid) {
    if (pid <= 1) return 0;
    char p[64];
    snprintf(p, sizeof(p), "/proc/%d/stat", pid);
    FILE *f = fopen(p, "r");
    if (!f) return 0;
    char buf[512] = {0};
    size_t n = fread(buf, 1, sizeof(buf) - 1, f);
    fclose(f);
    if (n == 0) return 0;
    char *rp = strrchr(buf, ')');
    if (!rp || rp[1] != ' ') return 0;
    // After ") ": state (char) space ppid (int)
    char state = 0;
    int ppid = 0;
    if (sscanf(rp + 2, "%c %d", &state, &ppid) == 2 && ppid > 0) {
        return (int32_t)ppid;
    }
    return 0;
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

#include "linux_apps.h"
bool cua_hal_resolve_installed_app(const char *query, char *bundle_id, int32_t bid_cap, char *name, int32_t name_cap, char *version, int32_t ver_cap) {
    if (!query || !query[0]) return false;
    char found[256], bid[192];
    DeskApp a;
    bool entry = app_find(query, &a);
    if (!entry && !find_in_path(query, found, sizeof(found))) return false;
    snprintf(bid, sizeof(bid), "linux.%s", entry ? a.id : query);
    copy_str(bundle_id, bid_cap, bid);
    copy_str(name, name_cap, entry && a.name[0] ? a.name : query);
    copy_str(version, ver_cap, "linux");
    return true;
}

CuaOpenResult cua_hal_open(const char *target, const char *app, bool activate) {
    (void)activate;
    return app_open(target, app);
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
void *cua_rec_grab_window(void *handle, uint32_t window_id) { (void)handle; (void)window_id; return NULL; }
void  cua_rec_free_grab(void *grab) { (void)grab; }
bool  cua_rec_grab_changed(void *handle, void *grab, float cursor_x, float cursor_y, bool click_ring) {
    (void)handle; (void)grab; (void)cursor_x; (void)cursor_y; (void)click_ring;
    return false;
}
bool  cua_rec_append_grab(void *handle, void *grab, int64_t pts_ms, float cursor_x, float cursor_y, bool click_ring, const char *poster_path) {
    (void)handle; (void)grab; (void)pts_ms; (void)cursor_x; (void)cursor_y; (void)click_ring; (void)poster_path;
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

bool cua_hal_read_active_context(CuaActiveContext *out) {
    if (!out) return false;
    memset(out, 0, sizeof(*out));
    out->caret_location = -1;
    int32_t fpid = cua_hal_frontmost_pid();
    out->frontmost_pid = fpid;
    if (fpid > 0) {
        (void)cua_hal_app_name(fpid, out->frontmost_app, (int32_t)sizeof(out->frontmost_app));
    }
    CuaWindowInfo wins[16];
    int32_t n = cua_hal_list_windows(wins, 16);
    for (int32_t i = 0; i < n; i++) {
        if (out->frontmost_window_id == 0 && (fpid <= 0 || wins[i].pid == fpid)) {
            out->frontmost_window_id = wins[i].window_id;
            if (out->frontmost_pid <= 0) out->frontmost_pid = wins[i].pid;
            if (out->frontmost_app[0] == '\0') copy_str(out->frontmost_app, (int32_t)sizeof(out->frontmost_app), wins[i].app_name);
            copy_str(out->frontmost_title, (int32_t)sizeof(out->frontmost_title), wins[i].title);
        }
        if (out->mru_count < 3) {
            CuaMruWindow *dst = &out->mru_windows[out->mru_count++];
            dst->window_id = wins[i].window_id;
            dst->pid = wins[i].pid;
            copy_str(dst->app_name, (int32_t)sizeof(dst->app_name), wins[i].app_name);
            copy_str(dst->title, (int32_t)sizeof(dst->title), wins[i].title);
            copy_str(dst->bundle_id, (int32_t)sizeof(dst->bundle_id), wins[i].bundle_id);
        }
        if (out->frontmost_window_id != 0 && out->mru_count >= 3) break;
    }
    out->ok = (out->frontmost_pid > 0 || out->mru_count > 0);
    return out->ok;
}

bool cua_hal_set_pid_audio_muted(int32_t pid, bool muted, char *err_buf, int32_t err_cap) {
    (void)pid;
    if (err_buf && err_cap > 0) err_buf[0] = '\0';
    if (!muted) return true;
    copy_str(err_buf, err_cap, "per-app audio muting is only supported on macOS 14.2+");
    return false;
}

bool cua_hal_is_pid_audio_muted(int32_t pid) {
    (void)pid;
    return false;
}

bool cua_hal_damage_warm(uint32_t window_id) { (void)window_id; return false; }
uint64_t cua_hal_damage_arm(uint32_t window_id) { (void)window_id; return 0; }
int32_t cua_hal_damage_wait(uint32_t window_id, uint64_t token, int32_t timeout_ms) {
    (void)window_id; (void)token; (void)timeout_ms;
    return CUA_DAMAGE_UNAVAILABLE;
}
bool cua_hal_damage_stats(uint32_t window_id, CuaDamageStats *out) {
    if (out) memset(out, 0, sizeof(*out));
    (void)window_id;
    return false;
}
void cua_hal_damage_shutdown(void) {}
void cua_hal_damage_set_idle_timeout_ms(int32_t idle_ms) { (void)idle_ms; }

bool cua_hal_virtual_display_available(void) {
    return false;
}

bool cua_hal_virtual_display_create(
    int32_t width,
    int32_t height,
    const char *name,
    CuaVirtualDisplayInfo *out_info,
    char *err_buf,
    int32_t err_cap
) {
    (void)width; (void)height; (void)name;
    if (out_info) memset(out_info, 0, sizeof(*out_info));
    copy_str(err_buf, err_cap, "virtual displays are only supported on macOS");
    return false;
}

int32_t cua_hal_virtual_display_list(CuaVirtualDisplayInfo *out, int32_t cap) {
    (void)out; (void)cap;
    return 0;
}

bool cua_hal_virtual_display_remove(uint32_t display_id, char *err_buf, int32_t err_cap) {
    (void)display_id;
    copy_str(err_buf, err_cap, "virtual displays are only supported on macOS");
    return false;
}

void cua_hal_virtual_display_remove_all(void) {}

bool cua_hal_move_window_to_display(
    int32_t pid,
    uint32_t window_id,
    uint32_t display_id,
    char *err_buf,
    int32_t err_cap
) {
    (void)pid; (void)window_id; (void)display_id;
    copy_str(err_buf, err_cap, "virtual displays are only supported on macOS");
    return false;
}
