package onboarding

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import diri "../../diri-odin/src"

// Fixture homes live under build/ (git-ignored): discovery ignores /tmp and /var/folders paths.
// Fixture homes go under the scratch HOME that `build.sh --test` sets (its real path, so it is
// not a /tmp or /var/folders path, which discovery skips as temporary).
@(private = "file")
test_home :: proc(tag: string) -> string {
	base, _ := os.lookup_env("HOME", context.temp_allocator)
	h := fmt.aprintf("%s/test-home-%s-%d", base, tag, os.get_pid())
	remove_tree(h)
	mkdir_all(h)
	return h
}

remove_tree :: proc(path: string) {
	if !os.exists(path) do return
	if entries, err := os.read_all_directory_by_path(path, context.temp_allocator); err == nil {
		for e in entries {
			if e.type == .Directory do remove_tree(e.fullpath)
			else do os.remove(e.fullpath)
		}
	}
	os.remove(path)
}

File_Stamp :: struct {
	size:  i64,
	mtime: i64,
}

@(private = "file")
walk :: proc(dir: string, out: ^map[string]File_Stamp) {
	entries, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil do return
	defer os.file_info_slice_delete(entries, context.allocator)
	for e in entries {
		if e.type == .Directory {
			out[strings.clone(e.fullpath)] = {}
			walk(e.fullpath, out)
		} else {
			out[strings.clone(e.fullpath)] = {e.size, e.modification_time._nsec}
		}
	}
}

@(private = "file")
free_stamps :: proc(m: ^map[string]File_Stamp) {
	for k in m do delete(k)
	delete(m^)
}

@(test)
test_result_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	c := choices_default()
	c.preset = .Nord
	c.mode = .Light
	c.sidebar_right = true
	c.compact = true
	c.locale = .ZH
	c.start_in = .Terminal
	c.computer_use = .Set_Up
	// A theme made in Odin's editor: its own store builds the entry.
	st := new(diri.Theme_Store, context.temp_allocator)
	seed := diri.seed_default()
	seed.mode = .Light
	seed.count = 2
	seed.pts[1] = {0.55, 0.3}
	idx := diri.themes_upsert(st, -1, "Harbor \"blue\"", seed, false)
	testing.expect(t, idx == 0)
	c.custom_theme = st.items[0]
	c.custom_count = 1
	c.custom = true

	plan: Plan
	body := result_json(&c, &plan, true, 1765000000, context.temp_allocator)
	_, perr := json.parse(transmute([]u8)body, allocator = context.temp_allocator)
	testing.expectf(t, perr == nil, "result.json must be valid JSON: %v\n%s", perr, body)

	back := choices_default()
	testing.expect(t, result_parse(transmute([]u8)body, &back))
	testing.expect_value(t, back.preset, diri.Theme_Preset.Nord)
	testing.expect_value(t, back.mode, diri.Theme_Mode.Light)
	testing.expect(t, back.sidebar_right && back.compact)
	testing.expect_value(t, back.locale, diri.Locale.ZH)
	testing.expect_value(t, back.start_in, Start_In.Terminal)
	testing.expect_value(t, back.computer_use, Cu_Choice.Set_Up)
	testing.expect(t, back.custom && back.custom_count == 1)
	testing.expect_value(t, diri.custom_theme_name(&back.custom_theme), "Harbor \"blue\"")
	testing.expect_value(t, back.custom_theme.seed.count, 2)
	testing.expect_value(t, back.custom_theme.seed.mode, diri.Theme_Mode.Light)
	testing.expect_value(t, string(back.custom_theme.id[:back.custom_theme.id_len]), string(c.custom_theme.id[:c.custom_theme.id_len]))
}

// The prefs object is Odin's own Store_Prefs JSON: Odin's parser reads every value back.
@(test)
test_result_prefs_match_odin_store :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	c := choices_default()
	c.preset = .Gruvbox
	c.mode = .Dark
	c.sidebar_right = true
	c.compact = true
	c.locale = .ES
	plan: Plan
	body := result_json(&c, &plan, true, 1, context.temp_allocator)
	v, _ := json.parse(transmute([]u8)body, allocator = context.temp_allocator)
	root := v.(json.Object)
	testing.expect_value(t, diri.json_obj_int(root, "version", 0), RESULT_VERSION)
	testing.expect(t, diri.json_obj_bool(root, "completed", false))
	p: diri.Store_Prefs
	diri.store_prefs_from_json(root["prefs"].(json.Object), &p)
	testing.expect_value(t, p.theme_preset, int(diri.Theme_Preset.Gruvbox))
	testing.expect(t, p.dark_mode && !p.theme_auto)
	testing.expect_value(t, p.sidebar_side, 1)
	testing.expect_value(t, p.size_tier, 1)
	testing.expect_value(t, p.locale, int(diri.Locale.ES))
	testing.expect_value(t, p.theme_id, "")
	testing.expect_value(t, diri.json_obj_str(root, "start_in", ""), "chat")
	testing.expect_value(t, diri.json_obj_str(root, "computer_use", "x"), "")
	_, is_null := root["custom_theme"].(json.Null)
	testing.expect(t, is_null, "no custom theme is null")

	// Auto appearance on a built-in: theme_auto, as Odin's Settings writes it.
	c.mode = .Auto
	body = result_json(&c, &plan, false, 1, context.temp_allocator)
	v, _ = json.parse(transmute([]u8)body, allocator = context.temp_allocator)
	diri.store_prefs_from_json(v.(json.Object)["prefs"].(json.Object), &p)
	testing.expect(t, p.theme_auto)
	delete(p.theme_id)
}

@(test)
test_importers_dry_run_fixture :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := test_home("import")
	defer { remove_tree(home); delete(home) }
	make_fixture(home)

	p := plan_scan(home)
	defer plan_destroy(&p)

	// Diri 1.0: two projects, four sessions (one archived), one host, two notes.
	testing.expect_value(t, len(p.diri1.projects), 2)
	testing.expect_value(t, len(p.diri1.sessions), 4)
	archived := 0
	for s in p.diri1.sessions do if s.archived do archived += 1
	testing.expect_value(t, archived, 1)
	testing.expect_value(t, len(p.diri1_hosts), 1)
	testing.expect_value(t, p.diri1_hosts[0], "ana@devbox")
	testing.expect_value(t, len(p.diri1_notes), 2)

	// History: api (2 Claude), website (1 Claude), diri (1 Codex); the deleted folder is dropped.
	testing.expect(t, p.history != nil)
	testing.expect_value(t, p.history.project_count, 3)
	names: [dynamic]string
	names.allocator = context.temp_allocator
	for i in 0 ..< p.history.project_count do append(&names, diri.project_name(&p.history.projects[i]))
	for want in ([3]string{"acme/api", "acme/website", "acme/diri"}) {
		found := false
		for n in names do if n == want do found = true
		testing.expectf(t, found, "history project %s missing from %v", want, names[:])
	}
	testing.expect_value(t, p.history_convs, 4)

	// herdr: two panes in one workspace; the Claude one resumes its conversation.
	testing.expect_value(t, len(p.herdr), 2)
	testing.expect_value(t, p.herdr_spaces, 1)
	testing.expect_value(t, p.herdr[0].agent, "claude")
	testing.expect_value(t, p.herdr[0].resume_id, "0b6f2c1e-7a3d-4c55-9e1f-2a4b6c8d0e1f")
	testing.expect_value(t, p.herdr[1].agent, "")
	testing.expect_value(t, p.herdr[1].label, "server")

	// The plan as result.json carries it, and only for sources left on.
	sb := strings.builder_make(context.temp_allocator)
	plan_json(&sb, &p, {.Diri1 = true, .History = false, .Herdr = true})
	out := strings.to_string(sb)
	v, err := json.parse(transmute([]u8)out, allocator = context.temp_allocator)
	testing.expectf(t, err == nil, "plan JSON invalid: %v", err)
	o := v.(json.Object)
	_, has_d1 := o["diri1"]
	_, has_hist := o["history"]
	_, has_herdr := o["herdr"]
	testing.expect(t, has_d1 && !has_hist && has_herdr)
	testing.expect(t, strings.contains(out, `"resume_id":"550e8400-e29b-41d4-a716-446655440000"`))
	testing.expect(t, strings.contains(out, `"agent":"codex"`))
}

@(test)
test_herdr_tabless_and_empty_home :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := test_home("herdr")
	defer { remove_tree(home); delete(home) }
	mkdir_all(fmt.tprintf("%s/code/x", home))
	mkdir_all(fmt.tprintf("%s/.config/herdr/sessions/work", home))
	_ = os.write_entire_file(fmt.tprintf("%s/.config/herdr/sessions/work/session.json", home), transmute([]u8)fmt.tprintf(
		`{{"version":2,"workspaces":[{{"custom_name":"x","panes":{{"3":{{"cwd":"%s/code/x","agent_name":"codex"}},"4":{{"cwd":"relative/bad"}}}}}}]}}`, home))
	p := plan_scan(home)
	defer plan_destroy(&p)
	testing.expect_value(t, len(p.herdr), 1)
	testing.expect_value(t, p.herdr[0].agent, "codex")
	testing.expect_value(t, p.herdr[0].resume_id, "")
	testing.expect(t, !plan_found(&p, .Diri1) && !plan_found(&p, .History))

	empty := test_home("empty")
	defer { remove_tree(empty); delete(empty) }
	q := plan_scan(empty)
	defer plan_destroy(&q)
	testing.expect(t, !plan_any(&q))
	sb := strings.builder_make(context.temp_allocator)
	plan_json(&sb, &q, {.Diri1 = true, .History = true, .Herdr = true})
	testing.expect_value(t, strings.to_string(sb), "{}")
}

// The whole program against a scratch HOME: scan, lay out and draw every section and scene,
// open and commit the theme editor, write the result. Afterwards the only new or changed files
// are under <home>/.diri-onboarding, and the fixture's sources are byte-for-byte untouched.
@(test)
test_writes_only_under_onboarding_dir :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := test_home("writes")
	defer { remove_tree(home); delete(home) }
	make_fixture(home)
	saved_home, _ := os.lookup_env("HOME", context.temp_allocator)
	os.set_env("HOME", home)
	defer os.set_env("HOME", saved_home)

	before := make(map[string]File_Stamp)
	defer free_stamps(&before)
	walk(home, &before)

	app_setup(home)
	g.headless = true
	g.plan = plan_scan(home)
	g.plan_ready = true
	testing.expect(t, diri.diri_os_headless_init(2.0, 1.0), "Metal headless")
	qcap: i32
	quads := diri.diri_os_headless_quad_buf(&qcap)
	frame_n :: proc(quads: [^]diri.Quad, qcap: i32, events: []diri.Event, n: int) -> i32 {
		count: i32
		for _ in 0 ..< n {
			dl := diri.Draw_List{quads = quads, cap = qcap}
			ime: [4]f32
			_ = app_frame(&dl, events, 1180, 780, 1.0 / 60, &ime)
			count = dl.count
		}
		return count
	}
	// The intro, played to the end.
	g.intro_on = true
	for g.intro_on do _ = frame_n(quads, qcap, nil, 1)
	// Every chapter in both appearances, through the real frame.
	for mode in ([2]diri.Theme_Mode{.Dark, .Light}) {
		for s in Section {
			g.choices.mode = mode
			set_section(s)
			for k in 0 ..< 4 {
				g.scene_t = SCENE_KEYS[scene_for(s)][k]
				n := frame_n(quads, qcap, nil, 20)
				testing.expect(t, n > 50 && n < qcap, "page draws within the quad budget")
			}
			testing.expect_value(t, diri.theme_editor_is_open(), s == .Look)
		}
	}
	// Presets and your theme are either/or: a preset shows no editor; "Your theme" makes one from
	// the last preset and reveals the editor; picking a preset again keeps it but doesn't use it.
	set_section(.Look)
	activate(ID_SWATCH + 1)
	_ = frame_n(quads, qcap, nil, 30)
	testing.expect(t, !g.choices.custom && g.choices.custom_count == 0)
	testing.expect(t, g.editor_vis.h == 0, "no editor under a preset")
	activate(ID_SWATCH_CUSTOM)
	_ = frame_n(quads, qcap, nil, 30)
	testing.expect(t, g.choices.custom && g.choices.custom_count == 1)
	testing.expect(t, g.editor_vis.h > 0, "editor revealed for your theme")
	testing.expect(t, diri.g_te.seed.grain > 0 && diri.g_te.seed.intensity >= LOOK_INTENSITY_MIN, "sliders start visible")
	before_drag := g.choices.custom_theme.seed
	v := g.editor_vis
	x0 := v.x + 12 + diri.g_te.seed.pts[0][0] * (v.w - 24)
	y0 := v.y + 10 + (1 - diri.g_te.seed.pts[0][1]) * diri.TE_CANVAS_H
	_ = frame_n(quads, qcap, {{kind = .Mouse_Down, x = x0, y = y0}}, 1)
	_ = frame_n(quads, qcap, {{kind = .Mouse_Move, x = v.x + 40, y = v.y + 60}}, 1)
	_ = frame_n(quads, qcap, {{kind = .Mouse_Up, x = v.x + 40, y = v.y + 60}}, 1)
	testing.expect(t, g.choices.custom_theme.seed.pts[0] != before_drag.pts[0], "dragging edits your theme")
	activate(ID_SWATCH + 2)
	_ = frame_n(quads, qcap, nil, 30)
	testing.expect(t, !g.choices.custom && g.choices.preset == .Catppuccin && g.choices.custom_count == 1)
	activate(ID_SWATCH_CUSTOM)
	_ = frame_n(quads, qcap, nil, 30)
	testing.expect(t, g.choices.custom)
	go_chapter(1)
	_ = frame_n(quads, qcap, nil, 2)
	testing.expect(t, !diri.theme_editor_is_open())
	testing.expect(t, len(diri.custom_theme_name(&g.choices.custom_theme)) > 0)

	testing.expect(t, result_write(g.ob_dir, &g.choices, &g.plan, true))
	data, rerr := os.read_entire_file_from_path(fmt.tprintf("%s/.diri-onboarding/result.json", home), context.temp_allocator)
	testing.expect(t, rerr == nil)
	back := choices_default()
	testing.expect(t, result_parse(data, &back) && back.custom)

	after := make(map[string]File_Stamp)
	defer free_stamps(&after)
	walk(home, &after)
	allowed := fmt.tprintf("%s/.diri-onboarding", home)
	for path, st in after {
		old, existed := before[path]
		if existed && old == st do continue
		testing.expectf(t, strings.has_prefix(path, allowed), "wrote outside ~/.diri-onboarding: %s", path)
	}
	for path in before {
		_, still := after[path]
		testing.expectf(t, still, "removed %s", path)
	}
	testing.expect(t, !os.exists(fmt.tprintf("%s/.diri-odin", home)), "never creates ~/.diri-odin")
	plan_destroy(&g.plan)
}
