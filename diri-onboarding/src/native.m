// Two things the shared platform layer (../diri-odin/src/platform_macos.m) does not offer and
// that this program must not add there: the system's Reduce Motion setting, and quitting.
#import <Cocoa/Cocoa.h>
#include <stdbool.h>

bool dob_reduce_motion(void) {
    return [[NSWorkspace sharedWorkspace] accessibilityDisplayShouldReduceMotion];
}

void dob_quit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSApp terminate:nil];
    });
}
