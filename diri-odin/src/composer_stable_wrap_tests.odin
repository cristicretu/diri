#+build darwin
package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// A draft keeps its line breaks while sessions change state: through the real app_frame
// (headless Metal), the composer's text width and the lines it wraps the draft onto stay the same
// when other sessions start, finish or answer, and when the open session starts or finishes a turn
// and its Queue/Steer button comes and goes: the box keeps that button's room while it is hidden.
// DIRI_WRAP_PNG=<dir> writes the frame after each change.

@(private = "file")
SW_W :: f32(1180)
@(private = "file")
SW_H :: f32(760)

@(private = "file")
g_sw: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	png:   string,
	shots: int,
}

@(private = "file")
sw_shot :: proc(name: string) {
	if len(g_sw.png) == 0 do return
	bg := g_sw.bg
	bg[3] = 1
	cp := strings.clone_to_cstring(fmt.tprintf("%s/%02d-%s.png", g_sw.png, g_sw.shots, name), context.temp_allocator)
	g_sw.shots += 1
	_ = diri_os_headless_render_png(cp, g_sw.qc, SW_W, SW_H, &bg[0])
}

@(private = "file")
sw_frames :: proc(n := 1) {
	dark: bool
	ime: [4]f32
	for _ in 0 ..< n {
		diri_os_headless_frame_tick()
		_ = app_frame(nil, 0, SW_W, SW_H, 1.0 / 60, g_sw.quads, g_sw.qcap, &g_sw.qc, &g_sw.bg, &dark, &ime)
	}
}

// The draft's text width this frame and where each of its lines ends, with the box's target height.
@(private = "file")
Sw_Wrap :: struct {
	w:     f32,
	box_h: f32,
	n:     int,
	ends:  [16]int,
}

@(private = "file")
sw_wrap :: proc() -> (s: Sw_Wrap) {
	if g_edit.hit_field != &g_app.composer_field do return
	s.w = g_edit.hit_r.w
	s.box_h = g_composer_h.target_h
	lines := make([dynamic]Composer_Wrapped_Line, 0, 16, context.temp_allocator)
	composer_wrap_lines(field_str(&g_app.composer_field), max(40.0, s.w - 4.0), COMPOSER_FONT_PT, &lines)
	s.n = len(lines)
	for l, i in lines do if i < len(s.ends) do s.ends[i] = l.end
	return
}

@(private = "file")
sw_thread :: proc(id: string) -> ^Store_Thread {
	for &t in g_app.client.state.threads do if t.id == id do return &t
	return nil
}

@(private = "file")
SW_THREADS :: [?]string{"t-draft", "t-a", "t-b", "t-c"}

@(private = "file")
sw_state_json :: proc(home: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-draft"}},"groups":[{{"name":"wrap","path":"%s"}}],"threads":[`, home)
	for id, k in SW_THREADS {
		if k > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":"%s","group_idx":0,"title":"Session %d","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, id, k, home, diri_now_unix() - i64(k))
		strings.write_string(&b, `{"from_user":true,"model_id":"claude-opus-5-5","text":"Hello","steps":[]},{"from_user":false,"model_id":"claude-opus-5-5","text":"Hi.","steps":[]}]}`)
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

@(private = "file")
SW_DRAFT :: "Rename the queue tray rows so they match the sidebar, then check that the composer still lines up with the chat column at every window width and in both themes, and that nothing jumps when another session finishes while this one is being written"

@(test)
test_composer_wrap_stays_put_while_sessions_change :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/composer-stable-wrap-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer { wl_remove_tree(home); delete(home) }
	defer {
		field_clear(&g_app.composer_field)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_composer_footer = {}
	}

	png, has_png := os.lookup_env("DIRI_WRAP_PNG", context.allocator)
	g_sw.png = has_png ? png : ""
	g_sw.shots = 0
	defer if has_png do delete(png)

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	path := fmt.tprintf("%s/state.json", dir)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)sw_state_json(home)) == nil, "fixture written") do return
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state), "fixture loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_composer_footer = {}
	if !testing.expect(t, diri_os_headless_init(1.0, 1.0), "Metal headless") do return
	g_sw.quads = diri_os_headless_quad_buf(&g_sw.qcap)

	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-draft" do select_agent(&g_app, ai)
	sw_frames(30)
	if !testing.expect(t, g_app.active_agent >= 0 && agent_id(&g_app.agents[g_app.active_agent]) == "t-draft", "the draft's session is open") do return
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	field_clear(&g_app.composer_field)
	_ = field_append_text(&g_app.composer_field, SW_DRAFT, true)
	sw_frames(20)
	want := sw_wrap()
	sw_shot("at rest")
	if !testing.expectf(t, want.n >= 3, "the draft wraps (%d lines at %.1f)", want.n, want.w) do return

	// The draft's line breaks would move if its width moved by a button's width: the test can see it.
	{
		lines := make([dynamic]Composer_Wrapped_Line, 0, 16, context.temp_allocator)
		composer_wrap_lines(SW_DRAFT, max(40.0, want.w - 4.0) - composer_btn_h(g_app.size_tier) - 6.0, COMPOSER_FONT_PT, &lines)
		moved := len(lines) != want.n
		for l, i in lines do if i < want.n && l.end != want.ends[i] do moved = true
		testing.expect(t, moved, "a button's width less moves a line break of the draft")
	}

	check :: proc(t: ^testing.T, want_: Sw_Wrap, what: string) {
		sw_frames(12)
		sw_shot(what)
		want, got := want_, sw_wrap()
		testing.expectf(t, got.w == want.w, "%s: the draft's width went from %.1f to %.1f", what, want.w, got.w)
		testing.expectf(t, got.n == want.n && got.ends == want.ends, "%s: the draft rewrapped from %v to %v", what, want.ends[:want.n], got.ends[:got.n])
		testing.expectf(t, abs(got.box_h - want.box_h) < 0.01, "%s: the box went from %.1f to %.1f tall", what, want.box_h, got.box_h)
	}
	set_running :: proc(id: string, running, background: bool) {
		th := sw_thread(id)
		if th == nil do return
		th.running = running
		th.background = background
		th.live_ok = running
		th.steer_ok = running
		sync_app_from_daemon(&g_app)
	}
	answer :: proc(id: string) {
		th := sw_thread(id)
		if th == nil do return
		append(&th.messages, Store_Message{from_user = false, model_id = strings.clone("claude-opus-5-5"), text = strings.clone("Done.")})
		th.updated_at = diri_now_unix()
		sync_app_from_daemon(&g_app)
	}

	// Other sessions start, work in the background, finish and answer.
	set_running("t-a", true, false)
	check(t, want, "another session starts")
	set_running("t-b", true, false)
	set_running("t-a", false, true)
	check(t, want, "another session works in the background")
	set_running("t-a", false, false)
	answer("t-a")
	check(t, want, "another session finishes")
	set_running("t-b", false, false)
	answer("t-b")
	answer("t-c")
	check(t, want, "the others finish and answer")

	// The open session starts a turn: Stop and the Queue/Steer button show beside the draft.
	set_running("t-draft", true, false)
	check(t, want, "this session starts a turn")
	set_running("t-draft", false, true)
	check(t, want, "this session's turn leaves work in the background")
	set_running("t-draft", false, false)
	answer("t-draft")
	check(t, want, "this session finishes")

	// Home has no turn to queue behind, so its draft keeps the room beside Send.
	start_new_chat_home(&g_app)
	sw_frames(20)
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	field_clear(&g_app.composer_field)
	_ = field_append_text(&g_app.composer_field, SW_DRAFT, true)
	sw_frames(20)
	btn_h := composer_btn_h(g_app.size_tier)
	at_home := sw_wrap()
	cw := at_home.w + COMPOSER_TEXT_PAD_L + COMPOSER_PAD + btn_h + COMPOSER_TEXT_GAP
	_, home_col_w := chat_lane_column(0, 10000, CHAT_HOME_COL_MAX, CHAT_COL_MIN, CHAT_COL_MARGIN)
	testing.expectf(t, abs(cw - home_col_w) < 0.5, "home: the draft is %.1f wide, Send alone beside it leaves %.1f", at_home.w, home_col_w - COMPOSER_TEXT_PAD_L - COMPOSER_PAD - btn_h - COMPOSER_TEXT_GAP)
}
