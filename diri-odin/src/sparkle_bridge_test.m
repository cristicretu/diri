// The update driver against a made-up Sparkle: every reply block is called exactly once, and every
// check ends in a state the app can show. Called from update_row_tests.odin; nothing else refers to
// it, so it isn't in the app. The real framework: scripts/update_check_e2e.sh.
#import "sparkle_bridge.h"

@interface DiriFakeUpdater : NSObject
@property(nonatomic) BOOL sessionInProgress;
@property(nonatomic) int loud, quiet; // checks started
@property(nonatomic) BOOL refuses;
@property(nonatomic) BOOL automaticallyChecksForUpdates;
@end
@implementation DiriFakeUpdater
- (BOOL)startUpdater:(NSError **)error {
    if (self.refuses && error) *error = [NSError errorWithDomain:@"t" code:4 userInfo:nil];
    return !self.refuses;
}
- (void)checkForUpdates { self.loud++; self.sessionInProgress = YES; }
- (void)checkForUpdatesInBackground { self.quiet++; self.sessionInProgress = YES; }
@end

@interface DiriFakeItem : NSObject
@property(nonatomic) NSString *displayVersionString;
@property(nonatomic, getter=isInformationOnlyUpdate) BOOL page;
@property(nonatomic, getter=isMajorUpgrade) BOOL major;
@property(nonatomic) NSURL *infoURL;
@end
@implementation DiriFakeItem
@end

@interface DiriFakeState : NSObject
@property(nonatomic) NSInteger stage;
@property(nonatomic) BOOL userInitiated;
@end
@implementation DiriFakeState
@end

// As Sparkle calls them.
@interface DiriUpdateDriver (Sparkle)
- (void)showUpdatePermissionRequest:(id)request reply:(void (^)(id))reply;
- (void)showUserInitiatedUpdateCheckWithCancellation:(void (^)(void))cancellation;
- (void)showUpdateFoundWithAppcastItem:(id)item state:(id)state reply:(void (^)(NSInteger))reply;
- (void)showUpdateReleaseNotesWithDownloadData:(id)data;
- (void)showUpdateReleaseNotesFailedToDownloadWithError:(NSError *)error;
- (void)showUpdateNotFoundWithError:(NSError *)error acknowledgement:(void (^)(void))acknowledgement;
- (void)showUpdaterError:(NSError *)error acknowledgement:(void (^)(void))acknowledgement;
- (void)showDownloadInitiatedWithCancellation:(void (^)(void))cancellation;
- (void)showDownloadDidReceiveExpectedContentLength:(uint64_t)length;
- (void)showDownloadDidReceiveDataOfLength:(uint64_t)length;
- (void)showDownloadDidStartExtractingUpdate;
- (void)showExtractionReceivedProgress:(double)progress;
- (void)showReadyToInstallAndRelaunch:(void (^)(NSInteger))reply;
- (void)showInstallingUpdateWithApplicationTerminated:(BOOL)terminated retryTerminatingApplication:(void (^)(void))retry;
- (void)showUpdateInstalledAndRelaunched:(BOOL)relaunched acknowledgement:(void (^)(void))acknowledgement;
- (void)dismissUpdateInstallation;
- (void)showUpdateInFocus;
@end
@interface DiriSparkleDelegate (Sparkle)
- (void)updater:(id)updater willDownloadUpdate:(id)item withRequest:(id)request;
- (void)updaterDidNotFindUpdate:(id)updater error:(NSError *)error;
- (void)updater:(id)updater didAbortWithError:(NSError *)error;
- (void)updater:(id)updater didFinishUpdateCycleForUpdateCheck:(NSInteger)check error:(NSError *)error;
- (BOOL)updater:(id)updater willInstallUpdateOnQuit:(id)item immediateInstallationBlock:(void (^)(void))block;
@end

static DiriFakeUpdater *u;
static DiriUpdateDriver *d;
static DiriSparkleDelegate *g;
static DiriFakeItem *item;
static NSMutableString *bad;

enum { INSTALL = 1, DISMISS = 2 };
enum { LOUD = 0, QUIET = 1 };

static void expect(int line, const char *what, long got, long want) {
    if (got != want) [bad appendFormat:@"line %d: %s is %ld, want %ld\n", line, what, got, want];
}
#define EXPECT(got, want) expect(__LINE__, #got, (long)(got), (long)(want))
#define STATE(want) EXPECT(diri_os_updater_state(NULL, 0), want)

static void fresh(void) {
    u = [DiriFakeUpdater new];
    d = [DiriUpdateDriver new];
    g = [DiriSparkleDelegate new];
    item = [DiriFakeItem new];
    item.displayVersionString = @"2.1.0";
    diri_updater_adopt(u, g, d);
}

static NSError *err(NSInteger code, NSDictionary *info) {
    return [NSError errorWithDomain:@"SUSparkleErrorDomain" code:code userInfo:info];
}

// Returns the one answer, or -1 - times when it wasn't given once.
static long found(NSInteger stage, BOOL by_person) {
    DiriFakeState *s = [DiriFakeState new];
    s.stage = stage;
    s.userInitiated = by_person;
    __block int times = 0;
    __block long said = 0;
    [d showUpdateFoundWithAppcastItem:item state:s reply:^(NSInteger c) { times++; said = c; }];
    return times == 1 ? said : -1 - times;
}
static int not_found(NSDictionary *info) {
    __block int times = 0;
    [d showUpdateNotFoundWithError:err(1001, info) acknowledgement:^{ times++; }];
    return times;
}
static int failed(NSInteger code) {
    __block int times = 0;
    [d showUpdaterError:err(code, nil) acknowledgement:^{ times++; }];
    return times;
}
static long ready(void) {
    __block int times = 0;
    __block long said = 0;
    [d showReadyToInstallAndRelaunch:^(NSInteger c) { times++; said = c; }];
    return times == 1 ? said : -1 - times;
}
static void end(NSInteger check, NSError *e) { // Sparkle's order
    u.sessionInProgress = NO;
    if (e) [g updater:u didAbortWithError:e];
    [g updater:u didFinishUpdateCycleForUpdateCheck:check error:e];
}

static void checks(void) {
    // Up to date. A second press during the check starts nothing.
    fresh();
    STATE(DIRI_UPDATE_IDLE);
    diri_os_updater_check_for_updates();
    STATE(DIRI_UPDATE_CHECKING);
    [d showUserInitiatedUpdateCheckWithCancellation:^{}];
    diri_os_updater_check_for_updates();
    diri_os_updater_check_for_updates();
    EXPECT(u.loud, 1);
    EXPECT(not_found(nil), 1);
    STATE(DIRI_UPDATE_UP_TO_DATE);
    [d dismissUpdateInstallation];
    end(LOUD, err(1001, nil));
    STATE(DIRI_UPDATE_UP_TO_DATE);
    EXPECT(u.loud + u.quiet, 1);

    // And again: the next check works.
    diri_os_updater_check_for_updates();
    EXPECT(u.loud, 2);
    EXPECT(failed(2001), 1);
    STATE(DIRI_UPDATE_CHECK_FAILED);
    end(LOUD, err(2001, nil));
    STATE(DIRI_UPDATE_CHECK_FAILED);

    // This macOS is too old for the newest version.
    diri_os_updater_check_for_updates();
    EXPECT(not_found(@{@"SUNoUpdateFoundReason" : @3, @"SULatestAppcastItemFound" : item}), 1);
    STATE(DIRI_UPDATE_OLD_MACOS);
    end(LOUD, err(1001, nil));

    // Opened from a disk image.
    diri_os_updater_check_for_updates();
    EXPECT(failed(1003), 1);
    STATE(DIRI_UPDATE_MOVE_APP);
    end(LOUD, err(1003, nil));

    // Sparkle ends a check without a word.
    diri_os_updater_check_for_updates();
    end(LOUD, nil);
    STATE(DIRI_UPDATE_IDLE);
    EXPECT(u.loud, 5);

    // Sparkle can't start at all.
    fresh();
    u.refuses = YES;
    diri_os_updater_check_for_updates();
    STATE(DIRI_UPDATE_CHECK_FAILED);
    EXPECT(u.loud, 0);
}

static void stages(void) {
    // Found: told "not now", then the quiet updater downloads and stages it.
    fresh();
    diri_os_updater_check_for_updates();
    EXPECT(found(0, YES), DISMISS);
    STATE(DIRI_UPDATE_DOWNLOADING);
    end(LOUD, nil);
    EXPECT(u.quiet, 1);
    [g updater:u willDownloadUpdate:item withRequest:nil];
    diri_os_updater_check_for_updates();
    STATE(DIRI_UPDATE_DOWNLOADING);
    EXPECT(u.loud + u.quiet, 2);
    __block int installs = 0;
    EXPECT([g updater:u willInstallUpdateOnQuit:item immediateInstallationBlock:^{ installs++; }], YES);
    STATE(DIRI_UPDATE_READY);
    EXPECT(diri_os_updater_staged(NULL, 0), 1);
    EXPECT(installs, 0);
    diri_os_updater_check_for_updates(); // already here
    STATE(DIRI_UPDATE_READY);
    EXPECT(u.loud + u.quiet, 2);

    // The download fails.
    fresh();
    diri_os_updater_check_for_updates();
    (void)found(0, YES);
    end(LOUD, nil);
    [g updater:u willDownloadUpdate:item withRequest:nil];
    end(QUIET, err(2001, nil));
    STATE(DIRI_UPDATE_INSTALL_FAILED);
    EXPECT(u.loud + u.quiet, 2);

    // Taken off the feed between the two.
    fresh();
    diri_os_updater_check_for_updates();
    (void)found(0, YES);
    end(LOUD, nil);
    [g updaterDidNotFindUpdate:u error:err(1001, nil)];
    end(QUIET, err(1001, nil));
    STATE(DIRI_UPDATE_UP_TO_DATE);
    EXPECT(u.loud + u.quiet, 2);
}

static void scheduled(void) {
    // Sparkle's own check fails or finds nothing: not a word.
    fresh();
    u.sessionInProgress = YES;
    [g updaterDidNotFindUpdate:u error:err(1001, nil)];
    end(QUIET, err(1001, nil));
    STATE(DIRI_UPDATE_IDLE);
    u.sessionInProgress = YES;
    end(QUIET, err(1002, nil));
    STATE(DIRI_UPDATE_IDLE);
    u.sessionInProgress = YES;
    [g updater:u willDownloadUpdate:item withRequest:nil];
    end(QUIET, err(2001, nil));
    STATE(DIRI_UPDATE_IDLE);
    EXPECT(u.loud + u.quiet, 0);

    // Somebody asks while it runs: their own check follows it, and has the last word.
    u.sessionInProgress = YES;
    diri_os_updater_check_for_updates();
    STATE(DIRI_UPDATE_CHECKING);
    EXPECT(u.loud, 0);
    end(QUIET, err(1002, nil));
    STATE(DIRI_UPDATE_CHECKING);
    EXPECT(u.loud, 1);
    EXPECT(failed(1002), 1);
    STATE(DIRI_UPDATE_CHECK_FAILED);
    end(LOUD, err(1002, nil));
    EXPECT(u.loud + u.quiet, 1);

    // Background downloads are off: it waits for Install, then goes the usual way.
    fresh();
    u.sessionInProgress = YES;
    EXPECT(found(0, NO), DISMISS);
    STATE(DIRI_UPDATE_AVAILABLE);
    end(QUIET, nil);
    EXPECT(u.loud + u.quiet, 0);
    diri_os_updater_install_available();
    EXPECT(u.loud, 1);
    EXPECT(found(0, YES), DISMISS);
    end(LOUD, nil);
    EXPECT(u.quiet, 1);
    (void)[g updater:u willInstallUpdateOnQuit:item immediateInstallationBlock:^{}];
    STATE(DIRI_UPDATE_READY);
}

static void password(void) {
    // Diri's folder needs a password. Downloaded quietly, then nothing until Install.
    fresh();
    u.sessionInProgress = YES;
    [g updater:u willDownloadUpdate:item withRequest:nil];
    EXPECT(found(1, NO), DISMISS);
    STATE(DIRI_UPDATE_AVAILABLE);
    end(QUIET, nil);
    diri_os_updater_install_available();
    EXPECT(u.loud, 1);
    EXPECT(found(1, YES), INSTALL);
    STATE(DIRI_UPDATE_INSTALLING);
    [d showDownloadDidStartExtractingUpdate]; // turned down
    end(LOUD, err(4007, nil));
    STATE(DIRI_UPDATE_AVAILABLE);
    diri_os_updater_install_available();
    EXPECT(found(1, YES), INSTALL);
    [d showDownloadDidStartExtractingUpdate];
    [d showExtractionReceivedProgress:0.5];
    EXPECT(ready(), DISMISS); // never "install now": that one can show Sparkle's progress window
    STATE(DIRI_UPDATE_ON_QUIT);
    end(LOUD, nil);
    STATE(DIRI_UPDATE_ON_QUIT);
    diri_os_updater_check_for_updates();
    EXPECT(u.loud + u.quiet, 2);
    u.sessionInProgress = YES; // hours later, Sparkle finds its installer waiting
    EXPECT(found(2, NO), DISMISS);
    end(QUIET, nil);
    STATE(DIRI_UPDATE_ON_QUIT);

    // A bad signature after Install.
    fresh();
    (void)found(1, NO);
    diri_os_updater_install_available();
    (void)found(1, YES);
    EXPECT(failed(4005), 1);
    STATE(DIRI_UPDATE_INSTALL_FAILED);

    // Only a web page: nothing is downloaded or installed.
    fresh();
    item.page = YES;
    diri_os_updater_check_for_updates();
    EXPECT(found(0, YES), DISMISS);
    STATE(DIRI_UPDATE_AVAILABLE);
    end(LOUD, nil);
    EXPECT(u.quiet, 0);

    // A major version asks first.
    fresh();
    item.major = YES;
    diri_os_updater_check_for_updates();
    EXPECT(found(0, YES), DISMISS);
    end(LOUD, nil);
    EXPECT(u.quiet, 0);
    diri_os_updater_install_available();
    EXPECT(found(0, YES), INSTALL);
    EXPECT(ready(), DISMISS);
    STATE(DIRI_UPDATE_ON_QUIT);
}

// The app was replaced while it ran: say so instead of downloading what can't be installed.
extern bool diri_updater_fake_replaced;
static void replaced(void) {
    fresh();
    diri_updater_fake_replaced = true;
    diri_os_updater_check_for_updates();
    diri_updater_fake_replaced = false;
    STATE(DIRI_UPDATE_REOPEN);
    EXPECT(u.loud, 0);
    diri_os_updater_check_for_updates();
    STATE(DIRI_UPDATE_CHECKING);
}

static void the_rest(void) {
    fresh();
    __block int permission = 0, retries = 0, ends = 0, stops = 0;
    [d showUpdatePermissionRequest:nil reply:^(id r) { (void)r; permission++; }];
    EXPECT(permission, 1);
    [d showUserInitiatedUpdateCheckWithCancellation:^{ stops++; }];
    [d showDownloadInitiatedWithCancellation:^{ stops++; }];
    [d showDownloadDidReceiveExpectedContentLength:10];
    [d showDownloadDidReceiveDataOfLength:10];
    [d showUpdateReleaseNotesWithDownloadData:nil];
    [d showUpdateReleaseNotesFailedToDownloadWithError:err(1007, nil)];
    [d showInstallingUpdateWithApplicationTerminated:NO retryTerminatingApplication:^{ retries++; }];
    [d showUpdateInstalledAndRelaunched:YES acknowledgement:^{ ends++; }];
    [d showUpdateInFocus];
    [d dismissUpdateInstallation];
    EXPECT(ends, 1);
    EXPECT(retries, 0);
    EXPECT(stops, 0); // cancelling is the person's call, and nothing offers it
}

// "" when all is well. Leaves no updater behind.
int32_t diri_updater_selftest(int32_t part, char *out, int32_t cap) {
    @autoreleasepool {
        bad = [NSMutableString string];
        void (*parts[])(void) = {checks, stages, scheduled, password, replaced, the_rest};
        int32_t n = (int32_t)(sizeof(parts) / sizeof(parts[0]));
        if (part < n) parts[part]();
        diri_updater_adopt(nil, nil, nil);
        u = nil;
        strlcpy(out, bad.UTF8String, (size_t)cap);
        return n;
    }
}

// Puts a made-up updater in place for the row's tests, then makes it say something.
void diri_updater_fake(int32_t state, const char *version) {
    fresh();
    item.displayVersionString = @(version);
    switch (state) {
    case DIRI_UPDATE_CHECKING: diri_os_updater_check_for_updates(); break;
    case DIRI_UPDATE_UP_TO_DATE: (void)not_found(nil); break;
    case DIRI_UPDATE_AVAILABLE: (void)found(1, NO); break;
    case DIRI_UPDATE_CHECK_FAILED: (void)failed(1002); break;
    case DIRI_UPDATE_DOWNLOADING: [g updater:u willDownloadUpdate:item withRequest:nil]; break;
    case DIRI_UPDATE_INSTALLING:
        (void)found(1, NO);
        diri_os_updater_install_available();
        (void)found(1, YES);
        break;
    case DIRI_UPDATE_READY: (void)[g updater:u willInstallUpdateOnQuit:item immediateInstallationBlock:^{}]; break;
    case DIRI_UPDATE_ON_QUIT: (void)found(2, NO); break;
    case DIRI_UPDATE_INSTALL_FAILED:
        [g updater:u willDownloadUpdate:item withRequest:nil];
        (void)failed(2001);
        break;
    case DIRI_UPDATE_MOVE_APP: (void)failed(1003); break;
    case DIRI_UPDATE_REOPEN:
        diri_updater_fake_replaced = true;
        diri_os_updater_check_for_updates();
        diri_updater_fake_replaced = false;
        break;
    case DIRI_UPDATE_OLD_MACOS: (void)not_found(@{@"SUNoUpdateFoundReason" : @3, @"SULatestAppcastItemFound" : item}); break;
    }
}
void diri_updater_fake_end(void) {
    diri_updater_adopt(nil, nil, nil);
    u = nil;
}
void diri_updater_fake_auto(bool on) { u.automaticallyChecksForUpdates = on; }
void diri_updater_fake_busy(bool busy) { u.sessionInProgress = busy; }
// Checks started so far: the person's, the quiet ones.
void diri_updater_fake_checks(int32_t *loud, int32_t *quiet) {
    *loud = u.loud;
    *quiet = u.quiet;
}
