// Constant-time compare and the loopback webhook listener, in plain C: events_bridge.m and
// src/plat/plat_events.c include it.

bool diri_crypto_const_eq(
    const uint8_t *a,
    int32_t a_len,
    const uint8_t *b,
    int32_t b_len
) {
    if (a_len < 0 || b_len < 0 || a_len != b_len) return false;
    if (a_len == 0) return true;
    if (!a || !b) return false;
    volatile uint8_t diff = 0;
    for (int32_t i = 0; i < a_len; i++) {
        diff |= (uint8_t)(a[i] ^ b[i]);
    }
    return diff == 0;
}

// ── 2. Loopback-Only Non-Blocking HTTP Webhook Listener ──────────────────────

#define WEBHOOK_MAX_CONNS        16
#define WEBHOOK_MAX_HEADER_BYTES 16384
#define WEBHOOK_MAX_BODY_BYTES   (1024 * 1024) // Strict 1 MiB body cap
#define WEBHOOK_CONN_TIMEOUT_MS  5000

typedef struct {
    int fd;
    uint8_t *buf;
    size_t len;
    size_t cap;
    bool headers_parsed;
    size_t header_end;
    size_t content_length;
    int64_t created_ms;
} WebhookConn;

static int g_webhook_listen_fd = -1;
static int32_t g_webhook_port = 0;
static WebhookConn g_webhook_conns[WEBHOOK_MAX_CONNS];
static bool g_webhook_inited = false;

static int64_t mono_now_ms(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (int64_t)tv.tv_sec * 1000LL + (int64_t)(tv.tv_usec / 1000);
}

static void webhook_set_nonblock(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) {
        (void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }
#ifdef SO_NOSIGPIPE
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    // Not inherited by agents, and closed when the daemon execs a new build (daemon_handoff.odin):
    // a leaked listener would keep the port and the new daemon could not bind it.
    (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
}

static void webhook_conn_reset(WebhookConn *c) {
    if (c->fd >= 0) {
        close(c->fd);
        c->fd = -1;
    }
    if (c->buf) {
        free(c->buf);
        c->buf = NULL;
    }
    c->len = 0;
    c->cap = 0;
    c->headers_parsed = false;
    c->header_end = 0;
    c->content_length = 0;
    c->created_ms = 0;
}

static void webhook_init_table_once(void) {
    if (g_webhook_inited) return;
    g_webhook_inited = true;
    for (int i = 0; i < WEBHOOK_MAX_CONNS; i++) {
        g_webhook_conns[i].fd = -1;
    }
}

static const char *http_status_reason(int32_t code) {
    switch (code) {
        case 200: return "OK";
        case 202: return "Accepted";
        case 400: return "Bad Request";
        case 401: return "Unauthorized";
        case 403: return "Forbidden";
        case 404: return "Not Found";
        case 405: return "Method Not Allowed";
        case 413: return "Payload Too Large";
        case 429: return "Too Many Requests";
        case 500: return "Internal Server Error";
        default:  return "OK";
    }
}

static void webhook_send_http_response(int fd, int32_t status, const char *body, int32_t body_len) {
    if (fd < 0) return;
    if (!body || body_len < 0) {
        body = "{}";
        body_len = 2;
    }
    char hdr[512];
    int hlen = snprintf(
        hdr, sizeof(hdr),
        "HTTP/1.1 %d %s\r\n"
        "Content-Type: application/json\r\n"
        "Content-Length: %d\r\n"
        "Connection: close\r\n"
        "X-Content-Type-Options: nosniff\r\n"
        "\r\n",
        status, http_status_reason(status), body_len
    );
    if (hlen > 0) {
        (void)send(fd, hdr, (size_t)hlen, 0);
    }
    if (body_len > 0) {
        (void)send(fd, body, (size_t)body_len, 0);
    }
}

int32_t diri_webhook_server_start(int32_t port) {
    webhook_init_table_once();
    if (g_webhook_listen_fd >= 0 && port > 0 && g_webhook_port == port) {
        return g_webhook_listen_fd;
    }
    diri_webhook_server_stop();

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    webhook_set_nonblock(fd);

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    // STRICT SECURITY INVARIANT: Bind ONLY to 127.0.0.1 loopback!
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons((uint16_t)(port > 0 ? port : 0));

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    if (listen(fd, 16) != 0) {
        close(fd);
        return -1;
    }

    struct sockaddr_in bound;
    socklen_t blen = sizeof(bound);
    if (getsockname(fd, (struct sockaddr *)&bound, &blen) == 0) {
        g_webhook_port = (int32_t)ntohs(bound.sin_port);
    } else {
        g_webhook_port = port;
    }

    g_webhook_listen_fd = fd;
    return fd;
}

void diri_webhook_server_stop(void) {
    webhook_init_table_once();
    if (g_webhook_listen_fd >= 0) {
        close(g_webhook_listen_fd);
        g_webhook_listen_fd = -1;
    }
    g_webhook_port = 0;
    for (int i = 0; i < WEBHOOK_MAX_CONNS; i++) {
        webhook_conn_reset(&g_webhook_conns[i]);
    }
}

int32_t diri_webhook_server_listen_fd(void) {
    return g_webhook_listen_fd;
}

int32_t diri_webhook_server_port(void) {
    return g_webhook_port;
}

static bool webhook_parse_headers_and_dispatch(
    WebhookConn *c,
    DiriWebhookHandlerFn handler,
    void *ctx
) {
    // Locate \r\n\r\n if not already parsed
    if (!c->headers_parsed) {
        const uint8_t *end_marker = NULL;
        if (c->len >= 4) {
            for (size_t i = 0; i + 3 < c->len; i++) {
                if (c->buf[i] == '\r' && c->buf[i + 1] == '\n' &&
                    c->buf[i + 2] == '\r' && c->buf[i + 3] == '\n') {
                    end_marker = &c->buf[i];
                    break;
                }
            }
        }
        if (!end_marker) {
            if (c->len > WEBHOOK_MAX_HEADER_BYTES) {
                webhook_send_http_response(c->fd, 413, "{\"error\":\"headers_too_large\"}", 29);
                return true;
            }
            return false;
        }
        c->header_end = (size_t)(end_marker - c->buf) + 4;
        c->headers_parsed = true;
        c->content_length = 0;

        // Parse Content-Length (case-insensitive)
        size_t pos = 0;
        while (pos < c->header_end) {
            size_t line_end = pos;
            while (line_end + 1 < c->header_end && !(c->buf[line_end] == '\r' && c->buf[line_end + 1] == '\n')) {
                line_end++;
            }
            if (line_end > pos) {
                // Check for "content-length:"
                const char *prefix = "content-length:";
                size_t plen = 15;
                if (line_end - pos >= plen) {
                    bool match = true;
                    for (size_t k = 0; k < plen; k++) {
                        if (tolower((unsigned char)c->buf[pos + k]) != (unsigned char)prefix[k]) {
                            match = false;
                            break;
                        }
                    }
                    if (match) {
                        size_t v = pos + plen;
                        while (v < line_end && (c->buf[v] == ' ' || c->buf[v] == '\t')) v++;
                        char num_buf[32];
                        size_t nlen = line_end - v;
                        if (nlen >= sizeof(num_buf)) nlen = sizeof(num_buf) - 1;
                        memcpy(num_buf, c->buf + v, nlen);
                        num_buf[nlen] = '\0';
                        long long cl = strtoll(num_buf, NULL, 10);
                        if (cl < 0 || cl > WEBHOOK_MAX_BODY_BYTES) {
                            webhook_send_http_response(c->fd, 413, "{\"error\":\"payload_too_large\"}", 29);
                            return true;
                        }
                        c->content_length = (size_t)cl;
                    }
                }
            }
            pos = line_end + 2;
        }
    }

    size_t body_have = (c->len >= c->header_end) ? (c->len - c->header_end) : 0;
    if (body_have > WEBHOOK_MAX_BODY_BYTES) {
        webhook_send_http_response(c->fd, 413, "{\"error\":\"payload_too_large\"}", 29);
        return true;
    }
    if (body_have < c->content_length) {
        return false; // Wait for more bytes
    }

    // Parse request line: METHOD /path HTTP/1.x
    char method[16] = {0};
    char path[512] = {0};
    size_t rl_end = 0;
    while (rl_end + 1 < c->header_end && !(c->buf[rl_end] == '\r' && c->buf[rl_end + 1] == '\n')) {
        rl_end++;
    }
    size_t sp1 = 0;
    while (sp1 < rl_end && c->buf[sp1] != ' ') sp1++;
    size_t mlen = sp1 < sizeof(method) - 1 ? sp1 : sizeof(method) - 1;
    memcpy(method, c->buf, mlen);
    method[mlen] = '\0';

    if (sp1 + 1 < rl_end) {
        size_t p_start = sp1 + 1;
        size_t sp2 = p_start;
        while (sp2 < rl_end && c->buf[sp2] != ' ') sp2++;
        // Strip query string if present
        size_t qpos = p_start;
        while (qpos < sp2 && c->buf[qpos] != '?') qpos++;
        size_t plen = (qpos - p_start) < sizeof(path) - 1 ? (qpos - p_start) : sizeof(path) - 1;
        memcpy(path, c->buf + p_start, plen);
        path[plen] = '\0';
    }

    // Strict route guard: NEVER expose anything outside /hook/*
    if (strcmp(method, "GET") == 0 && strcmp(path, "/hook/health") == 0) {
        webhook_send_http_response(c->fd, 200, "{\"ok\":true}", 11);
        return true;
    }
    if (strncmp(path, "/hook/", 6) != 0) {
        webhook_send_http_response(c->fd, 404, "{\"error\":\"not_found\"}", 21);
        return true;
    }
    if (strcmp(method, "POST") != 0) {
        webhook_send_http_response(c->fd, 405, "{\"error\":\"method_not_allowed\"}", 30);
        return true;
    }

    // Normalize headers into "lowercase-key: value\n" flat buffer
    char *flat_hdrs = (char *)malloc(WEBHOOK_MAX_HEADER_BYTES + 1);
    if (!flat_hdrs) {
        webhook_send_http_response(c->fd, 500, "{\"error\":\"oom\"}", 15);
        return true;
    }
    size_t flat_len = 0;
    size_t pos = rl_end + 2;
    while (pos < c->header_end) {
        size_t line_end = pos;
        while (line_end + 1 < c->header_end && !(c->buf[line_end] == '\r' && c->buf[line_end + 1] == '\n')) {
            line_end++;
        }
        if (line_end == pos) break;
        size_t colon = pos;
        while (colon < line_end && c->buf[colon] != ':') colon++;
        if (colon < line_end) {
            size_t klen = colon - pos;
            size_t vstart = colon + 1;
            while (vstart < line_end && (c->buf[vstart] == ' ' || c->buf[vstart] == '\t')) vstart++;
            size_t vlen = line_end - vstart;
            if (flat_len + klen + 2 + vlen + 1 < WEBHOOK_MAX_HEADER_BYTES) {
                for (size_t k = 0; k < klen; k++) {
                    flat_hdrs[flat_len++] = (char)tolower((unsigned char)c->buf[pos + k]);
                }
                flat_hdrs[flat_len++] = ':';
                flat_hdrs[flat_len++] = ' ';
                memcpy(flat_hdrs + flat_len, c->buf + vstart, vlen);
                flat_len += vlen;
                flat_hdrs[flat_len++] = '\n';
            }
        }
        pos = line_end + 2;
    }
    flat_hdrs[flat_len] = '\0';

    DiriWebhookRequest req;
    memset(&req, 0, sizeof(req));
    req.method = method;
    req.path = path;
    req.headers_flat = flat_hdrs;
    req.headers_flat_len = (int32_t)flat_len;
    req.body = (c->content_length > 0) ? (c->buf + c->header_end) : (const uint8_t *)"";
    req.body_len = (int32_t)c->content_length;

    DiriWebhookResponse resp;
    memset(&resp, 0, sizeof(resp));
    resp.status_code = 202;
    strlcpy(resp.body, "{\"accepted\":true}", sizeof(resp.body));
    resp.body_len = (int32_t)strlen(resp.body);

    if (handler) {
        handler(&req, &resp, ctx);
    }

    webhook_send_http_response(c->fd, resp.status_code, resp.body, resp.body_len);
    free(flat_hdrs);
    return true;
}

int32_t diri_webhook_server_poll(DiriWebhookHandlerFn handler, void *ctx) {
    if (g_webhook_listen_fd < 0) return 0;

    int32_t handled = 0;
    int64_t now = mono_now_ms();

    // 1. Accept any incoming loopback connections
    for (;;) {
        struct sockaddr_in peer;
        socklen_t plen = sizeof(peer);
        int cfd = accept(g_webhook_listen_fd, (struct sockaddr *)&peer, &plen);
        if (cfd < 0) break;

        webhook_set_nonblock(cfd);
        int slot = -1;
        for (int i = 0; i < WEBHOOK_MAX_CONNS; i++) {
            if (g_webhook_conns[i].fd < 0) {
                slot = i;
                break;
            }
        }
        if (slot < 0) {
            webhook_send_http_response(cfd, 429, "{\"error\":\"too_many_connections\"}", 32);
            close(cfd);
        } else {
            g_webhook_conns[slot].fd = cfd;
            g_webhook_conns[slot].created_ms = now;
        }
    }

    // 2. Non-blocking read & dispatch on active connections
    uint8_t tmp[8192];
    for (int i = 0; i < WEBHOOK_MAX_CONNS; i++) {
        WebhookConn *c = &g_webhook_conns[i];
        if (c->fd < 0) continue;

        if (now - c->created_ms > WEBHOOK_CONN_TIMEOUT_MS) {
            webhook_conn_reset(c);
            continue;
        }

        bool done = false;
        for (;;) {
            ssize_t n = recv(c->fd, tmp, sizeof(tmp), 0);
            if (n > 0) {
                size_t need = c->len + (size_t)n;
                if (need > WEBHOOK_MAX_HEADER_BYTES + WEBHOOK_MAX_BODY_BYTES) {
                    webhook_send_http_response(c->fd, 413, "{\"error\":\"payload_too_large\"}", 29);
                    done = true;
                    break;
                }
                if (need > c->cap) {
                    size_t ncap = c->cap == 0 ? 4096 : c->cap * 2;
                    while (ncap < need) ncap *= 2;
                    uint8_t *nb = (uint8_t *)realloc(c->buf, ncap);
                    if (!nb) {
                        done = true;
                        break;
                    }
                    c->buf = nb;
                    c->cap = ncap;
                }
                memcpy(c->buf + c->len, tmp, (size_t)n);
                c->len += (size_t)n;
                if (webhook_parse_headers_and_dispatch(c, handler, ctx)) {
                    handled++;
                    done = true;
                    break;
                }
            } else if (n == 0) {
                // Peer closed write side; try final parse
                if (c->len > 0 && webhook_parse_headers_and_dispatch(c, handler, ctx)) {
                    handled++;
                }
                done = true;
                break;
            } else {
                if (errno == EAGAIN || errno == EWOULDBLOCK) {
                    break;
                }
                done = true;
                break;
            }
        }
        if (done) {
            webhook_conn_reset(c);
        }
    }

    return handled;
}
