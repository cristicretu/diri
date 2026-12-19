#+build darwin
package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

foreign import update_test_lib { PLATFORM_LIB }
@(private = "file", default_calling_convention = "c")
foreign update_test_lib {
	diri_os_updater_menu_check :: proc() --- // what the app menu calls
	// sparkle_bridge_test.m
	diri_updater_selftest    :: proc(part: i32, out: [^]u8, cap: i32) -> i32 ---
	diri_updater_fake        :: proc(state: Updater_Status, version: cstring) ---
	diri_updater_fake_end    :: proc() ---
	diri_updater_fake_checks :: proc(loud, quiet: ^i32) ---
	diri_updater_fake_auto   :: proc(on: bool) --- // Sparkle's "check automatically"
	diri_updater_fake_busy   :: proc(busy: bool) --- // Sparkle's sessionInProgress
}

// Every user driver callback against a made-up Sparkle: each reply once, each check with an end.
@(test)
test_update_driver_answers_sparkle :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	buf: [4096]u8
	for part, n := i32(0), i32(1); part < n; part += 1 {
		n = diri_updater_selftest(part, raw_data(buf[:]), i32(len(buf)))
		testing.expectf(t, buf[0] == 0, "part %d:\n%s", part, cstring(raw_data(buf[:])))
	}
}

@(test)
test_update_row_words_and_time :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	u: Updater_State
	updater_init(&u, "2.0.0", "200", DEFAULT_APPCAST_URL, true)
	row := updater_row(&u, .EN, 10, false)
	testing.expect(t, row.label == "Check for updates" && row.act == .Check && row.wake == 0)

	updater_set(&u, .Checking)
	row = updater_row(&u, .EN, 11, false)
	testing.expect(t, row.label == "Checking…" && row.act == .None && row.wake == 0)

	// A result waits until it's seen, however long that takes, is told once, then settles back.
	updater_set(&u, .Up_To_Date)
	row = updater_row(&u, .EN, 500, false)
	testing.expect(t, row.label == "Up to date" && row.act == .None && row.wake == UPD_OK_FOR && row.tell)
	row = updater_row(&u, .EN, 501, false)
	testing.expect(t, row.label == "Up to date" && row.wake == UPD_OK_FOR - 1 && !row.tell)
	row = updater_row(&u, .EN, 500 + UPD_OK_FOR, false)
	testing.expect(t, row.label == "Check for updates" && row.act == .Check && row.wake == 0)
	updater_set(&u, .Up_To_Date) // said again by the same check: not a new result
	testing.expect_value(t, updater_row(&u, .EN, 506, false).act, Upd_Act.Check)

	updater_set(&u, .Error)
	row = updater_row(&u, .EN, 600, false)
	testing.expect(t, row.label == "Couldn't check for updates" && row.wake == UPD_BAD_FOR)

	lasting := [?]struct {
		s:     Updater_Status,
		label: string,
		act:   Upd_Act,
	} {
		{.Downloading, "Downloading 2.1.0…", .None},
		{.Installing, "Installing 2.1.0…", .None},
		{.Update_Available, "Install 2.1.0", .Install},
		{.Ready, "Restart to update", .Restart},
		{.On_Quit, "2.1.0 installs when you quit", .None},
	}
	for c in lasting {
		updater_set(&u, c.s, "2.1.0")
		for at in ([]f64{700, 9000}) {
			row = updater_row(&u, .EN, at, false)
			testing.expectf(t, row.label == c.label && row.act == c.act && row.wake == 0, "%v: %v", c.s, row)
		}
	}
	updater_set(&u, .Ready, "2.1.0")
	row = updater_row(&u, .EN, 9001, true)
	testing.expect(t, row.label == "Restarting…" && row.act == .None)

	// Nobody can install from a build without Sparkle: it says what's out, then the button is back.
	dev: Updater_State
	updater_init(&dev, "2.0.0", "200", DEFAULT_APPCAST_URL, false)
	updater_set(&dev, .Update_Available, "2.1.0")
	row = updater_row(&dev, .EN, 1, false)
	testing.expect(t, row.label == "2.1.0 is available" && row.act == .None && row.wake > 0)
	testing.expect_value(t, updater_row(&dev, .EN, 60, false).act, Upd_Act.Check)

	for loc in Locale do for s in Updater_Status {
		updater_set(&u, .Idle)
		updater_set(&u, s, "2.1.0")
		l := updater_row(&u, loc, 1, false).label
		testing.expectf(t, len(l) > 0 && !strings.contains(l, "%"), "%v %v: %s", loc, s, l)
	}
}

// The sidebar's entry for an update that needs Install first: it never opens by itself, opens
// Settings › About on a click, can't be restarted into, and goes when the update does.
@(test)
test_update_note_entry_that_asks :: proc(t: ^testing.T) {
	n: Update_Note
	in_ := Un_In{staged = "2.1.0", ask = true, now = 1, key = true, clear = true, settled = true}
	_, _ = un_step(&n, in_)
	testing.expect_value(t, n.phase, Un_Phase.Small)
	in_.now = 60
	wake, install := un_step(&n, in_)
	testing.expect(t, n.phase == .Small && wake == 0 && !install)
	un_act(&n, .Restart, 61)
	testing.expect(t, n.phase == .Small && !n.about)
	un_act(&n, .Entry, 61)
	testing.expect(t, n.phase == .Small && n.about)

	staged := in_ // turned into a staged one: the usual note
	staged.ask = false
	_, _ = un_step(&n, staged)
	staged.now = 61
	_, _ = un_step(&n, staged)
	testing.expect_value(t, n.phase, Un_Phase.Open)

	gone := Update_Note{}
	_, _ = un_step(&gone, in_)
	in_.staged, in_.ask = "", false
	_, _ = un_step(&gone, in_)
	testing.expect(t, gone.phase == .None && gone.ver_len == 0)
}

// Settings › About through the real app_frame, the updater's every state, and the ways in.
// DIRI_UPDATE_ROW_PNG=<dir> also writes the frames.
@(test)
test_update_row_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/update-row-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_UPDATE_ROW_PNG", context.allocator)
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		diri_updater_fake_end()
		g_un = {}
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		g_app.updater = {}
		g_app.settings_tab = .General
		g_app.locale = .EN
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	F :: struct {
		quads: [^]Quad,
		cap:   i32,
		qc:    i32,
		bg:    [4]f32,
		w, h:  f32,
	}
	frame :: proc(f: ^F, events: ..Event) -> bool {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		return app_frame(raw_data(events), i32(len(events)), f.w, f.h, 1.0 / 60, f.quads, f.cap, &f.qc, &f.bg, &dark, &ime)
	}
	settle :: proc(f: ^F) -> bool {
		more := true
		for _ in 0 ..< 40 do more = frame(f)
		// The scrollbar fades out by the clock, so its few frames can fall here: only what never stops counts.
		for _ in 0 ..< 200 {
			if !more do break
			more = frame(f)
		}
		return more
	}
	click :: proc(f: ^F, r: Rect) {
		x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
		_ = frame(f, Event{kind = .Mouse_Move, x = x, y = y})
		_ = frame(f, Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		_ = frame(f, Event{kind = .Mouse_Up, x = x, y = y})
	}
	checks :: proc() -> [2]i32 {
		c: [2]i32
		diri_updater_fake_checks(&c[0], &c[1])
		return c
	}
	say :: proc(s: Updater_Status) {
		diri_updater_fake(s, "2.1.0")
		updater_init(&g_app.updater, "2.0.0", "200", DEFAULT_APPCAST_URL, false) // as at launch: Sparkle loads later
	}
	f := F{w = 1100, h = 760}
	f.quads = diri_os_headless_quad_buf(&f.cap)
	g_un = {}
	app_init()
	g_app.onboarding.active = false
	about :: proc() -> bool {return behavior_is_open(&g_app.beh, ID_SETTINGS_DIALOG) && g_app.settings_tab == .General && g_set_gen.sub == .None}

	// App menu › Check for Updates…: About opens and the check runs, over whatever was open.
	say(.Idle)
	_ = settle(&f)
	diri_os_updater_menu_check()
	_ = frame(&f)
	testing.expect(t, about())
	testing.expect_value(t, checks(), [2]i32{1, 0})
	testing.expect_value(t, g_app.updater.status, Updater_Status.Checking)
	diri_os_updater_menu_check() // again, with it open
	_ = settle(&f)
	testing.expect(t, about() && g_app.settings_update_btn_r == {}, "nothing to press during a check")
	testing.expect_value(t, checks(), [2]i32{1, 0})

	// The button itself, and the second click that does nothing.
	say(.Idle)
	_ = settle(&f)
	b := g_app.settings_update_btn_r
	click(&f, b)
	testing.expect_value(t, g_app.updater.status, Updater_Status.Checking)
	click(&f, b)
	testing.expect(t, about())
	testing.expect_value(t, checks(), [2]i32{1, 0})

	// Install, and Restart by way of the note's own flow.
	say(.Update_Available)
	_ = settle(&f)
	testing.expect_value(t, g_un.phase, Un_Phase.Small)
	testing.expect(t, g_un.ask && !update_staged())
	click(&f, g_app.settings_update_btn_r)
	testing.expect_value(t, checks(), [2]i32{1, 0})
	say(.Ready)
	_ = settle(&f)
	testing.expect(t, update_staged() && g_un.phase == .Small)
	click(&f, g_app.settings_update_btn_r)
	testing.expect_value(t, g_un.phase, Un_Phase.Restarting)
	g_un = {}

	// The sidebar's entry leads to About.
	say(.Update_Available)
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
	g_app.settings_tab = .General
	_ = settle(&f)
	click(&f, g_un.closed_r)
	_ = frame(&f)
	testing.expect(t, about())
	testing.expect_value(t, checks(), [2]i32{0, 0})

	// Every state. Once drawn, nothing keeps drawing.
	for s in Updater_Status {
		g_un = {}
		say(s)
		_ = frame(&f, Event{kind = .Mouse_Move, x = 5, y = 5})
		more := settle(&f)
		testing.expectf(t, !more, "%v keeps drawing", s)
		testing.expect_value(t, g_app.updater.status, s)
		if !has_png do continue
		for dark in ([]bool{true, false}) {
			g_app.dark_mode = dark
			_ = settle(&f)
			bg := f.bg
			bg[3] = 1
			_ = diri_os_headless_render_png(fmt.ctprintf("%s/%v-%s.png", png, s, dark ? "dark" : "light"), f.qc, f.w, f.h, &bg[0])
		}
		g_app.dark_mode = true
	}
	if has_png do for loc in ([]Locale{.EN, .ES, .ZH}) { // the narrowest window, the longest words
		f.w, f.h = 640, 480
		g_app.locale = loc
		for s in Updater_Status {
			g_un = {}
			say(s)
			_ = settle(&f)
			bg := f.bg
			bg[3] = 1
			_ = diri_os_headless_render_png(fmt.ctprintf("%s/narrow-%v-%v.png", png, loc, s), f.qc, f.w, f.h, &bg[0])
		}
	}
	f.w, f.h = 1100, 760
	g_app.locale = .EN

	// "Up to date" gives the button back by itself, with one wake.
	g_un = {}
	say(.Up_To_Date)
	_ = settle(&f)
	testing.expect(t, g_app.settings_update_btn_r == {})
	g_app.clock_start_s -= 5
	_ = frame(&f)
	testing.expect(t, g_app.settings_update_btn_r.w > 0)
	click(&f, g_app.settings_update_btn_r)
	testing.expect_value(t, checks(), [2]i32{1, 0})
}

// The fast check (update_poll.odin) against a made-up Sparkle: a newer version starts Sparkle's
// quiet check, once; the person's own check, a busy Sparkle or a waiting update start nothing.
@(test)
test_update_poll_starts_sparkle_quietly :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	defer diri_updater_fake_end()
	checks :: proc() -> [2]i32 {
		c: [2]i32
		diri_updater_fake_checks(&c[0], &c[1])
		return c
	}
	u: Updater_State
	updater_init(&u, "2.0.1", "2026121201", DEFAULT_APPCAST_URL, true)
	newer :: `{"version":"2.0.2","build":"2026121301","desktop":"2.0.2"}`

	diri_updater_fake(.Idle, "2.0.2")
	testing.expect(t, !diri_os_updater_auto_checks(), "automatic checks off")
	diri_updater_fake_auto(true)
	testing.expect(t, diri_os_updater_auto_checks())

	p: Update_Poll
	testing.expect(t, !update_poll_apply(&p, &u, `{"version":"2.0.1","build":"2026121201"}`), "this version")
	testing.expect(t, !update_poll_apply(&p, &u, `{"error":"unavailable"}`), "a 503")
	testing.expect_value(t, checks(), [2]i32{0, 0})

	diri_updater_fake_busy(true) // Sparkle's own scheduled check is running
	testing.expect(t, !update_poll_apply(&p, &u, newer))
	testing.expect_value(t, checks(), [2]i32{0, 0})
	diri_updater_fake_busy(false)
	testing.expect(t, update_poll_apply(&p, &u, newer), "tried again on the next ask")
	testing.expect_value(t, checks(), [2]i32{0, 1}) // the quiet one, never the person's
	diri_updater_fake_busy(false)
	testing.expect(t, !update_poll_apply(&p, &u, newer), "the same version again")
	testing.expect_value(t, checks(), [2]i32{0, 1})
	testing.expect(t, update_poll_apply(&p, &u, `{"version":"2.0.3","build":"2026121401"}`), "a later one")
	testing.expect_value(t, checks(), [2]i32{0, 2})

	p = {}
	diri_updater_fake(.Checking, "2.0.2") // somebody pressed Check for Updates
	diri_updater_fake_auto(true)
	diri_updater_fake_busy(false)
	testing.expect(t, !update_poll_apply(&p, &u, newer))
	diri_updater_fake(.Ready, "2.0.2") // already downloaded and waiting
	diri_updater_fake_auto(true)
	testing.expect(t, !update_poll_apply(&p, &u, newer))
	testing.expect_value(t, checks()[1], 0)
}

// ⌘K finds "Check for updates" by the word people type for it.
@(test)
test_command_palette_offers_update_check :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	out: [48]Cmd_Entry
	n := build_command_entries(app, "update", &out)
	found := false
	for e in out[:n] do if e.kind == .Check_Updates do found = true
	testing.expect(t, found, "⌘K \"update\" should list Check for updates")
}
