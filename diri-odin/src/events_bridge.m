// Native macOS Reactive Event Engine Bridge:
// - Cryptographic HMAC-SHA256 / HMAC-SHA1 + constant-time comparison (CommonCrypto)
// - Loopback-only (127.0.0.1) non-blocking HTTP Webhook Listener (1 MiB cap, strictly /hook/*)
// - Slack Socket Mode outbound WebSocket client (NSURLSessionWebSocketTask, auto-ACK, backoff reconnect)
// - Outbound HTTPS JSON POST helper (NSURLSession) for approved Slack / GitHub / Linear / Webhook replies

#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonHMAC.h>

#include "platform.h"

#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

// ── 1. Cryptographic HMAC & Constant-Time Comparison ─────────────────────────

static void bytes_to_lower_hex(const uint8_t *bytes, size_t n, char *out_hex) {
    static const char HEX[] = "0123456789abcdef";
    for (size_t i = 0; i < n; i++) {
        out_hex[i * 2]     = HEX[(bytes[i] >> 4) & 0x0F];
        out_hex[i * 2 + 1] = HEX[bytes[i] & 0x0F];
    }
    out_hex[n * 2] = '\0';
}

void diri_crypto_hmac_sha256_hex(
    const uint8_t *secret,
    int32_t secret_len,
    const uint8_t *data,
    int32_t data_len,
    char *out_hex65
) {
    if (!out_hex65) return;
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    const uint8_t empty = 0;
    const void *s_ptr = (secret && secret_len > 0) ? (const void *)secret : (const void *)&empty;
    size_t s_len = (secret && secret_len > 0) ? (size_t)secret_len : 0;
    const void *d_ptr = (data && data_len > 0) ? (const void *)data : (const void *)&empty;
    size_t d_len = (data && data_len > 0) ? (size_t)data_len : 0;

    CCHmac(kCCHmacAlgSHA256, s_ptr, s_len, d_ptr, d_len, digest);
    bytes_to_lower_hex(digest, CC_SHA256_DIGEST_LENGTH, out_hex65);
}

void diri_crypto_hmac_sha1_hex(
    const uint8_t *secret,
    int32_t secret_len,
    const uint8_t *data,
    int32_t data_len,
    char *out_hex41
) {
    if (!out_hex41) return;
    uint8_t digest[CC_SHA1_DIGEST_LENGTH];
    const uint8_t empty = 0;
    const void *s_ptr = (secret && secret_len > 0) ? (const void *)secret : (const void *)&empty;
    size_t s_len = (secret && secret_len > 0) ? (size_t)secret_len : 0;
    const void *d_ptr = (data && data_len > 0) ? (const void *)data : (const void *)&empty;
    size_t d_len = (data && data_len > 0) ? (size_t)data_len : 0;

    CCHmac(kCCHmacAlgSHA1, s_ptr, s_len, d_ptr, d_len, digest);
    bytes_to_lower_hex(digest, CC_SHA1_DIGEST_LENGTH, out_hex41);
}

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
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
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

// ── 3. Slack Socket Mode Client (NSURLSessionWebSocketTask) ──────────────────

#define SLACK_QUEUE_CAP 128

static pthread_mutex_t g_slack_mu = PTHREAD_MUTEX_INITIALIZER;
static uint64_t g_slack_gen = 0;
static int32_t g_slack_status = 0; // 0=Idle, 1=Connecting, 2=Live, 3=Error
static char g_slack_err[256] = {0};
static int g_slack_backoff_sec = 1;
static NSString *g_slack_app_token = nil;
static NSString *g_slack_bot_token = nil;
static NSURLSession *g_slack_session = nil;
static NSURLSessionWebSocketTask *g_slack_ws = nil;

static char *g_slack_queue[SLACK_QUEUE_CAP];
static int g_slack_q_head = 0;
static int g_slack_q_tail = 0;
static int g_slack_q_count = 0;

static void slack_set_status_locked(int32_t status, const char *err) {
    g_slack_status = status;
    if (err && err[0]) {
        strlcpy(g_slack_err, err, sizeof(g_slack_err));
    } else if (status != 3) {
        g_slack_err[0] = '\0';
    }
}

static void slack_enqueue_locked(const char *json_str) {
    if (!json_str || !json_str[0]) return;
    if (g_slack_q_count >= SLACK_QUEUE_CAP) {
        // Drop oldest to keep ring buffer bounded
        free(g_slack_queue[g_slack_q_head]);
        g_slack_queue[g_slack_q_head] = NULL;
        g_slack_q_head = (g_slack_q_head + 1) % SLACK_QUEUE_CAP;
        g_slack_q_count--;
    }
    g_slack_queue[g_slack_q_tail] = strdup(json_str);
    g_slack_q_tail = (g_slack_q_tail + 1) % SLACK_QUEUE_CAP;
    g_slack_q_count++;
}

static void slack_connect_generation(uint64_t gen);

static void slack_schedule_reconnect(uint64_t gen, const char *reason) {
    int delay_sec = 1;
    pthread_mutex_lock(&g_slack_mu);
    if (gen != g_slack_gen) {
        pthread_mutex_unlock(&g_slack_mu);
        return;
    }
    if (g_slack_ws) {
        [g_slack_ws cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil];
        g_slack_ws = nil;
    }
    slack_set_status_locked(reason && reason[0] ? 3 : 1, reason);
    delay_sec = g_slack_backoff_sec;
    g_slack_backoff_sec = g_slack_backoff_sec < 30 ? (g_slack_backoff_sec * 2) : 30;
    if (g_slack_backoff_sec > 30) g_slack_backoff_sec = 30;
    pthread_mutex_unlock(&g_slack_mu);

    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)delay_sec * NSEC_PER_SEC),
        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0),
        ^{
            slack_connect_generation(gen);
        }
    );
}

static void slack_ws_receive_loop(NSURLSessionWebSocketTask *ws, uint64_t gen) {
    [ws receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage * _Nullable message, NSError * _Nullable error) {
        @autoreleasepool {
            pthread_mutex_lock(&g_slack_mu);
            bool active = (gen == g_slack_gen && ws == g_slack_ws);
            pthread_mutex_unlock(&g_slack_mu);
            if (!active) return;

            if (error || !message) {
                const char *emsg = error ? error.localizedDescription.UTF8String : "WebSocket closed";
                slack_schedule_reconnect(gen, emsg);
                return;
            }

            NSData *rawData = nil;
            if (message.type == NSURLSessionWebSocketMessageTypeString && message.string) {
                rawData = [message.string dataUsingEncoding:NSUTF8StringEncoding];
            } else if (message.type == NSURLSessionWebSocketMessageTypeData && message.data) {
                rawData = message.data;
            }

            bool should_reconnect = false;
            if (rawData && rawData.length > 0) {
                id parsed = [NSJSONSerialization JSONObjectWithData:rawData options:0 error:nil];
                if ([parsed isKindOfClass:[NSDictionary class]]) {
                    NSDictionary *env = (NSDictionary *)parsed;
                    NSString *envId = env[@"envelope_id"];
                    if ([envId isKindOfClass:[NSString class]] && envId.length > 0) {
                        // Immediately ACK Slack Socket Mode envelope!
                        NSDictionary *ackObj = @{ @"envelope_id": envId };
                        NSData *ackData = [NSJSONSerialization dataWithJSONObject:ackObj options:0 error:nil];
                        if (ackData) {
                            NSString *ackStr = [[NSString alloc] initWithData:ackData encoding:NSUTF8StringEncoding];
                            if (ackStr) {
                                NSURLSessionWebSocketMessage *ackMsg = [[NSURLSessionWebSocketMessage alloc] initWithString:ackStr];
                                [ws sendMessage:ackMsg completionHandler:^(NSError * _Nullable sendErr) {
                                    (void)sendErr;
                                }];
                            }
                        }
                    }

                    NSString *evType = env[@"type"];
                    if ([evType isKindOfClass:[NSString class]]) {
                        if ([evType isEqualToString:@"hello"]) {
                            pthread_mutex_lock(&g_slack_mu);
                            if (gen == g_slack_gen) {
                                g_slack_backoff_sec = 1;
                                slack_set_status_locked(2, "");
                            }
                            pthread_mutex_unlock(&g_slack_mu);
                        } else if ([evType isEqualToString:@"disconnect"]) {
                            should_reconnect = true;
                        } else if ([evType isEqualToString:@"events_api"] || env[@"payload"]) {
                            id payload = env[@"payload"];
                            if (payload && [NSJSONSerialization isValidJSONObject:payload]) {
                                NSData *pData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
                                if (pData) {
                                    NSString *pStr = [[NSString alloc] initWithData:pData encoding:NSUTF8StringEncoding];
                                    if (pStr && pStr.UTF8String) {
                                        pthread_mutex_lock(&g_slack_mu);
                                        if (gen == g_slack_gen) {
                                            slack_enqueue_locked(pStr.UTF8String);
                                        }
                                        pthread_mutex_unlock(&g_slack_mu);
                                    }
                                }
                            }
                        }
                    }
                }
            }

            if (should_reconnect) {
                pthread_mutex_lock(&g_slack_mu);
                g_slack_backoff_sec = 1;
                pthread_mutex_unlock(&g_slack_mu);
                slack_schedule_reconnect(gen, "");
                return;
            }

            slack_ws_receive_loop(ws, gen);
        }
    }];
}

static void slack_connect_generation(uint64_t gen) {
    @autoreleasepool {
        NSString *appToken = nil;
        NSURLSession *session = nil;
        pthread_mutex_lock(&g_slack_mu);
        if (gen != g_slack_gen) {
            pthread_mutex_unlock(&g_slack_mu);
            return;
        }
        appToken = g_slack_app_token;
        session = g_slack_session;
        slack_set_status_locked(1, "");
        pthread_mutex_unlock(&g_slack_mu);

        if (!appToken || appToken.length == 0 || !session) {
            pthread_mutex_lock(&g_slack_mu);
            if (gen == g_slack_gen) slack_set_status_locked(3, "Missing Slack app_token (xapp-...)");
            pthread_mutex_unlock(&g_slack_mu);
            return;
        }

        NSURL *openURL = [NSURL URLWithString:@"https://slack.com/api/apps.connections.open"];
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:openURL];
        req.HTTPMethod = @"POST";
        req.timeoutInterval = 15.0;
        [req setValue:[NSString stringWithFormat:@"Bearer %@", appToken] forHTTPHeaderField:@"Authorization"];
        [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];

        NSURLSessionDataTask *task = [session dataTaskWithRequest:req completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
            @autoreleasepool {
                (void)response;
                pthread_mutex_lock(&g_slack_mu);
                bool active = (gen == g_slack_gen);
                pthread_mutex_unlock(&g_slack_mu);
                if (!active) return;

                if (error || !data) {
                    const char *emsg = error ? error.localizedDescription.UTF8String : "apps.connections.open failed";
                    slack_schedule_reconnect(gen, emsg);
                    return;
                }

                id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                if (![parsed isKindOfClass:[NSDictionary class]]) {
                    slack_schedule_reconnect(gen, "Invalid JSON from apps.connections.open");
                    return;
                }
                NSDictionary *dict = (NSDictionary *)parsed;
                BOOL ok = [dict[@"ok"] boolValue];
                NSString *wssStr = dict[@"url"];
                if (!ok || ![wssStr isKindOfClass:[NSString class]] || wssStr.length == 0) {
                    NSString *serr = [dict[@"error"] isKindOfClass:[NSString class]] ? dict[@"error"] : @"Slack connections.open rejected";
                    slack_schedule_reconnect(gen, serr.UTF8String);
                    return;
                }

                NSURL *wssURL = [NSURL URLWithString:wssStr];
                if (!wssURL) {
                    slack_schedule_reconnect(gen, "Invalid Slack wss URL");
                    return;
                }

                NSURLSessionWebSocketTask *ws = nil;
                pthread_mutex_lock(&g_slack_mu);
                if (gen == g_slack_gen && g_slack_session) {
                    ws = [g_slack_session webSocketTaskWithURL:wssURL];
                    g_slack_ws = ws;
                    slack_set_status_locked(2, "");
                    g_slack_backoff_sec = 1;
                }
                pthread_mutex_unlock(&g_slack_mu);

                if (ws) {
                    [ws resume];
                    slack_ws_receive_loop(ws, gen);
                }
            }
        }];
        [task resume];
    }
}

bool diri_slack_socket_start(const char *app_token, const char *bot_token) {
    if (!app_token || !app_token[0]) return false;
    @autoreleasepool {
        NSString *nsApp = [NSString stringWithUTF8String:app_token];
        NSString *nsBot = (bot_token && bot_token[0]) ? [NSString stringWithUTF8String:bot_token] : @"";
        if (!nsApp) return false;

        uint64_t gen = 0;
        pthread_mutex_lock(&g_slack_mu);
        // Avoid restarting if already running with identical tokens
        if (g_slack_status != 0 && g_slack_app_token && [g_slack_app_token isEqualToString:nsApp]) {
            g_slack_bot_token = nsBot;
            pthread_mutex_unlock(&g_slack_mu);
            return true;
        }
        g_slack_gen++;
        gen = g_slack_gen;
        if (g_slack_ws) {
            [g_slack_ws cancelWithCloseCode:NSURLSessionWebSocketCloseCodeGoingAway reason:nil];
            g_slack_ws = nil;
        }
        if (!g_slack_session) {
            NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
            cfg.timeoutIntervalForRequest = 30.0;
            g_slack_session = [NSURLSession sessionWithConfiguration:cfg];
        }
        g_slack_app_token = nsApp;
        g_slack_bot_token = nsBot;
        g_slack_backoff_sec = 1;
        slack_set_status_locked(1, "");
        pthread_mutex_unlock(&g_slack_mu);

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            slack_connect_generation(gen);
        });
        return true;
    }
}

void diri_slack_socket_stop(void) {
    @autoreleasepool {
        pthread_mutex_lock(&g_slack_mu);
        g_slack_gen++;
        if (g_slack_ws) {
            [g_slack_ws cancelWithCloseCode:NSURLSessionWebSocketCloseCodeGoingAway reason:nil];
            g_slack_ws = nil;
        }
        g_slack_app_token = nil;
        g_slack_bot_token = nil;
        slack_set_status_locked(0, "");
        while (g_slack_q_count > 0) {
            free(g_slack_queue[g_slack_q_head]);
            g_slack_queue[g_slack_q_head] = NULL;
            g_slack_q_head = (g_slack_q_head + 1) % SLACK_QUEUE_CAP;
            g_slack_q_count--;
        }
        pthread_mutex_unlock(&g_slack_mu);
    }
}

int32_t diri_slack_socket_poll_event(char *out_buf, int32_t cap) {
    if (!out_buf || cap <= 1) return 0;
    pthread_mutex_lock(&g_slack_mu);
    if (g_slack_q_count <= 0) {
        pthread_mutex_unlock(&g_slack_mu);
        return 0;
    }
    char *item = g_slack_queue[g_slack_q_head];
    g_slack_queue[g_slack_q_head] = NULL;
    g_slack_q_head = (g_slack_q_head + 1) % SLACK_QUEUE_CAP;
    g_slack_q_count--;
    pthread_mutex_unlock(&g_slack_mu);

    if (!item) return 0;
    size_t n = strlen(item);
    if ((int32_t)n >= cap) n = (size_t)(cap - 1);
    memcpy(out_buf, item, n);
    out_buf[n] = '\0';
    free(item);
    return (int32_t)n;
}

int32_t diri_slack_socket_status(char *out_err_buf, int32_t err_cap) {
    pthread_mutex_lock(&g_slack_mu);
    int32_t st = g_slack_status;
    if (out_err_buf && err_cap > 0) {
        strlcpy(out_err_buf, g_slack_err, (size_t)err_cap);
    }
    pthread_mutex_unlock(&g_slack_mu);
    return st;
}

// ── 4. Outbound HTTPS JSON POST Helper (NSURLSession) ────────────────────────

int32_t diri_http_post_json(
    const char *url,
    const char *auth_header,
    const char *extra_headers,
    const char *body,
    int32_t body_len,
    char *out_resp,
    int32_t resp_cap
) {
    if (out_resp && resp_cap > 0) out_resp[0] = '\0';
    if (!url || !url[0]) return -1;

    @autoreleasepool {
        NSString *nsURLStr = [NSString stringWithUTF8String:url];
        NSURL *nsURL = nsURLStr ? [NSURL URLWithString:nsURLStr] : nil;
        if (!nsURL) return -1;

        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:nsURL];
        req.HTTPMethod = @"POST";
        req.timeoutInterval = 12.0;
        [req setValue:@"application/json; charset=utf-8" forHTTPHeaderField:@"Content-Type"];
        [req setValue:@"Diri-Odin/2.0" forHTTPHeaderField:@"User-Agent"];

        if (auth_header && auth_header[0]) {
            NSString *nsAuth = [NSString stringWithUTF8String:auth_header];
            if (nsAuth) [req setValue:nsAuth forHTTPHeaderField:@"Authorization"];
        }

        if (extra_headers && extra_headers[0]) {
            NSString *nsExtra = [NSString stringWithUTF8String:extra_headers];
            if (nsExtra) {
                NSArray<NSString *> *lines = [nsExtra componentsSeparatedByString:@"\n"];
                for (NSString *line in lines) {
                    NSRange colon = [line rangeOfString:@":"];
                    if (colon.location != NSNotFound && colon.location > 0) {
                        NSString *k = [[line substringToIndex:colon.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                        NSString *v = [[line substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                        if (k.length > 0 && v.length > 0) {
                            [req setValue:v forHTTPHeaderField:k];
                        }
                    }
                }
            }
        }

        if (body && body_len > 0) {
            req.HTTPBody = [NSData dataWithBytes:body length:(NSUInteger)body_len];
        } else {
            req.HTTPBody = [NSData dataWithBytes:"{}" length:2];
        }

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 12.0;
        cfg.timeoutIntervalForResource = 15.0;
        NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];

        __block int32_t out_status = -2;
        __block NSData *respData = nil;
        __block NSError *respErr = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);

        NSURLSessionDataTask *task = [session dataTaskWithRequest:req completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
            if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
                out_status = (int32_t)((NSHTTPURLResponse *)response).statusCode;
            } else if (error) {
                out_status = -3;
            }
            respData = data;
            respErr = error;
            dispatch_semaphore_signal(sem);
        }];
        [task resume];

        dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, 15LL * NSEC_PER_SEC);
        if (dispatch_semaphore_wait(sem, deadline) != 0) {
            [task cancel];
            [session invalidateAndCancel];
            if (out_resp && resp_cap > 0) {
                strlcpy(out_resp, "HTTP request timed out", (size_t)resp_cap);
            }
            return -4;
        }
        [session finishTasksAndInvalidate];

        if (out_resp && resp_cap > 1) {
            if (respData && respData.length > 0) {
                size_t n = respData.length;
                if ((int32_t)n >= resp_cap) n = (size_t)(resp_cap - 1);
                memcpy(out_resp, respData.bytes, n);
                out_resp[n] = '\0';
            } else if (respErr && respErr.localizedDescription.UTF8String) {
                strlcpy(out_resp, respErr.localizedDescription.UTF8String, (size_t)resp_cap);
            }
        }
        return out_status;
    }
}
