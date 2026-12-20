// Descriptors on Windows (posix_win32.c): an int32_t that is the value of a SOCKET or a HANDLE, with
// -1 for none. Anything the app waits on is a socket; pipes to children are carried to sockets by a
// thread each.
#ifndef DIRI_WIN_IO_H
#define DIRI_WIN_IO_H

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#ifndef NTDDI_VERSION
#define NTDDI_VERSION 0x0A000006
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

static inline HANDLE fd_handle(int32_t fd) { return (HANDLE)(intptr_t)fd; }
static inline SOCKET fd_sock(int32_t fd) { return (SOCKET)(intptr_t)fd; }
bool fd_is_socket(int32_t fd);
static inline void nonblock(int32_t fd, bool on) { u_long v = on; ioctlsocket(fd_sock(fd), FIONBIO, &v); }

wchar_t *win_wide(const char *utf8);                    // malloc'd; NULL for NULL
wchar_t *win_wide_path(const char *utf8);               // the same, with backslashes; /dev/null is NUL
char *win_utf8(const wchar_t *w, int32_t len);          // malloc'd; len -1: up to the NUL
int win_errno(DWORD err);                               // sets errno from a Win32 error, returns -1

bool win_pair(int32_t out[2]);                          // connected nonblocking sockets
bool win_carry_out(HANDLE pipe, int32_t sock);          // thread: pipe -> socket; owns both
bool win_carry_in(int32_t sock, HANDLE pipe);           // thread: socket -> pipe; owns both
int32_t win_dup_socket(int32_t fd);

// Starts a program. in/out/err are inheritable handles (or NULL for a console of `pty`'s).
// env: UTF-8 NAME=VALUE, NULL-terminated (NULL: ours). Returns its pid, or -1 with errno set.
typedef struct {
    const char *const *argv, *const *env;
    const char *path;    // the program, when argv[0] isn't it
    const char *cwd;
    HANDLE in, out, err;
    void *pty;           // HPCON
    bool detached, own;  // own: kept for win_proc_wait and win_proc_kill_tree, ends with us
    bool must_leave_job; // detached: fail rather than start inside a job that ends it with us
    const char *const *env_default; // NAME=VALUE added only when the environment has no NAME
} WinStart;
int32_t win_start(const WinStart *s);
int32_t win_proc_wait(int32_t pid, int32_t wait_ms, int32_t *exit_code); // 1 ended, 0 running, -1 not ours
HANDLE win_proc_handle(int32_t pid);                    // a duplicate, or NULL
bool win_proc_kill_tree(int32_t pid);
HANDLE win_nul(bool out);                               // an inheritable NUL

#ifdef __cplusplus
}
#endif
#endif
