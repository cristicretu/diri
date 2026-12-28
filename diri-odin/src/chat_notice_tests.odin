package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// What the chat says about itself (chat_notice.odin), through the real app_frame: each notice is as tall as
// it was measured, its buttons do what they say, and a split says it too.
// DIRI_CHAT_NOTICE_PNG=<dir> also writes the frames.

@(private = "file")
cl_push :: proc(peer: i32, home, extra: string, last := "", model := "claude-opus-5-5", asked := false) {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"ev":"state","state":{{"groups":[{{"name":"parser","path":"%s/parser"}}],"threads":[{{"id":"s-a","group_idx":0,"title":"Fix the login race","cwd":"%s/parser","model_id":"%s","last_provider":"claude","updated_at":%d%s,"messages":[{{"from_user":true,"text":"Why does signing in twice at once log the first person out?"}},{{"model_id":"%s","worked_secs":42,"text":"Both requests refresh the same session row. The second one replaces the token the first has just been given, so the first person's next request is refused."}},{{"from_user":true,"text":"Do it, and run the suite"}}`,
		home, home, model, diri_now_unix(), extra, model)
	if !asked do fmt.sbprintf(&b, `,{{"model_id":"%s","started_at":%d,"steps":["Read session.ts"],"text":"%s"}}`, model, diri_now_unix() - 6, last)
	strings.write_string(&b, "]}]}}")
	strings.write_byte(&b, '\n')
	s := transmute([]u8)strings.to_string(b)
	_ = diri_fd_write_all(peer, raw_data(s), i32(len(s)))
	sc_frame(Event{kind = .Mouse_Move, x = 700, y = 640})
	sc_settle(90)
}

@(private = "file")
cl_click :: proc(r: Rect) {
	x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
}

@(private = "file")
cl_op :: proc(peer: i32, op: string) -> string {
	all := ac_drain(peer)
	for line in strings.split_lines_iterator(&all) do if strings.contains(line, fmt.tprintf(`"op":"%s"`, op)) do return line
	return ""
}

@(private = "file")
cl_live :: proc() -> ^Store_Thread {return app_active_store_thread(&g_app)}

@(private = "file")
cl_parity :: proc(t: ^testing.T, what: string, loc := #caller_location) {
	col_w: f32
	for r in g_msg_act.rows[:g_msg_act.row_count] do if !r.from_user do col_w = r.r.w + g_app.reply_inset
	th := theme_build(.Neutral, true, false)
	got := measure_chat_content_height(&g_app, &g_app.agents[g_app.active_agent], cl_live(), col_w, size_metrics_chat(g_app.size_tier), &th, false, g_app.reply_inset)
	testing.expectf(t, abs(got - g_app.chat_scroll.content_h) < 0.5, "%s: measured %.1f, drew %.1f", what, got, g_app.chat_scroll.content_h, loc = loc)
}

@(test)
test_chat_notices_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/chat-notice-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/parser", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_CHAT_NOTICE_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	peer: i32 = -1
	saved_accounts := g_accounts_view.store
	defer {
		msg_edit_cancel(&g_app)
		g_accounts_view.store = saved_accounts
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		g_app.splits = {}
		ac_disconnect(&g_app.client, peer)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.dark_mode = true
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		chat_height_cache_destroy(&g_app.chat_h_cache)
		g_app.chat_h_cache = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return
	peer = ac_connect(&g_app.client)
	if !testing.expect(t, peer >= 0, "socketpair") do return
	cl_push(peer, home, "")
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle()
	if !testing.expect_value(t, app_active_thread_id(&g_app), "s-a") do return
	_ = ac_drain(peer)

	// 1. Picked up again: the working line says so, and nothing else does.
	cl_push(peer, home, `,"running":true,"turn_resume":{"status":"resumed","reason":"unexpected"}`)
	total := turn_pages_total(cl_live(), .EN)
	testing.expectf(t, strings.has_prefix(total, "resumed after restart"), "%q", total)
	head, _ := turn_pages_head(&g_app, cl_live(), .EN)
	testing.expectf(t, !strings.contains(head, "resumed"), "said once: %q", head)
	testing.expect(t, !turn_resume_banner_shown(cl_live()))
	cl_parity(t, "resumed")
	sc_shot("01-resumed-dark")
	cl_push(peer, home, `,"turn_resume":{"status":"resumed","reason":"unexpected"}`, "Done. Both sign-ins stay in.")
	testing.expect(t, !turn_resume_banner_shown(cl_live()), "over with the turn")
	cl_parity(t, "resumed, done")
	sc_shot("02-resumed-done-dark")

	// 2. Interrupted: Resume.
	cl_push(peer, home, `,"turn_resume":{"status":"paused","reason":"unexpected","pause_cause":"disabled"}`, "I started with the row lock.")
	cl_parity(t, "interrupted")
	sc_shot("03-interrupted-dark")
	_ = ac_drain(peer)
	act: Tp_Act
	head, act = turn_pages_head(&g_app, cl_live(), .EN)
	testing.expect(t, head == "Interrupted by restart" && act == .Resume && !turn_resume_banner_shown(cl_live()), head)
	{ // nothing written yet: no line of the reply's own, so it stands by itself
		cl_push(peer, home, `,"turn_resume":{"status":"paused","reason":"unexpected","pause_cause":"disabled"}`, asked = true)
		cl_parity(t, "interrupted, nothing written")
		sc_shot("03b-interrupted-early-dark")
		_ = ac_drain(peer)
		r, ok := turn_resume_hit(.Resume)
		if !testing.expect(t, ok, "Resume on screen") do return
		cl_click(r)
		testing.expect(t, strings.contains(cl_op(peer, "turn_resume_now"), `"thread_id":"s-a"`))
	}

	// 3. Out of usage, with another account free.
	acc: [2]Account
	acc[0] = {id = "a1", provider = .Claude, name = "one@x.test", has_login = true, builtin = true}
	acc[1] = {id = "a2", provider = .Claude, name = "two@x.test", has_login = true}
	g_accounts_view.store.accounts = make([dynamic]Account) // the frames free what is temporary
	defer delete(g_accounts_view.store.accounts)
	append(&g_accounts_view.store.accounts, ..acc[:])
	g_accounts_view.store.active[.Claude] = "a1"
	cl_push(peer, home, fmt.tprintf(`,"limit_at":%d,"limit_known":true`, diri_now_unix() + 3600), "I started with the row lock.")
	cl_parity(t, "limit")
	sc_shot("04-limit-dark")
	if !testing.expect(t, g_limit_switch_r.w > 0, "Switch on screen") do return
	_ = ac_drain(peer)
	cl_click(g_limit_switch_r)
	testing.expect(t, strings.contains(cl_op(peer, "accounts_use"), `"a2"`))

	// 4. Editing a sent message: the chat makes room for it, and Cancel puts the box back.
	cl_push(peer, home, "", "Done. Both sign-ins stay in.")
	room := g_app.last_chat_vp_h
	msg_edit_begin(&g_app, "s-a", 2, "Do it, and run the suite", nil)
	sc_settle()
	testing.expectf(t, g_app.last_chat_vp_h <= room - CHAT_NOTICE_H, "chat %.0f, was %.0f", g_app.last_chat_vp_h, room)
	sc_shot("05-editing-dark")
	g_app.dark_mode = false
	sc_settle()
	sc_shot("06-editing-light")
	g_app.dark_mode = true
	cl_click(g_msg_act.edit_x_r)
	sc_settle()
	testing.expect(t, g_msg_act.edit_mi < 0 && g_msg_act.edit_x_r.w == 0, "Cancel ends it")

	// 5. Gemini's model is gone.
	GONE :: `,"last_error":"NOT_FOUND (code 404): Requested entity was not found."`
	cl_push(peer, home, GONE, model = "gemini-4-neon-high")
	testing.expect(t, gemini_failed_404(cl_live()))
	cl_parity(t, "gemini")
	sc_shot("07-gemini-dark")

	// 6. In a split both stand over the pane's own box.
	testing.expect(t, split_open_draft(&g_app, .Row), "split")
	sc_settle()
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle(60)
	sc_shot("08-gemini-split-dark")
	cl_push(peer, home, "", "Done. Both sign-ins stay in.")
	msg_edit_begin(&g_app, "s-a", 2, "Do it, and run the suite", nil)
	sc_settle()
	x := g_msg_act.edit_x_r
	pane := g_app.split_vis.pane_comp_rects[g_app.splits[0].focused]
	testing.expectf(t, x.w > 0 && x.y + x.h <= pane.y && x.x + x.w <= pane.x + pane.w, "%v over %v", x, pane)
	sc_shot("09-editing-split-dark")
}
