// Sockets, programs started with pipes or in a pseudoconsole, and what Windows says about other
// processes: for the app, and for the helper it starts on a remote Windows host (host/).

#include "win_io.h"
#include "plat_thread.h"

#include <aclapi.h>
#include <afunix.h>
#include <errno.h>
#include <sddl.h>
#include <shellapi.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <tlhelp32.h>
#include <winternl.h>

int64_t dpx_read(int32_t fd, void *buf, size_t n);
int64_t dpx_write(int32_t fd, const void *buf, size_t n);
int32_t dpx_open(const char *path, int32_t flags, uint32_t mode);
int32_t dpx_close(int32_t fd);
int32_t dpx_unlink(const char *path);
int32_t dpx_rename(const char *from, const char *to);
int32_t dpx_kill(int32_t pid, int32_t sig);
int32_t dpx_fsync(int32_t fd);
int32_t dpx_accept(int32_t fd, struct sockaddr *a, int32_t *n);
char **dpx_environ_utf8(void);
enum { O_WR = 1, O_CRT = 4, O_TRN = 16 };

int32_t diri_fd_poll(const int32_t *fds, int32_t count, int32_t timeout_ms, uint8_t *ready);
int32_t diri_fd_read_nonblock(int32_t fd, uint8_t *buf, int32_t cap);
void diri_fd_close(int32_t fd);

// ── Files, sockets ───────────────────────────────────────────────────────────

int32_t diri_exe_path(char *out, int32_t cap) {
    wchar_t w[4096];
    if (!out || cap <= 1 || !GetModuleFileNameW(NULL, w, 4096)) return 0;
    for (wchar_t *p = w; *p; p++) if (*p == '\\') *p = '/';
    int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, out, cap, NULL, NULL);
    if (n <= 1) { out[0] = 0; return 0; }
    return (int32_t)(n - 1);
}

// Only this account, the system and administrators may open `w`, whatever its folder hands down: what
// 0600 is elsewhere. Built once per process (the token user never changes) and reused across all
// private atomic writes and UDS listeners.
static INIT_ONCE g_priv_once = INIT_ONCE_STATIC_INIT;
static PSECURITY_DESCRIPTOR g_priv_sd;
static PACL g_priv_acl;

static BOOL CALLBACK priv_init(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once; (void)param; (void)ctx;
    HANDLE t = NULL;
    union { TOKEN_USER u; uint8_t b[256]; } me;
    DWORD n;
    wchar_t *sid = NULL, sddl[300];
    PSECURITY_DESCRIPTOR sd = NULL;
    BOOL has = FALSE, dflt = FALSE;
    PACL acl = NULL;
    bool ok = OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &t) &&
              GetTokenInformation(t, TokenUser, &me, sizeof me, &n) &&
              ConvertSidToStringSidW(me.u.User.Sid, &sid);
    if (ok) swprintf(sddl, 300, L"D:P(A;;FA;;;%ls)(A;;FA;;;SY)(A;;FA;;;BA)", sid);
    ok = ok && ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl, SDDL_REVISION_1, &sd, NULL) &&
         GetSecurityDescriptorDacl(sd, &has, &acl, &dflt) && has;
    if (sid) LocalFree(sid);
    if (t) CloseHandle(t);
    if (ok) {
        g_priv_sd = sd;
        g_priv_acl = acl;
    } else if (sd) {
        LocalFree(sd);
    }
    return TRUE;
}

static bool priv_ready(void) {
    InitOnceExecuteOnce(&g_priv_once, priv_init, NULL, NULL);
    return g_priv_sd != NULL && g_priv_acl != NULL;
}

static bool make_private(const wchar_t *w) {
    if (!priv_ready()) return false;
    return SetNamedSecurityInfoW((wchar_t *)w, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION, NULL, NULL, g_priv_acl, NULL) == ERROR_SUCCESS;
}

static int32_t write_atomic(const char *path, const uint8_t *data, int32_t len, bool priv) {
    static volatile LONG nonce;
    if (!path || !path[0]) return -1;
    char tmp[4096];
    int tn = snprintf(tmp, sizeof tmp, "%s.tmp.%lu.%ld", path, GetCurrentProcessId(), InterlockedIncrement(&nonce));
    if (tn <= 0 || tn >= (int)sizeof tmp) return -1;
    int32_t fd = -1;
    bool ok = true, full = false;
    if (priv) {
        // Apply the cached protected DACL atomically on file creation (no race window, no extra
        // SetNamedSecurityInfoW open/write-DACL/close round-trip) and refuse reparse points.
        wchar_t *w = win_wide_path(tmp);
        if (w && priv_ready()) {
            SECURITY_ATTRIBUTES sa = {sizeof sa, g_priv_sd, FALSE};
            HANDLE h = CreateFileW(w, GENERIC_WRITE, 0, &sa, CREATE_NEW, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
            if (h != INVALID_HANDLE_VALUE) fd = (int32_t)(intptr_t)h;
            else full = GetLastError() == ERROR_DISK_FULL;
        }
        free(w);
        if (fd < 0) return full ? -2 : -1;
    } else {
        fd = dpx_open(tmp, O_WR | O_CRT | O_TRN, 0);
        if (fd < 0) return -1;
    }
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
int32_t diri_atomic_write_file(const char *path, const uint8_t *data, int32_t len) { return write_atomic(path, data, len, false); }
int32_t diri_atomic_write_private(const char *path, const uint8_t *data, int32_t len) { return write_atomic(path, data, len, true); }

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
    if (bind(s, (struct sockaddr *)&a, sizeof a) != 0) { closesocket(s); return -1; }
    wchar_t *w = win_wide_path(path);
    bool priv_ok = w && make_private(w);
    free(w);
    if (!priv_ok || listen(s, 128) != 0) { closesocket(s); dpx_unlink(path); return -1; }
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
        if (fd_is_socket(fd)) {
            WSAPOLLFD p = {.fd = fd_sock(fd), .events = POLLWRNORM};
            WSAPoll(&p, 1, 10);
        } else {
            Sleep(10);
        }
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

HANDLE win_nul(bool out) {
    SECURITY_ATTRIBUTES sa = {sizeof sa, NULL, TRUE};
    return CreateFileW(L"NUL", out ? GENERIC_WRITE : GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, OPEN_EXISTING, 0, NULL);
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

static int32_t spawn_pipes(const char *const *argv, const char *const *env, const char *cwd, int32_t *out_pid, int32_t *in_fd, int32_t *out_fd, int32_t *err_fd, bool one_out) {
    if (!argv || !argv[0]) return -1;
    HANDLE child[3] = {0}, ours[3] = {0};
    int32_t pair[3][2] = {{-1, -1}, {-1, -1}, {-1, -1}};
    bool ok = in_fd ? child_pipe(true, &child[0], &ours[0]) && win_pair(pair[0]) : (child[0] = win_nul(false)) != INVALID_HANDLE_VALUE;
    ok = ok && child_pipe(false, &child[1], &ours[1]) && win_pair(pair[1]);
    if (!one_out) ok = ok && child_pipe(false, &child[2], &ours[2]) && win_pair(pair[2]);
    int32_t pid = -1;
    if (ok) {
        pid = win_start(&(WinStart){.argv = argv, .env = env, .cwd = cwd, .in = child[0], .out = child[1], .err = one_out ? child[1] : child[2], .own = true,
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
    if (!one_out) win_carry_out(ours[2], pair[2][1]);
    if (out_fd) *out_fd = pair[1][0]; else diri_fd_close(pair[1][0]);
    if (err_fd) *err_fd = pair[2][0]; else diri_fd_close(pair[2][0]);
    if (out_pid) *out_pid = pid;
    return 0;
}

int32_t diri_proc_spawn_argv(const char *const *argv, const char *cwd, int32_t *pid, int32_t *out_fd, int32_t *err_fd) { return spawn_pipes(argv, NULL, cwd, pid, NULL, out_fd, err_fd, false); }
int32_t diri_proc_spawn_argv_stdin(const char *const *argv, const char *cwd, int32_t *pid, int32_t *in_fd, int32_t *out_fd, int32_t *err_fd) { return spawn_pipes(argv, NULL, cwd, pid, in_fd, out_fd, err_fd, false); }

// With an environment of the caller's (NAME=VALUE, NULL-terminated), and what it says on stderr
// among its output.
int32_t diri_proc_spawn_env(const char *const *argv, const char *const *env, const char *cwd, int32_t *pid, int32_t *in_fd, int32_t *out_fd) { return spawn_pipes(argv, env, cwd, pid, in_fd, out_fd, NULL, true); }

int32_t diri_proc_wait_nonblock(int32_t pid, int32_t *code) { return pid <= 0 ? -1 : win_proc_wait(pid, 0, code); }
void diri_proc_kill_group(int32_t pid) { if (pid > 0) win_proc_kill_tree(pid); }
int32_t diri_proc_stop_owned(int32_t pid) { (void)pid; return 0; }

// Non-blocking exclusive lock on a regular owner-only file (non-inheritable, refuses reparse points).
// Returns handle >= 0 on success, -1 if currently held, -2 on filesystem/reparse/permission error.
int32_t diri_lock_file_try(const char *path) {
    if (!path || !path[0]) return -2;
    wchar_t *w = win_wide_path(path);
    if (!w) return -2;
    SECURITY_ATTRIBUTES sa = {sizeof sa, priv_ready() ? g_priv_sd : NULL, FALSE};
    HANDLE h = CreateFileW(
        w,
        GENERIC_READ | GENERIC_WRITE,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        &sa,
        OPEN_ALWAYS,
        FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT,
        NULL
    );
    free(w);
    if (h == INVALID_HANDLE_VALUE) return -2;
    BY_HANDLE_FILE_INFORMATION info;
    if (!GetFileInformationByHandle(h, &info) || (info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) != 0) {
        CloseHandle(h);
        return -2;
    }
    OVERLAPPED ov;
    memset(&ov, 0, sizeof ov);
    if (LockFileEx(h, LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &ov)) {
        return (int32_t)(intptr_t)h;
    }
    DWORD err = GetLastError();
    CloseHandle(h);
    return err == ERROR_LOCK_VIOLATION ? -1 : -2;
}

void diri_lock_file_release(int32_t fd) {
    if (fd < 0) return;
    HANDLE h = fd_handle(fd);
    OVERLAPPED ov;
    memset(&ov, 0, sizeof ov);
    (void)UnlockFileEx(h, 0, 1, 0, &ov);
    CloseHandle(h);
}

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

int32_t diri_pty_spawn_env(const char *const *argv, const char *const *env, const char *cwd, int32_t cols, int32_t rows, int32_t *out_pid, int32_t *out_fd) {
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
    int32_t pid = win_start(&(WinStart){.argv = argv, .env = env, .cwd = cwd, .pty = pc, .own = true});
    HANDLE proc = pid > 0 ? win_proc_handle(pid) : NULL;
    HANDLE resize_ev = proc ? CreateEventW(NULL, FALSE, FALSE, NULL) : NULL;
    if (pid > 0 && (!proc || !resize_ev)) { win_proc_kill_tree(pid); if (proc) CloseHandle(proc); proc = NULL; }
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

int32_t diri_pty_spawn(const char *const *argv, const char *cwd, int32_t cols, int32_t rows, int32_t *out_pid, int32_t *out_fd) {
    static const char *const extra[] = {"TERM=xterm-256color", "COLORTERM=truecolor", "TERM_PROGRAM=Diri", "CLAUDE_CODE_NO_FLICKER=1", NULL};
    char **env = with_env(extra);
    int32_t r = diri_pty_spawn_env(argv, (const char *const *)env, cwd, cols, rows, out_pid, out_fd);
    free_list(env);
    return r;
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

// Child PIDs of `parent` in the list as it is (procs_lock_fresh held), without their start times.
static int32_t procs_kids(uint32_t parent, uint32_t *out, int32_t cap) {
    int32_t n = 0;
    for (int32_t i = 0; i < g_procs_n && n < cap; i++) {
        const ProcRow *r = &g_procs[i];
        if (r->parent != parent || r->pid == 0 || _wcsicmp(r->name, L"conhost.exe") == 0) continue;
        out[n++] = r->pid;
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
    for (int i = 0; i < 256; i++) if (g_ptys[i] && g_ptys[i]->fd == fd) { pid = g_ptys[i]->pid; break; }
    plat_unlock(&g_pty_mu);
    if (pid <= 0) return pid;
    uint64_t mine = 0;
    bool have_mine = false;
    for (int depth = 0; pid > 0 && depth < 8; depth++) {
        uint32_t kids[64];
        if (depth == 0) procs_lock_fresh();
        else plat_lock(&g_procs_mu);
        int32_t n = procs_kids((uint32_t)pid, kids, 64);
        plat_unlock(&g_procs_mu);
        if (n == 0) break;
        if (!have_mine) {
            mine = start_time((uint32_t)pid);
            have_mine = true;
        }
        int32_t best = -1;
        uint64_t best_start = 0;
        for (int32_t i = 0; i < n; i++) {
            uint64_t st = start_time(kids[i]);
            if (st >= mine && (best < 0 || st > best_start)) { // an older "child" had a parent whose pid came round
                best = i;
                best_start = st;
            }
        }
        if (best < 0) break;
        pid = (int32_t)kids[best];
        mine = best_start;
    }
    return pid;
}

int32_t diri_proc_children(int32_t ppid, void *buf, int32_t size) {
    int32_t cap = size / 4;
    if (cap <= 0) return 0;
    if (cap > 128) cap = 128;
    procs_lock_fresh();
    int32_t n = procs_kids((uint32_t)ppid, (uint32_t *)buf, cap); // pids only: no start times
    plat_unlock(&g_procs_mu);
    return n;
}

static bool image_path(int32_t pid, wchar_t *out, DWORD cap) {
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, (DWORD)pid);
    bool ok = h && QueryFullProcessImageNameW(h, 0, out, &cap);
    if (h) CloseHandle(h);
    return ok;
}

// "C:\...\node.exe" -> "node" (zero heap allocations)
static int32_t image_name(const wchar_t *path, char *out, int32_t cap) {
    if (!out || cap <= 0) return 0;
    const wchar_t *base = wcsrchr(path, '\\');
    base = base ? base + 1 : path;
    size_t wlen = wcslen(base);
    if (wlen > 4 && _wcsicmp(base + wlen - 4, L".exe") == 0) wlen -= 4;
    char tmp[256];
    int n = WideCharToMultiByte(CP_UTF8, 0, base, (int)wlen, tmp, (int)sizeof tmp - 1, NULL, NULL);
    if (n < 0) n = 0;
    if (n >= cap) n = cap - 1;
    memcpy(out, tmp, (size_t)n);
    out[n] = 0;
    return n;
}

int32_t diri_pty_fg_process_name(int32_t fd, char *out, int32_t cap) {
    wchar_t w[1024];
    int32_t pid = out && cap >= 2 ? diri_pty_fg_pgid(fd) : 0;
    return pid > 0 && image_path(pid, w, 1024) ? image_name(w, out, cap) : 0;
}

int32_t proc_pidpath(int32_t pid, char *out, uint32_t cap) {
    wchar_t w[2048];
    if (!out || cap <= 1 || !image_path(pid, w, 2048)) return 0;
    for (wchar_t *p = w; *p; p++) if (*p == '\\') *p = '/';
    int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, out, (int)cap, NULL, NULL);
    if (n <= 1) { out[0] = 0; return 0; }
    return (int32_t)(n - 1);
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
    for (int i = 0; argv && i < argc && n < cap; i++) {
        if (i == 0 || (argv[i][0] && argv[i][1] == ':')) for (wchar_t *p = argv[i]; *p; p++) if (*p == '\\') *p = '/';
        int got = WideCharToMultiByte(CP_UTF8, 0, argv[i], -1, (char *)(out + n), cap - n, NULL, NULL);
        if (got > 0) n += got;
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
    if (!buf || size <= 0) return 0;
    if (flavor == 9) { // its folder
        wchar_t *w = remote_param(pid, 0x38);
        if (!w) return 0;
        size_t len = wcslen(w);
        if (len > 3 && w[len - 1] == '\\') w[len - 1] = 0;
        for (wchar_t *p = w; *p; p++) if (*p == '\\') *p = '/';
        int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, (char *)buf, size, NULL, NULL);
        if (n <= 0) ((char *)buf)[0] = 0;
        else ((char *)buf)[size - 1] = 0;
        free(w);
        return size;
    }
    if (flavor != 3 || size < (int32_t)sizeof(BsdInfo)) return 0;
    // Open the process handle ONCE for alive check, creation time, and image path (3x fewer kernel handle cycles).
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, FALSE, (DWORD)pid);
    if (!h) return 0;
    bool alive = WaitForSingleObject(h, 0) == WAIT_TIMEOUT;
    FILETIME c = {0}, e, k, u;
    wchar_t w[2048];
    DWORD wcap = 2048;
    bool ok = alive && GetProcessTimes(h, &c, &e, &k, &u) && QueryFullProcessImageNameW(h, 0, w, &wcap);
    CloseHandle(h);
    uint64_t t = ((uint64_t)c.dwHighDateTime << 32) | c.dwLowDateTime;
    if (!ok || !t) return 0;
    BsdInfo *b = buf;
    memset(b, 0, sizeof *b);
    b->status = 2;
    b->pid = b->pgid = (uint32_t)pid;
    int32_t nlen = image_name(w, b->name, sizeof b->name);
    int32_t clen = nlen < (int32_t)sizeof b->comm - 1 ? nlen : (int32_t)sizeof b->comm - 1;
    memcpy(b->comm, b->name, (size_t)clen);
    b->comm[clen] = 0;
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


// ── A remote host's helper (host/sys_windows.odin) ───────────────────────────

// One byte to `fd` when the program `pid` (started here) has ended.
typedef struct { HANDLE proc; int32_t sock; } EndNote;
static PLAT_THREAD_FN end_note(void *arg) {
    EndNote *e = arg;
    WaitForSingleObject(e->proc, INFINITE);
    CloseHandle(e->proc);
    send(fd_sock(e->sock), "x", 1, 0);
    closesocket(fd_sock(e->sock));
    free(e);
    return PLAT_THREAD_END;
}
int32_t diri_proc_notify_end(int32_t pid, int32_t fd) {
    EndNote *e = calloc(1, sizeof *e);
    if (!e) return -1;
    *e = (EndNote){win_proc_handle(pid), win_dup_socket(fd)};
    if (e->proc && e->sock >= 0 && plat_thread(end_note, e)) return 0;
    if (e->proc) CloseHandle(e->proc);
    if (e->sock >= 0) closesocket(fd_sock(e->sock));
    free(e);
    return -1;
}

// Starts a program that outlives this one. An SSH server may keep everything a connection started in a
// job that ends with it: the program leaves that job, or fails to start (-1) when it isn't let go.
int32_t diri_proc_start_apart(const char *const *argv, int32_t must_leave_job) {
    HANDLE in = win_nul(false), out = win_nul(true);
    int32_t pid = win_start(&(WinStart){.argv = argv, .in = in, .out = out, .err = out, .detached = true, .must_leave_job = must_leave_job != 0});
    CloseHandle(in);
    CloseHandle(out);
    return pid;
}

// Memory, disk (of the drive `home` is on), processors and time since the start: 0 where unknown.
void diri_host_facts(const char *home, uint64_t out[6]) {
    memset(out, 0, 6 * sizeof out[0]);
    MEMORYSTATUSEX m = {.dwLength = sizeof m};
    if (GlobalMemoryStatusEx(&m)) { out[0] = m.ullTotalPhys; out[1] = m.ullAvailPhys; }
    wchar_t *w = win_wide_path(home);
    ULARGE_INTEGER avail, total;
    if (w && GetDiskFreeSpaceExW(w, &avail, &total, NULL)) { out[2] = avail.QuadPart; out[3] = total.QuadPart; }
    free(w);
    out[4] = GetActiveProcessorCount(ALL_PROCESSOR_GROUPS);
    out[5] = GetTickCount64() / 1000;
}
