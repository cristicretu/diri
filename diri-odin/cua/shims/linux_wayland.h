// Private to linux_cua_shim.c. Each operation owns a short-lived connection.
// Native-endian Wayland words, padded strings and SCM_RIGHTS for shm/keymaps.
// Bind only interfaces whose events carry no fds. No event thread or libwayland.
#include <sys/file.h>
#include <sys/mman.h>
#include <pthread.h>
#include <sys/time.h>
#ifndef DIRI_ROUTES_ONLY
#define STB_IMAGE_WRITE_IMPLEMENTATION
#define STBI_WRITE_NO_STDIO
#include <stb_image_write.h>
#endif

// Never combine geometry from one compositor with input on another
// (for example, inherited SWAYSOCK in a nested session).
static _Thread_local pid_t way_ipc_pid;
static pid_t way_peer(int fd) {
#ifdef __linux__
    struct ucred cred;
    socklen_t len = sizeof(cred);
    if (!getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cred, &len)) return cred.pid;
#else
    (void)fd;
#endif
    return 0;
}

static int local_socket(const char *path) {
    struct sockaddr_un a = {.sun_family = AF_UNIX};
    if (!path || !*path || strlen(path) >= sizeof(a.sun_path)) return -1;
    strcpy(a.sun_path, path);
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    struct timeval tv = {.tv_sec = 2};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    if (connect(fd, (struct sockaddr *)&a, sizeof(a))) {
        close(fd);
        return -1;
    }
    return fd;
}

static bool socket_read(int fd, void *data, size_t n) {
    while (n) {
        ssize_t got = recv(fd, data, n, 0);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) return false;
        data = (char *)data + got;
        n -= got;
    }
    return true;
}

static bool socket_write(int fd, const void *data, size_t n, int pass_fd) {
    while (n) {
        struct iovec vec = {(void *)data, n};
        struct msghdr m = {.msg_iov = &vec, .msg_iovlen = 1};
        union {
            struct cmsghdr align;
            char bytes[CMSG_SPACE(sizeof(int))];
        } ctrl = {0};
        if (pass_fd >= 0) {
            m.msg_control = ctrl.bytes;
            m.msg_controllen = sizeof(ctrl.bytes);
            struct cmsghdr *c = CMSG_FIRSTHDR(&m);
            c->cmsg_level = SOL_SOCKET;
            c->cmsg_type = SCM_RIGHTS;
            c->cmsg_len = CMSG_LEN(sizeof(int));
            memcpy(CMSG_DATA(c), &pass_fd, sizeof(int));
        }
        ssize_t sent = sendmsg(fd, &m, MSG_NOSIGNAL);
        if (sent < 0 && errno == EINTR) continue;
        if (sent <= 0) return false;
        pass_fd = -1;
        data = (const char *)data + sent;
        n -= sent;
    }
    return true;
}
typedef struct {
    uint32_t global, output, xdg;
    int x, y, w, h, transform;
} WayOutput;
typedef struct {
    int fd;
    uint32_t last, seat, shm, xdg, export_mgr, copy_mgr, pointer_mgr, key_mgr;
    uint32_t compositor, subcompositor, layers, viewporter; // only for the cursor (linux_overlay.h)
    WayOutput outputs[32];
    int count;
    bool bad;
} Way;
typedef struct {
    uint32_t id, op, args[1024];
} WayEvent;

static bool way_send(Way *w, uint32_t *p, size_t n, int fd) {
    p[1] |= (uint32_t)n << 16;
    if (!p[0] || w->bad || !socket_write(w->fd, p, n, fd)) w->bad = true;
    return !w->bad;
}
#define WAY_SEND(w, ...) way_send((w), (uint32_t[]){__VA_ARGS__}, sizeof((uint32_t[]){__VA_ARGS__}), -1)
static bool way_event(Way *w, WayEvent *e, int64_t until) {
    int64_t left = until - now_ms_monotonic();
    struct pollfd ready = {.fd = w->fd, .events = POLLIN};
    if (w->bad || left < 0 || poll(&ready, 1, (int)left) <= 0 || !socket_read(w->fd, e, 8)) return false;
    unsigned n = e->op >> 16;
    e->op &= 65535;
    if (n < 8 || n % 4 || n > sizeof(*e) || (e->id == 1 && e->op == 0)) return false;
    memset(e->args, 0, sizeof(e->args));
    return socket_read(w->fd, e->args, n - 8);
}

static uint32_t way_bind(Way *w, uint32_t name, const char *iface, uint32_t version) {
    uint32_t req[32] = {2, 0, name, (uint32_t)strlen(iface) + 1};
    unsigned i = 4 + (req[3] + 3) / 4;
    if (i > 30) return 0;
    memcpy(req + 4, iface, req[3]);
    req[i] = version;
    req[i + 1] = ++w->last;
    way_send(w, req, 4 * (i + 2), -1);
    return w->last;
}

static _Thread_local bool way_ui; // way_open is for drawing
static void way_global(Way *w, const uint32_t *a) {
    const char *s = (const char *)(a + 2);
    if (!a[1] || a[1] > 100 || s[a[1] - 1]) return;
    if (!strcmp(s, "wl_output")) {
        if (w->count == 32) {
            w->bad = true;
            return;
        }
        w->outputs[w->count++].global = a[0];
    } else if (!strcmp(s, "wl_seat")) {
        if (w->seat) w->bad = true; // ambiguous target seat
        w->seat = way_bind(w, a[0], s, 1);
    } else if (!strcmp(s, "wl_shm"))
        w->shm = way_bind(w, a[0], s, 1);
    else if (!strcmp(s, "zxdg_output_manager_v1"))
        w->xdg = way_bind(w, a[0], s, 1);
    else if (!strcmp(s, "hyprland_toplevel_export_manager_v1"))
        w->export_mgr = way_bind(w, a[0], s, 1);
    else if (!strcmp(s, "zwlr_screencopy_manager_v1"))
        w->copy_mgr = way_bind(w, a[0], s, 1);
    else if (!strcmp(s, "zwlr_virtual_pointer_manager_v1"))
        w->pointer_mgr = way_bind(w, a[0], s, 1);
    else if (!strcmp(s, "zwp_virtual_keyboard_manager_v1"))
        w->key_mgr = way_bind(w, a[0], s, 1);
    else if (way_ui && !strcmp(s, "wl_compositor"))
        w->compositor = way_bind(w, a[0], s, 4);
    else if (way_ui && !strcmp(s, "wl_subcompositor"))
        w->subcompositor = way_bind(w, a[0], s, 1);
    else if (way_ui && !strcmp(s, "zwlr_layer_shell_v1"))
        w->layers = way_bind(w, a[0], s, 1);
    else if (way_ui && !strcmp(s, "wp_viewporter"))
        w->viewporter = way_bind(w, a[0], s, 1);
}

static bool way_sync(Way *w) {
    // wl_display.sync orders prior requests and their resulting events.
    uint32_t cb = ++w->last;
    if (!WAY_SEND(w, 1, 0, cb)) return false;
    WayEvent e;
    int64_t until = now_ms_monotonic() + 2000;
    while (way_event(w, &e, until)) {
        if (e.id == cb) return !w->bad;
        if (e.id == 2 && !e.op) way_global(w, e.args);
        if (e.id == 2 && e.op == 1) return false; // layout changed
        for (int i = 0; i < w->count; i++) {
            WayOutput *o = &w->outputs[i];
            if (e.id == o->xdg && !e.op) {
                o->x = e.args[0];
                o->y = e.args[1];
            }
            if (e.id == o->xdg && e.op == 1) {
                o->w = e.args[0];
                o->h = e.args[1];
            }
            if (e.id == o->output && !e.op) {
                unsigned j = 5;
                for (int k = 0; k < 2; k++) {
                    if (e.args[j] > 1024) return false;
                    j += 1 + (e.args[j] + 3) / 4;
                }
                o->transform = e.args[j];
            }
        }
    }
    return false;
}

static bool way_open(Way *w, bool geometry) {
    char display[128], path[256];
    const char *rt = getenv("XDG_RUNTIME_DIR");
    if (!detect_wayland(display, sizeof(display))) return false;
    if (display[0] == '/')
        copy_str(path, sizeof(path), display);
    else if (!rt || snprintf(path, sizeof(path), "%s/%s", rt, display) >= (int)sizeof(path))
        return false;
    *w = (Way){.fd = local_socket(path), .last = 2};
    if (w->fd < 0) return false;
    if (way_ipc_pid && way_peer(w->fd) != way_ipc_pid) goto fail;
    if (WAY_SEND(w, 1, 1, 2) && way_sync(w)) {
        if (!geometry) return true;
        if (w->xdg && w->count) {
            for (int i = 0; i < w->count; i++) {
                WayOutput *o = &w->outputs[i];
                o->output = way_bind(w, o->global, "wl_output", 1);
                o->xdg = ++w->last;
                WAY_SEND(w, w->xdg, 1, o->xdg, o->output);
            }
            if (way_sync(w)) {
                for (int i = 0; i < w->count; i++) {
                    WayOutput *o = &w->outputs[i];
                    if (o->w <= 0 || o->h <= 0 || o->w > 131072 || o->h > 131072 || llabs((long long)o->x) > 1000000 ||
                        llabs((long long)o->y) > 1000000)
                        goto fail;
                }
                return true;
            }
        }
    }
fail:
    close(w->fd);
    return false;
}

static int way_file(size_t size) {
#ifdef __linux__
    int fd = memfd_create("diri", MFD_CLOEXEC);
#else
    FILE *f = tmpfile();
    if (!f) return -1;
    int fd = dup(fileno(f));
    fclose(f);
#endif
    if (fd >= 0 && ftruncate(fd, size)) {
        close(fd);
        return -1;
    }
    return fd;
}

#define WAY_FOURCC(a, b, c, d) ((uint32_t)(a) | ((b) << 8) | ((c) << 16) | ((d) << 24))
typedef struct {
    int bytes;
    bool swap, ten;
} WayFormat;
static WayFormat way_format(uint32_t f) {
    switch (f) {
    case 0:
    case 1:
    case WAY_FOURCC('A', 'R', '2', '4'):
    case WAY_FOURCC('X', 'R', '2', '4'):
        return (WayFormat){4, false, false};
    case WAY_FOURCC('A', 'B', '2', '4'):
    case WAY_FOURCC('X', 'B', '2', '4'):
        return (WayFormat){4, true, false};
    case WAY_FOURCC('A', 'R', '3', '0'):
    case WAY_FOURCC('X', 'R', '3', '0'):
        return (WayFormat){4, false, true};
    case WAY_FOURCC('A', 'B', '3', '0'):
    case WAY_FOURCC('X', 'B', '3', '0'):
        return (WayFormat){4, true, true};
    case WAY_FOURCC('R', 'G', '2', '4'):
        return (WayFormat){3, false, false};
    case WAY_FOURCC('B', 'G', '2', '4'):
        return (WayFormat){3, true, false};
    default:
        return (WayFormat){0};
    }
}

static void way_rgb(WayFormat f, const uint8_t *p, uint8_t *rgb) {
    if (f.ten) {
        uint32_t v;
        memcpy(&v, p, 4);
        rgb[f.swap ? 2 : 0] = v >> 22;
        rgb[1] = v >> 12;
        rgb[f.swap ? 0 : 2] = v >> 2;
    } else {
        rgb[f.swap ? 2 : 0] = p[2];
        rgb[1] = p[1];
        rgb[f.swap ? 0 : 2] = p[0];
    }
}
#ifndef DIRI_ROUTES_ONLY
typedef struct {
    uint8_t *bytes;
    int len, cap;
} WayJpeg;
static void way_append(void *ctx, void *data, int n) {
    WayJpeg *j = ctx;
    if (j->len < 0 || n <= 0) return;
    if (n > INT32_MAX / 2 - 1024 - j->len) {
        j->len = -1;
        return;
    }
    if (j->len + n > j->cap) {
        j->cap = 2 * (j->len + n) + 1024;
        void *p = realloc(j->bytes, j->cap);
        if (!p) {
            j->len = -1;
            return;
        }
        j->bytes = p;
    }
    memcpy(j->bytes + j->len, data, n);
    j->len += n;
}

// What a frame looks like in 32 by 32 parts, to tell how much of the next one differs.
#define WAY_PARTS 32
typedef struct {
    uint64_t part[WAY_PARTS * WAY_PARTS];
    bool plain; // one colour: a window that hasn't drawn anything yet
    int64_t until;
} WayLook;
static void way_look(const uint8_t *map, int row, int stride, int height, WayLook *out) {
    uint64_t first = 0;
    memset(out->part, 0, sizeof(out->part));
    out->plain = true;
    if (row >= 8) memcpy(&first, map, 8);
    for (int y = 0; y < height; y++)
        for (int x = 0; x + 8 <= row; x += 8) {
            uint64_t v, *h = &out->part[y * WAY_PARTS / height * WAY_PARTS + x * WAY_PARTS / row];
            memcpy(&v, map + (size_t)y * stride + x, 8);
            out->plain &= v == first;
            *h = (*h ^ v) * 1099511628211u;
        }
}

// A picture of the window in `out`, or with `look` only what its frame looks like.
static int way_capture(Way *w, uint32_t handle, WayOutput *o, const CuaWindowInfo *win, int limit, int quality,
                       uint8_t **out, int *ow, int *oh, WayLook *look) {
    uint32_t frame = ++w->last;
    if (!w->shm) return 0;
    // Hyprland exports an already upright, scaled window. Sway returns raw
    // output pixels for the requested logical region (output transform applies).
    if (o)
        WAY_SEND(w, w->copy_mgr, 1, frame, 0, o->output, (int)win->x - o->x, (int)win->y - o->y, (int)win->w,
                 (int)win->h);
    else
        WAY_SEND(w, w->export_mgr, 0, frame, 0, handle);
    WayEvent e;
    int64_t until = look ? look->until : now_ms_monotonic() + 3000;
    int width = 0, height = 0, stride = 0, fd = -1;
    bool invert = false, ready = false;
    WayFormat fmt = {0};
    while (way_event(w, &e, until)) {
        if (e.id != frame) continue;
        if (e.op == 0 && fd < 0) {
            fmt = way_format(e.args[0]);
            width = e.args[1];
            height = e.args[2];
            stride = e.args[3];
            if (!fmt.bytes || width <= 0 || height <= 0 || width > 32768 || height > 32768 ||
                stride < width * fmt.bytes || (int64_t)stride * height > 512 * 1024 * 1024)
                return 0;
            fd = way_file(stride * height);
            if (fd < 0) return 0;
            uint32_t pool = ++w->last, buffer = ++w->last;
            uint32_t req[] = {w->shm, 0, pool, stride * height};
            way_send(w, req, sizeof(req), fd);
            WAY_SEND(w, pool, 0, buffer, 0, width, height, stride, e.args[0]);
            if (o)
                WAY_SEND(w, frame, 0, buffer);
            else
                WAY_SEND(w, frame, 0, buffer, 1);
        } else if (e.op == (o ? 1u : 2u))
            invert = e.args[0] & 1;
        else if (e.op == (o ? 2u : 3u)) {
            ready = true;
            break;
        } else if (e.op == (o ? 3u : 4u))
            break;
    }
    if (fd < 0) return 0;
    uint8_t *map = ready ? mmap(NULL, stride * height, PROT_READ, MAP_SHARED, fd, 0) : MAP_FAILED;
    close(fd);
    if (map == MAP_FAILED) return 0;
    if (look) {
        way_look(map, width * fmt.bytes, stride, height, look);
        munmap(map, stride * height);
        return 1;
    }
    int t = o ? o->transform : 0, sw = t & 1 ? height : width, sh = t & 1 ? width : height;
    double scale = fmin(1.0, (double)limit / fmax(sw, sh));
    int dw = fmax(1, round(sw * scale)), dh = fmax(1, round(sh * scale));
    uint8_t *pixels = malloc((size_t)dw * dh * 3);
    WayJpeg jpeg = {0};
    if (pixels) {
        for (int y = 0; y < dh; y++)
            for (int x = 0; x < dw; x++) {
                int u = (int)((x + .5) * sw / dw), v = (int)((y + .5) * sh / dh);
                int sx = t & 1 ? v : u, sy = t & 1 ? u : v;
                if ((t & 3) == 2 || (t & 3) == 3) sx = width - 1 - sx;
                if ((t & 3) == 1 || (t & 3) == 2) sy = height - 1 - sy;
                if (t & 4) sx = width - 1 - sx;
                if (invert) sy = height - 1 - sy;
                way_rgb(fmt, map + sy * stride + sx * fmt.bytes, pixels + 3 * (y * dw + x));
            }
        if (!stbi_write_jpg_to_func(way_append, &jpeg, dw, dh, 3, pixels, quality)) jpeg.len = -1;
        free(pixels);
    }
    munmap(map, stride * height);
    if (!out || jpeg.len <= 0) {
        free(jpeg.bytes);
        return 0;
    }
    *out = jpeg.bytes;
    if (ow) *ow = dw;
    if (oh) *oh = dh;
    return jpeg.len;
}
#endif

// IPC is needed for window identity and focus. Never retry an action after
// writing to a socket: a lost response doesn't mean it wasn't delivered.
static int hypr_connect(void) {
    const char *dir = getenv("XDG_RUNTIME_DIR"), *sig = getenv("HYPRLAND_INSTANCE_SIGNATURE");
    char path[256];
    if (!dir || !sig || !*sig || strchr(sig, '/') ||
        snprintf(path, sizeof(path), "%s/hypr/%s/.socket.sock", dir, sig) >= (int)sizeof(path))
        return -1;
    return local_socket(path);
}

static char *hypr_request(const char *cmd) {
    int fd = hypr_connect();
    way_ipc_pid = fd < 0 ? 0 : way_peer(fd);
    if (fd < 0) {
        char exe[256], args[4096];
        if (!find_in_path("hyprctl", exe, sizeof(exe)) || strlen(cmd) >= sizeof(args)) return NULL;
        bool json = !strncmp(cmd, "j/", 2);
        strcpy(args, cmd + (json ? 2 : 1));
        char *arg = strchr(args, ' ');
        if (arg) *arg++ = 0;
        char *argv[5];
        int argc = 0;
        argv[argc++] = exe;
        argv[argc++] = args;
        if (arg && *arg) argv[argc++] = arg;
        if (json) argv[argc++] = "-j";
        argv[argc] = NULL;
        uint8_t *buf = NULL;
        if (run_argv_io_timeout(argv, NULL, NULL, 0, 2000, &buf, 1024 * 1024) < 0) {
            free(buf);
            return NULL;
        }
        return (char *)buf;
    }
    size_t cap = 4096, n = 0;
    char *buf = malloc(cap);
    if (buf && socket_write(fd, cmd, strlen(cmd), -1)) {
        while (1) {
            ssize_t got = recv(fd, buf + n, cap - n - 1, 0);
            if (got < 0 && errno == EINTR) continue;
            if (got < 0) break;
            if (!got) {
                close(fd);
                buf[n] = 0;
                return buf;
            }
            n += got;
            if (n + 1 == cap) {
                if (cap >= 4 * 1024 * 1024) break;
                char *more = realloc(buf, cap *= 2);
                if (!more) break;
                buf = more;
            }
        }
    }
    close(fd);
    free(buf);
    return NULL;
}

static bool hypr_ok(const char *cmd) {
    char *r = hypr_request(cmd);
    bool ok = r && !strncmp(r, "ok", 2) && !r[2 + strspn(r + 2, " \t\r\n")];
    free(r);
    return ok;
}

static bool hypr_lua(void) {
    static _Thread_local int mode;
    if (!mode) mode = hypr_ok("/dispatch hl.dsp.no_op()") ? 1 : -1;
    return mode == 1;
}

static bool hypr_address(const char *s) {
    return s && !strncmp(s, "0x", 2) && s[2] && strlen(s) <= 18 && !s[2 + strspn(s + 2, "0123456789abcdefABCDEF")] &&
           strtoull(s, NULL, 16) != 0;
}

static char *sway_request(uint32_t type, const char *cmd) {
    int fd = local_socket(getenv("SWAYSOCK"));
    way_ipc_pid = fd < 0 ? 0 : way_peer(fd);
    if (fd < 0) return NULL;
    uint32_t len = strlen(cmd);
    char header[14] = "i3-ipc";
    memcpy(header + 6, &len, 4);
    memcpy(header + 10, &type, 4);
    char *r = NULL;
    if (socket_write(fd, header, 14, -1) && socket_write(fd, cmd, len, -1) && socket_read(fd, header, 14) &&
        !memcmp(header, "i3-ipc", 6) && !memcmp(header + 10, &type, 4)) {
        memcpy(&len, header + 6, 4);
        if (len <= 8 * 1024 * 1024 && (r = malloc(len + 1))) {
            if (socket_read(fd, r, len))
                r[len] = 0;
            else {
                free(r);
                r = NULL;
            }
        }
    }
    close(fd);
    return r;
}

// Skip quoted strings (including escaped backslashes) and nested values.
// Compositor replies are bounded, NUL-terminated JSON.
static const char *way_end(const char *p) {
    int depth = 0;
    do {
        if (*p == '"') {
            p++;
            while (*p && *p != '"') {
                if (*p == '\\' && p[1]) p++;
                p++;
            }
            if (!*p) return NULL;
        } else if (*p == '{' || *p == '[')
            depth++;
        else if (*p == '}' || *p == ']')
            depth--;
        else if (!depth)
            return p + strcspn(p, ",}] \r\n\t");
        p++;
    } while (*p && depth);
    return depth ? NULL : p;
}

static const char *way_member(const char *obj, const char *key) {
    if (obj) obj += strspn(obj, " \n\r\t");
    if (!obj || *obj != '{') return NULL;
    const char *p = obj + 1;
    while (p) {
        p += strspn(p, ", \r\n\t");
        if (*p != '"') break;
        const char *end = way_end(p);
        if (!end) return NULL;
        const char *value = end + strspn(end, ": \r\n\t");
        if ((size_t)(end - p) == strlen(key) + 2 && !strncmp(p + 1, key, strlen(key))) return value;
        if (!*value || *value == '}' || *value == ']') break;
        p = way_end(value);
    }
    return NULL;
}

static int way_number(const char *obj, const char *key, int fallback) {
    const char *p = way_member(obj, key);
    return p && (isdigit((unsigned char)*p) || *p == '-') ? atoi(p) : fallback;
}

static bool way_true(const char *obj, const char *key) {
    const char *p = way_member(obj, key);
    return p && !strncmp(p, "true", 4);
}

static const char *way_first(const char *array) {
    if (!array || *array != '[') return NULL;
    const char *p = array + 1;
    p += strspn(p, " \r\n\t");
    return *p == '{' ? p : NULL;
}

static const char *way_next(const char *p) {
    p = way_end(p);
    if (!p) return NULL;
    p += strspn(p, ", \r\n\t");
    return *p == '{' ? p : NULL;
}

static bool way_control(LinuxWmRoute wm, const char *id, bool quit) {
    char cmd[192];
    if (wm == LINUX_WM_HYPRLAND && hypr_address(id)) {
        if (hypr_lua())
            snprintf(cmd, sizeof(cmd), "/dispatch hl.dsp.%s({window=\"address:%s\"})", quit ? "window.close" : "focus",
                     id);
        else
            snprintf(cmd, sizeof(cmd), "/dispatch %swindow address:%s", quit ? "close" : "focus", id);
        return hypr_ok(cmd);
    }
    if (wm != LINUX_WM_SWAY || !*id || id[strspn(id, "0123456789")]) return false;
    snprintf(cmd, sizeof(cmd), "[con_id=%s] %s", id, quit ? "kill" : "focus");
    char *r = sway_request(0, cmd);
    bool ok = way_true(way_first(r), "success");
    free(r);
    return ok;
}

static bool hypr_visible(const char *obj, const char *monitors) {
    if (way_true(obj, "pinned")) return true;
    const char *own = way_member(obj, "workspace");
    int ws = way_number(own, "id", 0);
    // A window on a closed special workspace still says "visible", and newer versions leave the
    // id out there: ask the monitors which special workspace is open, by name.
    char name[128] = {0}, open[128];
    const char *end = own ? way_end(own) : NULL;
    if (end) json_find_str(own, end, "name", name, sizeof(name));
    bool special = !strncmp(name, "special", 7);
    if (!ws && !special) return way_true(obj, "visible");
    for (const char *m = way_first(monitors); m; m = way_next(m)) {
        const char *sp = way_member(m, "specialWorkspace");
        if (special) {
            open[0] = 0;
            if (sp && (end = way_end(sp))) json_find_str(sp, end, "name", open, sizeof(open));
            if (open[0] && !strcmp(open, name)) return true;
        } else if (way_number(way_member(m, "activeWorkspace"), "id", 0) == ws) return true;
    }
    return false;
}

static _Thread_local bool way_overflow;
static void way_add(LinuxWmRoute wm, CuaWindowInfo info, const char *id, bool focused, bool floating) {
    if (g_wl_cache_count == WL_CACHE_CAP) {
        way_overflow = true;
        return;
    }
    WlWindowEntry *e = &g_wl_cache[g_wl_cache_count++];
    if (!info.app_name[0]) copy_str(info.app_name, sizeof(info.app_name), "Wayland");
    if (!info.title[0]) copy_str(info.title, sizeof(info.title), info.app_name);
    copy_str(info.bundle_id, sizeof(info.bundle_id), info.app_name);
    info.is_chromium = strcasestr(info.app_name, "chrom") || strcasestr(info.app_name, "helium") || strcasestr(info.title, "chromium");
    info.is_off_space = !info.is_onscreen;
    *e = (WlWindowEntry){.valid = true,
                         .wm = wm,
                         .info = info,
                         .tile_visible = info.is_onscreen,
                         .focused = focused,
                         .floating = floating};
    copy_str(e->native_handle, sizeof(e->native_handle), id);
}

static void sway_walk(const char *p, int depth, bool floating) {
    if (!p || depth > 64) {
        way_overflow = true;
        return;
    }
    const char *type = way_member(p, "type");
    if (!type) return;
    floating |= !strncmp(type, "\"floating_con\"", 14);
    int pid = way_number(p, "pid", -1);
    if (pid >= 0 && (!strncmp(type, "\"con\"", 5) || floating)) {
        const char *end = way_end(p), *rect = way_member(p, "rect"), *inner = way_member(p, "window_rect");
        CuaWindowInfo i = {.pid = pid, .window_id = way_number(p, "id", 0), .is_onscreen = way_true(p, "visible")};
        if (!end || !rect || !i.window_id) {
            way_overflow = true;
            return;
        }
        i.x = way_number(rect, "x", 0) + way_number(inner, "x", 0);
        i.y = way_number(rect, "y", 0) + way_number(inner, "y", 0);
        i.w = way_number(inner, "width", way_number(rect, "width", 0));
        i.h = way_number(inner, "height", way_number(rect, "height", 0));
        json_find_str(p, end, "name", i.title, sizeof(i.title));
        if (!json_find_str(p, end, "app_id", i.app_name, sizeof(i.app_name)))
            json_find_str(p, end, "class", i.app_name, sizeof(i.app_name));
        char id[32];
        snprintf(id, sizeof(id), "%u", i.window_id);
        way_add(LINUX_WM_SWAY, i, id, way_true(p, "focused"), floating);
    }
    for (int k = 0; k < 2; k++) {
        const char *arr = way_member(p, k ? "floating_nodes" : "nodes");
        for (const char *child = way_first(arr); child; child = way_next(child))
            sway_walk(child, depth + 1, floating || k);
    }
}

static uint32_t hypr_window_id(const char *address) {
    uint32_t id = fnv1a_str64(address) & 0x7FFFFFFFU;
    return id < 100 ? id + 100 : id;
}

static bool way_refresh(LinuxWmRoute wm) {
    g_wl_cache_count = 0;
    way_overflow = false;
    if (wm == LINUX_WM_SWAY) {
        char *tree = sway_request(4, "");
        bool ok = tree && *tree == '{' && way_end(tree);
        if (ok) sway_walk(tree, 0, false);
        free(tree);
        return ok;
    }
    char *clients = hypr_request("j/clients");
    if (!clients || *clients != '[' || !way_end(clients)) {
        free(clients);
        return false;
    }
    char *monitors = hypr_request("j/monitors");
    for (const char *p = way_first(clients); p; p = way_next(p)) {
        const char *end = way_end(p);
        if (!end || !json_find_bool(p, end, "mapped", true) || way_true(p, "hidden")) continue;
        CuaWindowInfo i = {.pid = way_number(p, "pid", 0), .is_onscreen = hypr_visible(p, monitors)};
        char addr[64] = {0};
        if (!json_find_str(p, end, "address", addr, sizeof(addr)) || !hypr_address(addr) ||
            !json_find_pair(p, end, "at", &i.x, &i.y) || !json_find_pair(p, end, "size", &i.w, &i.h)) {
            way_overflow = true;
            continue;
        }
        i.window_id = hypr_window_id(addr);
        json_find_str(p, end, "class", i.app_name, sizeof(i.app_name));
        json_find_str(p, end, "title", i.title, sizeof(i.title));
        if (g_wl_cache_count == WL_CACHE_CAP) {
            way_overflow = true;
            break;
        }
        way_add(wm, i, addr, way_number(p, "focusHistoryID", -1) == 0, way_true(p, "floating"));
        g_wl_cache[g_wl_cache_count - 1].xwayland = way_true(p, "xwayland");
    }
    free(clients);
    free(monitors);
    return true;
}

static int way_list(LinuxWmRoute wm, CuaWindowInfo *out, int cap) {
    if (!way_refresh(wm)) return 0;
    int n = 0;
    for (int k = 0; k < g_wl_cache_count && n < cap; k++) {
        CuaWindowInfo *i = &g_wl_cache[k].info;
        if (i->w >= 40 && i->h >= 30) out[n++] = *i;
    }
    return n;
}

static bool hypr_locked(void) {
    char *r = hypr_request("j/locked");
    bool locked = way_true(r, "locked");
    free(r);
    return locked;
}

static bool way_native(LinuxWmRoute wm) {
    return wm == LINUX_WM_HYPRLAND || wm == LINUX_WM_SWAY;
}

static bool way_target(LinuxWmRoute wm, int pid, uint32_t wid, WlWindowEntry *dest) {
    if (!way_refresh(wm) || way_overflow || (!wid && pid <= 0)) return false;
    bool found = false;
    for (int k = 0; k < g_wl_cache_count; k++) {
        WlWindowEntry *e = &g_wl_cache[k];
        if (wid && e->info.window_id != wid) continue;
        if (pid > 0 && e->info.pid != pid) continue;
        if (found && wid) return false;
        if (e->info.w <= 0 || e->info.h <= 0) return false;
        if (!found || e->focused) *dest = *e;
        found = true;
    }
    return found;
}

static int way_active(LinuxWmRoute wm, char id[64]) {
    *id = 0;
    if (wm == LINUX_WM_HYPRLAND) {
        char *r = hypr_request("j/activewindow");
        if (!r) return 0;
        json_find_str(r, r + strlen(r), "address", id, 64);
        int pid = way_number(r, "pid", 0);
        free(r);
        if (!hypr_address(id)) *id = 0;
        return pid;
    }
    if (way_refresh(wm))
        for (int k = 0; k < g_wl_cache_count; k++) {
            WlWindowEntry *e = &g_wl_cache[k];
            if (e->focused) {
                copy_str(id, 64, e->native_handle);
                return e->info.pid;
            }
        }
    return 0;
}

static bool way_cursor(int *x, int *y) {
    char *r = hypr_request("j/cursorpos");
    if (!r) return false;
    *x = way_number(r, "x", INT32_MIN);
    *y = way_number(r, "y", INT32_MIN);
    free(r);
    return *x != INT32_MIN && *y != INT32_MIN;
}

static bool way_inside(const CuaWindowInfo *i, int x, int y) {
    return x >= i->x && x < i->x + i->w && y >= i->y && y < i->y + i->h;
}

static bool way_obscured(const WlWindowEntry *target, int x, int y, int width, int height) {
    for (int k = 0; k < g_wl_cache_count; k++) {
        WlWindowEntry *e = &g_wl_cache[k];
        if (e->info.window_id == target->info.window_id || !e->tile_visible) continue;
        if (target->floating && !e->floating) continue;
        if (x < e->info.x + e->info.w && y < e->info.y + e->info.h && x + width > e->info.x && y + height > e->info.y)
            return true;
    }
    return false;
}

static uint64_t hypr_layer(int x, int y) {
    char *r = hypr_request("j/layers");
    if (!r || *r != '{' || !way_end(r)) {
        free(r);
        return UINT64_MAX;
    }
    // Only the layers over the point count, so a clock ticking elsewhere isn't a change, and
    // neither is the agents' own cursor: it takes no input.
    uint64_t signature = 0;
    for (const char *p = r; (p = strstr(p, "\"levels\"")); p += 8) {
        const char *levels = p + 8 + strspn(p + 8, ": \r\n\t");
        for (int k = 2; k <= 3; k++) {
            const char *array = way_member(levels, k == 2 ? "2" : "3");
            for (const char *l = way_first(array); l; l = way_next(l)) {
                int lx = way_number(l, "x", 0), ly = way_number(l, "y", 0);
                if (x >= lx && y >= ly && x < lx + way_number(l, "w", 0) && y < ly + way_number(l, "h", 0)) {
                    const char *end = way_end(l), *name = way_member(l, "namespace");
                    if (!end || !name || !strncmp(name, "\"diri-cua\"", 10)) continue;
                    for (const char *c = l; c < end; c++) signature = (signature ^ (uint8_t)*c) * 1099511628211ull + 1;
                    if (!signature || signature == UINT64_MAX) signature = 1;
                }
            }
        }
    }
    free(r);
    return signature;
}

static WayOutput *way_output(Way *w, int x, int y) {
    for (int i = 0; i < w->count; i++) {
        WayOutput *o = &w->outputs[i];
        if (x >= o->x && y >= o->y && x < o->x + o->w && y < o->y + o->h) return o;
    }
    return NULL;
}
#ifndef DIRI_ROUTES_ONLY
static int way_image(LinuxWmRoute wm, uint32_t wid, int limit, int quality, uint8_t **out, int *ow, int *oh, WayLook *look) {
    WlWindowEntry e;
    Way w;
    if (!way_target(wm, 0, wid, &e) || !way_open(&w, wm == LINUX_WM_SWAY)) return 0;
    int n = 0;
    CuaWindowInfo *i = &e.info;
    if (wm == LINUX_WM_HYPRLAND) {
        uint32_t handle = strtoull(e.native_handle, NULL, 16);
        bool unique = true;
        for (int k = 0; k < g_wl_cache_count; k++) {
            WlWindowEntry *other = &g_wl_cache[k];
            if (other->info.window_id != wid && (uint32_t)strtoull(other->native_handle, NULL, 16) == handle)
                unique = false;
        }
        if (unique && handle) n = way_capture(&w, handle, NULL, i, limit, quality, out, ow, oh, look);
    } else if (e.tile_visible && !way_obscured(&e, i->x, i->y, i->w, i->h)) {
        WayOutput *o = way_output(&w, i->x, i->y);
        if (o && o == way_output(&w, i->x + i->w - 1, i->y + i->h - 1))
            n = way_capture(&w, 0, o, i, limit, quality, out, ow, oh, look);
        // This is a piece of the screen. It shows something else if the window left meanwhile.
        WlWindowEntry now;
        if (n > 0 && out && (!way_target(wm, 0, wid, &now) || !now.tile_visible || now.info.x != i->x || now.info.y != i->y ||
                             now.info.w != i->w || now.info.h != i->h || way_obscured(&now, i->x, i->y, i->w, i->h))) {
            free(*out);
            *out = NULL;
            n = 0;
        }
    }
    close(w.fd);
    return n;
}
#endif

// A frame at 30 a second, the slowest a program in use draws, and some to spare.
#define WAY_FRAME 40000

#ifndef DIRI_ROUTES_ONLY
// Returns once the window has drawn something and all but stopped changing, or after `max_ms`: a
// video never stops. An agent then sees the result of an action without guessing a pause.
void cua_linux_settle(uint32_t wid, int max_ms) {
    LinuxRoutes r;
    linux_detect_routes(&r);
    if (r.capture != LINUX_CAP_WAYLAND) return;
    int64_t until = now_ms_monotonic() + max_ms;
    static _Thread_local WayLook was, now;
    was.plain = true;
    now.until = until;
    usleep(WAY_FRAME); // to take the input and draw
    while (now_ms_monotonic() < until) {
        if (!way_image(r.wm, wid, 0, 0, NULL, NULL, NULL, &now)) return;
        int changed = 0; // a caret or a spinner takes a few parts
        for (int i = 0; i < WAY_PARTS * WAY_PARTS; i++) changed += now.part[i] != was.part[i];
        if (!now.plain && !was.plain && changed <= 6) return;
        was = now;
        usleep(20000);
    }
}
#endif

static uint32_t way_pointer(Way *w) {
    uint32_t p = ++w->last;
    if (!w->pointer_mgr || !w->seat || !WAY_SEND(w, w->pointer_mgr, 0, w->seat, p)) return 0;
    return p;
}

static bool way_move(Way *w, uint32_t p, int x, int y) {
    if (!way_output(w, x, y)) return false;
    int l = x, t = y, r = x, b = y;
    for (int k = 0; k < w->count; k++) {
        WayOutput *o = &w->outputs[k];
        if (o->x < l) l = o->x;
        if (o->y < t) t = o->y;
        if (o->x + o->w > r) r = o->x + o->w;
        if (o->y + o->h > b) b = o->y + o->h;
    }
    // Absolute motion spans the union of logical output extents, including
    // negative origins and gaps. No output transform applies to this device.
    // Aim at the middle of the pixel: the compositor divides by the extent, and an exact edge can
    // come back as 409.99, the pixel before.
    return WAY_SEND(w, p, 1, now_ms_monotonic(), 2 * (x - l) + 1, 2 * (y - t) + 1, 2 * (r - l), 2 * (b - t)) &&
           WAY_SEND(w, p, 4);
}
// Games that keep a pointer of their own add up relative motion, and a jump to a place sends them
// none. So go there by the distance first, then settle on the exact pixel.
static bool way_glide(Way *w, uint32_t p, LinuxWmRoute wm, int x, int y) {
    int cx, cy;
    if (!way_output(w, x, y)) return false;
    if (wm == LINUX_WM_HYPRLAND && way_cursor(&cx, &cy) && (cx != x || cy != y)) {
        if (!WAY_SEND(w, p, 0, now_ms_monotonic(), (x - cx) * 256, (y - cy) * 256) || !WAY_SEND(w, p, 4) || !way_sync(w)) return false;
        if (way_cursor(&cx, &cy) && cx == x && cy == y) return true;
    }
    return way_move(w, p, x, y);
}
typedef struct {
    char id[64];
    int x, y;
    bool cursor;
} WayPrior;
static WayPrior way_save(LinuxWmRoute wm) {
    WayPrior s = {0};
    way_active(wm, s.id);
    if (wm == LINUX_WM_HYPRLAND) s.cursor = way_cursor(&s.x, &s.y);
    return s;
}

static bool way_is_active(LinuxWmRoute wm, const char *id) {
    char active[64];
    way_active(wm, active);
    return !strcmp(id, active);
}

static int hypr_follow(void);
static void way_restore(Way *w, uint32_t p, LinuxWmRoute wm, WayPrior *prior, const char *target) {
    // Explicit focus may warp the cursor. Restore it first in that case,
    // then recheck focus after the move. Leave newly opened dialogs alone.
    char current[64];
    way_active(wm, current);
    if (*current && strcmp(current, target) && strcmp(current, prior->id)) return;
    if (*prior->id && strcmp(current, prior->id) && (!p || (wm == LINUX_WM_HYPRLAND && hypr_follow() != 1)))
        way_control(wm, prior->id, false);
    if (prior->cursor) {
        if (!p) p = way_pointer(w);
        if (p && way_glide(w, p, wm, prior->x, prior->y)) way_sync(w);
    }
    if (*prior->id && !way_is_active(wm, prior->id)) way_control(wm, prior->id, false);
}
// Actions that follow one another in a script share one visit to the window: the person's focus
// and pointer go back after the last, not in between. The seat stays taken for as long, or another
// agent would start from this one's window and give the focus back to it.
static _Thread_local struct {
    bool next, held;
    int seat;
    LinuxWmRoute wm;
    WayPrior prior;
    char target[64];
} way_visit;
static WayPrior way_enter(LinuxWmRoute wm) {
    return way_visit.held ? way_visit.prior : way_save(wm);
}
static void way_leave(Way *w, uint32_t p, LinuxWmRoute wm, WayPrior *prior, const char *target, bool ok) {
    if (ok && way_visit.next) {
        way_visit.held = true;
        way_visit.wm = wm;
        way_visit.prior = *prior;
        copy_str(way_visit.target, sizeof(way_visit.target), target);
        return;
    }
    way_visit.held = false;
    way_restore(w, p, wm, prior, target);
}
typedef enum { WAY_CLICK, WAY_RIGHT, WAY_DRAG, WAY_SCROLL, WAY_HOVER } WayAction;
static _Thread_local const char *way_error;
const char *cua_linux_input_error(void) {
    return way_error ? way_error : "";
}

static bool way_fail(const char *message) {
    way_error = message;
    return false;
}

static bool way_safe(WlWindowEntry *e, int x, int y) {
    if (!e->tile_visible) return way_fail("Show the target workspace before using the pointer.");
    if (!way_inside(&e->info, x, y)) return way_fail("The point is outside the window.");
    if (way_obscured(e, x, y, 1, 1)) return way_fail("Another window or panel covers the target point.");
    return true;
}

static int way_pixel(float norm, float size) {
    return (int)fmin(floor(norm * size), size - 1);
}

static int hypr_follow(void) {
    char *r = hypr_request("j/getoption input:follow_mouse");
    int mode = way_number(r, "int", 0);
    free(r);
    return mode;
}
// Hyprland publishes layer bounds, but not input regions. Only a focus
// transition caused by this motion proves that a layer let it through.
// If already active, begin the probe on a different visible tiled window.
static bool hypr_probe_start(const WlWindowEntry *target) {
    if (hypr_follow() != 1) return false;
    for (int k = 0; k < g_wl_cache_count; k++) {
        WlWindowEntry *other = &g_wl_cache[k];
        if (!other->tile_visible || other->floating || other->info.window_id == target->info.window_id) continue;
        if (way_control(other->wm, other->native_handle, false) && way_is_active(other->wm, other->native_handle))
            return true;
    }
    return false;
}
// Different target PIDs still share one seat. Serialize complete input
// transactions including focus and cursor restoration.
static pthread_mutex_t way_seat_lock = PTHREAD_MUTEX_INITIALIZER;
// Each chat runs its own diri-cua, and they share the seat too, so the lock is also a
// file in the session's private runtime folder. The kernel drops it if a process dies.
static int way_seat_begin(void) {
    if (way_visit.held) return way_visit.seat;
    pthread_mutex_lock(&way_seat_lock);
    char path[256];
    const char *dir = getenv("XDG_RUNTIME_DIR");
    if (!dir || !*dir || snprintf(path, sizeof(path), "%s/diri-cua-seat.lock", dir) >= (int)sizeof(path)) return -1;
    int fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return -1;
    int64_t until = now_ms_monotonic() + 10000;
    while (flock(fd, LOCK_EX | LOCK_NB)) {
        if ((errno != EWOULDBLOCK && errno != EINTR) || now_ms_monotonic() > until) {
            close(fd);
            return -2;
        }
        usleep(5000);
    }
    return fd;
}
static void way_seat_end(int fd) {
    if (way_visit.held) {
        way_visit.seat = fd;
        return;
    }
    if (fd >= 0) close(fd);
    pthread_mutex_unlock(&way_seat_lock);
}
static bool way_mouse_locked(LinuxWmRoute wm, int pid, uint32_t wid, float nx, float ny, WayAction action, bool twice,
                             float dx, float dy, int ms) {
    way_error = NULL;
    WlWindowEntry e;
    if (wm == LINUX_WM_HYPRLAND && hypr_locked()) return way_fail("Unlock the screen before sending input.");
    if (!wid || !way_target(wm, pid, wid, &e)) return way_fail("Could not identify the target window.");
    if (!(nx >= 0 && nx <= 1 && ny >= 0 && ny <= 1 && isfinite(dx) && isfinite(dy)))
        return way_fail("Invalid pointer coordinates.");
    int x = e.info.x + way_pixel(nx, e.info.w), y = e.info.y + way_pixel(ny, e.info.h);
    int ex = x, ey = y;
    if (!way_safe(&e, x, y)) return false;
    bool slow = e.xwayland;
    if (action == WAY_DRAG) {
        if (dx < 0 || dx > 1 || dy < 0 || dy > 1) return way_fail("Invalid drag destination.");
        ex = e.info.x + way_pixel(dx, e.info.w);
        ey = e.info.y + way_pixel(dy, e.info.h);
        if (!way_safe(&e, ex, ey)) return false;
    }
    Way w;
    if (!way_open(&w, true)) return way_fail("Could not read the display layout.");
    WayPrior prior = way_enter(wm);
    bool ok = false;
    uint32_t p = way_pointer(&w);
    bool hypr = wm == LINUX_WM_HYPRLAND;
    if (!p || (hypr && !prior.cursor) || !way_output(&w, x, y) || !way_output(&w, ex, ey)) goto done;
    CuaWindowInfo before = e.info;
    bool started_elsewhere = !way_is_active(wm, e.native_handle), arrived = started_elsewhere;
    uint64_t layer = hypr ? hypr_layer(x, y) : 0;
    if (layer == UINT64_MAX) {
        way_fail("Could not check for panels.");
        goto done;
    }
    bool probing = layer && !started_elsewhere;
    if (probing) {
        started_elsewhere = hypr_probe_start(&e);
        if (!started_elsewhere) {
            way_fail("Could not verify whether a panel covers this point.");
            goto done;
        }
    }
    // Under a panel only the focus change tells who has the pointer, so go there in one step: a
    // relative move that lands beside the point could bring the change and the correction the panel.
    if (!(layer ? way_move(&w, p, x, y) : way_glide(&w, p, wm, x, y)) || !way_sync(&w)) {
        if (probing) way_control(wm, prior.id, false);
        goto restore;
    }
    bool active = way_is_active(wm, e.native_handle);
    bool transitioned = started_elsewhere && active;
    if (layer && !transitioned) {
        if (probing) way_control(wm, prior.id, false);
        way_fail("A panel may be intercepting the pointer here.");
        goto restore;
    }
    // With follow_mouse=0 Hyprland keeps *pointer* focus on the old
    // window too. In mode 2 and Sway, scrolling doesn't need key focus.
    bool need_focus = action != WAY_SCROLL && action != WAY_HOVER;
    if (!active && (need_focus || (hypr && hypr_follow() == 0))) {
        if (!way_target(wm, pid, wid, &e) || !way_safe(&e, x, y) || !way_control(wm, e.native_handle, false) ||
            !way_glide(&w, p, wm, x, y) || !way_sync(&w)) {
            if (!way_error) way_fail("Could not focus the target window.");
            goto restore;
        }
        need_focus = true;
    }
    // A program draws its controls once a frame and has to see the pointer over one before
    // it takes a press there. SDL, and most X11 games with it, also throws away a press that
    // comes right after the focus, and a game in the background may draw 30 frames a second.
    if (action != WAY_HOVER && (arrived || !slow)) usleep(arrived && slow ? 150000 : 8000);
    // Games put the pointer in the middle of their window when they get the focus. Go back
    // to the point; the loop below still checks everything before it presses.
    for (int again = 0; hypr && arrived && again < 2; again++) {
        int cx, cy;
        if (!way_cursor(&cx, &cy) || (cx == x && cy == y) || !way_is_active(wm, e.native_handle)) break;
        if (!way_glide(&w, p, wm, x, y) || !way_sync(&w)) break;
        usleep(slow ? 50000 : 16000);
    }
    // An X11 program that grabs the mouse isn't told where the pointer is when it gets the
    // focus, only when it next moves. A hand always moves a little; so do this.
    if (slow && action != WAY_HOVER) {
        int side = x + 1 < e.info.x + e.info.w ? x + 1 : x - 1;
        if (!way_glide(&w, p, wm, side, y) || !way_sync(&w)) goto restore;
        usleep(2000);
        if (!way_glide(&w, p, wm, x, y) || !way_sync(&w)) goto restore;
        usleep(WAY_FRAME);
    }
    for (int click = 0; click < 1 + twice; click++) {
        int cx, cy;
        if (!way_target(wm, pid, wid, &e) || !way_safe(&e, x, y) || e.info.x != before.x || e.info.y != before.y ||
            e.info.w != before.w || e.info.h != before.h || (need_focus && !way_is_active(wm, e.native_handle)) ||
            (hypr && ((layer != hypr_layer(x, y)) || !way_cursor(&cx, &cy) || cx != x || cy != y))) {
            if (!way_error) way_fail("The target or pointer changed. Observe again.");
            goto restore;
        }
        if (action == WAY_HOVER) {
            usleep(180000);
            ok = true;
            goto restore;
        }
        if (action == WAY_SCROLL) {
            WAY_SEND(&w, p, 5, 0);
            if (dy) WAY_SEND(&w, p, 3, now_ms_monotonic(), 0, (int)(fmax(-32768, fmin(32768, dy)) * 256));
            if (dx) WAY_SEND(&w, p, 3, now_ms_monotonic(), 1, (int)(fmax(-32768, fmin(32768, dx)) * 256));
        } else {
            int btn = action == WAY_RIGHT ? 273 : 272;
            WAY_SEND(&w, p, 2, now_ms_monotonic(), btn, 1);
            WAY_SEND(&w, p, 4);
            if (action == WAY_DRAG) {
                int steps = ms / 12 + 1;
                for (int k = 1; k <= steps; k++) {
                    usleep(1000 * ms / steps);
                    if (!way_glide(&w, p, wm, x + (ex - x) * k / steps, y + (ey - y) * k / steps)) break;
                }
            } else
                usleep(slow ? WAY_FRAME : WAY_FRAME / 2); // for programs that look at the button's state
            WAY_SEND(&w, p, 2, now_ms_monotonic(), btn, 0);
        }
        if (!WAY_SEND(&w, p, 4) || !way_sync(&w)) goto restore;
        // A second click must look like one, and a menu needs time to open before the focus leaves.
        bool last = click == twice, stays = way_visit.next || !strcmp(prior.id, e.native_handle);
        usleep(last && stays ? 2000 : WAY_FRAME);
    }
    ok = true;
restore:
    way_leave(&w, p, wm, &prior, e.native_handle, ok);
done:
    close(w.fd);
    if (!ok && !way_error) way_fail("Could not move the pointer to the target.");
    return ok;
}

// Whether another action follows straight on (session.odin).
void cua_linux_more(bool more) { way_visit.next = more; }
// Gives the focus and the pointer back if an action still has them. The seat is still taken.
static void way_visit_end(void) {
    if (!way_visit.held) return;
    Way w;
    if (way_open(&w, true)) {
        way_restore(&w, 0, way_visit.wm, &way_visit.prior, way_visit.target);
        close(w.fd);
    }
    way_visit.held = false;
}
// The end of an action. One that needed no visit of its own, like a shortcut sent to a window by its
// address, can still be the last of a run that has one.
static void way_action_end(int seat) {
    if (!way_visit.next) way_visit_end();
    way_seat_end(seat);
}
// The script is over, however it ended.
void cua_linux_done(void) {
    way_visit.next = false;
    if (way_visit.held) way_action_end(way_visit.seat);
}

static bool way_mouse(LinuxWmRoute wm, int pid, uint32_t wid, float nx, float ny, WayAction action, bool twice,
                      float dx, float dy, int ms) {
    int seat = way_seat_begin();
    bool ok = seat == -2 ? way_fail("Another agent is using the pointer and keyboard. Try again.")
                         : way_mouse_locked(wm, pid, wid, nx, ny, action, twice, dx, dy, ms);
    way_action_end(seat);
    return ok;
}

static bool way_keymap(Way *w, uint32_t kb, const char *map) {
    size_t n = strlen(map) + 1;
    int fd = way_file(n);
    if (fd < 0) return false;
    uint32_t req[] = {kb, 0, 1, n};
    bool ok = write(fd, map, n) == (ssize_t)n && way_send(w, req, sizeof(req), fd) && way_sync(w);
    close(fd);
    return ok;
}

typedef struct {
    uint32_t code, mods, sym;
} WayKey;
// XKB keycodes are evdev + 8. Nothing from the caller is interpolated
// into a dispatcher, including named keys and modifier names.
static const uint8_t way_print_keys[] = {10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 24, 25, 26, 27,
                                         28, 29, 30, 31, 32, 33, 34, 35, 38, 39, 40, 41, 42, 43, 44, 45,
                                         46, 47, 48, 49, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61};
static WayKey way_ascii(unsigned c) {
    static const char plain[] = "1234567890-=qwertyuiop[]asdfghjkl;'\x60\\zxcvbnm,./ ";
    static const char shift[] = "!@#$%^&*()_+QWERTYUIOP{}ASDFGHJKL:\"~|ZXCVBNM<>?";
    static const uint8_t codes[] = {10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 24, 25, 26, 27,
                                    28, 29, 30, 31, 32, 33, 34, 35, 38, 39, 40, 41, 42, 43, 44, 45,
                                    46, 47, 48, 49, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 65};
    if (c == '\n' || c == '\r') return (WayKey){36, 0, 0xff0d};
    if (c == '\t') return (WayKey){23, 0, 0xff09};
    if (c >= 32 && c < 127) {
        const char *p = strchr(plain, c);
        if (p) return (WayKey){codes[p - plain], 0, c};
        p = strchr(shift, c);
        if (p) return (WayKey){codes[p - shift], 1, c};
    }
    return (WayKey){0};
}

static WayKey way_named(const char *key, uint32_t mods) {
    static const struct {
        const char *name;
        uint32_t code, sym;
    } keys[] = {{"Return", 36, 0xff0d},      {"Enter", 36, 0xff0d},      {"Escape", 9, 0xff1b},
                {"Esc", 9, 0xff1b},          {"Backspace", 22, 0xff08},  {"Tab", 23, 0xff09},
                {"Space", 65, 32},           {"Delete", 119, 0xffff},    {"Home", 110, 0xff50},
                {"End", 115, 0xff57},        {"PageUp", 112, 0xff55},    {"PageDown", 117, 0xff56},
                {"Insert", 118, 0xff63},     {"ArrowLeft", 113, 0xff51}, {"ArrowUp", 111, 0xff52},
                {"ArrowRight", 114, 0xff53}, {"ArrowDown", 116, 0xff54}};
    if (!key || !*key) return (WayKey){0};
    if (!key[1]) {
        WayKey k = way_ascii(tolower((unsigned char)*key));
        k.mods |= mods;
        return k;
    }
    if ((*key == 'F' || *key == 'f') && !key[1 + strspn(key + 1, "0123456789")] && strlen(key) <= 3) {
        unsigned n = atoi(key + 1);
        if (n >= 1 && n <= 12) return (WayKey){n <= 10 ? 66 + n : 84 + n, mods, 0xffbd + n};
    }
    for (size_t i = 0; i < sizeof(keys) / sizeof(*keys); i++)
        if (!strcasecmp(key, keys[i].name) ||
            (!strncmp(keys[i].name, "Arrow", 5) && !strcasecmp(key, keys[i].name + 5)))
            return (WayKey){keys[i].code, mods, keys[i].sym};
    return (WayKey){0};
}

static void linux_mods(const char **name, uint32_t *mods) {
    if (!(*mods & 8)) return;
    *mods = (*mods & ~8u) | 2;
    if (!*name) return;
    if (!strcasecmp(*name, "ArrowUp") || !strcasecmp(*name, "Up")) *name = "Home";
    if (!strcasecmp(*name, "ArrowDown") || !strcasecmp(*name, "Down")) *name = "End";
}

static bool hypr_us(void) {
    char *devices = hypr_request("j/devices");
    bool ok = false;
    for (const char *p = way_first(way_member(devices, "keyboards")); p; p = way_next(p)) {
        if (!way_true(p, "main")) continue;
        const char *layout = way_member(p, "layout"), *variant = way_member(p, "variant");
        ok = layout && !strncmp(layout, "\"us", 3) && (layout[3] == '"' || layout[3] == ',') && variant &&
             variant[0] == '"' && (variant[1] == '"' || variant[1] == ',') && !way_true(p, "capsLock");
        break;
    }
    free(devices);
    return ok;
}

static bool hypr_keys(const char *id, const char *text, WayKey named) {
    if (!hypr_address(id)) return false;
    bool lua = hypr_lua();
    static const char *mods[] = {"", "SHIFT", "CTRL", "CTRL SHIFT", "ALT", "ALT SHIFT", "CTRL ALT", "CTRL ALT SHIFT"};
    do {
        char cmd[4096] = "/eval ";
        size_t used = strlen(cmd);
        do {
            WayKey k = text ? way_ascii((unsigned char)*text++) : named;
            if (!k.code || k.mods > 7) return false;
            if (!lua) {
                snprintf(cmd, sizeof(cmd), "/dispatch sendshortcut %s,code:%u,address:%s", mods[k.mods], k.code, id);
                break;
            }
            int n = snprintf(cmd + used, sizeof(cmd) - used,
                             "hl.dispatch(hl.dsp.send_shortcut({mods=\"%s\",key=\"code:%u\",window=\"address:%s\"}));",
                             mods[k.mods], k.code, id);
            if (n < 0 || (size_t)n >= sizeof(cmd) - used) return false;
            used += n;
        } while (text && *text && used + 160 < sizeof(cmd));
        if (!hypr_ok(cmd)) return false;
    } while (text && *text);
    return true;
}

static bool way_utf8(const char **s, uint32_t *cp) {
    const unsigned char *p = (const unsigned char *)*s;
    unsigned first = *p++, n = first < 128   ? 0
                               : first < 194 ? 4
                               : first < 224 ? 1
                               : first < 240 ? 2
                               : first < 245 ? 3
                                             : 4;
    if (n > 3) return false;
    unsigned c = n ? first & (63 >> n) : first;
    for (unsigned i = 0; i < n; i++) {
        if ((*p & 192) != 128) return false;
        c = (c << 6) | (*p++ & 63);
    }
    if ((n == 2 && c < 2048) || (n == 3 && c < 65536) || (c >= 0xd800 && c <= 0xdfff) || c > 0x10ffff) return false;
    if (c < 32 && c != '\t' && c != '\r' && c != '\n') return false;
    *cp = c;
    *s = (const char *)p;
    return true;
}

static bool way_type(Way *w, const WlWindowEntry *e, const char *text, WayKey key) {
    uint32_t kb = ++w->last;
    if (!w->key_mgr || !w->seat || !WAY_SEND(w, w->key_mgr, 0, w->seat, kb)) return false;
    do {
        // Borrow only keys that print. Higher codes include Super and the media keys, and
        // apps and compositors act on those by code whatever symbol they carry. Numeric
        // keysyms avoid quoting user text and work without a matching system layout.
        char map[8192] = "xkb_keymap { xkb_keycodes { minimum=8; maximum=255; ";
        unsigned codes[64], syms[64], count = 0;
        size_t pos = strlen(map);
        do {
            uint32_t sym = key.sym;
            if (text) {
                uint32_t c;
                if (!way_utf8(&text, &c)) return false;
                sym = c < 128 ? way_ascii(c).sym : c <= 255 ? c : 0x1000000 | c;
            }
            if (!sym) return false;
            codes[count] = text ? way_print_keys[count] : key.code;
            syms[count] = sym;
            pos += snprintf(map + pos, sizeof(map) - pos, "<K%u>=%u;", count, codes[count]);
            count++;
            // Enter and Tab can open or reach another window: look again before what follows.
        } while (text && *text && syms[count - 1] != 0xff0d && syms[count - 1] != 0xff09 && count < sizeof(way_print_keys));
        pos += snprintf(
            map + pos, sizeof(map) - pos,
            "}; xkb_types { include \"complete\" }; xkb_compatibility { include \"complete\" }; xkb_symbols { ");
        for (unsigned j = 0; j < count; j++)
            pos += snprintf(map + pos, sizeof(map) - pos, "key <K%u> { [ 0x%x ] };", j, syms[j]);
        strcpy(map + pos, "}; };");
        if (!way_keymap(w, kb, map)) return false;
        if (!way_is_active(e->wm, e->native_handle)) return way_fail("The window lost the focus while typing. Look at it before typing the rest.");
        uint32_t mask = (key.mods & 1) | ((key.mods & 6) << 1);
        if (mask) WAY_SEND(w, kb, 2, mask, 0, 0, 0);
        for (unsigned j = 0; j < count; j++) {
            WAY_SEND(w, kb, 1, now_ms_monotonic(), codes[j] - 8, 1);
            if (!text && e->xwayland) {
                way_sync(w);
                usleep(WAY_FRAME); // as for the pointer
            }
            WAY_SEND(w, kb, 1, now_ms_monotonic(), codes[j] - 8, 0);
        }
        if (mask) WAY_SEND(w, kb, 2, 0, 0, 0, 0);
        if (!way_sync(w)) return false;
    } while (text && *text);
    return WAY_SEND(w, kb, 3) && way_sync(w);
}

static bool way_keys_locked(LinuxWmRoute wm, int pid, uint32_t wid, const char *text, const char *name, uint32_t mods,
                            char *method, int cap) {
    WlWindowEntry e;
    way_error = NULL;
    if (wm == LINUX_WM_HYPRLAND && hypr_locked()) return way_fail("Unlock the screen before sending input.");
    if (!way_target(wm, pid, wid, &e)) return way_fail("Could not identify the target window.");
    WayKey key = way_named(name, mods);
    if (!text && name && !key.code && !mods) {
        const char *p = name;
        unsigned cp;
        if (way_utf8(&p, &cp) && !*p) text = name;
    }
    if (!text && !key.code) return way_fail("Unsupported key name.");
    bool ascii = true;
    if (text)
        for (const char *p = text; *p;) {
            unsigned c;
            if (!way_utf8(&p, &c)) return way_fail("Invalid text for keyboard input.");
            if (!way_ascii(c).code) ascii = false;
        }
    // Clipboard offers are tied to keyboard focus. Keep it until the
    // client has had a chance to request the data after Ctrl+V.
    bool paste = !text && key.code == 55 && (key.mods & 2);
    // Hyprland's shortcuts give the window the focus and take it back for every key. A field that
    // completes what is typed then takes each letter as the last one and doubles the rest, so a
    // text is typed in one visit when the window can be seen.
    bool one_visit = text && *text && text[1] && e.tile_visible && !way_is_active(wm, e.native_handle);
    if (wm == LINUX_WM_HYPRLAND && ascii && !paste && !one_visit && !e.xwayland && hypr_us()) {
        copy_str(method, cap, "hyprland_shortcut");
        return hypr_keys(e.native_handle, text, key) || way_fail("Hyprland could not deliver the shortcut.");
    }
    Way w;
    if (!e.tile_visible) return way_fail("Show the target workspace before typing this text or key.");
    if (!way_open(&w, wm == LINUX_WM_HYPRLAND)) return way_fail("The virtual keyboard is unavailable.");
    if (!w.key_mgr || !w.seat) {
        close(w.fd);
        return way_fail("The virtual keyboard is unavailable.");
    }
    WayPrior prior = way_enter(wm);
    if (wm == LINUX_WM_HYPRLAND && !prior.cursor) {
        close(w.fd);
        return way_fail("Could not read the cursor position.");
    }
    bool focus = !way_is_active(wm, e.native_handle);
    bool ok = !focus || way_control(wm, e.native_handle, false);
    if (ok && focus && e.xwayland) usleep(150000); // see way_mouse_locked
    ok = ok && way_type(&w, &e, text, key);
    if (ok && paste) usleep(120000);
    if (strcmp(prior.id, e.native_handle)) way_leave(&w, 0, wm, &prior, e.native_handle, ok);
    close(w.fd);
    if (!ok) return way_error ? false : way_fail("Could not type into the target window.");
    copy_str(method, cap, "wayland_keyboard");
    return ok;
}

static bool way_keys(LinuxWmRoute wm, int pid, uint32_t wid, const char *text, const char *name, uint32_t mods,
                     char *method, int cap) {
    int seat = way_seat_begin();
    bool ok = seat == -2 ? way_fail("Another agent is using the pointer and keyboard. Try again.")
                         : way_keys_locked(wm, pid, wid, text, name, mods, method, cap);
    way_action_end(seat);
    return ok;
}
