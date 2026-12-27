// daemon_posix.c, plat_compat.c and phone_posix.c for Windows: what only the app needs. Sockets,
// programs with pipes or in a pseudoconsole, and other processes are in plat/term_win32.c, which the
// helper on a remote host (host/) has too.

#include "plat/plat.h"
#include "plat/win_io.h"
#include "plat/plat_thread.h"

#include <afunix.h>
#include <iphlpapi.h>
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
int32_t diri_exe_path(char *out, int32_t cap); // plat/term_win32.c
int32_t diri_atomic_write_file(const char *path, const uint8_t *data, int32_t len);
enum { O_WR = 1, O_CRT = 4, O_APP = 32 };

// ── Files, sockets ───────────────────────────────────────────────────────────

void diri_posix_ignore_sigpipe(void) {}
int32_t diri_posix_mkdir_0700(const char *path) { return path && path[0] && (dpx_mkdir(path, 0) == 0 || errno == EEXIST) ? 0 : -1; }
void diri_unlink_file(const char *path) { if (path && path[0]) dpx_unlink(path); }
int32_t diri_path_executable(const char *path) { return path && path[0] && dpx_access(path, 1) == 0; }
int32_t diri_open_append_0600(const char *path) { return path ? dpx_open(path, O_WR | O_CRT | O_APP, 0) : -1; }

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

// The shared notes in daemon_posix.c apply. Windows calls back on a thread of its own, and only when an
// address came, went or changed.
static int32_t g_net_pipe[2] = {-1, -1};
static void CALLBACK net_changed(void *ctx, MIB_UNICASTIPADDRESS_ROW *row, MIB_NOTIFICATION_TYPE what) {
    (void)ctx; (void)row; (void)what;
    send((SOCKET)g_net_pipe[1], "n", 1, 0); // full: the reader has yet to hear of an earlier one
}

int32_t diri_net_watch(void) { // one for the process, kept until it ends
    static HANDLE h;
    if (h) return g_net_pipe[0];
    if (!win_pair(g_net_pipe)) return -1;
    if (NotifyUnicastIpAddressChange(AF_UNSPEC, net_changed, NULL, FALSE, &h) != NO_ERROR) {
        dpx_close(g_net_pipe[0]);
        dpx_close(g_net_pipe[1]);
        h = NULL;
        return -1;
    }
    return g_net_pipe[0];
}

static uint64_t net_mark(uint64_t h, const void *data, size_t n) { // FNV-1a
    for (size_t i = 0; i < n; i++) h = (h ^ ((const uint8_t *)data)[i]) * 1099511628211ULL;
    return h;
}

int32_t diri_net_addrs(uint64_t *out, int32_t cap) {
    MIB_UNICASTIPADDRESS_TABLE *t = NULL;
    if (GetUnicastIpAddressTable(AF_UNSPEC, &t) != NO_ERROR) return 0;
    int32_t n = 0;
    for (ULONG i = 0; i < t->NumEntries && n < cap; i++) {
        const MIB_UNICASTIPADDRESS_ROW *r = &t->Table[i];
        if (r->DadState != IpDadStatePreferred) continue; // left by a network that is gone, or not ready yet
        uint64_t h = net_mark(14695981039346656037ULL, &r->InterfaceLuid, sizeof r->InterfaceLuid);
        if (r->Address.si_family == AF_INET) {
            uint32_t a = r->Address.Ipv4.sin_addr.s_addr;
            if (a == 0 || (ntohl(a) >> 24) == 127 || (ntohl(a) >> 16) == 0xa9fe) continue;
            out[n++] = net_mark(h, &a, sizeof a);
        } else if (r->Address.si_family == AF_INET6) {
            const struct in6_addr *a = &r->Address.Ipv6.sin6_addr;
            if (IN6_IS_ADDR_LOOPBACK(a) || IN6_IS_ADDR_LINKLOCAL(a)) continue;
            out[n++] = net_mark(h, a, sizeof *a);
        }
    }
    FreeMibTable(t);
    return n;
}

int32_t diri_person_awake(void) { return 1; }

// Windows daemons rely on the pipe probe alone.
int32_t diri_lock_file_wait(const char *path, int32_t wait_ms) { (void)path; (void)wait_ms; return -2; }

// Orphaned agents aren't swept on Windows: 0 = unknown, so nothing is ever killed.
int64_t diri_proc_start_us(int32_t pid) { (void)pid; return 0; }
int32_t diri_proc_any_exited(void) { return 1; } // asking about one process is cheap here
void diri_proc_kill_group_hard(int32_t pid) { (void)pid; }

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
    if (out == INVALID_HANDLE_VALUE) out = win_nul(true);
    HANDLE in = win_nul(false);
    int32_t pid = win_start(&(WinStart){.argv = argv, .in = in, .out = out, .err = out, .detached = true});
    CloseHandle(in);
    CloseHandle(out);
    return pid > 0 ? 0 : -1;
}

// What Windows has no answer for.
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
    if (!data || n <= 0 || port <= 0 || port > 65535) return 0;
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
        if (list[i].iiAddress.AddressIn.sin_family != AF_INET) continue;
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

int32_t diri_host_ip4(const char *host, char *out, int32_t cap) {
    if (!host || !host[0] || !out || cap <= 1) return 0;
    struct in_addr direct;
    if (inet_pton(AF_INET, host, &direct) == 1) {
        const char *s = inet_ntop(AF_INET, &direct, out, (size_t)cap);
        return s ? (int32_t)strlen(s) : 0;
    }
    struct addrinfo want = {.ai_family = AF_INET, .ai_socktype = SOCK_STREAM}, *found = NULL;
    if (getaddrinfo(host, NULL, &want, &found) != 0) return 0;
    const char *s = inet_ntop(AF_INET, &((struct sockaddr_in *)(void *)found->ai_addr)->sin_addr, out, (size_t)cap);
    freeaddrinfo(found);
    return s ? (int32_t)strlen(s) : 0;
}

int32_t diri_udp_send(const char *host, int32_t port, const uint8_t *data, int32_t n) {
    if (!host || !host[0] || !data || n <= 0 || port <= 0 || port > 65535) return -2;
    struct in_addr v4;
    if (inet_pton(AF_INET, host, &v4) == 1) {
        SOCKET s = udp_socket(AF_INET);
        if (s == INVALID_SOCKET) return -2;
        BOOL on = TRUE;
        setsockopt(s, SOL_SOCKET, SO_BROADCAST, (const char *)&on, sizeof on);
        struct sockaddr_in to = {.sin_family = AF_INET, .sin_port = htons((u_short)port), .sin_addr = v4};
        int32_t r = sendto(s, (const char *)data, n, 0, (struct sockaddr *)&to, sizeof to) == n ? 0 : -2;
        closesocket(s);
        return r;
    }
    struct in6_addr v6;
    if (inet_pton(AF_INET6, host, &v6) == 1) {
        SOCKET s = udp_socket(AF_INET6);
        if (s == INVALID_SOCKET) return -2;
        struct sockaddr_in6 to = {.sin6_family = AF_INET6, .sin6_port = htons((u_short)port), .sin6_addr = v6};
        int32_t r = sendto(s, (const char *)data, n, 0, (struct sockaddr *)&to, sizeof to) == n ? 0 : -2;
        closesocket(s);
        return r;
    }
    char service[8];
    snprintf(service, sizeof service, "%d", port);
    struct addrinfo want = {.ai_family = AF_UNSPEC, .ai_socktype = SOCK_DGRAM}, *found = NULL;
    if (getaddrinfo(host, service, &want, &found) != 0) return -1;
    int32_t r = -2;
    SOCKET s4 = INVALID_SOCKET, s6 = INVALID_SOCKET;
    for (struct addrinfo *a = found; a; a = a->ai_next) { // every address: which one answers can't be known
        SOCKET s = INVALID_SOCKET;
        if (a->ai_family == AF_INET) {
            if (s4 == INVALID_SOCKET) {
                s4 = udp_socket(AF_INET);
                BOOL on = TRUE; // the address may be a network's broadcast address
                if (s4 != INVALID_SOCKET) setsockopt(s4, SOL_SOCKET, SO_BROADCAST, (const char *)&on, sizeof on);
            }
            s = s4;
        } else if (a->ai_family == AF_INET6) {
            if (s6 == INVALID_SOCKET) s6 = udp_socket(AF_INET6);
            s = s6;
        } else {
            s = udp_socket(a->ai_family);
        }
        if (s == INVALID_SOCKET) continue;
        if (sendto(s, (const char *)data, n, 0, a->ai_addr, (int)a->ai_addrlen) == n) r = 0;
        if (s != s4 && s != s6) closesocket(s);
    }
    if (s4 != INVALID_SOCKET) closesocket(s4);
    if (s6 != INVALID_SOCKET) closesocket(s6);
    freeaddrinfo(found);
    return r;
}

// Per-session process tree resource sampler stub on Windows (proc_resources.odin).
int32_t diri_proc_tree_sample(
    const int32_t *root_pids,
    int32_t count,
    uint64_t *out_rss_bytes,
    uint64_t *out_cpu_ns,
    int32_t *out_proc_count
) {
    (void)root_pids;
    if (count <= 0) return 0;
    for (int32_t i = 0; i < count; i++) {
        if (out_rss_bytes) out_rss_bytes[i] = 0;
        if (out_cpu_ns) out_cpu_ns[i] = 0;
        if (out_proc_count) out_proc_count[i] = 0;
    }
    return 0;
}

int32_t diri_tcp_probe(const char *host, int32_t port, int32_t timeout_ms) {
    if (!host || !host[0] || port <= 0 || port > 65535) return 0;
    if (timeout_ms <= 0) timeout_ms = 1000;
    char svc[16];
    snprintf(svc, sizeof svc, "%d", port);
    struct addrinfo hint = { .ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM };
    struct addrinfo *res = NULL;
    if (getaddrinfo(host, svc, &hint, &res) != 0 || !res) return 0;
    int32_t ok = 0;
    for (struct addrinfo *a = res; a && !ok; a = a->ai_next) {
        SOCKET s = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
        if (s == INVALID_SOCKET) continue;
        u_long nb = 1;
        ioctlsocket(s, FIONBIO, &nb);
        int rc = connect(s, a->ai_addr, (int)a->ai_addrlen);
        if (rc == 0) {
            ok = 1;
        } else if (WSAGetLastError() == WSAEWOULDBLOCK) {
            fd_set wfds, efds;
            FD_ZERO(&wfds); FD_ZERO(&efds);
            FD_SET(s, &wfds); FD_SET(s, &efds);
            struct timeval tv = { .tv_sec = timeout_ms / 1000, .tv_usec = (timeout_ms % 1000) * 1000 };
            if (select(0, NULL, &wfds, &efds, &tv) > 0 && FD_ISSET(s, &wfds)) {
                int so_err = 0;
                int slen = (int)sizeof(so_err);
                if (getsockopt(s, SOL_SOCKET, SO_ERROR, (char *)&so_err, &slen) == 0 && so_err == 0) ok = 1;
            }
        }
        closesocket(s);
    }
    freeaddrinfo(res);
    return ok;
}
