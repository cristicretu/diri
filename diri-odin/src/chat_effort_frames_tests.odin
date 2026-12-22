package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
g_cef: struct {dir: string, n: int, at: [2]f32} // `at`: the pointer, in the frames' names

@(private = "file")
cef_frame :: proc(ev: ..Event) {
	sc_frame(..ev)
	if len(g_cef.dir) == 0 do return
	sc_shot(fmt.tprintf("frames/%04d_%d_%d", g_cef.n, int(g_cef.at.x), int(g_cef.at.y)))
	g_cef.n += 1
}

@(private = "file")
cef_glide :: proc(to: [2]f32) {
	from := g_cef.at
	for i in 1 ..= 24 {
		k := f32(i) / 24
		k = k * k * (3 - 2 * k)
		g_cef.at = from + (to - from) * k
		cef_frame(Event{kind = .Mouse_Move, x = g_cef.at.x, y = g_cef.at.y})
	}
}

@(private = "file")
cef_click :: proc() {
	cef_frame(Event{kind = .Mouse_Down, x = g_cef.at.x, y = g_cef.at.y, key = Key_Code(1)})
	cef_frame(Event{kind = .Mouse_Up, x = g_cef.at.x, y = g_cef.at.y})
}

@(private = "file")
cef_wait :: proc(n: int) {for _ in 0 ..< n do cef_frame()}

// Two chats on `model` side by side, through the real app_frame (headless Metal), the left one in use.
// <png_env>=<dir with a frames folder> also writes the frames.
@(private = "file")
cef_run :: proc(t: ^testing.T, name, png_env, model: string, body: proc(t: ^testing.T)) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/%s-%d", #directory, name, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env(png_env, context.allocator)
	g_sc.png = has_png ? png : ""
	g_cef = {dir = g_sc.png, at = {560, 330}}
	defer {
		if has_png do delete(png)
		g_sc.png, g_cef = "", {}
	}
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
		g_app.splits = {}
		composer_blur_frame_begin()
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none() // acp_catalog.odin
	defer acp_test_unlock_dirs()

	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":220.0,"alerts_on":false,"sounds_on":false,"default_model":"%s","last_active_thread_id":"s-a"}},"groups":[{{"name":"billing","path":"%s/billing"}}],"threads":[`, model, home)
	for c, i in ([2][4]string{
		{"s-a", "Fix the login race", "Two sign-ins at once leave one of them logged out. Why?", "Both requests refresh the same token. The second arrives after the first has replaced it, so the server rejects it and the client signs out."},
		{"s-b", "Retry on 429", "Retry when the API answers 429.", "Requests now wait for the time in `Retry-After` and try again, three times at most."},
	}) {
		if i > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":"%s","group_idx":0,"title":"%s","cwd":"%s","model_id":"%s","last_provider":"%s","updated_at":%d,"messages":[{{"from_user":true,"text":"%s"}},{{"text":"%s"}}]}}`, c[0], c[1], home, model, provider_name(model_spec_by_id(model).provider), diri_now_unix() - i64(i) * 3600, c[2], c[3])
	}
	strings.write_string(&b, "]}")
	if !sc_load(t, home, strings.to_string(b), "s-a") do return

	g_frame_now = diri_os_frame_time()
	g_frame_test_dt = 1.0 / 60 // frame_clock.odin
	defer {
		g_frame_test_dt = 0
		g_app.clock_start_s = diri_os_media_time() - g_app.elapsed_sec // the clock doesn't go back
	}
	effort_clear()
	defer effort_clear()
	g_mln = {at = -1, look = -1}
	_ = split_put(&g_app, find_agent_idx_by_id(&g_app, "s-b"), g_app.active_agent, .Right, true, focus = false)
	sc_settle(60)
	if !testing.expect_value(t, app_active_thread_id(&g_app), "s-a") do return
	body(t)
}

// Max picked with the pointer in one leaves the other, and what a new chat starts with, at High.
@(test)
test_chat_effort_frames :: proc(t: ^testing.T) {
	cef_run(t, "chat-effort", "DIRI_EFFORT_PNG", "claude-opus-5-5", cef_effort)
}

@(private = "file")
cef_effort :: proc(t: ^testing.T) {
	cat := model_catalog_slice()
	saved_eff := make([]Effort_Set, len(cat)) // the test catalog has no levels
	defer delete(saved_eff)
	for &m, i in cat {
		saved_eff[i] = m.efforts
		if m.provider == .Claude do m.efforts = {.Low, .Medium, .High, .XHigh, .Max}
	}
	defer for &m, i in model_catalog_slice() do if i < len(saved_eff) do m.efforts = saved_eff[i]
	opus := model_spec_by_id("claude-opus-5-5")
	effort_choose(opus, .High) // on the home page, before either chat had a level
	sc_settle(60)
	sc_shot("1-both-high")

	cef_wait(20)
	btn := g_mln.trigger
	if !testing.expect(t, btn.w > 0, "the model button is in the composer") do return
	cef_glide({btn.x + 60, btn.y + btn.h * 0.5})
	cef_click()
	cef_wait(24)
	g, ok := model_line_row(opus.id)
	if !testing.expect(t, ok && g.line.w > 0, "its levels are on the row") do return
	cef_glide({g.line.x + g.line.w * (f32(g.n) - 0.5) / f32(g.n), g.cy})
	cef_wait(10)
	cef_click()
	cef_wait(6)
	cef_glide({560, 330})
	cef_wait(70)
	sc_shot("2-max-in-one")

	st := &g_app.client.state
	testing.expect_value(t, chat_effort(&st.threads[store_find_thread(st, "s-a")], opus), Effort_Level.Max)
	testing.expect_value(t, chat_effort(&st.threads[store_find_thread(st, "s-b")], opus), Effort_Level.High)
	testing.expect_value(t, effort_for_spec(opus), Effort_Level.High)

	// What the pane without the focus says: its own level, and its own modes.
	st.threads[store_find_thread(st, "s-a")].claude_modes = {.Ultracode}
	opus_all := opus
	opus_all.supports = {.Ultracode}
	bi := find_agent_idx_by_id(&g_app, "s-b")
	testing.expect_value(t, rest_chip(&g_app, bi, opus_all).level, Effort_Level.High)
	testing.expect_value(t, rest_chip(&g_app, bi, opus_all).modes, Mln_Modes{})
	testing.expect_value(t, app_active_thread_id(&g_app), "s-a")
	testing.expect_value(t, model_chip(opus_all, true).modes, Mln_Modes{.Ultracode})
	st.threads[store_find_thread(st, "s-a")].claude_modes = {}

	// The other one, then the home page: each shows its own.
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-b"))
	sc_settle(40)
	sc_shot("3-the-other")
	testing.expect_value(t, effort_current(&g_app, opus), Effort_Level.High)
	testing.expect_value(t, model_chip(opus, true).level, Effort_Level.High)
	g_app.active_agent = -1
	testing.expect_value(t, effort_current(&g_app, opus), Effort_Level.High)
}

// The same for Codex's speed: Fast in one.
@(test)
test_chat_speed_frames :: proc(t: ^testing.T) {
	cef_run(t, "chat-speed", "DIRI_SPEED_PNG", "gpt-6.2-sol", cef_speed)
}

@(private = "file")
cef_speed :: proc(t: ^testing.T) {
	// Codex's models as `model/list` gives them, levels and tiers included.
	lv := `[{"reasoningEffort":"low"},{"reasoningEffort":"medium"},{"reasoningEffort":"high"},{"reasoningEffort":"xhigh"}]`
	fast := `{"id":"priority","name":"Fast","description":"2x speed, increased usage"}`
	list := fmt.tprintf(`{{"id":3,"result":{{"data":[{{"model":"gpt-6.3-astra","displayName":"GPT-6.3-Astra","supportedReasoningEfforts":%s,"serviceTiers":[%s]}},{{"model":"gpt-6.2-sol","displayName":"GPT-6.2-Sol","supportedReasoningEfforts":%s,"serviceTiers":[%s,{{"id":"ultrafast","name":"Ultrafast","description":"The fastest available responses for latency-sensitive work."}}]}}]}}}}`, lv, fast, lv, fast)
	es := make([dynamic]Model_Entry, 0, 4, context.temp_allocator)
	_, _ = models_parse_codex_appserver(list, &es, runtime.heap_allocator())
	was := models_bank_published()
	b := models_bank()
	models_bank_publish(model_bank_with(b, .Codex, es[:], .Ok, b.src[.Codex], runtime.heap_allocator()))
	defer models_bank_publish(was)

	sol := model_spec_by_id("gpt-6.2-sol")
	effort_choose(sol, .High)
	speed_select(.Codex, SPEED_STANDARD) // on the home page
	sc_settle(60)
	sc_shot("1-both-standard")
	cef_wait(20)
	btn := g_mln.trigger
	if !testing.expect(t, btn.w > 0, "the model button is in the composer") do return
	cef_glide({btn.x + 60, btn.y + btn.h * 0.5})
	cef_click()
	cef_wait(24)
	g, ok := model_line_row(sol.id)
	r := g.modes[.Speed]
	if !testing.expect(t, ok && r.w > 0, "the speed is on the row") do return
	cef_glide({r.x + r.w * 0.6, g.cy})
	cef_wait(10)
	cef_click()
	cef_wait(20)
	sc_frame(Event{kind = .Key_Down, key = .Escape})
	cef_glide({560, 330})
	cef_wait(70)
	sc_shot("2-fast-in-one")

	st := &g_app.client.state
	bi := find_agent_idx_by_id(&g_app, "s-b")
	testing.expect_value(t, chat_speed(&st.threads[store_find_thread(st, "s-a")]), "priority")
	testing.expect_value(t, chat_speed(&st.threads[store_find_thread(st, "s-b")]), SPEED_STANDARD)
	testing.expect_value(t, speed_selected(.Codex), SPEED_STANDARD)
	testing.expect_value(t, model_chip(sol, true).modes, Mln_Modes{.Speed})
	testing.expect_value(t, rest_chip(&g_app, bi, sol).modes, Mln_Modes{})
	// The word in the pane without the focus is its own speed's.
	chat_speed_set(&st.threads[store_find_thread(st, "s-b")].speed, "ultrafast")
	testing.expect_value(t, mln_mode_label(rest_chip(&g_app, bi, sol).spec, .Speed), "Ultrafast")
	testing.expect_value(t, mln_mode_label(model_chip(sol, true).spec, .Speed), "Fast")
	sc_settle(10)
	sc_shot("3-ultrafast-in-the-other")
}
