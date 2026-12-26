package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"

// A scratch folder with these files in it (store_file.odin). The test removes it.
store_test_dir :: proc(name: string, files: [][2]string) -> string {
	dir := fmt.tprintf(TEST_TMP + "/store-%s-%d", name, os.get_pid())
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)
	for f in files {
		p := fmt.tprintf("%s/%s", dir, f[0])
		_ = os.make_directory_all(p[:strings.last_index_byte(p, '/')])
		_ = os.write_entire_file(p, transmute([]u8)f[1])
	}
	return dir
}

@(private = "file")
read_file :: proc(dir, name: string) -> string {
	b, err := os.read_entire_file_from_path(fmt.tprintf("%s/%s", dir, name), context.temp_allocator)
	return err == nil ? string(b) : "(none)"
}

@(private = "file")
file_count :: proc(dir: string) -> int {
	fis, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	return err == nil ? len(fis) : -1
}

// ── Versions ─────────────────────────────────────────────────────────────────

@(test)
test_store_every_version_has_its_step :: proc(t: ^testing.T) {
	for kind in Store_Kind {
		for from in 1 ..< STORE_VERSION[kind] {
			s := store_step(kind, from)
			testing.expectf(t, s.up != nil && s.check != nil, "%v has no step from version %d", kind, from)
		}
		testing.expectf(t, store_step(kind, STORE_VERSION[kind]).up == nil, "%v has a step past its version", kind)
	}
}

// Version 1 files on disk: read as version 2, saved as version 2, and read again as they are.
@(test)
test_store_old_version_is_taken_up_and_saved :: proc(t: ^testing.T) {
	Case :: struct {
		kind:       Store_Kind,
		name, body: string,
		has, gone:  string,
	}
	for c in ([?]Case{
		{.Layout, "layout.json", `{"version":1,"splits":[{"focused":0,"panes":[{"k":"term","title":"a","ts":4000000000},{"k":"chat","id":"t-1"}]}],"active":{"split":0},"later":{"kept":true}}`, `"row":"dt`, ""},
		{.Ui_State, "ui-state.json", `{"threads":{"t-1":{"settled_at":1796914520123},"d1-2":{"settled_at":9}}}`, `"imported":{"2":{"settled_at":9}}`, "d1-"},
		{.Diri1_Rows, "diri1_rows.json", `{"version":1,"tabs":["s1"],"rows":[{"sid":"s1","taken":true,"row":"term-4"},{"sid":"s2","row":"t-9"}]}`, `"t-9"`, "term-"},
		{.Model_Cache, "model-cache.json", `{"version":1,"fetched_at":1796914520,"providers":{"claude":{}}}`, `"fetched_at":0`, "1796914520"},
	}) {
		dir := store_test_dir("up", {{c.name, c.body}})
		defer os.remove_all(dir)
		path := fmt.tprintf("%s/%s", dir, c.name)
		_, st := store_open(c.kind, path)
		testing.expectf(t, st == .Migrated, "%s: %v", c.name, st)
		now := read_file(dir, c.name)
		testing.expectf(t, strings.contains(now, `"version":2`) && strings.contains(now, c.has), "%s: %s", c.name, now)
		testing.expectf(t, len(c.gone) == 0 || !strings.contains(now, c.gone), "%s still has %s", c.name, c.gone)
		if c.kind == .Ui_State do testing.expect(t, strings.contains(now, "1796914520123"), "a time keeps every digit")
		if c.kind == .Layout do testing.expect(t, strings.contains(now, "4000000000") && strings.contains(now, `"later"`), "what the step doesn't know stays")

		_, st = store_open(c.kind, path)
		testing.expectf(t, st == .Ok, "%s: the second launch migrates again (%v)", c.name, st)
		testing.expect_value(t, read_file(dir, c.name), now)
		testing.expect_value(t, file_count(dir), 2) // and the copy it falls back to
		testing.expect_value(t, read_file(dir, fmt.tprintf("%s.prev", c.name)), now)
	}
}

// ── A power cut ──────────────────────────────────────────────────────────────

// The newest save came back empty, zeroed or cut off: the one before it is used, and written back.
@(test)
test_store_damaged_file_falls_back_to_the_previous_save :: proc(t: ^testing.T) {
	good := `{"version":1,"threads":[{"id":"t-1","title":"kept","messages":[]}]}`
	for bad in ([]string{"", "\x00\x00\x00\x00", `{"version":1,"threads":[{"id":"t-`}) {
		dir := store_test_dir("cut", {{"state.json", good}})
		defer os.remove_all(dir)
		path := fmt.tprintf("%s/state.json", dir)
		_, st := store_open(.State, path) // a clean start keeps this copy
		testing.expect_value(t, st, Store_Read.Ok)
		testing.expect(t, store_save(path, `{"version":1,"threads":[]}`))
		testing.expect_value(t, read_file(dir, "state.json.prev"), good)
		// The next save is the one the power cut got: a new file whose data never landed.
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/cut.tmp", dir), transmute([]u8)bad) == nil)
		testing.expect(t, os.rename(fmt.tprintf("%s/cut.tmp", dir), path) == nil)

		root, st2 := store_open(.State, path)
		testing.expectf(t, st2 == .Ok, "%q: %v", bad, st2)
		testing.expect(t, root != nil && strings.contains(read_file(dir, "state.json"), `"kept"`), "the previous save is back in place")
		testing.expect_value(t, read_file(dir, "state.json.unreadable"), bad)
	}
}

@(test)
test_store_missing_state_falls_back_but_other_files_dont :: proc(t: ^testing.T) {
	body := `{"version":1,"threads":[{"id":"t-1","title":"kept","messages":[]}]}`
	dir := store_test_dir("gone", {{"state.json.prev", body}, {"hosts.json.prev", `{"version":1,"hosts":[{"id":"h"}]}`}})
	defer os.remove_all(dir)
	_, st := store_open(.State, fmt.tprintf("%s/state.json", dir))
	testing.expect_value(t, st, Store_Read.Ok)
	testing.expect(t, strings.contains(read_file(dir, "state.json"), `"kept"`))
	// A file that may be removed on purpose stays removed.
	_, st = store_open(.Hosts, fmt.tprintf("%s/hosts.json", dir))
	testing.expect_value(t, st, Store_Read.Missing)
	testing.expect(t, !os.exists(fmt.tprintf("%s/hosts.json", dir)))
}

// A save over a file a crash already emptied must not replace the good copy with the empty one.
@(test)
test_store_empty_file_never_becomes_the_previous_save :: proc(t: ^testing.T) {
	dir := store_test_dir("empty", {{"state.json", ""}, {"state.json.prev", `{"version":1}`}})
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/state.json", dir)
	diri_file_keep_prev(strings.clone_to_cstring(path, context.temp_allocator))
	testing.expect_value(t, read_file(dir, "state.json.prev"), `{"version":1}`)
}

// A result the next reader can't use: the file is kept, not replaced by it.
@(test)
test_store_step_that_fails_its_check :: proc(t: ^testing.T) {
	body := `{"version":1,"tabs":[]}` // no "rows"
	dir := store_test_dir("badstep", {{"diri1_rows.json", body}})
	defer os.remove_all(dir)
	_, st := store_open(.Diri1_Rows, fmt.tprintf("%s/diri1_rows.json", dir))
	testing.expect_value(t, st, Store_Read.Corrupt)
	testing.expect_value(t, read_file(dir, "diri1_rows.json.unreadable"), body)
}

@(test)
test_store_version_that_is_no_version :: proc(t: ^testing.T) {
	for v in ([]string{`"2"`, "0", "-1", "1.5", "null", "[]"}) {
		_, st := store_parse(.State, transmute([]u8)fmt.tprintf(`{{"version":%s}}`, v))
		testing.expectf(t, st == .Corrupt, "version %s: %v", v, st)
	}
}

// ── Files from a newer Diri ──────────────────────────────────────────────────

@(test)
test_store_newer_files_are_left_alone :: proc(t: ^testing.T) {
	body := `{"version":99,"threads":{"shape":"of tomorrow"},"rows":7}`
	for kind in Store_Kind {
		dir := store_test_dir("newer", {{"f.json", body}})
		defer os.remove_all(dir)
		path := fmt.tprintf("%s/f.json", dir)
		root, st := store_open(kind, path)
		testing.expectf(t, root == nil && st == .Newer, "%v: %v", kind, st)
		testing.expectf(t, !store_save(path, "{}"), "%v: saved over", kind)
		testing.expect_value(t, read_file(dir, "f.json"), body)
		testing.expect_value(t, file_count(dir), 1)
		// Updated (the file is as this version writes it): saved again.
		_ = os.write_entire_file(path, transmute([]u8)fmt.tprintf(`{{"version":%d,"rows":[],"providers":{{}}}}`, STORE_VERSION[kind]))
		_, st = store_open(kind, path)
		testing.expectf(t, st == .Ok && store_save(path, "{}"), "%v: still held", kind)
	}
}

// The owners themselves: a launch that changes things and saves.
@(private = "file")
owners_launch :: proc(dir: string) -> (state: Store_Read) {
	app := fam_app_make()
	defer fam_app_free(app)
	ui_path, layout_path, state_path := fmt.tprintf("%s/ui-state.json", dir), fmt.tprintf("%s/layout.json", dir), fmt.tprintf("%s/state.json", dir)
	app.ui_view.path = ui_path
	if root, _ := store_open(.Ui_State, ui_path); root != nil do ui_view_from_json(&app.ui_view, root)
	if root, _ := store_open(.Layout, layout_path); root != nil do layout_restore(app, root)
	o := make(json.Object, allocator = context.temp_allocator)
	o["title"] = json.String("new")
	id := layout_make_terminal(app, o)
	_ = ui_view_put(&app.ui_view, id, {settled_at = 5})
	sb := strings.builder_make(context.temp_allocator)
	ui_view_serialize(app, &sb)
	ui_job := Ui_View_Write_Job{ui_path, transmute([]u8)strings.clone(strings.to_string(sb), context.temp_allocator)}
	strings.builder_reset(&sb)
	layout_serialize(app, &sb)
	layout_job := Layout_Write_Job{layout_path, sb.buf[:]}

	on_thread :: proc(work: proc "c" (_: rawptr), job: rawptr) { // it clears its thread's scratch memory
		T :: struct {work: proc "c" (_: rawptr), job: rawptr}
		x := T{work, job}
		th := thread.create_and_start_with_data(&x, proc(p: rawptr) {
			x := (^T)(p)
			x.work(x.job)
		})
		thread.destroy(th)
	}
	on_thread(ui_view_write_work, &ui_job)
	on_thread(layout_write_work, &layout_job)

	st := Store_State{prefs = store_prefs_default()}
	defer store_state_destroy(&st)
	state = store_state_open(state_path, &st)
	st.prefs.sounds_on = !st.prefs.sounds_on
	_ = store_state_save_atomic(state_path, &st)
	return
}

@(test)
test_store_newer_state_layout_and_ui_state_survive_a_launch :: proc(t: ^testing.T) {
	NEWER := [][2]string{
		{"state.json", `{"version":99,"prefs":{"hue":1},"threads":"moved to a folder"}`},
		{"layout.json", `{"version":99,"windows":[{}]}`},
		{"ui-state.json", `{"version":99,"threads":{"t-1":{"settled_at":1}}}`},
	}
	dir := store_test_dir("newer-owners", NEWER)
	defer os.remove_all(dir)
	testing.expect_value(t, owners_launch(dir), Store_Read.Newer)
	for f in NEWER do testing.expect_value(t, read_file(dir, f[0]), f[1])
	testing.expect_value(t, file_count(dir), 3)
}

// ── Files that can't be read ─────────────────────────────────────────────────

@(test)
test_store_broken_state_layout_and_ui_state_are_kept :: proc(t: ^testing.T) {
	BROKEN := [][2]string{
		{"state.json", `{"version":1,"threads":[{"id":"t-1","title":"cut o`},
		{"layout.json", "\x00\x00\x00\x00"},
		{"ui-state.json", `[1,2]`},
	}
	dir := store_test_dir("broken", BROKEN)
	defer os.remove_all(dir)
	testing.expect_value(t, owners_launch(dir), Store_Read.Corrupt)
	for f in BROKEN {
		testing.expect_value(t, read_file(dir, fmt.tprintf("%s.unreadable", f[0])), f[1])
		testing.expectf(t, strings.has_prefix(read_file(dir, f[0]), `{"version":`), "%s: a new one is saved", f[0])
	}
	s := Store_State{}
	defer store_state_destroy(&s)
	testing.expect(t, store_state_load(fmt.tprintf("%s/state.json", dir), &s) && s.prefs.onboarding_completed, "no welcome for someone who was here")

	// It breaks again: the first copy isn't written over.
	for f in BROKEN do _ = os.write_entire_file(fmt.tprintf("%s/%s", dir, f[0]), transmute([]u8)string("{again"))
	_ = owners_launch(dir)
	for f in BROKEN {
		testing.expect_value(t, read_file(dir, fmt.tprintf("%s.unreadable", f[0])), f[1])
		testing.expect_value(t, read_file(dir, fmt.tprintf("%s.unreadable-2", f[0])), "{again")
	}
}

@(test)
test_store_reading_never_moves_anything :: proc(t: ^testing.T) {
	dir := store_test_dir("look", {{"a.json", "{broken"}, {"b.json", `{"version":1,"splits":[]}`}})
	defer os.remove_all(dir)
	a, b := fmt.tprintf("%s/a.json", dir), fmt.tprintf("%s/b.json", dir)
	_, sa := store_read(.Layout, a)
	_, sb := store_read(.Layout, b)
	_, sc := store_read(.Layout, fmt.tprintf("%s/c.json", dir))
	testing.expect(t, sa == .Corrupt && sb == .Migrated && sc == .Missing)
	testing.expect_value(t, read_file(dir, "a.json"), "{broken")
	testing.expect_value(t, read_file(dir, "b.json"), `{"version":1,"splits":[]}`)
	testing.expect(t, store_may_write(a) && file_count(dir) == 2)
}

@(test)
test_store_file_that_cannot_be_opened_is_held :: proc(t: ^testing.T) {
	dir := store_test_dir("blocked", {{"state.json/inner", "x"}}) // a folder in its place
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/state.json", dir)
	_, st := store_open(.State, path)
	testing.expect_value(t, st, Store_Read.Blocked)
	testing.expect(t, !store_save(path, "{}"))
	testing.expect_value(t, read_file(dir, "state.json/inner"), "x")
}

@(test)
test_store_diri1_marker_that_cannot_be_read_imports_nothing_again :: proc(t: ^testing.T) {
	dir := store_test_dir("marker", {{"diri1_import.json", "{cut"}})
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/diri1_import.json", dir)
	for launch in 0 ..< 2 {
		m := diri1_marker_load(path)
		defer diri1_marker_destroy(&m)
		testing.expectf(t, m.prefs && m.font_family && m.layout && m.window && m.notes_rule == D1_NOTES_RULE, "launch %d: 1.0's settings would come over again", launch)
	}
	testing.expect_value(t, read_file(dir, "diri1_import.json.unreadable"), "{cut")

	none := diri1_marker_load(fmt.tprintf("%s/none.json", dir))
	defer diri1_marker_destroy(&none)
	testing.expect(t, !none.prefs && !none.layout, "a first launch still imports")
}

// What it said about keeping folders isn't known any more: none are removed, where the default would.
@(test)
test_store_worktree_rules_that_cannot_be_read_remove_nothing :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	was := g_test_data_dir
	defer g_test_data_dir = was
	for body in ([]string{`{"version":1,"rules":{"on_me`, `{"version":99,"rules":[]}`}) {
		dir := store_test_dir("wtc", {{"worktree-cleanup.json", body}})
		defer os.remove_all(dir)
		g_test_data_dir = dir
		d: Daemon
		wtc_daemon_boot(&d, true)
		testing.expect_value(t, g_wtc.config.rules, Wtc_Rules{})
		wtc_daemon_shutdown()
		kept := read_file(dir, "worktree-cleanup.json") == body || read_file(dir, "worktree-cleanup.json.unreadable") == body
		testing.expect(t, kept, body)
	}
}

// ── Settings ─────────────────────────────────────────────────────────────────

@(test)
test_store_prefs_are_in_range_once_read :: proc(t: ^testing.T) {
	read :: proc(body: string) -> (s: Store_State) {
		_ = store_state_parse_json(transmute([]u8)body, &s)
		return
	}
	good := read(`{"version":1,"prefs":{"theme_preset":5,"sidebar_side":1,"size_tier":1,"locale":2,"followup_mode":1,"ui_zoom":1.3,"sidebar_width":300}}`)
	defer store_state_destroy(&good)
	g := good.prefs
	testing.expect(t, int(g.theme_preset) == 5 && g.sidebar_side == .Right && g.size_tier == .Compact && g.locale == .ZH && g.followup_mode == .Steer)
	testing.expect(t, abs(g.ui_zoom - 1.3) < 0.001 && g.sidebar_width == 300)

	good_ja := read(`{"version":1,"prefs":{"locale":3}}`)
	defer store_state_destroy(&good_ja)
	testing.expect_value(t, good_ja.prefs.locale, Locale.JA)
	good_ko := read(`{"version":1,"prefs":{"locale":4}}`)
	defer store_state_destroy(&good_ko)
	testing.expect_value(t, good_ko.prefs.locale, Locale.KO)

	good_default := read(`{"version":1}`)
	defer store_state_destroy(&good_default)
	wild := read(`{"version":1,"prefs":{"theme_preset":6,"sidebar_side":-1,"size_tier":9,"locale":5,"followup_mode":2,"ui_zoom":9,"sidebar_width":5}}`)
	defer store_state_destroy(&wild)
	w, def := wild.prefs, good_default.prefs
	testing.expect(t, w.theme_preset == def.theme_preset && w.sidebar_side == def.sidebar_side && w.size_tier == def.size_tier && w.locale == def.locale && w.followup_mode == def.followup_mode)
	testing.expect(t, w.ui_zoom == UI_ZOOM_MAX && w.sidebar_width == SIDEBAR_WIDTH_MIN)
	zero := read(`{"version":1,"prefs":{"ui_zoom":0,"sidebar_width":900}}`)
	defer store_state_destroy(&zero)
	testing.expect(t, zero.prefs.ui_zoom == 1 && zero.prefs.sidebar_width == SIDEBAR_WIDTH_MAX)
}

@(test)
test_store_thread_points_into_its_groups :: proc(t: ^testing.T) {
	s: Store_State
	defer store_state_destroy(&s)
	testing.expect(t, store_state_parse_json(transmute([]u8)string(`{"version":1,"groups":[{"name":"a","path":"/a"}],"threads":[{"id":"t-1","group_idx":0},{"id":"t-2","group_idx":1},{"id":"t-3","group_idx":-7},{"id":"t-4","group_idx":-1}]}`), &s))
	if !testing.expect_value(t, len(s.threads), 4) do return
	for want, i in ([4]int{0, -1, -1, -1}) do testing.expect_value(t, s.threads[i].group_idx, want)
}

// ── Saying so ────────────────────────────────────────────────────────────────

@(test)
test_store_problem_words :: proc(t: ^testing.T) {
	testing.expect_value(t, store_problem_text(.Corrupt, "layout.json.unreadable-2", .EN), "layout.json couldn't be read. It's kept as layout.json.unreadable-2.")
	testing.expect_value(t, store_problem_text(.Blocked, "state.json", .EN), "state.json couldn't be opened. Changes to it won't be kept.")
	for loc in Locale do for is in Store_Problem do testing.expect(t, !strings.contains(store_problem_text(is, "a.json.unreadable", loc), "%"))

	// The daemon's reach the app next to the state.
	store_problem_note(.Corrupt, "/x/store-words.json.unreadable")
	store_problem_note(.Corrupt, "/x/store-words.json.unreadable")
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"state"`)
	store_problems_write(&sb)
	strings.write_byte(&sb, '}')
	v, err := json.parse(sb.buf[:], allocator = context.temp_allocator)
	if !testing.expect(t, err == .None, strings.to_string(sb)) do return
	testing.expect_value(t, strings.count(strings.to_string(sb), `{"file":"store-words.json.unreadable","is":"unreadable"}`), 1)
	store_problems_take(v.(json.Object)) // known already
	testing.expect(t, !strings.contains(strings.to_string(sb), "unsaved"), "only while something can't be saved")
	for loc in Locale do for is in ([]Save_Trouble{.Full, .Blocked}) do testing.expect(t, len(save_trouble_text(is, loc)) > 0)
	again := strings.builder_make(context.temp_allocator)
	store_problems_write(&again)
	testing.expect_value(t, strings.count(strings.to_string(again), "store-words"), 1)
}

// The line at the top of the window, headless:
// odin test ... -define:STORE_PNG_OUT=<dir> -define:ODIN_TEST_NAMES=diri.test_store_notice_png
STORE_PNG_OUT :: #config(STORE_PNG_OUT, "")

@(test)
test_store_notice_png :: proc(t: ^testing.T) {
	when STORE_PNG_OUT == "" do return
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	os.make_directory(STORE_PNG_OUT)
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	W, H :: f32(760), f32(274)
	for loc in Locale do for dark in ([2]bool{false, true}) {
		th := theme_build(.Neutral, dark, false)
		dl := Draw_List{quads = quads, cap = qcap, count = 0}
		draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
		for is, i in Store_Problem do notice_capsule_draw(&dl, &th, Rect{0, 0, W, H}, 24 + f32(i) * 49, store_problem_text(is, is == .Corrupt ? "layout.json.unreadable" : "state.json", loc), 8)
		for is, i in ([]Save_Trouble{.Full, .Blocked}) do notice_capsule_draw(&dl, &th, Rect{0, 0, W, H}, 24 + f32(len(Store_Problem) + i) * 49, save_trouble_text(is, loc), 8)
		bg := th.surfaces[0]
		bg[3] = 1
		path := fmt.tprintf("%s/notice-%v%s.png", STORE_PNG_OUT, loc, dark ? "-dark" : "")
		testing.expectf(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), "render %s", path)
	}
}
