package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Terminals as sessions (dterm_family.odin, term_family.odin, term_family_app.odin,
// term_inject.odin, term_live_turn.odin). The whole path with a daemon and a fake agent:
// scripts/term_family_e2e.py.

@(private = "file")
strs :: proc(argv: []cstring) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for a in argv do if a != nil do append(&out, string(a))
	return out[:]
}

@(private = "file")
has :: proc(list: []string, v: string) -> bool {
	for s in list do if s == v do return true
	return false
}

@(test)
test_term_inject_argv_and_retry :: proc(t: ^testing.T) {
	ts := term_session_create(80, 24)
	defer term_session_destroy(ts)
	term_inject_set_owner(ts, "dt0123456789abcdef", "/x/d.sock")
	full := term_inject_argv(ts, .Codex, {"/bin/codex", "resume", "019a"})
	testing.expect(t, full[len(full) - 1] == nil, "nil-terminated")
	a := strs(full)
	testing.expect_value(t, a[0], "/usr/bin/env")
	testing.expect(t, has(a, "DIRI_SESSION_ID=dt0123456789abcdef") && has(a, "DIRI_SOCKET=/x/d.sock"))
	at := -1
	for s, i in a do if s == "/bin/codex" do at = i
	testing.expect(t, at > 0 && a[at + 1] == "resume" && a[at + 2] == "019a", "the agent's own arguments stay first")
	testing.expect(t, has(a, "-c"), "Diri's tools")
	testing.expect(t, ts.inj.injected)

	// A plain shell keeps its arguments; it only learns which terminal it is in.
	sh := strs(term_inject_argv(ts, .Shell, {"/bin/zsh", "-l"}))
	testing.expect(t, sh[len(sh) - 2] == "/bin/zsh" && sh[len(sh) - 1] == "-l" && !has(sh, "-c"))
	testing.expect(t, !ts.inj.injected)

	inj := Term_Inject_State{injected = true}
	testing.expect(t, term_inject_should_retry(inj, 1, 0.4), "unknown option")
	testing.expect(t, term_inject_should_retry(inj, 2, 0.4))
	testing.expect(t, !term_inject_should_retry(inj, 0, 0.4), "a clean exit")
	testing.expect(t, !term_inject_should_retry(inj, 130, 0.4), "^C")
	testing.expect(t, !term_inject_should_retry(inj, 127, 0.4), "not installed")
	testing.expect(t, !term_inject_should_retry(inj, 1, 60), "it ran for a while")
	inj.typed = true
	testing.expect(t, !term_inject_should_retry(inj, 1, 0.4), "someone used it")
	testing.expect(t, !term_inject_should_retry({}, 1, 0.4), "nothing was added")
}

@(private = "file")
prompt_of :: proc(s: string, draft := 0) -> Fam_Prompt {
	ts := term_session_create(60, 16)
	defer term_session_destroy(ts)
	term_feed(ts, transmute([]u8)s)
	return fam_prompt_state(ts, draft)
}

@(test)
test_fam_prompt_state :: proc(t: ^testing.T) {
	testing.expect_value(t, prompt_of("hello\r\n"), Fam_Prompt.None)
	testing.expect_value(t, prompt_of("────\r\n❯ \r\n────"), Fam_Prompt.Empty)
	testing.expect_value(t, prompt_of("❯ \x1b[2mTry \"fix it\"\x1b[0m"), Fam_Prompt.Empty)
	testing.expect_value(t, prompt_of("❯ \x1b[7mT\x1b[0;2mry it\x1b[0m"), Fam_Prompt.Empty)
	testing.expect_value(t, prompt_of("› \x1b[38;2;120;120;120mAsk Codex\x1b[0m"), Fam_Prompt.Empty)
	testing.expect_value(t, prompt_of("› \x1b[38;2;120;120;120mAsk Codex\x1b[0m", 3), Fam_Prompt.Draft)
	testing.expect_value(t, prompt_of("❯ half a thought"), Fam_Prompt.Draft)
	testing.expect_value(t, prompt_of("Do you want to proceed?\r\n❯ 1. Yes\r\n  2. No"), Fam_Prompt.Menu)
	testing.expect_value(t, prompt_of("❯ 2. No"), Fam_Prompt.Menu)
	testing.expect_value(t, prompt_of("❯ old message\r\nanswer\r\n❯ "), Fam_Prompt.Empty) // the last one counts
}

@(test)
test_fam_input_and_messages :: proc(t: ^testing.T) {
	testing.expect(t, fam_input_submits("\r") && fam_input_submits("ls\r"))
	testing.expect(t, !fam_input_submits("\x1b[200~a\rb\x1b[201~"), "a pasted line break isn't Return")
	testing.expect(t, fam_input_submits("\x1b[200~a\rb\x1b[201~\r"))
	testing.expect_value(t, fam_draft_after(0, "héy"), 3)
	testing.expect_value(t, fam_draft_after(3, "\x7f"), 2)
	testing.expect_value(t, fam_draft_after(3, "\x15"), 0)
	testing.expect_value(t, fam_draft_after(3, "\x1b[C"), 3)
	testing.expect_value(t, fam_draft_after(0, "\x1b[200~x\x1b[201~"), 1)
	testing.expect_value(t, fam_clean_message("a\x1b[201~\x03b\r\nc\td "), "a[201~b\nc\td")
	long := fam_clean_message(strings.repeat("é", FAM_MESSAGE_MAX, context.temp_allocator))
	testing.expect(t, len(long) < FAM_MESSAGE_MAX + 80 && strings.contains(long, "diri_read_session"))
	testing.expect_value(t, fam_frame_message(.Message, "Fix it", "dt1", "hi"), "Message from \"Fix it\" (Diri session dt1):\n\nhi")
	testing.expect_value(t, fam_frame_message(.Message, "", "", "hi"), "hi")
}

@(test)
test_live_turn_rules :: proc(t: ^testing.T) {
	claude :: proc(title: string, lines: ..string) -> Manifest_State {
		o, _ := term_evaluate_manifest(.Claude, lines, title, 0, false, 1)
		return o.state
	}
	codex :: proc(title: string, lines: ..string) -> Manifest_State {
		o, _ := term_evaluate_manifest(.Codex, lines, title, 0, false, 1)
		return o.state
	}
	testing.expect_value(t, claude("✳ Project", "✻ Thinking… (12s · esc to interrupt)", "────", "❯ ", "────"), Manifest_State.Working)
	testing.expect_value(t, claude("✳ Project", "· Running tests…", "────", "❯ ", "────"), Manifest_State.Working)
	testing.expect_value(t, claude("my name", "done", "────", "❯ ", "────", "  ⏵⏵ accept edits on · esc to interrupt"), Manifest_State.Working)
	testing.expect_value(t, claude("my name", "✻ Waiting for 2 background agents to finish", "────", "❯ ", "────"), Manifest_State.Working)
	testing.expect_value(t, claude("my name", "✻ Worked for 3s · 1 MCP task still", "  running", "────", "❯ ", "────"), Manifest_State.Working)
	testing.expect_value(t, claude("◐ Project", "────", "❯ ", "────"), Manifest_State.Working)
	// Finished turns and ordinary text are not work.
	testing.expect_value(t, claude("✳ Project", "✻ Worked for 12s", "────", "❯ ", "────"), Manifest_State.Idle)
	testing.expect_value(t, claude("✳ Project", "* a list item… with more", "────", "❯ ", "────", "  ⏵⏵ accept edits on"), Manifest_State.Idle)
	testing.expect_value(t, codex("my name", "• Working (3s • esc to interrupt)", "› "), Manifest_State.Working)
	testing.expect_value(t, codex("⠋ stale", "─ Worked for 12s ────────", "answer", "› "), Manifest_State.Idle)
}

// ── Rows ─────────────────────────────────────────────────────────────────────

@(private = "file")
fam_app_make :: proc() -> ^App_State {
	app := new(App_State)
	app.locale = .EN
	app.sidebar_open = true
	app.sidebar_width = 260
	app.group_count = 2
	for name, g in ([2]string{"atlas", "website"}) {
		app.groups[g].name_len = copy(app.groups[g].name_buf[:], name)
		app.groups[g].path_len = copy(app.groups[g].path_buf[:], fmt.tprintf("/repo/%s", name))
	}
	app.active_agent = -1
	app.prev_active_agent = -1
	app.layout_store.restored = true
	return app
}

@(private = "file")
fam_app_free :: proc(app: ^App_State) {
	for k in app.ui_view.entries do delete(k, runtime.heap_allocator())
	delete(app.ui_view.entries)
	free(app)
}

@(private = "file")
row :: proc(app: ^App_State, id, parent, title: string, kind: Session_Kind, ts: i64, group := 0) -> int {
	i := app.agent_count
	app.agents[i] = Agent_Thread{kind = kind, group = group, term_slot = -1, browser_slot = -1, note_slot = -1, sort_ts = ts}
	a := &app.agents[i]
	a.id_len = copy(a.id_buf[:], id)
	a.parent_id_len = copy(a.parent_id_buf[:], parent)
	a.title_len = copy(a.title_buf[:], title)
	if kind == .Terminal {
		a.term_agent = .Claude
		a.dterm_id_len = copy(a.dterm_id_buf[:], id)
	}
	app.agent_count += 1
	return i
}

P1 :: "dt00000000000000a1"
C1 :: "dt00000000000000b1"

@(private = "file")
depth_of :: proc(app: ^App_State, idx: int) -> int {
	for k in 0 ..< app.sbg.count do if int(app.sbg.items[k].idx) == idx do return int(app.sbg.items[k].depth)
	return -1
}

@(test)
test_fam_app_applies_the_terminal_list :: proc(t: ^testing.T) {
	app := fam_app_make()
	defer fam_app_free(app)
	row(app, P1, "", "Old title", .Terminal, 100)
	row(app, "t-1", P1, "Chat", .Chat, 100)
	line := `{"ev":"terms","terms":[` +
		`{"id":"` + P1 + `","agent":"Claude","cwd":"/repo/atlas","resume":"","parent":"","program":"Claude","title":"Port the parser","project":"/repo/atlas","status":"working","active_at":5000,"created":1,"busy":true,"queued":0},` +
		`{"id":"` + C1 + `","agent":"Claude","cwd":"/repo/atlas","resume":"","parent":"` + P1 + `","program":"Claude","title":"Write the tests","project":"/repo/atlas","status":"needs_input","active_at":4000,"created":1,"busy":false,"queued":0}` +
		`],"closed":[]}`
	fam_app_apply(app, line)
	testing.expect_value(t, app.agent_count, 3)
	p, c := dterm_agent_index(app, P1), dterm_agent_index(app, C1)
	if !testing.expect(t, p >= 0 && c >= 0) do return
	testing.expect_value(t, app.agents[p].sort_ts, i64(5000))
	testing.expect(t, app.agents[p].is_thinking)
	testing.expect(t, app.agents[c].needs_attention)
	testing.expect_value(t, agent_id(&app.agents[c]), C1)
	testing.expect_value(t, agent_parent_id_for_test(&app.agents[c]), P1)
	sbg_rebuild(app, 6000)
	testing.expect_value(t, depth_of(app, p), 0)
	testing.expect_value(t, depth_of(app, c), 1)
	testing.expect_value(t, depth_of(app, find_agent_idx_by_id(app, "t-1")), 1)

	// A row closed here isn't brought back by a list sent before the daemon heard about it.
	close_session_at(app, c, false)
	fam_app_apply(app, line)
	testing.expect(t, dterm_agent_index(app, C1) < 0)
	// Closed by an agent: the row goes, its children move up.
	fam_app_apply(app, `{"ev":"terms","terms":[],"closed":["` + P1 + `"]}`)
	testing.expect(t, dterm_agent_index(app, P1) < 0)
	sbg_rebuild(app, 6000)
	testing.expect_value(t, depth_of(app, find_agent_idx_by_id(app, "t-1")), 0)
}

agent_parent_id_for_test :: proc(a: ^Agent_Thread) -> string {return string(a.parent_id_buf[:a.parent_id_len])}

@(test)
test_fam_settled_parent_keeps_children_listed :: proc(t: ^testing.T) {
	app := fam_app_make()
	defer fam_app_free(app)
	now := diri_now_unix()
	p := row(app, P1, "", "Port the parser", .Terminal, now - 100)
	c := row(app, C1, P1, "Write the tests", .Terminal, now - 50)
	g := row(app, "t-2", C1, "Fixtures", .Chat, now - 20)
	app.notes_hydrated = true
	sbg_rebuild(app, now)
	testing.expect(t, depth_of(app, p) == 0 && depth_of(app, c) == 1 && depth_of(app, g) == 2)
	sbg_settle(app, p)
	sbg_rebuild(app, now)
	testing.expect_value(t, app.sbg.section[p], Sbg_Section.Settled)
	testing.expect_value(t, app.sbg.section[c], Sbg_Section.Active)
	testing.expect(t, depth_of(app, c) == 0 && depth_of(app, g) == 1, "still listed, with its own child")
	sbg_unsettle(app, p)
	sbg_rebuild(app, now)
	testing.expect_value(t, depth_of(app, c), 1)
}

@(test)
test_term_row_ids :: proc(t: ^testing.T) {
	a := new(Agent_Thread)
	defer free(a)
	id := strings.clone(term_row_new_id(a), context.temp_allocator)
	testing.expect(t, term_row_is_dterm_id(id))
	testing.expect_value(t, agent_id(a), id)
	for bad in ([]string{"", "term-3", "dt123", "dt00000000000000AA", "note-0123456789abcd"}) do testing.expect(t, !term_row_is_dterm_id(bad), bad)
}

// PNGs (synthetic rows): odin test ... -define:FAM_PNG_OUT=<dir>
FAM_PNG_OUT :: #config(FAM_PNG_OUT, "")

@(test)
test_fam_sidebar_png :: proc(t: ^testing.T) {
	when FAM_PNG_OUT == "" do return
	defer free_all(context.temp_allocator)
	W, H :: f32(640), f32(560)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	os.make_directory(FAM_PNG_OUT)
	for shot in ([]string{"nested", "collapsed", "parent-settled"}) {
		for dark in ([2]bool{true, false}) {
			g_sbg_tree = {}
			app := fam_app_make()
			defer fam_app_free(app)
			now := diri_now_unix()
			p := row(app, P1, "", "Port the parser", .Terminal, now - 120)
			c := row(app, C1, P1, "Write the parser tests", .Terminal, now - 300)
			row(app, "t-1", P1, "Review the grammar", .Chat, now - 900)
			row(app, "dt00000000000000c1", "", "Profile cold start", .Terminal, now - 7200)
			row(app, "t-3", "", "Release notes", .Chat, now - 3600, 1)
			app.agents[p].is_thinking = shot != "parent-settled"
			app.agents[c].is_thinking = true
			app.active_agent = p
			if shot == "collapsed" do sbg_tree_toggle(app, p)
			if shot == "parent-settled" {
				app.active_agent = 3
				sbg_settle(app, p)
				app.sbg.shelf_open[1] = true
			}
			qcap: i32
			quads := diri_os_headless_quad_buf(&qcap)
			dl := Draw_List{quads = quads, cap = qcap}
			th := theme_build(.Neutral, dark, false)
			sm := size_metrics(app.size_tier)
			lay := compute_shell_layout(W, H, app.sidebar_side, app.sidebar_width, 1.0, 0.0)
			sg := compute_sidebar_geom_in_box(app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, H, lay.sidebar_clip_r)
			app.sidebar_scroll.content_h = sg.content_h
			draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
			_, _ = draw_sidebar_contents(&dl, &sg, app, &th, sm, -1, -1, false, 0)
			bg := th.surfaces[0]
			bg[3] = 1
			path := fmt.tprintf("%s/sidebar-%s-%s.png", FAM_PNG_OUT, shot, dark ? "dark" : "light")
			testing.expectf(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), "render %s", path)
		}
	}
	g_sbg_tree = {}
}
