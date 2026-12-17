// Native macOS WKWebView Browser preview host bridge for Diri 2.0.
// Pool of up to MAX_BROWSER_SESSIONS independent WKWebView instances sharing
// WKWebsiteDataStore.defaultDataStore (persistent localhost logins/cookies),
// Web Inspector / DevTools enabled, zero white flash in dark mode, and full
// support for single-tab + up to 4 side-by-side Dia split panes.

#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#include <dlfcn.h>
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
bool diri_os_browser_picker_start(int32_t slot, int32_t mode, const char *save_dir);
void diri_os_browser_picker_stop(int32_t slot);
int32_t diri_os_browser_picker_poll(int32_t slot, char *out_json, int32_t cap);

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
@class DiriPickerScriptHandler;

typedef struct {
    bool active;
    bool observing;
    WKWebView *web_view;
    DiriBrowserDelegate *delegate;
    DiriPickerScriptHandler *picker_handler;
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
    // Element picker & region annotation: 0 = idle, 1 = active/capturing, 2 = picker_json ready
    int32_t picker_state;
    uint32_t picker_gen;
    NSString *picker_json;
    NSString *picker_save_dir;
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

- (void)webView:(WKWebView *)webView didCommitNavigation:(WKNavigation *)navigation {
    (void)webView;
    (void)navigation;
    int32_t s = self.slotIndex;
    if (s >= 0 && s < MAX_BROWSER_SESSIONS && g_browser_slots[s].active) {
        g_browser_slots[s].state.error_text[0] = '\0';
        browser_slot_sync_from_webview(s);
        diri_os_request_render();
    }
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    (void)webView;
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

static void browser_picker_handle_message(int32_t slot, id body);

@interface DiriPickerScriptHandler : NSObject <WKScriptMessageHandler>
@property (nonatomic, assign) int32_t slotIndex;
@end

@implementation DiriPickerScriptHandler
- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    (void)userContentController;
    browser_picker_handle_message(self.slotIndex, message.body);
}
@end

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
        cfg.websiteDataStore = [(id)cls_store defaultDataStore];
        cfg.defaultWebpagePreferences.allowsContentJavaScript = YES;
        DiriPickerScriptHandler *ph = [[DiriPickerScriptHandler alloc] init];
        ph.slotIndex = slot;
        [cfg.userContentController addScriptMessageHandler:ph name:@"diriPicker"];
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
        @try {
            [wv setValue:@NO forKey:@"drawsBackground"];
        } @catch (NSException *ex) {
            (void)ex;
        }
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
        bs->picker_handler = ph;
        bs->active = true;
        bs->page_state = 0;
        bs->page_json = nil;
        bs->picker_state = 0;
        bs->picker_gen = 0;
        bs->picker_json = nil;
        bs->picker_save_dir = nil;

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
            [wv.configuration.userContentController removeScriptMessageHandlerForName:@"diriPicker"];
            [wv stopLoading];
            [wv removeFromSuperview];
        }
        bs->observing = false;
        bs->web_view = nil;
        bs->delegate = nil;
        bs->picker_handler = nil;
        bs->picker_state = 0;
        bs->picker_gen++;
        bs->picker_json = nil;
        bs->picker_save_dir = nil;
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
                    if (cg) diri_os_snapshot_upload(slot, cg);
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

// ── Element Picker & Region Annotation (browser_polish.odin) ─────────────────
// Lightweight self-cleaning Shadow DOM overlays injected into WKWebView:
//   mode 1: Element picker (hover outline + tag/class label, click captures DOM metadata + crop)
//   mode 2: Region annotation (drag rect + optional one-line note popover, Attach crops PNG)
// Esc cancels either mode and removes every injected node and event listener.

static NSString *const kDiriPickerStopJS =
    @"(function(){if(typeof window.__diriPickerCleanup==='function'){window.__diriPickerCleanup();}})()";

static NSString *const kDiriElementPickerJS =
    @"(function(){"
     "if(typeof window.__diriPickerCleanup==='function')window.__diriPickerCleanup();"
     "var host=document.createElement('div');"
     "host.id='__diri_picker_host';"
     "host.style.cssText='position:fixed;inset:0;pointer-events:none;z-index:2147483647;margin:0;padding:0;';"
     "var shadow=host.attachShadow({mode:'open'});"
     "var box=document.createElement('div');"
     "box.style.cssText='position:fixed;display:none;pointer-events:none;box-sizing:border-box;border:1.5px solid #3B82F6;background:rgba(59,130,246,0.08);border-radius:3px;';"
     "var lbl=document.createElement('div');"
     "lbl.style.cssText='position:fixed;display:none;pointer-events:none;font:500 11px/1.3 -apple-system,BlinkMacSystemFont,ui-monospace,SFMono-Regular,monospace;background:#18181B;color:#FAFAFA;padding:2px 6px;border-radius:4px;white-space:nowrap;max-width:340px;overflow:hidden;text-overflow:ellipsis;box-shadow:0 2px 8px rgba(0,0,0,0.22);';"
     "shadow.appendChild(box);shadow.appendChild(lbl);"
     "(document.documentElement||document.body).appendChild(host);"
     "var cur=null;"
     "function cssEsc(s){return (window.CSS&&CSS.escape)?CSS.escape(s):String(s).replace(/([^a-zA-Z0-9_-])/g,'\\\\$1');}"
     "function shortTag(el){"
       "if(!el||!el.tagName)return '';"
       "var t=el.tagName.toLowerCase();"
       "if(el.id)return t+'#'+el.id;"
       "var cs=(typeof el.className==='string'?el.className.trim().split(/\\s+/):[]).filter(Boolean).slice(0,2);"
       "return cs.length?t+'.'+cs.join('.'):t;"
     "}"
     "function buildSel(el){"
       "if(!el||el.nodeType!==1)return '';"
       "if(el.id){var idSel='#'+cssEsc(el.id);try{if(document.querySelectorAll(idSel).length===1)return idSel;}catch(e){}}"
       "var parts=[];var node=el;var depth=0;"
       "while(node&&node.nodeType===1&&depth<4){"
         "var t=node.tagName.toLowerCase();"
         "if(t==='html'||t==='body'){parts.unshift(t);break;}"
         "if(node.id){parts.unshift('#'+cssEsc(node.id));break;}"
         "var part=t;"
         "var cs=(typeof node.className==='string'?node.className.trim().split(/\\s+/):[]).filter(Boolean).slice(0,2);"
         "if(cs.length)part+='.'+cs.map(cssEsc).join('.');"
         "var parent=node.parentElement;"
         "if(parent){var same=0,idx=0;for(var i=0;i<parent.children.length;i++){if(parent.children[i].tagName===node.tagName){same++;if(parent.children[i]===node)idx=same;}}if(same>1)part+=':nth-of-type('+idx+')';}"
         "parts.unshift(part);node=parent;depth++;"
       "}"
       "return parts.join(' > ');"
     "}"
     "function cleanup(){"
       "document.removeEventListener('mousemove',onMove,true);"
       "document.removeEventListener('click',onClick,true);"
       "document.removeEventListener('keydown',onKey,true);"
       "if(host&&host.parentNode)host.parentNode.removeChild(host);"
       "delete window.__diriPickerCleanup;"
     "}"
     "window.__diriPickerCleanup=cleanup;"
     "function onMove(e){"
       "var el=document.elementFromPoint(e.clientX,e.clientY);"
       "if(!el||el===host||host.contains(el))return;"
       "cur=el;var r=el.getBoundingClientRect();"
       "box.style.display='block';box.style.left=r.left+'px';box.style.top=r.top+'px';box.style.width=r.width+'px';box.style.height=r.height+'px';"
       "lbl.textContent=shortTag(el)+'  '+Math.round(r.width)+'\\u00D7'+Math.round(r.height);"
       "lbl.style.display='block';"
       "var ly=r.top-24;if(ly<6)ly=Math.min(window.innerHeight-26,r.bottom+6);"
       "var lx=Math.max(6,Math.min(window.innerWidth-220,r.left));"
       "lbl.style.left=lx+'px';lbl.style.top=ly+'px';"
     "}"
     "function onClick(e){"
       "e.preventDefault();e.stopPropagation();e.stopImmediatePropagation();"
       "var el=cur||document.elementFromPoint(e.clientX,e.clientY);"
       "if(!el||el===host){cleanup();window.webkit.messageHandlers.diriPicker.postMessage({cancelled:true});return;}"
       "var r=el.getBoundingClientRect();"
       "var acc=(el.getAttribute('aria-label')||el.getAttribute('alt')||el.getAttribute('title')||el.innerText||el.textContent||'').replace(/\\s+/g,' ').trim().slice(0,280);"
       "var html=(el.outerHTML||'').replace(/\\s+/g,' ').trim().slice(0,640);"
       "var payload={kind:'element',url:String(window.location.href||''),selector:buildSel(el),tag:el.tagName.toLowerCase(),text:acc,html:html,rect:{x:Math.round(r.left),y:Math.round(r.top),w:Math.round(r.width),h:Math.round(r.height)}};"
       "cleanup();"
       "window.webkit.messageHandlers.diriPicker.postMessage(payload);"
     "}"
     "function onKey(e){"
       "if(e.key==='Escape'){e.preventDefault();e.stopPropagation();cleanup();window.webkit.messageHandlers.diriPicker.postMessage({cancelled:true});}"
     "}"
     "document.addEventListener('mousemove',onMove,true);"
     "document.addEventListener('click',onClick,true);"
     "document.addEventListener('keydown',onKey,true);"
     "})()";

static NSString *const kDiriRegionPickerJS =
    @"(function(){"
     "if(typeof window.__diriPickerCleanup==='function')window.__diriPickerCleanup();"
     "var host=document.createElement('div');"
     "host.id='__diri_picker_host';"
     "host.style.cssText='position:fixed;inset:0;z-index:2147483647;margin:0;padding:0;cursor:crosshair;user-select:none;-webkit-user-select:none;';"
     "var shadow=host.attachShadow({mode:'open'});"
     "var dark=window.matchMedia&&window.matchMedia('(prefers-color-scheme: dark)').matches;"
     "var scrim=document.createElement('div');"
     "scrim.style.cssText='position:fixed;inset:0;background:rgba(0,0,0,0.12);';"
     "var sel=document.createElement('div');"
     "sel.style.cssText='position:fixed;display:none;box-sizing:border-box;border:1.5px solid #3B82F6;background:transparent;border-radius:3px;box-shadow:0 0 0 9999px rgba(0,0,0,0.22);pointer-events:none;';"
     "var dim=document.createElement('div');"
     "dim.style.cssText='position:fixed;display:none;pointer-events:none;font:500 11px/1.3 -apple-system,BlinkMacSystemFont,ui-monospace,SFMono-Regular,monospace;background:#18181B;color:#FAFAFA;padding:2px 6px;border-radius:4px;';"
     "var bar=document.createElement('div');"
     "bar.style.cssText='position:fixed;display:none;align-items:center;gap:6px;padding:6px 8px;border-radius:10px;border:1px solid '+(dark?'rgba(255,255,255,0.14)':'rgba(0,0,0,0.12)')+';background:'+(dark?'#1F1F22':'#FFFFFF')+';box-shadow:0 8px 24px rgba(0,0,0,'+(dark?'0.42':'0.14')+');font-family:-apple-system,BlinkMacSystemFont,sans-serif;';"
     "var inp=document.createElement('input');"
     "inp.type='text';inp.placeholder='Add a note (optional)';"
     "inp.style.cssText='width:200px;height:26px;padding:0 8px;border-radius:6px;border:1px solid '+(dark?'rgba(255,255,255,0.12)':'rgba(0,0,0,0.12)')+';background:'+(dark?'#161618':'#F7F7F9')+';color:'+(dark?'#FAFAFA':'#111111')+';font:400 12px -apple-system,BlinkMacSystemFont,sans-serif;outline:none;';"
     "var okBtn=document.createElement('button');"
     "okBtn.type='button';okBtn.textContent='Attach';"
     "okBtn.style.cssText='height:26px;padding:0 10px;border:none;border-radius:6px;background:'+(dark?'#FAFAFA':'#171717')+';color:'+(dark?'#111111':'#FFFFFF')+';font:500 12px -apple-system,BlinkMacSystemFont,sans-serif;cursor:pointer;';"
     "var cancelBtn=document.createElement('button');"
     "cancelBtn.type='button';cancelBtn.textContent='Cancel';"
     "cancelBtn.style.cssText='height:26px;padding:0 8px;border:none;border-radius:6px;background:transparent;color:'+(dark?'#A1A1AA':'#52525B')+';font:400 12px -apple-system,BlinkMacSystemFont,sans-serif;cursor:pointer;';"
     "bar.appendChild(inp);bar.appendChild(okBtn);bar.appendChild(cancelBtn);"
     "shadow.appendChild(scrim);shadow.appendChild(sel);shadow.appendChild(dim);shadow.appendChild(bar);"
     "(document.documentElement||document.body).appendChild(host);"
     "var dragging=false,locked=false,sx=0,sy=0,rx=0,ry=0,rw=0,rh=0;"
     "function cleanup(){"
       "document.removeEventListener('keydown',onKey,true);"
       "window.removeEventListener('mouseup',onUp,true);"
       "if(host&&host.parentNode)host.parentNode.removeChild(host);"
       "delete window.__diriPickerCleanup;"
     "}"
     "window.__diriPickerCleanup=cleanup;"
     "function updateBox(cx,cy){"
       "rx=Math.min(sx,cx);ry=Math.min(sy,cy);rw=Math.abs(cx-sx);rh=Math.abs(cy-sy);"
       "scrim.style.background='transparent';"
       "sel.style.display='block';sel.style.left=rx+'px';sel.style.top=ry+'px';sel.style.width=rw+'px';sel.style.height=rh+'px';"
       "dim.textContent=Math.round(rw)+' \\u00D7 '+Math.round(rh);"
       "dim.style.display='block';dim.style.left=Math.max(6,rx)+'px';dim.style.top=Math.max(6,ry-24)+'px';"
     "}"
     "function submit(){"
       "var note=(inp.value||'').trim().slice(0,280);"
       "var payload={kind:'region',url:String(window.location.href||''),note:note,rect:{x:Math.round(rx),y:Math.round(ry),w:Math.round(rw),h:Math.round(rh)}};"
       "cleanup();"
       "window.webkit.messageHandlers.diriPicker.postMessage(payload);"
     "}"
     "function cancel(){"
       "cleanup();"
       "window.webkit.messageHandlers.diriPicker.postMessage({cancelled:true});"
     "}"
     "function onUp(e){"
       "if(!dragging)return;dragging=false;updateBox(e.clientX,e.clientY);"
       "if(rw<8||rh<8){sel.style.display='none';dim.style.display='none';scrim.style.background='rgba(0,0,0,0.12)';return;}"
       "locked=true;host.style.cursor='default';"
       "bar.style.display='flex';"
       "var bw=336,bh=40;"
       "var bx=Math.max(8,Math.min(window.innerWidth-bw-8,rx));"
       "var by=ry+rh+8;if(by+bh>window.innerHeight-8)by=Math.max(8,ry-bh-8);"
       "bar.style.left=bx+'px';bar.style.top=by+'px';"
       "setTimeout(function(){inp.focus();},0);"
     "}"
     "scrim.addEventListener('mousedown',function(e){"
       "if(locked)return;e.preventDefault();dragging=true;sx=e.clientX;sy=e.clientY;updateBox(sx,sy);"
     "});"
     "scrim.addEventListener('mousemove',function(e){"
       "if(!dragging)return;e.preventDefault();updateBox(e.clientX,e.clientY);"
     "});"
     "window.addEventListener('mouseup',onUp,true);"
     "okBtn.addEventListener('click',function(e){e.preventDefault();e.stopPropagation();submit();});"
     "cancelBtn.addEventListener('click',function(e){e.preventDefault();e.stopPropagation();cancel();});"
     "inp.addEventListener('keydown',function(e){if(e.key==='Enter'){e.preventDefault();submit();}else if(e.key==='Escape'){e.preventDefault();cancel();}});"
     "function onKey(e){if(e.key==='Escape'){e.preventDefault();e.stopPropagation();cancel();}}"
     "document.addEventListener('keydown',onKey,true);"
     "})()";

static NSString *browser_save_snapshot_png(NSImage *img, NSString *save_dir, NSString *prefix) {
    if (!img || !save_dir || save_dir.length == 0) return nil;
    CGImageRef cg = [img CGImageForProposedRect:NULL context:nil hints:nil];
    if (!cg) return nil;
    [[NSFileManager defaultManager] createDirectoryAtPath:save_dir
                              withIntermediateDirectories:YES
                                               attributes:@{NSFilePosixPermissions: @(0700)}
                                                    error:nil];
    NSString *name = [NSString stringWithFormat:@"%@-%lld-%u.png",
                      prefix ?: @"diri-browser", (long long)time(NULL), arc4random()];
    NSString *path = [save_dir stringByAppendingPathComponent:name];
    NSString *tmp = [path stringByAppendingFormat:@".%u.tmp", arc4random()];
    bool ok = false;
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:tmp],
                                                                CFSTR("public.png"), 1, NULL);
    if (dst) {
        CGImageDestinationAddImage(dst, cg, NULL);
        ok = CGImageDestinationFinalize(dst);
        CFRelease(dst);
    }
    if (ok) ok = (rename(tmp.fileSystemRepresentation, path.fileSystemRepresentation) == 0);
    if (!ok) {
        unlink(tmp.fileSystemRepresentation);
        return nil;
    }
    return path;
}

static void browser_picker_finish_dict(int32_t slot, uint32_t gen, NSDictionary *dict) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return;
    BrowserSlot *bs = &g_browser_slots[slot];
    if (bs->picker_gen != gen) return;
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
    bs->picker_json = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
    bs->picker_state = 2;
    diri_os_request_render();
}

static void browser_picker_handle_message(int32_t slot, id body) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return;
    BrowserSlot *bs = &g_browser_slots[slot];
    if (![body isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *dict = (NSDictionary *)body;
    uint32_t gen = bs->picker_gen;
    if ([dict[@"cancelled"] boolValue]) {
        browser_picker_finish_dict(slot, gen, @{@"cancelled": @YES});
        return;
    }

    WKWebView *wv = bs->web_view;
    NSString *save_dir = bs->picker_save_dir;
    NSMutableDictionary *mut = [dict mutableCopy];
    NSDictionary *rdict = [dict[@"rect"] isKindOfClass:[NSDictionary class]] ? dict[@"rect"] : nil;
    NSString *kind = [dict[@"kind"] isKindOfClass:[NSString class]] ? dict[@"kind"] : @"element";
    if (!wv || !save_dir || save_dir.length == 0 || !rdict) {
        browser_picker_finish_dict(slot, gen, mut);
        return;
    }

    CGFloat mag = (wv.magnification > 0.1) ? wv.magnification : 1.0;
    CGFloat rx = [rdict[@"x"] doubleValue] * mag;
    CGFloat ry = [rdict[@"y"] doubleValue] * mag;
    CGFloat rw = [rdict[@"w"] doubleValue] * mag;
    CGFloat rh = [rdict[@"h"] doubleValue] * mag;
    CGRect bounds = wv.bounds;
    CGRect crop = CGRectIntersection(CGRectMake(rx, ry, rw, rh), bounds);
    if (CGRectIsEmpty(crop) || crop.size.width < 2.0 || crop.size.height < 2.0) {
        crop = bounds;
    }

    // Wait one short frame so the removed overlay paints clean before taking the snapshot crop.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 32 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return;
        BrowserSlot *b = &g_browser_slots[slot];
        if (b->picker_gen != gen || b->web_view != wv) return;
        WKSnapshotConfiguration *cfg = [[NSClassFromString(@"WKSnapshotConfiguration") alloc] init];
        cfg.rect = crop;
        cfg.afterScreenUpdates = YES;
        [wv takeSnapshotWithConfiguration:cfg completionHandler:^(NSImage *img, NSError *err) {
            (void)err;
            if (img) {
                NSString *prefix = [kind isEqualToString:@"region"] ? @"diri-region" : @"diri-element";
                NSString *saved = browser_save_snapshot_png(img, save_dir, prefix);
                if (saved.length > 0) {
                    mut[@"image_path"] = saved;
                }
            }
            browser_picker_finish_dict(slot, gen, mut);
        }];
    });
}

bool diri_os_browser_picker_start(int32_t slot, int32_t mode, const char *save_dir) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return false;
    @autoreleasepool {
        BrowserSlot *bs = &g_browser_slots[slot];
        WKWebView *wv = bs->web_view;
        if (!wv || (mode != 1 && mode != 2)) return false;

        bs->picker_gen++;
        bs->picker_state = 1;
        bs->picker_json = nil;
        bs->picker_save_dir = (save_dir && save_dir[0]) ? [NSString stringWithUTF8String:save_dir] : nil;

        NSView *host = diri_os_get_metal_view();
        if (host && host.window && !wv.hidden) {
            [host.window makeFirstResponder:wv];
        }
        NSString *js = (mode == 1) ? kDiriElementPickerJS : kDiriRegionPickerJS;
        uint32_t gen = bs->picker_gen;
        [wv evaluateJavaScript:js completionHandler:^(id result, NSError *error) {
            (void)result;
            if (error) {
                browser_picker_finish_dict(slot, gen, @{@"cancelled": @YES});
            }
        }];
        return true;
    }
}

void diri_os_browser_picker_stop(int32_t slot) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return;
    @autoreleasepool {
        BrowserSlot *bs = &g_browser_slots[slot];
        bs->picker_gen++;
        bs->picker_state = 0;
        bs->picker_json = nil;
        if (bs->web_view) {
            [bs->web_view evaluateJavaScript:kDiriPickerStopJS completionHandler:nil];
        }
    }
}

int32_t diri_os_browser_picker_poll(int32_t slot, char *out_json, int32_t cap) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return -1;
    BrowserSlot *bs = &g_browser_slots[slot];
    if (bs->picker_state != 2) return -1;
    const char *u = bs->picker_json.UTF8String;
    if (!u) u = "";
    int32_t n = (int32_t)strlen(u);
    if (out_json && cap > 0) {
        int32_t c = n < cap ? n : cap;
        memcpy(out_json, u, (size_t)c);
        n = c;
    }
    bs->picker_state = 0;
    bs->picker_json = nil;
    return n;
}
