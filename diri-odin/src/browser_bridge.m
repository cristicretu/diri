// Native macOS WKWebView Browser preview host bridge for Diri 2.0.
// Pool of up to MAX_BROWSER_SESSIONS independent WKWebView instances sharing
// WKWebsiteDataStore.defaultDataStore (persistent localhost logins/cookies),
// Web Inspector / DevTools enabled, zero white flash in dark mode, and full
// support for single-tab + up to 4 side-by-side Dia split panes.

#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <WebKit/WebKit.h>
#include <dlfcn.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define MAX_BROWSER_SESSIONS 16

#ifndef DIRI_BROWSER_STATE_DEFINED
#define DIRI_BROWSER_STATE_DEFINED
typedef struct {
    char url[512];
    char title[160];
    bool can_go_back;
    bool can_go_forward;
    bool is_loading;
    float progress;
    char error_text[256];
} DiriBrowserState;
#endif

_Static_assert(sizeof(DiriBrowserState) == 936, "DiriBrowserState ABI layout mismatch");

// Implemented in platform_macos.m
extern NSView *diri_os_get_metal_view(void);
extern float diri_os_get_ui_zoom(void);
extern void diri_os_request_render(void);
extern void diri_os_snapshot_upload(int32_t owner, CGImageRef img);
extern void diri_os_snapshot_clear(int32_t owner);
extern int32_t diri_os_snapshot_owner(void);

// Forward declarations of public C ABI
int32_t diri_os_browser_create(const char *initial_url);
void diri_os_browser_destroy(int32_t slot);
void diri_os_browser_navigate(int32_t slot, const char *url);
void diri_os_browser_reload(int32_t slot);
void diri_os_browser_stop(int32_t slot);
void diri_os_browser_go_back(int32_t slot);
void diri_os_browser_go_forward(int32_t slot);
void diri_os_browser_set_frame(int32_t slot, float x, float y, float w, float h, bool visible);
void diri_os_browser_set_corners(int32_t slot, float radius, bool left, bool right); // the page's bottom corners
void diri_os_browser_hide_all(void);
void diri_os_browser_hide_all_except(
    int32_t active_slot_a,
    int32_t active_slot_b,
    int32_t active_slot_c,
    int32_t active_slot_d
);
bool diri_os_browser_get_state(int32_t slot, DiriBrowserState *out_state);
int32_t diri_os_browser_obscure(int32_t slot);
bool diri_os_browser_read_page(int32_t slot);
int32_t diri_os_browser_page_poll(int32_t slot, char *out, int32_t cap);
bool diri_os_browser_annot_begin(int32_t slot);
void diri_os_browser_annot_end(int32_t slot);
bool diri_os_browser_annot_hit(int32_t slot, float x, float y);
int32_t diri_os_browser_annot_hit_poll(int32_t slot, char *out_json, int32_t cap);
void diri_os_browser_set_ephemeral(bool on);

static void *kDiriBrowserKVOContext = &kDiriBrowserKVOContext;

static void copy_nsstring_utf8(NSString *s, char *dst, size_t cap) {
    if (!dst || cap == 0) return;
    dst[0] = '\0';
    if (!s || s.length == 0) return;
    const char *utf8 = [s UTF8String];
    if (!utf8) return;
    size_t n = strlen(utf8);
    if (n >= cap) n = cap - 1;
    memcpy(dst, utf8, n);
    dst[n] = '\0';
}

static bool is_all_digits(NSString *s) {
    if (!s || s.length == 0 || s.length > 5) return false;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c < '0' || c > '9') return false;
    }
    NSInteger port = [s integerValue];
    return port >= 1 && port <= 65535;
}

static NSString *normalize_browser_url_ns(const char *raw_cstr) {
    // Empty stays empty: a new tab loads nothing (the Odin side draws the new-tab page).
    if (!raw_cstr || !raw_cstr[0]) {
        return @"";
    }
    NSString *raw = [NSString stringWithUTF8String:raw_cstr];
    if (!raw) return @"";
    NSString *s = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (s.length == 0) {
        return @"";
    }

    NSString *low = [s lowercaseString];
    if ([low hasPrefix:@"http://"] || [low hasPrefix:@"https://"] ||
        [low hasPrefix:@"file://"] || [low hasPrefix:@"about:"]) {
        return s;
    }

    // Bare port: "3000" or ":3000" -> "http://localhost:3000"
    if ([s hasPrefix:@":"] && is_all_digits([s substringFromIndex:1])) {
        return [NSString stringWithFormat:@"http://localhost%@", s];
    }
    if (is_all_digits(s)) {
        return [NSString stringWithFormat:@"http://localhost:%@", s];
    }

    // Localhost / loopback / .local / explicit host:port -> http://
    if ([low isEqualToString:@"localhost"] ||
        [low hasPrefix:@"localhost:"] ||
        [low hasPrefix:@"localhost/"] ||
        [low hasPrefix:@"127.0.0.1"] ||
        [low hasPrefix:@"0.0.0.0"] ||
        [low hasPrefix:@"[::1]"]) {
        return [NSString stringWithFormat:@"http://%@", s];
    }

    NSRange space_rng = [s rangeOfCharacterFromSet:[NSCharacterSet whitespaceCharacterSet]];
    if (space_rng.location == NSNotFound) {
        NSRange slash_rng = [s rangeOfString:@"/"];
        NSString *host_part = (slash_rng.location != NSNotFound) ? [s substringToIndex:slash_rng.location] : s;
        NSString *host_low = [host_part lowercaseString];
        if ([host_low hasSuffix:@".local"] || [host_low hasSuffix:@".localhost"] ||
            [host_low containsString:@".local:"] || [host_low containsString:@".localhost:"]) {
            return [NSString stringWithFormat:@"http://%@", s];
        }
        if ([host_part containsString:@":"]) {
            return [NSString stringWithFormat:@"http://%@", s];
        }
        if ([host_part containsString:@"."]) {
            return [NSString stringWithFormat:@"https://%@", s];
        }
    }

    // Fallback: encode as search query if spaces or bare word
    NSString *encoded = [s stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
    if (encoded.length > 0) {
        return [NSString stringWithFormat:@"https://www.google.com/search?q=%@", encoded];
    }
    return @"http://localhost:3000";
}

@class DiriBrowserDelegate;

typedef struct {
    bool active;
    bool observing;
    WKWebView *web_view;
    DiriBrowserDelegate *delegate;
    DiriBrowserState state;
    char requested_url[512];
    // Overlay snapshot: 0 = live view, 1 = snapshot pending, 2 = snapshot drawn by Metal, -1 = none
    int32_t snap_state;
    uint32_t snap_gen;
    bool snap_marked;   // diri_os_browser_obscure called since the last hide_all_except pass
    bool had_focus;     // the page had keyboard focus when the overlay took it
    // What the page shows (side_panes.odin): 0 = not asked, 1 = reading, 2 = page_json ready
    int32_t page_state;
    NSString *page_json;
    // Marking up the page (browser_annotate.odin): the picture of it on screen, and the element
    // under the pointer (0 = not asked, 1 = asking, 2 = hit_json ready)
    bool annotating;
    CGImageRef annot_img;
    int32_t hit_state;
    uint32_t hit_gen;
    NSString *hit_json;
} BrowserSlot;

static BrowserSlot g_browser_slots[MAX_BROWSER_SESSIONS];

static void browser_slot_sync_from_webview(int32_t slot) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return;
    BrowserSlot *bs = &g_browser_slots[slot];
    WKWebView *wv = bs->web_view;
    if (!wv) return;

    NSString *abs_url = wv.URL.absoluteString;
    if (abs_url && abs_url.length > 0) {
        copy_nsstring_utf8(abs_url, bs->state.url, sizeof(bs->state.url));
    } else if (bs->requested_url[0] != '\0') {
        strncpy(bs->state.url, bs->requested_url, sizeof(bs->state.url) - 1);
        bs->state.url[sizeof(bs->state.url) - 1] = '\0';
    }

    copy_nsstring_utf8(wv.title, bs->state.title, sizeof(bs->state.title));
    bs->state.can_go_back = wv.canGoBack ? true : false;
    bs->state.can_go_forward = wv.canGoForward ? true : false;
    bs->state.is_loading = wv.isLoading ? true : false;
    double prog = wv.estimatedProgress;
    if (prog < 0.0) prog = 0.0;
    if (prog > 1.0) prog = 1.0;
    bs->state.progress = (float)prog;
}

static void browser_slot_release_focus_if_needed(WKWebView *wv) {
    if (!wv) return;
    NSView *host = diri_os_get_metal_view();
    if (!host || !host.window) return;
    NSResponder *fr = host.window.firstResponder;
    if ([fr isKindOfClass:[NSView class]] && [(NSView *)fr isDescendantOf:wv]) {
        [host.window makeFirstResponder:host];
    }
}

int32_t diri_os_browser_focused_slot(void) {
    NSView *host = diri_os_get_metal_view();
    if (!host || !host.window) return -1;
    NSResponder *fr = host.window.firstResponder;
    if (![fr isKindOfClass:[NSView class]] || fr == host) return -1;
    NSView *v = (NSView *)fr;
    for (int32_t i = 0; i < MAX_BROWSER_SESSIONS; i++) {
        BrowserSlot *bs = &g_browser_slots[i];
        if (bs->active && bs->web_view && !bs->web_view.hidden && [v isDescendantOf:bs->web_view]) {
            return i;
        }
    }
    return -1;
}

void diri_os_browser_blur(void) {
    int32_t slot = diri_os_browser_focused_slot();
    if (slot >= 0) {
        browser_slot_release_focus_if_needed(g_browser_slots[slot].web_view);
    }
}

static void browser_slot_attach_to_host(BrowserSlot *bs) {
    if (!bs || !bs->web_view) return;
    NSView *host = diri_os_get_metal_view();
    if (!host) return;
    if (bs->web_view.superview != host) {
        [bs->web_view removeFromSuperview];
        [host addSubview:bs->web_view];
    }
}

static NSMutableArray<NSString *> *g_links;

static void browser_queue_link(NSString *url) {
    if (!g_links) g_links = [NSMutableArray array];
    if (url.length == 0 || g_links.count >= 8) return;
    [g_links addObject:url];
    diri_os_request_render();
}

int32_t diri_os_browser_take_link(char *out, int32_t cap) {
    while (g_links.count > 0) {
        NSString *u = g_links.firstObject;
        [g_links removeObjectAtIndex:0];
        NSUInteger n = [u lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        if (n == 0 || n > (NSUInteger)cap) continue;
        memcpy(out, u.UTF8String, n);
        return (int32_t)n;
    }
    return 0;
}

static void browser_draws_background(WKWebView *wv, bool on);

@interface DiriBrowserDelegate : NSObject <WKNavigationDelegate, WKUIDelegate>
@property (nonatomic, assign) int32_t slotIndex;
@end

@implementation DiriBrowserDelegate

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    (void)keyPath;
    (void)object;
    (void)change;
    if (context != kDiriBrowserKVOContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    browser_slot_sync_from_webview(self.slotIndex);
    diri_os_request_render();
}

- (void)webView:(WKWebView *)webView didStartProvisionalNavigation:(WKNavigation *)navigation {
    (void)webView;
    (void)navigation;
    int32_t s = self.slotIndex;
    if (s >= 0 && s < MAX_BROWSER_SESSIONS && g_browser_slots[s].active) {
        g_browser_slots[s].state.error_text[0] = '\0';
        browser_slot_sync_from_webview(s);
        g_browser_slots[s].state.is_loading = true;
        diri_os_request_render();
    }
}

// A page that sets no background is dark text on nothing until it has loaded, then on white, as in
// any browser. Nothing is drawn behind it before that, so a dark page doesn't flash white.
- (void)webView:(WKWebView *)webView didCommitNavigation:(WKNavigation *)navigation {
    browser_draws_background(webView, false);
    (void)navigation;
    int32_t s = self.slotIndex;
    if (s >= 0 && s < MAX_BROWSER_SESSIONS && g_browser_slots[s].active) {
        g_browser_slots[s].state.error_text[0] = '\0';
        browser_slot_sync_from_webview(s);
        diri_os_request_render();
    }
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    browser_draws_background(webView, true);
    (void)navigation;
    int32_t s = self.slotIndex;
    if (s >= 0 && s < MAX_BROWSER_SESSIONS && g_browser_slots[s].active) {
        g_browser_slots[s].state.error_text[0] = '\0';
        browser_slot_sync_from_webview(s);
        g_browser_slots[s].state.is_loading = false;
        g_browser_slots[s].state.progress = 1.0f;
        diri_os_request_render();
    }
}

- (void)recordNavigationError:(NSError *)error {
    if (!error) return;
    // Ignore normal cancellations (e.g. rapid redirects or superseded loads)
    if ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled) {
        return;
    }
    if ([error.domain isEqualToString:@"WebKitErrorDomain"] && error.code == 102) {
        return;
    }
    int32_t s = self.slotIndex;
    if (s >= 0 && s < MAX_BROWSER_SESSIONS && g_browser_slots[s].active) {
        // "<code>\t<description>": the Odin side turns NSURLError codes into plain sentences
        // (browser_error_message) and only shows WebKit's own wording for codes it doesn't know.
        long code = [error.domain isEqualToString:NSURLErrorDomain] ? (long)error.code : 0;
        NSString *enc = [NSString stringWithFormat:@"%ld\t%@", code, error.localizedDescription ?: @""];
        copy_nsstring_utf8(enc,
                           g_browser_slots[s].state.error_text,
                           sizeof(g_browser_slots[s].state.error_text));
        browser_slot_sync_from_webview(s);
        g_browser_slots[s].state.is_loading = false;
        diri_os_request_render();
    }
}

- (void)webView:(WKWebView *)webView
    didFailProvisionalNavigation:(WKNavigation *)navigation
                       withError:(NSError *)error {
    (void)webView;
    (void)navigation;
    [self recordNavigationError:error];
}

- (void)webView:(WKWebView *)webView
    didFailNavigation:(WKNavigation *)navigation
            withError:(NSError *)error {
    (void)webView;
    (void)navigation;
    [self recordNavigationError:error];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    (void)webView;
    int32_t s = self.slotIndex;
    if (s >= 0 && s < MAX_BROWSER_SESSIONS && g_browser_slots[s].active) {
        strncpy(g_browser_slots[s].state.error_text,
                "crashed\t",
                sizeof(g_browser_slots[s].state.error_text) - 1);
        g_browser_slots[s].state.error_text[sizeof(g_browser_slots[s].state.error_text) - 1] = '\0';
        g_browser_slots[s].state.is_loading = false;
        diri_os_request_render();
    }
}

// A middle-click or ⌘-click on a link opens it in its own tab (browser_links_tick). Everything else does
// what WebKit does without this method.
- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationAction:(WKNavigationAction *)action
                    decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    (void)webView;
    NSURL *url = action.request.URL;
    NSString *scheme = url.scheme.lowercaseString;
    bool web = [scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"];
    // WebKit numbers the buttons as bits: 1 left, 2 right, 4 middle.
    bool own_tab = action.navigationType == WKNavigationTypeLinkActivated &&
                   (action.buttonNumber == 4 || (action.modifierFlags & NSEventModifierFlagCommand));
    if (web && own_tab) {
        browser_queue_link(url.absoluteString);
        decisionHandler(WKNavigationActionPolicyCancel);
        return;
    }
    if (!action.targetFrame || !url || action.shouldPerformDownload || [NSURLConnection canHandleRequest:action.request]) {
        decisionHandler(WKNavigationActionPolicyAllow);
        return;
    }
    if (!url.isFileURL) [[NSWorkspace sharedWorkspace] openURL:url];
    decisionHandler(WKNavigationActionPolicyCancel);
}

// Handle target="_blank" and window.open() by loading in the same tab instead of silently dropping!
- (WKWebView *)webView:(WKWebView *)webView
    createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
               forNavigationAction:(WKNavigationAction *)navigationAction
                    windowFeatures:(WKWindowFeatures *)windowFeatures {
    (void)configuration;
    (void)windowFeatures;
    if (!navigationAction.targetFrame || !navigationAction.targetFrame.isMainFrame) {
        if (navigationAction.request.URL) {
            [webView loadRequest:navigationAction.request];
        }
    }
    return nil;
}

- (void)webView:(WKWebView *)webView
    runJavaScriptAlertPanelWithMessage:(NSString *)message
                      initiatedByFrame:(WKFrameInfo *)frame
                     completionHandler:(void (^)(void))completionHandler {
    (void)webView;
    (void)frame;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = message ?: @"";
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
    if (completionHandler) completionHandler();
}

- (void)webView:(WKWebView *)webView
    runJavaScriptConfirmPanelWithMessage:(NSString *)message
                        initiatedByFrame:(WKFrameInfo *)frame
                       completionHandler:(void (^)(BOOL result))completionHandler {
    (void)webView;
    (void)frame;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = message ?: @"";
    [alert addButtonWithTitle:@"OK"];
    [alert addButtonWithTitle:@"Cancel"];
    NSModalResponse resp = [alert runModal];
    if (completionHandler) completionHandler(resp == NSAlertFirstButtonReturn);
}

@end

// Where pages keep cookies and site data (browser_cookies.odin): on disk, or in memory until Diri quits.
static bool g_store_ephemeral;
static WKWebsiteDataStore *g_ephemeral_store;

static WKWebsiteDataStore *browser_data_store(void) {
    Class cls = NSClassFromString(@"WKWebsiteDataStore");
    if (!g_store_ephemeral) return [(id)cls defaultDataStore];
    if (!g_ephemeral_store) g_ephemeral_store = [(id)cls nonPersistentDataStore];
    return g_ephemeral_store;
}

static void browser_slot_end_obscure(int32_t slot, bool restore_focus);

static void browser_draws_background(WKWebView *wv, bool on) {
    @try {
        [wv setValue:@(on) forKey:@"drawsBackground"];
    } @catch (NSException *ex) {
        (void)ex;
    }
}

static NSArray<NSString *> *browser_kvo_keys(void) {
    return @[@"title", @"URL", @"loading", @"estimatedProgress", @"canGoBack", @"canGoForward"];
}

static bool ensure_webkit_loaded(void) {
    static bool ok = false;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ok = (dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_LAZY | RTLD_GLOBAL) != NULL)
          && (NSClassFromString(@"WKWebView") != Nil);
    });
    return ok;
}

int32_t diri_os_browser_create(const char *initial_url) {
    if (!ensure_webkit_loaded()) return -1;
    @autoreleasepool {
        int32_t slot = -1;
        for (int32_t i = 0; i < MAX_BROWSER_SESSIONS; i++) {
            if (!g_browser_slots[i].active) {
                slot = i;
                break;
            }
        }
        if (slot < 0) return -1;

        Class cls_cfg = NSClassFromString(@"WKWebViewConfiguration");
        Class cls_store = NSClassFromString(@"WKWebsiteDataStore");
        Class cls_wv = NSClassFromString(@"WKWebView");
        if (!cls_cfg || !cls_store || !cls_wv) return -1;

        WKWebViewConfiguration *cfg = [[cls_cfg alloc] init];
        cfg.websiteDataStore = browser_data_store();
        cfg.defaultWebpagePreferences.allowsContentJavaScript = YES;
        @try {
            [cfg.preferences setValue:@YES forKey:@"developerExtrasEnabled"];
        } @catch (NSException *ex) {
            (void)ex;
        }

        WKWebView *wv = [[cls_wv alloc] initWithFrame:NSMakeRect(0, 0, 100, 100) configuration:cfg];
        if (!wv) return -1;

        if (@available(macOS 13.3, *)) {
            wv.inspectable = YES;
        }
        // Dark-mode matching & transparent background while loading so zero white flash!
        browser_draws_background(wv, false);
        if (@available(macOS 12.0, *)) {
            wv.underPageBackgroundColor = [NSColor clearColor];
        }
        wv.allowsBackForwardNavigationGestures = YES;
        wv.allowsMagnification = YES;
        wv.hidden = YES;

        DiriBrowserDelegate *del = [[DiriBrowserDelegate alloc] init];
        del.slotIndex = slot;
        wv.navigationDelegate = del;
        wv.UIDelegate = del;

        BrowserSlot *bs = &g_browser_slots[slot];
        memset(&bs->state, 0, sizeof(bs->state));
        bs->requested_url[0] = '\0';
        bs->web_view = wv;
        bs->delegate = del;
        bs->active = true;
        bs->page_state = 0;
        bs->page_json = nil;
        bs->hit_state = 0;
        bs->hit_json = nil;

        for (NSString *key in browser_kvo_keys()) {
            [wv addObserver:del forKeyPath:key options:NSKeyValueObservingOptionNew context:kDiriBrowserKVOContext];
        }
        bs->observing = true;

        browser_slot_attach_to_host(bs);

        // Normalize and load initial URL immediately
        NSString *norm = normalize_browser_url_ns(initial_url);
        copy_nsstring_utf8(norm, bs->requested_url, sizeof(bs->requested_url));
        copy_nsstring_utf8(norm, bs->state.url, sizeof(bs->state.url));
        NSURL *u = norm.length > 0 ? [NSURL URLWithString:norm] : nil;
        if (u) {
            NSURLRequest *req = [NSURLRequest requestWithURL:u];
            [wv loadRequest:req];
            bs->state.is_loading = true;
        }

        diri_os_request_render();
        return slot;
    }
}

void diri_os_browser_destroy(int32_t slot) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS) return;
    @autoreleasepool {
        BrowserSlot *bs = &g_browser_slots[slot];
        if (!bs->active) return;
        browser_slot_end_obscure(slot, false);

        WKWebView *wv = bs->web_view;
        DiriBrowserDelegate *del = bs->delegate;

        bs->active = false;
        if (wv) {
            browser_slot_release_focus_if_needed(wv);
            if (bs->observing && del) {
                for (NSString *key in browser_kvo_keys()) {
                    @try {
                        [wv removeObserver:del forKeyPath:key context:kDiriBrowserKVOContext];
                    } @catch (NSException *ex) {
                        (void)ex;
                    }
                }
            }
            wv.navigationDelegate = nil;
            wv.UIDelegate = nil;
            [wv stopLoading];
            [wv removeFromSuperview];
        }
        bs->observing = false;
        bs->web_view = nil;
        bs->delegate = nil;
        diri_os_browser_annot_end(slot);
        memset(&bs->state, 0, sizeof(bs->state));
        bs->requested_url[0] = '\0';
    }
}

void diri_os_browser_navigate(int32_t slot, const char *url) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return;
    @autoreleasepool {
        BrowserSlot *bs = &g_browser_slots[slot];
        WKWebView *wv = bs->web_view;
        if (!wv) return;

        NSString *norm = normalize_browser_url_ns(url);
        copy_nsstring_utf8(norm, bs->requested_url, sizeof(bs->requested_url));
        copy_nsstring_utf8(norm, bs->state.url, sizeof(bs->state.url));
        bs->state.error_text[0] = '\0';

        NSURL *u = [NSURL URLWithString:norm];
        if (!u) {
            strncpy(bs->state.error_text, "invalid\t", sizeof(bs->state.error_text) - 1);
            bs->state.error_text[sizeof(bs->state.error_text) - 1] = '\0';
            diri_os_request_render();
            return;
        }
        [wv loadRequest:[NSURLRequest requestWithURL:u]];
        bs->state.is_loading = true;
        diri_os_request_render();
    }
}

void diri_os_browser_reload(int32_t slot) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return;
    @autoreleasepool {
        BrowserSlot *bs = &g_browser_slots[slot];
        WKWebView *wv = bs->web_view;
        if (!wv) return;
        bs->state.error_text[0] = '\0';
        if (wv.URL) {
            [wv reload];
        } else if (bs->requested_url[0] != '\0') {
            NSString *norm = normalize_browser_url_ns(bs->requested_url);
            NSURL *u = [NSURL URLWithString:norm];
            if (u) [wv loadRequest:[NSURLRequest requestWithURL:u]];
        }
        bs->state.is_loading = true;
        diri_os_request_render();
    }
}

void diri_os_browser_stop(int32_t slot) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return;
    @autoreleasepool {
        BrowserSlot *bs = &g_browser_slots[slot];
        if (bs->web_view) {
            [bs->web_view stopLoading];
            browser_slot_sync_from_webview(slot);
            bs->state.is_loading = false;
            diri_os_request_render();
        }
    }
}

void diri_os_browser_go_back(int32_t slot) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return;
    @autoreleasepool {
        BrowserSlot *bs = &g_browser_slots[slot];
        if (bs->web_view && bs->web_view.canGoBack) {
            bs->state.error_text[0] = '\0';
            [bs->web_view goBack];
        }
    }
}

void diri_os_browser_go_forward(int32_t slot) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return;
    @autoreleasepool {
        BrowserSlot *bs = &g_browser_slots[slot];
        if (bs->web_view && bs->web_view.canGoForward) {
            bs->state.error_text[0] = '\0';
            [bs->web_view goForward];
        }
    }
}

// Drop a slot's overlay snapshot and give the page its keyboard focus back if the overlay took it.
static void browser_slot_end_obscure(int32_t slot, bool restore_focus) {
    BrowserSlot *bs = &g_browser_slots[slot];
    if (bs->snap_state == 0) return;
    bs->snap_state = 0;
    bs->snap_gen++;
    diri_os_snapshot_clear(slot);
    WKWebView *wv = bs->web_view;
    if (restore_focus && bs->had_focus && wv && !wv.hidden) {
        NSView *host = diri_os_get_metal_view();
        if (host && host.window && host.window.firstResponder == host) {
            [host.window makeFirstResponder:wv];
        }
    }
    bs->had_focus = false;
}

static bool browser_annot_on_screen(void) {
    for (int32_t i = 0; i < MAX_BROWSER_SESSIONS; i++) {
        if (g_browser_slots[i].active && g_browser_slots[i].annotating && g_browser_slots[i].annot_img) return true;
    }
    return false;
}

// Called every frame an overlay (palette, menu, peek, drag) covers a browser pane. The live WKWebView
// is a native view above the Metal layer, so it must be hidden for overlays to show on top; instead
// of leaving a blank pane it is replaced by a snapshot that Metal draws in its place.
// Returns 0 while the snapshot is pending (live view stays up, keep it visible), 1 when the snapshot
// texture is ready (live view hidden: draw a kind-4 quad), -1 when there is none (view hidden).
int32_t diri_os_browser_obscure(int32_t slot) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return -1;
    @autoreleasepool {
        BrowserSlot *bs = &g_browser_slots[slot];
        WKWebView *wv = bs->web_view;
        if (!wv) return -1;
        bs->snap_marked = true;
        if (bs->snap_state == 0) {
            // Keystrokes belong to the overlay from this moment on, not to the page underneath.
            NSView *host = diri_os_get_metal_view();
            NSResponder *fr = host.window.firstResponder;
            bs->had_focus = [fr isKindOfClass:[NSView class]] && [(NSView *)fr isDescendantOf:wv];
            if (bs->had_focus) [host.window makeFirstResponder:host];
            if (wv.hidden || wv.bounds.size.width < 2 || wv.bounds.size.height < 2) {
                bs->snap_state = -1;
            } else {
                bs->snap_state = 1;
                uint32_t gen = ++bs->snap_gen;
                WKSnapshotConfiguration *cfg = [[NSClassFromString(@"WKSnapshotConfiguration") alloc] init];
                cfg.afterScreenUpdates = NO;
                [wv takeSnapshotWithConfiguration:cfg completionHandler:^(NSImage *img, NSError *err) {
                    (void)err;
                    BrowserSlot *b = &g_browser_slots[slot];
                    if (!b->active || b->snap_gen != gen || b->snap_state != 1) return;
                    CGImageRef cg = img ? [img CGImageForProposedRect:NULL context:nil hints:nil] : NULL;
                    // The page being marked up keeps the one texture there is.
                    if (cg && (b->annotating || !browser_annot_on_screen())) diri_os_snapshot_upload(slot, cg);
                    if (cg && b->annotating) {
                        if (b->annot_img) CGImageRelease(b->annot_img);
                        b->annot_img = CGImageRetain(cg);
                    }
                    b->snap_state = (cg && diri_os_snapshot_owner() == slot) ? 2 : -1;
                    diri_os_request_render();
                }];
                // Never keep a covered live view up for long if WebKit cannot snapshot.
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                    BrowserSlot *b = &g_browser_slots[slot];
                    if (b->snap_gen == gen && b->snap_state == 1) {
                        b->snap_state = -1;
                        diri_os_request_render();
                    }
                });
            }
        }
        if (bs->snap_state == 2 && diri_os_snapshot_owner() != slot) bs->snap_state = -1;
        if (bs->snap_state == 1) return 0;
        if (!wv.hidden) wv.hidden = YES;
        return bs->snap_state == 2 ? 1 : -1;
    }
}

void diri_os_browser_hide_all_except(
    int32_t active_slot_a,
    int32_t active_slot_b,
    int32_t active_slot_c,
    int32_t active_slot_d
) {
    @autoreleasepool {
        for (int32_t i = 0; i < MAX_BROWSER_SESSIONS; i++) {
            BrowserSlot *bs = &g_browser_slots[i];
            if (!bs->active || !bs->web_view) continue;
            bool keep = (i == active_slot_a || i == active_slot_b ||
                         i == active_slot_c || i == active_slot_d);
            if (!keep && !bs->snap_marked) {
                browser_slot_end_obscure(i, false);
            }
            if (!keep && !bs->snap_marked && !bs->web_view.hidden) {
                browser_slot_release_focus_if_needed(bs->web_view);
                bs->web_view.hidden = YES;
            }
            bs->snap_marked = false;
        }
    }
}

void diri_os_browser_hide_all(void) {
    diri_os_browser_hide_all_except(-1, -1, -1, -1);
}

void diri_os_browser_set_frame(int32_t slot, float x, float y, float w, float h, bool visible) {
    if (slot < 0) {
        diri_os_browser_hide_all();
        return;
    }
    if (slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return;

    @autoreleasepool {
        BrowserSlot *bs = &g_browser_slots[slot];
        WKWebView *wv = bs->web_view;
        if (!wv) return;

        browser_slot_attach_to_host(bs);

        bool show = visible && isfinite(x) && isfinite(y) && isfinite(w) && isfinite(h) && w > 1.0f && h > 1.0f;
        if (!show) {
            if (!wv.hidden) {
                browser_slot_release_focus_if_needed(wv);
                wv.hidden = YES;
            }
            return;
        }

        float zoom = diri_os_get_ui_zoom();
        if (!isfinite(zoom) || zoom < 0.5f) zoom = 1.0f;

        // DiriMetalView.isFlipped == YES, so top-left logical coords * zoom map 1:1 to view points!
        CGFloat fx = floor((CGFloat)x * (CGFloat)zoom);
        CGFloat fy = floor((CGFloat)y * (CGFloat)zoom);
        CGFloat fw = ceil((CGFloat)w * (CGFloat)zoom);
        CGFloat fh = ceil((CGFloat)h * (CGFloat)zoom);
        NSRect target = NSMakeRect(fx, fy, fw, fh);

        NSRect cur = wv.frame;
        if (fabs(cur.origin.x - target.origin.x) > 0.25 ||
            fabs(cur.origin.y - target.origin.y) > 0.25 ||
            fabs(cur.size.width - target.size.width) > 0.25 ||
            fabs(cur.size.height - target.size.height) > 0.25) {
            [wv setFrame:target];
        }

        if (wv.hidden) {
            wv.hidden = NO;
        }
        browser_slot_end_obscure(slot, true);
    }
}

void diri_os_browser_set_corners(int32_t slot, float radius, bool left, bool right) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return;
    WKWebView *wv = g_browser_slots[slot].web_view;
    if (!wv) return;
    wv.wantsLayer = YES;
    CALayer *l = wv.layer;
    // WKWebView is flipped, so its layer's MaxY is the bottom.
    CACornerMask mask = (left ? kCALayerMinXMaxYCorner : 0) | (right ? kCALayerMaxXMaxYCorner : 0);
    CGFloat r = mask ? (CGFloat)(radius * diri_os_get_ui_zoom()) : 0;
    if (l.cornerRadius == r && (!mask || l.maskedCorners == mask)) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    l.cornerRadius = r;
    if (mask) l.maskedCorners = mask;
    l.masksToBounds = r > 0;
    [CATransaction commit];
}

bool diri_os_browser_get_state(int32_t slot, DiriBrowserState *out_state) {
    if (!out_state || slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) {
        return false;
    }
    browser_slot_sync_from_webview(slot);
    *out_state = g_browser_slots[slot].state;
    return true;
}

// ── What the page shows (side_panes.odin) ───────────────────────────────────
// On demand only: an agent asked what is beside it, or focus just left the page. One script reads
// the selection and the text in the viewport; the answer is kept until the next read.

static NSString *const kDiriPageReadJS =
    @"(function(){"
     "var sel='';try{sel=String(window.getSelection()||'');}catch(e){}"
     "var vh=window.innerHeight||0,out=[],n=0,k=0,root=document.body||document.documentElement;"
     "if(root){var w=document.createTreeWalker(root,NodeFilter.SHOW_TEXT),t;"
     "while((t=w.nextNode())&&n<12000&&k<20000){k++;var p=t.parentElement;if(!p)continue;"
     "var tag=p.tagName;if(tag==='SCRIPT'||tag==='STYLE'||tag==='NOSCRIPT')continue;"
     "var x=t.textContent.replace(/\\s+/g,' ').trim();if(!x)continue;"
     "var r=document.createRange();r.selectNodeContents(t);var b=r.getBoundingClientRect();"
     "if(b.bottom<0||b.top>vh||b.width===0||b.height===0)continue;"
     "out.push(x);n+=x.length+1;}}"
     "return JSON.stringify({selection:sel.slice(0,40000),text:out.join('\\n').slice(0,12000),"
     "loading:document.readyState!=='complete'});})()";

bool diri_os_browser_read_page(int32_t slot) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active || !g_browser_slots[slot].web_view) return false;
    BrowserSlot *bs = &g_browser_slots[slot];
    if (bs->page_state == 1) return true; // already reading
    bs->page_state = 1;
    WKWebView *wv = bs->web_view;
    [wv evaluateJavaScript:kDiriPageReadJS completionHandler:^(id result, NSError *error) {
        if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active || g_browser_slots[slot].web_view != wv) return;
        g_browser_slots[slot].page_json = (!error && [result isKindOfClass:[NSString class]]) ? (NSString *)result : @"";
        g_browser_slots[slot].page_state = 2;
        diri_os_request_render();
    }];
    return true;
}

// -1 while reading or never read; else the JSON's length, copied into `out` (cut at `cap`).
int32_t diri_os_browser_page_poll(int32_t slot, char *out, int32_t cap) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return -1;
    BrowserSlot *bs = &g_browser_slots[slot];
    if (bs->page_state != 2) return -1;
    const char *u = bs->page_json.UTF8String;
    if (!u) u = "";
    int32_t n = (int32_t)strlen(u);
    if (out && cap > 0) {
        int32_t c = n < cap ? n : cap;
        memcpy(out, u, (size_t)c);
        n = c;
    }
    return n;
}

// ── Site favicons ────────────────────────────────────────────────────────────
// Resolves a page's real favicon into ~/.diri-odin/favicons/<key>.png (64x64 PNG) so the Metal
// renderer can draw it through the shared image atlas (diri_os_image_slot). The page is asked for
// <link rel~=icon> (falling back to /favicon.ico); download, ImageIO decode and the disk write all
// run off the main thread. Odin owns the in-memory per-host table and polls request handles.

#import <ImageIO/ImageIO.h>
#include <stdatomic.h>
#include <sys/stat.h>

#define DIRI_FAVICON_REQS 32
#define DIRI_FAVICON_PX 64
#define DIRI_FAVICON_MAX_BYTES (1024 * 1024)
#define DIRI_FAVICON_STALE_SEC (7.0 * 24.0 * 3600.0)

enum { FAV_FREE = 0, FAV_PENDING = 1, FAV_READY = 2, FAV_FAILED = 3, FAV_RETRY = 4 };
static _Atomic int32_t g_favicon_reqs[DIRI_FAVICON_REQS];

int32_t diri_os_favicon_key(const char *url, char *out, int32_t cap);
int32_t diri_os_favicon_request(int32_t slot, const char *key);
int32_t diri_os_favicon_poll(int32_t req);

// Cache key for a page URL: lowercased "host[_port]" of an http(s) URL, every other byte mapped
// to '_'. Mirrors favicon_key_from_url in favicons.odin. Returns the length (0 = no key).
int32_t diri_os_favicon_key(const char *url, char *out, int32_t cap) {
    if (!url || !out || cap < 2) return 0;
    out[0] = '\0';
    const char *s = url;
    if (strncasecmp(s, "https://", 8) == 0) s += 8;
    else if (strncasecmp(s, "http://", 7) == 0) s += 7;
    else return 0;
    const char *end = s;
    while (*end && *end != '/' && *end != '?' && *end != '#') end++;
    const char *at = NULL;
    for (const char *p = s; p < end; p++) if (*p == '@') at = p;
    if (at) s = at + 1;
    int32_t n = 0;
    for (const char *p = s; p < end && n < cap - 1; p++) {
        char c = *p;
        if (c >= 'A' && c <= 'Z') c = (char)(c - 'A' + 'a');
        bool ok = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' || c == '-';
        out[n++] = ok ? c : '_';
    }
    out[n] = '\0';
    if (n == 0 || out[0] == '.') { out[0] = '\0'; return 0; }
    return n;
}

static NSString *favicon_dir(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@".diri-odin/favicons"];
}

static bool favicon_key_valid(const char *key) {
    if (!key || !key[0] || key[0] == '.') return false;
    size_t n = strlen(key);
    if (n > 120) return false;
    for (size_t i = 0; i < n; i++) {
        char c = key[i];
        if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '_')) return false;
    }
    return true;
}

static void favicon_finish(int32_t req, int32_t st) {
    atomic_store(&g_favicon_reqs[req], st);
    diri_os_request_render();
}

// Headless SVG decoding via CoreSVG so the daemon (phone_icons.odin) never touches AppKit/NSImage
// (which opens a WindowServer connection and registers the daemon as a foreground app in
// LaunchServices, locking the user out with -600 "not open anymore" after the GUI app exits).
typedef const void *(*DiriSVGCreateFn)(CFDataRef, CFDictionaryRef);
typedef void (*DiriSVGReleaseFn)(const void *);
typedef CGSize (*DiriSVGSizeFn)(const void *);
typedef void (*DiriSVGDrawFn)(CGContextRef, const void *);

static struct {
    DiriSVGCreateFn create;
    DiriSVGReleaseFn release;
    DiriSVGSizeFn size;
    DiriSVGDrawFn draw;
} g_coresvg;

static void diri_coresvg_init(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/CoreSVG.framework/CoreSVG", RTLD_LAZY);
        if (!h) return;
        g_coresvg.create = (DiriSVGCreateFn)dlsym(h, "CGSVGDocumentCreateFromData");
        g_coresvg.release = (DiriSVGReleaseFn)dlsym(h, "CGSVGDocumentRelease");
        g_coresvg.size = (DiriSVGSizeFn)dlsym(h, "CGSVGDocumentGetCanvasSize");
        g_coresvg.draw = (DiriSVGDrawFn)dlsym(h, "CGContextDrawSVGDocument");
    });
}

static bool diri_coresvg_canvas_size(NSData *data, double *out_w, double *out_h) {
    if (!data || data.length == 0) return false;
    diri_coresvg_init();
    if (!g_coresvg.create || !g_coresvg.size) return false;
    const void *doc = g_coresvg.create((__bridge CFDataRef)data, NULL);
    if (!doc) return false;
    CGSize sz = g_coresvg.size(doc);
    if (g_coresvg.release) g_coresvg.release(doc);
    else CFRelease(doc);
    if (!isfinite(sz.width) || !isfinite(sz.height) || sz.width <= 0.0 || sz.height <= 0.0) return false;
    *out_w = sz.width;
    *out_h = sz.height;
    return true;
}

static CGImageRef diri_coresvg_render_image(NSData *data, size_t px) {
    if (!data || data.length == 0 || px == 0) return NULL;
    diri_coresvg_init();
    if (!g_coresvg.create || !g_coresvg.size || !g_coresvg.draw) return NULL;
    const void *doc = g_coresvg.create((__bridge CFDataRef)data, NULL);
    if (!doc) return NULL;
    CGSize sz = g_coresvg.size(doc);
    CGImageRef out = NULL;
    if (isfinite(sz.width) && isfinite(sz.height) && sz.width > 0.0 && sz.height > 0.0) {
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(NULL, px, px, 8, px * 4, cs,
                                                 (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big));
        CGColorSpaceRelease(cs);
        if (ctx) {
            double sc = fmin((double)px / sz.width, (double)px / sz.height);
            double dw = sz.width * sc, dh = sz.height * sc;
            CGContextTranslateCTM(ctx, ((double)px - dw) * 0.5, ((double)px - dh) * 0.5);
            CGContextScaleCTM(ctx, sc, sc);
            g_coresvg.draw(ctx, doc);
            out = CGBitmapContextCreateImage(ctx);
            CGContextRelease(ctx);
        }
    }
    if (g_coresvg.release) g_coresvg.release(doc);
    else CFRelease(doc);
    return out;
}

// Decodes any ImageIO format (ICO picks its largest frame up to 256 px), falling back to CoreSVG
// for SVG (and NSImage only when the GUI app is running), then writes a 64x64 aspect-fit PNG
// atomically. Runs on a background queue or in the headless daemon.
static bool favicon_decode_and_store_max(NSData *data, NSString *path, NSUInteger max_bytes);
static bool favicon_decode_and_store(NSData *data, NSString *path) {
    return favicon_decode_and_store_max(data, path, DIRI_FAVICON_MAX_BYTES);
}
static bool favicon_decode_and_store_max(NSData *data, NSString *path, NSUInteger max_bytes) {
    if (!data || data.length == 0 || data.length > max_bytes) return false;
    CGImageRef img = NULL;
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (src) {
        size_t count = CGImageSourceGetCount(src);
        size_t best = 0;
        double best_w = -1.0;
        for (size_t i = 0; i < count && i < 16; i++) {
            CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, i, NULL);
            double w = 0.0;
            if (props) {
                CFNumberRef wn = CFDictionaryGetValue(props, kCGImagePropertyPixelWidth);
                if (wn) CFNumberGetValue(wn, kCFNumberDoubleType, &w);
                CFRelease(props);
            }
            double score = (w > 256.0) ? (512.0 - w * 0.001) : w;
            if (score > best_w) { best_w = score; best = i; }
        }
        if (count > 0) img = CGImageSourceCreateImageAtIndex(src, best, NULL);
        CFRelease(src);
    }
    if (!img) {
        img = diri_coresvg_render_image(data, DIRI_FAVICON_PX);
    }
    if (!img && NSApp != nil) {
        NSImage *ns = [[NSImage alloc] initWithData:data];
        if (ns && ns.size.width > 0 && ns.size.height > 0) {
            NSRect r = NSMakeRect(0, 0, DIRI_FAVICON_PX, DIRI_FAVICON_PX);
            CGImageRef cg = [ns CGImageForProposedRect:&r context:nil hints:nil];
            if (cg) img = CGImageRetain(cg);
        }
    }
    if (!img) return false;
    size_t iw = CGImageGetWidth(img), ih = CGImageGetHeight(img);
    if (iw == 0 || ih == 0) { CGImageRelease(img); return false; }

    const size_t px = DIRI_FAVICON_PX;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, px, px, 8, px * 4, cs,
                                             (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big));
    CGColorSpaceRelease(cs);
    if (!ctx) { CGImageRelease(img); return false; }
    double sc = fmin((double)px / (double)iw, (double)px / (double)ih);
    double dw = (double)iw * sc, dh = (double)ih * sc;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(((double)px - dw) * 0.5, ((double)px - dh) * 0.5, dw, dh), img);
    CGImageRelease(img);
    CGImageRef out = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!out) return false;

    NSString *dir = [path stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:@{NSFilePosixPermissions: @(0700)}
                                                    error:nil];
    NSString *tmp = [path stringByAppendingFormat:@".%u.tmp", arc4random()];
    bool ok = false;
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:tmp], CFSTR("public.png"), 1, NULL);
    if (dst) {
        CGImageDestinationAddImage(dst, out, NULL);
        ok = CGImageDestinationFinalize(dst);
        CFRelease(dst);
    }
    CGImageRelease(out);
    if (ok) ok = (rename(tmp.fileSystemRepresentation, path.fileSystemRepresentation) == 0);
    if (!ok) unlink(tmp.fileSystemRepresentation);
    return ok;
}

static void favicon_fetch_candidates(int32_t req, NSArray<NSURL *> *cands, NSUInteger idx, NSString *path, bool have_stale) {
    if (idx >= cands.count) {
        favicon_finish(req, have_stale ? FAV_READY : FAV_FAILED);
        return;
    }
    NSURL *u = cands[idx];
    NSMutableURLRequest *rq = [NSMutableURLRequest requestWithURL:u
                                                      cachePolicy:NSURLRequestUseProtocolCachePolicy
                                                  timeoutInterval:6.0];
    [rq setValue:@"image/avif,image/webp,image/png,image/svg+xml,image/*;q=0.8,*/*;q=0.5" forHTTPHeaderField:@"Accept"];
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:rq
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : 200;
            if (!err && code >= 200 && code < 300 && favicon_decode_and_store(data, path)) {
                favicon_finish(req, FAV_READY);
            } else {
                favicon_fetch_candidates(req, cands, idx + 1, path, have_stale);
            }
        }];
    [task resume];
}

// Asks the live page for its icon link. Main thread only (WKWebView).
static void favicon_ask_page(int32_t req, int32_t slot, NSString *key, NSString *path, bool have_stale) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active || !g_browser_slots[slot].web_view) {
        favicon_finish(req, have_stale ? FAV_READY : FAV_RETRY);
        return;
    }
    WKWebView *wv = g_browser_slots[slot].web_view;
    char page_key[160];
    const char *abs = wv.URL.absoluteString.UTF8String;
    if (wv.isLoading || diri_os_favicon_key(abs, page_key, sizeof(page_key)) == 0 || strcmp(page_key, key.UTF8String) != 0) {
        // The page moved on or is still loading: let Odin ask again once it settles.
        favicon_finish(req, have_stale ? FAV_READY : FAV_RETRY);
        return;
    }
    NSURL *page_url = wv.URL;
    NSString *js = @"(function(){var l=document.querySelector(\"link[rel~='icon']\");return l&&l.href?l.href:'';})()";
    [wv evaluateJavaScript:js completionHandler:^(id result, NSError *error) {
        (void)error;
        NSMutableArray<NSURL *> *cands = [NSMutableArray arrayWithCapacity:2];
        if ([result isKindOfClass:[NSString class]] && [(NSString *)result length] > 0) {
            NSURL *iu = [NSURL URLWithString:(NSString *)result relativeToURL:page_url];
            NSString *sch = iu.scheme.lowercaseString;
            if (iu && ([sch isEqualToString:@"http"] || [sch isEqualToString:@"https"] || [sch isEqualToString:@"data"])) {
                [cands addObject:iu.absoluteURL];
            }
        }
        NSURLComponents *oc = [NSURLComponents componentsWithURL:page_url resolvingAgainstBaseURL:YES];
        oc.path = @"/favicon.ico";
        oc.query = nil;
        oc.fragment = nil;
        oc.user = nil;
        oc.password = nil;
        if (oc.URL) [cands addObject:oc.URL];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            favicon_fetch_candidates(req, cands, 0, path, have_stale);
        });
    }];
}

// slot >= 0: disk cache first, else ask that slot's page and fetch. slot < 0: disk cache only.
// Returns a handle for diri_os_favicon_poll, or -1 when the key is invalid or all handles are busy.
int32_t diri_os_favicon_request(int32_t slot, const char *key) {
    if (!favicon_key_valid(key)) return -1;
    int32_t req = -1;
    for (int32_t i = 0; i < DIRI_FAVICON_REQS; i++) {
        int32_t expect = FAV_FREE;
        if (atomic_compare_exchange_strong(&g_favicon_reqs[i], &expect, FAV_PENDING)) { req = i; break; }
    }
    if (req < 0) return -1;
    NSString *key_s = [NSString stringWithUTF8String:key];
    NSString *path = [favicon_dir() stringByAppendingPathComponent:[key_s stringByAppendingString:@".png"]];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        struct stat st;
        bool have = (stat(path.fileSystemRepresentation, &st) == 0 && st.st_size > 0);
        bool fresh = have && (difftime(time(NULL), st.st_mtime) < DIRI_FAVICON_STALE_SEC);
        if (fresh || (have && slot < 0)) { favicon_finish(req, FAV_READY); return; }
        if (slot < 0) { favicon_finish(req, FAV_FAILED); return; }
        dispatch_async(dispatch_get_main_queue(), ^{
            favicon_ask_page(req, slot, key_s, path, have);
        });
    });
    return req;
}

// ── A company's icon, for an account's badge (account_badge.odin) ────────────
// Asked of the company's own site and nobody else: its page for the icon it names, then the usual
// places. Without cookies, and with nothing that says whose account it is.

// The icon as the badge shows it: opaque to the edges. One with a see-through ground gets a plate it
// can be seen on, dark under a light icon.
static bool account_icon_store(NSData *data, NSString *path) {
    NSString *raw = [path stringByAppendingString:@".raw"];
    if (!favicon_decode_and_store(data, raw)) return false;
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:raw], NULL);
    CGImageRef img = src ? CGImageSourceCreateImageAtIndex(src, 0, NULL) : NULL;
    if (src) CFRelease(src);
    if (!img) { unlink(raw.fileSystemRepresentation); return false; }
    enum { PX = DIRI_FAVICON_PX };
    static const CGBitmapInfo info = (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    uint8_t *px = calloc(PX * PX, 4);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = px ? CGBitmapContextCreate(px, PX, PX, 8, PX * 4, cs, info) : NULL;
    bool ok = false;
    if (ctx) {
        CGContextDrawImage(ctx, CGRectMake(0, 0, PX, PX), img);
        double lum = 0, cover = 0;
        int clear = 0, ring = 0;
        for (int y = 0; y < PX; y++) for (int x = 0; x < PX; x++) {
            const uint8_t *p = px + (y * PX + x) * 4;
            lum += 0.2126 * p[0] + 0.7152 * p[1] + 0.0722 * p[2];
            cover += p[3];
            double dx = x - PX * 0.5 + 0.5, dy = y - PX * 0.5 + 0.5, d = dx * dx + dy * dy;
            if (d <= 31 * 31 && d >= 27 * 27) { ring++; clear += p[3] < 200; } // what the round badge has at its edge
        }
        bool plate = ring > 0 && clear * 10 > ring;
        if (cover > PX * PX * 2.0) { // else there is next to nothing to see
            CGContextClearRect(ctx, CGRectMake(0, 0, PX, PX));
            double l = lum / cover, g = plate && l > 0.72 ? 0.13 : 1.0;
            CGContextSetRGBFillColor(ctx, g, g, g, 1);
            CGContextFillRect(ctx, CGRectMake(0, 0, PX, PX));
            double in = plate ? PX * 0.17 : 0;
            CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
            CGContextDrawImage(ctx, CGRectMake(in, in, PX - in * 2, PX - in * 2), img);
            CGImageRef out = CGBitmapContextCreateImage(ctx);
            NSString *tmp = [path stringByAppendingFormat:@".%u.tmp", arc4random()];
            CGImageDestinationRef dst = out ? CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:tmp], CFSTR("public.png"), 1, NULL) : NULL;
            if (dst) {
                CGImageDestinationAddImage(dst, out, NULL);
                ok = CGImageDestinationFinalize(dst) && rename(tmp.fileSystemRepresentation, path.fileSystemRepresentation) == 0;
                CFRelease(dst);
                if (!ok) unlink(tmp.fileSystemRepresentation);
            }
            if (out) CGImageRelease(out);
        }
        CGContextRelease(ctx);
    }
    CGColorSpaceRelease(cs);
    free(px);
    CGImageRelease(img);
    unlink(raw.fileSystemRepresentation); // not sooner: the picture is read when it is drawn
    return ok;
}

// For tests: what is stored for the icon in `from`.
bool diri_os_account_icon_make(const char *from, const char *to) {
    @autoreleasepool {
        NSData *d = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:from]];
        return account_icon_store(d, [NSString stringWithUTF8String:to]);
    }
}

// The icons a page names, the one meant for a home screen first: it has a ground of its own.
static NSArray<NSURL *> *account_icon_links(NSData *html, NSURL *base) {
    NSMutableArray<NSURL *> *touch = [NSMutableArray array], *plain = [NSMutableArray array];
    if (html.length > 512 * 1024) html = [html subdataWithRange:NSMakeRange(0, 512 * 1024)];
    NSString *s = [[NSString alloc] initWithData:html encoding:NSUTF8StringEncoding] ?: [[NSString alloc] initWithData:html encoding:NSISOLatin1StringEncoding];
    if (s.length == 0) return touch;
    NSRegularExpressionOptions ci = NSRegularExpressionCaseInsensitive;
    NSRegularExpression *link = [NSRegularExpression regularExpressionWithPattern:@"<link\\s[^>]{1,2000}>" options:ci error:nil];
    NSRegularExpression *rel = [NSRegularExpression regularExpressionWithPattern:@"\\brel\\s*=\\s*[\"']?([^\"'>]+)" options:ci error:nil];
    NSRegularExpression *href = [NSRegularExpression regularExpressionWithPattern:@"\\bhref\\s*=\\s*(?:\"([^\"]+)\"|'([^']+)'|([^\\s>]+))" options:ci error:nil];
    for (NSTextCheckingResult *m in [link matchesInString:s options:0 range:NSMakeRange(0, s.length)]) {
        NSString *tag = [s substringWithRange:m.range];
        NSRange all = NSMakeRange(0, tag.length);
        NSTextCheckingResult *r = [rel firstMatchInString:tag options:0 range:all], *h = [href firstMatchInString:tag options:0 range:all];
        if (!r || !h) continue;
        NSString *what = [tag substringWithRange:[r rangeAtIndex:1]].lowercaseString;
        NSRange hr = [h rangeAtIndex:1];
        if (hr.location == NSNotFound) hr = [h rangeAtIndex:2];
        if (hr.location == NSNotFound) hr = [h rangeAtIndex:3];
        if (![what containsString:@"icon"] || [what containsString:@"mask"]) continue;
        NSString *at = [[tag substringWithRange:hr] stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
        NSURL *u = [NSURL URLWithString:at relativeToURL:base].absoluteURL;
        if (![u.scheme.lowercaseString isEqualToString:@"https"]) continue;
        [[what containsString:@"apple-touch"] ? touch : plain addObject:u];
    }
    if (touch.count > 2) [touch removeObjectsInRange:NSMakeRange(2, touch.count - 2)];
    if (plain.count > 3) [plain removeObjectsInRange:NSMakeRange(0, plain.count - 3)]; // the larger ones come last
    [touch addObjectsFromArray:plain.reverseObjectEnumerator.allObjects];
    return touch;
}

static void account_icon_try(NSURLSession *web, int32_t req, NSArray<NSURL *> *at, NSUInteger i, NSString *path, bool have) {
    if (i >= at.count) {
        [web finishTasksAndInvalidate];
        favicon_finish(req, have ? FAV_READY : FAV_FAILED);
        return;
    }
    [[web dataTaskWithURL:at[i] completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        if (!err && code == 200 && account_icon_store(data, path)) {
            [web finishTasksAndInvalidate];
            favicon_finish(req, FAV_READY);
        } else {
            account_icon_try(web, req, at, i + 1, path, have);
        }
    }] resume];
}

// `domain`: "northwind.co". Kept in the file `at` and asked again after a week. `fetch` false: only what is kept. Returns a handle for diri_os_favicon_poll, or -1.
int32_t diri_os_account_icon(const char *domain, const char *at, bool fetch) {
    if (!at || !favicon_key_valid(domain) || !strchr(domain, '.')) return -1;
    int32_t req = -1;
    for (int32_t i = 0; i < DIRI_FAVICON_REQS; i++) {
        int32_t expect = FAV_FREE;
        if (atomic_compare_exchange_strong(&g_favicon_reqs[i], &expect, FAV_PENDING)) { req = i; break; }
    }
    if (req < 0) return -1;
    NSString *host = [NSString stringWithUTF8String:domain];
    NSString *path = [NSString stringWithUTF8String:at];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        struct stat st;
        bool have = (stat(path.fileSystemRepresentation, &st) == 0 && st.st_size > 0);
        if (!fetch || (have && difftime(time(NULL), st.st_mtime) < DIRI_FAVICON_STALE_SEC)) {
            favicon_finish(req, have ? FAV_READY : FAV_FAILED);
            return;
        }
        NSURLSessionConfiguration *c = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        c.timeoutIntervalForRequest = 6;
        c.timeoutIntervalForResource = 12;
        c.HTTPCookieStorage = nil;
        c.HTTPShouldSetCookies = NO;
        c.URLCredentialStorage = nil;
        NSURLSession *web = [NSURLSession sessionWithConfiguration:c];
        NSURL *home = [NSURL URLWithString:[NSString stringWithFormat:@"https://%@/", host]];
        [[web dataTaskWithURL:home completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            NSMutableArray<NSURL *> *urls = [NSMutableArray array];
            NSURL *base = !err && resp.URL ? resp.URL : home; // www., mostly
            if (!err && data.length) [urls addObjectsFromArray:account_icon_links(data, base)];
            for (NSString *p in @[@"/apple-touch-icon.png", @"/favicon.ico"]) {
                NSURL *u = [NSURL URLWithString:p relativeToURL:base].absoluteURL;
                if (u && ![urls containsObject:u]) [urls addObject:u];
            }
            account_icon_try(web, req, urls, 0, path, have);
        }] resume];
    });
    return req;
}

// ── Project icons (project_icons.odin) ──────────────────────────────────────
// Local files only; called from diri_os_dispatch_async_bg work procs (never the main thread).

// Pixel size of a local image without decoding it: the largest frame for ICO/ICNS, the declared
// size for SVG via NSImage. Returns 1 when known, 0 when unreadable.
int32_t diri_os_image_file_size(const char *path, int32_t *out_w, int32_t *out_h) {
    if (!path || !path[0]) return 0;
    @autoreleasepool {
        NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
        if (!url) return 0;
        double bw = 0.0, bh = 0.0;
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
        if (src) {
            size_t count = CGImageSourceGetCount(src);
            for (size_t i = 0; i < count && i < 16; i++) {
                CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, i, NULL);
                if (!props) continue;
                double w = 0.0, h = 0.0;
                CFNumberRef wn = CFDictionaryGetValue(props, kCGImagePropertyPixelWidth);
                CFNumberRef hn = CFDictionaryGetValue(props, kCGImagePropertyPixelHeight);
                if (wn) CFNumberGetValue(wn, kCFNumberDoubleType, &w);
                if (hn) CFNumberGetValue(hn, kCFNumberDoubleType, &h);
                CFRelease(props);
                if (w * h > bw * bh) { bw = w; bh = h; }
            }
            CFRelease(src);
        }
        if (bw <= 0.0 && [[url.pathExtension lowercaseString] isEqualToString:@"svg"]) {
            NSData *d = [NSData dataWithContentsOfURL:url];
            if (d && d.length <= DIRI_FAVICON_MAX_BYTES) {
                if (!diri_coresvg_canvas_size(d, &bw, &bh) && NSApp != nil) {
                    NSImage *ns = [[NSImage alloc] initWithData:d];
                    if (ns) { bw = ns.size.width; bh = ns.size.height; }
                }
            }
        }
        if (bw <= 0.0 || bh <= 0.0) return 0;
        if (out_w) *out_w = (int32_t)bw;
        if (out_h) *out_h = (int32_t)bh;
        return 1;
    }
}

// Decodes a local image (PNG/ICO/ICNS/JPEG/SVG...) into a 64x64 aspect-fit PNG at dst (atomic
// rename; dst's directory is created 0700). Returns 1 on success.
int32_t diri_os_icon_file_to_png(const char *src_path, const char *dst_path) {
    if (!src_path || !src_path[0] || !dst_path || !dst_path[0]) return 0;
    @autoreleasepool {
        NSData *d = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:src_path]];
        return favicon_decode_and_store_max(d, [NSString stringWithUTF8String:dst_path], 16u * 1024u * 1024u) ? 1 : 0;
    }
}

// Same, for image bytes already in memory (a decoded data: URI from an index.html icon link).
int32_t diri_os_icon_bytes_to_png(const uint8_t *bytes, int32_t len, const char *dst_path) {
    if (!bytes || len <= 0 || !dst_path || !dst_path[0]) return 0;
    @autoreleasepool {
        NSData *d = [NSData dataWithBytes:bytes length:(NSUInteger)len];
        return favicon_decode_and_store(d, [NSString stringWithUTF8String:dst_path]) ? 1 : 0;
    }
}

// 0 = pending, 1 = ready (PNG on disk), -1 = failed, -2 = page not ready (ask again later).
// Terminal results free the handle.
int32_t diri_os_favicon_poll(int32_t req) {
    if (req < 0 || req >= DIRI_FAVICON_REQS) return -1;
    int32_t st = atomic_load(&g_favicon_reqs[req]);
    int32_t out = 0;
    switch (st) {
    case FAV_READY: out = 1; break;
    case FAV_FAILED: out = -1; break;
    case FAV_RETRY: out = -2; break;
    case FAV_PENDING: return 0;
    default: return -1;
    }
    atomic_store(&g_favicon_reqs[req], FAV_FREE);
    return out;
}

// ── Marking up a page (browser_annotate.odin) ────────────────────────────────
// While a page is marked up, diri_os_browser_obscure's picture of it stands in for the live view and
// the app draws the marks over that. Here: what element is under a point, and the picture with the
// marks on it as a PNG.
//
// Scripts run in a world of their own. The page can't see them, answer for them or start them.

bool diri_os_browser_annot_begin(int32_t slot) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return false;
    BrowserSlot *bs = &g_browser_slots[slot];
    if (!bs->web_view || bs->web_view.hidden || bs->snap_state != 0) return false; // a menu covers it
    bs->annotating = true;
    bs->hit_state = 0;
    bs->hit_gen++;
    return true;
}

void diri_os_browser_annot_end(int32_t slot) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS) return;
    BrowserSlot *bs = &g_browser_slots[slot];
    bs->annotating = false;
    bs->had_focus = false; // the keyboard goes where the app puts it, not back to the page
    if (bs->annot_img) {
        CGImageRelease(bs->annot_img);
        bs->annot_img = NULL;
    }
    bs->hit_gen++;
    bs->hit_state = 0;
    bs->hit_json = nil;
}

// X, Y and the answer's rect are points in the view. A password field's value is left out of its HTML.
static NSString *const kDiriElementAtJS =
    @"(function(X,Y,Z){"
     "var vv=window.visualViewport,s=(vv?vv.scale:1)||1,ox=vv?vv.offsetLeft:0,oy=vv?vv.offsetTop:0;"
     "var px=X*Z/s+ox,py=Y*Z/s+oy;"
     "var el=document.elementFromPoint(px,py);"
     "for(var g=0;g<8&&el&&el.shadowRoot;g++){var n=el.shadowRoot.elementFromPoint(px,py);if(!n||n===el)break;el=n;}"
     "if(!el)return '';"
     "function esc(v){return CSS.escape(String(v));}"
     "function classes(n){return (typeof n.className==='string'?n.className.trim().split(/\\s+/):[]).filter(Boolean).slice(0,2);}"
     "function sel(n){"
       "var parts=[];"
       "for(var d=0;n&&n.nodeType===1&&d<4;d++){"
         "var t=n.tagName.toLowerCase();"
         "if(t==='html'||t==='body'){parts.unshift(t);break;}"
         "if(n.id){parts.unshift('#'+esc(n.id));break;}"
         "var part=t,cs=classes(n);if(cs.length)part+='.'+cs.map(esc).join('.');"
         "var p=n.parentElement;"
         "if(p){var same=0,at=0;for(var i=0;i<p.children.length;i++){if(p.children[i].tagName===n.tagName){same++;if(p.children[i]===n)at=same;}}"
           "if(same>1)part+=':nth-of-type('+at+')';}"
         "parts.unshift(part);n=p;"
       "}"
       "return parts.join(' > ');"
     "}"
     "var r=el.getBoundingClientRect();"
     "var acc=(el.getAttribute('aria-label')||el.getAttribute('alt')||el.getAttribute('title')||el.innerText||'').replace(/\\s+/g,' ').trim().slice(0,280);"
     "var copy=el.cloneNode(el.getElementsByTagName('*').length<400),hide=[];"
     "if(copy.matches('input[type=password]'))hide.push(copy);"
     "copy.querySelectorAll('input[type=password]').forEach(function(i){hide.push(i);});"
     "hide.forEach(function(i){i.removeAttribute('value');});"
     "var html=(copy.outerHTML||'').replace(/\\s+/g,' ').trim().slice(0,640);"
     "function pt(v){return Math.round(v*s/Z);}"
     "return JSON.stringify({kind:'element',url:String(location.href),selector:sel(el),tag:el.tagName.toLowerCase(),text:acc,html:html,"
       "rect:{x:pt(r.left-ox),y:pt(r.top-oy),w:pt(r.width),h:pt(r.height)}});"
     "})(%f,%f,%f)";

// Asks what is at (x, y) of the page. The answer is polled; a newer question replaces it.
bool diri_os_browser_annot_hit(int32_t slot, float x, float y) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return false;
    if (!isfinite(x) || !isfinite(y)) return false;
    @autoreleasepool {
        BrowserSlot *bs = &g_browser_slots[slot];
        WKWebView *wv = bs->web_view;
        if (!wv || !bs->annotating) return false;
        float zoom = diri_os_get_ui_zoom();
        if (!isfinite(zoom) || zoom < 0.5f) zoom = 1.0f;
        uint32_t gen = ++bs->hit_gen;
        bs->hit_state = 1;
        bs->hit_json = nil;
        NSString *js = [NSString stringWithFormat:kDiriElementAtJS, (double)x, (double)y, (double)zoom];
        id world = [(id)NSClassFromString(@"WKContentWorld") worldWithName:@"diri"];
        [wv evaluateJavaScript:js inFrame:nil inContentWorld:world completionHandler:^(id result, NSError *error) {
            BrowserSlot *b = &g_browser_slots[slot];
            if (!b->active || b->web_view != wv || b->hit_gen != gen) return;
            b->hit_json = (!error && [result isKindOfClass:[NSString class]]) ? (NSString *)result : @"";
            b->hit_state = 2;
            diri_os_request_render();
        }];
        return true;
    }
}

// -1 while asking; else the JSON's length (0 = nothing there), copied into `out`.
int32_t diri_os_browser_annot_hit_poll(int32_t slot, char *out_json, int32_t cap) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return -1;
    BrowserSlot *bs = &g_browser_slots[slot];
    if (bs->hit_state != 2) return -1;
    const char *u = bs->hit_json.UTF8String;
    int32_t n = u ? (int32_t)strlen(u) : 0;
    if (!out_json || n > cap) n = 0;
    if (n > 0) memcpy(out_json, u, (size_t)n);
    bs->hit_state = 0;
    bs->hit_json = nil;
    return n;
}

// Mirrors Annot_Mark (browser_annotate.odin). Points, from the picture's top left.
enum { MARK_PEN = 0, MARK_BOX = 1, MARK_ARROW = 2, MARK_TEXT = 3, MARK_ELEMENT = 4 };
typedef struct {
    int32_t kind;
    int32_t num;             // the badge on an element; 0 = none
    float x0, y0, x1, y1;
    int32_t at, n;           // a pen's points in `pts`, a label's bytes in `text`
} DiriAnnotMark;
_Static_assert(sizeof(DiriAnnotMark) == 32, "DiriAnnotMark ABI layout mismatch");

static void annot_stroke(CGContextRef c, CGPathRef path, const CGFloat rgb[3]) {
    // A white edge under the ink, so it reads on any page.
    CGContextSetLineCap(c, kCGLineCapRound);
    CGContextSetLineJoin(c, kCGLineJoinRound);
    CGContextAddPath(c, path);
    CGContextSetRGBStrokeColor(c, 1, 1, 1, 1);
    CGContextSetLineWidth(c, 5);
    CGContextStrokePath(c);
    CGContextAddPath(c, path);
    CGContextSetRGBStrokeColor(c, rgb[0], rgb[1], rgb[2], 1);
    CGContextSetLineWidth(c, 3);
    CGContextStrokePath(c);
}

static void annot_label(CGContextRef c, NSString *s, CGRect r, CGFloat pt, CGFloat pad, const CGFloat rgb[3]) {
    CGFloat rad = fmin(6.0, r.size.height * 0.5);
    CGPathRef p = CGPathCreateWithRoundedRect(r, rad, rad, NULL);
    CGContextAddPath(c, p);
    CGContextSetRGBFillColor(c, rgb[0], rgb[1], rgb[2], 1);
    CGContextFillPath(c);
    CGPathRelease(p);
    NSDictionary *attrs = @{(id)kCTFontAttributeName: [NSFont systemFontOfSize:pt weight:NSFontWeightMedium],
                            (id)kCTForegroundColorFromContextAttributeName: @YES};
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)[[NSAttributedString alloc] initWithString:s attributes:attrs]);
    CGFloat asc = 0, desc = 0;
    double w = CTLineGetTypographicBounds(line, &asc, &desc, NULL);
    CGContextSetRGBFillColor(c, 1, 1, 1, 1);
    CGContextSetTextMatrix(c, CGAffineTransformMakeScale(1, -1)); // the context runs top to bottom
    CGFloat x = pad < 0 ? r.origin.x + (r.size.width - w) * 0.5 : r.origin.x + pad;
    CGContextSetTextPosition(c, x, r.origin.y + (r.size.height + asc - desc) * 0.5);
    CTLineDraw(line, c);
    CFRelease(line);
}

// The part `crop` of `img` with the marks on it. `w` x `h`: the picture's size in points.
static CGImageRef annot_compose(CGImageRef img, CGFloat w, CGFloat h, CGRect crop, const DiriAnnotMark *marks, int32_t n,
                                const float *pts, int32_t npts, const char *text, int32_t ntext) CF_RETURNS_RETAINED {
    if (!img || w < 1 || h < 1) return NULL;
    CGFloat iw = CGImageGetWidth(img), ih = CGImageGetHeight(img);
    CGFloat sx = iw / w, sy = ih / h;
    CGRect px = CGRectIntersection(CGRectIntegral(CGRectMake(crop.origin.x * sx, crop.origin.y * sy, crop.size.width * sx, crop.size.height * sy)),
                                   CGRectMake(0, 0, iw, ih));
    if (CGRectIsEmpty(px)) px = CGRectMake(0, 0, iw, ih);
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(NULL, (size_t)px.size.width, (size_t)px.size.height, 8, 0, cs,
                                           (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big));
    CGColorSpaceRelease(cs);
    if (!c) return NULL;
    CGContextSetRGBFillColor(c, 1, 1, 1, 1);
    CGContextFillRect(c, CGRectMake(0, 0, px.size.width, px.size.height));
    CGContextDrawImage(c, CGRectMake(-px.origin.x, px.origin.y + px.size.height - ih, iw, ih), img);

    CGContextTranslateCTM(c, 0, px.size.height);
    CGContextScaleCTM(c, 1, -1);
    CGContextTranslateCTM(c, -px.origin.x, -px.origin.y);
    CGContextScaleCTM(c, sx, sy);
    const CGFloat ink[3] = {0.851, 0.176, 0.125}, blue[3] = {0.145, 0.388, 0.922}; // ANNOT_INK, ANNOT_BLUE
    for (int32_t i = 0; i < n; i++) {
        const DiriAnnotMark *m = &marks[i];
        CGRect r = CGRectStandardize(CGRectMake(m->x0, m->y0, m->x1 - m->x0, m->y1 - m->y0));
        CGMutablePathRef p = CGPathCreateMutable();
        switch (m->kind) {
        case MARK_PEN:
            if (m->at < 0 || m->n < 1 || m->at + m->n > npts) break;
            for (int32_t k = 0; k < m->n; k++) {
                const float *q = &pts[(m->at + k) * 2];
                if (k == 0) CGPathMoveToPoint(p, NULL, q[0], q[1]);
                if (k > 0 || m->n == 1) CGPathAddLineToPoint(p, NULL, q[0], q[1]);
            }
            annot_stroke(c, p, ink);
            break;
        case MARK_BOX:
            CGPathAddRoundedRect(p, NULL, r, fmin(4, r.size.width * 0.5), fmin(4, r.size.height * 0.5));
            annot_stroke(c, p, ink);
            break;
        case MARK_ARROW: {
            CGFloat dx = m->x1 - m->x0, dy = m->y1 - m->y0, len = hypot(dx, dy);
            if (len < 1) break;
            CGFloat a = atan2(dy, dx), head = fmin(14, len * 0.5);
            CGPathMoveToPoint(p, NULL, m->x0, m->y0);
            CGPathAddLineToPoint(p, NULL, m->x1, m->y1);
            CGPathMoveToPoint(p, NULL, m->x1 - head * cos(a - 0.5), m->y1 - head * sin(a - 0.5));
            CGPathAddLineToPoint(p, NULL, m->x1, m->y1);
            CGPathAddLineToPoint(p, NULL, m->x1 - head * cos(a + 0.5), m->y1 - head * sin(a + 0.5));
            annot_stroke(c, p, ink);
            break;
        }
        case MARK_TEXT: {
            if (m->at < 0 || m->n < 1 || m->at + m->n > ntext) break;
            NSString *s = [[NSString alloc] initWithBytes:text + m->at length:(NSUInteger)m->n encoding:NSUTF8StringEncoding];
            if (s.length > 0) annot_label(c, s, r, 14, 8, ink);
            break;
        }
        case MARK_ELEMENT:
            CGContextSetRGBStrokeColor(c, blue[0], blue[1], blue[2], 1);
            CGContextStrokeRectWithWidth(c, r, 2);
            if (m->num > 0) {
                CGFloat by = r.origin.y >= 20 ? r.origin.y - 19 : r.origin.y + 1;
                annot_label(c, [NSString stringWithFormat:@"%d", m->num], CGRectMake(r.origin.x - 1, by, m->num > 9 ? 24 : 18, 18), 11, -1, blue);
            }
            break;
        }
        CGPathRelease(p);
    }
    CGImageRef out = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    return out;
}

static bool browser_write_png(CGImageRef img, NSString *path) {
    NSString *tmp = [path stringByAppendingFormat:@".%u.tmp", arc4random()];
    bool ok = false;
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:tmp], CFSTR("public.png"), 1, NULL);
    if (dst) {
        CGImageDestinationAddImage(dst, img, NULL);
        ok = CGImageDestinationFinalize(dst);
        CFRelease(dst);
    }
    if (ok) ok = rename(tmp.fileSystemRepresentation, path.fileSystemRepresentation) == 0;
    if (!ok) unlink(tmp.fileSystemRepresentation);
    return ok;
}

// One save at a time: 0 = none, 1 = drawing and writing off the main thread, 2 = done (path, or nil).
static int32_t g_annot_save;
static NSString *g_annot_save_path;

bool diri_os_browser_annot_save(int32_t slot, float w, float h, const float crop[4], const DiriAnnotMark *marks, int32_t n,
                                const float *pts, int32_t npts, const char *text, int32_t ntext, const char *dir) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return false;
    CGImageRef img = g_browser_slots[slot].annot_img;
    if (!img || g_annot_save == 1 || !dir || !dir[0] || n < 0 || npts < 0 || ntext < 0) return false;
    g_annot_save = 1;
    g_annot_save_path = nil;
    CGImageRetain(img);
    CGRect cr = CGRectMake(crop[0], crop[1], crop[2], crop[3]);
    NSData *md = [NSData dataWithBytes:marks length:(NSUInteger)n * sizeof(*marks)];
    NSData *pd = [NSData dataWithBytes:pts length:(NSUInteger)npts * 2 * sizeof(float)];
    NSData *td = [NSData dataWithBytes:text length:(NSUInteger)ntext];
    NSString *folder = [NSString stringWithUTF8String:dir];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *path = nil;
        @autoreleasepool {
            CGImageRef out = annot_compose(img, w, h, cr, md.bytes, n, pd.bytes, npts, td.bytes, ntext);
            CGImageRelease(img);
            if (out) {
                [[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES
                                                           attributes:@{NSFilePosixPermissions: @(0700)} error:nil];
                path = [folder stringByAppendingFormat:@"/diri-page-%lld-%u.png", (long long)time(NULL), arc4random()];
                if (!browser_write_png(out, path)) path = nil;
                CGImageRelease(out);
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            g_annot_save_path = path;
            g_annot_save = 2;
            diri_os_request_render();
        });
    });
    return true;
}

// -1 while saving; else the PNG's path length, 0 when it couldn't be saved.
int32_t diri_os_browser_annot_save_poll(char *out, int32_t cap) {
    if (g_annot_save != 2) return -1;
    g_annot_save = 0;
    const char *u = g_annot_save_path.UTF8String;
    int32_t n = u ? (int32_t)strlen(u) : 0;
    if (!out || n > cap) n = 0;
    if (n > 0) memcpy(out, u, (size_t)n);
    g_annot_save_path = nil;
    return n;
}

// The same drawing over an image file, for tests.
bool diri_os_browser_annot_compose_file(const char *src, const char *dst, float w, float h, const float crop[4], const DiriAnnotMark *marks,
                                        int32_t n, const float *pts, int32_t npts, const char *text, int32_t ntext) {
    @autoreleasepool {
        CGImageSourceRef is = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:[NSString stringWithUTF8String:src]], NULL);
        if (!is) return false;
        CGImageRef img = CGImageSourceCreateImageAtIndex(is, 0, NULL);
        CFRelease(is);
        CGImageRef out = annot_compose(img, w, h, CGRectMake(crop[0], crop[1], crop[2], crop[3]), marks, n, pts, npts, text, ntext);
        CGImageRelease(img);
        if (!out) return false;
        bool ok = browser_write_png(out, [NSString stringWithUTF8String:dst]);
        CGImageRelease(out);
        return ok;
    }
}

// ── Cookies (browser_cookies.odin) ───────────────────────────────────────────

// Pages opened from now on keep their data in memory only, or on disk again. The app reopens the ones
// that are showing. Turning it off drops what was in memory.
void diri_os_browser_set_ephemeral(bool on) {
    if (g_store_ephemeral == on) return;
    g_store_ephemeral = on;
    g_ephemeral_store = nil;
}

// One cookie the person chose to bring over, into the store pages use now. Values are never logged.
bool diri_os_browser_cookie_set(const char *domain, int32_t domain_n, const char *path, int32_t path_n, const char *name, int32_t name_n,
                                const char *value, int32_t value_n, int64_t expires, bool secure, bool http_only) {
    if (!ensure_webkit_loaded()) return false;
    @autoreleasepool {
        NSString *(^str)(const char *, int32_t) = ^NSString *(const char *p, int32_t n) {
            return n > 0 ? [[NSString alloc] initWithBytes:p length:(NSUInteger)n encoding:NSUTF8StringEncoding] : @"";
        };
        NSString *d = str(domain, domain_n), *nm = str(name, name_n), *v = str(value, value_n), *pa = str(path, path_n);
        if (d.length == 0 || nm.length == 0 || !v || pa.length == 0) return false;
        NSMutableDictionary *props = [@{NSHTTPCookieDomain: d, NSHTTPCookiePath: pa, NSHTTPCookieName: nm, NSHTTPCookieValue: v} mutableCopy];
        if (secure) props[NSHTTPCookieSecure] = @"TRUE";
        if (http_only) props[@"HttpOnly"] = @"TRUE";
        if (expires > 0) props[NSHTTPCookieExpires] = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)expires];
        NSHTTPCookie *cookie = [NSHTTPCookie cookieWithProperties:props];
        if (!cookie) return false;
        [browser_data_store().httpCookieStore setCookie:cookie completionHandler:nil];
        return true;
    }
}
