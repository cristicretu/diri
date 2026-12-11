// webhook_server.inc.h's BSD socket calls in Winsock's words.
#ifndef DIRI_WIN_SOCKETS_H
#define DIRI_WIN_SOCKETS_H
#include "win_io.h"
#include <errno.h>
#include <sys/timeb.h>
#ifdef _MSC_VER
typedef ptrdiff_t ssize_t;
#endif

enum { F_GETFL = 1, F_SETFL, F_SETFD, FD_CLOEXEC = 1, O_NONBLOCK = 0x800 };
static inline int ws_fcntl(int fd, int what, int v) {
    u_long on = 1;
    if (what == F_SETFL && (v & O_NONBLOCK)) return ioctlsocket(fd_sock(fd), FIONBIO, &on);
    if (what == F_SETFD) SetHandleInformation(fd_handle(fd), HANDLE_FLAG_INHERIT, 0);
    return 0;
}
static inline int ws_err(int r) {
    if (r < 0) errno = WSAGetLastError() == WSAEWOULDBLOCK ? EAGAIN : EIO;
    return r;
}
static inline int ws_recv(int fd, void *p, size_t n, int f) { return ws_err(recv(fd_sock(fd), (char *)p, (int)n, f)); }
static inline int ws_send(int fd, const void *p, size_t n, int f) { return ws_err(send(fd_sock(fd), (const char *)p, (int)n, f)); }
// SO_REUSEADDR lets another program take the port here; the exclusive one is what's meant.
static inline int ws_setsockopt(int fd, int level, int name, const void *v, int n) { return setsockopt(fd_sock(fd), level, name == SO_REUSEADDR ? SO_EXCLUSIVEADDRUSE : name, (const char *)v, n); }
static inline int ws_gettimeofday(struct timeval *tv, void *tz) {
    (void)tz;
    uint64_t ms = GetTickCount64();
    tv->tv_sec = (long)(ms / 1000);
    tv->tv_usec = (long)(ms % 1000) * 1000;
    return 0;
}
static inline int ws_socket(int a, int b, int c) {
    WSADATA d;
    static volatile LONG up;
    if (!InterlockedExchange(&up, 1)) WSAStartup(MAKEWORD(2, 2), &d);
    return (int)socket(a, b, c);
}
#define fcntl(fd, what, v) ws_fcntl(fd, what, v)
#define recv ws_recv
#define send ws_send
#define setsockopt ws_setsockopt
#define gettimeofday ws_gettimeofday
#define socket ws_socket
#define accept(fd, a, n) ((int)accept(fd_sock(fd), a, n))
#define bind(fd, a, n) bind(fd_sock(fd), a, n)
#define listen(fd, n) listen(fd_sock(fd), n)
#define getsockname(fd, a, n) getsockname(fd_sock(fd), a, n)
#define close(fd) closesocket(fd_sock(fd))
#endif
