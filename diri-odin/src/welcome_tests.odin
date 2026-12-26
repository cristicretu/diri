package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Welcome to Diri, in the app. Every test points HOME at a fixture home under build/ (git-ignored;
// history discovery skips /tmp and /var/folders as temporary), and diri_data_dir() is already a
// test folder under ODIN_TEST, so nothing here reads or writes the person's real files.

wl_test_home :: proc(tag: string) -> string {
	h := fmt.aprintf("%s/../build/test-homes/%s-%d", strings.trim_right(#directory, "/\\"), tag, os.get_pid()) // Windows ends it with a slash
	wl_remove_tree(h)
	wl_mkdir_all(h)
	return h
}

wl_remove_tree :: proc(path: string) {
	if !os.exists(path) do return
	if entries, err := os.read_all_directory_by_path(path, context.temp_allocator); err == nil {
		for e in entries {
			if e.type == .Directory do wl_remove_tree(e.fullpath)
			else do os.remove(e.fullpath)
		}
	}
	os.remove(path)
}

Wl_File_Stamp :: struct {
	size:  i64,
	mtime: i64,
}

@(private = "file")
wl_walk :: proc(dir: string, out: ^map[string]Wl_File_Stamp) {
	entries, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil do return
	defer os.file_info_slice_delete(entries, context.allocator)
	for e in entries {
		if e.type == .Directory {
			out[strings.clone(e.fullpath)] = {}
			wl_walk(e.fullpath, out)
		} else {
			out[strings.clone(e.fullpath)] = {e.size, e.modification_time._nsec}
		}
	}
}

@(private = "file")
wl_free_stamps :: proc(m: ^map[string]Wl_File_Stamp) {
	for k in m do delete(k)
	delete(m^)
}

// A fresh app with HOME at `home`, as after launch.
wl_test_app :: proc(home: string) {
	os.set_env("HOME", home)
	g_welcome_headless = true
	store_state_destroy(&g_app.client.state)
	app_init()
	wl_import = {}
}

wl_test_notes_reset :: proc() { // welcome_rex_tests.odin too
	dir := notes_dir_path()
	if entries, err := os.read_all_directory_by_path(dir, context.temp_allocator); err == nil {
		for e in entries do if strings.has_prefix(e.name, "diri1-") do os.remove(e.fullpath)
	}
	os.remove(wl_diri1_off_path())
	os.remove(wl_herdr_on_path())
	os.remove(wl_rex_on_path())
	g_t3 = {} // t3_import.odin
	os.remove(fmt.tprintf("%s/t3_import_on", diri_data_dir(context.temp_allocator)))
}

@(private = "file")
wl_test_notes_count :: proc() -> int {
	n := 0
	if entries, err := os.read_all_directory_by_path(notes_dir_path(), context.temp_allocator); err == nil {
		for e in entries do if strings.has_prefix(e.name, "diri1-") do n += 1
	}
	return n
}

// Ends the welcome as the intro would, and runs what a first run starts (imports run inline headless).
@(private = "file")
wl_test_finish :: proc(skipped := true) {
	th := theme_current(&g_app)
	wl_arrive(&th, 1280, 800, skipped)
}

@(private = "file")
Wl_Test_Frame :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
}

@(private = "file")
wl_test_frame :: proc(f: ^Wl_Test_Frame, evs: []Event = nil) {
	bg: [4]f32
	dark: bool
	ime: [4]f32
	_ = app_frame(raw_data(evs), i32(len(evs)), 1280, 800, 1.0 / 60, f.quads, f.cap, &f.qc, &bg, &dark, &ime)
}

@(test)
wl_test_first_run_only_for_fresh_installs :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // these swap HOME and app-wide state: one at a time, never beside the terminal service
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	saved := test_home_save()
	defer test_home_restore(saved)
	defer welcome_release() // the scan was made with this test's allocator
	home := wl_test_home("first-run")
	defer { wl_remove_tree(home); delete(home) }

	// Fresh: the daemon's first state has nothing in it, so the welcome opens with its intro.
	wl_test_app(home)
	store_state_init(&g_app.client.state)
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	testing.expect(t, g_app.onboarding.active, "fresh install opens the welcome")
	testing.expect(t, wl.intro_on && !wl.replay, "first run plays the intro")

	// Existing users, completed or not, never see it on their own.
	wl_test_app(home)
	store_state_init(&g_app.client.state)
	g_app.client.has_state = true
	g_app.client.state.prefs.onboarding_completed = true
	sync_app_from_daemon(&g_app)
	testing.expect(t, !g_app.onboarding.active, "completed: closed")

	wl_test_app(home)
	store_state_init(&g_app.client.state)
	g_app.client.has_state = true
	append(&g_app.client.state.groups, Store_Group{name = strings.clone("api"), path = strings.clone("/w/api")})
	sync_app_from_daemon(&g_app)
	testing.expect(t, !g_app.onboarding.active, "has projects but never finished onboarding: closed")

	// No state file at launch opens it before the daemon answers. A fresh state keeps it open...
	wl_test_app(home)
	welcome_open(&g_app, false)
	store_state_init(&g_app.client.state)
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	testing.expect(t, g_app.onboarding.active)

	// ...and if it belongs to someone, the welcome closes and their settings apply.
	wl_test_app(home)
	welcome_open(&g_app, false)
	store_state_init(&g_app.client.state)
	g_app.client.has_state = true
	g_app.client.state.prefs.onboarding_completed = true
	g_app.client.state.prefs.locale = .ZH
	sync_app_from_daemon(&g_app)
	testing.expect(t, !g_app.onboarding.active)
	testing.expect_value(t, g_app.locale, Locale.ZH)
	store_state_destroy(&g_app.client.state)
}

// The whole first run through the real frame: intro, then the arrival. Rows wait for the ribbon
// (hidden while it holds) and show top to bottom, the ribbon fits in the frame beside the app,
// and the app ends on the new-chat page with the first line under it.
@(test)
wl_test_arrival_lands_rows_and_box :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator() // app_frame's: the import and its background scans free what they open
	saved := test_home_save()
	defer test_home_restore(saved)
	defer {
		context.allocator = runtime.default_allocator()
		welcome_release()
	}
	home := wl_test_home("arrive")
	defer { wl_remove_tree(home); delete(home) }
	wl_make_fixture(home)
	wl_test_notes_reset()
	defer wl_test_notes_reset()
	wl_test_app(home)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	f: Wl_Test_Frame
	f.quads = diri_os_headless_quad_buf(&f.cap)

	welcome_open(&g_app, false)
	wl_test_frame(&f)
	testing.expect(t, g_app.onboarding.active && wl.intro_on)
	wl.intro_t = ARRIVE_AT - 0.5 / 60
	wl_test_frame(&f) // the hand-over
	testing.expect(t, !g_app.onboarding.active && g_app.onboarding_completed, "the welcome hands the window to the app")
	testing.expect(t, arrive_active(), "the arrival runs over the app")
	testing.expect(t, hd_on_home(&g_app), "the new-chat page")
	testing.expect(t, g_app.agent_count >= 5, "imports ran")

	// While the mark holds, rows are noted and hidden.
	seen_rows_hidden := true
	saw_flight := false
	for i := 0; i < 240 && arrive_active(); i += 1 {
		if !g_arrive.flying && g_arrive.seen_n > 0 {
			s := g_arrive.seen[0]
			if arrive_row_alpha(s.agent, s.group, 0, s.y, true) > 0 do seen_rows_hidden = false
		}
		if g_arrive.flying && !saw_flight {
			saw_flight = true
			testing.expect(t, g_arrive.seen_n >= 5, "the sidebar's rows were seen")
			testing.expect(t, g_arrive.box_ok, "the box was seen")
			ordered := true
			for k in 1 ..< g_arrive.seen_n {
				p, q := g_arrive.seen[k - 1], g_arrive.seen[k]
				if q.y < p.y || q.landed <= p.landed do ordered = false
			}
			testing.expect(t, ordered, "rows show top to bottom")
			testing.expect(t, g_arrive.end < 2, "the trip is short")
		}
		if g_arrive.flying {
			testing.expect(t, f.qc < f.cap - 2000, "the ribbon leaves the app room in the frame")
		}
		wl_test_frame(&f)
	}
	testing.expect(t, seen_rows_hidden, "rows wait for the ribbon")
	testing.expect(t, saw_flight, "the ribbon flew")
	testing.expect(t, !arrive_active(), "the arrival ends by itself, in under four seconds")
	testing.expect(t, arrive_row_alpha(0, 0, 0, 0, true) == 1 && arrive_group_alpha(0) == 1, "afterwards every row shows")
	testing.expect(t, g_first.on && g_first.shown, "the first line is under the page")
	sources := 0
	for k in g_first.hit_k[:g_first.hit_n] do if k == .Source do sources += 1
	testing.expect(t, sources >= 3, "the sources it found are words in the line")

	// Leaving the page ends the line for good.
	if g_app.agent_count > 0 do _ = app_set_active(&g_app, 0)
	wl_test_frame(&f)
	testing.expect(t, !g_first.on, "the line goes once the page is left")
}

// A new Mac: nothing to bring over. The ribbon still goes to the box, and the line offers the one
// move left, a backup from another Mac, with no source words.
@(test)
wl_test_first_run_on_an_empty_mac :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	defer {
		context.allocator = runtime.default_allocator()
		welcome_release()
	}
	home := wl_test_home("empty")
	defer { wl_remove_tree(home); delete(home) }
	wl_test_notes_reset()
	defer wl_test_notes_reset()
	wl_test_app(home)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	f: Wl_Test_Frame
	f.quads = diri_os_headless_quad_buf(&f.cap)

	welcome_open(&g_app, false)
	wl.intro_t = ARRIVE_AT - 0.5 / 60
	wl_test_frame(&f)
	flew := false
	for i := 0; i < 240 && arrive_active(); i += 1 {
		if g_arrive.flying do flew = true
		wl_test_frame(&f)
	}
	testing.expect(t, flew && !arrive_active(), "the ribbon went to the box and finished")
	testing.expect_value(t, g_app.agent_count, 0)
	testing.expect(t, g_first.on && g_first.shown, "the first line is under the page")
	sources, restore := 0, 0
	for k in g_first.hit_k[:g_first.hit_n] {
		if k == .Source do sources += 1
		if k == .Restore do restore += 1
	}
	testing.expect_value(t, sources, 0)
	testing.expect_value(t, restore, 1)
}

// Imports against the fixture home: they land in the app, a second run adds nothing, a source
// taken back leaves the sidebar (and stays out at the next launch) and comes back the same, and
// not one source file changes.
@(test)
wl_test_imports_idempotent_and_read_only :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // these swap HOME and app-wide state: one at a time, never beside the terminal service
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	saved := test_home_save()
	defer test_home_restore(saved)
	defer welcome_release() // the scan was made with this test's allocator
	home := wl_test_home("import")
	defer { wl_remove_tree(home); delete(home) }
	wl_make_fixture(home)
	wl_test_notes_reset()
	defer wl_test_notes_reset()

	stamps := make(map[string]Wl_File_Stamp)
	defer wl_free_stamps(&stamps)
	wl_walk(home, &stamps)

	wl_test_app(home)
	welcome_open(&g_app, false)
	testing.expect(t, wl.plan_ready && wl_plan_found(&wl.plan, .Diri1) && wl_plan_found(&wl.plan, .History) && wl_plan_found(&wl.plan, .Herdr))
	when ODIN_OS != .Windows {
		testing.expect(t, wl_plan_found(&wl.plan, .Rex), "fixture Rex sessions discovered")
		testing.expect_value(t, len(wl.plan.rex), 3)
		testing.expect_value(t, wl.plan.rex_sessions, 2)
	}
	wl_test_finish()
	arrive_finish()
	testing.expect(t, !wl_import.running, "headless imports finish inline")
	sessions, groups := g_app.agent_count, g_app.group_count
	count :: proc(prefix: string) -> (n: int) {
		for ai in 0 ..< g_app.agent_count do if strings.has_prefix(row_diri1_source(&g_app.agents[ai]), prefix) do n += 1
		return
	}
	testing.expect_value(t, count("herdr:"), 2)
	when ODIN_OS != .Windows {
		testing.expect_value(t, count("rex:"), 3)
		testing.expect(t, os.exists(wl_rex_on_path()), "rex_import_on marker set")
	}
	testing.expect(t, sessions >= 5, "Diri 1.0, herdr and Rex sessions in the sidebar")
	testing.expect(t, groups >= 3, "history projects in the sidebar")
	testing.expect_value(t, wl_test_notes_count(), 2)
	testing.expect(t, os.exists(wl_herdr_on_path()) && !wl_diri1_import_off())
	testing.expect_value(t, len(wl_import.rows[.Herdr]), 2)

	// Run again: nothing new.
	wl_import_start(&g_app)
	testing.expect_value(t, g_app.agent_count, sessions)
	testing.expect_value(t, g_app.group_count, groups)
	testing.expect_value(t, wl_test_notes_count(), 2)

	// herdr taken back: its rows leave, its marker goes, nothing else moves.
	wl_import_source_set(&g_app, .Herdr, false)
	testing.expect_value(t, count("herdr:"), 0)
	testing.expect_value(t, g_app.agent_count, sessions - 2)
	testing.expect(t, !os.exists(wl_herdr_on_path()), "herdr is not brought over at the next launch")
	_ = d1_rows_show(&g_app) // what a later launch does: the closed rows stay out
	testing.expect_value(t, count("herdr:"), 0)
	// ...and brought again: the same rows.
	wl_import_source_set(&g_app, .Herdr, true)
	testing.expect_value(t, count("herdr:"), 2)
	testing.expect_value(t, g_app.agent_count, sessions)
	testing.expect(t, os.exists(wl_herdr_on_path()))

	// History is projects: taken back they go, brought again they return.
	hist := len(wl_import.groups[.History])
	testing.expect(t, hist >= 1, "history made projects")
	empty := 0
	for path in wl_import.groups[.History] {
		for g in 0 ..< g_app.group_count {
			if strings.trim_right(string(g_app.groups[g].path_buf[:g_app.groups[g].path_len]), "/") != path do continue
			rows := 0
			for k in 0 ..< g_app.agent_count do if g_app.agents[k].group == g do rows += 1
			if rows == 0 do empty += 1
		}
	}
	wl_import_source_set(&g_app, .History, false)
	testing.expect_value(t, g_app.group_count, groups - empty) // the ones only history made; the rest hold other rows
	for path in wl_import.groups[.History] {
		for g in 0 ..< g_app.group_count {
			if strings.trim_right(string(g_app.groups[g].path_buf[:g_app.groups[g].path_len]), "/") != path do continue
			rows := 0
			for k in 0 ..< g_app.agent_count do if g_app.agents[k].group == g do rows += 1
			testing.expectf(t, rows > 0, "a history project that stays still has rows: %s", path)
		}
	}
	wl_import_source_set(&g_app, .History, true)
	testing.expect_value(t, g_app.group_count, groups)

	// Diri 1.0 taken back turns its launch-time import off; brought again, on.
	wl_import_source_set(&g_app, .Diri1, false)
	testing.expect(t, wl_diri1_import_off())
	wl_import_source_set(&g_app, .Diri1, true)
	testing.expect(t, !wl_diri1_import_off())

	after := make(map[string]Wl_File_Stamp)
	defer wl_free_stamps(&after)
	wl_walk(home, &after)
	testing.expect_value(t, len(after), len(stamps))
	for path, st in stamps {
		now, ok := after[path]
		testing.expectf(t, ok && now == st, "source changed: %s", path)
	}
	wl_import_forget()
}

// Help › Welcome to Diri through the real frame: the menu's key plays the intro and the arrival over
// the app as it is, and imports nothing.
@(test)
wl_test_replay_from_help_menu :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // these swap HOME and app-wide state: one at a time, never beside the terminal service
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	saved := test_home_save()
	defer test_home_restore(saved)
	// app_frame runs in the default context, so the welcome it opened is freed there too.
	defer {
		context.allocator = runtime.default_allocator()
		welcome_release()
	}
	home := wl_test_home("replay")
	defer { wl_remove_tree(home); delete(home) }
	wl_test_app(home)
	g_app.onboarding_completed = true
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	f: Wl_Test_Frame
	f.quads = diri_os_headless_quad_buf(&f.cap)
	wl_test_frame(&f)
	testing.expect(t, !g_app.onboarding.active)
	before := g_app.agent_count
	wl_test_frame(&f, {Event{kind = .Key_Down, key = .Menu_Welcome}})
	testing.expect(t, g_app.onboarding.active && wl.replay && wl.intro_on)
	for _ in 0 ..< 120 do wl_test_frame(&f) // by 2 s the ribbon has come down the stem and round the bowl
	testing.expect(t, f.qc > 100, "the intro draws")
	// A key skips straight to the app.
	wl_test_frame(&f, {Event{kind = .Key_Down, key = .Space}})
	for i := 0; i < 60 && (g_app.onboarding.active || arrive_active()); i += 1 do wl_test_frame(&f)
	testing.expect(t, !g_app.onboarding.active && !arrive_active() && g_app.onboarding_completed)
	testing.expect_value(t, g_app.agent_count, before)
	testing.expect(t, !g_first.on, "a replay has no first line")
}

@(test)
wl_test_copy_complete :: proc(t: ^testing.T) {
	for l in Locale {
		for s in WL_S do testing.expect(t, len(WL_COPY[l][s]) > 0)
		testing.expect(t, len(FL_COPY[l][0]) > 0 || len(FL_COPY[l][1]) > 0)
		for i in 2 ..< len(FL_COPY[l]) do testing.expect(t, len(FL_COPY[l][i]) > 0)
	}
}
