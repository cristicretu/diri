// Test app for tests/record_e2e.py. An LSUIElement app whose window opens behind every other
// window: macOS cannot capture a window that is off every display. Quits by itself after 120 s.

#import <Cocoa/Cocoa.h>

@interface Panel : NSPanel
@end
@implementation Panel
- (BOOL)canBecomeKeyWindow { return YES; }
@end

@interface App : NSObject <NSApplicationDelegate>
@property (strong) NSMutableArray<Panel *> *windows;
@property (strong) NSView *box;
@end

@implementation App
- (Panel *)open:(NSString *)title {
    Panel *p = [[Panel alloc] initWithContentRect:NSMakeRect(300, 300, 800, 500)
                                        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskNonactivatingPanel
                                          backing:NSBackingStoreBuffered
                                            defer:NO];
    p.title = title;
    p.hidesOnDeactivate = NO;
    p.releasedWhenClosed = NO;
    p.backgroundColor = NSColor.whiteColor;
    [self.windows addObject:p];
    return p;
}
- (void)button:(NSString *)title x:(CGFloat)x action:(SEL)action in:(NSWindow *)w {
    NSButton *b = [NSButton buttonWithTitle:title target:self action:action];
    b.frame = NSMakeRect(x, 430, 120, 32);
    [w.contentView addSubview:b];
}
- (NSView *)block:(NSColor *)color frame:(NSRect)f in:(NSView *)v {
    NSView *b = [[NSView alloc] initWithFrame:f];
    b.wantsLayer = YES;
    b.layer.backgroundColor = color.CGColor;
    [v addSubview:b];
    return b;
}
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    (void)n;
    self.windows = [NSMutableArray array];
    Panel *w = [self open:@"Record One"];
    [self button:@"Animate" x:20 action:@selector(animate) in:w];
    [self button:@"Sheet" x:160 action:@selector(sheet) in:w];
    [self button:@"Replace" x:300 action:@selector(replace) in:w];
    self.box = [self block:NSColor.blueColor frame:NSMakeRect(0, 40, 80, 80) in:w.contentView];
    [w orderBack:nil];
    [NSTimer scheduledTimerWithTimeInterval:120 repeats:NO block:^(NSTimer *t) { (void)t; [NSApp terminate:nil]; }];
}
- (void)animate {
    NSDate *start = [NSDate date];
    [NSTimer scheduledTimerWithTimeInterval:1 / 60.0 repeats:YES block:^(NSTimer *t) {
        double s = -start.timeIntervalSinceNow;
        [self.box setFrameOrigin:NSMakePoint(fmod(s * 240, 720), 40)];
        if (s > 4) [t invalidate];
    }];
}
// A red sheet in the middle of the window.
- (void)sheet {
    Panel *s = [[Panel alloc] initWithContentRect:NSMakeRect(0, 0, 300, 160) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    [self block:NSColor.redColor frame:NSMakeRect(0, 0, 300, 160) in:s.contentView];
    [self.windows[0] beginSheet:s completionHandler:nil];
    [NSTimer scheduledTimerWithTimeInterval:1.5 repeats:NO block:^(NSTimer *t) { (void)t; [self.windows[0] endSheet:s]; [s orderOut:nil]; }];
}
// Closes the window and opens a green one, as apps do after a welcome screen.
- (void)replace {
    Panel *w = [self open:@"Record Two"];
    [self block:NSColor.greenColor frame:NSMakeRect(0, 0, 800, 400) in:w.contentView];
    [w orderBack:nil];
    [self.windows[0] close];
}
@end

int main(void) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        App *d = [App new];
        app.delegate = d;
        [app run];
    }
    return 0;
}
