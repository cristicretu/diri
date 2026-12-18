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
	h := fmt.aprintf("%s/../build/test-homes/%s-%d", #directory, tag, os.get_pid())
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

@(private = "file")
wl_test_notes_reset :: proc() {
	dir := notes_dir_path()
	if entries, err := os.read_all_directory_by_path(dir, context.temp_allocator); err == nil {
		for e in entries do if strings.has_prefix(e.name, "diri1-") do os.remove(e.fullpath)
	}
	os.remove(wl_diri1_off_path())
	os.remove(wl_herdr_on_path())
	os.remove(wl_rex_on_path())
}

@(private = "file")
wl_test_notes_count :: proc() -> int {
	n := 0
	if entries, err := os.read_all_directory_by_path(notes_dir_path(), context.temp_allocator); err == nil {
		for e in entries do if strings.has_prefix(e.name, "diri1-") do n += 1
	}
	return n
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

	// No state file at launch opens it before the daemon answers. If the daemon's state then
	// turns out to be fresh, choices made meanwhile stand over its defaults...
	wl_test_app(home)
	welcome_open(&g_app, false)
	wl.choices.locale = .ES
	wl.choices.sidebar_right = true
	wl_apply_live(&g_app)
	store_state_init(&g_app.client.state)
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	testing.expect(t, g_app.onboarding.active)
	testing.expect_value(t, g_app.locale, Locale.ES)
	testing.expect_value(t, g_app.sidebar_side, Sidebar_Side.Right)

	// ...and if it belongs to someone, the welcome closes and their settings apply.
	wl_test_app(home)
	welcome_open(&g_app, false)
	wl.choices.locale = .ES
	wl_apply_live(&g_app)
	store_state_init(&g_app.client.state)
	g_app.client.has_state = true
	g_app.client.state.prefs.onboarding_completed = true
	g_app.client.state.prefs.locale = .ZH
	sync_app_from_daemon(&g_app)
	testing.expect(t, !g_app.onboarding.active)
	testing.expect_value(t, g_app.locale, Locale.ZH)
	store_state_destroy(&g_app.client.state)
}

@(test)
wl_test_choices_apply_live_and_persist :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // these swap HOME and app-wide state: one at a time, never beside the terminal service
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	saved := test_home_save()
	defer test_home_restore(saved)
	defer welcome_release() // the scan was made with this test's allocator
	home := wl_test_home("choices")
	defer { wl_remove_tree(home); delete(home) }
	wl_test_app(home)
	welcome_open(&g_app, false)

	c := &wl.choices
	c.preset = .Tokyo_Night
	c.mode = .Light
	c.sidebar_right = true
	c.compact = true
	c.locale = .ZH
	c.start_in = .Terminal
	wl_apply_live(&g_app)
	testing.expect_value(t, g_app.theme_preset, Theme_Preset.Tokyo_Night)
	testing.expect(t, !g_app.dark_mode && !g_themes.builtin_auto && g_themes.selected == -1)
	testing.expect_value(t, g_app.sidebar_side, Sidebar_Side.Right)
	testing.expect_value(t, g_app.size_tier, Size_Tier.Compact)
	testing.expect_value(t, g_app.locale, Locale.ZH)
	testing.expect(t, g_app.start_in_terminal)

	// "Your theme" goes into the real theme store and becomes the app's theme.
	before := g_themes.count
	wl_look_pick_custom()
	testing.expect(t, c.custom && g_themes.count == before + 1)
	wl_apply_live(&g_app)
	testing.expect_value(t, g_themes.selected, c.custom_idx)
	testing.expect(t, theme_current(&g_app).custom, "the app draws in your theme")
	wl_look_pick_preset(.Rose_Pine)
	wl_apply_live(&g_app)
	testing.expect(t, g_themes.selected == -1 && g_app.theme_preset == .Rose_Pine, "presets and your theme are either/or")
	testing.expect_value(t, g_themes.count, before + 1) // kept for later

	wl_done()
	testing.expect(t, !g_app.onboarding.active && g_app.onboarding_completed)
	testing.expect(t, !theme_editor_is_open())

	// What Settings and the daemon see afterwards.
	p := app_build_prefs_snapshot(&g_app)
	testing.expect(t, p.onboarding_completed && p.start_in_terminal)
	testing.expect_value(t, p.sidebar_side, Sidebar_Side.Right)
	testing.expect_value(t, p.size_tier, Size_Tier.Compact)
	testing.expect_value(t, p.locale, Locale.ZH)
	testing.expect_value(t, p.theme_preset, Theme_Preset.Rose_Pine)
	sb := strings.builder_make(context.temp_allocator)
	json_write_prefs(&sb, &p)
	testing.expect(t, strings.contains(strings.to_string(sb), `"start_in_terminal":true`))

	// Replay starts from the current settings, without the intro.
	welcome_open(&g_app, true)
	testing.expect(t, !wl.intro_on && wl.replay)
	testing.expect(t, wl.choices.sidebar_right && wl.choices.compact && wl.choices.start_in == .Terminal)
	testing.expect_value(t, wl.choices.preset, Theme_Preset.Rose_Pine)
	wl_done()
	g_themes.selected = -1
	g_themes.count = before
}

// Imports against the fixture home: they land in the app, a second run (Help › Welcome to Diri
// again) adds nothing, and not one source file changes.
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
	wl_done()
	testing.expect(t, !wl_import.running, "headless imports finish inline")
	sessions, groups := g_app.agent_count, g_app.group_count
	herdr := 0
	rex_n := 0
	for ai in 0 ..< g_app.agent_count {
		a := &g_app.agents[ai]
		if strings.has_prefix(row_diri1_source(a), "herdr:") do herdr += 1
		if strings.has_prefix(row_diri1_source(a), "rex:") do rex_n += 1
	}
	testing.expect_value(t, herdr, 2)
	when ODIN_OS != .Windows {
		testing.expect_value(t, rex_n, 3)
		testing.expect(t, os.exists(wl_rex_on_path()), "rex_import_on marker set")
	}
	testing.expect(t, sessions >= 5, "Diri 1.0, herdr and Rex sessions in the sidebar")
	testing.expect(t, groups >= 3, "history projects in the sidebar")
	testing.expect_value(t, wl_test_notes_count(), 2)
	testing.expect(t, os.exists(wl_herdr_on_path()) && !wl_diri1_import_off())

	// Replay, everything ticked again: nothing new.
	welcome_open(&g_app, true)
	wl_done()
	testing.expect_value(t, wl_import.added, 0)
	testing.expect_value(t, g_app.agent_count, sessions)
	testing.expect_value(t, g_app.group_count, groups)
	testing.expect_value(t, wl_test_notes_count(), 2)

	// Unticking Diri 1.0 turns its launch-time import off; ticking it turns it back on.
	welcome_open(&g_app, true)
	wl.choices.import_on[.Diri1] = false
	wl_done()
	testing.expect(t, wl_diri1_import_off())
	welcome_open(&g_app, true)
	wl_done()
	testing.expect(t, !wl_diri1_import_off())

	after := make(map[string]Wl_File_Stamp)
	defer wl_free_stamps(&after)
	wl_walk(home, &after)
	testing.expect_value(t, len(after), len(stamps))
	for path, st in stamps {
		now, ok := after[path]
		testing.expectf(t, ok && now == st, "source changed: %s", path)
	}
}

// Help › Welcome to Diri through the real frame: the menu's key opens it over the app, without
// the intro, and Done hands the window back.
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
	qcap, qc: i32
	quads := diri_os_headless_quad_buf(&qcap)
	frame :: proc(quads: [^]Quad, qcap: i32, qc: ^i32, evs: []Event) {
		bg: [4]f32
		dark: bool
		ime: [4]f32
		_ = app_frame(raw_data(evs), i32(len(evs)), 1280, 800, 1.0 / 60, quads, qcap, qc, &bg, &dark, &ime)
	}
	frame(quads, qcap, &qc, nil)
	testing.expect(t, !g_app.onboarding.active)
	frame(quads, qcap, &qc, {Event{kind = .Key_Down, key = .Menu_Welcome}})
	testing.expect(t, g_app.onboarding.active && wl.replay && !wl.intro_on)
	for _ in 0 ..< 30 do frame(quads, qcap, &qc, nil)
	testing.expect(t, qc > 50, "the welcome draws")
	wl_activate(WL_ID_DONE)
	frame(quads, qcap, &qc, nil)
	testing.expect(t, !g_app.onboarding.active && g_app.onboarding_completed)
}
