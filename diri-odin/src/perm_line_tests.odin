package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// The composer's permission control through the real app_frame (headless Metal): opening it changes
// nothing, the mode in use stays where it was, a click, a carried press and the keys take another, and
// an agent is only offered what it can do. DIRI_PERM_PNG=<dir> also writes the frames.
@(test)
test_perm_line_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/perm-line-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PERM_PNG", context.allocator)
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
		composer_blur_frame_begin() // the next test starts without this one's blur
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none() // acp_catalog.odin
	defer acp_test_unlock_dirs()
	g_sc.talk = true
	defer g_sc.talk = false
	if !sc_reset(t, home) do return

	g_perm_ui = {}
	defer g_perm_ui = {}
	model_select_id(&g_app, "claude-opus-5-5")
	live := app_active_store_thread(&g_app)
	if !testing.expect(t, live != nil, "a chat is open") do return
	set :: proc(m: Perm_Mode) {app_active_store_thread(&g_app).perm_mode = m}
	now :: proc() -> Perm_Mode {return perm_ui_current(&g_app, app_active_store_thread(&g_app))}
	mid :: proc(r: Rect) -> [2]f32 {return {r.x + 20, r.y + r.h * 0.5}}
	row :: proc(m: Perm_Mode) -> Rect {
		u := &g_perm_ui
		for x, k in u.rows[:u.row_n] do if x == m do return u.row_r[k]
		return {}
	}
	move :: proc(p: [2]f32) {sc_frame(Event{kind = .Mouse_Move, x = p.x, y = p.y})}
	down :: proc(p: [2]f32) {sc_frame(Event{kind = .Mouse_Down, x = p.x, y = p.y, key = Key_Code(1)})}
	up :: proc(p: [2]f32) {sc_frame(Event{kind = .Mouse_Up, x = p.x, y = p.y})}
	away :: proc() {move({700, 200}); sc_settle(20)}

	set(.Auto)
	away()
	sc_shot("01-closed")
	u := &g_perm_ui
	c := u.ctrl_r
	if !testing.expect(t, c.w > 0, "the control is in the composer") do return
	at := mid(c)

	// Opened: nothing changes, the one in use is where it was; pressed again it closes as it was.
	down(at); up(at)
	for d in ([3][2]f32{{1, 0}, {-2, 1}, {3, -2}}) do move(at + d)
	for i in 0 ..< 4 {
		sc_shot(fmt.tprintf("02-opening-%d", i))
		sc_frame()
	}
	sc_settle(20)
	sc_shot("03-open")
	testing.expect(t, u.menu_open && now() == .Auto && u.hl == -1)
	testing.expect_value(t, u.rows[0], Perm_Mode.Auto)
	testing.expect_value(t, u.row_n, 4)
	testing.expect(t, u.row_r[0].x == c.x && abs(u.row_r[0].y + MLN_ROW * 0.5 - (c.y + c.h * 0.5)) < 0.01)
	testing.expect(t, row(.Full).y < row(.Ask).y && row(.Ask).y < row(.Plan).y, "further up goes further on its own")
	down(at); up(at)
	sc_settle(20)
	testing.expect(t, !u.menu_open && now() == .Auto && u.open.value == 0)

	// A look changes nothing; a click takes it.
	down(at); up(at)
	sc_settle(20)
	move(mid(row(.Plan)))
	sc_settle(20)
	sc_shot("04-plan")
	testing.expect(t, now() == .Auto && u.glow.value == u.glow.target, "a look changes nothing")
	p := mid(row(.Full))
	move(p)
	sc_settle(20)
	sc_shot("05-full")
	down(p); up(p)
	testing.expect(t, !u.menu_open && now() == .Full && u.flying, "the name goes to the composer")
	for i in 0 ..< 5 {
		sc_shot(fmt.tprintf("05-taking-%d", i))
		for _ in 0 ..< 2 do sc_frame()
	}
	sc_settle(20)
	testing.expect(t, !u.flying)
	sc_shot("06-taken")

	// Press, pull up, let go.
	away()
	down(at)
	sc_settle(5)
	p = mid(row(.Ask))
	move(p); up(p)
	testing.expect(t, !u.menu_open && now() == .Ask, "a press carried to a name takes it")

	// Keys: up from the one in use; Escape leaves it.
	away()
	down(at); up(at)
	away()
	sc_key(.Up)
	want := u.rows[1]
	testing.expect_value(t, u.hl, 1)
	sc_key(.Enter)
	testing.expect(t, !u.menu_open && now() == want)
	set(.Auto)
	sc_settle(20)
	down(at); up(at)
	sc_key(.Up)
	sc_key(.Escape)
	testing.expect(t, !u.menu_open && now() == .Auto)
	// The page away from the names closes it.
	sc_settle(20)
	down(at); up(at)
	sc_settle(10)
	down({at.x, 200}); up({at.x, 200})
	testing.expect(t, !u.menu_open && now() == .Auto)

	// A chat unlike its project offers to make it the project's.
	set(.Plan)
	away()
	down(at); up(at)
	sc_settle(20)
	if live = app_active_store_thread(&g_app); live.group_idx >= 0 {
		testing.expect(t, u.proj_r.w > 0)
		sc_shot("07-project")
	}
	sc_key(.Escape)
	g_app.dark_mode = false
	set(.Auto)
	away()
	down(at); up(at)
	sc_settle(20)
	sc_shot("08-light")
	sc_key(.Escape)
	sc_settle(20)

	// An older chat's own mode is shown and kept, though it isn't offered.
	set(.Auto_Edit)
	sc_settle(3)
	down(mid(u.ctrl_r)); up(mid(u.ctrl_r))
	sc_settle(5)
	testing.expect(t, u.rows[0] == .Auto_Edit && u.row_n == 5)
	sc_key(.Escape)
	testing.expect_value(t, now(), Perm_Mode.Auto_Edit)

	// Codex has Auto through its own reviewer: offered like Claude's.
	model_select_id(&g_app, "gpt-6.2-sol")
	set(.Full)
	sc_settle(20)
	down(mid(u.ctrl_r)); up(mid(u.ctrl_r))
	sc_settle(20)
	sc_shot("09-codex")
	testing.expect(t, u.row_n == 4 && row(.Auto).w > 0, "Codex offers Auto")
	sc_key(.Escape)
	set(.Unset)
	sc_settle(20)
	testing.expect_value(t, perm_ui_current(&g_app, app_active_store_thread(&g_app)), Perm_Mode.Full)
	sc_shot("09-codex-default")
	sc_key(.Escape)
	set(.Unset)

	// Every width: inside the window.
	saved_chrome := g_chrome
	defer g_chrome = saved_chrome
	for kind in ([2]Chrome_Style{.Mac, .Linux}) do for w := f32(640); w <= 1300; w += 60 {
		g_chrome = chrome_default(kind)
		u.menu_open, u.hl = true, -1
		for _ in 0 ..< 20 {
			dark: bool
			ime: [4]f32
			diri_os_headless_frame_tick()
			_ = app_frame(nil, 0, w, 600, 1.0 / 60, g_sc.quads, g_sc.qcap, &g_sc.qc, &g_sc.bg, &dark, &ime)
		}
		if u.ctrl_r.w > 0 do testing.expectf(t, u.menu_r.x + u.menu_r.w <= w - 16 && u.menu_r.y >= 0, "%v %.0f: %v", kind, w, u.menu_r)
		if kind == .Mac && w == 640 && len(g_sc.png) > 0 {
			bg := g_sc.bg
			bg[3] = 1
			_ = diri_os_headless_render_png(strings.clone_to_cstring(fmt.tprintf("%s/10-narrow.png", g_sc.png), context.temp_allocator), g_sc.qc, w, 600, &bg[0])
		}
	}
	u.menu_open = false
}

// Spawned child sessions inherit their parent's permission mode in the UI, and a fresh chat with no
// saved default starts in Full access. DIRI_PERM_PNG=<dir> writes dark/light Metal frames.
@(test)
test_child_perm_inheritance_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/child-perm-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PERM_PNG", context.allocator)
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
		composer_blur_frame_begin()
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()

	// 1. Daemon with Ask-first project/global default: parent is Full access, children copy it.
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	append(&d.state.groups, Store_Group{name = strings.clone("diri"), path = strings.clone(home), perm_mode = .Ask})
	d.state.prefs.onboarding_completed = true
	d.state.prefs.dark_mode = true
	d.state.prefs.sidebar_width = 276.0
	d.state.prefs.ui_zoom = 1.0
	d.state.perm_default = .Ask
	now := diri_now_unix()
	append(&d.state.threads, Store_Thread{
		id            = strings.clone("t-parent"),
		group_idx     = 0,
		title         = strings.clone("Investigate permission inheritance"),
		cwd           = strings.clone(home),
		model_id      = strings.clone("gemini-4-neon-high"),
		last_provider = .Gemini,
		perm_mode     = .Full,
		updated_at    = now,
	})
	for sub in ([3]string{"Audit open_session handler", "Check tag_agent fan-out", "Update default access tests"}) {
		daemon_handle_client_line(&d, -1, fmt.tprintf(`{{"op":"open_session","kind":"chat","parent_id":"t-parent","title":"%s","model_id":"gemini-4-neon-high"}}`, sub))
	}
	child_id := strings.clone(d.state.threads[0].id)
	defer delete(child_id)
	testing.expect_value(t, d.state.threads[0].parent_id, "t-parent")
	testing.expect_value(t, d.state.threads[0].perm_mode, Perm_Mode.Full)
	append(&d.state.threads[0].messages, Store_Message{
		from_user = true,
		text      = strings.clone("Run the permission tests and verify spawned children inherit Full access."),
	})
	append(&d.state.threads[0].messages, Store_Message{
		model_id = strings.clone("gemini-4-neon-high"),
		text     = strings.clone("Ran `git status -sb` and the permission suite without interruption.\n\n- `open_session` copies `parent.perm_mode` onto each child thread.\n- Nested grandchildren and `@mention` children keep the same mode.\n- All 14 permission and default-access tests pass."),
	})
	d.state.prefs.last_active_thread_id = strings.clone(child_id)

	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &d.state, false)
	if !sc_load(t, home, strings.to_string(sb), child_id) do return
	g_perm_ui = {}
	defer g_perm_ui = {}
	for dark in ([2]bool{true, false}) {
		g_app.dark_mode = dark
		sc_settle(20)
		live := app_active_store_thread(&g_app)
		if !testing.expect(t, live != nil && live.id == child_id, "child open") do return
		eff, lbl := perm_ui_label(&g_app, live, .Gemini)
		testing.expect_value(t, eff, Perm_Mode.Full)
		testing.expect_value(t, lbl, "Full access")
		sc_shot(dark ? "child-perm-dark" : "child-perm-light")
	}

	// 2. Fresh state with no saved default: new chats start in Full access.
	fresh := fmt.tprintf(
		`{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":276.0,"default_model":"gemini-4-neon-high"}},"groups":[{{"name":"diri","path":"%s"}}],"threads":[]}}`,
		home)
	if !sc_load(t, home, fresh, "") do return
	start_new_chat_home(&g_app, 0)
	model_select_id(&g_app, "gemini-4-neon-high")
	g_app.dark_mode = true
	sc_settle(20)
	eff_def, lbl_def := perm_ui_label(&g_app, nil, .Gemini)
	testing.expect_value(t, eff_def, Perm_Mode.Full)
	testing.expect_value(t, lbl_def, "Full access")
	sc_shot("default-full-dark")
}
