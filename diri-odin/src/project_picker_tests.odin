package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// The new-chat project menu through the real app_frame, in a scratch HOME with made-up projects
// and a made-up folder index. -define:MARK_PNG_OUT=<dir> also writes PNGs (and Settings').

@(private = "file")
PT_W :: f32(1180)
@(private = "file")
PT_H :: f32(760)

@(private = "file")
g_pt: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	h:     f32,
}

@(private = "file")
pt_frame :: proc(events: ..Event) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), PT_W, g_pt.h, 1.0 / 60, g_pt.quads, g_pt.qcap, &g_pt.qc, &g_pt.bg, &dark, &ime)
}

@(private = "file")
pt_settle :: proc(n := 30) {
	for _ in 0 ..< n do pt_frame()
}

@(private = "file")
pt_text :: proc(s: string) -> Event {
	ev := Event{kind = .Text, text_len = i32(len(s))}
	copy(ev.text[:], s)
	return ev
}

@(private = "file")
pt_key :: proc(k: Key_Code, mods: u32 = 0) -> Event {
	return Event{kind = .Key_Down, key = k, mods = mods}
}

@(private = "file")
pt_click :: proc(x, y: f32) {
	pt_frame(Event{kind = .Mouse_Move, x = x, y = y})
	pt_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	pt_frame(Event{kind = .Mouse_Up, x = x, y = y})
}

// Clicks down the middle of the window until the pill opens its menu.
@(private = "file")
pt_open :: proc() -> (x, y: f32, ok: bool) {
	if g_pp.trigger.w > 0 && !pp_is_open(&g_app) {
		x, y = g_pp.trigger.x + g_pp.trigger.w * 0.5, g_pp.trigger.y + 12
		pt_click(x, y)
		if pp_is_open(&g_app) do return x, y, true
	}
	lay := compute_shell_layout(PT_W, g_pt.h, g_app.sidebar_side, g_app.sidebar_width, 1.0, 0.0)
	x = (lay.sidebar_full_w + PT_W) * 0.5
	for y = 60; y < g_pt.h - 60; y += 10 {
		pt_click(x, y)
		if pp_is_open(&g_app) do return x, y, true
	}
	return
}

@(private = "file")
pt_shot :: proc(name: string) {
	when MARK_PNG_OUT != "" {
		os.make_directory(MARK_PNG_OUT)
		path := fmt.tprintf("%s/%s.png", MARK_PNG_OUT, name)
		bg := g_pt.bg
		bg[3] = 1
		if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), g_pt.qc, PT_W, g_pt.h, &bg[0]) do fmt.eprintln("render failed:", path)
	}
}

@(private = "file")
pt_labels :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< g_pp.row_count {
		if i > 0 do strings.write_string(&b, ", ")
		strings.write_string(&b, pp_row_label(g_pp.rows[i]))
	}
	return strings.to_string(b)
}

@(private = "file")
pt_roving :: proc() -> int {
	top, ok := behavior_top_overlay(&g_app.beh)
	return ok ? int(top.roving_index) : -1
}

@(private = "file")
pt_group :: proc() -> string {
	g := g_app.new_chat_group
	return g >= 0 ? group_label(&g_app.groups[g], .EN) : ""
}

@(private = "file")
PT_PROJECTS := [?]string{
	"lantern", "harborview", "quill", "tidepool", "marmalade", "northwind-api", "pebble", "sundial", "cartographer",
	"driftwood", "ember", "foxglove", "granite", "hopscotch", "inkwell", "juniper", "kestrel", "larkspur", "mosaic", "nimbus", "orchard",
}

@(test)
test_project_picker_filter :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/project-picker-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer { wl_remove_tree(home); delete(home) }
	os.set_env("HOME", home)
	dir := fmt.aprintf("%s/.diri-odin", home) // outlives the frames' temp resets
	g_test_data_dir = dir // recents are saved here, not in the folder other tests share
	defer { g_test_data_dir = ""; delete(dir) }
	_ = os.make_directory_all(dir)

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"version":1,"prefs":{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5"},"groups":[`)
	for p, i in PT_PROJECTS {
		if i > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"name":"%s","path":"%s/code/%s"}}`, p, home, p)
	}
	strings.write_string(&b, `],"threads":[]}`)
	path := fmt.tprintf("%s/state.json", dir)
	if !testing.expect(t, os.write_entire_file(path, b.buf[:]) == nil, "fixture written") do return

	saved_folders := g_folders
	saved_pattern := g_mark_pattern
	g_folders = {}
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		folder_index_destroy(&g_folders.index)
		for r in g_folders.recents do delete(r)
		delete(g_folders.recents)
		g_folders = saved_folders
		delete(g_pp.cands)
		delete(g_pp.matched)
		g_pp = {}
		g_mark_pattern = saved_pattern
		g_app.beh = {}
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
	}
	// An index as ⌘P has it, loaded and fresh: nothing scans the disk here.
	g_folders.load_tried = true
	g_folders.index.root = strings.clone(home)
	g_folders.index.built_unix = diri_now_unix()
	folder_index_add(&g_folders.index, home, 0, FOLDER_REPO_NONE, 0)
	for f in ([?]string{"code", "code/lantern-docs", "sketches", "sketches/paper-lantern", "sketches/harbor-map"}) {
		full := fmt.tprintf("%s/%s", home, f)
		_ = os.make_directory_all(full)
		folder_index_add(&g_folders.index, full, u8(1 + strings.count(f, "/")), FOLDER_REPO_NONE, 0)
	}

	// A folder picked before and deleted since is not offered.
	g_folders.recents_ready = true
	append(&g_folders.recents, fmt.aprintf("%s/sketches/harbor-mural", home))

	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state), "fixture loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.onboarding.disc.scanned = true // nothing found on this Mac
	if !testing.expect(t, diri_os_headless_init(f32(MARK_PNG_SCALE), 1.0), "Metal headless") do return
	g_pt.quads = diri_os_headless_quad_buf(&g_pt.qcap)
	g_pt.h = PT_H
	start_new_chat_home(&g_app, 3)
	pt_settle()

	// Text in the composer, the caret in the middle of it.
	DRAFT :: "Draw the coast in two passes"
	pt_frame(pt_text(DRAFT))
	for _ in 0 ..< 6 do pt_frame(pt_key(.Left))
	caret := field_cursor(&g_app.composer_field)
	draft_kept :: proc(t: ^testing.T, caret: int, what: string, loc := #caller_location) {
		testing.expectf(t, field_str(&g_app.composer_field) == DRAFT, "%s: composer holds %q", what, field_str(&g_app.composer_field), loc = loc)
		testing.expectf(t, field_cursor(&g_app.composer_field) == caret, "%s: caret moved", what, loc = loc)
	}

	px, py, opened := pt_open()
	if !testing.expect(t, opened, "the pill opens the menu") do return
	pt_settle()
	testing.expect_value(t, g_app.beh.focused_id, ID_PROJECT_FILTER)
	testing.expect_value(t, g_pp.row_count, len(PT_PROJECTS) + 2) // every project is listed
	testing.expect_value(t, pt_roving(), 5) // tidepool, the current one
	pop := pp_popup_rect()
	testing.expectf(t, pop.y >= 0 && pop.y + pop.h <= PT_H, "inside the window: %v", pop)
	top_y := pop.y
	draft_kept(t, caret, "opened")
	pt_shot("picker-dark-all")

	// Typing goes to the field, and finds projects before other folders.
	pt_frame(pt_text("lan"), pt_text("t"))
	testing.expect_value(t, pt_labels(), "lantern, lantern-docs, paper-lantern")
	testing.expect_value(t, pt_roving(), 0)
	testing.expect_value(t, pp_popup_rect().y, top_y)
	draft_kept(t, caret, "typed")
	pt_settle(4)
	pt_shot("picker-dark-filtered")

	// ⌘X with nothing selected, and undo, stay in the field.
	pt_frame(pt_key(.X, MOD_CMD))
	pt_frame(pt_key(.Z, MOD_CMD | MOD_SHIFT))
	draft_kept(t, caret, "⌘X and ⌘⇧Z")

	// Nothing matches: "Choose folder..." is still there, and is what Return would pick.
	for g_pp.field.len > 0 do pt_frame(pt_key(.Backspace))
	pt_frame(pt_text("zzqx"))
	testing.expect_value(t, g_pp.row_count, 0)
	testing.expect_value(t, pt_roving(), 0)
	testing.expect(t, rect_contains(pp_popup_rect(), pp_row_rect(0).x + 4, pp_row_rect(0).y + 4))
	pt_settle(4)
	pt_shot("picker-dark-empty")

	// Esc closes, and typing goes to the composer again.
	pt_frame(pt_key(.Escape))
	testing.expect(t, !pp_is_open(&g_app), "Esc closes")
	testing.expect_value(t, g_app.beh.focused_id, ID_COMPOSER_INPUT)
	testing.expect_value(t, pt_group(), "tidepool")
	draft_kept(t, caret, "Esc")

	// Arrows move and scroll; the end of the list is "Choose folder...".
	pt_click(px, py)
	testing.expect_value(t, g_pp.field.len, 0) // the last search is gone
	for _ in 0 ..< 12 do pt_frame(pt_key(.Down))
	testing.expect_value(t, pt_roving(), 17)
	row, list := pp_row_rect(17), pp_list_rect()
	testing.expectf(t, g_pp.scroll > 0 && row.y >= list.y - 1 && row.y + row.h <= list.y + list.h + 1, "row 16 at %v in %v", row, list)
	pt_frame(pt_key(.End))
	testing.expect_value(t, pt_roving(), g_pp.row_count)
	pt_settle(4)
	pt_shot("picker-dark-scrolled")
	pt_frame(Event{kind = .Scroll, x = list.x + 40, y = list.y + 40, dy = 4000})
	testing.expect_value(t, g_pp.scroll, f32(0))

	// Typing and Return in one frame pick what was typed.
	pt_frame(pt_text("quil"), pt_key(.Enter))
	testing.expect(t, !pp_is_open(&g_app), "Return picks")
	testing.expect_value(t, pt_group(), "quill")
	testing.expect_value(t, field_str(&g_app.composer_field), DRAFT)

	// "No project" by name, with a click.
	pt_click(px, py)
	pt_frame(pt_text("no pro"))
	testing.expect_value(t, pp_row_kind(g_pp.rows[0]), Project_Target_Kind.No_Project)
	r0 := pp_row_rect(0)
	pt_click(r0.x + 60, r0.y + 10)
	testing.expect_value(t, g_app.new_chat_group, -1)

	// A space is a local chat target, with no new project, even in a single space.
	_, _, opened = pt_open()
	testing.expect(t, opened)
	space_row := pp_row_rect(1)
	pt_click(space_row.x + 60, space_row.y + 10)
	testing.expect_value(t, new_session_project_label(&g_app), "Personal chat")
	testing.expect_value(t, g_app.group_count, len(PT_PROJECTS))
	testing.expect_value(t, field_str(&g_app.composer_field), DRAFT)

	// A folder that is not a project yet becomes one.
	_, _, opened = pt_open()
	testing.expect(t, opened)
	pt_frame(pt_text("harbor-m"))
	testing.expect_value(t, pt_labels(), "harbor-map")
	pt_frame(pt_key(.Enter))
	testing.expect_value(t, g_app.group_count, len(PT_PROJECTS) + 1)
	testing.expect_value(t, pt_group(), "harbor-map")
	testing.expect_value(t, field_str(&g_app.composer_field), DRAFT)

	// The pill closes it again; a short window still holds the whole menu.
	_, _, _ = pt_open()
	tr := g_pp.trigger
	pt_click(tr.x + tr.w * 0.5, tr.y + 12)
	testing.expect(t, !pp_is_open(&g_app), "the pill toggles")
	g_pt.h = 480
	pt_settle(4)
	g_pp.trigger = {}
	_, _, opened = pt_open()
	if testing.expect(t, opened, "opens in a short window") {
		pt_settle(4)
		pop = pp_popup_rect()
		testing.expectf(t, pop.y >= 0 && pop.y + pop.h <= 480 && pp_list_rect().h >= 60, "fits 480 pt: %v", pop)
		pt_shot("picker-dark-short-window")
		pt_frame(pt_key(.Escape))
	}
	g_pt.h = PT_H

	when MARK_PNG_OUT != "" {
		g_app.dark_mode = false
		g_pp.trigger = {}
		start_new_chat_home(&g_app, 3)
		pt_settle()
		_, _, _ = pt_open()
		pt_settle()
		pt_shot("picker-light-all")
		pt_frame(pt_text("lant"))
		pt_settle(4)
		pt_shot("picker-light-filtered")
		pt_frame(pt_text("zzqx"))
		pt_settle(4)
		pt_shot("picker-light-empty")
		pt_frame(pt_key(.Escape))
	}

	// Settings › Appearance: one click on a pattern picks it for every working mark.
	g_app.settings_tab = .Appearance
	for dark in ([2]bool{true, false}) {
		g_app.dark_mode = dark
		pt_frame(pt_key(.Comma, MOD_CMD))
		pt_settle()
		sg := compute_settings_geom(&g_app, PT_W, PT_H)
		wm_row := -1
		for ri in 0 ..< sg.row_count {
			if sg.row_kinds[ri] == .Working_Mark { wm_row = ri; break }
		}
		testing.expect(t, wm_row >= 0, "Appearance includes Working_Mark row")
		want := dark ? Mark_Pattern.Ripple : Mark_Pattern.Snake
		tile := mark_tile_rect(sg.row_sel_r[wm_row], want)
		pt_click(tile.x + 14, tile.y + 14)
		testing.expect_value(t, g_mark_pattern, want)
		p := app_build_prefs_snapshot(&g_app)
		testing.expect_value(t, p.working_mark, want)
		pt_settle(50)
		pt_shot(dark ? "settings-dark" : "settings-light")
		pt_frame(pt_key(.Escape))
	}
}

@(test)
test_project_picker_narrowing_parity :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved_folders := g_folders
	saved_pp := g_pp
	g_folders = {}
	g_pp = {}
	defer {
		folder_index_destroy(&g_folders.index)
		for r in g_folders.recents do delete(r)
		delete(g_folders.recents)
		g_folders = saved_folders
		delete(g_pp.cands)
		delete(g_pp.matched)
		g_pp = saved_pp
	}

	home := fmt.aprintf("%s/../build/test-homes/pp-narrow-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer { wl_remove_tree(home); delete(home) }

	rec_ok := fmt.aprintf("%s/recent-live", home)
	defer delete(rec_ok)
	_ = os.make_directory_all(rec_ok)
	rec_dead := fmt.aprintf("%s/recent-gone", home)
	defer delete(rec_dead)

	g_folders.load_tried = true
	g_folders.recents_ready = true
	g_folders.home = home
	g_folders.gen = 1
	g_folders.index.root = strings.clone(home)
	g_folders.index.built_unix = diri_now_unix()
	folder_index_add(&g_folders.index, home, 0, FOLDER_REPO_NONE, 0)

	// Populate a synthetic multi-depth folder tree with git repos and similar prefixes.
	roots := [?]string{"work", "personal", "archive", "sandbox", "tools"}
	subs := [?]string{"api", "app", "service", "gateway", "client", "worker", "docs", "scripts", "infra", "core"}
	for r in roots {
		rp := fmt.tprintf("%s/%s", home, r)
		folder_index_add(&g_folders.index, rp, 1, FOLDER_REPO_NONE, 0)
		for s, si in subs {
			sp := fmt.tprintf("%s/%s/%s", home, r, s)
			flags := u8(FOLDER_FLAG_GIT) if si % 2 == 0 else 0
			folder_index_add(&g_folders.index, sp, 2, FOLDER_REPO_NONE, flags)
			for k in 0 ..< 12 {
				lp := fmt.tprintf("%s/%s/%s/mod-%02d-src", home, r, s, k)
				folder_index_add(&g_folders.index, lp, 3, FOLDER_REPO_NONE, 0)
			}
		}
	}
	append(&g_folders.recents, strings.clone(rec_ok))
	append(&g_folders.recents, strings.clone(rec_dead))

	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.group_count = 2
	app.groups[0].name_len = copy(app.groups[0].name_buf[:], "api-main")
	app.groups[0].path_len = copy(app.groups[0].path_buf[:], fmt.tprintf("%s/work/api", home))
	app.groups[1].name_len = copy(app.groups[1].name_buf[:], "gateway")
	app.groups[1].path_len = copy(app.groups[1].path_buf[:], fmt.tprintf("%s/work/gateway", home))

	pp_open(app, Rect{40, 40, 140, 28}, 1200, 800)

	Row_Snap :: struct {
		kind:  Project_Target_Kind,
		label: string,
		path:  string,
		hl_n:  int,
	}
	snapshot_rows :: proc(alloc: runtime.Allocator) -> []Row_Snap {
		out := make([]Row_Snap, g_pp.row_count, alloc)
		for i in 0 ..< g_pp.row_count {
			r := g_pp.rows[i]
			out[i] = Row_Snap{
				kind  = pp_row_kind(r),
				label = strings.clone(pp_row_label(r), alloc),
				path  = strings.clone(pp_row_path(r), alloc),
				hl_n  = r.hl.n,
			}
		}
		return out
	}

	// Sequence exercises prefix typing, multi-token narrowing, backspace, clearing, middle edits, and gen bumps.
	Step :: struct {
		q:        string,
		bump_gen: bool,
	}
	steps := [?]Step{
		{"a", false},
		{"ap", false},
		{"api", false},
		{"api ", false},
		{"api m", false},
		{"api mod", false},
		{"api mod0", false},
		{"api mod", false}, // backspace
		{"api", false},     // backspace
		{"a", false},       // backspace
		{"", false},        // clear
		{"r", false},
		{"rec", false},
		{"recent", false},  // checks cached os.is_dir(recents): recent-live kept, recent-gone filtered
		{"work", true},     // index gen bump invalidates narrowing & recents cache
		{"work s", false},
		{"work sr", false},
		{"xwork sr", false}, // non-prefix edit
	}

	for st, si in steps {
		field_clear(&g_pp.field)
		if len(st.q) > 0 do _ = field_handle_event(&g_pp.field, pt_text(st.q))
		if st.bump_gen {
			g_folders.gen += 1
			extra := fmt.tprintf("%s/work/src-late", home)
			folder_index_add(&g_folders.index, extra, 2, FOLDER_REPO_NONE, FOLDER_FLAG_GIT)
		}
		pp_sync(app)
		narrowed := snapshot_rows(context.temp_allocator)

		// Compare against a fresh full unnarrowed build on the exact same state.
		saved_cache_valid := g_pp.cache_valid
		saved_cache_gen := g_pp.cache_gen
		saved_matched := make([]u32, len(g_pp.matched), context.temp_allocator)
		copy(saved_matched, g_pp.matched[:])

		g_pp.cache_valid = false
		g_pp.key = 0
		pp_sync(app)
		full := snapshot_rows(context.temp_allocator)

		testing.expectf(t, len(narrowed) == len(full), "step %d (%q): row count %d != %d", si, st.q, len(narrowed), len(full))
		for i in 0 ..< min(len(narrowed), len(full)) {
			testing.expectf(t, narrowed[i].kind == full[i].kind && narrowed[i].label == full[i].label && narrowed[i].path == full[i].path && narrowed[i].hl_n == full[i].hl_n,
				"step %d (%q) row %d: narrowed=%v full=%v", si, st.q, i, narrowed[i], full[i])
		}
		if st.q == "recent" {
			has_live, has_dead := false, false
			for r in narrowed {
				if r.path == rec_ok do has_live = true
				if r.path == rec_dead do has_dead = true
			}
			testing.expect(t, has_live, "existing recent folder offered")
			testing.expect(t, !has_dead, "deleted recent folder excluded")
		}

		// Restore narrowed cache state so the next step tests chained narrowing.
		g_pp.cache_valid = saved_cache_valid
		g_pp.cache_gen = saved_cache_gen
		clear(&g_pp.matched)
		append(&g_pp.matched, ..saved_matched)
	}
}
