package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
cm_argv_settings :: proc(argv: [dynamic]cstring) -> (string, bool) {
	for i in 0 ..< len(argv) - 1 {
		if argv[i] != nil && string(argv[i]) == "--settings" && argv[i + 1] != nil do return string(argv[i + 1]), true
	}
	return "", false
}

// The flag goes in --settings (the only place `claude -p` reads it), on fresh turns and resumes.
@(test)
test_code_mode_claude_argv :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	cl := model_spec_by_id("claude-opus-5-5")
	for sid in ([]string{"", "sid-1"}) {
		s, ok := cm_argv_settings(build_provider_argv(cl, sid, "hi", context.temp_allocator, nil, nil, true, .Auto, true))
		testing.expect(t, ok, "on: --settings")
		testing.expect_value(t, s, CODE_MODE_SETTINGS)
		_, off := cm_argv_settings(build_provider_argv(cl, sid, "hi", context.temp_allocator, nil, nil, true, .Auto, false))
		testing.expect(t, !off, "off: nothing added")
	}
	v, err := json.parse(transmute([]u8)string(CODE_MODE_SETTINGS), allocator = context.temp_allocator)
	testing.expect(t, err == .None, "valid JSON")
	env := v.(json.Object)["env"].(json.Object)
	testing.expect_value(t, env["CLAUDE_CODE_EXPERIMENTAL_CODE_MODE"].(json.String), "1")
	// Other agents never get it.
	_, cx := cm_argv_settings(build_provider_argv(model_spec_by_id("codex"), "", "hi", context.temp_allocator, nil, nil, false, .Auto, true))
	testing.expect(t, !cx, "codex: nothing added")
}

// Saved with the chat and read back; absent means off.
@(test)
test_code_mode_state_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Store_State
	store_state_init(&s)
	defer store_state_destroy(&s)
	append(&s.groups, Store_Group{name = strings.clone("p"), path = strings.clone("/w/p")})
	append(&s.threads, Store_Thread{id = strings.clone("t-on"), model_id = strings.clone("claude-opus-5-5"), code_mode = true})
	append(&s.threads, Store_Thread{id = strings.clone("t-off"), model_id = strings.clone("claude-opus-5-5")})
	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &s, true, false)
	out: Store_State
	store_state_init(&out)
	defer store_state_destroy(&out)
	testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(sb), &out))
	testing.expect(t, out.threads[store_find_thread(&out, "t-on")].code_mode, "on survives")
	testing.expect(t, !out.threads[store_find_thread(&out, "t-off")].code_mode, "off stays off")
}

// The daemon takes a change only before Claude has a session for the chat: after that Claude would
// either ignore it (off → on) or leave Code Mode for good (on → off).
@(test)
test_code_mode_op_locks_after_session :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	append(&d.state.groups, Store_Group{name = strings.clone("p"), path = strings.clone("/w/p")})
	append(&d.state.threads, Store_Thread{id = strings.clone("t-new"), model_id = strings.clone("claude-opus-5-5")})
	append(&d.state.threads, Store_Thread{id = strings.clone("t-old"), model_id = strings.clone("claude-opus-5-5"), claude_sid = strings.clone("sess-1"), code_mode = true})
	append(&d.state.threads, Store_Thread{id = strings.clone("t-run"), model_id = strings.clone("claude-opus-5-5"), running = true})

	op :: proc(d: ^Daemon, tid: string, on: bool) {
		line := fmt.tprintf(`{{"op":"set_code_mode","thread_id":"%s","on":%v}}`, tid, on)
		v, _ := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		code_mode_daemon_handle_op(d, v.(json.Object))
	}
	op(&d, "t-new", true)
	testing.expect(t, d.state.threads[0].code_mode, "a chat with no session takes it")
	op(&d, "t-old", false)
	testing.expect(t, d.state.threads[1].code_mode, "a started session keeps it")
	op(&d, "t-run", true)
	testing.expect(t, !d.state.threads[2].code_mode, "a turn already starting keeps what it started with")
}

// A new chat carries the composer's pick; an existing chat's sends don't repeat it.
@(test)
test_code_mode_new_chat_send :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	c: Daemon_Client
	store_state_init(&c.state)
	defer store_state_destroy(&c.state)
	append(&c.state.threads, Store_Thread{id = strings.clone("t-x"), model_id = strings.clone("claude-opus-5-5")})
	saved := g_code_mode_draft
	defer g_code_mode_draft = saved

	g_code_mode_draft = true
	sb := strings.builder_make(context.temp_allocator)
	code_mode_write_send(&sb, &c, "")
	testing.expect_value(t, strings.to_string(sb), `,"code_mode":true`)
	strings.builder_reset(&sb)
	code_mode_write_send(&sb, &c, "t-x")
	testing.expect_value(t, strings.to_string(sb), "")

	g_code_mode_draft = false
	strings.builder_reset(&sb)
	code_mode_write_send(&sb, &c, "")
	testing.expect_value(t, strings.to_string(sb), "")

	th: Store_Thread
	v, _ := json.parse(transmute([]u8)string(`{"op":"send","code_mode":true}`), allocator = context.temp_allocator)
	code_mode_daemon_new_thread(&th, v.(json.Object))
	testing.expect(t, th.code_mode, "daemon reads it from the send")
}

// The picker's Code Mode row through the real app_frame (headless Metal): it shows under a Claude
// model's Intelligence slider, a click turns it on and leaves the menu open, and in a chat whose
// Claude session has started it is fixed. DIRI_CODE_MODE_PNG=<dir> also writes the frames.
@(private = "file") TIP_DELAY_TEST :: time.Duration(f64(TIP_DELAY) * 1.2 * f64(time.Second))

@(test)
test_code_mode_picker_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/code-mode-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_CODE_MODE_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none() // acp_catalog.odin
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return

	open :: proc() {
		g_app.beh.overlay_count = 0
		_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_MODE_MENU, kind = .Dropdown, roving_count = i32(len(model_catalog_slice())), roving_index = i32(model_row_by_id(model_selected_id()))})
		model_line_open(0, 0)
		sc_settle()
	}
	row :: proc() -> Rect {
		return model_line_code_rect()
	}
	hover :: proc(r: Rect) { // the tooltip waits on the wall clock (tooltips.odin)
		sc_frame(Event{kind = .Mouse_Move, x = r.x - 200, y = r.y})
		sc_settle(3)
		sc_frame(Event{kind = .Mouse_Move, x = r.x + 20, y = r.y + r.h * 0.5})
		time.sleep(TIP_DELAY_TEST)
		sc_settle(20)
	}
	click :: proc(r: Rect) {
		x, y := r.x + 20, r.y + r.h * 0.5
		sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
		sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
		sc_settle(3)
	}
	th := app_active_store_thread(&g_app)
	if !testing.expect(t, th != nil, "a chat is open") do return
	th.code_mode = false

	open()
	r := row()
	if !testing.expect(t, r.w > 0, "the row shows for a Claude model") do return
	sc_shot("01-off")
	hover(r)
	sc_shot("02-hover")
	click(r)
	th = app_active_store_thread(&g_app)
	if !testing.expect(t, th != nil, "the chat is still open") do return // a crash here would hold g_dterm_test_mu for good
	testing.expect(t, th.code_mode, "a click turns it on")
	testing.expect(t, g_app.beh.overlay_count > 0, "the menu stays open")
	sc_shot("03-on")

	// Claude has a session for the chat now: the row is fixed.
	delete(th.claude_sid)
	th.claude_sid = strings.clone("sess-1")
	open()
	click(row())
	th = app_active_store_thread(&g_app)
	if !testing.expect(t, th != nil, "the chat is still open") do return
	testing.expect(t, th.code_mode, "a started chat keeps it")
	hover(row())
	sc_shot("04-locked")

	// Codex has no Code Mode: its words are its own (codex_modes_tests.odin).
	for m in model_catalog_slice() do if m.provider == .Codex {
		model_select_id(&g_app, m.id)
		open()
		g, _ := model_line_row(m.id)
		for k in 0 ..< g.sw_n do testing.expect(t, g.sw[k].kind != .Code, "no Code Mode for Codex")
		break
	}
}
