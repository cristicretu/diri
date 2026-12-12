// Webhooks, their signatures, and the app's few web requests, for Linux and Windows.
// Linux loads libcurl when the first request is made, so it is not needed to start.

#include "plat.h"
#include "plat_thread.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <errno.h>
#ifdef _WIN32
#include <ws2tcpip.h>
#include <winhttp.h>
#include <sys/types.h>
#include "win_sockets.h"
#else
#include <arpa/inet.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#endif

// ── HMAC ─────────────────────────────────────────────────────────────────────

static uint32_t rol(uint32_t v, int n) { return v << n | v >> (32 - n); }
static uint32_t be32(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }

static void sha1_block(uint32_t *h, const uint8_t *p) {
    uint32_t w[80], a = h[0], b = h[1], c = h[2], d = h[3], e = h[4];
    for (int i = 0; i < 16; i++) w[i] = be32(p + i * 4);
    for (int i = 16; i < 80; i++) w[i] = rol(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    for (int i = 0; i < 80; i++) {
        uint32_t f = i < 20 ? (b & c) | (~b & d) : i < 40 ? b ^ c ^ d : i < 60 ? (b & c) | (b & d) | (c & d) : b ^ c ^ d;
        uint32_t k = i < 20 ? 0x5A827999 : i < 40 ? 0x6ED9EBA1 : i < 60 ? 0x8F1BBCDC : 0xCA62C1D6;
        uint32_t t = rol(a, 5) + f + e + k + w[i];
        e = d; d = c; c = rol(b, 30); b = a; a = t;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e;
}

static const uint32_t K256[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};
static void sha256_block(uint32_t *h, const uint8_t *p) {
    uint32_t w[64], s[8];
    for (int i = 0; i < 16; i++) w[i] = be32(p + i * 4);
    for (int i = 16; i < 64; i++) {
        uint32_t a = w[i - 15], b = w[i - 2];
        w[i] = w[i - 16] + (rol(a, 25) ^ rol(a, 14) ^ a >> 3) + w[i - 7] + (rol(b, 15) ^ rol(b, 13) ^ b >> 10);
    }
    memcpy(s, h, sizeof s);
    for (int i = 0; i < 64; i++) {
        uint32_t t1 = s[7] + (rol(s[4], 26) ^ rol(s[4], 21) ^ rol(s[4], 7)) + ((s[4] & s[5]) ^ (~s[4] & s[6])) + K256[i] + w[i];
        uint32_t t2 = (rol(s[0], 30) ^ rol(s[0], 19) ^ rol(s[0], 10)) + ((s[0] & s[1]) ^ (s[0] & s[2]) ^ (s[1] & s[2]));
        memmove(s + 1, s, 28);
        s[4] += t1;
        s[0] = t1 + t2;
    }
    for (int i = 0; i < 8; i++) h[i] += s[i];
}

typedef struct { uint32_t h[8]; uint8_t buf[64]; size_t len; bool sha1; } Sha;

static void sha_start(Sha *s, bool sha1) {
    static const uint32_t i1[8] = {0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0};
    static const uint32_t i2[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
    *s = (Sha){.sha1 = sha1};
    memcpy(s->h, sha1 ? i1 : i2, sizeof s->h);
}
static void sha_add(Sha *s, const uint8_t *p, size_t n) {
    for (size_t i = 0; i < n; i++) {
        s->buf[s->len++ & 63] = p[i];
        if ((s->len & 63) == 0) (s->sha1 ? sha1_block : sha256_block)(s->h, s->buf);
    }
}
static size_t sha_end(Sha *s, uint8_t out[32]) {
    uint64_t bits = (uint64_t)s->len * 8;
    uint8_t b = 0x80;
    sha_add(s, &b, 1);
    b = 0;
    while ((s->len & 63) != 56) sha_add(s, &b, 1);
    for (int i = 7; i >= 0; i--) { b = (uint8_t)(bits >> (i * 8)); sha_add(s, &b, 1); }
    size_t n = s->sha1 ? 20 : 32;
    for (size_t i = 0; i < n; i++) out[i] = (uint8_t)(s->h[i / 4] >> (24 - (i & 3) * 8));
    return n;
}

static void hmac_hex(bool sha1, const uint8_t *key, int32_t kn, const uint8_t *data, int32_t dn, char *hex) {
    if (!hex) return;
    uint8_t k[64] = {0}, pad[64], sum[32];
    Sha s;
    if (kn > 64) { sha_start(&s, sha1); sha_add(&s, key, (size_t)kn); sha_end(&s, k); }
    else if (key && kn > 0) memcpy(k, key, (size_t)kn);
    for (int i = 0; i < 64; i++) pad[i] = k[i] ^ 0x36;
    sha_start(&s, sha1);
    sha_add(&s, pad, 64);
    if (data && dn > 0) sha_add(&s, data, (size_t)dn);
    size_t n = sha_end(&s, sum);
    for (int i = 0; i < 64; i++) pad[i] = k[i] ^ 0x5C;
    sha_start(&s, sha1);
    sha_add(&s, pad, 64);
    sha_add(&s, sum, n);
    n = sha_end(&s, sum);
    for (size_t i = 0; i < n; i++) snprintf(hex + i * 2, 3, "%02x", sum[i]);
}

void diri_crypto_hmac_sha256_hex(const uint8_t *k, int32_t kn, const uint8_t *d, int32_t dn, char *hex) { hmac_hex(false, k, kn, d, dn, hex); }
void diri_crypto_hmac_sha1_hex(const uint8_t *k, int32_t kn, const uint8_t *d, int32_t dn, char *hex) { hmac_hex(true, k, kn, d, dn, hex); }

static size_t copy_str(char *d, const char *s, size_t cap) { return (size_t)snprintf(d, cap, "%s", s); }
#define strlcpy copy_str // glibc before 2.38 and Windows have none
#include "../webhook_server.inc.h"

// ── Web requests ─────────────────────────────────────────────────────────────

typedef struct { uint8_t *p; size_t n; } Body;
#define BODY_MAX (32u << 20)

static bool body_add(Body *b, const void *p, size_t n) {
    if (b->n + n > BODY_MAX) return false;
    uint8_t *q = realloc(b->p, b->n + n + 1);
    if (!q) return false;
    memcpy(q + b->n, p, n);
    b->p = q;
    b->n += n;
    q[b->n] = 0;
    return true;
}

#ifdef _WIN32
// Status, or -1 when nothing answered. post NULL: GET.
static int32_t request(const char *url, const char *headers, const char *post, int32_t post_len, Body *out) {
    wchar_t wurl[4096], host[256], path[4096], *wh = NULL;
    if (!MultiByteToWideChar(CP_UTF8, 0, url, -1, wurl, 4096)) return -1;
    URL_COMPONENTS u = {.dwStructSize = sizeof u, .lpszHostName = host, .dwHostNameLength = 256, .lpszUrlPath = path, .dwUrlPathLength = 4096};
    if (!WinHttpCrackUrl(wurl, 0, 0, &u)) return -1;
    if (headers[0]) {
        int n = MultiByteToWideChar(CP_UTF8, 0, headers, -1, NULL, 0);
        wh = malloc(sizeof(wchar_t) * (size_t)n);
        MultiByteToWideChar(CP_UTF8, 0, headers, -1, wh, n);
    }
    int32_t status = -1;
    HINTERNET s = WinHttpOpen(L"Diri-Odin/2.0", WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, NULL, NULL, 0), c = NULL, r = NULL;
    if (s) WinHttpSetTimeouts(s, 12000, 12000, 12000, 12000);
    if (s) c = WinHttpConnect(s, host, u.nPort, 0);
    if (c) r = WinHttpOpenRequest(c, post ? L"POST" : L"GET", path, NULL, NULL, NULL, u.nScheme == INTERNET_SCHEME_HTTPS ? WINHTTP_FLAG_SECURE : 0);
    if (r && WinHttpSendRequest(r, wh, wh ? (DWORD)-1 : 0, (void *)post, (DWORD)post_len, (DWORD)post_len, 0) && WinHttpReceiveResponse(r, NULL)) {
        DWORD code = 0, size = sizeof code, got = 0;
        WinHttpQueryHeaders(r, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, NULL, &code, &size, NULL);
        status = (int32_t)code;
        char buf[16384];
        while (WinHttpReadData(r, buf, sizeof buf, &got) && got && body_add(out, buf, got)) {}
    }
    if (r) WinHttpCloseHandle(r);
    if (c) WinHttpCloseHandle(c);
    if (s) WinHttpCloseHandle(s);
    free(wh);
    return status;
}
#else
static size_t curl_body(char *p, size_t size, size_t n, void *ctx) { return body_add(ctx, p, size * n) ? size * n : 0; }

static struct {
    void *(*init)(void);
    int (*setopt)(void *, int, ...);
    int (*perform)(void *);
    int (*getinfo)(void *, int, ...);
    void (*cleanup)(void *);
    void *(*append)(void *, const char *);
    void (*free_all)(void *);
} cu;
static pthread_once_t g_curl_once = PTHREAD_ONCE_INIT;
static void curl_open(void) {
    void *h = dlopen("libcurl.so.4", RTLD_NOW);
    if (!h) h = dlopen("libcurl-gnutls.so.4", RTLD_NOW);
    if (!h) return;
    int (*global)(long) = (int (*)(long))dlsym(h, "curl_global_init");
    cu.setopt = (int (*)(void *, int, ...))dlsym(h, "curl_easy_setopt");
    cu.perform = (int (*)(void *))dlsym(h, "curl_easy_perform");
    cu.getinfo = (int (*)(void *, int, ...))dlsym(h, "curl_easy_getinfo");
    cu.cleanup = (void (*)(void *))dlsym(h, "curl_easy_cleanup");
    cu.append = (void *(*)(void *, const char *))dlsym(h, "curl_slist_append");
    cu.free_all = (void (*)(void *))dlsym(h, "curl_slist_free_all");
    if (global && cu.setopt && cu.perform && cu.getinfo && cu.cleanup && cu.append && cu.free_all && global(3) == 0) cu.init = (void *(*)(void))dlsym(h, "curl_easy_init");
}
// curl.h's numbers, which are its ABI: no headers needed to build
enum { OPT_WRITEDATA = 10001, OPT_URL = 10002, OPT_POSTFIELDS = 10015, OPT_USERAGENT = 10018, OPT_HTTPHEADER = 10023, OPT_TIMEOUT = 13, OPT_FOLLOWLOCATION = 52, OPT_POSTFIELDSIZE = 60, OPT_CONNECTTIMEOUT = 78, OPT_NOSIGNAL = 99, OPT_WRITEFUNCTION = 20011, INFO_RESPONSE_CODE = 0x200002 };

static int32_t request(const char *url, const char *headers, const char *post, int32_t post_len, Body *out) {
    pthread_once(&g_curl_once, curl_open);
    void *c = cu.init ? cu.init() : NULL, *list = NULL;
    if (!c) return -1;
    char *h = strdup(headers);
    for (char *save = NULL, *l = strtok_r(h, "\r\n", &save); l; l = strtok_r(NULL, "\r\n", &save)) list = cu.append(list, l);
    cu.setopt(c, OPT_URL, url);
    cu.setopt(c, OPT_USERAGENT, "Diri-Odin/2.0");
    cu.setopt(c, OPT_NOSIGNAL, 1L);
    cu.setopt(c, OPT_TIMEOUT, 12L);
    cu.setopt(c, OPT_CONNECTTIMEOUT, 8L);
    cu.setopt(c, OPT_FOLLOWLOCATION, 1L);
    cu.setopt(c, OPT_WRITEFUNCTION, curl_body);
    cu.setopt(c, OPT_WRITEDATA, out);
    if (list) cu.setopt(c, OPT_HTTPHEADER, list);
    if (post) { cu.setopt(c, OPT_POSTFIELDSIZE, (long)post_len); cu.setopt(c, OPT_POSTFIELDS, post); }
    long code = -1;
    if (cu.perform(c) == 0) cu.getinfo(c, INFO_RESPONSE_CODE, &code);
    if (list) cu.free_all(list);
    cu.cleanup(c);
    free(h);
    return (int32_t)code;
}
#endif


// ── Streaming request (MCP servers) ──────────────────────────────────────────
// Same contract as the macOS one in events_bridge.m: the head, then the body as it arrives, until
// it ends, on_chunk returns 0, nothing arrives for idle_s seconds, or the request fails.
#ifdef _WIN32
int32_t diri_http_stream(const char *method, const char *url, const char *headers, const char *body, int32_t body_len, int32_t idle_s, DiriHttpHeadFn on_head, DiriHttpChunkFn on_chunk, void *ctx) {
    if (!url || !url[0] || !method || !method[0]) return -1;
    wchar_t wurl[4096], host[256], path[4096], wmethod[16], *wh = NULL;
    if (!MultiByteToWideChar(CP_UTF8, 0, url, -1, wurl, 4096)) return -1;
    if (!MultiByteToWideChar(CP_UTF8, 0, method, -1, wmethod, 16)) return -1;
    URL_COMPONENTS u = {.dwStructSize = sizeof u, .lpszHostName = host, .dwHostNameLength = 256, .lpszUrlPath = path, .dwUrlPathLength = 4096};
    if (!WinHttpCrackUrl(wurl, 0, 0, &u)) return -1;
    if (headers && headers[0]) {
        int n = MultiByteToWideChar(CP_UTF8, 0, headers, -1, NULL, 0);
        wh = malloc(sizeof(wchar_t) * (size_t)n);
        if (wh) MultiByteToWideChar(CP_UTF8, 0, headers, -1, wh, n);
    }
    int ms = (idle_s > 0 ? idle_s : 30) * 1000;
    int32_t status = -1;
    HINTERNET s = WinHttpOpen(L"Diri-Odin/2.0", WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, NULL, NULL, 0), c = NULL, r = NULL;
    if (s) WinHttpSetTimeouts(s, ms, ms, ms, ms);
    if (s) c = WinHttpConnect(s, host, u.nPort, 0);
    if (c) r = WinHttpOpenRequest(c, wmethod, path, NULL, NULL, NULL, u.nScheme == INTERNET_SCHEME_HTTPS ? WINHTTP_FLAG_SECURE : 0);
    if (r && WinHttpSendRequest(r, wh, wh ? (DWORD)-1 : 0, (void *)body, (DWORD)(body ? body_len : 0), (DWORD)(body ? body_len : 0), 0) && WinHttpReceiveResponse(r, NULL)) {
        DWORD code = 0, size = sizeof code, got = 0;
        WinHttpQueryHeaders(r, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, NULL, &code, &size, NULL);
        status = (int32_t)code;
        DWORD hn = 0;
        WinHttpQueryHeaders(r, WINHTTP_QUERY_RAW_HEADERS_CRLF, WINHTTP_HEADER_NAME_BY_INDEX, NULL, &hn, WINHTTP_NO_HEADER_INDEX);
        wchar_t *raw = hn ? malloc(hn + sizeof(wchar_t)) : NULL;
        char *head = NULL;
        if (raw && WinHttpQueryHeaders(r, WINHTTP_QUERY_RAW_HEADERS_CRLF, WINHTTP_HEADER_NAME_BY_INDEX, raw, &hn, WINHTTP_NO_HEADER_INDEX)) {
            int n = WideCharToMultiByte(CP_UTF8, 0, raw, (int)(hn / sizeof(wchar_t)), NULL, 0, NULL, NULL);
            head = calloc((size_t)n + 1, 1);
            if (head) {
                WideCharToMultiByte(CP_UTF8, 0, raw, (int)(hn / sizeof(wchar_t)), head, n, NULL, NULL);
                char *line = strchr(head, '\n'); // drop the status line; names lowercased, LF endings
                char *w = head;
                for (char *p = line ? line + 1 : head + n; *p; p++) {
                    if (*p == '\r') continue;
                    *w++ = *p;
                }
                *w = 0;
                for (char *p = head; *p;) {
                    char *colon = strchr(p, ':'), *nl = strchr(p, '\n');
                    for (char *q = p; colon && q < colon && (!nl || q < nl); q++) *q = (char)tolower((unsigned char)*q);
                    if (!nl) break;
                    p = nl + 1;
                }
            }
        }
        if (on_head) on_head(ctx, status, head ? head : "");
        free(head);
        free(raw);
        char buf[16384];
        while (WinHttpReadData(r, buf, sizeof buf, &got) && got) {
            if (on_chunk && on_chunk(ctx, buf, (int32_t)got) == 0) break;
        }
    }
    if (r) WinHttpCloseHandle(r);
    if (c) WinHttpCloseHandle(c);
    if (s) WinHttpCloseHandle(s);
    free(wh);
    return status;
}
#else
typedef struct {
    DiriHttpHeadFn on_head;
    DiriHttpChunkFn on_chunk;
    void *ctx;
    long status;
    bool head_sent, stopped;
    Body head;
} Stream;

static void stream_head(Stream *st) {
    if (st->head_sent) return;
    st->head_sent = true;
    if (st->on_head) st->on_head(st->ctx, (int32_t)st->status, st->head.p ? (const char *)st->head.p : "");
}
static size_t stream_header(char *p, size_t size, size_t n, void *ctx) {
    Stream *st = ctx;
    size_t len = size * n;
    if (len >= 5 && memcmp(p, "HTTP/", 5) == 0) { // a new response (after a redirect or 100): start again
        const char *sp = memchr(p, ' ', len);
        st->status = sp ? strtol(sp + 1, NULL, 10) : -1;
        st->head.n = 0;
        if (st->head.p) st->head.p[0] = 0;
        return len;
    }
    const char *colon = memchr(p, ':', len);
    if (!colon) return len;
    size_t k = (size_t)(colon - p), v0 = k + 1;
    while (v0 < len && (p[v0] == ' ' || p[v0] == '\t')) v0++;
    size_t v1 = len;
    while (v1 > v0 && (p[v1 - 1] == '\r' || p[v1 - 1] == '\n' || p[v1 - 1] == ' ')) v1--;
    char line[8192];
    if (k + 3 + (v1 - v0) >= sizeof line) return len;
    for (size_t i = 0; i < k; i++) line[i] = (char)tolower((unsigned char)p[i]);
    size_t o = k;
    line[o++] = ':';
    line[o++] = ' ';
    memcpy(line + o, p + v0, v1 - v0);
    o += v1 - v0;
    line[o++] = '\n';
    body_add(&st->head, line, o);
    return len;
}
static size_t stream_body(char *p, size_t size, size_t n, void *ctx) {
    Stream *st = ctx;
    stream_head(st);
    if (st->on_chunk && st->on_chunk(st->ctx, p, (int32_t)(size * n)) == 0) {
        st->stopped = true;
        return 0;
    }
    return size * n;
}

enum { OPT_HEADERDATA = 10029, OPT_CUSTOMREQUEST = 10036, OPT_HEADERFUNCTION = 20079, OPT_LOW_SPEED_LIMIT = 19, OPT_LOW_SPEED_TIME = 20, OPT_NOBODY = 44 };

int32_t diri_http_stream(const char *method, const char *url, const char *headers, const char *body, int32_t body_len, int32_t idle_s, DiriHttpHeadFn on_head, DiriHttpChunkFn on_chunk, void *ctx) {
    if (!url || !url[0] || !method || !method[0]) return -1;
    pthread_once(&g_curl_once, curl_open);
    void *c = cu.init ? cu.init() : NULL, *list = NULL;
    if (!c) return -1;
    char *h = strdup(headers ? headers : "");
    for (char *save = NULL, *l = strtok_r(h, "\r\n", &save); l; l = strtok_r(NULL, "\r\n", &save)) list = cu.append(list, l);
    Stream st = {.on_head = on_head, .on_chunk = on_chunk, .ctx = ctx, .status = -1};
    cu.setopt(c, OPT_URL, url);
    cu.setopt(c, OPT_USERAGENT, "Diri-Odin/2.0");
    cu.setopt(c, OPT_NOSIGNAL, 1L);
    cu.setopt(c, OPT_CONNECTTIMEOUT, 15L);
    cu.setopt(c, OPT_LOW_SPEED_LIMIT, 1L);
    cu.setopt(c, OPT_LOW_SPEED_TIME, (long)(idle_s > 0 ? idle_s : 30));
    cu.setopt(c, OPT_FOLLOWLOCATION, 1L);
    cu.setopt(c, OPT_HEADERFUNCTION, stream_header);
    cu.setopt(c, OPT_HEADERDATA, &st);
    cu.setopt(c, OPT_WRITEFUNCTION, stream_body);
    cu.setopt(c, OPT_WRITEDATA, &st);
    cu.setopt(c, OPT_CUSTOMREQUEST, method);
    if (strcmp(method, "HEAD") == 0) cu.setopt(c, OPT_NOBODY, 1L);
    if (list) cu.setopt(c, OPT_HTTPHEADER, list);
    if (body && body_len > 0) { cu.setopt(c, OPT_POSTFIELDSIZE, (long)body_len); cu.setopt(c, OPT_POSTFIELDS, body); }
    int rc = cu.perform(c);
    if (rc == 0 || st.stopped || st.status > 0) stream_head(&st);
    if (list) cu.free_all(list);
    cu.cleanup(c);
    free(h);
    free(st.head.p);
    return st.head_sent ? (int32_t)st.status : -1;
}
#endif

int32_t plat_http_get(const char *url, uint8_t **out) {
    Body b = {0};
    int32_t code = request(url, "", NULL, 0, &b);
    if (code < 200 || code > 299 || !b.n) { free(b.p); *out = NULL; return -1; }
    *out = b.p;
    return (int32_t)b.n;
}

int32_t diri_http_post_json(const char *url, const char *auth, const char *extra, const char *body, int32_t len, char *resp, int32_t cap) {
    if (resp && cap > 0) resp[0] = 0;
    if (!url || !url[0]) return -1;
    char headers[8192];
    int n = snprintf(headers, sizeof headers, "Content-Type: application/json; charset=utf-8\r\n");
    if (auth && auth[0]) n += snprintf(headers + n, sizeof headers - (size_t)n, "Authorization: %s\r\n", auth);
    for (const char *p = extra ? extra : ""; *p && n < (int)sizeof headers - 4;) { // "Name: value" lines
        size_t l = strcspn(p, "\r\n");
        if (l && memchr(p, ':', l) && n + (int)l + 3 < (int)sizeof headers) n += snprintf(headers + n, sizeof headers - (size_t)n, "%.*s\r\n", (int)l, p);
        p += l + strspn(p + l, "\r\n");
    }
    Body b = {0};
    int32_t code = request(url, headers, body && len > 0 ? body : "{}", body && len > 0 ? len : 2, &b);
    if (resp && cap > 0 && b.p) {
        size_t k = b.n < (size_t)cap - 1 ? b.n : (size_t)cap - 1;
        memcpy(resp, b.p, k);
        resp[k] = 0;
    }
    free(b.p);
    return code;
}
