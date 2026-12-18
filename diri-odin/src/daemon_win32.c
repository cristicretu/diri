// daemon_posix.c, plat_compat.c and phone_posix.c for Windows: the daemon's socket, programs started
// with pipes or in a pseudoconsole, and what the app asks about other processes.

#include "plat/plat.h"
#include "plat/win_io.h"
#include "plat/plat_thread.h"

#include <afunix.h>
#include <errno.h>
#include <io.h>
#include <shellapi.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <tlhelp32.h>
#include <winternl.h>

int64_t dpx_read(int32_t fd, void *buf, size_t n);
int64_t dpx_write(int32_t fd, const void *buf, size_t n);
int32_t dpx_open(const char *path, int32_t flags, uint32_t mode);
int32_t dpx_close(int32_t fd);
int32_t dpx_mkdir(const char *path, uint32_t mode);
int32_t dpx_unlink(const char *path);
int32_t dpx_rename(const char *from, const char *to);
int32_t dpx_access(const char *path, int32_t how);
int32_t dpx_kill(int32_t pid, int32_t sig);
int32_t dpx_fsync(int32_t fd);
int32_t dpx_accept(int32_t fd, struct sockaddr *a, int32_t *n);
char **dpx_environ_utf8(void);
enum { O_WR = 1, O_CRT = 4, O_TRN = 16, O_APP = 32 };

// ── Files, sockets ───────────────────────────────────────────────────────────

void diri_posix_ignore_sigpipe(void) {}
int32_t diri_posix_mkdir_0700(const char *path) { return path && path[0] && (dpx_mkdir(path, 0) == 0 || errno == EEXIST) ? 0 : -1; }
void diri_unlink_file(const char *path) { if (path && path[0]) dpx_unlink(path); }
int32_t diri_path_executable(const char *path) { return path && path[0] && dpx_access(path, 1) == 0; }
int32_t diri_open_append_0600(const char *path) { return path ? dpx_open(path, O_WR | O_CRT | O_APP, 0) : -1; }

int32_t diri_exe_path(char *out, int32_t cap) {
    wchar_t w[4096];
    if (!out || cap <= 1 || !GetModuleFileNameW(NULL, w, 4096)) return 0;
    for (wchar_t *p = w; *p; p++) if (*p == '\\') *p = '/';
    char *s = win_utf8(w, -1);
    int32_t n = (int32_t)strlen(s);
    if (n >= cap) n = 0;
    memcpy(out, s, (size_t)n);
    out[n] = 0;
    free(s);
    return n;
}

int32_t diri_atomic_write_file(const char *path, const uint8_t *data, int32_t len) {
    static volatile LONG nonce;
    if (!path || !path[0]) return -1;
    char tmp[4096];
    snprintf(tmp, sizeof tmp, "%s.tmp.%lu.%ld", path, GetCurrentProcessId(), InterlockedIncrement(&nonce));
    int32_t fd = dpx_open(tmp, O_WR | O_CRT | O_TRN, 0);
    if (fd < 0) return -1;
    bool ok = true, full = false;
    for (int32_t at = 0; ok && at < len;) {
        int64_t n = dpx_write(fd, data + at, (size_t)(len - at));
        if (n <= 0) { ok = false; full = GetLastError() == ERROR_DISK_FULL; } else at += (int32_t)n;
    }
    dpx_fsync(fd);
    dpx_close(fd);
    if (ok && dpx_rename(tmp, path) == 0) return 0;
    dpx_unlink(tmp);
    return full ? -2 : -1;
}

int64_t diri_file_room(const char *path) { (void)path; return -1; }

// The shared note in daemon_posix.c applies; here a piece is always ended, never taken back.
static volatile LONG g_torn[1024];
void diri_append_torn(int32_t fd, int32_t on) { if (fd >= 0 && fd < 1024) InterlockedExchange(&g_torn[fd], on); }

int32_t diri_append_record(int32_t fd, const uint8_t *data, int32_t len) {
    if (fd < 0) return -1;
    if (fd < 1024 && g_torn[fd]) {
        if (dpx_write(fd, "\n", 1) != 1) return GetLastError() == ERROR_DISK_FULL ? -2 : -1;
        diri_append_torn(fd, 0);
    }
    for (int32_t at = 0; at < len;) {
        int64_t n = dpx_write(fd, data + at, (size_t)(len - at));
        if (n <= 0) {
            bool full = GetLastError() == ERROR_DISK_FULL;
            if (at > 0) diri_append_torn(fd, 1);
            return full ? -2 : -1;
        }
        at += (int32_t)n;
    }
    return 0;
}

void diri_file_keep_prev(const char *path) { (void)path; }

// No .prev on Windows yet: the plain atomic write.
int32_t diri_atomic_write_file_keep_prev(const char *path, const uint8_t *data, int32_t len) {
    return diri_atomic_write_file(path, data, len);
}

int64_t diri_awake_ms(void) { ULONGLONG t = 0; QueryUnbiasedInterruptTime(&t); return (int64_t)(t / 10000); }

// daemon_posix.c
int32_t diri_net_route(void) {
    struct sockaddr_in a4 = {.sin_family = AF_INET, .sin_port = htons(443)};
    struct sockaddr_in6 a6 = {.sin6_family = AF_INET6, .sin6_port = htons(443)};
    a4.sin_addr.s_addr = htonl(0x01010101);
    static const uint8_t to6[16] = {0x26, 0x06, 0x47, 0x00, 0x47, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x11, 0x11};
    memcpy(&a6.sin6_addr, to6, 16);
    for (int i = 0; i < 2; i++) {
        SOCKET s = socket(i ? AF_INET6 : AF_INET, SOCK_DGRAM, 0);
        if (s == INVALID_SOCKET) continue;
        int ok = connect(s, i ? (struct sockaddr *)&a6 : (struct sockaddr *)&a4, i ? (int)sizeof a6 : (int)sizeof a4) == 0;
        closesocket(s);
        if (ok) return 1;
    }
    return 0;
}

// Windows daemons rely on the pipe probe alone.
int32_t diri_lock_file_wait(const char *path, int32_t wait_ms) { (void)path; (void)wait_ms; return -2; }

// Orphaned agents aren't swept on Windows: 0 = unknown, so nothing is ever killed.
int64_t diri_proc_start_us(int32_t pid) { (void)pid; return 0; }
void diri_proc_kill_group_hard(int32_t pid) { (void)pid; }

static void nonblock(int32_t fd, bool on) { u_long v = on; ioctlsocket(fd_sock(fd), FIONBIO, &v); }

static bool uds_addr(const char *path, struct sockaddr_un *a) {
    memset(a, 0, sizeof *a);
    a->sun_family = AF_UNIX;
    if (!path || strlen(path) >= sizeof a->sun_path) return false;
    strcpy(a->sun_path, path);
    for (char *p = a->sun_path; *p; p++) if (*p == '/') *p = '\\';
    return true;
}

int32_t diri_uds_connect(const char *path) {
    struct sockaddr_un a;
    if (!uds_addr(path, &a)) return -1;
    SOCKET s = socket(AF_UNIX, SOCK_STREAM, 0);
    if (s == INVALID_SOCKET) return -1;
    SetHandleInformation((HANDLE)s, HANDLE_FLAG_INHERIT, 0);
    if (connect(s, (struct sockaddr *)&a, sizeof a) != 0) { closesocket(s); return -1; }
    nonblock((int32_t)s, true);
    return (int32_t)s;
}

int32_t diri_uds_listen(const char *path) {
    struct sockaddr_un a;
    if (!uds_addr(path, &a)) return -1;
    int32_t probe = diri_uds_connect(path);
    if (probe >= 0) { dpx_close(probe); return -2; } // one is already running
    dpx_unlink(path);
    SOCKET s = socket(AF_UNIX, SOCK_STREAM, 0);
    if (s == INVALID_SOCKET) return -1;
    SetHandleInformation((HANDLE)s, HANDLE_FLAG_INHERIT, 0);
    if (bind(s, (struct sockaddr *)&a, sizeof a) != 0 || listen(s, 128) != 0) { closesocket(s); return -1; }
    nonblock((int32_t)s, true);
    return (int32_t)s;
}

int32_t diri_uds_accept(int32_t lfd) {
    int32_t fd = lfd < 0 ? -1 : dpx_accept(lfd, NULL, NULL);
    if (fd >= 0) nonblock(fd, true);
    return fd;
}

void diri_fd_close(int32_t fd) { if (fd >= 0) dpx_close(fd); }

// The process's stdin (0) or stdout (1) as a descriptor the fd calls take. Descriptors here are
// SOCKET or HANDLE values, so 0 and 1 are nothing: `--mcp` polled "fd 0" and never read a request.
// stdin is a pipe, which WSAPoll can't wait on, so a thread carries it to a socket (once).
int32_t diri_stdio_fd(int32_t which) {
    static int32_t in = -2;
    if (which == 1 || which == 2) {
        HANDLE h = GetStdHandle(which == 1 ? STD_OUTPUT_HANDLE : STD_ERROR_HANDLE);
        return h && h != INVALID_HANDLE_VALUE ? (int32_t)(intptr_t)h : -1;
    }
    if (which != 0) return -1;
    if (in != -2) return in;
    in = -1;
    HANDLE h = GetStdHandle(STD_INPUT_HANDLE);
    int32_t pair[2];
    if (!h || h == INVALID_HANDLE_VALUE || !win_pair(pair)) return -1;
    if (!win_carry_out(h, pair[1])) { diri_fd_close(pair[0]); return -1; } // it closed pair[1] and h
    return in = pair[0];
}

int32_t diri_fd_read_nonblock(int32_t fd, uint8_t *buf, int32_t cap) {
    if (fd < 0 || !buf || cap <= 0) return -1;
    int64_t n = dpx_read(fd, buf, (size_t)cap);
    return n > 0 ? (int32_t)n : n == 0 ? -1 : errno == EAGAIN || errno == EINTR ? 0 : -1;
}

void diri_fd_set_blocking(int32_t fd, int32_t blocking) {
    if (fd >= 0) nonblock(fd, !blocking);
}

// A pseudoconsole's output arrives through a socket, so waiting and reading cost the same in either order.
int32_t diri_fd_read_stream(int32_t fd, uint8_t *buf, int32_t cap, int32_t wait_ms) {
    uint8_t ready = 0;
    if (diri_fd_poll(&fd, 1, wait_ms, &ready) <= 0) return 0;
    return diri_fd_read_nonblock(fd, buf, cap);
}

int32_t diri_fd_write_all(int32_t fd, const uint8_t *buf, int32_t len) {
    if (fd < 0 || (!buf && len > 0)) return -1;
    int tries = 0;
    for (int32_t at = 0; at < len;) {
        int64_t n = dpx_write(fd, buf + at, (size_t)(len - at));
        if (n > 0) { at += (int32_t)n; tries = 0; continue; }
        if (n == 0 || (errno != EAGAIN && errno != EINTR) || tries++ > 50) return -1;
        WSAPOLLFD p = {.fd = fd_sock(fd), .events = POLLWRNORM};
        WSAPoll(&p, 1, 10);
    }
    return 0;
}

int32_t diri_fd_poll(const int32_t *fds, int32_t count, int32_t timeout_ms, uint8_t *ready) {
    WSAPOLLFD p[128];
    int32_t at[128], n = 0;
    if (count > 128) count = 128;
    for (int32_t i = 0; i < count; i++) {
        if (ready) ready[i] = 0;
        if (fds[i] < 0) continue;
        p[n] = (WSAPOLLFD){.fd = fd_sock(fds[i]), .events = POLLRDNORM};
        at[n++] = i;
    }
    if (n == 0) { if (timeout_ms) Sleep(timeout_ms < 0 ? INFINITE : (DWORD)timeout_ms); return 0; }
    int r = WSAPoll(p, (ULONG)n, timeout_ms);
    if (r > 0 && ready) for (int32_t k = 0; k < n; k++) if (p[k].revents & (POLLRDNORM | POLLHUP | POLLERR | POLLNVAL)) ready[at[k]] = 1;
    return r;
}

bool plat_wake_pair(int32_t out[2]) { return win_pair(out); }
int32_t diri_fd_set_cloexec(int32_t fd, int32_t on) { (void)on; return fd < 0 ? -1 : 0; }
int32_t diri_fd_valid(int32_t fd) { DWORD f; return fd > 0 && (fd_is_socket(fd) || GetHandleInformation(fd_handle(fd), &f)); }

// ── Starting programs ────────────────────────────────────────────────────────

static HANDLE nul_handle(bool out) {
    SECURITY_ATTRIBUTES sa = {sizeof sa, NULL, TRUE};
    return CreateFileW(L"NUL", out ? GENERIC_WRITE : GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, OPEN_EXISTING, 0, NULL);
}

int32_t diri_spawn_detached_daemon(const char *exe, const char *log, const char *sock, const char *state, const char *by) {
    char self[4096];
    if (!exe || !exe[0]) { if (diri_exe_path(self, sizeof self) <= 0) return -1; exe = self; }
    const char *argv[12];
    int n = 0;
    argv[n++] = exe;
    argv[n++] = "--daemon";
    if (sock && sock[0]) { argv[n++] = "--sock"; argv[n++] = sock; }
    if (state && state[0]) { argv[n++] = "--state"; argv[n++] = state; }
    if (by && by[0]) { argv[n++] = "--started-by"; argv[n++] = by; }
    argv[n] = NULL;
    SECURITY_ATTRIBUTES sa = {sizeof sa, NULL, TRUE};
    wchar_t *w = log && log[0] ? win_wide_path(log) : NULL;
    HANDLE out = w ? CreateFileW(w, FILE_APPEND_DATA | SYNCHRONIZE, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, &sa, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL) : INVALID_HANDLE_VALUE;
    free(w);
    if (out == INVALID_HANDLE_VALUE) out = nul_handle(true);
    HANDLE in = nul_handle(false);
    int32_t pid = win_start(&(WinStart){.argv = argv, .in = in, .out = out, .err = out, .detached = true});
    CloseHandle(in);
    CloseHandle(out);
    return pid > 0 ? 0 : -1;
}

static char **with_env(const char *const *extra) {
    char **own = dpx_environ_utf8();
    size_t n = 0, more = 0, k = 0;
    while (own[n]) n++;
    while (extra[more]) more++;
    char **out = calloc(n + more + 1, sizeof *out);
    for (size_t i = 0; i < n; i++) {
        bool ours = false;
        for (size_t j = 0; j < more; j++) ours |= _strnicmp(own[i], extra[j], strcspn(extra[j], "=") + 1) == 0;
        if (!ours) out[k++] = _strdup(own[i]);
    }
    for (size_t i = 0; i < more; i++) out[k++] = _strdup(extra[i]);
    return out;
}
static void free_list(char **l) { for (char **p = l; p && *p; p++) free(*p); free(l); }

// One end for the child, the other carried to a socket the daemon polls.
static bool child_pipe(bool child_reads, HANDLE *child, HANDLE *ours) {
    SECURITY_ATTRIBUTES sa = {sizeof sa, NULL, TRUE};
    HANDLE r, w;
    if (!CreatePipe(&r, &w, &sa, 64 << 10)) return false;
    *child = child_reads ? r : w;
    *ours = child_reads ? w : r;
    SetHandleInformation(*ours, HANDLE_FLAG_INHERIT, 0);
    return true;
}

// Whether argv starts Claude Code (`claude`, `claude.exe`, `claude.cmd`, by path or not, maybe after
// `env [-u NAME] [-i] [NAME=VALUE ...]`).
static bool runs_claude(const char *const *argv) {
    const char *prog = argv[0];
    if (strcmp(prog, "/usr/bin/env") == 0 || strcmp(prog, "env") == 0) {
        const char *const *a = argv + 1;
        for (; *a; a++) {
            if (strcmp(*a, "-u") == 0 && a[1]) a++;
            else if (strcmp(*a, "-i") == 0) continue;
            else if (strcmp(*a, "--") == 0) { a++; break; }
            else if (strchr(*a, '=')) continue;
            else break;
        }
        prog = *a;
    }
    if (!prog) return false;
    const char *base = prog;
    for (const char *p = prog; *p; p++) if (*p == '/' || *p == '\\') base = p + 1;
    size_t n = strlen(base);
    if (n > 4 && (_stricmp(base + n - 4, ".exe") == 0 || _stricmp(base + n - 4, ".cmd") == 0)) n -= 4;
    return n == 6 && _strnicmp(base, "claude", 6) == 0;
}

// Headless Claude turns skip Claude Code's update and telemetry probes at start (~220 ms to the first
// token on macOS, daemon_posix.c does the same). A value the user set wins. Terminals keep theirs.
static const char *const CLAUDE_QUIET[] = {"CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1", "DISABLE_AUTOUPDATER=1", NULL};

static int32_t spawn_pipes(const char *const *argv, const char *cwd, int32_t *out_pid, int32_t *in_fd, int32_t *out_fd, int32_t *err_fd) {
    if (!argv || !argv[0]) return -1;
    HANDLE child[3] = {0}, ours[3] = {0};
    int32_t pair[3][2] = {{-1, -1}, {-1, -1}, {-1, -1}};
    bool ok = in_fd ? child_pipe(true, &child[0], &ours[0]) && win_pair(pair[0]) : (child[0] = nul_handle(false)) != INVALID_HANDLE_VALUE;
    ok = ok && child_pipe(false, &child[1], &ours[1]) && win_pair(pair[1]) && child_pipe(false, &child[2], &ours[2]) && win_pair(pair[2]);
    int32_t pid = -1;
    if (ok) {
        pid = win_start(&(WinStart){.argv = argv, .cwd = cwd, .in = child[0], .out = child[1], .err = child[2], .own = true,
                                    .env_default = runs_claude(argv) ? CLAUDE_QUIET : NULL});
    }
    int e = errno;
    for (int i = 0; i < 3; i++) if (child[i] && child[i] != INVALID_HANDLE_VALUE) CloseHandle(child[i]);
    if (pid < 0) {
        for (int i = 0; i < 3; i++) { if (ours[i]) CloseHandle(ours[i]); diri_fd_close(pair[i][0]); diri_fd_close(pair[i][1]); }
        errno = e;
        return -1;
    }
    if (in_fd) { win_carry_in(pair[0][1], ours[0]); *in_fd = pair[0][0]; }
    win_carry_out(ours[1], pair[1][1]);
    win_carry_out(ours[2], pair[2][1]);
    if (out_fd) *out_fd = pair[1][0]; else diri_fd_close(pair[1][0]);
    if (err_fd) *err_fd = pair[2][0]; else diri_fd_close(pair[2][0]);
    if (out_pid) *out_pid = pid;
    return 0;
}

int32_t diri_proc_spawn_argv(const char *const *argv, const char *cwd, int32_t *pid, int32_t *out_fd, int32_t *err_fd) { return spawn_pipes(argv, cwd, pid, NULL, out_fd, err_fd); }
int32_t diri_proc_spawn_argv_stdin(const char *const *argv, const char *cwd, int32_t *pid, int32_t *in_fd, int32_t *out_fd, int32_t *err_fd) { return spawn_pipes(argv, cwd, pid, in_fd, out_fd, err_fd); }

int32_t diri_proc_wait_nonblock(int32_t pid, int32_t *code) { return pid <= 0 ? -1 : win_proc_wait(pid, 0, code); }
int32_t diri_proc_any_exited(void) { return 1; } // asking about one process is cheap here
void diri_proc_kill_group(int32_t pid) { if (pid > 0) win_proc_kill_tree(pid); }
int32_t diri_proc_stop_owned(int32_t pid) { (void)pid; return 0; }

// ── Terminals ────────────────────────────────────────────────────────────────

// Three threads per console share one Pty: pty_read (output), pty_write (input) and pty_wait (the
// program's end, and resizes), each holding a reference, as does a caller between pty_find and
// pty_unref. `sock` is closed only when the last reference goes: a handle closed earlier could
// come back as another terminal's socket while a thread still sends to or shuts down the old
// number. g_pty_mu guards only the table; nothing that can wait on the console runs under it.
//
// ResizePseudoConsole waits while the console is stuck writing output nobody reads, and the
// daemon's loop, which resizes, is that reader: so the loop only records the size (want_*) and
// pty_wait applies the latest one.
typedef struct {
    int32_t fd, sock, pid;
    HPCON pc;
    HANDLE in, out, proc, resize_ev;
    plat_mutex mu;      // pc, closed: held across ResizePseudoConsole, never taken by the loop
    plat_mutex want_mu; // want_*: only ever held for a few instructions
    volatile LONG refs;
    bool closed, want;
    SHORT want_cols, want_rows;
} Pty;
static Pty *g_ptys[256];
static plat_mutex g_pty_mu = PLAT_MUTEX_INIT;

static void pty_unref(Pty *p) {
    if (InterlockedDecrement(&p->refs) != 0) return;
    closesocket(fd_sock(p->sock));
    CloseHandle(p->resize_ev);
    free(p);
}

// The live console whose app end is `fd`, with a reference the caller drops. A table entry always
// has pty_write's reference behind it: pty_write removes the entry before dropping its own.
static Pty *pty_find(int32_t fd) {
    Pty *p = NULL;
    plat_lock(&g_pty_mu);
    for (int i = 0; i < 256 && !p; i++) if (g_ptys[i] && g_ptys[i]->fd == fd) p = g_ptys[i];
    if (p) InterlockedIncrement(&p->refs);
    plat_unlock(&g_pty_mu);
    return p;
}

// Ends what still runs in it, then its output. ClosePseudoConsole can wait until the console has
// written its last output, so pty_read keeps draining (forwarding, or discarding once the app's
// end is gone) until the output pipe breaks, and p->mu is not held across it.
static void pty_close_console(Pty *p) {
    plat_lock(&p->mu);
    HPCON pc = p->closed ? NULL : p->pc;
    p->closed = true;
    plat_unlock(&p->mu);
    if (pc) ClosePseudoConsole(pc);
}

static PLAT_THREAD_FN pty_read(void *arg) { // console -> socket
    Pty *p = arg;
    char buf[32768];
    DWORD n;
    bool open = true;
    while (ReadFile(p->out, buf, sizeof buf, &n, NULL) && n) {
        for (DWORD at = 0; open && at < n;) {
            int r = send(fd_sock(p->sock), buf + at, (int)(n - at), 0);
            if (r <= 0) open = false; else at += (DWORD)r;
        }
    }
    shutdown(fd_sock(p->sock), SD_BOTH); // wakes the writer too
    CloseHandle(p->out);
    pty_unref(p);
    return PLAT_THREAD_END;
}

static PLAT_THREAD_FN pty_write(void *arg) { // socket -> console; the app closing its end closes the console
    Pty *p = arg;
    char buf[8192];
    for (;;) {
        int r = recv(fd_sock(p->sock), buf, sizeof buf, 0);
        DWORD put;
        if (r <= 0 || !WriteFile(p->in, buf, (DWORD)r, &put, NULL)) break;
    }
    plat_lock(&g_pty_mu);
    for (int i = 0; i < 256; i++) if (g_ptys[i] == p) g_ptys[i] = NULL;
    plat_unlock(&g_pty_mu);
    pty_close_console(p); // the socket stays open for pty_read, which shuts it down; pty_unref closes it
    CloseHandle(p->in);
    pty_unref(p);
    return PLAT_THREAD_END;
}

static PLAT_THREAD_FN pty_wait(void *arg) { // a console outlives its program until it is closed
    Pty *p = arg;
    HANDLE h[2] = {p->proc, p->resize_ev};
    while (WaitForMultipleObjects(2, h, FALSE, INFINITE) == WAIT_OBJECT_0 + 1) {
        plat_lock(&p->want_mu);
        bool want = p->want;
        COORD size = {p->want_cols, p->want_rows};
        p->want = false;
        plat_unlock(&p->want_mu);
        // p->mu keeps ClosePseudoConsole from freeing the console mid-call. The call can wait for
        // the loop to read output; a close (pty_write) then waits here too, but the loop doesn't.
        plat_lock(&p->mu);
        if (want && !p->closed) ResizePseudoConsole(p->pc, size);
        plat_unlock(&p->mu);
    }
    CloseHandle(p->proc);
    pty_close_console(p);
    pty_unref(p);
    return PLAT_THREAD_END;
}

// The next console this thread opens starts where the cursor is instead of clearing the screen, so
// what ran before (an agent's last output, a note saying why a shell took its place) stays above
// the new prompt. The console asks where that is (ESC[6n) and waits for the answer before the
// program starts: only a caller whose terminal reads the output and answers may ask for this.
static _Thread_local bool t_keep_screen;
void diri_pty_keep_screen_once(void) { t_keep_screen = true; }

int32_t diri_pty_spawn(const char *const *argv, const char *cwd, int32_t cols, int32_t rows, int32_t *out_pid, int32_t *out_fd) {
    DWORD flags = t_keep_screen ? 0x1 /* PSEUDOCONSOLE_INHERIT_CURSOR */ : 0;
    t_keep_screen = false;
    if (!argv || !argv[0]) return -1;
    HANDLE in_r, in_w, out_r, out_w;
    int32_t pair[2];
    if (!CreatePipe(&in_r, &in_w, NULL, 0)) return -1;
    if (!CreatePipe(&out_r, &out_w, NULL, 64 << 10)) { CloseHandle(in_r); CloseHandle(in_w); return -1; }
    // The smallest grid the app keeps (term_session_resize) is 10x4: a console that size matches it.
    COORD size = {(SHORT)(cols >= 10 && cols <= 1000 ? cols : 80), (SHORT)(rows >= 4 && rows <= 1000 ? rows : 24)};
    HPCON pc = NULL;
    bool ok = CreatePseudoConsole(size, in_r, out_w, flags, &pc) == S_OK;
    CloseHandle(in_r);
    CloseHandle(out_w);
    if (!ok || !win_pair(pair)) { CloseHandle(in_w); CloseHandle(out_r); if (ok) ClosePseudoConsole(pc); return -1; }
    static const char *const extra[] = {"TERM=xterm-256color", "COLORTERM=truecolor", "TERM_PROGRAM=Diri", "CLAUDE_CODE_NO_FLICKER=1", NULL};
    char **env = with_env(extra);
    int32_t pid = win_start(&(WinStart){.argv = argv, .env = (const char *const *)env, .cwd = cwd, .pty = pc, .own = true});
    free_list(env);
    HANDLE proc = pid > 0 ? win_proc_handle(pid) : NULL;
    HANDLE resize_ev = proc ? CreateEventW(NULL, FALSE, FALSE, NULL) : NULL;
    if (proc && !resize_ev) { win_proc_kill_tree(pid); CloseHandle(proc); proc = NULL; }
    if (!proc) { CloseHandle(in_w); CloseHandle(out_r); ClosePseudoConsole(pc); diri_fd_close(pair[0]); diri_fd_close(pair[1]); return -1; }
    nonblock(pair[1], false);
    Pty *p = calloc(1, sizeof *p);
    *p = (Pty){.fd = pair[0], .sock = pair[1], .pid = pid, .pc = pc, .in = in_w, .out = out_r, .proc = proc, .resize_ev = resize_ev, .refs = 3};
    plat_lock(&g_pty_mu);
    int at = -1;
    for (int i = 0; i < 256; i++) {
        if (g_ptys[i] && g_ptys[i]->fd == p->fd) g_ptys[i] = NULL; // a closed one whose number came round again
        if (!g_ptys[i] && at < 0) at = i;
    }
    if (at >= 0) g_ptys[at] = p;
    plat_unlock(&g_pty_mu);
    plat_thread(pty_read, p);
    plat_thread(pty_write, p);
    plat_thread(pty_wait, p);
    if (out_pid) *out_pid = pid;
    if (out_fd) *out_fd = pair[0];
    return 0;
}

int32_t diri_pty_resize(int32_t fd, int32_t cols, int32_t rows) {
    if (fd < 0 || cols < 4 || rows < 2) return -1;
    Pty *p = pty_find(fd);
    if (!p) return -1;
    // Recorded for pty_wait, never applied here (see Pty): the caller is the daemon's loop. While
    // pty_wait is still in an earlier resize, the newest size waits for it; older ones are skipped.
    plat_lock(&p->want_mu);
    p->want_cols = (SHORT)cols;
    p->want_rows = (SHORT)rows;
    p->want = true;
    plat_unlock(&p->want_mu);
    SetEvent(p->resize_ev);
    pty_unref(p);
    return 0;
}

// ── Other processes ──────────────────────────────────────────────────────────

typedef struct { uint32_t pid, parent; uint64_t start; wchar_t name[64]; } Proc;

static uint64_t start_time(uint32_t pid) {
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    FILETIME c = {0}, e, k, u;
    if (h) { GetProcessTimes(h, &c, &e, &k, &u); CloseHandle(h); }
    return ((uint64_t)c.dwHighDateTime << 32) | c.dwLowDateTime;
}

// The process list (pid, parent, name), from one system snapshot shared by every caller for
// PROCS_FRESH_MS: a foreground check walks several levels of children, a scan asks for the parent
// of many pids, and several terminals check in the same loop turn. Each snapshot costs
// milliseconds with hundreds of processes; the list is at most that old.
enum { PROCS_FRESH_MS = 50 };
typedef struct { uint32_t pid, parent; wchar_t name[64]; } ProcRow;
static plat_mutex g_procs_mu = PLAT_MUTEX_INIT;
static ProcRow *g_procs;
static int32_t g_procs_n, g_procs_cap;
static ULONGLONG g_procs_at;
static bool g_procs_ok;

static void procs_lock_fresh(void) { // takes g_procs_mu; the caller unlocks
    plat_lock(&g_procs_mu);
    ULONGLONG now = GetTickCount64();
    if (g_procs_ok && now - g_procs_at < PROCS_FRESH_MS) return;
    g_procs_n = 0;
    g_procs_at = now;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    g_procs_ok = snap != INVALID_HANDLE_VALUE;
    if (!g_procs_ok) return;
    PROCESSENTRY32W e = {.dwSize = sizeof e};
    for (BOOL ok = Process32FirstW(snap, &e); ok; ok = Process32NextW(snap, &e)) {
        if (g_procs_n == g_procs_cap) {
            int32_t cap = g_procs_cap ? g_procs_cap * 2 : 1024;
            ProcRow *grown = realloc(g_procs, (size_t)cap * sizeof *grown);
            if (!grown) break;
            g_procs = grown;
            g_procs_cap = cap;
        }
        ProcRow *r = &g_procs[g_procs_n++];
        r->pid = e.th32ProcessID;
        r->parent = e.th32ParentProcessID;
        wcsncpy(r->name, e.szExeFile, 63);
        r->name[63] = 0;
    }
    CloseHandle(snap);
}

// Children of `parent` in the list as it is (procs_lock_fresh held), without their start times.
static int32_t procs_kids(uint32_t parent, Proc *out, int32_t cap) {
    int32_t n = 0;
    for (int32_t i = 0; i < g_procs_n && n < cap; i++) {
        const ProcRow *r = &g_procs[i];
        if (r->parent != parent || r->pid == 0 || _wcsicmp(r->name, L"conhost.exe") == 0) continue;
        out[n] = (Proc){.pid = r->pid, .parent = parent};
        wcsncpy(out[n].name, r->name, 63);
        n++;
    }
    return n;
}

static bool proc_parent(uint32_t pid, uint32_t *parent) {
    bool found = false;
    procs_lock_fresh();
    for (int32_t i = 0; i < g_procs_n && !found; i++) if (g_procs[i].pid == pid) { *parent = g_procs[i].parent; found = true; }
    plat_unlock(&g_procs_mu);
    return found;
}

// Windows has no foreground process group: the newest program at the end of the chain the shell
// started is the one being used. One snapshot per call at most (shared, see procs_lock_fresh), and
// no terminal lock while it is taken.
int32_t diri_pty_fg_pgid(int32_t fd) {
    int32_t pid = 0;
    plat_lock(&g_pty_mu);
    for (int i = 0; i < 256; i++) if (g_ptys[i] && g_ptys[i]->fd == fd) pid = g_ptys[i]->pid;
    plat_unlock(&g_pty_mu);
    if (pid <= 0) return pid;
    // Refreshed (if stale) once here; each level then reads the list as it is, copying a
    // level's children out so start times are read outside the lock.
    procs_lock_fresh();
    plat_unlock(&g_procs_mu);
    for (int depth = 0; pid > 0 && depth < 8; depth++) {
        Proc kids[64];
        plat_lock(&g_procs_mu);
        int32_t n = procs_kids((uint32_t)pid, kids, 64), best = -1;
        plat_unlock(&g_procs_mu);
        for (int32_t i = 0; i < n; i++) kids[i].start = start_time(kids[i].pid);
        uint64_t mine = start_time((uint32_t)pid);
        for (int32_t i = 0; i < n; i++) if (kids[i].start >= mine && (best < 0 || kids[i].start > kids[best].start)) best = i; // an older "child" had a parent whose pid came round
        if (best < 0) break;
        pid = (int32_t)kids[best].pid;
    }
    return pid;
}

int32_t diri_proc_children(int32_t ppid, void *buf, int32_t size) {
    Proc kids[128];
    procs_lock_fresh();
    int32_t n = procs_kids((uint32_t)ppid, kids, 128), cap = size / 4; // pids only: no start times
    plat_unlock(&g_procs_mu);
    for (int32_t i = 0; i < n && i < cap; i++) ((int32_t *)buf)[i] = (int32_t)kids[i].pid;
    return n < cap ? n : cap;
}

static bool image_path(int32_t pid, wchar_t *out, DWORD cap) {
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, (DWORD)pid);
    bool ok = h && QueryFullProcessImageNameW(h, 0, out, &cap);
    if (h) CloseHandle(h);
    return ok;
}

// "C:\...\node.exe" -> "node"
static int32_t image_name(const wchar_t *path, char *out, int32_t cap) {
    const wchar_t *base = wcsrchr(path, '\\');
    char *s = win_utf8(base ? base + 1 : path, -1);
    char *dot = strrchr(s, '.');
    if (dot && _stricmp(dot, ".exe") == 0) *dot = 0;
    int32_t n = (int32_t)strlen(s);
    if (n >= cap) n = cap - 1;
    memcpy(out, s, (size_t)n);
    out[n] = 0;
    free(s);
    return n;
}

int32_t diri_pty_fg_process_name(int32_t fd, char *out, int32_t cap) {
    wchar_t w[1024];
    int32_t pid = out && cap >= 2 ? diri_pty_fg_pgid(fd) : 0;
    return pid > 0 && image_path(pid, w, 1024) ? image_name(w, out, cap) : 0;
}

int32_t proc_pidpath(int32_t pid, char *out, uint32_t cap) {
    wchar_t w[2048];
    if (!image_path(pid, w, 2048)) return 0;
    for (wchar_t *p = w; *p; p++) if (*p == '\\') *p = '/';
    char *s = win_utf8(w, -1);
    size_t n = strlen(s);
    if (n >= cap) n = 0;
    memcpy(out, s, n);
    out[n] = 0;
    free(s);
    return (int32_t)n;
}

// A string of another process's start-up block: its folder or its command line.
static wchar_t *remote_param(int32_t pid, size_t off) {
    typedef NTSTATUS(NTAPI * Query)(HANDLE, int, void *, ULONG, ULONG *);
    static Query query;
    if (!query) query = (Query)(void *)GetProcAddress(GetModuleHandleW(L"ntdll.dll"), "NtQueryInformationProcess");
    HANDLE h = query ? OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, FALSE, (DWORD)pid) : NULL;
    if (!h) return NULL;
    PROCESS_BASIC_INFORMATION info;
    uint8_t *params = NULL;
    struct { USHORT len, max; uint32_t pad; wchar_t *p; } s = {0};
    wchar_t *out = NULL;
    if (query(h, 0, &info, sizeof info, NULL) == 0 && ReadProcessMemory(h, (uint8_t *)info.PebBaseAddress + 0x20, &params, sizeof params, NULL) &&
        ReadProcessMemory(h, params + off, &s, sizeof s, NULL) && s.len && s.len < 65000) {
        out = calloc(1, (size_t)s.len + 2);
        if (!ReadProcessMemory(h, s.p, out, s.len, NULL)) { free(out); out = NULL; }
    }
    CloseHandle(h);
    return out;
}

int32_t diri_proc_args(int32_t pid, uint8_t *out, int32_t cap) {
    wchar_t *line = remote_param(pid, 0x70);
    if (!line) return 0;
    int argc = 0;
    int32_t n = 0;
    wchar_t **argv = CommandLineToArgvW(line, &argc);
    for (int i = 0; argv && i < argc; i++) {
        if (i == 0 || (argv[i][0] && argv[i][1] == ':')) for (wchar_t *p = argv[i]; *p; p++) if (*p == '\\') *p = '/';
        char *s = win_utf8(argv[i], -1);
        int32_t len = (int32_t)strlen(s) + 1;
        if (n + len <= cap) { memcpy(out + n, s, (size_t)len); n += len; }
        free(s);
    }
    if (argv) LocalFree(argv);
    free(line);
    return n;
}

typedef struct {
    uint32_t status, pid, ppid, uid;
    char comm[16], name[32];
    uint32_t pgid, tdev, tpgid;
    uint64_t start_sec, start_usec;
} BsdInfo; // sysport/darwin/darwin_other.odin
int32_t proc_pidinfo(int32_t pid, int32_t flavor, int64_t arg, void *buf, int32_t size) {
    (void)arg;
    if (flavor == 9) { // its folder
        wchar_t *w = remote_param(pid, 0x38);
        if (!w) return 0;
        size_t len = wcslen(w);
        if (len > 3 && w[len - 1] == '\\') w[len - 1] = 0;
        for (wchar_t *p = w; *p; p++) if (*p == '\\') *p = '/';
        char *s = win_utf8(w, -1);
        snprintf(buf, 4096, "%s", s);
        free(s);
        free(w);
        return size;
    }
    if (flavor != 3) return 0;
    wchar_t w[2048];
    uint64_t t = start_time((uint32_t)pid);
    if (!t || !image_path(pid, w, 2048) || dpx_kill(pid, 0) != 0) return 0;
    BsdInfo *b = buf;
    memset(b, 0, sizeof *b);
    b->status = 2;
    b->pid = b->pgid = (uint32_t)pid;
    image_name(w, b->comm, sizeof b->comm);
    image_name(w, b->name, sizeof b->name);
    uint32_t parent = 0;
    if (proc_parent((uint32_t)pid, &parent)) b->ppid = parent; // a scan asks this of many pids: one shared list
    t -= 116444736000000000ULL;
    b->start_sec = t / 10000000;
    b->start_usec = t % 10000000 / 10;
    return size;
}

int32_t proc_listallpids(int32_t *buf, int32_t size) {
    procs_lock_fresh();
    int32_t n = g_procs_n;
    for (int32_t i = 0; buf && i < n && i < size / 4; i++) buf[i] = (int32_t)g_procs[i].pid;
    plat_unlock(&g_procs_mu);
    return n;
}

int32_t proc_pidfdinfo(int32_t pid, int32_t fd, int32_t flavor, void *buf, int32_t size) { (void)pid; (void)fd; (void)flavor; (void)buf; (void)size; return 0; }
char *devname(int32_t dev, uint16_t type) { (void)dev; (void)type; return NULL; }
int32_t ioctl(int32_t fd, uint64_t req, ...) { (void)fd; (void)req; errno = ENOSYS; return -1; }
int32_t dpx_c_open(const char *path, int32_t flags, ...) { (void)path; (void)flags; errno = ENOSYS; return -1; }
int32_t pthread_main_np(void) { return plat_is_main_thread(); }

int32_t sysctlbyname(const char *name, void *old, size_t *len, void *nw, size_t nw_len) {
    (void)nw; (void)nw_len;
    if (strcmp(name, "kern.boottime") != 0 || *len < 8) { errno = ENOENT; return -1; }
    memset(old, 0, *len);
    *(int64_t *)old = (int64_t)time(NULL) - (int64_t)(GetTickCount64() / 1000);
    return 0;
}

// ── The daemon's own life ────────────────────────────────────────────────────

int32_t diri_getpid(void) { return (int32_t)GetCurrentProcessId(); }
int32_t diri_pid_alive(int32_t pid) { return pid > 0 && (dpx_kill(pid, 0) == 0 || errno == EPERM); }
int32_t diri_exec_argv(const char *path, const char *const *argv) { (void)path; (void)argv; return ENOSYS; } // a process can't become another one here
int64_t diri_now_unix(void) { return (int64_t)time(NULL); }
void diri_sleep_ms(int32_t ms) { if (ms > 0) Sleep((DWORD)ms); }

// The build: the linker's time and checksum, as hex.
int32_t diri_build_uuid(char *out, int32_t cap) {
    if (!out || cap < 33) return 0;
    const uint8_t *base = (const uint8_t *)GetModuleHandleW(NULL);
    const IMAGE_NT_HEADERS *h = (const IMAGE_NT_HEADERS *)(base + ((const IMAGE_DOS_HEADER *)base)->e_lfanew);
    return snprintf(out, (size_t)cap, "%08lx%08lx%08lx%08lx", h->FileHeader.TimeDateStamp, h->OptionalHeader.SizeOfImage, h->OptionalHeader.SizeOfCode, h->OptionalHeader.AddressOfEntryPoint);
}

void diri_local_time(int32_t *o) {
    SYSTEMTIME t;
    GetLocalTime(&t);
    if (o) { o[0] = t.wYear; o[1] = t.wMonth; o[2] = t.wDay; o[3] = t.wHour; o[4] = t.wMinute; o[5] = t.wSecond; o[6] = t.wMilliseconds; }
}
int32_t diri_log_timestamp(char *buf, int32_t cap) {
    int32_t t[7];
    if (cap < 24) return 0;
    diri_local_time(t);
    return snprintf(buf, (size_t)cap, "%04d-%02d-%02d %02d:%02d:%02d.%03d", t[0], t[1], t[2], t[3], t[4], t[5], t[6]);
}
int32_t diri_log_format_time(int64_t unix_s, int64_t off_s, char *buf, int32_t cap) {
    int64_t t = unix_s + off_s;
    struct tm g;
    if (cap < 24 || _gmtime64_s(&g, &t) != 0) return 0;
    return snprintf(buf, (size_t)cap, "%04d-%02d-%02d %02d:%02d:%02d.000", g.tm_year + 1900, g.tm_mon + 1, g.tm_mday, g.tm_hour, g.tm_min, g.tm_sec);
}

static char g_marker[1024];
static char g_life[64];
static LONG WINAPI life_crash(EXCEPTION_POINTERS *e) {
    char line[256];
    int n = diri_log_timestamp(line, sizeof line);
    n += snprintf(line + n, sizeof line - (size_t)n, "%sexit: exception 0x%08lx, crashed\n", g_life, e->ExceptionRecord->ExceptionCode);
    DWORD put;
    WriteFile(GetStdHandle(STD_ERROR_HANDLE), line, (DWORD)n, &put, NULL);
    if (g_marker[0]) DeleteFileA(g_marker);
    return EXCEPTION_CONTINUE_SEARCH;
}
void diri_daemon_life_arm(const char *marker, int32_t pid) {
    snprintf(g_life, sizeof g_life, " diri daemon[%d]: ", pid);
    snprintf(g_marker, sizeof g_marker, "%s", marker && strlen(marker) < sizeof g_marker ? marker : "");
    SetUnhandledExceptionFilter(life_crash);
}

// ── The terminal client ──────────────────────────────────────────────────────

int32_t diri_term_raw_enter(void) { return -1; }
void diri_term_raw_exit(void) {}
void diri_term_size(int32_t *cols, int32_t *rows) { if (cols) *cols = 100; if (rows) *rows = 32; }

// ── plat_compat.c's half ─────────────────────────────────────────────────────

void *diri_vm_alloc(size_t n) { return VirtualAlloc(NULL, n, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE); }
void diri_vm_free(void *p, size_t n) { (void)n; if (p) VirtualFree(p, 0, MEM_RELEASE); }

int32_t diri_os_probe_path(const char *path) {
    if (!path || !path[0]) return -1;
    wchar_t *w = win_wide_path(path);
    DWORD a = GetFileAttributesW(w);
    int32_t r = a == INVALID_FILE_ATTRIBUTES ? (GetLastError() == ERROR_ACCESS_DENIED ? -2 : -1) : a & FILE_ATTRIBUTE_DIRECTORY ? 2 : 1;
    free(w);
    return r;
}

int32_t diri_os_device_name(char *out, int32_t cap) {
    wchar_t w[256];
    DWORD n = 256;
    if (!out || cap <= 1 || !GetComputerNameExW(ComputerNameDnsHostname, w, &n)) return 0;
    char *s = win_utf8(w, -1);
    int32_t r = snprintf(out, (size_t)cap, "%s", s);
    free(s);
    return r < cap ? r : cap - 1;
}

int64_t diri_os_local_day_start_unix(void) {
    time_t now = time(NULL);
    struct tm t;
    localtime_s(&t, &now);
    t.tm_hour = t.tm_min = t.tm_sec = 0;
    t.tm_isdst = -1;
    return (int64_t)mktime(&t);
}

void diri_os_proc_usage(double *cpu_ms, uint64_t *idle, uint64_t *interrupt) {
    FILETIME a, b, k, u;
    if (!GetProcessTimes(GetCurrentProcess(), &a, &b, &k, &u)) return;
    uint64_t t = (((uint64_t)k.dwHighDateTime << 32) | k.dwLowDateTime) + (((uint64_t)u.dwHighDateTime << 32) | u.dwLowDateTime);
    if (cpu_ms) *cpu_ms = (double)t / 10000.0;
    if (idle) *idle = 0;
    if (interrupt) *interrupt = 0;
}

typedef struct { HANDLE stop, proc, dir, thread; int32_t *fired; wchar_t *file; uint64_t stamp; } EndWatch;
static uint64_t file_stamp(const wchar_t *f) {
    WIN32_FILE_ATTRIBUTE_DATA d;
    if (!f || !GetFileAttributesExW(f, GetFileExInfoStandard, &d)) return 0;
    return (((uint64_t)d.ftLastWriteTime.dwHighDateTime << 32) | d.ftLastWriteTime.dwLowDateTime) ^ (((uint64_t)d.nFileSizeHigh << 32) | d.nFileSizeLow);
}
static PLAT_THREAD_FN end_watch_main(void *arg) {
    EndWatch *w = arg;
    for (;;) {
        HANDLE h[3] = {w->stop};
        int what[3] = {0};
        DWORD n = 1;
        if (w->proc) { h[n] = w->proc; what[n++] = 1; }
        if (w->dir != INVALID_HANDLE_VALUE) { h[n] = w->dir; what[n++] = 2; }
        DWORD r = WaitForMultipleObjects(n, h, FALSE, INFINITE);
        if (r == WAIT_OBJECT_0 || r >= WAIT_OBJECT_0 + n) break;
        if (what[r - WAIT_OBJECT_0] == 1) {
            CloseHandle(w->proc);
            w->proc = NULL;
            __atomic_fetch_or(w->fired, 1, __ATOMIC_SEQ_CST);
            diri_os_request_render();
        } else {
            uint64_t s = file_stamp(w->file);
            if (s != w->stamp && !(__atomic_fetch_or(w->fired, 2, __ATOMIC_SEQ_CST) & 2)) diri_os_request_render();
            w->stamp = s;
            FindNextChangeNotification(w->dir);
        }
    }
    return PLAT_THREAD_END;
}
int64_t diri_os_end_watch_start(int32_t pid, const char *path, int32_t *fired) {
    EndWatch *w = calloc(1, sizeof *w);
    w->fired = fired;
    w->dir = INVALID_HANDLE_VALUE;
    w->proc = pid > 0 ? OpenProcess(SYNCHRONIZE, FALSE, (DWORD)pid) : NULL;
    if (path) {
        w->file = win_wide_path(path);
        w->stamp = file_stamp(w->file);
        wchar_t *dir = _wcsdup(w->file), *slash = wcsrchr(dir, '\\');
        if (slash) { *slash = 0; w->dir = FindFirstChangeNotificationW(dir, FALSE, FILE_NOTIFY_CHANGE_SIZE | FILE_NOTIFY_CHANGE_LAST_WRITE | FILE_NOTIFY_CHANGE_FILE_NAME); }
        free(dir);
    }
    w->stop = CreateEventW(NULL, TRUE, FALSE, NULL);
    w->thread = w->proc || w->dir != INVALID_HANDLE_VALUE ? CreateThread(NULL, 64 << 10, end_watch_main, w, STACK_SIZE_PARAM_IS_A_RESERVATION, NULL) : NULL;
    if (w->thread) return (int64_t)(intptr_t)w;
    if (w->proc) CloseHandle(w->proc);
    if (w->dir != INVALID_HANDLE_VALUE) FindCloseChangeNotification(w->dir);
    CloseHandle(w->stop);
    free(w->file);
    free(w);
    return 0;
}
void diri_os_end_watch_stop(int64_t watch) {
    EndWatch *w = (EndWatch *)(intptr_t)watch;
    if (!w) return;
    SetEvent(w->stop);
    WaitForSingleObject(w->thread, INFINITE); // it is done with `fired`
    CloseHandle(w->thread);
    CloseHandle(w->stop);
    if (w->proc) CloseHandle(w->proc);
    if (w->dir != INVALID_HANDLE_VALUE) FindCloseChangeNotification(w->dir);
    free(w->file);
    free(w);
}

// ── Loopback TCP (phone_posix.c's sockets, 127.0.0.1 only) ──────────────────
// The phone gateway itself is not on Windows yet (HAS_PHONE): a Tailscale address is refused. The
// loopback half is what the daemon's MCP gateway serves agents on (mcpx_gateway.odin). Without it
// every agent fell back to a `--mcp` stdio child, and Claude Code waited ~30 s for it at every start.

int32_t diri_phone_listen(uint32_t ip, int32_t port) {
    if (ip != INADDR_LOOPBACK || port < 0 || port > 65535) return -4;
    SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (s == INVALID_SOCKET) return -1;
    SetHandleInformation((HANDLE)s, HANDLE_FLAG_INHERIT, 0);
    BOOL on = TRUE; // no other process may bind the port while we hold it (SO_REUSEADDR would let one)
    setsockopt(s, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, (const char *)&on, sizeof on);
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons((u_short)port)};
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(s, (struct sockaddr *)&a, sizeof a) != 0 || listen(s, 64) != 0) {
        int e = WSAGetLastError();
        closesocket(s);
        return e == WSAEADDRINUSE || e == WSAEACCES ? -2 : -1;
    }
    nonblock((int32_t)s, true);
    return (int32_t)s;
}

int32_t diri_phone_local_port(int32_t fd) {
    struct sockaddr_in a;
    int n = sizeof a;
    if (fd < 0 || getsockname(fd_sock(fd), (struct sockaddr *)&a, &n) != 0) return -1;
    return ntohs(a.sin_port);
}

// Accepted socket (blocking), or -1 when none is waiting. `peer` in host order.
int32_t diri_phone_accept(int32_t lfd, uint32_t *peer) {
    if (lfd < 0) return -1;
    struct sockaddr_in a = {0};
    int n = sizeof a;
    SOCKET s = accept(fd_sock(lfd), (struct sockaddr *)&a, &n);
    if (s == INVALID_SOCKET) return -1;
    SetHandleInformation((HANDLE)s, HANDLE_FLAG_INHERIT, 0);
    nonblock((int32_t)s, false); // an accepted socket inherits the listener's nonblocking mode
    BOOL on = TRUE;
    setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (const char *)&on, sizeof on);
    int snd = 256 * 1024;
    setsockopt(s, SOL_SOCKET, SO_SNDBUF, (const char *)&snd, sizeof snd);
    if (peer) *peer = ntohl(a.sin_addr.s_addr);
    return (int32_t)s;
}

void diri_phone_send_timeout(int32_t fd, int32_t ms) {
    DWORD t = ms > 0 ? (DWORD)ms : 0;
    if (fd >= 0) setsockopt(fd_sock(fd), SOL_SOCKET, SO_SNDTIMEO, (const char *)&t, sizeof t);
}

void diri_phone_shutdown(int32_t fd) { if (fd >= 0) shutdown(fd_sock(fd), SD_BOTH); }

int32_t diri_phone_connect_local(int32_t port) {
    SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (s == INVALID_SOCKET) return -1;
    SetHandleInformation((HANDLE)s, HANDLE_FLAG_INHERIT, 0);
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons((u_short)port)};
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(s, (struct sockaddr *)&a, sizeof a) != 0) { closesocket(s); return -1; }
    return (int32_t)s;
}
int32_t diri_phone_candidates(uint32_t *out, int32_t cap) { (void)out; (void)cap; return 0; }
int32_t diri_phone_route_socket(void) { return -1; }
int32_t diri_phone_route_drain(int32_t fd) { (void)fd; return 0; }
void diri_phone_raise_nofile(int32_t want) { (void)want; }

// ── Waking a host (remote_wake.odin) ─────────────────────────────────────────

static SOCKET udp_socket(int family) {
    SOCKET s = socket(family, SOCK_DGRAM, IPPROTO_UDP);
    if (s != INVALID_SOCKET) SetHandleInformation((HANDLE)s, HANDLE_FLAG_INHERIT, 0);
    return s;
}

int32_t diri_udp_broadcast(const uint8_t *data, int32_t n, int32_t port) {
    SOCKET s = udp_socket(AF_INET);
    if (s == INVALID_SOCKET) return 0;
    INTERFACE_INFO list[64];
    DWORD got = 0;
    int r = WSAIoctl(s, SIO_GET_INTERFACE_LIST, NULL, 0, list, sizeof list, &got, NULL, NULL);
    closesocket(s);
    if (r != 0) return 0;
    int32_t sent = 0;
    for (DWORD i = 0; i < got / sizeof list[0]; i++) {
        if (!(list[i].iiFlags & IFF_UP) || !(list[i].iiFlags & IFF_BROADCAST) || (list[i].iiFlags & IFF_LOOPBACK)) continue;
        s = udp_socket(AF_INET);
        if (s == INVALID_SOCKET) break;
        BOOL on = TRUE;
        setsockopt(s, SOL_SOCKET, SO_BROADCAST, (const char *)&on, sizeof on);
        struct sockaddr_in from = list[i].iiAddress.AddressIn, to = from;
        from.sin_port = 0;
        to.sin_port = htons((u_short)port);
        // Worked out from the mask: Windows gives 255.255.255.255 as every network's broadcast address.
        to.sin_addr.s_addr = from.sin_addr.s_addr | ~list[i].iiNetmask.AddressIn.sin_addr.s_addr;
        if (bind(s, (struct sockaddr *)&from, sizeof from) == 0 &&
            sendto(s, (const char *)data, n, 0, (struct sockaddr *)&to, sizeof to) == n) sent++;
        closesocket(s);
    }
    return sent;
}

int32_t diri_udp_send(const char *host, int32_t port, const uint8_t *data, int32_t n) {
    if (!host || !host[0] || port <= 0 || port > 65535) return -2;
    char service[8];
    snprintf(service, sizeof service, "%d", port);
    struct addrinfo want = {.ai_family = AF_UNSPEC, .ai_socktype = SOCK_DGRAM}, *found = NULL;
    if (getaddrinfo(host, service, &want, &found) != 0) return -1;
    int32_t r = -2;
    for (struct addrinfo *a = found; a; a = a->ai_next) { // every address: which one answers can't be known
        SOCKET s = udp_socket(a->ai_family);
        if (s == INVALID_SOCKET) continue;
        BOOL on = 1; // the address may be a network's broadcast address
        if (a->ai_family == AF_INET) setsockopt(s, SOL_SOCKET, SO_BROADCAST, (const void *)&on, sizeof on);
        if (sendto(s, (const void *)data, n, 0, a->ai_addr, (int)a->ai_addrlen) == n) r = 0;
        closesocket(s);
    }
    freeaddrinfo(found);
    return r;
}
