// The POSIX calls src/ makes, done with Win32 (sysport/posix/posix_windows.odin declares them).

#include "win_io.h"
#include "plat_thread.h"

#include <bcrypt.h>
#include <errno.h>
#include <io.h>
#include <mswsock.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <tlhelp32.h>
#include <userenv.h>


// ── Strings, errors ──────────────────────────────────────────────────────────

wchar_t *win_wide(const char *s) {
    if (!s) return NULL;
    int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
    wchar_t *w = malloc((size_t)(n > 0 ? n : 1) * 2);
    if (n > 0) MultiByteToWideChar(CP_UTF8, 0, s, -1, w, n); else w[0] = 0;
    return w;
}

wchar_t *win_wide_path(const char *s) {
    if (s && strcmp(s, "/dev/null") == 0) s = "NUL";
    wchar_t *w = win_wide(s);
    for (wchar_t *p = w; p && *p; p++) if (*p == '/') *p = '\\';
    return w;
}

char *win_utf8(const wchar_t *w, int32_t len) {
    int n = WideCharToMultiByte(CP_UTF8, 0, w, len, NULL, 0, NULL, NULL);
    char *s = malloc((size_t)(n > 0 ? n : 0) + 1);
    if (n > 0) WideCharToMultiByte(CP_UTF8, 0, w, len, s, n, NULL, NULL);
    s[n > 0 ? n : 0] = 0;
    return s;
}

int win_errno(DWORD e) {
    switch (e) {
    case ERROR_FILE_NOT_FOUND: case ERROR_PATH_NOT_FOUND: case ERROR_INVALID_NAME: case ERROR_BAD_PATHNAME: case ERROR_BAD_NETPATH: case ERROR_DIRECTORY: errno = ENOENT; break;
    case ERROR_ACCESS_DENIED: case ERROR_SHARING_VIOLATION: case ERROR_LOCK_VIOLATION: errno = EACCES; break;
    case ERROR_FILE_EXISTS: case ERROR_ALREADY_EXISTS: errno = EEXIST; break;
    case ERROR_DIR_NOT_EMPTY: errno = ENOTEMPTY; break;
    case ERROR_NOT_ENOUGH_MEMORY: case ERROR_OUTOFMEMORY: errno = ENOMEM; break;
    case ERROR_BROKEN_PIPE: case ERROR_NO_DATA: errno = EPIPE; break;
    case ERROR_INVALID_HANDLE: errno = EBADF; break;
    case ERROR_DISK_FULL: errno = ENOSPC; break;
    case WSAEWOULDBLOCK: case WSAETIMEDOUT: errno = EAGAIN; break;
    case WSAEINTR: errno = EINTR; break;
    case WSAECONNREFUSED: errno = ECONNREFUSED; break;
    case WSAECONNRESET: case WSAECONNABORTED: case WSAESHUTDOWN: errno = EPIPE; break;
    case WSAENOTSOCK: errno = EBADF; break;
    default: errno = EINVAL;
    }
    return -1;
}
static int file_fail(void) { return win_errno(GetLastError()); }
static int sock_fail(void) { return win_errno((DWORD)WSAGetLastError()); }
int dpx_last_error(void) { return errno; }

#ifdef DIRI_CRASH_TRACE // build_windows.ps1 -Trace
#include <dbghelp.h>
static LONG CALLBACK crash_trace(EXCEPTION_POINTERS *e) {
    DWORD code = e->ExceptionRecord->ExceptionCode;
    if (code != EXCEPTION_ACCESS_VIOLATION && code != EXCEPTION_STACK_OVERFLOW && code != EXCEPTION_ILLEGAL_INSTRUCTION) return EXCEPTION_CONTINUE_SEARCH;
    static LONG once;
    if (InterlockedExchange(&once, 1)) return EXCEPTION_CONTINUE_SEARCH;
    HMODULE m = LoadLibraryW(L"dbghelp.dll");
    HANDLE p = GetCurrentProcess();
    __typeof__(&SymInitialize) init = (void *)GetProcAddress(m, "SymInitialize");
    __typeof__(&SymFromAddr) from = (void *)GetProcAddress(m, "SymFromAddr");
    __typeof__(&SymGetLineFromAddr64) line = (void *)GetProcAddress(m, "SymGetLineFromAddr64");
    init(p, NULL, TRUE);
    fprintf(stderr, "exception 0x%08lx, %s %p\n", code, e->ExceptionRecord->NumberParameters > 1 && e->ExceptionRecord->ExceptionInformation[0] == 8 ? "running" : e->ExceptionRecord->ExceptionInformation[0] ? "writing" : "reading",
            e->ExceptionRecord->NumberParameters > 1 ? (void *)e->ExceptionRecord->ExceptionInformation[1] : NULL);
    CONTEXT c = *e->ContextRecord;
    if (!c.Rip) { c.Rip = *(DWORD64 *)c.Rsp; c.Rsp += 8; } // called a null function: start at the caller
    for (int i = 0; i < 40 && c.Rip; i++) {
        struct { SYMBOL_INFO s; char name[256]; } sym = {.s = {.SizeOfStruct = sizeof(SYMBOL_INFO), .MaxNameLen = 255}};
        DWORD64 off = 0;
        DWORD col = 0;
        IMAGEHLP_LINE64 l = {.SizeOfStruct = sizeof l};
        bool named = from(p, c.Rip, &off, &sym.s), at = line(p, c.Rip, &col, &l);
        fprintf(stderr, "  %p %s+0x%llx %s:%lu\n", (void *)c.Rip, named ? sym.s.Name : "?", off, at ? l.FileName : "?", at ? l.LineNumber : 0);
        DWORD64 base;
        PRUNTIME_FUNCTION f = RtlLookupFunctionEntry(c.Rip, &base, NULL);
        if (f) {
            void *data;
            DWORD64 frame;
            RtlVirtualUnwind(UNW_FLAG_NHANDLER, base, c.Rip, f, &c, &data, &frame, NULL);
        } else {
            c.Rip = *(DWORD64 *)c.Rsp;
            c.Rsp += 8;
        }
    }
    fflush(stderr);
    return EXCEPTION_CONTINUE_SEARCH;
}
__attribute__((constructor)) static void crash_trace_on(void) { AddVectoredExceptionHandler(1, crash_trace); }
#endif

// Before main: sockets, and a HOME the rest of the app can use as it does elsewhere.
__attribute__((constructor)) static void win_setup(void) {
    WSADATA d;
    WSAStartup(MAKEWORD(2, 2), &d);
    SetConsoleCtrlHandler(NULL, FALSE); // Ctrl+C ends a program in a terminal again: ignoring it is inherited, and a detached daemon starts that way
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOOPENFILEERRORBOX); // a missing disk is an error, not a dialog
    wchar_t w[1024];
    DWORD n = GetEnvironmentVariableW(L"HOME", w, 1024);
    if (!n || n >= 1024) n = GetEnvironmentVariableW(L"USERPROFILE", w, 1024);
    if (n && n < 1024) {
        for (wchar_t *p = w; *p; p++) if (*p == '\\') *p = '/';
        SetEnvironmentVariableW(L"HOME", w);
        _wputenv_s(L"HOME", w);
    }
    if (!GetEnvironmentVariableW(L"TMPDIR", w, 1024) && (n = GetTempPathW(1000, w)) > 0) { // as macOS spells it
        for (wchar_t *p = w; *p; p++) if (*p == '\\') *p = '/';
        SetEnvironmentVariableW(L"TMPDIR", w);
        _wputenv_s(L"TMPDIR", w);
    }
    // Where agents install themselves, ahead of PATH: an app started from the Start menu has the
    // PATH of the moment the person signed in.
    static wchar_t path[32768];
    ExpandEnvironmentStringsW(L"%USERPROFILE%\\.local\\bin;%APPDATA%\\npm;%USERPROFILE%\\.bun\\bin;%ProgramFiles%\\nodejs;", path, 1024);
    size_t at = wcslen(path);
    wchar_t first[1024];
    wcscpy(first, path);
    if (GetEnvironmentVariableW(L"PATH", path + at, (DWORD)(32768 - at)) && wcsncmp(path + at, first, at) != 0) {
        SetEnvironmentVariableW(L"PATH", path);
        _wputenv_s(L"PATH", path);
    }
}

// ── Descriptors ──────────────────────────────────────────────────────────────

bool fd_is_socket(int32_t fd) {
    int type, n = sizeof type;
    return fd > 0 && getsockopt(fd_sock(fd), SOL_SOCKET, SO_TYPE, (char *)&type, &n) == 0;
}

int32_t dpx_open(const char *path, int32_t flags, uint32_t mode) {
    enum { WR = 1, RDWR_ = 2, CREAT_ = 4, EXCL_ = 8, TRUNC_ = 16, APPEND_ = 32, NOFOLLOW_ = 256 };
    (void)mode; // the profile folder is the person's own
    wchar_t *w = win_wide_path(path);
    DWORD access = flags & APPEND_ ? FILE_APPEND_DATA | SYNCHRONIZE | FILE_READ_ATTRIBUTES : flags & WR ? GENERIC_WRITE : flags & RDWR_ ? GENERIC_READ | GENERIC_WRITE : GENERIC_READ;
    DWORD how = flags & CREAT_ ? (flags & EXCL_ ? CREATE_NEW : flags & TRUNC_ ? CREATE_ALWAYS : OPEN_ALWAYS) : flags & TRUNC_ ? TRUNCATE_EXISTING : OPEN_EXISTING;
    HANDLE h = CreateFileW(w, access, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, how,
                           FILE_ATTRIBUTE_NORMAL | (flags & NOFOLLOW_ ? FILE_FLAG_OPEN_REPARSE_POINT : 0), NULL);
    free(w);
    return h == INVALID_HANDLE_VALUE ? file_fail() : (int32_t)(intptr_t)h;
}

int32_t dpx_close(int32_t fd) {
    if (fd <= 0) { errno = EBADF; return -1; }
    if (fd_is_socket(fd)) return closesocket(fd_sock(fd)) == 0 ? 0 : sock_fail();
    return CloseHandle(fd_handle(fd)) ? 0 : file_fail();
}

int32_t win_dup_socket(int32_t fd) {
    WSAPROTOCOL_INFOW info;
    if (WSADuplicateSocketW(fd_sock(fd), GetCurrentProcessId(), &info) != 0) return sock_fail();
    SOCKET s = WSASocketW(FROM_PROTOCOL_INFO, FROM_PROTOCOL_INFO, FROM_PROTOCOL_INFO, &info, 0, WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
    return s == INVALID_SOCKET ? sock_fail() : (int32_t)s;
}

int32_t dpx_dup(int32_t fd) {
    if (fd_is_socket(fd)) return win_dup_socket(fd);
    HANDLE out;
    return DuplicateHandle(GetCurrentProcess(), fd_handle(fd), GetCurrentProcess(), &out, 0, FALSE, DUPLICATE_SAME_ACCESS) ? (int32_t)(intptr_t)out : file_fail();
}

int64_t dpx_recv(int32_t fd, void *buf, size_t n, int32_t flags) {
    int r = recv(fd_sock(fd), buf, (int)(n > 1 << 30 ? 1 << 30 : n), flags & 1 ? MSG_PEEK : 0);
    if (r >= 0) return r;
    int e = WSAGetLastError();
    return e == WSAECONNRESET || e == WSAECONNABORTED ? 0 : win_errno((DWORD)e); // the other end is gone
}

int64_t dpx_send(int32_t fd, const void *buf, size_t n, int32_t flags) {
    (void)flags;
    int r = send(fd_sock(fd), buf, (int)(n > 1 << 30 ? 1 << 30 : n), 0);
    return r >= 0 ? r : sock_fail();
}

int64_t dpx_read(int32_t fd, void *buf, size_t n) {
    if (fd_is_socket(fd)) return dpx_recv(fd, buf, n, 0);
    DWORD got = 0;
    if (ReadFile(fd_handle(fd), buf, (DWORD)(n > 1u << 30 ? 1u << 30 : n), &got, NULL)) return got;
    DWORD e = GetLastError();
    return e == ERROR_BROKEN_PIPE || e == ERROR_HANDLE_EOF ? 0 : win_errno(e);
}

int64_t dpx_write(int32_t fd, const void *buf, size_t n) {
    if (fd_is_socket(fd)) return dpx_send(fd, buf, n, 0);
    DWORD put = 0;
    return WriteFile(fd_handle(fd), buf, (DWORD)(n > 1u << 30 ? 1u << 30 : n), &put, NULL) ? (int64_t)put : file_fail();
}

int64_t dpx_pread(int32_t fd, void *buf, size_t n, int64_t off) {
    OVERLAPPED o = {0};
    o.Offset = (DWORD)off;
    o.OffsetHigh = (DWORD)((uint64_t)off >> 32);
    DWORD got = 0;
    if (ReadFile(fd_handle(fd), buf, (DWORD)n, &got, &o)) return got;
    return GetLastError() == ERROR_HANDLE_EOF ? 0 : file_fail();
}

int64_t dpx_lseek(int32_t fd, int64_t off, int32_t whence) {
    LARGE_INTEGER to = {.QuadPart = off}, at;
    return SetFilePointerEx(fd_handle(fd), to, &at, (DWORD)whence) ? at.QuadPart : file_fail();
}

int32_t dpx_fsync(int32_t fd) { return FlushFileBuffers(fd_handle(fd)) ? 0 : file_fail(); }

enum { NONBLOCK_BIT = 64 };
int32_t dpx_fcntl(int32_t fd, int32_t cmd, int32_t arg) {
    switch (cmd) {
    case 0: return dpx_dup(fd);
    case 1: case 2: { // a child inherits only what it is given
        DWORD f;
        if (cmd == 2 || fd_is_socket(fd)) return fd_is_socket(fd) || GetHandleInformation(fd_handle(fd), &f) ? (cmd == 1) : file_fail();
        return GetHandleInformation(fd_handle(fd), &f) ? 1 : file_fail();
    }
    case 3: return 0; // the mode can't be read back; callers only add to it
    case 4:
        if (fd_is_socket(fd)) { u_long on = (arg & NONBLOCK_BIT) != 0; return ioctlsocket(fd_sock(fd), FIONBIO, &on) == 0 ? 0 : sock_fail(); }
        return 0;
    }
    errno = EINVAL;
    return -1;
}

// ── Waiting ──────────────────────────────────────────────────────────────────

typedef struct { int32_t fd; int16_t events, revents; } PxPoll;
enum { P_IN = 1, P_PRI = 2, P_OUT = 4, P_ERR = 8, P_HUP = 16, P_NVAL = 32 };

int32_t dpx_poll(PxPoll *p, uint32_t n, int32_t timeout_ms) {
    WSAPOLLFD buf_small[64], *w = n <= 64 ? buf_small : malloc(n * sizeof *w);
    uint32_t at_small[64], *at = n <= 64 ? at_small : malloc(n * sizeof *at);
    uint32_t oth_small[64], *oth = n <= 64 ? oth_small : malloc(n * sizeof *oth);
    uint32_t socks = 0, others = 0;
    for (uint32_t i = 0; i < n; i++) {
        p[i].revents = 0;
        if (p[i].fd < 0) continue;
        if (!fd_is_socket(p[i].fd)) { oth[others++] = i; continue; }
        w[socks] = (WSAPOLLFD){.fd = fd_sock(p[i].fd), .events = (SHORT)((p[i].events & P_IN ? POLLRDNORM : 0) | (p[i].events & P_OUT ? POLLWRNORM : 0))};
        at[socks++] = i;
    }
    ULONGLONG end = GetTickCount64() + (ULONGLONG)(timeout_ms > 0 ? timeout_ms : 0);
    DWORD nap = 1;
    int32_t hits = 0;
    HANDLE timer = NULL; // naps of 1..12 ms that Sleep would round up to the 15.6 ms tick
    for (;;) {
        // Pipes and files (a command's output, proc_exec.odin) can't be waited on with sockets: look,
        // and look again after a little longer each time (no repeat fd_is_socket syscalls per loop).
        for (uint32_t k = 0; k < others; k++) {
            uint32_t i = oth[k];
            DWORD avail = 0;
            DWORD type = GetFileType(fd_handle(p[i].fd));
            if (type == FILE_TYPE_UNKNOWN && GetLastError() != NO_ERROR) p[i].revents = P_NVAL;
            else if (type != FILE_TYPE_PIPE) p[i].revents = p[i].events & (P_IN | P_OUT);
            else if (p[i].events & P_OUT) p[i].revents = P_OUT;
            else if (!PeekNamedPipe(fd_handle(p[i].fd), NULL, 0, NULL, &avail, NULL)) p[i].revents = P_HUP;
            else if (avail) p[i].revents = P_IN;
            if (p[i].revents) hits++;
        }
        int wait = hits ? 0 : timeout_ms;
        if (others && !hits) {
            ULONGLONG now = GetTickCount64();
            DWORD left = timeout_ms < 0 ? INFINITE : now >= end ? 0 : (DWORD)(end - now);
            wait = (int)(nap < left ? nap : left);
            if (nap < 12) nap += 1;
        }
        if (socks) {
            int r = WSAPoll(w, socks, wait);
            if (r < 0) { hits = sock_fail(); break; }
            if (r > 0) for (uint32_t k = 0; k < socks; k++) {
                SHORT v = w[k].revents;
                int16_t o = (int16_t)((v & (POLLRDNORM | POLLRDBAND) ? P_IN : 0) | (v & POLLWRNORM ? P_OUT : 0) | (v & POLLERR ? P_ERR : 0) | (v & POLLHUP ? P_HUP : 0) | (v & POLLNVAL ? P_NVAL : 0));
                p[at[k]].revents = o;
                if (o) hits++;
            }
        } else if (!hits) {
            if (wait > 0 && !timer) timer = CreateWaitableTimerExW(NULL, NULL, 0x00000002 /* CREATE_WAITABLE_TIMER_HIGH_RESOLUTION */, TIMER_ALL_ACCESS);
            LARGE_INTEGER due = {.QuadPart = -(LONGLONG)wait * 10000};
            if (wait > 0 && timer && SetWaitableTimerEx(timer, &due, 0, NULL, NULL, NULL, 0)) WaitForSingleObject(timer, INFINITE);
            else Sleep(wait < 0 ? INFINITE : (DWORD)wait);
        }
        if (hits || !others || (timeout_ms >= 0 && GetTickCount64() >= end)) break;
    }
    if (timer) CloseHandle(timer);
    if (w != buf_small) free(w);
    if (at != at_small) free(at);
    if (oth != oth_small) free(oth);
    return hits;
}

// ── Sockets ──────────────────────────────────────────────────────────────────

static void no_inherit(SOCKET s) { SetHandleInformation((HANDLE)s, HANDLE_FLAG_INHERIT, 0); }

int32_t dpx_socket(int32_t family, int32_t type, int32_t protocol) {
    SOCKET s = socket(family, type, family == AF_UNIX ? 0 : protocol);
    if (s == INVALID_SOCKET) return sock_fail();
    no_inherit(s);
    return (int32_t)s;
}

// Windows has no socketpair: a connection to ourselves, checked to be ours.
static bool tcp_pair(SOCKET out[2]) {
    SOCKET l = socket(AF_INET, SOCK_STREAM, 0), a = INVALID_SOCKET, b = INVALID_SOCKET;
    struct sockaddr_in at = {.sin_family = AF_INET}, us, them;
    at.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    int n = sizeof at;
    bool ok = l != INVALID_SOCKET && bind(l, (struct sockaddr *)&at, sizeof at) == 0 && getsockname(l, (struct sockaddr *)&at, &n) == 0 && listen(l, 4) == 0;
    if (ok) {
        a = socket(AF_INET, SOCK_STREAM, 0);
        ok = a != INVALID_SOCKET && connect(a, (struct sockaddr *)&at, sizeof at) == 0;
        n = sizeof us;
        ok = ok && getsockname(a, (struct sockaddr *)&us, &n) == 0;
        for (int tries = 0; ok && tries < 8; tries++) {
            n = sizeof them;
            b = accept(l, (struct sockaddr *)&them, &n);
            if (b == INVALID_SOCKET) { ok = false; break; }
            if (them.sin_port == us.sin_port && them.sin_addr.s_addr == us.sin_addr.s_addr) break;
            closesocket(b); // somebody else's connection
            b = INVALID_SOCKET;
        }
        ok = ok && b != INVALID_SOCKET;
    }
    if (l != INVALID_SOCKET) closesocket(l);
    if (!ok) { if (a != INVALID_SOCKET) closesocket(a); if (b != INVALID_SOCKET) closesocket(b); return false; }
    BOOL on = TRUE;
    for (int i = 0; i < 2; i++) { SOCKET s = i ? b : a; setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (char *)&on, sizeof on); no_inherit(s); out[i] = s; }
    return true;
}

int32_t dpx_socketpair(int32_t family, int32_t type, int32_t protocol, int32_t out[2]) {
    (void)family; (void)type; (void)protocol;
    SOCKET s[2];
    if (!tcp_pair(s)) return sock_fail();
    out[0] = (int32_t)s[0];
    out[1] = (int32_t)s[1];
    return 0;
}

int32_t dpx_pipe(int32_t out[2]) { // [0] reads, [1] writes; sockets, so both can be polled
    return dpx_socketpair(0, 0, 0, out);
}

bool win_pair(int32_t out[2]) {
    if (dpx_socketpair(0, 0, 0, out) != 0) return false;
    u_long on = 1;
    ioctlsocket(fd_sock(out[0]), FIONBIO, &on);
    ioctlsocket(fd_sock(out[1]), FIONBIO, &on);
    return true;
}

int32_t dpx_connect(int32_t fd, const struct sockaddr *a, int32_t n) { return connect(fd_sock(fd), a, n) == 0 ? 0 : sock_fail(); }
int32_t dpx_accept(int32_t fd, struct sockaddr *a, int32_t *n) {
    SOCKET s = accept(fd_sock(fd), a, n);
    if (s == INVALID_SOCKET) return sock_fail();
    no_inherit(s);
    return (int32_t)s;
}
int32_t dpx_listen(int32_t fd, int32_t backlog) { return listen(fd_sock(fd), backlog) == 0 ? 0 : sock_fail(); }
int32_t dpx_shutdown(int32_t fd, int32_t how) { return shutdown(fd_sock(fd), how) == 0 ? 0 : sock_fail(); }
int32_t dpx_setsockopt(int32_t fd, int32_t level, int32_t name, const void *v, int32_t n) { return setsockopt(fd_sock(fd), level, name, v, n) == 0 ? 0 : sock_fail(); }
int32_t dpx_setsockopt_c(int32_t fd, int32_t level, int32_t name, const void *v, uint32_t n) { return dpx_setsockopt(fd, level, name, v, (int32_t)n); }
int32_t dpx_getsockopt(int32_t fd, int32_t level, int32_t name, void *v, int32_t *n) { return getsockopt(fd_sock(fd), level, name, v, n) == 0 ? 0 : sock_fail(); }

// ── Files by name ────────────────────────────────────────────────────────────

enum { M_FIFO = 1 << 12, M_CHR = 1 << 13, M_DIR = 1 << 14, M_REG = 1 << 15, M_LNK = 1 << 16 };
typedef struct { int64_t sec, nsec; } PxTime;
typedef struct { uint32_t mode, uid; uint64_t ino; int64_t size; PxTime atim, mtim, ctim; } PxStat;

static PxTime px_time(FILETIME f) {
    int64_t t = (int64_t)(((uint64_t)f.dwHighDateTime << 32) | f.dwLowDateTime) - 116444736000000000LL;
    return (PxTime){t / 10000000, t % 10000000 * 100};
}

static bool ends_exe(const wchar_t *w) {
    const wchar_t *dot = wcsrchr(w, L'.');
    return dot && (_wcsicmp(dot, L".exe") == 0 || _wcsicmp(dot, L".cmd") == 0 || _wcsicmp(dot, L".bat") == 0 || _wcsicmp(dot, L".com") == 0 || _wcsicmp(dot, L".ps1") == 0);
}

static int32_t px_stat(const char *path, PxStat *st, bool follow) {
    wchar_t *w = win_wide_path(path);
    HANDLE h = CreateFileW(w, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | (follow ? 0 : FILE_FLAG_OPEN_REPARSE_POINT), NULL);
    BY_HANDLE_FILE_INFORMATION i;
    if (h == INVALID_HANDLE_VALUE || !GetFileInformationByHandle(h, &i)) {
        int r = file_fail();
        if (h != INVALID_HANDLE_VALUE) CloseHandle(h);
        free(w);
        return r;
    }
    bool link = false;
    if (i.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) {
        FILE_ATTRIBUTE_TAG_INFO tag;
        link = GetFileInformationByHandleEx(h, FileAttributeTagInfo, &tag, sizeof tag) && (tag.ReparseTag == IO_REPARSE_TAG_SYMLINK || tag.ReparseTag == IO_REPARSE_TAG_MOUNT_POINT);
    }
    CloseHandle(h);
    bool dir = (i.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
    memset(st, 0, sizeof *st);
    st->mode = (link ? M_LNK : dir ? M_DIR : M_REG) | (i.dwFileAttributes & FILE_ATTRIBUTE_READONLY ? 0400 : 0600) | (dir || ends_exe(w) ? 0100 : 0);
    st->ino = ((uint64_t)i.nFileIndexHigh << 32) | i.nFileIndexLow;
    st->size = (int64_t)(((uint64_t)i.nFileSizeHigh << 32) | i.nFileSizeLow);
    st->atim = px_time(i.ftLastAccessTime);
    st->mtim = px_time(i.ftLastWriteTime);
    st->ctim = px_time(i.ftLastWriteTime);
    free(w);
    return 0;
}
int32_t dpx_stat(const char *path, PxStat *st) { return px_stat(path, st, true); }
int32_t dpx_lstat(const char *path, PxStat *st) { return px_stat(path, st, false); }

int32_t dpx_access(const char *path, int32_t how) { // 1: can run
    wchar_t *w = win_wide_path(path);
    DWORD a = GetFileAttributesW(w);
    int32_t r = a == INVALID_FILE_ATTRIBUTES ? file_fail() : 0;
    if (r == 0 && (how & 1) && !(a & FILE_ATTRIBUTE_DIRECTORY) && !ends_exe(w)) { errno = EACCES; r = -1; }
    free(w);
    return r;
}

int32_t dpx_chmod(const char *path, uint32_t mode) { (void)mode; return dpx_access(path, 0); }

int32_t dpx_mkdir(const char *path, uint32_t mode) {
    (void)mode;
    wchar_t *w = win_wide_path(path);
    int32_t r = CreateDirectoryW(w, NULL) ? 0 : file_fail();
    free(w);
    return r;
}
int32_t dpx_rmdir(const char *path) {
    wchar_t *w = win_wide_path(path);
    int32_t r = RemoveDirectoryW(w) ? 0 : file_fail();
    free(w);
    return r;
}
int32_t dpx_unlink(const char *path) {
    wchar_t *w = win_wide_path(path);
    int32_t r = DeleteFileW(w) ? 0 : file_fail();
    if (r != 0 && errno == EACCES) { // read-only files can be removed elsewhere
        DWORD a = GetFileAttributesW(w);
        if (a != INVALID_FILE_ATTRIBUTES && (a & FILE_ATTRIBUTE_READONLY) && SetFileAttributesW(w, a & ~(DWORD)FILE_ATTRIBUTE_READONLY) && DeleteFileW(w)) r = 0;
    }
    free(w);
    return r;
}
int32_t dpx_rename(const char *from, const char *to) {
    wchar_t *a = win_wide_path(from), *b = win_wide_path(to);
    int32_t r = -1;
    for (int i = 0; i < 40; i++) { // a virus scanner or an indexer holds a new file for a moment
        if (MoveFileExW(a, b, MOVEFILE_REPLACE_EXISTING | MOVEFILE_COPY_ALLOWED)) { r = 0; break; }
        DWORD e = GetLastError();
        win_errno(e);
        if (e != ERROR_ACCESS_DENIED && e != ERROR_SHARING_VIOLATION) break;
        Sleep(i < 10 ? 2 : 25);
    }
    free(a);
    free(b);
    return r;
}

char *dpx_realpath(const char *path, char *out) {
    wchar_t *w = win_wide_path(path), full[4096];
    HANDLE h = CreateFileW(w, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
    free(w);
    if (h == INVALID_HANDLE_VALUE) { file_fail(); return NULL; }
    DWORD n = GetFinalPathNameByHandleW(h, full, 4096, FILE_NAME_NORMALIZED);
    CloseHandle(h);
    if (!n || n >= 4096) { errno = ENOENT; return NULL; }
    wchar_t *p = full;
    if (wcsncmp(p, L"\\\\?\\UNC\\", 8) == 0) { p += 6; p[0] = '\\'; } else if (wcsncmp(p, L"\\\\?\\", 4) == 0) p += 4;
    for (wchar_t *q = p; *q; q++) if (*q == '\\') *q = '/';
    char *s = win_utf8(p, -1);
    if (!out) return s;
    strcpy(out, s);
    free(s);
    return out;
}

typedef struct { uint8_t type; char name[1023]; } PxDirent;
typedef struct { HANDLE h; WIN32_FIND_DATAW d; bool first; PxDirent e; } PxDir;

PxDir *dpx_opendir(const char *path) {
    size_t n = strlen(path);
    char *glob = malloc(n + 3);
    memcpy(glob, path, n);
    strcpy(glob + n, "/*");
    wchar_t *w = win_wide_path(glob);
    PxDir *d = calloc(1, sizeof *d);
    d->h = FindFirstFileExW(w, FindExInfoBasic, &d->d, FindExSearchNameMatch, NULL, FIND_FIRST_EX_LARGE_FETCH);
    d->first = true;
    free(w);
    free(glob);
    if (d->h == INVALID_HANDLE_VALUE) { file_fail(); free(d); return NULL; }
    return d;
}
PxDirent *dpx_readdir(PxDir *d) {
    if (!d->first && !FindNextFileW(d->h, &d->d)) return NULL;
    d->first = false;
    DWORD a = d->d.dwFileAttributes;
    d->e.type = (a & FILE_ATTRIBUTE_REPARSE_POINT) && (d->d.dwReserved0 == IO_REPARSE_TAG_SYMLINK || d->d.dwReserved0 == IO_REPARSE_TAG_MOUNT_POINT) ? 10 : a & FILE_ATTRIBUTE_DIRECTORY ? 4 : 8;
    if (!WideCharToMultiByte(CP_UTF8, 0, d->d.cFileName, -1, d->e.name, sizeof d->e.name, NULL, NULL)) d->e.name[0] = 0;
    return &d->e;
}
int32_t dpx_closedir(PxDir *d) { FindClose(d->h); free(d); return 0; }

void *dpx_popen(const char *cmd, const char *mode) { return _popen(cmd, mode); }
int32_t dpx_pclose(void *f) { return _pclose(f); }
size_t dpx_fread(void *buf, size_t size, size_t n, void *f) { return fread(buf, size, n, f); }

// ── Carrying a child's pipes to sockets ──────────────────────────────────────

typedef struct { HANDLE pipe; int32_t sock; } Carry;

static PLAT_THREAD_FN carry_out(void *arg) {
    Carry c = *(Carry *)arg;
    free(arg);
    char buf[16384];
    DWORD n;
    bool open = true;
    while (ReadFile(c.pipe, buf, sizeof buf, &n, NULL) && n > 0) { // a reader that left doesn't stop the program
        for (DWORD at = 0; open && at < n;) {
            int r = send(fd_sock(c.sock), buf + at, (int)(n - at), 0);
            if (r <= 0) open = false; else at += (DWORD)r;
        }
    }
    shutdown(fd_sock(c.sock), SD_SEND);
    closesocket(fd_sock(c.sock));
    CloseHandle(c.pipe);
    return PLAT_THREAD_END;
}

static PLAT_THREAD_FN carry_in(void *arg) {
    Carry c = *(Carry *)arg;
    free(arg);
    char buf[16384];
    for (;;) {
        int r = recv(fd_sock(c.sock), buf, sizeof buf, 0);
        if (r <= 0) break;
        DWORD put;
        bool ok = true;
        for (DWORD at = 0; ok && at < (DWORD)r; at += put) ok = WriteFile(c.pipe, buf + at, (DWORD)r - at, &put, NULL);
        if (!ok) break;
    }
    closesocket(fd_sock(c.sock));
    CloseHandle(c.pipe);
    return PLAT_THREAD_END;
}

static bool carry(LPTHREAD_START_ROUTINE fn, HANDLE pipe, int32_t sock) {
    u_long off = 0;
    ioctlsocket(fd_sock(sock), FIONBIO, &off);
    Carry *c = malloc(sizeof *c);
    *c = (Carry){pipe, sock};
    HANDLE h = CreateThread(NULL, 64 << 10, fn, c, STACK_SIZE_PARAM_IS_A_RESERVATION, NULL);
    if (!h) { free(c); closesocket(fd_sock(sock)); CloseHandle(pipe); return false; }
    CloseHandle(h);
    return true;
}
bool win_carry_out(HANDLE pipe, int32_t sock) { return carry(carry_out, pipe, sock); }
bool win_carry_in(int32_t sock, HANDLE pipe) { return carry(carry_in, pipe, sock); }

// ── Processes ────────────────────────────────────────────────────────────────

typedef struct { wchar_t *p; size_t n, cap; } WStr;
static void ws_put(WStr *s, wchar_t c) {
    if (s->n + 1 >= s->cap) { s->cap = s->cap ? s->cap * 2 : 256; s->p = realloc(s->p, s->cap * 2); }
    s->p[s->n++] = c;
    s->p[s->n] = 0;
}
static void ws_puts(WStr *s, const wchar_t *t) { while (*t) ws_put(s, *t++); }

// One argument, as CommandLineToArgvW and the C runtime read it back.
static void ws_arg(WStr *s, const wchar_t *a) {
    if (s->n) ws_put(s, ' ');
    if (*a && !wcspbrk(a, L" \t\n\v\"")) { ws_puts(s, a); return; }
    ws_put(s, '"');
    for (;; a++) {
        size_t slashes = 0;
        while (*a == '\\') { a++; slashes++; }
        if (!*a) { while (slashes--) { ws_put(s, '\\'); ws_put(s, '\\'); } break; }
        if (*a == '"') { while (slashes--) { ws_put(s, '\\'); ws_put(s, '\\'); } ws_put(s, '\\'); }
        else while (slashes--) ws_put(s, '\\');
        ws_put(s, *a);
    }
    ws_put(s, '"');
}

// The same for a .cmd file, which cmd.exe reads first: nothing in it may end the quotes or name a variable.
static void ws_batch_arg(WStr *s, const wchar_t *a) {
    if (s->n) ws_put(s, ' ');
    ws_put(s, '"');
    for (; *a; a++) {
        size_t slashes = 0;
        while (*a == '\\') { ws_put(s, '\\'); a++; slashes++; }
        if (!*a) { while (slashes--) ws_put(s, '\\'); break; }
        if (*a == '"') { while (slashes--) ws_put(s, '\\'); ws_put(s, '"'); }
        if (*a == '%') ws_puts(s, L"%%cd:~,%");
        else ws_put(s, *a == '\r' || *a == '\n' ? ' ' : *a); // a batch line can't hold a line break
    }
    ws_put(s, '"');
}

static bool is_file(const wchar_t *w) { DWORD a = GetFileAttributesW(w); return a != INVALID_FILE_ATTRIBUTES && !(a & FILE_ATTRIBUTE_DIRECTORY); }

static bool try_exts(const wchar_t *base, wchar_t *out) {
    static const wchar_t *const exts[] = {L".exe", L".com", L".cmd", L".bat"};
    const wchar_t *slash = wcsrchr(base, '\\'), *dot = wcsrchr(slash ? slash : base, '.');
    if (dot && ends_exe(base) && is_file(base)) { wcscpy(out, base); return true; }
    for (int i = 0; i < 4; i++) {
        if (wcslen(base) + 5 >= 4096) return false;
        swprintf(out, 4096, L"%ls%ls", base, exts[i]);
        if (is_file(out)) return true;
    }
    return false;
}

static const wchar_t *env_find(const wchar_t *const *env, const wchar_t *name) {
    size_t n = wcslen(name);
    for (; env && *env; env++) if (_wcsnicmp(*env, name, n) == 0 && (*env)[n] == '=') return *env + n + 1;
    return NULL;
}

static bool find_program(const wchar_t *name, const wchar_t *path, wchar_t *out) {
    if (wcschr(name, '\\') || wcschr(name, ':')) return try_exts(name, out);
    for (const wchar_t *p = path ? path : L""; *p;) {
        const wchar_t *end = wcschr(p, ';');
        size_t n = end ? (size_t)(end - p) : wcslen(p);
        wchar_t full[4096];
        if (n && n + wcslen(name) + 6 < 4096) {
            swprintf(full, 4096, L"%.*ls\\%ls", (int)n, p, name);
            if (try_exts(full, out)) return true;
        }
        if (!end) break;
        p = end + 1;
    }
    return false;
}

// npm installs `claude.cmd`, which only starts node with a script beside it. Starting node itself
// keeps cmd.exe, and its rules about arguments, out of the way.
static bool npm_shim(const wchar_t *cmd, wchar_t *script) {
    HANDLE h = CreateFileW(cmd, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
    if (h == INVALID_HANDLE_VALUE) return false;
    char text[4096];
    DWORD n = 0;
    ReadFile(h, text, sizeof text - 1, &n, NULL);
    CloseHandle(h);
    text[n] = 0;
    char *at = strstr(text, "\"%dp0%\\node_modules\\");
    if (!at) at = strstr(text, "\"%~dp0\\node_modules\\");
    if (!at) return false;
    char *rel = strstr(at, "node_modules"), *end = strchr(rel, '"');
    if (!end || end - rel < 4 || (strncmp(end - 3, ".js", 3) != 0 && strncmp(end - 4, ".mjs", 4) != 0 && strncmp(end - 4, ".cjs", 4) != 0)) return false;
    *end = 0;
    wchar_t *wrel = win_wide(rel);
    const wchar_t *slash = wcsrchr(cmd, '\\');
    swprintf(script, 4096, L"%.*ls%ls", slash ? (int)(slash + 1 - cmd) : 0, cmd, wrel);
    free(wrel);
    return is_file(script);
}

typedef struct { int32_t pid; HANDLE proc, job; } Child;
static Child g_children[512];
static int32_t g_child_n;
static plat_mutex g_child_mu = PLAT_MUTEX_INIT;

static int env_order(const void *a, const void *b) {
    const wchar_t *x = *(const wchar_t *const *)a, *y = *(const wchar_t *const *)b;
    const wchar_t *ex = wcschr(x + 1, '='), *ey = wcschr(y + 1, '=');
    return CompareStringOrdinal(x, ex ? (int)(ex - x) : -1, y, ey ? (int)(ey - y) : -1, TRUE) - CSTR_EQUAL;
}

static void env_set(wchar_t ***env, size_t *n, size_t *cap, wchar_t *entry, bool remove) { // takes entry
    wchar_t *eq = wcschr(entry + 1, '=');
    size_t len = eq ? (size_t)(eq - entry) : wcslen(entry);
    size_t k = 0;
    for (size_t i = 0; i < *n; i++) {
        if (_wcsnicmp((*env)[i], entry, len) == 0 && (*env)[i][len] == '=') free((*env)[i]);
        else (*env)[k++] = (*env)[i];
    }
    *n = k;
    if (remove) { free(entry); return; }
    if (*n + 2 > *cap) {
        size_t nc = *cap ? *cap * 2 : 128;
        while (nc < *n + 2) nc *= 2;
        *env = realloc(*env, nc * sizeof **env);
        *cap = nc;
    }
    (*env)[(*n)++] = entry;
}

int32_t win_start(const WinStart *s) {
    // The environment: ours or the one given, then `env NAME=VALUE ... program`, which the callers
    // use to add to it, is done here.
    size_t env_cap = 128, env_n = 0;
    wchar_t **env = malloc(env_cap * sizeof *env);
    env[0] = NULL;
    if (s->env) {
        for (const char *const *e = s->env; *e; e++) if (strchr(*e, '=')) env_set(&env, &env_n, &env_cap, win_wide(*e), false);
    } else {
        wchar_t *block = GetEnvironmentStringsW();
        for (wchar_t *p = block; *p; p += wcslen(p) + 1) {
            if (env_n + 2 > env_cap) {
                env_cap *= 2;
                env = realloc(env, env_cap * sizeof *env);
            }
            env[env_n++] = _wcsdup(p);
        }
        FreeEnvironmentStringsW(block);
    }
    const char *const *argv = s->argv;
    const char *prog = s->path ? s->path : argv[0];
    if (strcmp(prog, "/usr/bin/env") == 0 || strcmp(prog, "env") == 0) {
        for (argv++; *argv; argv++) {
            if (strcmp(*argv, "-u") == 0 && argv[1]) env_set(&env, &env_n, &env_cap, win_wide(*++argv), true);
            else if (strcmp(*argv, "-i") == 0) { while (env_n) free(env[--env_n]); }
            else if (strcmp(*argv, "--") == 0) { argv++; break; }
            else if (strchr(*argv, '=')) env_set(&env, &env_n, &env_cap, win_wide(*argv), false);
            else break;
        }
        prog = *argv;
    }
    if (s->env_default) {
        for (const char *const *e = s->env_default; *e; e++) {
            wchar_t *w = win_wide(*e), *eq = wcschr(w + 1, '=');
            env[env_n] = NULL;
            if (eq) { *eq = 0; bool have = env_find((const wchar_t *const *)env, w) != NULL; *eq = '=';
                      if (!have) { env_set(&env, &env_n, &env_cap, w, false); continue; } }
            free(w);
        }
    }
    env[env_n] = NULL;
    int32_t pid = -1;
    wchar_t exe[4096], script[4096];
    wchar_t *wprog = prog ? win_wide_path(prog) : NULL;
    const wchar_t *path = env_find((const wchar_t *const *)env, L"PATH");
    if (!wprog || !find_program(wprog, path, exe)) { errno = ENOENT; goto done; }

    WStr line = {0};
    const wchar_t *dot = wcsrchr(exe, '.');
    if (dot && (_wcsicmp(dot, L".cmd") == 0 || _wcsicmp(dot, L".bat") == 0)) {
        wchar_t node[4096];
        if (npm_shim(exe, script) && find_program(L"node", path, node)) {
            wcscpy(exe, node);
            ws_arg(&line, node);
            ws_arg(&line, script);
            for (const char *const *a = argv + 1; *a; a++) { wchar_t *w = win_wide(*a); ws_arg(&line, w); free(w); }
        } else {
            WStr in = {0};
            ws_batch_arg(&in, exe);
            for (const char *const *a = argv + 1; *a; a++) { wchar_t *w = win_wide(*a); ws_batch_arg(&in, w); free(w); }
            wchar_t sys[MAX_PATH];
            GetSystemDirectoryW(sys, MAX_PATH);
            swprintf(exe, 4096, L"%ls\\cmd.exe", sys);
            ws_arg(&line, exe);
            ws_puts(&line, L" /e:ON /v:OFF /d /s /c \"");
            ws_puts(&line, in.p);
            ws_put(&line, '"');
            free(in.p);
        }
    } else {
        ws_arg(&line, exe);
        for (const char *const *a = argv + 1; *a; a++) { wchar_t *w = win_wide(*a); ws_arg(&line, w); free(w); }
    }

    qsort(env, env_n, sizeof *env, env_order);
    WStr block = {0};
    for (size_t i = 0; i < env_n; i++) { ws_puts(&block, env[i]); ws_put(&block, 0); }
    ws_put(&block, 0);

    HANDLE given[3];
    DWORD given_n = 0;
    HANDLE std[3] = {s->in, s->out, s->err};
    for (int i = 0; i < 3; i++) {
        bool seen = !std[i];
        for (DWORD k = 0; k < given_n; k++) seen |= given[k] == std[i];
        if (!seen) given[given_n++] = std[i];
    }
    STARTUPINFOEXW si = {.StartupInfo = {.cb = sizeof si}};
    SIZE_T size = 0;
    InitializeProcThreadAttributeList(NULL, 1, 0, &size);
    si.lpAttributeList = malloc(size);
    InitializeProcThreadAttributeList(si.lpAttributeList, 1, 0, &size);
    DWORD flags = EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT | CREATE_SUSPENDED;
    if (s->pty) {
        UpdateProcThreadAttribute(si.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, s->pty, sizeof(void *), NULL, NULL);
        si.StartupInfo.dwFlags = STARTF_USESTDHANDLES; // or it inherits ours when we have them
    } else {
        if (given_n) UpdateProcThreadAttribute(si.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, given, given_n * sizeof given[0], NULL, NULL);
        si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        si.StartupInfo.hStdInput = s->in;
        si.StartupInfo.hStdOutput = s->out;
        si.StartupInfo.hStdError = s->err;
        // A detached process (the daemon) leaves our job when it may, so it outlives a terminal or IDE
        // that started the app in a kill-on-close job; CreateProcess refuses where it may not.
        flags |= s->detached ? DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP | CREATE_BREAKAWAY_FROM_JOB : CREATE_NO_WINDOW;
    }
    PROCESS_INFORMATION pi = {0};
    wchar_t *cwd = s->cwd && s->cwd[0] ? win_wide_path(s->cwd) : NULL;
    bool ok = CreateProcessW(exe, line.p, NULL, NULL, !s->pty && given_n, flags, block.p, cwd, &si.StartupInfo, &pi);
    if (!ok && s->detached && !s->must_leave_job) ok = CreateProcessW(exe, line.p, NULL, NULL, given_n > 0, flags & ~(DWORD)CREATE_BREAKAWAY_FROM_JOB, block.p, cwd, &si.StartupInfo, &pi);
    if (!ok) file_fail();
    free(cwd);
    DeleteProcThreadAttributeList(si.lpAttributeList);
    free(si.lpAttributeList);
    free(block.p);
    free(line.p);
    if (!ok) goto done;
    pid = (int32_t)pi.dwProcessId;
    if (s->own) {
        HANDLE job = CreateJobObjectW(NULL, NULL);
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION lim = {0};
        lim.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (job) { SetInformationJobObject(job, JobObjectExtendedLimitInformation, &lim, sizeof lim); AssignProcessToJobObject(job, pi.hProcess); }
        plat_lock(&g_child_mu);
        int32_t at = -1;
        for (int32_t i = 0; i < g_child_n; i++) if (!g_children[i].pid) { at = i; break; }
        if (at < 0 && g_child_n < (int32_t)(sizeof g_children / sizeof g_children[0])) at = g_child_n++;
        if (at >= 0) g_children[at] = (Child){pid, pi.hProcess, job};
        plat_unlock(&g_child_mu);
        if (at < 0) { TerminateProcess(pi.hProcess, 1); CloseHandle(pi.hProcess); if (job) CloseHandle(job); CloseHandle(pi.hThread); errno = EAGAIN; pid = -1; goto done; }
    } else CloseHandle(pi.hProcess);
    ResumeThread(pi.hThread);
    CloseHandle(pi.hThread);
done:
    free(wprog);
    for (size_t i = 0; i < env_n; i++) free(env[i]);
    free(env);
    return pid;
}

static Child *child_at(int32_t pid) {
    for (int32_t i = 0; i < g_child_n; i++) if (g_children[i].pid == pid) return &g_children[i];
    return NULL;
}

HANDLE win_proc_handle(int32_t pid) {
    HANDLE out = NULL;
    plat_lock(&g_child_mu);
    Child *c = child_at(pid);
    if (c) DuplicateHandle(GetCurrentProcess(), c->proc, GetCurrentProcess(), &out, 0, FALSE, DUPLICATE_SAME_ACCESS);
    plat_unlock(&g_child_mu);
    return out;
}

int32_t win_proc_wait(int32_t pid, int32_t wait_ms, int32_t *code) {
    HANDLE h = win_proc_handle(pid);
    if (!h) { errno = ECHILD; return -1; }
    DWORD r = WaitForSingleObject(h, wait_ms < 0 ? INFINITE : (DWORD)wait_ms), c = 1;
    if (r == WAIT_OBJECT_0) GetExitCodeProcess(h, &c);
    CloseHandle(h);
    if (r != WAIT_OBJECT_0) return 0;
    if (code) *code = (int32_t)c;
    plat_lock(&g_child_mu);
    Child *k = child_at(pid);
    if (k) {
        if (k->job) { // a server it left running goes on, as it does elsewhere
            JOBOBJECT_EXTENDED_LIMIT_INFORMATION lim = {0};
            SetInformationJobObject(k->job, JobObjectExtendedLimitInformation, &lim, sizeof lim);
            CloseHandle(k->job);
        }
        CloseHandle(k->proc);
        *k = (Child){0};
    }
    plat_unlock(&g_child_mu);
    return 1;
}

bool win_proc_kill_tree(int32_t pid) {
    plat_lock(&g_child_mu);
    Child *c = child_at(pid);
    bool ok = c && (c->job ? TerminateJobObject(c->job, 143) : TerminateProcess(c->proc, 143));
    plat_unlock(&g_child_mu);
    return ok;
}

int32_t dpx_waitpid(int32_t pid, int32_t *status, int32_t flags) {
    int32_t code = 0, r = win_proc_wait(pid, flags & 1 ? 0 : -1, &code);
    if (r == 1 && status) *status = (code & 0xff) << 8;
    return r == 1 ? pid : r;
}

int32_t dpx_getpid(void) { return (int32_t)GetCurrentProcessId(); }
int32_t dpx_getppid(void) {
    static int32_t parent;
    if (parent) return parent;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    PROCESSENTRY32W e = {.dwSize = sizeof e};
    for (BOOL ok = Process32FirstW(snap, &e); ok; ok = Process32NextW(snap, &e)) if (e.th32ProcessID == GetCurrentProcessId()) { parent = (int32_t)e.th32ParentProcessID; break; }
    CloseHandle(snap);
    return parent;
}
uint32_t dpx_getuid(void) { return 0; }

typedef struct { const char *name, *dir, *shell; } PxPasswd;
PxPasswd *dpx_getpwuid(uint32_t uid) {
    (void)uid;
    static PxPasswd pw;
    static char dir[1024];
    if (!pw.dir) {
        HANDLE t;
        wchar_t w[1024];
        DWORD n = 1024;
        if (OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &t)) {
            if (GetUserProfileDirectoryW(t, w, &n)) {
                WideCharToMultiByte(CP_UTF8, 0, w, -1, dir, sizeof dir, NULL, NULL);
                for (char *p = dir; *p; p++) if (*p == '\\') *p = '/';
            }
            CloseHandle(t);
        }
        pw.name = "";
        pw.shell = "";
        pw.dir = dir;
    }
    return &pw;
}

// SIGTERM is a named event: a daemon asked to end saves first, as elsewhere. Anything else ends at once.
static void term_event_name(int32_t pid, wchar_t out[64]) { swprintf(out, 64, L"Local\\diri-odin-end-%d", pid); }

static void (*g_on_term)(int32_t);
static HANDLE g_term_event;
static PLAT_THREAD_FN term_wait(void *arg) {
    (void)arg;
    for (;;) {
        WaitForSingleObject(g_term_event, INFINITE);
        if (g_on_term) g_on_term(15);
    }
}

void *dpx_signal(int32_t sig, void (*fn)(int32_t)) {
    if (sig != 15 || (intptr_t)fn == 1) return NULL;
    void *was = (void *)g_on_term;
    g_on_term = fn;
    if (!g_term_event) {
        wchar_t name[64];
        term_event_name(dpx_getpid(), name);
        g_term_event = CreateEventW(NULL, FALSE, FALSE, name);
        if (g_term_event) plat_thread(term_wait, NULL);
    }
    return was;
}

int32_t dpx_kill(int32_t pid, int32_t sig) {
    bool group = pid < 0;
    if (group) pid = -pid;
    if (pid <= 1) { errno = ESRCH; return -1; }
    if (sig == 0) {
        HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, FALSE, (DWORD)pid);
        if (!h) { errno = GetLastError() == ERROR_ACCESS_DENIED ? EPERM : ESRCH; return errno == EPERM ? -1 : -1; }
        bool alive = WaitForSingleObject(h, 0) == WAIT_TIMEOUT;
        CloseHandle(h);
        if (!alive) errno = ESRCH;
        return alive ? 0 : -1;
    }
    if (sig == 17 || sig == 19 || sig == 1 || sig == 2) { errno = EINVAL; return -1; } // no stopping or interrupting from outside
    if (sig == 15) {
        wchar_t name[64];
        term_event_name(pid, name);
        HANDLE e = OpenEventW(EVENT_MODIFY_STATE, FALSE, name);
        if (e) { SetEvent(e); CloseHandle(e); return 0; }
    }
    if (win_proc_kill_tree(pid)) return 0;
    HANDLE h = OpenProcess(PROCESS_TERMINATE, FALSE, (DWORD)pid);
    if (!h) { errno = ESRCH; return -1; }
    bool ok = TerminateProcess(h, 128 + (UINT)sig);
    CloseHandle(h);
    return ok ? 0 : file_fail();
}

// posix_spawn and the few file actions used with it (proc_exec.odin, remote_conn.odin).
typedef struct { int32_t n; int32_t fd[8]; int8_t to[8]; int32_t opened; char *cwd; } PxActions;

int32_t posix_spawn_file_actions_init(PxActions *a) { memset(a, 0, sizeof *a); return 0; }
int32_t posix_spawn_file_actions_destroy(PxActions *a) { free(a->cwd); memset(a, 0, sizeof *a); return 0; }
int32_t posix_spawn_file_actions_adddup2(PxActions *a, int32_t fd, int32_t to) {
    if (a->n < 8) { a->fd[a->n] = fd; a->to[a->n++] = (int8_t)to; }
    return 0;
}
int32_t posix_spawn_file_actions_addopen(PxActions *a, int32_t fd, const char *path, int32_t flags, uint32_t mode) { (void)a; (void)fd; (void)path; (void)flags; (void)mode; return 0; } // only ever /dev/null, which is what an unset one gets
int32_t posix_spawn_file_actions_addchdir_np(PxActions *a, const char *path) { free(a->cwd); a->cwd = _strdup(path); return 0; }
int32_t posix_spawnattr_init(int16_t *at) { *at = 0; return 0; }
int32_t posix_spawnattr_destroy(int16_t *at) { (void)at; return 0; }
int32_t posix_spawnattr_setflags(int16_t *at, int16_t f) { *at = f; return 0; }

static HANDLE inheritable(HANDLE h) {
    HANDLE out = NULL;
    DuplicateHandle(GetCurrentProcess(), h, GetCurrentProcess(), &out, 0, TRUE, DUPLICATE_SAME_ACCESS);
    return out;
}
static HANDLE open_nul(bool out) {
    SECURITY_ATTRIBUTES sa = {sizeof sa, NULL, TRUE};
    return CreateFileW(L"NUL", out ? GENERIC_WRITE : GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, OPEN_EXISTING, 0, NULL);
}

int32_t dpx_posix_spawn(int32_t *pid, const char *path, PxActions *a, int16_t *at, const char *const *argv, const char *const *env) {
    HANDLE std[3] = {0};
    struct { HANDLE pipe; int32_t sock; bool out; } wires[3];
    int32_t wn = 0;
    for (int32_t i = 0; i < a->n; i++) {
        int32_t to = a->to[i];
        if (to < 0 || to > 2) continue;
        if (std[to]) CloseHandle(std[to]);
        if (!fd_is_socket(a->fd[i])) { std[to] = inheritable(fd_handle(a->fd[i])); continue; }
        HANDLE r, w;
        if (!CreatePipe(&r, &w, NULL, 64 << 10)) continue;
        std[to] = inheritable(to == 0 ? r : w);
        CloseHandle(to == 0 ? r : w);
        wires[wn].pipe = to == 0 ? w : r;
        wires[wn].sock = win_dup_socket(a->fd[i]);
        wires[wn++].out = to != 0;
    }
    for (int i = 0; i < 3; i++) if (!std[i]) std[i] = open_nul(i > 0);
    int32_t p = win_start(&(WinStart){.argv = argv, .env = env, .path = path, .cwd = a->cwd, .in = std[0], .out = std[1], .err = std[2], .own = (*at & 0x80) != 0});
    int e = errno;
    for (int i = 0; i < 3; i++) if (std[i]) CloseHandle(std[i]);
    for (int32_t i = 0; i < wn; i++) {
        if (p < 0) { CloseHandle(wires[i].pipe); closesocket(fd_sock(wires[i].sock)); }
        else if (wires[i].out) win_carry_out(wires[i].pipe, wires[i].sock);
        else win_carry_in(wires[i].sock, wires[i].pipe);
    }
    if (p < 0) return e ? e : ENOENT;
    *pid = p;
    return 0;
}

char **dpx_environ_utf8(void) { // read once for each start; the caller's list lives until the next call on this thread
    static _Thread_local char **list;
    if (list) { for (char **p = list; *p; p++) free(*p); free(list); }
    size_t n = 0, cap = 128;
    list = malloc(cap * sizeof *list);
    wchar_t *block = GetEnvironmentStringsW();
    for (wchar_t *p = block; *p; p += wcslen(p) + 1) {
        if (*p == '=') continue; // cmd.exe's per-drive folders
        if (n + 2 > cap) {
            cap *= 2;
            list = realloc(list, cap * sizeof *list);
        }
        list[n++] = win_utf8(p, -1);
    }
    list[n] = NULL;
    FreeEnvironmentStringsW(block);
    return list;
}

typedef struct { uint64_t cur, max; } PxLimit;
int32_t dpx_getrlimit(int32_t r, PxLimit *l) { (void)r; l->cur = l->max = 1 << 24; return 0; } // there is no such limit here
int32_t dpx_setrlimit(int32_t r, const PxLimit *l) { (void)r; (void)l; return 0; }

// ── Time ─────────────────────────────────────────────────────────────────────

int32_t dpx_clock_gettime(int32_t clock, PxTime *out) {
    FILETIME a, b, k, u;
    if (clock == 1) {
        static LARGE_INTEGER f;
        LARGE_INTEGER t;
        if (!f.QuadPart) QueryPerformanceFrequency(&f);
        QueryPerformanceCounter(&t);
        *out = (PxTime){t.QuadPart / f.QuadPart, t.QuadPart % f.QuadPart * 1000000000LL / f.QuadPart};
        return 0;
    }
    if (clock == 0) { GetSystemTimePreciseAsFileTime(&a); *out = px_time(a); return 0; }
    if (!(clock == 2 ? GetThreadTimes(GetCurrentThread(), &a, &b, &k, &u) : GetProcessTimes(GetCurrentProcess(), &a, &b, &k, &u))) return file_fail();
    uint64_t t = (((uint64_t)k.dwHighDateTime << 32) | k.dwLowDateTime) + (((uint64_t)u.dwHighDateTime << 32) | u.dwLowDateTime);
    *out = (PxTime){(int64_t)(t / 10000000), (int64_t)(t % 10000000 * 100)};
    return 0;
}

typedef struct { int32_t sec, min, hour, mday, mon, year, wday, yday, isdst; int64_t gmtoff; } PxTm;
PxTm *dpx_localtime_r(const int64_t *t, PxTm *out) {
    struct tm l;
    if (_localtime64_s(&l, t) != 0) return NULL;
    struct tm g = l;
    *out = (PxTm){l.tm_sec, l.tm_min, l.tm_hour, l.tm_mday, l.tm_mon, l.tm_year, l.tm_wday, l.tm_yday, l.tm_isdst, _mkgmtime64(&g) - *t};
    return out;
}
