// Mail-shaped AppKit fixture for the desktop benches and tests: a sidebar, a message list with
// thousands of rows, a deep message pane, a toolbar, a full menu bar, controls that answer
// slowly and controls whose effect shows late.
//
// Its non-activating panel sits at (-20000, -20000), so nothing appears on the person's displays.
// By default the app may not be activated at all (activation policy "prohibited") and its window
// refuses to become key, so it cannot take the keyboard. Logs events to "<bundle path>.log" and
// quits after FIX_LIFE_S (default 60).
//
//   FIX_ROWS      message list rows (default 5000)
//   FIX_SLOW_US   main-thread time each attribute of a "slow" control costs (default 0)
//   FIX_LATE_MS   how long after a press "Late update" shows its effect (default 150)
//   FIX_CAPTURE=1 make the window capturable. macOS does not render a window that is on no
//                 display, so this one sits under the wallpaper with one pixel on the rightmost
//                 screen: still nothing to see.
//   FIX_KEY=1     let the window become key, for benches that send it input. Those move keyboard
//                 focus while they run: ask the person at the Mac first.

#import <Cocoa/Cocoa.h>

static NSString *g_log_path;
static NSFileHandle *g_log;
static useconds_t g_slow_us;
static int g_late_ms;

static void flog(NSString *line) {
    if (!g_log) {
        [@"" writeToFile:g_log_path atomically:NO encoding:NSUTF8StringEncoding error:nil];
        g_log = [NSFileHandle fileHandleForWritingAtPath:g_log_path];
    }
    [g_log writeData:[[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding]];
}

static int env_int(const char *name, int def) {
    const char *v = getenv(name);
    return (v && v[0]) ? atoi(v) : def;
}

@interface MailPanel : NSPanel
@end
@implementation MailPanel
- (NSRect)constrainFrameRect:(NSRect)r toScreen:(NSScreen *)s { (void)s; return r; }
- (BOOL)canBecomeKeyWindow { return env_int("FIX_KEY", 0) != 0; }
- (BOOL)canBecomeMainWindow { return NO; }
- (void)becomeKeyWindow { flog(@"KEY"); [super becomeKeyWindow]; }
- (void)sendEvent:(NSEvent *)e {
    switch (e.type) {
    case NSEventTypeLeftMouseDown: flog(@"mouse"); break;
    case NSEventTypeKeyDown: flog([NSString stringWithFormat:@"key:%u:%@", e.keyCode, e.characters ?: @""]); break;
    default: break;
    }
    [super sendEvent:e];
}
@end

// A control backed by something slow (a database, a web process): each question costs time.
@interface SlowButton : NSButton
@end
@implementation SlowButton
- (NSString *)accessibilityLabel { if (g_slow_us) usleep(g_slow_us); return self.title; }
- (NSString *)accessibilityHelp { if (g_slow_us) usleep(g_slow_us); return nil; }
@end

@interface MailFixture : NSObject <NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate,
                                   NSOutlineViewDataSource, NSOutlineViewDelegate, NSToolbarDelegate>
@property (strong) MailPanel *panel;
@property (strong) NSTextField *status;
@property (strong) NSTextField *reply;
@property (assign) int rows;
@property (assign) int presses;
@end

@implementation MailFixture

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tv { (void)tv; return self.rows; }
- (NSView *)tableView:(NSTableView *)tv viewForTableColumn:(NSTableColumn *)col row:(NSInteger)row {
    (void)tv; (void)col;
    NSTableCellView *cell = [[NSTableCellView alloc] initWithFrame:NSMakeRect(0, 0, 320, 56)];
    NSArray<NSString *> *lines = @[
        [NSString stringWithFormat:@"Sender %05ld", (long)row],
        [NSString stringWithFormat:@"Invoice %05ld for December", (long)row],
        @"Hello, please find the invoice attached. Payment is due in 30 days.",
        @"21:4",
    ];
    for (NSUInteger i = 0; i < lines.count; i++) {
        NSTextField *t = [NSTextField labelWithString:lines[i]];
        t.frame = i == 3 ? NSMakeRect(260, 38, 50, 16) : NSMakeRect(8, 38 - (CGFloat)i * 17, 240, 16);
        [cell addSubview:t];
    }
    return cell;
}
- (void)tableViewSelectionDidChange:(NSNotification *)n {
    flog([NSString stringWithFormat:@"selected:%ld", (long)[(NSTableView *)n.object selectedRow]]);
}

- (NSInteger)outlineView:(NSOutlineView *)ov numberOfChildrenOfItem:(id)item { (void)ov; return item ? 0 : 40; }
- (id)outlineView:(NSOutlineView *)ov child:(NSInteger)i ofItem:(id)item {
    (void)ov; (void)item;
    return [NSString stringWithFormat:@"Mailbox %02ld", (long)i];
}
- (BOOL)outlineView:(NSOutlineView *)ov isItemExpandable:(id)item { (void)ov; (void)item; return NO; }
- (NSView *)outlineView:(NSOutlineView *)ov viewForTableColumn:(NSTableColumn *)c item:(id)item {
    (void)ov; (void)c;
    NSTableCellView *cell = [[NSTableCellView alloc] initWithFrame:NSMakeRect(0, 0, 160, 22)];
    NSTextField *t = [NSTextField labelWithString:item];
    t.frame = NSMakeRect(4, 2, 140, 18);
    [cell addSubview:t];
    cell.textField = t;
    return cell;
}

- (NSArray *)toolbarAllowedItemIdentifiers:(NSToolbar *)t { (void)t; return @[ @"Compose", @"Archive", @"Delete", @"Reply", @"Forward", @"Flag" ]; }
- (NSArray *)toolbarDefaultItemIdentifiers:(NSToolbar *)t { return [self toolbarAllowedItemIdentifiers:t]; }
- (NSToolbarItem *)toolbar:(NSToolbar *)t itemForItemIdentifier:(NSString *)ident willBeInsertedIntoToolbar:(BOOL)f {
    (void)t; (void)f;
    NSToolbarItem *it = [[NSToolbarItem alloc] initWithItemIdentifier:ident];
    it.label = ident;
    it.view = [NSButton buttonWithTitle:ident target:self action:@selector(noop:)];
    return it;
}

- (void)noop:(id)s { (void)s; }
- (void)show:(NSString *)text {
    self.status.stringValue = text;
    flog([@"status:" stringByAppendingString:text]);
}
- (void)nowPressed:(id)s { (void)s; [self show:[NSString stringWithFormat:@"Now %d", ++self.presses]]; }
- (void)latePressed:(id)s {
    (void)s;
    int n = ++self.presses;
    flog([NSString stringWithFormat:@"late_pressed:%d", n]);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)g_late_ms * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        [self show:[NSString stringWithFormat:@"Late %d", n]];
    });
}

- (NSMenu *)menuNamed:(NSString *)title items:(int)n {
    NSMenu *m = [[NSMenu alloc] initWithTitle:title];
    m.autoenablesItems = NO;
    for (int i = 0; i < n; i++) {
        NSMenuItem *it = [m addItemWithTitle:[NSString stringWithFormat:@"%@ Action %02d", title, i] action:@selector(noop:) keyEquivalent:@""];
        it.target = self;
    }
    return m;
}

- (void)buildMenu {
    NSMenu *bar = [[NSMenu alloc] init];
    NSArray<NSString *> *names = @[ @"Fixture", @"File", @"Edit", @"View", @"Mailbox", @"Message", @"Format", @"Window", @"Help" ];
    for (NSString *name in names) {
        NSMenuItem *top = [[NSMenuItem alloc] initWithTitle:name action:nil keyEquivalent:@""];
        NSMenu *m = [self menuNamed:name items:28];
        if ([name isEqualToString:@"Edit"]) {
            [m addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
        }
        if ([name isEqualToString:@"Message"]) {
            NSMenuItem *mark = [m addItemWithTitle:@"Mark" action:nil keyEquivalent:@""];
            NSMenu *sub = [self menuNamed:@"Mark" items:6];
            NSMenuItem *read = [sub addItemWithTitle:@"As Read" action:@selector(nowPressed:) keyEquivalent:@"u"];
            read.target = self;
            mark.submenu = sub;
        }
        top.submenu = m;
        [bar addItem:top];
    }
    NSApp.mainMenu = bar;
}

static NSScrollView *scroll_with(NSView *doc, NSRect frame) {
    NSScrollView *sv = [[NSScrollView alloc] initWithFrame:frame];
    sv.documentView = doc;
    sv.hasVerticalScroller = YES;
    return sv;
}

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    (void)n;
    self.rows = env_int("FIX_ROWS", 5000);
    [self buildMenu];
    flog([NSString stringWithFormat:@"launched pid=%d active=%d", getpid(), NSApp.isActive]);

    self.panel = [[MailPanel alloc] initWithContentRect:NSMakeRect(-20000, -20000, 1100, 760)
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskNonactivatingPanel
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.panel.title = @"Mail Fixture";
    self.panel.hidesOnDeactivate = NO;
    NSToolbar *tb = [[NSToolbar alloc] initWithIdentifier:@"mailfix"];
    tb.delegate = self;
    self.panel.toolbar = tb;
    NSView *cv = self.panel.contentView;
    CGFloat h = 700;

    NSOutlineView *ov = [[NSOutlineView alloc] initWithFrame:NSMakeRect(0, 0, 180, h)];
    NSTableColumn *oc = [[NSTableColumn alloc] initWithIdentifier:@"box"];
    oc.width = 160;
    [ov addTableColumn:oc];
    ov.outlineTableColumn = oc;
    ov.headerView = nil;
    ov.dataSource = self;
    ov.delegate = self;
    ov.accessibilityLabel = @"Mailboxes";
    [cv addSubview:scroll_with(ov, NSMakeRect(0, 0, 180, h))];

    NSTableView *tv = [[NSTableView alloc] initWithFrame:NSMakeRect(0, 0, 330, h)];
    NSTableColumn *tc = [[NSTableColumn alloc] initWithIdentifier:@"msg"];
    tc.width = 320;
    [tv addTableColumn:tc];
    tv.rowHeight = 56;
    tv.headerView = nil;
    tv.dataSource = self;
    tv.delegate = self;
    tv.accessibilityLabel = @"Messages";
    [cv addSubview:scroll_with(tv, NSMakeRect(184, 0, 340, h))];

    // The message pane sits under a stack of plain containers, as web and SwiftUI views do.
    NSView *pane = [[NSView alloc] initWithFrame:NSMakeRect(530, 0, 560, h)];
    [cv addSubview:pane];
    for (int i = 0; i < 10; i++) {
        NSView *in = [[NSView alloc] initWithFrame:pane.bounds];
        in.accessibilityElement = YES;
        in.accessibilityRole = NSAccessibilityGroupRole;
        [pane addSubview:in];
        pane = in;
    }
    for (int i = 0; i < 12; i++) {
        NSTextField *l = [NSTextField labelWithString:[NSString stringWithFormat:@"Header line %02d: someone@example.com", i]];
        l.frame = NSMakeRect(8, h - 24 - i * 18, 520, 16);
        [pane addSubview:l];
    }
    NSTextView *body = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 540, 260)];
    NSMutableString *text = [NSMutableString string];
    for (int i = 0; i < 200; i++) [text appendFormat:@"Paragraph %d of the message body, long enough to matter.\n", i];
    body.string = text;
    body.editable = NO;
    [pane addSubview:scroll_with(body, NSMakeRect(8, 190, 540, 270))];

    NSArray<NSString *> *slow = @[ @"Slow one", @"Slow two", @"Slow three", @"Slow four" ];
    for (NSUInteger i = 0; i < slow.count; i++) {
        SlowButton *b = [[SlowButton alloc] initWithFrame:NSMakeRect(8 + (CGFloat)i * 130, 150, 120, 28)];
        b.title = slow[i];
        b.target = self;
        b.action = @selector(noop:);
        [pane addSubview:b];
    }
    NSPopUpButton *pop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(8, 112, 200, 26) pullsDown:NO];
    for (int i = 0; i < 20; i++) [pop addItemWithTitle:[NSString stringWithFormat:@"Folder %02d", i]];
    pop.accessibilityLabel = @"Move to";
    [pane addSubview:pop];
    NSButton *chk = [NSButton checkboxWithTitle:@"Notify me" target:self action:@selector(noop:)];
    chk.frame = NSMakeRect(220, 112, 120, 24);
    [pane addSubview:chk];
    self.reply = [NSTextField textFieldWithString:@""];
    self.reply.placeholderString = @"Reply";
    self.reply.frame = NSMakeRect(8, 74, 380, 26);
    [pane addSubview:self.reply];
    NSButton *now = [NSButton buttonWithTitle:@"Update now" target:self action:@selector(nowPressed:)];
    now.frame = NSMakeRect(8, 36, 130, 30);
    [pane addSubview:now];
    NSButton *late = [NSButton buttonWithTitle:@"Update late" target:self action:@selector(latePressed:)];
    late.frame = NSMakeRect(146, 36, 130, 30);
    [pane addSubview:late];
    self.status = [NSTextField labelWithString:@"Ready"];
    self.status.frame = NSMakeRect(8, 8, 400, 20);
    self.status.accessibilityIdentifier = @"status";
    [pane addSubview:self.status];

    NSPoint at = NSMakePoint(-20000, -20000);
    if (env_int("FIX_CAPTURE", 0)) {
        self.panel.level = CGWindowLevelForKey(kCGDesktopWindowLevelKey) - 1;
        self.panel.ignoresMouseEvents = YES;
        for (NSScreen *s in NSScreen.screens) {
            if (NSMaxX(s.frame) - 1 > at.x) at = NSMakePoint(NSMaxX(s.frame) - 1, NSMinY(s.frame));
        }
        [self.panel setFrameOrigin:at];
    }
    [self.panel orderFrontRegardless];
    [self.panel setFrameOrigin:at];
    flog([NSString stringWithFormat:@"window:%ld", (long)self.panel.windowNumber]);
    [NSTimer scheduledTimerWithTimeInterval:env_int("FIX_LIFE_S", 60) repeats:NO block:^(NSTimer *t) { (void)t; [NSApp terminate:nil]; }];
}
- (void)applicationDidBecomeActive:(NSNotification *)n { (void)n; flog(@"ACTIVATED"); }
@end

int main(void) {
    @autoreleasepool {
        g_log_path = [[[NSBundle mainBundle] bundlePath] stringByAppendingString:@".log"];
        g_slow_us = (useconds_t)env_int("FIX_SLOW_US", 0);
        g_late_ms = env_int("FIX_LATE_MS", 150);
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:env_int("FIX_KEY", 0) ? NSApplicationActivationPolicyAccessory
                                                       : NSApplicationActivationPolicyProhibited];
        MailFixture *d = [MailFixture new];
        app.delegate = d;
        [app run];
    }
    return 0;
}
