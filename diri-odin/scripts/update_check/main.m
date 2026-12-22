// The app's updater code (src/sparkle_bridge.m) and the real Sparkle in a bundle with no interface,
// for scripts/update_check_e2e.sh.
//   updcheck check [--now] [--no-auto] [--skip BUILD] [--twice] [--install]
//       asks for an update check and prints each state until one that lasts; --now asks before
//       Sparkle has settled in and while its own first check runs
//   updcheck wait SECONDS     lets Sparkle's own scheduled check run
//   updcheck windows SECONDS  only looks for windows
//   updcheck --handoff-caps   notes where it ran from in WARM_LOG and exits, as the app does
// Exit 3: a window appeared, in this process or Sparkle's helper.
#import <Cocoa/Cocoa.h>
#import "../../src/sparkle_bridge.h"

void diri_os_updater_init(void);
bool diri_os_updater_has_sparkle(void);

static const char *NAMES[] = {"idle", "checking", "up-to-date", "available", "check-failed", "downloading",
                              "installing", "ready", "on-quit", "install-failed", "move-app", "old-macos"};
static int g_draws = 0, g_last = -1;

static void say(void) {
    char v[64];
    int s = diri_os_updater_state(v, sizeof(v));
    if (s == g_last) return;
    g_last = s;
    printf("%s%s%s\n", NAMES[s], v[0] ? " " : "", v);
    fflush(stdout);
}
void diri_os_request_render(void) { g_draws++; say(); }
void diri_os_open_url(const char *url) { printf("open %s\n", url); }

static void look_for_windows(void) {
    if (NSApp.windows.count > 0) {
        printf("WINDOW %s\n", NSApp.windows.firstObject.className.UTF8String);
        exit(3);
    }
    NSString *me = NSBundle.mainBundle.infoDictionary[@"CFBundleName"];
    NSArray *all = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID));
    for (NSDictionary *w in all) {
        NSString *owner = w[(id)kCGWindowOwnerName];
        if ([w[(id)kCGWindowOwnerPID] intValue] == getpid() || [owner isEqualToString:me] || [owner isEqualToString:@"Updater"]) {
            printf("WINDOW of %s\n", owner.UTF8String);
            exit(3);
        }
    }
}

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "--handoff-caps") == 0) {
        FILE *f = fopen(WARM_LOG, "a");
        if (f) fprintf(f, "%s\n", argv[0]), fclose(f);
        printf("diri-handoff 1 test\n");
        return 0;
    }
    @autoreleasepool {
        NSString *mode = argc > 1 ? @(argv[1]) : @"";
        NSArray *args = NSProcessInfo.processInfo.arguments;
        double secs = argc > 2 ? atof(argv[2]) : 0;
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        [NSTimer scheduledTimerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *t) { (void)t; look_for_windows(); }];
        if ([mode isEqualToString:@"windows"]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(secs * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ exit(0); });
            [NSApp run];
        }

        bool check = [mode isEqualToString:@"check"], now = [args containsObject:@"--now"];
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        // Without a last check, Sparkle runs its own at once.
        if (check && !now) [d setObject:NSDate.date forKey:@"SULastCheckTime"];
        else [d removeObjectForKey:@"SULastCheckTime"];
        if ([args containsObject:@"--no-auto"]) [d setBool:NO forKey:@"SUAutomaticallyUpdate"];
        else [d removeObjectForKey:@"SUAutomaticallyUpdate"];
        NSUInteger skip = [args indexOfObject:@"--skip"];
        if (skip != NSNotFound) [d setObject:args[skip + 1] forKey:@"SUSkippedVersion"];
        else [d removeObjectForKey:@"SUSkippedVersion"];

        diri_os_updater_init();
        if (!diri_os_updater_has_sparkle()) {
            printf("no sparkle\n");
            return 1;
        }
        say();
        if (!check) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(secs * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                printf("draws %d\n", g_draws);
                exit(0);
            });
            [NSApp run];
        }
        __block int left = [args containsObject:@"--twice"] ? 1 : 0;
        __block bool install = [args containsObject:@"--install"], asked = false;
        __block double since = 0;
        void (^ask)(void) = ^{
            diri_os_updater_check_for_updates();
            diri_os_updater_check_for_updates(); // the impatient second click
            asked = true;
        };
        if (now) ask();
        else dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ask);
        double began = CFAbsoluteTimeGetCurrent();
        [NSTimer scheduledTimerWithTimeInterval:0.02 repeats:YES block:^(NSTimer *t) {
            (void)t;
            double at = CFAbsoluteTimeGetCurrent();
            if (at - began > 60) {
                printf("stuck\n");
                exit(4);
            }
            int s = diri_os_updater_state(NULL, 0);
            bool rests = asked && s != DIRI_UPDATE_CHECKING && s != DIRI_UPDATE_DOWNLOADING && s != DIRI_UPDATE_INSTALLING;
            if (!rests) since = at;
            if (at - since < 1.5) return; // and stays there
            if (install && s == DIRI_UPDATE_AVAILABLE) {
                install = false;
                diri_os_updater_install_available();
            } else if (left-- > 0) {
                ask();
            } else {
                printf("draws %d\n", g_draws);
                exit(0); // a quit: what is staged installs now
            }
        }];
        [NSApp run];
    }
    return 0;
}
