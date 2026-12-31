package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Two sessions side by side through the real app_frame (headless Metal): moving the focus from one pane to
// the other changes nothing about where things are in either pane. Their titles, chats and cards, that is:
// composer_rest_tests.odin has the message boxes. DIRI_SPLIT_FOCUS_PNG=<dir> also writes the frames.

@(private = "file") SF_W :: f32(1440)
@(private = "file") SF_H :: f32(900)

@(private = "file")
Sf_Mark :: struct {kind, x, y, w, h: f32, ink: [3]f32}

@(private = "file")
g_sf: struct {
	qc: i32,
	bg: [4]f32,
}

@(private = "file")
sf_frames :: proc(n: int, mx: f32 = -100, my: f32 = -100) {
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	ime: [4]f32
	dark: bool
	for _ in 0 ..< n {
		ev := Event{kind = .Mouse_Move, x = mx, y = my}
		diri_os_headless_frame_tick()
		_ = app_frame(&ev, 1, SF_W, SF_H, 1.0 / 60, quads, qcap, &g_sf.qc, &g_sf.bg, &dark, &ime)
	}
}

@(private = "file")
sf_png :: proc(name: string) {
	dir, has := os.lookup_env("DIRI_SPLIT_FOCUS_PNG", context.temp_allocator)
	if !has do return
	bg := g_sf.bg
	bg[3] = 1
	_ = diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", dir, name), g_sf.qc, SF_W, SF_H, &bg[0])
}

// Letters, icons and boxes of pane `pi` above its message box.
@(private = "file")
sf_marks :: proc(pi: int) -> (out: [dynamic]Sf_Mark) { // on the heap: a frame frees the temp allocator
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	pr, comp := g_app.split_vis.pane_rects[pi], g_app.split_vis.pane_comp_rects[pi]
	r := Rect{pr.x, pr.y, pr.w, comp.y - pr.y}
	draft := split_is_draft(&g_app.splits[0], pi)
	if draft do r = pr
	spec := skin_spec(g_app.skin)
	lit := spec.titlebar_halo || spec.etched_chrome_text // white behind the focused title (skin_draw_etched_text)
	for q in quads[:g_sf.qc] {
		if q.a <= 0.004 && q.border_a <= 0.004 do continue
		if q.w > pr.w * 0.9 && q.h > 60 do continue // grounds, and the veil over a resting pane
		if !rect_contains(r, q.x + q.w * 0.5, q.y + q.h * 0.5) do continue
		if draft && q.kind != 1 do continue // the caret
		if lit && q.y < pr.y + 44 && min(q.r, q.g, q.b) > 0.99 && q.a < 0.8 do continue
		m := Sf_Mark{q.kind, q.x, q.y, q.w, q.h, {}}
		if q.kind == 1 && !draft && q.y > pr.y + 44 do m.ink = {q.r, q.g, q.b} // the title is quieter without the focus
		append(&out, m)
	}
	return
}

// What `a` has that `b` doesn't.
@(private = "file")
sf_only :: proc(a, b: []Sf_Mark) -> (n: int, first: string) {
	sb := strings.builder_make(context.temp_allocator)
	for m in a {
		found := false
		for o in b do if m.kind == o.kind && abs(m.x - o.x) < 0.3 && abs(m.y - o.y) < 0.3 && abs(m.w - o.w) < 0.3 && abs(m.h - o.h) < 0.3 && abs(m.ink[0] - o.ink[0]) + abs(m.ink[1] - o.ink[1]) + abs(m.ink[2] - o.ink[2]) < 0.02 {
			found = true
			break
		}
		if found do continue
		if n < 14 do fmt.sbprintf(&sb, "\n    kind %.0f at %.1f,%.1f %.1fx%.1f", m.kind, m.x, m.y, m.w, m.h)
		n += 1
	}
	return n, strings.to_string(sb)
}

@(private = "file")
Sf_Case :: struct {
	name, model, msgs, extra: string,
}

@(private = "file")
SF_REPLY :: `Both requests refresh the same token. See [the handler](https://example.com/a) and \u0060session.ts\u0060.\n\n- The refresh runs once per request\n- The server accepts each token once\n\n\u0060\u0060\u0060ts\nconst t = await refresh()\nreturn t\n\u0060\u0060\u0060\n\n| Case | Result |\n|---|---|\n| One request | Works |\n| Two at once | Signs out |\n\nI would keep one refresh in flight.`

@(private = "file")
sf_cases := [?]Sf_Case{
	{"settled", "claude-opus-5-5", `{"from_user":true,"text":"Two sign-ins at once leave one of them logged out. Why?"},{"started_at":100,"worked_secs":41,"model_id":"claude-opus-5-5","text":"` + SF_REPLY + `","steps":["Read session.ts","Bash pnpm test"]},{"from_user":true,"text":"Fix it."},{"started_at":300,"worked_secs":12,"model_id":"claude-opus-5-5","text":"Done. The second request now waits for the first.","steps":["Edit session.ts"]}`, ``},
	{"working", "claude-opus-5-5", `{"from_user":true,"text":"Two sign-ins at once leave one of them logged out. Why?"},{"started_at":100,"model_id":"claude-opus-5-5","text":"","steps":["Read session.ts","Bash pnpm test"]}`, `"running":true,`},
	{"stopped", "gemini-4-neon-high", `{"from_user":true,"text":"Two sign-ins at once leave one of them logged out. Why?"},{"started_at":100,"model_id":"gemini-4-neon-high","text":"I read the handler first.","steps":["Read session.ts"]}`, `"last_error":"NOT_FOUND (code 404): Requested entity was not found.",`},
	{"approval", "claude-opus-5-5", `{"from_user":true,"text":"Push it."},{"started_at":100,"model_id":"claude-opus-5-5","text":"","steps":["Read session.ts"]}`, `"running":true,"tool_approvals":[{"id":"ap-1","tool":"Bash","title":"Run a command","detail":"git push origin fix/login-race","rule":"Always allow git push"}],`},
	{"suggesting", "claude-opus-5-5", `{"from_user":true,"text":"Fix it."},{"started_at":300,"worked_secs":12,"model_id":"claude-opus-5-5","text":"Done. The second request now waits for the first."}`, ``},
	{"asking", "claude-opus-5-5", `{"from_user":true,"text":"Two sign-ins at once leave one of them logged out. Why?"},{"started_at":100,"model_id":"claude-opus-5-5","text":"","steps":["Read session.ts"]}`, `"running":true,"pending_ask":{"id":"q-1","provider":"claude","tool_use_id":"tu-1","msg_idx":1,"questions":[{"header":"Database","question":"Which database should it use?","multiSelect":false,"options":[{"label":"PostgreSQL"},{"label":"SQLite"}]}]},`},
}

@(private = "file")
sf_load :: proc(t: ^testing.T, home: string, c: Sf_Case, share: f32 = 0.5) -> bool {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"christmas_off":true,"new_year_off":true,"dark_mode":true,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5"}},"groups":[{{"name":"harbor","path":"%s/harbor"}}],"threads":[`, home)
	for id, i in ([2]string{"s-left", "s-right"}) {
		if i > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":"%s","group_idx":0,"title":"%s","cwd":"%s/%s","model_id":"%s","last_provider":"%s",%s"updated_at":1,"messages":[%s]}}`, id, i == 0 ? "Fix the login race when two tabs sign in at the same moment" : "Release notes", home, id, c.model, strings.has_prefix(c.model, "gemini") ? "gemini" : "claude", c.extra, c.msgs)
	}
	strings.write_string(&b, "]}")
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)strings.to_string(b)) == nil) do return false
	store_state_destroy(&g_app.client.state)
	g_app.splits = {}
	app_init()
	g_ws_inspect_key_len = 0 // as at a start: nothing is shown yet
	store_state_destroy(&g_app.client.state)
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return false
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	if c.name == "suggesting" do for &th in g_app.client.state.threads do th.suggestion = strings.clone("Add a test for it")
	for id, i in ([2]string{"s-left", "s-right"}) {
		st := new(Workspace_Inspect_State, context.temp_allocator)
		st.is_git_repo, st.additions, st.deletions, st.scanned_at_sec = true, 42 + i, 8, 1e9
		ws_set(st.cwd_buf[:], &st.cwd_len, fmt.tprintf("%s/%s", home, id))
		ws_set(st.branch_buf[:], &st.branch_len, i == 0 ? "fix/login-race" : "notes")
		ws_cache_put(fmt.tprintf("%s/%s\x00\x00%s", home, id, id), st)
	}
	layout_restore_from_bytes(&g_app, transmute([]u8)fmt.tprintf(`{{"version":1,"sidebar_open":true,"splits":[{{"focused":0,"panes":[{{"k":"chat","id":"s-left"}},{{"k":"chat","id":"s-right"}}],"tree":{{"d":"row","r":%.2f,"a":{{"p":0}},"b":{{"p":1}}}}}}]}}`, share))
	if !testing.expect(t, g_app.splits[0].active, "split restored") do return false
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-left"))
	return true
}

@(private = "file")
sf_begin :: proc(t: ^testing.T) -> (home: string, saved: type_of(test_home_save()), ok: bool) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	context.allocator = runtime.default_allocator()
	saved = test_home_save()
	home = fmt.aprintf("%s/../build/test-homes/split-focus-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	for d in ([4]string{".diri-odin", "harbor", "s-left", "s-right"}) do _ = os.make_directory_all(fmt.tprintf("%s/%s", home, d))
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	g_bg_ws_in_flight = true // no scan of the made-up folders lands in between
	return home, saved, testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
}

@(private = "file")
sf_end :: proc(home: string, saved: type_of(test_home_save())) {
	context.allocator = runtime.default_allocator()
	g_bg_ws_in_flight = false
	diri_os_wake_owner_only(false)
	field_clear(&g_app.composer_field)
	thread_drafts_destroy(&g_app)
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	g_app.client.has_state = false
	g_app.splits = {}
	g_app.split_home_draft = 0
	g_ws_cache = {}
	ask_ui_reset(&g_ask_ui)
	g_ask_ui.key_len = 0
	composer_cards_gone(&g_app)
	for &c in g_split_h_cache {
		chat_height_cache_destroy(&c)
		c = {}
	}
	wl_remove_tree(home)
	delete(home)
	test_home_restore(saved)
	free_all(context.temp_allocator)
	sync.mutex_unlock(&g_dterm_test_mu)
}

@(test)
test_split_focus_moves_nothing_in_a_pane :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	home, saved, ok := sf_begin(t)
	defer sf_end(home, saved)
	if !ok do return
	for c in sf_cases {
		if !sf_load(t, home, c) do return
		sf_frames(60)
		sf_compare(t, c.name)
	}

	// Beside a session that isn't started yet (⌘D), and with three panes, one of them low.
	if !sf_load(t, home, sf_cases[0]) do return
	sf_frames(30)
	focus_split_pane(&g_app, 0, 1)
	testing.expect(t, split_open_draft(&g_app, .Column), "a new session under the second")
	sf_frames(60)
	testing.expect_value(t, g_app.splits[0].pane_count, 3)
	sf_compare(t, "draft", 0, 2)
	sf_compare(t, "three", 1, 0)

	// In every skin, with a narrow pane.
	was_skin := g_app.skin
	defer {
		g_app.skin = was_skin
		themes_bump()
	}
	name: [64]u8 // a frame frees the temp allocator
	for skin in SKIN_BUILTIN_ORDER do for ci in ([2]int{0, len(sf_cases) - 1}) {
		if !sf_load(t, home, sf_cases[ci], 0.7) do return
		g_app.skin = skin
		themes_bump()
		sf_frames(60)
		sf_compare(t, fmt.bprintf(name[:], "%v-%s", skin, sf_cases[ci].name))
	}
}

// Pane `a` with the focus, then `b`: both hold still, on the first frame too.
@(private = "file")
sf_compare :: proc(t: ^testing.T, name: string, a := 0, b := 1) {
	vis := &g_app.split_vis
	focus_split_pane(&g_app, 0, a)
	sf_frames(90)
	sf_png(fmt.tprintf("%s-a", name))
	panes := [2]int{a, b}
	was: [2][dynamic]Sf_Mark
	for &w, k in was do w = sf_marks(panes[k])
	defer for w in was do delete(w)
	vp := vis.pane_vp_rects
	pr := vis.pane_rects[b] // a press in the other pane moves the focus
	x, y := pr.x + 60, pr.y + pr.h * 0.62
	if split_is_draft(&g_app.splits[0], b) do focus_split_pane(&g_app, 0, b)
	else {
		sf_event({kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		sf_png(fmt.tprintf("%s-first", name))
	}
	for step in 0 ..< 2 {
		if step == 1 {
			sf_event({kind = .Mouse_Up, x = x, y = y})
			sf_frames(90)
			sf_png(fmt.tprintf("%s-b", name))
		} else if split_is_draft(&g_app.splits[0], b) do continue
		testing.expectf(t, g_app.splits[0].focused == b, "%s: pane %d has the focus", name, b)
		for pi, k in panes {
			now := sf_marks(pi)
			defer delete(now)
			testing.expectf(t, len(now) > 20, "%s, pane %d is drawn (%d)", name, pi, len(now))
			testing.expectf(t, vis.pane_vp_rects[pi] == vp[pi], "%s, pane %d, step %d: the chat's room changed: %v, then %v", name, pi, step, vp[pi], vis.pane_vp_rects[pi])
			lost, lost_s := sf_only(was[k][:], now[:])
			new_n, new_s := sf_only(now[:], was[k][:])
			testing.expectf(t, lost == 0 && new_n == 0, "%s, pane %d, step %d: %d marks went%s\n  and %d came%s", name, pi, step, lost, lost_s, new_n, new_s)
		}
	}
}

// What a chat in a split asks is there to be answered: its card is drawn, and a click on it counts.
@(test)
test_split_question_is_answered_in_its_pane :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	home, saved, ok := sf_begin(t)
	defer sf_end(home, saved)
	if !ok do return
	if !sf_load(t, home, sf_cases[len(sf_cases) - 1]) do return
	focus_split_pane(&g_app, 0, 0)
	sf_frames(30)
	press :: proc(r: Rect) {
		x, y := r.x + 30, r.y + r.h * 0.5
		sf_event({kind = .Mouse_Move, x = x, y = y})
		sf_event({kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		sf_event({kind = .Mouse_Up, x = x, y = y})
	}
	vis := &g_app.split_vis
	hit := g_ask_ui.hit
	if !testing.expect(t, hit.opt_n == 2 && rect_contains(vis.pane_rects[0], hit.card_r.x + 1, hit.card_r.y + 1), "the question's card is in its pane") do return
	testing.expect(t, hit.card_r.y + hit.card_r.h <= vis.pane_comp_rects[0].y && vis.pane_vp_rects[0].y + vis.pane_vp_rects[0].h <= hit.card_r.y, "between the chat and the message box")

	// The other pane's card gives its pane the focus, and picks nothing.
	r := hit.opt_r[1]
	r.x += vis.pane_rects[1].x - vis.pane_rects[0].x
	press(r)
	testing.expect_value(t, g_app.splits[0].focused, 1)
	testing.expect_value(t, g_ask_ui.selected[0], u32(0))
	sf_frames(5)
	press(g_ask_ui.hit.opt_r[1])
	testing.expect_value(t, g_ask_ui.selected[0], u32(2))

	// A page beside it has no card of its own to click.
	composer_cards_gone(&g_app)
	testing.expect_value(t, g_ask_ui.hit.card_r.w, f32(0))
}

@(private = "file")
sf_event :: proc(ev: Event) {
	ev := ev
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	ime: [4]f32
	dark: bool
	diri_os_headless_frame_tick()
	_ = app_frame(&ev, 1, SF_W, SF_H, 1.0 / 60, quads, qcap, &g_sf.qc, &g_sf.bg, &dark, &ime)
}
