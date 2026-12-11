// Sockets for the phone gateway (phone_net.odin). Everything here refuses any address outside
// 100.64.0.0/10 (Tailscale) and 127.0.0.1 (tests), so no caller can open the gateway to a LAN.

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#ifdef __APPLE__
#include <net/route.h>
#else
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#endif
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

static bool ph_tailnet(uint32_t host_ip) { return (host_ip & 0xFFC00000u) == 0x64400000u; }

static void ph_flags(int fd, bool nonblock) {
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) fcntl(fd, F_SETFL, nonblock ? (fl | O_NONBLOCK) : (fl & ~O_NONBLOCK));
#ifdef SO_NOSIGPIPE
    int on = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
#endif
}

// Listening socket on ip:port (host byte order). -2 = something else serves it, -3 = the address
// is not on this Mac, -4 = refused address, -1 = other.
int32_t diri_phone_listen(uint32_t ip, int32_t port) {
    if (!ph_tailnet(ip) && ip != INADDR_LOOPBACK) return -4;
    if (port < 0 || port > 65535) return -4;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    ph_flags(fd, true);
    int on = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));
    struct sockaddr_in a = {0};
#ifdef __APPLE__
    a.sin_len = sizeof(a);
#endif
    a.sin_family = AF_INET;
    a.sin_port = htons((uint16_t)port);
    a.sin_addr.s_addr = htonl(ip);
    if (bind(fd, (struct sockaddr *)&a, sizeof(a)) != 0 || listen(fd, 64) != 0) {
        int e = errno;
        close(fd);
        return e == EADDRINUSE ? -2 : e == EADDRNOTAVAIL ? -3 : -1;
    }
    return fd;
}

int32_t diri_phone_local_port(int32_t fd) {
    struct sockaddr_in a;
    socklen_t n = sizeof(a);
    if (getsockname(fd, (struct sockaddr *)&a, &n) != 0) return -1;
    return ntohs(a.sin_port);
}

// Accepted socket (blocking, close-on-exec), or -1 when none is waiting. `peer` in host order.
int32_t diri_phone_accept(int32_t lfd, uint32_t *peer) {
    struct sockaddr_in a = {0};
    socklen_t n = sizeof(a);
    int fd = accept(lfd, (struct sockaddr *)&a, &n);
    if (fd < 0) return -1;
    ph_flags(fd, false);
    int on = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof(on));
    int snd = 256 * 1024; // what can sit in the kernel for a phone that stopped reading
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &snd, sizeof(snd));
    if (peer) *peer = ntohl(a.sin_addr.s_addr);
    return fd;
}

void diri_phone_send_timeout(int32_t fd, int32_t ms) {
    struct timeval tv = {.tv_sec = ms / 1000, .tv_usec = (ms % 1000) * 1000};
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
}

void diri_phone_shutdown(int32_t fd) {
    if (fd >= 0) shutdown(fd, SHUT_RDWR);
}

int32_t diri_phone_connect_local(int32_t port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    ph_flags(fd, false);
    struct sockaddr_in a = {0};
#ifdef __APPLE__
    a.sin_len = sizeof(a);
#endif
    a.sin_family = AF_INET;
    a.sin_port = htons((uint16_t)port);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&a, sizeof(a)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

// IPv4 addresses in 100.64.0.0/10 on tunnel interfaces. Other VPNs use that range too, so the
// caller still asks Tailscale which one is its own.
int32_t diri_phone_candidates(uint32_t *out, int32_t cap) {
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) return 0;
    int32_t n = 0;
    for (struct ifaddrs *i = list; i && n < cap; i = i->ifa_next) {
        if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET) continue;
#ifdef __APPLE__
        if (!(i->ifa_flags & IFF_UP) || strncmp(i->ifa_name, "utun", 4) != 0) continue;
#else
        if (!(i->ifa_flags & IFF_UP) || (strncmp(i->ifa_name, "tailscale", 9) != 0 && strncmp(i->ifa_name, "tun", 3) != 0)) continue;
#endif
        uint32_t ip = ntohl(((struct sockaddr_in *)(void *)i->ifa_addr)->sin_addr.s_addr);
        if (ph_tailnet(ip)) out[n++] = ip;
    }
    freeifaddrs(list);
    return n;
}

// Readable whenever an address or route changes: how the gateway notices Tailscale without polling.
int32_t diri_phone_route_socket(void) {
#ifdef __APPLE__
    int fd = socket(PF_ROUTE, SOCK_RAW, AF_INET);
    if (fd < 0) return -1;
#else
    int fd = socket(AF_NETLINK, SOCK_RAW, NETLINK_ROUTE);
    if (fd < 0) return -1;
    struct sockaddr_nl a = {.nl_family = AF_NETLINK, .nl_groups = RTMGRP_LINK | RTMGRP_IPV4_IFADDR};
    if (bind(fd, (struct sockaddr *)&a, sizeof(a)) != 0) { close(fd); return -1; }
#endif
    ph_flags(fd, true);
    return fd;
}

// Reads what the route socket holds; 1 when an address came or went.
int32_t diri_phone_route_drain(int32_t fd) {
#ifdef __APPLE__
    union { struct rt_msghdr h; char b[4096]; } u;
#else
    char u[8192]; // only addresses and links were asked for, so any message is a change
#endif
    int32_t changed = 0;
    for (;;) {
        ssize_t n = read(fd, &u, sizeof(u));
        if (n <= 0) break;
#ifdef __APPLE__
        if (n >= 4 && (u.h.rtm_type == RTM_NEWADDR || u.h.rtm_type == RTM_DELADDR || u.h.rtm_type == RTM_IFINFO)) changed = 1;
#else
        changed = 1;
#endif
    }
    return changed;
}

// launchd starts jobs with 256 descriptors; a full house of phones needs more. Never lowers it.
void diri_phone_raise_nofile(int32_t want) {
    struct rlimit r;
    if (getrlimit(RLIMIT_NOFILE, &r) != 0) return;
    if (r.rlim_cur >= (rlim_t)want) return;
    rlim_t to = (rlim_t)want;
    if (r.rlim_max != RLIM_INFINITY && to > r.rlim_max) to = r.rlim_max;
    r.rlim_cur = to;
    setrlimit(RLIMIT_NOFILE, &r);
}
