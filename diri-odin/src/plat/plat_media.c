// Pictures at full size and videos in the Linux window: what platform_macos.m does for attachment_zoom.odin
// and video_bridge.m for inline_video.odin.
//
// ffmpeg reads the videos, as a process of its own: it knows every format, a broken file can't take the
// window down, and nothing of it is in memory until a video is there. Where it isn't installed a video is a
// link that opens in the system's player, as before.
//
// A video is three threads' work. One reads frames from ffmpeg into a ring of a few; one hands its sound to
// the system's player for raw sound; the main thread keeps the clock and shows the frame that is due.

#define _GNU_SOURCE
#include "plat.h"
#include "plat_thread.h"

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

// A path as it is; a file:// address without its escapes. NULL: a web address, or too long.
static const char *local_path(const char *s, char *buf, size_t cap) {
    if (strncmp(s, "http://", 7) == 0 || strncmp(s, "https://", 8) == 0) return NULL;
    bool url = strncmp(s, "file://", 7) == 0;
    if (url) s += 7;
    size_t n = 0;
    for (; *s; s++) {
        if (n + 1 >= cap) return NULL;
        unsigned v;
        if (url && *s == '%' && s[1] && s[2] && sscanf(s + 1, "%2x", &v) == 1) { buf[n++] = (char)v; s += 2; }
        else buf[n++] = *s;
    }
    buf[n] = 0;
    return n ? buf : NULL;
}

// ── A picture at full size (diri_os_zoom_image) ──────────────────────────────

static void premultiply(uint8_t *px, size_t n) {
    for (uint8_t *p = px, *end = px + n * 4; p < end; p += 4) {
        if (p[3] == 255) continue;
        for (int c = 0; c < 3; c++) p[c] = (uint8_t)((p[c] * p[3] + 127) / 255);
    }
}

typedef struct {
    char path[1024];
    uint32_t gen;
    uint8_t *px; // premultiplied, so its smaller copies have clean edges
    int32_t w, h;
    float nat_w, nat_h;
} Whole;

static char g_whole_path[1024];
static int32_t g_whole_state; // 0 none, 1 loading, 2 ready, -1 failed
static uint32_t g_whole_gen;
static float g_whole_w, g_whole_h;

static void whole_decode(void *ctx) {
    Whole *z = ctx;
    char buf[1100];
    const char *path = local_path(z->path, buf, sizeof buf);
    if (!path || !(z->px = plat_image_read(path, &z->w, &z->h))) return;
    z->nat_w = (float)z->w;
    z->nat_h = (float)z->h;
    // More than the screen holds, for zooming in: a long page stays readable. 24 million pixels at most.
    double k = fmin(1, fmin(16384.0 / fmax(z->w, z->h), sqrt(24e6 / ((double)z->w * z->h))));
    if (k < 1) {
        int32_t w = (int32_t)fmax(1, round(z->w * k)), h = (int32_t)fmax(1, round(z->h * k));
        uint8_t *less = plat_resize_rgba(z->px, z->w, z->h, w, h);
        free(z->px);
        z->px = less;
        z->w = w;
        z->h = h;
    }
    if (z->px) premultiply(z->px, (size_t)z->w * (size_t)z->h);
}

static void whole_done(void *ctx) {
    Whole *z = ctx;
    if (z->gen == g_whole_gen) { // not closed or replaced meanwhile
        bool ok = z->px && gfx_picture(GFX_WHOLE, z->w, z->h, z->px);
        g_whole_state = ok ? 2 : -1;
        g_whole_w = z->nat_w;
        g_whole_h = z->nat_h;
        diri_os_request_render();
    }
    free(z->px);
    free(z);
}

// 1 = ready (sizes out), 0 = loading, -1 = unavailable. NULL or "" lets the picture go.
int32_t diri_os_zoom_image(const char *path, float *w, float *h) {
    if (!path || !path[0]) {
        if (g_whole_state) { gfx_picture(GFX_WHOLE, 0, 0, NULL); g_whole_gen++; }
        g_whole_state = 0;
        return 0;
    }
    if (!plat_has_gfx()) return -1;
    if (!g_whole_state || strcmp(g_whole_path, path) != 0) {
        char buf[1100];
        if (strlen(path) >= sizeof g_whole_path || !local_path(path, buf, sizeof buf)) return -1; // from the web: the copy already here
        Whole *z = calloc(1, sizeof *z);
        if (!z) return -1;
        if (g_whole_state == 2) gfx_picture(GFX_WHOLE, 0, 0, NULL);
        strcpy(g_whole_path, path);
        strcpy(z->path, path);
        z->gen = ++g_whole_gen;
        g_whole_state = 1;
        if (plat_images_now()) { whole_decode(z); whole_done(z); }
        else diri_os_dispatch_async_bg(whole_decode, whole_done, z);
    }
    if (g_whole_state != 2) return g_whole_state == 1 ? 0 : -1;
    if (w) *w = g_whole_w;
    if (h) *h = g_whole_h;
    return 1;
}

// ── A picture to the clipboard ───────────────────────────────────────────────

bool diri_os_clipboard_set_picture(const char *source) {
    char buf[1100];
    const char *path = source ? local_path(source, buf, sizeof buf) : NULL;
    if (!path) return false;
    int32_t w = 0, h = 0, n = 0;
    uint8_t *px = plat_image_read(path, &w, &h), *png = px ? plat_png(px, w, h, &n) : NULL;
    free(px);
    if (!png) return false;
    return plat_clip_picture(png, n, source[0] == '/' ? path : NULL); // the picture for apps that take one, the file for those that take files
}

// ── ffmpeg ───────────────────────────────────────────────────────────────────

static bool on_path(const char *name) {
    const char *p = getenv("PATH");
    char at[1200];
    while (p && *p) {
        size_t n = strcspn(p, ":");
        if (n > 0 && n < 1000) {
            snprintf(at, sizeof at, "%.*s/%s", (int)n, p, name);
            if (access(at, X_OK) == 0) return true;
        }
        p += n + (p[n] == ':');
    }
    return false;
}

bool diri_os_video_plays(void) { // looked up again now and then: it may be installed while the app runs
    static _Atomic bool has;
    static _Atomic int64_t until;
    int64_t now = (int64_t)plat_now_ms();
    if (now >= until) { has = on_path("ffmpeg"); until = now + 5000; }
    return has;
}

// in, out, err: the pipe's end the process gets, or -1 for nothing. -1 when it can't be started.
static pid_t spawn(char *const argv[], int in, int out, int err) {
    posix_spawn_file_actions_t fa;
    posix_spawnattr_t at;
    sigset_t none, pipes;
    sigemptyset(&none);
    sigemptyset(&pipes);
    sigaddset(&pipes, SIGPIPE); // ignored in the app, and that is inherited: they should end with their pipe
    posix_spawn_file_actions_init(&fa);
    posix_spawnattr_init(&at);
    posix_spawnattr_setsigmask(&at, &none);
    posix_spawnattr_setsigdefault(&at, &pipes);
    posix_spawnattr_setflags(&at, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF);
    int fds[3] = {in, out, err};
    for (int i = 0; i < 3; i++) {
        if (fds[i] >= 0) posix_spawn_file_actions_adddup2(&fa, fds[i], i);
        else posix_spawn_file_actions_addopen(&fa, i, "/dev/null", i ? O_WRONLY : O_RDONLY, 0);
    }
    pid_t pid = -1;
    if (posix_spawnp(&pid, argv[0], &fa, &at, argv, environ) != 0) pid = -1;
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&at);
    return pid;
}

static void reap(pid_t pid) { while (pid > 0 && waitpid(pid, NULL, 0) < 0 && errno == EINTR) {} }

// What ffmpeg is asked to open, and nothing else it may open for it (a playlist can name other files).
typedef struct { char src[1200]; const char *allow; } Input;
static bool input_of(const char *path, Input *in) {
    char buf[1100];
    const char *file = local_path(path, buf, sizeof buf);
    if (!file && strlen(path) >= 1100) return false;
    snprintf(in->src, sizeof in->src, "%s%s", file ? "file:" : "", file ? file : path);
    in->allow = file ? "file" : "http,https,tcp,tls,crypto,httpproxy";
    return !file || access(file, R_OK) == 0;
}

// The start of every ffmpeg command, up to its input: what it may open, and where in it to begin.
// Returns how many arguments, at most ARGS_IN.
#define ARGS_IN 16
static int args_in(char **argv, Input *in, const char *say, const char *from, bool exact) {
    int n = 0;
    char *head[] = {"ffmpeg", "-nostdin", "-hide_banner", "-nostats", "-loglevel", (char *)say, "-protocol_whitelist", (char *)in->allow};
    for (size_t i = 0; i < sizeof head / sizeof head[0]; i++) argv[n++] = head[i];
    // A server may close the connection while the video is paused: go on from there, not to the end.
    if (strcmp(in->allow, "file") != 0) { argv[n++] = "-reconnect"; argv[n++] = "1"; }
    if (!exact) argv[n++] = "-noaccurate_seek";
    argv[n++] = "-ss";
    argv[n++] = (char *)from;
    argv[n++] = "-i";
    argv[n++] = in->src;
    return n;
}
#define ARGS(argv, n, ...) do { \
    char *rest_[] = {__VA_ARGS__, NULL}; \
    _Static_assert(sizeof rest_ <= sizeof argv - ARGS_IN * sizeof(char *), "argv is too small"); \
    memcpy(argv + (n), rest_, sizeof rest_); \
} while (0)

// Numbers as ffmpeg writes and reads them: the window follows the person's locale, where printf may write
// a comma.
typedef struct { char s[32]; } Num;
static Num num(double v) {
    Num n;
    long long k = llround(v * 1000);
    snprintf(n.s, sizeof n.s, "%lld.%03lld", k / 1000, k % 1000);
    return n;
}
static double num_read(const char *p) {
    double v = 0, unit = 1;
    for (; *p >= '0' && *p <= '9'; p++) v = v * 10 + (*p - '0');
    if (*p == '.') for (p++; *p >= '0' && *p <= '9'; p++) v += (*p - '0') * (unit /= 10);
    return v;
}

// ── What is known about a video ──────────────────────────────────────────────

typedef struct { double ms, fps; int32_t w, h; bool sound, alpha; } Info; // w, h: as shown, turned the way it was filmed
#define INFOS 64
static struct { uint64_t key; Info v; } g_infos[INFOS];
static plat_mutex g_infos_mu = PLAT_MUTEX_INIT;

// A file written again under the same name is another video.
static uint64_t key_of(const char *path) {
    uint64_t h = 0xcbf29ce484222325ULL;
    for (const char *s = path; *s; s++) h = (h ^ (uint8_t)*s) * 0x100000001b3ULL;
    char buf[1100];
    const char *file = local_path(path, buf, sizeof buf);
    struct stat st;
    if (file && stat(file, &st) == 0) {
        uint64_t of[4] = {(uint64_t)st.st_ino, (uint64_t)st.st_size, (uint64_t)st.st_mtim.tv_sec, (uint64_t)st.st_mtim.tv_nsec};
        for (int i = 0; i < 4; i++) h = (h ^ of[i] ^ h >> 29) * 0x100000001b3ULL;
    }
    return h | 1;
}
static bool info_get(const char *path, Info *v) {
    uint64_t k = key_of(path);
    plat_lock(&g_infos_mu);
    bool ok = g_infos[k % INFOS].key == k;
    if (ok) *v = g_infos[k % INFOS].v;
    plat_unlock(&g_infos_mu);
    return ok;
}
static void info_put(uint64_t k, const Info *v) {
    plat_lock(&g_infos_mu);
    g_infos[k % INFOS].key = k;
    g_infos[k % INFOS].v = *v;
    plat_unlock(&g_infos_mu);
}

static bool has(const char *line, size_t n, const char *word) { return memmem(line, n, word, strlen(word)) != NULL; }

// From what ffmpeg says about its input. Its own lines begin with these words; a title or a comment of the
// file, which may hold any text, comes after its name.
static void info_read(const char *said, Info *v) {
    for (const char *line = said, *next; *line; line = next) {
        size_t n = strcspn(line, "\n");
        next = line + n + (line[n] != 0);
        size_t pad = strspn(line, " ");
        if (pad < n) { line += pad; n -= pad; }
        if (strncmp(line, "Output #0", 9) == 0) break;
        int hh, mm, at = 0;
        if (v->ms <= 0 && strncmp(line, "Duration: ", 10) == 0 && sscanf(line + 10, "%d:%d:%n", &hh, &mm, &at) == 2 && at > 0)
            v->ms = ((hh * 60 + mm) * 60 + num_read(line + 10 + at)) * 1000;
        if (strncmp(line, "Stream #0:", 10) != 0) continue;
        if (has(line, n, ": Audio: ")) v->sound = true;
        if (v->fps > 0 || !has(line, n, ": Video: ") || has(line, n, "attached pic")) continue;
        static const char *const CLEAR[] = {"yuva", "rgba", "bgra", "argb", "abgr", "gbrap", "ya8", "ya16", "pal8"}; // pixels that can be see-through
        for (size_t i = 0; i < sizeof CLEAR / sizeof CLEAR[0]; i++) v->alpha |= has(line, n, CLEAR[i]);
        const char *units[2] = {" fps", " tbr"};
        for (int i = 0; i < 2 && v->fps <= 0; i++) {
            const char *at = memmem(line, n, units[i], 4), *from = at;
            while (from && from > line && ((from[-1] >= '0' && from[-1] <= '9') || from[-1] == '.')) from--;
            if (from && from < at) v->fps = num_read(from);
        }
    }
    if (!(v->fps > 0)) v->fps = 30;
    if (v->fps < 1) v->fps = 1;
    if (v->fps > 60) v->fps = 60;
}

// Its first frame, and what ffmpeg says about it. Any thread; ends after a while whatever happens.
static uint8_t *first_frame(const char *path, const char *from, Info *v) {
    Input in;
    int out[2], err[2];
    uint64_t key = key_of(path); // before it is read: written again meanwhile, it is asked about again
    if (!input_of(path, &in) || pipe2(out, O_CLOEXEC) != 0) return NULL;
    if (pipe2(err, O_CLOEXEC) != 0) { close(out[0]); close(out[1]); return NULL; }
    char *argv[ARGS_IN + 16];
    int argc = args_in(argv, &in, "info", from, true);
    // At most 3840 either way, and pixels that aren't square (sar) made so.
#define FIT "min(1,3840/max(iw*sar,ih))"
    ARGS(argv, argc, "-map", "0:v:0", "-frames:v", "1", "-vf", "scale=w='max(1,round(iw*sar*" FIT "))':h='max(1,round(ih*" FIT "))',setsar=1",
        "-c:v", "pam", "-pix_fmt", "rgba", "-f", "image2pipe", "pipe:1");
#undef FIT
    pid_t pid = spawn(argv, -1, out[1], err[1]);
    close(out[1]);
    close(err[1]);
    size_t n = 0, cap = 1 << 20, most = 3840u * 3840u * 4 + 256;
    uint8_t *got = pid > 0 ? malloc(cap) : NULL;
    size_t said_n = 0, said_cap = 1 << 14, said_most = 1 << 20; // chapters and tags come before what is looked for
    char *said = malloc(said_cap);
    if (!said) { free(got); got = NULL; }
    double end = plat_now_ms() + (strcmp(in.allow, "file") == 0 ? 10000 : 25000);
    struct pollfd p[2] = {{out[0], POLLIN, 0}, {err[0], POLLIN, 0}};
    while (got && (p[0].fd >= 0 || p[1].fd >= 0)) {
        double left = end - plat_now_ms();
        if (left <= 0 || poll(p, 2, (int)left + 1) <= 0) break;
        if (p[0].revents) {
            if (n == cap && cap < most) {
                cap = cap * 2 < most ? cap * 2 : most;
                uint8_t *more = realloc(got, cap);
                if (!more) break;
                got = more;
            }
            ssize_t r = n < cap ? read(out[0], got + n, cap - n) : 0;
            if (r > 0) n += (size_t)r; else p[0].fd = -1;
        }
        if (p[1].revents) {
            char drop[1024];
            if (said_n == said_cap - 1 && said_cap < said_most) {
                char *more = realloc(said, said_cap * 2);
                if (!more) break;
                said = more;
                said_cap *= 2;
            }
            bool room = said_n < said_cap - 1;
            ssize_t r = room ? read(err[0], said + said_n, said_cap - 1 - said_n) : read(err[0], drop, sizeof drop);
            if (r <= 0) p[1].fd = -1; else if (room) said_n += (size_t)r;
        }
    }
    if (said) said[said_n] = 0;
    close(out[0]);
    close(err[0]);
    if (pid > 0) { kill(pid, SIGKILL); reap(pid); }
    // P7\nWIDTH 1280\nHEIGHT 720\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n, then the pixels
    const char *mark = "ENDHDR\n";
    uint8_t *px = got && n > 32 && memcmp(got, "P7\n", 3) == 0 ? memmem(got, n < 256 ? n : 256, mark, 7) : NULL;
    int w = 0, h = 0;
    if (px) {
        px[0] = 0;
        px += 7;
        const char *a = strstr((char *)got, "WIDTH "), *b = strstr((char *)got, "HEIGHT ");
        if (a) w = atoi(a + 6);
        if (b) h = atoi(b + 7);
    }
    if (w < 1 || h < 1 || w > 3840 || h > 3840 || n - (size_t)(px - got) < (size_t)w * (size_t)h * 4) { free(got); free(said); return NULL; }
    memmove(got, px, (size_t)w * (size_t)h * 4);
    *v = (Info){.w = w, .h = h};
    info_read(said, v);
    free(said);
    info_put(key, v);
    return got;
}

bool plat_is_video(const char *path) {
    size_t n = strncmp(path, "http", 4) == 0 ? strcspn(path, "?#") : strlen(path);
    static const char *const ENDS[] = {".mp4", ".mov", ".m4v", ".webm", ".mkv"}; // attachment_is_video (agent_runner.odin)
    for (size_t i = 0; i < sizeof ENDS / sizeof ENDS[0]; i++) {
        size_t k = strlen(ENDS[i]);
        if (n > k && strncasecmp(path + n - k, ENDS[i], k) == 0) return true;
    }
    return false;
}

// Any thread. A moment in, as the very first is often black; malloc'd.
uint8_t *plat_video_poster(const char *path, int32_t *w, int32_t *h) {
    Info v;
    if (!diri_os_video_plays()) return NULL;
    uint8_t *px = first_frame(path, "0.15", &v);
    if (!px) px = first_frame(path, "0", &v);
    if (px) { *w = v.w; *h = v.h; }
    return px;
}

double diri_os_video_length_ms(const char *path) {
    Info v;
    return path && path[0] && info_get(path, &v) ? v.ms : 0;
}

// ── Frames, from one place in the video on ───────────────────────────────────

#define RING 3
typedef struct {
    plat_mutex mu;
    plat_cond cond;
    int32_t refs;
    char path[1024];
    double from_ms;
    // Under mu:
    Info info; // w, h: 0 until known
    bool stop, ended;
    pid_t pid;
    uint8_t *ring[RING];
    int32_t at, n;     // the oldest, how many
    int64_t taken;     // frames taken out so far: the oldest is number `taken`
    int32_t w, h;      // of the frames
} Frames;

static void frames_drop(Frames *f) {
    plat_lock(&f->mu);
    bool last = --f->refs == 0;
    plat_unlock(&f->mu);
    if (!last) return;
    for (int i = 0; i < RING; i++) free(f->ring[i]);
    free(f);
}

static void frames_stop(Frames *f) {
    if (!f) return;
    plat_lock(&f->mu);
    f->stop = true;
    if (f->pid > 0) kill(f->pid, SIGKILL);
    plat_signal(&f->cond);
    plat_unlock(&f->mu);
    frames_drop(f);
}

static bool read_all(int fd, uint8_t *p, size_t n) {
    while (n > 0) {
        ssize_t r = read(fd, p, n);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return false;
        p += r;
        n -= (size_t)r;
    }
    return true;
}

static PLAT_THREAD_FN frames_main(void *arg) {
    Frames *f = arg;
    Info v = f->info;
    Input in;
    int fd[2] = {-1, -1};
    if (v.w <= 0) free(first_frame(f->path, "0", &v)); // played before it was ever shown
    if (v.w > 0 && input_of(f->path, &in) && pipe2(fd, O_CLOEXEC) == 0) {
        double k = fmin(1, 1920.0 / fmax(v.w, v.h));
        int32_t w = (int32_t)fmax(2, round(v.w * k)), h = (int32_t)fmax(2, round(v.h * k));
        size_t size = (size_t)w * (size_t)h * 4;
        char vf[160];
        Num ss = num(f->from_ms / 1000);
        // Screen recordings have a frame only when something changed. So it is read from the key frame before
        // this moment, and `fps` begins at 0, this moment, with the frame that was up then.
        snprintf(vf, sizeof vf, "fps=%s:start_time=0,scale=%d:%d:flags=bilinear,format=rgba", num(v.fps).s, w, h);
        char *argv[ARGS_IN + 16];
        int argc = args_in(argv, &in, "quiet", ss.s, false);
        ARGS(argv, argc, "-map", "0:v:0", "-an", "-sn", "-dn", "-vf", vf, "-f", "rawvideo", "pipe:1");
        fcntl(fd[0], F_SETPIPE_SZ, 1 << 20);
        plat_lock(&f->mu);
        f->info = v;
        f->w = w;
        f->h = h;
        bool ok = !f->stop;
        for (int i = 0; ok && i < RING; i++) ok = (f->ring[i] = malloc(size)) != NULL;
        if (ok) f->pid = spawn(argv, -1, fd[1], -1);
        ok = ok && f->pid > 0;
        plat_unlock(&f->mu);
        close(fd[1]);
        while (ok) {
            plat_lock(&f->mu);
            while (f->n == RING && !f->stop) plat_wait(&f->cond, &f->mu, -1);
            uint8_t *to = f->stop ? NULL : f->ring[(f->at + f->n) % RING]; // nobody else looks at it yet
            plat_unlock(&f->mu);
            ok = to && read_all(fd[0], to, size);
            if (!ok) break;
            if (v.alpha) premultiply(to, size / 4);
            plat_lock(&f->mu);
            bool first = f->n++ == 0;
            plat_unlock(&f->mu);
            if (first) diri_os_request_render();
        }
        close(fd[0]);
    }
    plat_lock(&f->mu);
    pid_t pid = f->pid;
    f->pid = 0; // from here its number may be another process's
    f->ended = true;
    if (pid > 0) kill(pid, SIGKILL);
    plat_unlock(&f->mu);
    reap(pid);
    diri_os_request_render();
    frames_drop(f);
    return PLAT_THREAD_END;
}

static Frames *frames_start(const char *path, double ms, const Info *known) {
    Frames *f = calloc(1, sizeof *f);
    if (!f) return NULL;
    pthread_mutex_init(&f->mu, NULL);
    pthread_cond_init(&f->cond, NULL);
    f->refs = 2;
    f->from_ms = ms;
    f->info = *known;
    snprintf(f->path, sizeof f->path, "%s", path);
    if (plat_thread(frames_main, f)) return f;
    free(f);
    return NULL;
}

// ── Its sound, from one moment on ────────────────────────────────────────────

#define SOUND_HZ 48000
#define SOUND_LATE_MS 85 // from written to heard: 60 the players below are asked to hold, the rest in the pipe
static _Atomic int64_t g_polled_ms; // when the window last drew the video: with nobody watching, no sound

typedef struct {
    plat_mutex mu;
    int32_t refs;
    char path[1024];
    double at_ms, wall_ms, rate; // the clock: at_ms was shown at wall_ms
    bool alone; // an audio file: no picture to keep up with, and it goes on while the window isn't drawn
    bool stop;
    bool over;   // its thread is done: all of it was heard, or
    bool failed; // there was nothing to hear in it, or nothing here plays it, or
    bool lost;   // what played it is gone
    pid_t reader, player;
} Sound;

static void sound_drop(Sound *s) {
    plat_lock(&s->mu);
    bool last = --s->refs == 0;
    plat_unlock(&s->mu);
    if (last) free(s);
}

static void sound_stop(Sound *s) {
    if (!s) return;
    plat_lock(&s->mu);
    s->stop = true;
    if (s->reader > 0) kill(s->reader, SIGKILL);
    if (s->player > 0) kill(s->player, SIGKILL);
    plat_unlock(&s->mu);
    sound_drop(s);
}

// Starts one unless it is over; `which` is where its number is kept for sound_stop.
static bool sound_spawn(Sound *s, pid_t *which, char *const argv[], int in, int out) {
    plat_lock(&s->mu);
    *which = s->stop ? -1 : spawn(argv, in, out, -1);
    bool ok = *which > 0;
    plat_unlock(&s->mu);
    return ok;
}
static void sound_reap(Sound *s, pid_t *which, bool now) {
    plat_lock(&s->mu);
    pid_t pid = *which;
    if (now && pid > 0) kill(pid, SIGKILL);
    plat_unlock(&s->mu);
    if (pid <= 0) return;
    siginfo_t si;
    while (waitid(P_PID, (id_t)pid, &si, WEXITED | WNOWAIT) < 0 && errno == EINTR) {} // it may still be stopped while it plays out
    plat_lock(&s->mu);
    *which = 0;
    plat_unlock(&s->mu);
    reap(pid);
}

static bool write_all(int fd, const uint8_t *p, size_t n) {
    while (n > 0) {
        ssize_t r = write(fd, p, n);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return false;
        p += r;
        n -= (size_t)r;
    }
    return true;
}

// PulseAudio's player (PipeWire answers it too), PipeWire's own, ALSA's.
static char *const PACAT[] = {"pacat", "--playback", "--raw", "--rate=48000", "--channels=2", "--format=s16le", "--latency-msec=60", "--client-name=Diri", "--stream-name=Video", NULL};
static char *const PW_CAT[] = {"pw-cat", "--playback", "--raw", "--rate=48000", "--channels=2", "--format=s16", "--latency=60ms", "-", NULL};
static char *const APLAY[] = {"aplay", "-q", "-t", "raw", "-f", "S16_LE", "-r", "48000", "-c", "2", "--buffer-time=60000", "-", NULL};
static char *const *const PLAYERS[] = {PACAT, PW_CAT, APLAY};
static _Atomic int g_player; // the one that worked

static PLAT_THREAD_FN sound_main(void *arg) {
    Sound *s = arg;
    Input in;
    int from[2] = {-1, -1}, to[2] = {-1, -1};
    bool heard_any = false, all = false, lost = false;
    if (input_of(s->path, &in) && pipe2(from, O_CLOEXEC) == 0) {
        char af[64];
        Num ss = num(s->at_ms / 1000);
        // One step of atempo halves at most.
        snprintf(af, sizeof af, "%satempo=%s", s->rate < 0.5 ? "atempo=0.5," : "", num(s->rate < 0.5 ? s->rate / 0.5 : s->rate).s);
        char *argv[ARGS_IN + 18];
        int argc = args_in(argv, &in, "quiet", ss.s, true);
        ARGS(argv, argc, "-map", "0:a:0", "-vn", "-sn", "-dn", "-af", af, "-f", "s16le", "-ac", "2", "-ar", "48000", "pipe:1");
        bool ok = sound_spawn(s, &s->reader, argv, -1, from[1]);
        close(from[1]);
        uint8_t buf[SOUND_HZ / 100 * 4]; // 10 ms
        double played = 0;               // ms of sound read, in the listener's time
        bool ends = false;
        for (int tries = 0; ok && !ends && tries < 3; tries++) {
            int which = g_player;
            if (pipe2(to, O_CLOEXEC) != 0) break;
            fcntl(to[1], F_SETPIPE_SZ, 4096); // little waits in between, so it stops when asked to
            bool up = sound_spawn(s, &s->player, PLAYERS[which], to[0], -1);
            close(to[0]);
            double began = plat_now_ms();
            // How long a player takes to start isn't known, but once it holds all it can, what is written is
            // heard SOUND_LATE_MS later: so silence first, until it does.
            memset(buf, 0, sizeof buf);
            for (int i = 0; up && i < 12 && !s->alone; i++) up = write_all(to[1], buf, sizeof buf);
            bool in_step = s->alone;
            while (up) {
                if (!read_all(from[0], buf, sizeof buf)) { ends = all = true; break; }
                double heard = plat_now_ms() + SOUND_LATE_MS - s->wall_ms; // when this would be, on the clock
                played += 10;
                if (!in_step) {
                    if (played < heard) continue; // that moment has passed: starting took a while
                    in_step = true;
                    if (played - heard > 15) diri_sleep_ms((int32_t)(played - heard));
                }
                if (!s->alone && plat_now_ms() - (double)g_polled_ms > 1000) { ends = true; break; }
                if (!write_all(to[1], buf, sizeof buf)) break;
            }
            close(to[1]);
            sound_reap(s, &s->player, !ends); // at the end, what is left plays out
            plat_lock(&s->mu);
            if (s->stop) ends = true;
            plat_unlock(&s->mu);
            // It isn't here, or can't play: the next one, from where the sound is now.
            if (!ends && plat_now_ms() - began < 1500) g_player = (which + 1) % 3;
            else {
                lost = !ends;
                ends = true;
            }
        }
        close(from[0]);
        heard_any = played > 0;
        sound_reap(s, &s->reader, true);
    }
    plat_lock(&s->mu);
    s->over = true;
    s->lost = lost;
    s->failed = !lost && !(all && heard_any);
    bool tell = s->alone && !s->stop;
    plat_unlock(&s->mu);
    if (tell) diri_os_request_render();
    sound_drop(s);
    return PLAT_THREAD_END;
}

// ── The player ───────────────────────────────────────────────────────────────

static struct {
    bool open, play, running; // running: the clock is
    bool settling;            // waiting for the frame of a seek; the time shown is where it goes
    bool muted, waits;        // waits: for frames that come too slowly
    bool done;                // played to its end: play starts it over
    char path[1024];
    double base_ms, wall_ms;  // base_ms was shown at wall_ms; while the clock stands, base_ms is shown
    double next_ms;           // a seek asked for while another was on its way; -1: none
    double rate, last_ms;     // last_ms: of the frame on screen
    Frames *f;
    Sound *s;
    Info info;
    bool shown;
} g_v = {.rate = 1};
static uint32_t g_v_frames;

uint32_t diri_os_video_frames(void) { return g_v_frames; }

static double v_now(double now) {
    double at = g_v.running ? g_v.base_ms + (now - g_v.wall_ms) * g_v.rate : g_v.base_ms;
    return g_v.info.ms > 0 && at > g_v.info.ms ? g_v.info.ms : at;
}

static void v_quiet(void) {
    sound_stop(g_v.s);
    g_v.s = NULL;
}

static void v_sound(void) { // from the clock's moment on
    v_quiet();
    if (!g_v.running || g_v.muted || !g_v.info.sound) return;
    Sound *s = calloc(1, sizeof *s);
    if (!s) return;
    pthread_mutex_init(&s->mu, NULL);
    s->refs = 2;
    s->rate = g_v.rate;
    s->wall_ms = plat_now_ms();
    s->at_ms = v_now(s->wall_ms);
    strcpy(s->path, g_v.path);
    if (plat_thread(sound_main, s)) g_v.s = s;
    else free(s);
}

static void v_hold(void) { // the clock stops where it is
    g_v.base_ms = v_now(plat_now_ms());
    g_v.running = false;
    v_quiet();
}

static void v_go(void) {
    if (g_v.running) return;
    g_v.wall_ms = plat_now_ms();
    g_v.running = true;
    g_v.waits = false;
    v_sound();
}

static double v_frame_ms(void) { return 1000 / (g_v.info.fps > 0 ? g_v.info.fps : 30); }

static void v_seek(double ms) {
    v_hold();
    g_v.base_ms = ms;
    g_v.waits = g_v.done = false;
    // A little further on: the frames in between are quicker read than ffmpeg started again.
    bool near = g_v.f && g_v.shown && ms >= g_v.last_ms && ms < g_v.last_ms + 1000;
    if (near) {
        plat_lock(&g_v.f->mu);
        near = !g_v.f->ended || g_v.f->n > 0;
        plat_unlock(&g_v.f->mu);
    }
    g_v.settling = true;
    if (near) return;
    frames_stop(g_v.f);
    double last = g_v.info.ms > 0 ? fmax(0, g_v.info.ms - v_frame_ms() * 1.5) : ms; // the end itself has no frame
    g_v.f = frames_start(g_v.path, fmin(ms, last), &g_v.info);
}

void diri_os_video_close(void) {
    v_quiet();
    frames_stop(g_v.f);
    if (g_v.shown) gfx_picture(GFX_VIDEO, 0, 0, NULL);
    memset(&g_v, 0, sizeof g_v);
    g_v.rate = 1;
    g_v.next_ms = -1;
}

bool diri_os_video_open(const char *path) {
    diri_os_video_close();
    Input in;
    if (!path || !path[0] || strlen(path) >= sizeof g_v.path || !diri_os_video_plays() || !input_of(path, &in)) return false;
    strcpy(g_v.path, path);
    info_get(path, &g_v.info);
    g_v.open = g_v.play = g_v.muted = true;
    g_polled_ms = (int64_t)plat_now_ms();
    v_seek(0);
    if (!g_v.f) { diri_os_video_close(); return false; }
    return true;
}

void diri_os_video_seek_ms(double ms) {
    if (!g_v.open) return;
    if (ms < 0) ms = 0;
    if (g_v.info.ms > 0 && ms > g_v.info.ms) ms = g_v.info.ms;
    // During a drag each frame asks for a new place. One seek at a time, so frames show on the way.
    if (g_v.settling) g_v.next_ms = ms;
    else v_seek(ms);
}

void diri_os_video_set_playing(bool play) {
    if (!g_v.open) return;
    g_v.play = play;
    if (!play) { v_hold(); return; }
    g_polled_ms = (int64_t)plat_now_ms(); // paused, the window had no reason to draw it: it wasn't hidden
    double at = g_v.next_ms >= 0 ? g_v.next_ms : v_now(plat_now_ms());
    if (g_v.done || (g_v.info.ms > 100 && at >= g_v.info.ms - 80)) diri_os_video_seek_ms(0); // at the end: again
    else if (!g_v.settling) v_go();
}

void diri_os_video_set_rate(float rate) {
    double r = rate < 0.25f ? 0.25 : rate > 4 ? 4 : rate;
    if (r == g_v.rate) return;
    bool on = g_v.running;
    if (on) v_hold();
    g_v.rate = r;
    if (on) v_go();
}

void diri_os_video_set_muted(bool muted) {
    if (!g_v.open || g_v.muted == muted) return;
    g_v.muted = muted;
    v_sound();
}

// Shows the frame that is due. True while there is more to come.
bool diri_os_video_poll(double *time_ms, double *dur_ms, float *w, float *h, bool *playing) {
    bool fresh = false;
    double now = plat_now_ms();
    if (g_v.open && g_v.f) {
        Frames *f = g_v.f;
        // Hidden or minimized, it pauses. (Frames are rare there, or none: then the sound ended by itself.)
        if (g_v.play && (!diri_os_window_is_shown() || now - (double)g_polled_ms > 1000)) diri_os_video_set_playing(false);
        g_polled_ms = (int64_t)now;
        plat_lock(&f->mu);
        if (f->info.w > 0) g_v.info = f->info;
        double step = v_frame_ms(), at = v_now(now);
        // The last one due; after a seek the first one there, reading past those before it.
        int32_t due = -1;
        bool there = false;
        for (int32_t i = 0; i < f->n && !there; i++) {
            double ms = f->from_ms + (double)(f->taken + i) * step;
            if (g_v.settling) { due = i; there = ms + step * 0.9 >= g_v.base_ms; }
            else if (g_v.running && ms <= at + 1) due = i;
        }
        bool over = f->ended && f->n == due + 1;
        if (due >= 0) {
            if (there || !g_v.settling || over) {
                fresh = gfx_picture(GFX_VIDEO, f->w, f->h, f->ring[(f->at + due) % RING]);
                g_v.last_ms = f->from_ms + (double)(f->taken + due) * step;
            }
            f->at = (f->at + due + 1) % RING;
            f->n -= due + 1;
            f->taken += due + 1;
            plat_signal(&f->cond);
        }
        bool ready = f->n >= RING - 1 || f->ended;
        plat_unlock(&f->mu);
        if (fresh) { g_v.shown = true; g_v_frames++; }

        if (g_v.settling && (there || over)) {
            g_v.settling = false;
            double next = g_v.next_ms;
            g_v.next_ms = -1;
            if (next >= 0) v_seek(next);
            else if (!there && !g_v.shown) g_v.play = false; // not a video
            else if (g_v.play) v_go(); // past the last frame there may still be sound
        }
        // Sound longer than the picture plays on over the last frame. The length ffmpeg gives is rounded, so
        // without sound the end can also be a little before the last frame's.
        double end = g_v.last_ms + step;
        if (g_v.info.ms > 0 && (g_v.info.sound || end > g_v.info.ms)) end = g_v.info.ms;
        if (over && !g_v.settling && g_v.play && v_now(plat_now_ms()) >= end) { // played to the end
            g_v.running = g_v.play = false;
            g_v.done = true;
            g_v.base_ms = g_v.info.ms > 0 ? g_v.info.ms : g_v.last_ms; // its sound plays out
        } else if (g_v.running && !over && due < 0 && at > g_v.last_ms + step + 250) { // frames don't keep up: wait for them
            v_hold();
            g_v.base_ms = g_v.last_ms + step;
            g_v.waits = true;
        } else if (g_v.waits && g_v.play && ready) v_go();
    }
    double at = g_v.next_ms >= 0 ? g_v.next_ms : v_now(now);
    if (time_ms) *time_ms = at;
    if (dur_ms) *dur_ms = g_v.info.ms;
    if (w) *w = g_v.shown ? (float)g_v.info.w : 0;
    if (h) *h = g_v.shown ? (float)g_v.info.h : 0;
    if (playing) *playing = g_v.play;
    return g_v.open && (fresh || g_v.play || g_v.settling);
}

// ── An audio file (audio_player.odin) ────────────────────────────────────────

#include "audio_wave.h"

static bool wave_read(const char *path, Wave_In *in, double *rate) {
    Input from;
    int fd[2];
    if (!diri_os_video_plays() || !input_of(path, &from) || pipe2(fd, O_CLOEXEC) != 0) return false;
    char *argv[ARGS_IN + 16];
    int argc = args_in(argv, &from, "quiet", "0", true);
    ARGS(argv, argc, "-map", "0:a:0", "-vn", "-sn", "-dn", "-f", "s16le", "-ac", "1", "-ar", "16000", "pipe:1");
    pid_t pid = spawn(argv, -1, fd[1], -1);
    close(fd[1]);
    in->per = 160;
    *rate = 16000;
    bool ok = pid > 0;
    int16_t buf[8192];
    size_t have = 0; // bytes; a read may end in the middle of a sample
    while (ok) {
        ssize_t r = read(fd[0], (char *)buf + have, sizeof buf - have);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) break;
        have += (size_t)r;
        ok = wave_take(in, buf, have / 2);
        if (have & 1) ((char *)buf)[0] = ((char *)buf)[have - 1];
        have &= 1;
    }
    close(fd[0]);
    if (pid > 0) { kill(pid, SIGKILL); reap(pid); }
    return ok;
}

typedef struct {
    uint64_t key;
    char path[];
} Wave_Job;
static PLAT_THREAD_FN wave_main(void *arg) {
    Wave_Job *j = arg;
    wave_job(j->path, j->key);
    free(j);
    return PLAT_THREAD_END;
}
static void wave_later(const char *path, uint64_t key) {
    size_t n = strlen(path) + 1;
    Wave_Job *j = malloc(sizeof *j + n);
    if (!j) return;
    j->key = key;
    memcpy(j->path, path, n);
    if (!plat_thread(wave_main, j)) free(j);
}

static struct {
    bool open, on;
    char path[1024];
    uint64_t id;               // the file that was opened
    double at_ms, wall_ms, ms; // at_ms was heard at wall_ms; while it stands, at_ms is where it is
    Sound *s;
} g_a;
#define AUDIO_STARTS_MS 120 // ffmpeg and the player below it take about this long to be heard

static double a_now(void) {
    double at = g_a.on ? g_a.at_ms + fmax(0, plat_now_ms() - g_a.wall_ms) : g_a.at_ms;
    return g_a.ms > 0 && at > g_a.ms ? g_a.ms : at;
}

static void a_hold(void) {
    g_a.at_ms = a_now();
    g_a.on = false;
    sound_stop(g_a.s);
    g_a.s = NULL;
}

void diri_os_afile_close(void) {
    sound_stop(g_a.s);
    memset(&g_a, 0, sizeof g_a);
}

bool diri_os_afile_open(const char *path) {
    diri_os_afile_close();
    Input in;
    if (!path || !path[0] || strlen(path) >= sizeof g_a.path || !diri_os_video_plays() || !input_of(path, &in)) return false;
    strcpy(g_a.path, path);
    g_a.id = diri_os_afile_id(path);
    g_a.open = true;
    return true;
}

void diri_os_afile_play(bool on) {
    if (!g_a.open || on == g_a.on) return;
    if (!on) { a_hold(); return; }
    Sound *s = calloc(1, sizeof *s);
    if (!s) return;
    pthread_mutex_init(&s->mu, NULL);
    s->refs = 2;
    s->rate = 1;
    s->alone = true;
    s->at_ms = g_a.at_ms;
    strcpy(s->path, g_a.path);
    if (!plat_thread(sound_main, s)) { free(s); return; }
    g_a.s = s;
    g_a.on = true;
    g_a.wall_ms = plat_now_ms() + AUDIO_STARTS_MS;
}

void diri_os_afile_seek_ms(double ms) {
    if (!g_a.open) return;
    bool on = g_a.on;
    if (on) a_hold();
    g_a.at_ms = fmax(0, g_a.ms > 0 ? fmin(ms, g_a.ms) : ms);
    if (on) diri_os_afile_play(true);
}

void diri_os_afile_poll(double *at_ms, double *dur_ms, bool *playing, bool *ended, bool *failed) {
    *ended = *failed = false;
    // Its length, once all of it was read. Written again since, the name is another file's.
    if (g_a.open && g_a.ms <= 0 && diri_os_afile_id(g_a.path) == g_a.id) (void)diri_os_afile_wave(g_a.path, NULL, &g_a.ms);
    if (g_a.on) {
        Sound *s = g_a.s;
        plat_lock(&s->mu);
        bool over = s->over, lost = s->lost, none = s->failed;
        plat_unlock(&s->mu);
        // From the last moment of it on there may be nothing left to hear.
        if (over && none && g_a.ms > 0 && s->at_ms > g_a.ms - 50) none = false;
        if (over && none) {
            g_a.at_ms = s->at_ms;
            *failed = true;
        } else if (over && lost) {
            g_a.at_ms = a_now();
        } else if (over || (g_a.ms > 0 && a_now() >= g_a.ms)) {
            if (g_a.ms <= 0) g_a.ms = fmax(1, a_now());
            g_a.at_ms = g_a.ms; // what is left of its sound plays out
            *ended = true;
        }
        if (*failed || *ended || over) {
            g_a.on = false;
            sound_drop(s);
            g_a.s = NULL;
        }
    }
    *at_ms = a_now();
    *dur_ms = g_a.ms;
    *playing = g_a.on;
}
