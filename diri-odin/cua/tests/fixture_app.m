// Test fixture for diri-cua's background tests (src/background_tests.odin compiles it).
//
// An LSUIElement app (no Dock icon, not in Cmd-Tab) whose only window sits far offscreen, so
// nothing appears on the person's displays. Its window is a non-activating panel: the fixture
// itself never asks to come forward, so any activation it logs came from the tool under test.
// It appends one line per event to "<bundle path>.log" and quits after 60 s on its own.

#import <Cocoa/Cocoa.h>

static NSString *g_log_path;

static void flog(NSString *line) {
    NSString *l = [line stringByAppendingString:@"\n"];
    NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:g_log_path];
    if (!h) {
        [l writeToFile:g_log_path atomically:NO encoding:NSUTF8StringEncoding error:nil];
        return;
    }
    [h seekToEndOfFile];
    [h writeData:[l dataUsingEncoding:NSUTF8StringEncoding]];
    [h closeFile];
}

@interface FixPanel : NSPanel
@end
@implementation FixPanel
// Stay offscreen: AppKit would otherwise pull a window back onto a display when ordering it in.
- (NSRect)constrainFrameRect:(NSRect)r toScreen:(NSScreen *)s { (void)s; return r; }
- (BOOL)canBecomeKeyWindow { return YES; }
- (void)sendEvent:(NSEvent *)e {
    switch (e.type) {
    case NSEventTypeLeftMouseDown: flog(@"mouse"); break;
    case NSEventTypeKeyDown: flog([NSString stringWithFormat:@"key %@", e.characters ?: @""]); break;
    case NSEventTypeScrollWheel: flog(@"scroll"); break;
    default: break;
    }
    [super sendEvent:e];
}
@end

@interface Fix : NSObject <NSApplicationDelegate>
@property (strong) FixPanel *panel;
@end
@implementation Fix
- (void)pressed:(id)sender { (void)sender; flog(@"pressed"); }
- (void)exported:(id)sender { (void)sender; flog(@"exported"); }
- (void)deepCmd:(id)sender { (void)sender; flog(@"deep"); }
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    (void)n;
    flog([NSString stringWithFormat:@"launched pid=%d active=%d", getpid(), NSApp.isActive]);

    // Build an accessible main menu bar only for the closed-menu fixture test so existing
    // non-activating panel tests keep an identical menu-less LSUIElement app configuration.
    if ([[[NSBundle mainBundle] bundleIdentifier] containsString:@".menu."]) {
        NSMenu *bar = [[NSMenu alloc] initWithTitle:@"MainMenu"];
        NSMenuItem *appItem = [[NSMenuItem alloc] initWithTitle:@"CuaFixture" action:nil keyEquivalent:@""];
        appItem.submenu = [[NSMenu alloc] initWithTitle:@"CuaFixture"];
        [bar addItem:appItem];

        NSMenuItem *fileItem = [[NSMenuItem alloc] initWithTitle:@"File" action:nil keyEquivalent:@""];
        NSMenu *fileMenu = [[NSMenu alloc] initWithTitle:@"File"];
        fileMenu.autoenablesItems = NO;
        NSMenuItem *expItem = [[NSMenuItem alloc] initWithTitle:@"Export as PDF..." action:@selector(exported:) keyEquivalent:@"e"];
        expItem.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
        expItem.target = self;
        [fileMenu addItem:expItem];

        NSMenuItem *disItem = [[NSMenuItem alloc] initWithTitle:@"Disabled Action" action:@selector(exported:) keyEquivalent:@""];
        disItem.target = self;
        disItem.enabled = NO;
        [fileMenu addItem:disItem];

        NSMenuItem *moreItem = [[NSMenuItem alloc] initWithTitle:@"More" action:nil keyEquivalent:@""];
        NSMenu *moreMenu = [[NSMenu alloc] initWithTitle:@"More"];
        moreMenu.autoenablesItems = NO;
        NSMenuItem *deepItem = [[NSMenuItem alloc] initWithTitle:@"Deep Command" action:@selector(deepCmd:) keyEquivalent:@""];
        deepItem.target = self;
        [moreMenu addItem:deepItem];
        moreItem.submenu = moreMenu;
        [fileMenu addItem:moreItem];

        fileItem.submenu = fileMenu;
        [bar addItem:fileItem];
        NSApp.mainMenu = bar;
    }
    self.panel = [[FixPanel alloc] initWithContentRect:NSMakeRect(-20000, -20000, 420, 300)
                                             styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                               backing:NSBackingStoreBuffered
                                                 defer:NO];
    self.panel.title = @"cua fixture";
    self.panel.hidesOnDeactivate = NO;
    NSButton *b = [NSButton buttonWithTitle:@"Press me" target:self action:@selector(pressed:)];
    b.frame = NSMakeRect(20, 200, 140, 32);
    [self.panel.contentView addSubview:b];
    NSTextField *f = [NSTextField textFieldWithString:@""];
    f.placeholderString = @"Name";
    f.frame = NSMakeRect(20, 150, 240, 24);
    [self.panel.contentView addSubview:f];
    [self.panel orderFrontRegardless];
    [self.panel setFrameOrigin:NSMakePoint(-20000, -20000)];
    flog(@"window");
    [NSTimer scheduledTimerWithTimeInterval:60 repeats:NO block:^(NSTimer *t) { (void)t; [NSApp terminate:nil]; }];
}
- (void)applicationDidBecomeActive:(NSNotification *)n { (void)n; flog(@"ACTIVATED"); }
- (void)application:(NSApplication *)app openURLs:(NSArray<NSURL *> *)urls {
    (void)app;
    for (NSURL *u in urls) flog([NSString stringWithFormat:@"opened %@ active=%d", u.path ?: u.absoluteString, NSApp.isActive]);
}
@end

int main(void) {
    @autoreleasepool {
        g_log_path = [[[NSBundle mainBundle] bundlePath] stringByAppendingString:@".log"];
        NSApplication *app = [NSApplication sharedApplication];
        Fix *d = [Fix new];
        app.delegate = d;
        [app run];
    }
    return 0;
}
