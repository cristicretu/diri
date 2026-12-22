// Sparkle 2, loaded at run time, with no window of its own, and a plain feed fetch for builds
// without it.
//
// - Dev and local builds have no feed or no Sparkle.framework: `diri_os_updater_init()` does
//   nothing and the app asks the feed itself with `diri_os_updater_fetch_appcast()`.
// - Packaged builds run Sparkle's updater with our own user driver (DiriUpdateDriver). Sparkle
//   finds, downloads, verifies (EdDSA and code signature) and installs; what it would have said
//   in a window or an alert is a state (`diri_os_updater_state`) that Settings > About and the
//   "Update ready" note show.

#import <Cocoa/Cocoa.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <Security/Security.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <libproc.h>
#include <limits.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#include "sparkle_bridge.h"

#ifndef DIRI_APP_VERSION_FALLBACK
#define DIRI_APP_VERSION_FALLBACK "2.0.0"
#endif

#ifndef DIRI_APP_BUILD_FALLBACK
#define DIRI_APP_BUILD_FALLBACK "200"
#endif

static id g_updater = nil; // SPUUpdater
static bool g_updater_started = false;
static bool g_sparkle_init_attempted = false;
static id g_sparkle_delegate = nil;
static id g_sparkle_driver = nil;

// An update Sparkle downloaded, verified (EdDSA + code signature) and staged. It installs when the
// app quits; `g_install_now` installs it now and reopens the app (the "Restart to update" button).
static volatile bool g_update_staged = false;
static char g_update_version[64];
static void (^g_install_now)(void) = nil;


// DIRI_UPDATE_FEED_URL: tests point a build at a local feed. Only https, or http on this Mac.
static NSString *feed_override(void) {
    const char *env = getenv("DIRI_UPDATE_FEED_URL");
    if (!env || env[0] == '\0') return nil;
    NSURL *u = [NSURL URLWithString:[NSString stringWithUTF8String:env]];
    if (!u) return nil;
    NSString *scheme = u.scheme.lowercaseString, *host = u.host.lowercaseString;
    bool ok = [scheme isEqualToString:@"https"] ||
              ([scheme isEqualToString:@"http"] && ([host isEqualToString:@"127.0.0.1"] || [host isEqualToString:@"localhost"]));
    return ok ? u.absoluteString : nil;
}

static id get_obj(id o, const char *name) {
    SEL s = sel_registerName(name);
    return [o respondsToSelector:s] ? ((id(*)(id, SEL))objc_msgSend)(o, s) : nil;
}
static bool get_bool(id o, const char *name) {
    SEL s = sel_registerName(name);
    return [o respondsToSelector:s] && ((BOOL(*)(id, SEL))objc_msgSend)(o, s);
}
static NSInteger get_int(id o, const char *name) {
    SEL s = sel_registerName(name);
    return [o respondsToSelector:s] ? ((NSInteger(*)(id, SEL))objc_msgSend)(o, s) : 0;
}
static void call(id o, const char *name) {
    SEL s = sel_registerName(name);
    if ([o respondsToSelector:s]) ((void (*)(id, SEL))objc_msgSend)(o, s);
}

static NSString *item_version(id item) {
    id v = get_obj(item, "displayVersionString");
    return [v isKindOfClass:[NSString class]] ? v : @"";
}

// ── What the app shows ───────────────────────────────────────────────────────────────────────
// Main thread only, like everything Sparkle calls here.
//
// A check somebody asked for goes in two steps. Sparkle's own "check for updates" looks first; it
// also finds a version skipped in the past and reports errors. When it finds an update it is told
// "not now", and Sparkle's quiet background updater, the one that runs every few hours anyway,
// downloads and stages it. Both kinds of check so end in the same place (willInstallUpdateOnQuit),
// and the quiet one is the only one whose restart can't bring up Sparkle's progress window.

static DiriUpdateState g_state = DIRI_UPDATE_IDLE;
static char g_state_ver[64];
static bool g_asked = false;   // somebody waits for the answer
static bool g_stage = false;   // their check found an update; the quiet updater's turn
static bool g_install = false; // they pressed Install: macOS may ask for a password
static NSURL *g_info_url = nil; // an update that can only be had from a web page

// Sparkle's error codes (SUErrors.h)
enum { ERR_NO_UPDATE = 1001, ERR_DISK_IMAGE = 1003, ERR_TRANSLOCATED = 1005, ERR_CANCELED = 4007, ERR_AUTH_LATER = 4008 };
enum { CHOICE_INSTALL = 1, CHOICE_DISMISS = 2 };                      // SPUUserUpdateChoice
enum { STAGE_NOT_DOWNLOADED = 0, STAGE_DOWNLOADED = 1, STAGE_INSTALLING = 2 }; // SPUUserUpdateStage
enum { CHECK_BY_USER = 0 };                                           // SPUUpdateCheck

static void set_state(DiriUpdateState s, NSString *version) {
    const char *v = version.UTF8String ? version.UTF8String : "";
    if (g_state == s && strcmp(g_state_ver, v) == 0) return;
    g_state = s;
    strlcpy(g_state_ver, v, sizeof(g_state_ver));
    diri_os_request_render();
}

// The answer is in: nothing is being waited for any more.
static void settle(DiriUpdateState s, NSString *version) {
    g_asked = g_stage = g_install = false;
    set_state(s, version);
}

// Another copy was put in place of the running app. macOS can't tell who is asking any more, so
// starting Sparkle's installer fails after every download until the app is opened again.
bool diri_updater_fake_replaced = false; // tests
static bool app_replaced(void) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    return diri_updater_fake_replaced || proc_pidpath(getpid(), path, sizeof(path)) <= 0;
}

static void settle_error(NSError *error) {
    NSString *v = @(g_state_ver);
    bool found = g_state == DIRI_UPDATE_DOWNLOADING || g_state == DIRI_UPDATE_INSTALLING;
    if (error.code == ERR_DISK_IMAGE || error.code == ERR_TRANSLOCATED) {
        settle(DIRI_UPDATE_MOVE_APP, @"");
    } else if (error.code == ERR_CANCELED) { // the password dialog was turned down
        settle(DIRI_UPDATE_AVAILABLE, v);
    } else {
        settle(found ? DIRI_UPDATE_INSTALL_FAILED : DIRI_UPDATE_CHECK_FAILED, found ? v : @"");
    }
}

static void settle_not_found(NSError *error) {
    NSInteger why = [error.userInfo[@"SUNoUpdateFoundReason"] integerValue]; // SPUNoUpdateFoundReason
    if (why == 3) settle(DIRI_UPDATE_OLD_MACOS, item_version(error.userInfo[@"SULatestAppcastItemFound"]));
    else settle(DIRI_UPDATE_UP_TO_DATE, @"");
}

// ── The first run, ahead of time ─────────────────────────────────────────────────────────────
// macOS scans a program the first time it runs: about 0.3 s for this one, spent after Restart with no
// window on screen. The scan belongs to the file, and Sparkle installs by swapping the staged app into
// place, so running that file once while it waits leaves nothing to scan (8 ms). Sparkle's own
// `gktool scan` only saves a third of it. `--handoff-caps` prints a line and exits; the daemon asks the
// same of a new build before it hands over (daemon_handoff.odin).

// Where Sparkle keeps a staged app: <caches>/<bundle id>/org.sparkle-project.Sparkle/Installation/*/*/<name>.app
static NSArray<NSURL *> *staged_apps(void) {
    NSString *me = NSBundle.mainBundle.bundleIdentifier;
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    if (!me || !caches) return @[];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSURL *> *apps = [NSMutableArray array];
    NSArray<NSURL *> *level = @[ [NSURL fileURLWithPath:[NSString stringWithFormat:@"%@/%@/org.sparkle-project.Sparkle/Installation", caches, me] isDirectory:YES] ];
    for (int depth = 0; depth < 3; depth++) {
        NSMutableArray<NSURL *> *next = [NSMutableArray array];
        for (NSURL *dir in level) {
            NSArray<NSURL *> *in = [fm contentsOfDirectoryAtURL:dir includingPropertiesForKeys:@[ NSURLIsDirectoryKey, NSURLIsSymbolicLinkKey ] options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
            for (NSURL *u in in) {
                NSNumber *folder = nil, *link = nil;
                [u getResourceValue:&folder forKey:NSURLIsDirectoryKey error:nil];
                [u getResourceValue:&link forKey:NSURLIsSymbolicLinkKey error:nil];
                if (!folder.boolValue || link.boolValue) continue;
                if ([u.pathExtension isEqualToString:@"app"]) [apps addObject:u];
                else [next addObject:u];
            }
        }
        level = next;
    }
    return apps;
}

// Signed by whoever signed this app, and unchanged since. Sparkle checked that already; this is for
// a file found by looking in a folder.
static bool same_signer(NSURL *app) {
    SecCodeRef me = NULL;
    SecStaticCodeRef mine = NULL, theirs = NULL;
    SecRequirementRef need = NULL;
    bool ok = SecCodeCopySelf(kSecCSDefaultFlags, &me) == errSecSuccess &&
              SecCodeCopyStaticCode(me, kSecCSDefaultFlags, &mine) == errSecSuccess &&
              SecCodeCopyDesignatedRequirement(mine, kSecCSDefaultFlags, &need) == errSecSuccess &&
              SecStaticCodeCreateWithPath((__bridge CFURLRef)app, kSecCSDefaultFlags, &theirs) == errSecSuccess &&
              SecStaticCodeCheckValidity(theirs, kSecCSStrictValidate, need) == errSecSuccess;
    if (me) CFRelease(me);
    if (mine) CFRelease(mine);
    if (theirs) CFRelease(theirs);
    if (need) CFRelease(need);
    return ok;
}

static void run_once(NSURL *app) {
    NSString *exe = [NSBundle bundleWithURL:app].executablePath;
    // Never a build that doesn't know the flag: it would open its window instead.
    NSData *bytes = exe ? [NSData dataWithContentsOfFile:exe options:NSDataReadingMappedAlways error:nil] : nil;
    if (!bytes || !memmem(bytes.bytes, bytes.length, "diri-handoff ", 13)) return;
    char *argv[] = {(char *)exe.fileSystemRepresentation, "--handoff-caps", NULL};
    char *envp[] = {"PATH=/usr/bin:/bin", NULL};
    posix_spawn_file_actions_t io;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_init(&io);
    posix_spawnattr_init(&attr);
    for (int fd = 0; fd < 3; fd++) posix_spawn_file_actions_addopen(&io, fd, "/dev/null", O_RDWR, 0);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
    pid_t pid = 0;
    int err = posix_spawn(&pid, argv[0], &io, &attr, argv, envp);
    posix_spawn_file_actions_destroy(&io);
    posix_spawnattr_destroy(&attr);
    if (err != 0) return;
    for (int i = 0; i < 1000; i++) { // 10 s
        pid_t r = waitpid(pid, NULL, WNOHANG);
        if (r == pid || (r < 0 && errno != EINTR)) return;
        usleep(10000);
    }
    kill(pid, SIGKILL);
    waitpid(pid, NULL, 0);
}

// Once the update is staged, and again at Restart in case macOS forgot the scan in between.
static void warm_staged_app(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            for (NSURL *app in staged_apps()) if (same_signer(app)) run_once(app);
        }
    });
}

static bool start_updater(void) {
    if (g_updater_started) return true;
    SEL s = NSSelectorFromString(@"startUpdater:");
    if (![g_updater respondsToSelector:s]) return false;
    NSError *error = nil;
    g_updater_started = ((BOOL(*)(id, SEL, NSError **))objc_msgSend)(g_updater, s, &error);
    if (!g_updater_started) fprintf(stderr, "diri updater: can't start: %s\n", error.localizedDescription.UTF8String);
    return g_updater_started;
}

// Starts the next step once Sparkle is free. It is busy during its own scheduled check, and for a
// moment after launch and after each check; the observer below calls again when it is done.
static void pump(void) {
    if (!g_asked || !g_updater) return;
    if (!start_updater()) {
        settle(DIRI_UPDATE_CHECK_FAILED, @"");
        return;
    }
    if (get_bool(g_updater, "sessionInProgress")) return;
    call(g_updater, g_stage ? "checkForUpdatesInBackground" : "checkForUpdates");
}

// SPUUpdaterDelegate, by selector: Sparkle is loaded at run time, so there is no protocol to adopt.
@implementation DiriSparkleDelegate
- (NSString *)feedURLStringForUpdater:(id)updater {
    (void)updater;
    return feed_override(); // nil: Info.plist SUFeedURL
}
- (BOOL)updater:(id)updater shouldDownloadReleaseNotesForUpdate:(id)item {
    (void)updater; (void)item;
    return NO; // nothing shows them
}
- (void)updater:(id)updater didFindValidUpdate:(id)item {
    (void)updater;
    fprintf(stderr, "diri updater: found %s\n", item_version(item).UTF8String);
}
- (void)updater:(id)updater willDownloadUpdate:(id)item withRequest:(id)request {
    (void)updater; (void)request;
    set_state(DIRI_UPDATE_DOWNLOADING, item_version(item));
}
- (void)updater:(id)updater didDownloadUpdate:(id)item {
    (void)updater;
    fprintf(stderr, "diri updater: downloaded %s\n", item_version(item).UTF8String);
}
- (void)updater:(id)updater failedToDownloadUpdate:(id)item error:(NSError *)error {
    (void)updater;
    fprintf(stderr, "diri updater: download of %s failed: %s\n", item_version(item).UTF8String, error.localizedDescription.UTF8String);
}
// Also the end of a scheduled check, which says nothing. The person's own check hears it as
// showUpdateNotFoundWithError below.
- (void)updaterDidNotFindUpdate:(id)updater error:(NSError *)error {
    (void)updater;
    if (g_stage) settle_not_found(error); // gone from the feed between the two steps
    else if (g_state == DIRI_UPDATE_AVAILABLE && !g_asked) set_state(DIRI_UPDATE_IDLE, @"");
}
- (void)updater:(id)updater didAbortWithError:(NSError *)error {
    (void)updater;
    if (error.code == ERR_NO_UPDATE) return;
    fprintf(stderr, "diri updater: stopped: %s\n", error.localizedDescription.UTF8String);
    if (g_stage || (g_asked && error.code == ERR_CANCELED)) {
        settle_error(error);
    } else if (g_state == DIRI_UPDATE_DOWNLOADING) { // a scheduled one fails quietly
        set_state(g_asked ? DIRI_UPDATE_CHECKING : DIRI_UPDATE_IDLE, @"");
    }
}
- (void)updater:(id)updater didFinishUpdateCycleForUpdateCheck:(NSInteger)check error:(NSError *)error {
    (void)updater; (void)error;
    // Every end above settles; this is for one Sparkle keeps to itself.
    if (g_asked && (check == CHECK_BY_USER) != g_stage) settle(DIRI_UPDATE_IDLE, @"");
    pump();
}
// Sparkle calls this once the update is extracted and its signatures check out. Returning YES
// keeps Sparkle quiet: it installs on quit, and the app offers "Restart to update" meanwhile.
// Agents and terminals live in the daemon (its own launchd job), so quitting the app never ends
// them; the reopened app's hello makes the daemon exec the new binary in place (daemon_handoff.odin).
- (BOOL)updater:(id)updater willInstallUpdateOnQuit:(id)item immediateInstallationBlock:(void (^)(void))block {
    (void)updater;
    NSString *v = item_version(item);
    strlcpy(g_update_version, v.UTF8String ? v.UTF8String : "", sizeof(g_update_version));
    g_install_now = [block copy];
    g_update_staged = true;
    fprintf(stderr, "diri updater: staged %s, installs on quit\n", g_update_version);
    settle(DIRI_UPDATE_READY, v);
    warm_staged_app();
    diri_os_request_render();
    return YES;
}
- (void)observeValueForKeyPath:(NSString *)path ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    (void)path; (void)object; (void)change; (void)context;
    dispatch_async(dispatch_get_main_queue(), ^{ pump(); });
}
@end

// SPUUserDriver, by selector. Every reply is given here and at once, so a check can't hang on it:
// Sparkle's session stays open, and later checks do nothing, until its block is called.
@implementation DiriUpdateDriver
- (void)showUpdatePermissionRequest:(id)request reply:(void (^)(id))reply {
    (void)request; // SUEnableAutomaticChecks is in Info.plist, so Sparkle has no reason to ask
    Class cls = NSClassFromString(@"SUUpdatePermissionResponse");
    SEL init = NSSelectorFromString(@"initWithAutomaticUpdateChecks:sendSystemProfile:");
    id r = [cls instancesRespondToSelector:init] ? ((id(*)(id, SEL, BOOL, BOOL))objc_msgSend)([cls alloc], init, YES, NO) : nil;
    reply(r);
}
- (void)showUserInitiatedUpdateCheckWithCancellation:(void (^)(void))cancellation {
    (void)cancellation;
    set_state(DIRI_UPDATE_CHECKING, @"");
}
- (void)showUpdateFoundWithAppcastItem:(id)item state:(id)state reply:(void (^)(NSInteger))reply {
    NSInteger stage = get_int(state, "stage"), choice = CHOICE_DISMISS;
    bool page = get_bool(item, "isInformationOnlyUpdate"), major = get_bool(item, "isMajorUpgrade");
    NSString *v = item_version(item);
    id url = page ? get_obj(item, "infoURL") : nil;
    g_info_url = [url isKindOfClass:[NSURL class]] ? url : nil;
    if (stage == STAGE_INSTALLING) { // authorized earlier (showReadyToInstallAndRelaunch)
        settle(DIRI_UPDATE_ON_QUIT, v);
    } else if (!page && g_install && (stage == STAGE_DOWNLOADED || major)) {
        g_stage = false;
        choice = CHOICE_INSTALL;
        set_state(DIRI_UPDATE_INSTALLING, v);
    } else if (!page && !major && stage == STAGE_NOT_DOWNLOADED && get_bool(state, "userInitiated")) {
        g_stage = true; // didFinishUpdateCycle starts it
        set_state(DIRI_UPDATE_DOWNLOADING, v);
    } else { // only with the person's say: a password, a web page, downloads they turned off
        settle(DIRI_UPDATE_AVAILABLE, v);
    }
    reply(choice);
}
- (void)showUpdateReleaseNotesWithDownloadData:(id)data { (void)data; }
- (void)showUpdateReleaseNotesFailedToDownloadWithError:(NSError *)error { (void)error; }
- (void)showUpdateNotFoundWithError:(NSError *)error acknowledgement:(void (^)(void))acknowledgement {
    settle_not_found(error);
    acknowledgement();
}
- (void)showUpdaterError:(NSError *)error acknowledgement:(void (^)(void))acknowledgement {
    settle_error(error);
    acknowledgement();
}
- (void)showDownloadInitiatedWithCancellation:(void (^)(void))cancellation { (void)cancellation; }
- (void)showDownloadDidReceiveExpectedContentLength:(uint64_t)length { (void)length; }
- (void)showDownloadDidReceiveDataOfLength:(uint64_t)length { (void)length; }
- (void)showDownloadDidStartExtractingUpdate { set_state(DIRI_UPDATE_INSTALLING, @(g_state_ver)); }
- (void)showExtractionReceivedProgress:(double)progress { (void)progress; }
// Only after Install: a password was given, or a major version was agreed to. "Install" here would
// quit the app at once and let Sparkle's helper open its progress window, so the update waits for
// the next quit instead.
- (void)showReadyToInstallAndRelaunch:(void (^)(NSInteger))reply {
    settle(DIRI_UPDATE_ON_QUIT, @(g_state_ver));
    reply(CHOICE_DISMISS);
}
- (void)showInstallingUpdateWithApplicationTerminated:(BOOL)terminated retryTerminatingApplication:(void (^)(void))retry {
    (void)terminated; (void)retry;
}
- (void)showUpdateInstalledAndRelaunched:(BOOL)relaunched acknowledgement:(void (^)(void))acknowledgement {
    (void)relaunched;
    acknowledgement();
}
- (void)dismissUpdateInstallation {}
- (void)showUpdateInFocus { diri_os_request_render(); }
@end

// SPUUpdater, except that the second step of a check somebody asked for downloads even when
// background downloads were turned off (a checkbox in the window older versions showed).
static BOOL updater_downloads(id self, SEL cmd) {
    if (g_stage) return YES;
    struct objc_super sup = {self, NSClassFromString(@"SPUUpdater")};
    return ((BOOL(*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, cmd);
}

static Class updater_class(void) {
    static Class cls = Nil;
    Class real = NSClassFromString(@"SPUUpdater");
    if (cls || !real) return cls;
    SEL s = NSSelectorFromString(@"automaticallyDownloadsUpdates");
    Method m = class_getInstanceMethod(real, s);
    cls = m ? objc_allocateClassPair(real, "DiriUpdater", 0) : Nil;
    if (!cls) return real;
    class_addMethod(cls, s, (IMP)updater_downloads, method_getTypeEncoding(m));
    objc_registerClassPair(cls);
    return cls;
}

// Takes the updater to use. Tests pass a made-up one (sparkle_bridge_test.m).
void diri_updater_adopt(id updater, id delegate, id driver) {
    if (g_updater) [g_updater removeObserver:g_sparkle_delegate forKeyPath:@"sessionInProgress"];
    g_updater = updater;
    g_sparkle_delegate = delegate;
    g_sparkle_driver = driver;
    g_updater_started = false;
    g_update_staged = false;
    g_install_now = nil;
    g_info_url = nil;
    settle(DIRI_UPDATE_IDLE, @"");
    [updater addObserver:delegate forKeyPath:@"sessionInProgress" options:0 context:NULL];
}

static int32_t copy_nsstring_utf8(NSString *str, const char *fallback, char *out_buf, int32_t cap) {
    if (!out_buf || cap <= 1) return 0;
    const char *src = NULL;
    if (str && [str isKindOfClass:[NSString class]] && str.length > 0) {
        src = [str UTF8String];
    }
    if (!src || src[0] == '\0') {
        src = fallback ? fallback : "";
    }
    size_t n = strlen(src);
    if ((int32_t)n >= cap) n = (size_t)(cap - 1);
    if (n > 0) memcpy(out_buf, src, n);
    out_buf[n] = '\0';
    return (int32_t)n;
}

static bool resolve_sparkle_framework_path(char *out_path, size_t out_cap) {
    if (!out_path || out_cap < 32) return false;
    out_path[0] = '\0';

    // 1. Standard bundle path: Diri.app/Contents/Frameworks/Sparkle.framework/Sparkle
    NSString *fw_dir = [[NSBundle mainBundle] privateFrameworksPath];
    if (fw_dir && fw_dir.length > 0) {
        NSString *candidate = [fw_dir stringByAppendingPathComponent:@"Sparkle.framework/Sparkle"];
        const char *cpath = [candidate fileSystemRepresentation];
        if (cpath && access(cpath, R_OK) == 0) {
            size_t len = strlen(cpath);
            if (len < out_cap) {
                memcpy(out_path, cpath, len + 1);
                return true;
            }
        }
    }

    // 2. Fallback via @executable_path/../Frameworks/Sparkle.framework/Sparkle
    char exe_buf[PATH_MAX];
    uint32_t exe_sz = (uint32_t)sizeof(exe_buf);
    if (_NSGetExecutablePath(exe_buf, &exe_sz) == 0) {
        char resolved[PATH_MAX];
        const char *base = realpath(exe_buf, resolved) ? resolved : exe_buf;
        char dir_copy[PATH_MAX];
        strlcpy(dir_copy, base, sizeof(dir_copy));
        char *exe_dir = dirname(dir_copy);
        if (exe_dir) {
            int written = snprintf(out_path, out_cap, "%s/../Frameworks/Sparkle.framework/Sparkle", exe_dir);
            if (written > 0 && (size_t)written < out_cap && access(out_path, R_OK) == 0) {
                return true;
            }
        }
    }

    out_path[0] = '\0';
    return false;
}

static void sparkle_init_on_main_thread(void) {
    if (g_sparkle_init_attempted) return;
    g_sparkle_init_attempted = true;

    @autoreleasepool {
        char fw_path[PATH_MAX];
        if (!resolve_sparkle_framework_path(fw_path, sizeof(fw_path))) {
            return;
        }

        // No feed (local installs, dev builds): nothing to update from, so leave Sparkle unloaded.
        NSString *feed = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"SUFeedURL"];
        if (feed_override() == nil && (![feed isKindOfClass:[NSString class]] || feed.length == 0)) {
            return;
        }

        if (!dlopen(fw_path, RTLD_LAZY | RTLD_LOCAL)) return;

        Class cls = updater_class();
        SEL init_sel = NSSelectorFromString(@"initWithHostBundle:applicationBundle:userDriver:delegate:");
        if (![cls instancesRespondToSelector:init_sel]) return;

        @try {
            NSBundle *app = [NSBundle mainBundle];
            id delegate = [[DiriSparkleDelegate alloc] init], driver = [[DiriUpdateDriver alloc] init];
            typedef id (*InitFn)(id, SEL, NSBundle *, NSBundle *, id, id);
            id updater = ((InitFn)objc_msgSend)([cls alloc], init_sel, app, app, driver, delegate);
            if (updater) diri_updater_adopt(updater, delegate, driver);
            (void)start_updater(); // refused: asking for a check tries again and says so
        } @catch (NSException *ex) {
            fprintf(stderr, "diri updater: %s\n", ex.reason.UTF8String);
            g_updater = nil;
        }
    }
}

void diri_os_updater_init(void) {
    if (g_sparkle_init_attempted) return;
    if ([NSThread isMainThread]) {
        sparkle_init_on_main_thread();
    } else {
        dispatch_sync(dispatch_get_main_queue(), ^{
            sparkle_init_on_main_thread();
        });
    }
}

bool diri_os_updater_has_sparkle(void) {
    return g_updater != nil;
}

// Main thread. During a check, or with an update already waiting, there's nothing to start.
void diri_os_updater_check_for_updates(void) {
    if (!g_updater || g_asked || g_update_staged || g_state == DIRI_UPDATE_ON_QUIT) return;
    if (app_replaced()) {
        settle(DIRI_UPDATE_REOPEN, @"");
        return;
    }
    g_asked = true;
    if (g_state != DIRI_UPDATE_DOWNLOADING) set_state(DIRI_UPDATE_CHECKING, @"");
    pump();
}

// The automatic update setting: Sparkle's "check automatically" (SUEnableAutomaticChecks).
bool diri_os_updater_auto_checks(void) {
    return g_updater && get_bool(g_updater, "automaticallyChecksForUpdates");
}

// The fast check (update_poll.odin) saw a newer version: Sparkle's quiet background check, the one
// its own scheduler runs, now instead of hours later. Sparkle then finds, downloads, verifies and
// stages the update exactly as it would have. False when it can't start now: Sparkle is in a
// check already, somebody's own check is under way, or an update already waits.
bool diri_os_updater_check_in_background(void) {
    if (!g_updater || g_asked || g_update_staged || g_state == DIRI_UPDATE_ON_QUIT) return false;
    if (app_replaced() || !start_updater() || get_bool(g_updater, "sessionInProgress")) return false;
    call(g_updater, "checkForUpdatesInBackground");
    return true;
}

// "Install", for an update Sparkle can't put in place by itself (DIRI_UPDATE_AVAILABLE).
void diri_os_updater_install_available(void) {
    if (g_state != DIRI_UPDATE_AVAILABLE) return;
    if (g_info_url) {
        if ([g_info_url.scheme.lowercaseString isEqualToString:@"https"]) diri_os_open_url(g_info_url.absoluteString.UTF8String);
        return;
    }
    g_install = true;
    diri_os_updater_check_for_updates();
}

// DiriUpdateState, and the version it is about ("" when there is none). Cheap: read every frame.
int32_t diri_os_updater_state(char *out_buf, int32_t cap) {
    if (out_buf && cap > 0) strlcpy(out_buf, g_state_ver, (size_t)cap);
    return g_state;
}

// Length of the staged update's version (0 when none is waiting). Cheap: read every frame.
int32_t diri_os_updater_staged(char *out_buf, int32_t cap) {
    if (!g_update_staged) return 0;
    if (!out_buf || cap <= 1) return 1;
    size_t n = strlen(g_update_version);
    if ((int32_t)n >= cap) n = (size_t)(cap - 1);
    memcpy(out_buf, g_update_version, n);
    out_buf[n] = '\0';
    return n > 0 ? (int32_t)n : 1;
}

// Restart was clicked: the app quits a moment later (UN_ASK_AFTER).
void diri_os_updater_warm(void) {
    if (g_update_staged) warm_staged_app();
}

// "Restart to update": Sparkle quits the app, installs, and reopens it.
void diri_os_updater_install_now(void) {
    if (!g_update_staged || !g_install_now) return;
    void (^block)(void) = g_install_now; // kept: Sparkle 2.3+ takes it again if the app didn't quit
    dispatch_async(dispatch_get_main_queue(), ^{ block(); });
}

// The app menu's "Restart to Update", for the note's own flow (update_ready.odin) to pick up.
static bool g_restart_asked = false;

bool diri_os_updater_take_restart(void) {
    bool asked = g_restart_asked;
    g_restart_asked = false;
    return asked;
}

void diri_os_updater_menu_restart(void) {
    g_restart_asked = true;
    diri_os_request_render();
}

// "Check for Updates…" in the app menu: the app opens Settings > About, which checks and says so.
static bool g_about_asked = false;

bool diri_os_updater_take_about(void) {
    bool asked = g_about_asked;
    g_about_asked = false;
    return asked;
}

void diri_os_updater_menu_check(void) {
    g_about_asked = true;
    diri_os_request_render();
}

void diri_os_announce(const char *text) {
    if (!text || !NSApp || ![[NSWorkspace sharedWorkspace] isVoiceOverEnabled]) return;
    NSString *s = [NSString stringWithUTF8String:text];
    if (s.length == 0) return;
    NSAccessibilityPostNotificationWithUserInfo(NSApp, NSAccessibilityAnnouncementRequestedNotification, @{
        NSAccessibilityAnnouncementKey : s,
        NSAccessibilityPriorityKey : @(NSAccessibilityPriorityMedium),
    });
}

int32_t diri_os_app_version(char *out_buf, int32_t cap) {
    @autoreleasepool {
        NSString *ver = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        return copy_nsstring_utf8(ver, DIRI_APP_VERSION_FALLBACK, out_buf, cap);
    }
}

int32_t diri_os_app_build(char *out_buf, int32_t cap) {
    @autoreleasepool {
        NSString *build = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"];
        return copy_nsstring_utf8(build, DIRI_APP_BUILD_FALLBACK, out_buf, cap);
    }
}

// Human-facing version label for non-release builds: `DiriBuildLabel` written by
// build.sh ("dev <commit>"), or "dev" for a raw binary with no bundle version.
// Release bundles (scripts/build_release_appcast.sh) have neither, so this returns 0.
int32_t diri_os_app_build_label(char *out_buf, int32_t cap) {
    @autoreleasepool {
        NSBundle *b = [NSBundle mainBundle];
        NSString *label = [b objectForInfoDictionaryKey:@"DiriBuildLabel"];
        if (label && [label isKindOfClass:[NSString class]] && label.length > 0) {
            return copy_nsstring_utf8(label, "", out_buf, cap);
        }
        NSString *ver = [b objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        if (!ver || ![ver isKindOfClass:[NSString class]] || ver.length == 0) {
            return copy_nsstring_utf8(nil, "dev", out_buf, cap);
        }
        if (out_buf && cap > 0) out_buf[0] = '\0';
        return 0;
    }
}

// Synchronous HTTPS appcast fetch via NSURLSession (call from a background thread
// via `diri_os_dispatch_async_bg` so the Metal UI loop stays 0ms-blocked!).
// Returns bytes written (>0) on success, or negative error code on failure:
//   -1 = invalid arguments or disallowed URL scheme
//   -2 = network error or timeout
//   -3 = non-2xx HTTP status
//   -4 = empty response body
int32_t diri_os_updater_fetch_appcast(const char *url, char *out_buf, int32_t cap) {
    if (!url || url[0] == '\0' || !out_buf || cap <= 1) return -1;
    out_buf[0] = '\0';

    @autoreleasepool {
        NSString *url_str = [NSString stringWithUTF8String:url];
        if (!url_str || url_str.length == 0) return -1;

        NSURL *ns_url = [NSURL URLWithString:url_str];
        if (!ns_url) return -1;

        NSString *scheme = [ns_url.scheme lowercaseString];
        NSString *host = [ns_url.host lowercaseString];
        bool allowed = [scheme isEqualToString:@"https"] ||
                       ([scheme isEqualToString:@"http"] &&
                        ([host isEqualToString:@"127.0.0.1"] || [host isEqualToString:@"localhost"]));
        if (!allowed) return -1;

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 10.0;
        cfg.timeoutIntervalForResource = 15.0;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        cfg.URLCache = nil;

        char ver_buf[64] = {0};
        diri_os_app_version(ver_buf, (int32_t)sizeof(ver_buf));
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:ns_url];
        req.HTTPMethod = @"GET";
        req.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        [req setValue:[NSString stringWithFormat:@"Diri/%s (macOS)", ver_buf] forHTTPHeaderField:@"User-Agent"];
        [req setValue:@"application/rss+xml, application/xml, text/xml;q=0.9" forHTTPHeaderField:@"Accept"];

        NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);

        __block NSData *resp_data = nil;
        __block NSInteger status_code = 0;
        __block NSError *resp_err = nil;

        NSURLSessionDataTask *task = [session dataTaskWithRequest:req
                                                completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            resp_err = error;
            if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
                status_code = ((NSHTTPURLResponse *)response).statusCode;
            }
            resp_data = data;
            dispatch_semaphore_signal(sem);
        }];
        [task resume];

        dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(16 * NSEC_PER_SEC));
        long timed_out = dispatch_semaphore_wait(sem, deadline);
        if (timed_out != 0) {
            [task cancel];
            [session invalidateAndCancel];
            return -2;
        }
        [session finishTasksAndInvalidate];

        if (resp_err != nil) return -2;
        if (status_code < 200 || status_code >= 300) return -3;
        if (!resp_data || resp_data.length == 0) return -4;

        size_t copy_len = (size_t)resp_data.length;
        if ((int32_t)copy_len >= cap) copy_len = (size_t)(cap - 1);
        memcpy(out_buf, resp_data.bytes, copy_len);
        out_buf[copy_len] = '\0';
        return (int32_t)copy_len;
    }
}
