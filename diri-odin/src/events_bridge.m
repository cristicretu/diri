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

#include "webhook_server.inc.h"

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

// ── 5. Streaming HTTP request (MCP servers: Streamable HTTP, SSE, OAuth) ─────
// One request of any method; the response head, then its body as it arrives. Blocks the calling
// thread (never the main one) until the body ends, the chunk callback returns 0, nothing arrives
// for idle_s seconds, or the request fails.

@interface DiriHttpStream : NSObject <NSURLSessionDataDelegate>
@property(nonatomic) DiriHttpHeadFn onHead;
@property(nonatomic) DiriHttpChunkFn onChunk;
@property(nonatomic) void *ctx;
@property(nonatomic) int32_t status;
@property(nonatomic) BOOL headSent;
@property(nonatomic, strong) dispatch_semaphore_t done;
@end

@implementation DiriHttpStream
- (void)sendHead:(NSURLResponse *)response {
    if (self.headSent) return;
    self.headSent = YES;
    NSMutableString *h = [NSMutableString string];
    if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
        NSHTTPURLResponse *r = (NSHTTPURLResponse *)response;
        self.status = (int32_t)r.statusCode;
        [r.allHeaderFields enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
            (void)stop;
            if ([k isKindOfClass:[NSString class]] && [v isKindOfClass:[NSString class]]) {
                [h appendFormat:@"%@: %@\n", [(NSString *)k lowercaseString], v];
            }
        }];
    }
    if (self.onHead) self.onHead(self.ctx, self.status, h.UTF8String ? h.UTF8String : "");
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    (void)session; (void)task;
    [self sendHead:response];
    completionHandler(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    (void)session;
    __block BOOL keep = YES;
    [data enumerateByteRangesUsingBlock:^(const void *bytes, NSRange range, BOOL *stop) {
        if (keep && self.onChunk && self.onChunk(self.ctx, (const char *)bytes, (int32_t)range.length) == 0) {
            keep = NO;
            *stop = YES;
        }
    }];
    if (!keep) [task cancel];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    (void)session; (void)error;
    if (task.response) [self sendHead:task.response];
    dispatch_semaphore_signal(self.done);
}
@end

int32_t diri_http_stream(const char *method, const char *url, const char *headers, const char *body, int32_t body_len, int32_t idle_s, DiriHttpHeadFn on_head, DiriHttpChunkFn on_chunk, void *ctx) {
    if (!url || !url[0] || !method || !method[0]) return -1;
    @autoreleasepool {
        NSURL *nsURL = [NSURL URLWithString:[NSString stringWithUTF8String:url] ?: @""];
        if (!nsURL || !nsURL.scheme) return -1;
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:nsURL];
        req.HTTPMethod = [NSString stringWithUTF8String:method];
        req.timeoutInterval = idle_s > 0 ? idle_s : 30;
        [req setValue:@"Diri-Odin/2.0" forHTTPHeaderField:@"User-Agent"];
        NSString *hs = headers ? [NSString stringWithUTF8String:headers] : nil;
        for (NSString *line in [hs ?: @"" componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
            NSRange colon = [line rangeOfString:@":"];
            if (colon.location == NSNotFound || colon.location == 0) continue;
            NSString *k = [[line substringToIndex:colon.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            NSString *v = [[line substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (k.length > 0) [req setValue:v forHTTPHeaderField:k];
        }
        if (body && body_len > 0) req.HTTPBody = [NSData dataWithBytes:body length:(NSUInteger)body_len];

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = idle_s > 0 ? idle_s : 30;
        cfg.timeoutIntervalForResource = 24 * 3600;
        cfg.HTTPCookieStorage = nil;
        cfg.URLCache = nil;
        DiriHttpStream *st = [DiriHttpStream new];
        st.onHead = on_head;
        st.onChunk = on_chunk;
        st.ctx = ctx;
        st.status = -1;
        st.done = dispatch_semaphore_create(0);
        NSOperationQueue *q = [NSOperationQueue new];
        q.maxConcurrentOperationCount = 1;
        NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg delegate:st delegateQueue:q];
        NSURLSessionDataTask *task = [session dataTaskWithRequest:req];
        [task resume];
        dispatch_semaphore_wait(st.done, DISPATCH_TIME_FOREVER);
        [session finishTasksAndInvalidate];
        return st.headSent ? st.status : -1;
    }
}
