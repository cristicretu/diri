// "Diri Update Dev" only (scripts/update_note_dev_app.sh): a menu item that brings the note back,
// and a real quit and reopen standing in for Sparkle's.
#import <Cocoa/Cocoa.h>
#include <stdlib.h>
#include <string.h>

void diri_os_request_render(void);

static bool g_replay;

@interface DiriUpdateDevMenu : NSObject
@end
@implementation DiriUpdateDevMenu
- (void)replay:(id)sender {
    (void)sender;
    g_replay = true;
    diri_os_request_render();
}
@end

bool diri_update_dev_take_replay(void) {
    static DiriUpdateDevMenu *target;
    NSMenu *menu = NSApp.mainMenu.itemArray.firstObject.submenu;
    if (!target && menu) {
        target = [DiriUpdateDevMenu new];
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:@"Pretend an Update Is Ready"
                                                    action:@selector(replay:)
                                             keyEquivalent:@"u"];
        it.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
        it.target = target;
        [menu insertItem:it atIndex:1];
    }
    bool r = g_replay;
    g_replay = false;
    return r;
}

void diri_update_dev_relaunch(void) {
    NSString *bundle = NSBundle.mainBundle.bundlePath;
    NSString *exe = NSBundle.mainBundle.executablePath;
    const char *off = getenv("DIRI_OFFSCREEN");
    bool offscreen = off && strcmp(off, "1") == 0;
    NSTask *t = [NSTask new];
    t.launchPath = @"/bin/sh";
    // Offscreen tests run the binary itself: `open` would drop DIRI_OFFSCREEN and show a window.
    t.arguments = @[ @"-c", offscreen ? @"while kill -0 $0 2>/dev/null; do sleep 0.1; done; exec \"$2\""
                                      : @"while kill -0 $0 2>/dev/null; do sleep 0.1; done; exec /usr/bin/open \"$1\"",
                     [NSString stringWithFormat:@"%d", getpid()], bundle, exe ];
    [t launch];
    dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
}
