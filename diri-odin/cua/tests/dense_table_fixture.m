// Dense-table + closed-menu AppKit fixture for diri-cua in-traversal AX query
// match budgeting (trycua/cua #9049) and closed-menu collapsing (#4892) tests.
//
// An LSUIElement app (no Dock icon, not in Cmd-Tab) whose non-activating panel sits
// far offscreen at (-20000, -20000) so nothing appears on the user's displays.
// Populates:
//   - Main menu bar with File / Edit / Tools / Help containing 80+ closed submenu items
//   - Closed NSPopUpButton with 40 hidden menu items
//   - 420 dense row buttons BEFORE the target footer button "Confirm Footer Action"
//     and status label "Status: Ready for Dispatch"
// Logs events to "<bundle path>.log" and auto-terminates after 60 s.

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

@interface DensePanel : NSPanel
@end
@implementation DensePanel
- (NSRect)constrainFrameRect:(NSRect)r toScreen:(NSScreen *)s { (void)s; return r; }
- (BOOL)canBecomeKeyWindow { return YES; }
@end

@interface DenseFixtureDelegate : NSObject <NSApplicationDelegate>
@property (strong) DensePanel *panel;
@end

@implementation DenseFixtureDelegate

- (void)noop:(id)sender { (void)sender; }

- (void)footerPressed:(id)sender {
    (void)sender;
    flog(@"footer_pressed");
}

- (void)buildMainMenu {
    NSMenu *bar = [[NSMenu alloc] initWithTitle:@"MainMenu"];

    // App menu
    NSMenuItem *appItem = [[NSMenuItem alloc] initWithTitle:@"DenseFixture" action:nil keyEquivalent:@""];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"DenseFixture"];
    [appMenu addItemWithTitle:@"About DenseFixture" action:@selector(noop:) keyEquivalent:@""];
    [appMenu addItemWithTitle:@"Quit DenseFixture" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = appMenu;
    [bar addItem:appItem];

    // File menu with 30 closed submenu items (including a deep target)
    NSMenuItem *fileItem = [[NSMenuItem alloc] initWithTitle:@"File" action:nil keyEquivalent:@""];
    NSMenu *fileMenu = [[NSMenu alloc] initWithTitle:@"File"];
    for (int i = 1; i <= 29; i++) {
        [fileMenu addItemWithTitle:[NSString stringWithFormat:@"File Action %02d", i]
                            action:@selector(noop:)
                     keyEquivalent:@""];
    }
    NSMenuItem *deepExport = [[NSMenuItem alloc] initWithTitle:@"Export Deep Submenu"
                                                        action:@selector(noop:)
                                                 keyEquivalent:@""];
    [fileMenu addItem:deepExport];
    fileItem.submenu = fileMenu;
    [bar addItem:fileItem];

    // Edit menu with 25 closed submenu items
    NSMenuItem *editItem = [[NSMenuItem alloc] initWithTitle:@"Edit" action:nil keyEquivalent:@""];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    for (int i = 1; i <= 25; i++) {
        [editMenu addItemWithTitle:[NSString stringWithFormat:@"Edit Action %02d", i]
                            action:@selector(noop:)
                     keyEquivalent:@""];
    }
    editItem.submenu = editMenu;
    [bar addItem:editItem];

    // Tools menu with 25 closed submenu items
    NSMenuItem *toolsItem = [[NSMenuItem alloc] initWithTitle:@"Tools" action:nil keyEquivalent:@""];
    NSMenu *toolsMenu = [[NSMenu alloc] initWithTitle:@"Tools"];
    for (int i = 1; i <= 25; i++) {
        [toolsMenu addItemWithTitle:[NSString stringWithFormat:@"Tool Action %02d", i]
                             action:@selector(noop:)
                      keyEquivalent:@""];
    }
    toolsItem.submenu = toolsMenu;
    [bar addItem:toolsItem];

    NSApp.mainMenu = bar;
}

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    (void)n;
    [self buildMainMenu];
    flog([NSString stringWithFormat:@"launched pid=%d active=%d", getpid(), NSApp.isActive]);

    self.panel = [[DensePanel alloc] initWithContentRect:NSMakeRect(-20000, -20000, 520, 720)
                                               styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskNonactivatingPanel
                                                 backing:NSBackingStoreBuffered
                                                   defer:NO];
    self.panel.title = @"Dense Table Fixture";
    self.panel.hidesOnDeactivate = NO;
    NSView *cv = self.panel.contentView;

    // 1. Closed popup menu with 40 hidden options at the top
    NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(16, 676, 220, 26) pullsDown:NO];
    popup.accessibilityIdentifier = @"scope_popup_menu";
    for (int i = 1; i <= 39; i++) {
        [popup addItemWithTitle:[NSString stringWithFormat:@"Scope Option %02d", i]];
    }
    [popup addItemWithTitle:@"Scope Hidden Target"];
    [cv addSubview:popup];

    // 2. 420 dense rows BEFORE the footer controls (exhausts the 256-node unfiltered cap)
    for (int i = 1; i <= 420; i++) {
        NSButton *rowBtn = [NSButton buttonWithTitle:[NSString stringWithFormat:@"Ledger Row %03d — Pending Audit", i]
                                              target:self
                                              action:@selector(noop:)];
        rowBtn.frame = NSMakeRect(16, 640 - (i % 24) * 22, 480, 20);
        rowBtn.accessibilityIdentifier = [NSString stringWithFormat:@"dense_row_%03d", i];
        [cv addSubview:rowBtn];
    }

    // 3. Target footer action button placed AFTER all 420 rows
    NSButton *footerBtn = [NSButton buttonWithTitle:@"Confirm Footer Action"
                                             target:self
                                             action:@selector(footerPressed:)];
    footerBtn.frame = NSMakeRect(16, 48, 220, 32);
    footerBtn.accessibilityIdentifier = @"footer_confirm_btn";
    [cv addSubview:footerBtn];

    // 4. Footer status label placed AFTER all 420 rows
    NSTextField *status = [NSTextField labelWithString:@"Status: Ready for Dispatch"];
    status.frame = NSMakeRect(250, 54, 240, 22);
    status.accessibilityIdentifier = @"footer_status_bar";
    [cv addSubview:status];

    [self.panel orderFrontRegardless];
    [self.panel setFrameOrigin:NSMakePoint(-20000, -20000)];
    flog([NSString stringWithFormat:@"window wid=%ld", (long)self.panel.windowNumber]);

    [NSTimer scheduledTimerWithTimeInterval:60 repeats:NO block:^(NSTimer *t) {
        (void)t;
        [NSApp terminate:nil];
    }];
}

- (void)applicationDidBecomeActive:(NSNotification *)n {
    (void)n;
    flog(@"ACTIVATED");
}

- (void)application:(NSApplication *)app openURLs:(NSArray<NSURL *> *)urls {
    (void)app;
    for (NSURL *u in urls) {
        flog([NSString stringWithFormat:@"opened %@ active=%d", u.path ?: u.absoluteString, NSApp.isActive]);
    }
}

@end

int main(void) {
    @autoreleasepool {
        g_log_path = [[[NSBundle mainBundle] bundlePath] stringByAppendingString:@".log"];
        NSApplication *app = [NSApplication sharedApplication];
        DenseFixtureDelegate *d = [DenseFixtureDelegate new];
        app.delegate = d;
        [app run];
    }
    return 0;
}
