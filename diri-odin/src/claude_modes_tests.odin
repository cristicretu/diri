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
cmt_obj :: proc(s: string) -> json.Object {
	v, err := json.parse_string(s, allocator = context.temp_allocator)
	o, ok := v.(json.Object)
	assert(err == .None && ok, s)
	return o
}

// `claude -p` answers on 2.1.353, shortened. Opus 4.6 stands for a model without Extra high.
@(private = "file")
CMT_INIT :: `{"type":"control_response","response":{"subtype":"success","request_id":"diri-models","response":{"models":[` +
	`{"value":"default","resolvedModel":"claude-opus-5-5","displayName":"Default (recommended)"},` +
	`{"value":"opus","resolvedModel":"claude-opus-5-5","displayName":"Opus","supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"],"supportsFastMode":true,"supportsAutoMode":true,"supportsThinkingOff":false},` +
	`{"value":"sonnet","resolvedModel":"claude-sonnet-5-5","displayName":"Sonnet","supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"],"supportsAutoMode":true,"supportsThinkingOff":false},` +
	`{"value":"claude-opus-4-6","resolvedModel":"claude-opus-4-6","displayName":"Opus 4.6","supportsEffort":true,"supportedEffortLevels":["low","medium","high","max"],"supportsThinkingOff":true}` +
	`]}}}` + "\n"

@(private = "file")
cmt_settings :: proc(model: string, available: string, effective := "") -> string {
	return fmt.tprintf(`{{"type":"control_response","response":{{"subtype":"success","request_id":"diri-settings","response":{{"effective":{{%s}},"applied":{{"model":"%s","ultracode":false%s}}}}}}}}` + "\n", effective, model, available)
}

@(private = "file")
cmt_supports :: proc(text: string) -> (out: map[string]Model_Supports) {
	list := make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
	out = make(map[string]Model_Supports, 8, context.temp_allocator)
	_ = models_parse_claude_init(text, &list, context.temp_allocator)
	for e in list do out[e.id] = e.supports
	return
}

// What each model can do comes from the CLI, and Ultracode only when workflows are on there.
@(test)
test_claude_modes_supports_from_cli :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	YES :: `,"ultracodeAvailable":true`
	NO :: `,"ultracodeAvailable":false`
	s := cmt_supports(strings.concatenate({CMT_INIT, cmt_settings("claude-opus-5-5", YES)}, context.temp_allocator))
	testing.expect_value(t, s["claude-opus-5-5"], Model_Supports{.Ultracode, .Fast, .Auto})
	testing.expect_value(t, s["opus"], Model_Supports{.Ultracode, .Fast, .Auto})
	testing.expect_value(t, s["claude-sonnet-5-5"], Model_Supports{.Ultracode, .Auto})
	testing.expect_value(t, s["claude-opus-4-6"], Model_Supports{.Thinking_Off})
	// The two answers can come in either order.
	s = cmt_supports(strings.concatenate({cmt_settings("claude-opus-5-5", YES), CMT_INIT}, context.temp_allocator))
	testing.expect(t, .Ultracode in s["claude-sonnet-5-5"], "settings first")

	off := [?]string{
		CMT_INIT, // a CLI that has no get_settings
		strings.concatenate({CMT_INIT, cmt_settings("claude-opus-5-5", "")}, context.temp_allocator), // or doesn't know Ultracode
		strings.concatenate({CMT_INIT, cmt_settings("claude-opus-5-5", NO)}, context.temp_allocator), // or has it off
		strings.concatenate({CMT_INIT, cmt_settings("claude-opus-4-6", NO, `"enableWorkflows":false`)}, context.temp_allocator),
		strings.concatenate({CMT_INIT, cmt_settings("claude-opus-4-6", NO, `"disableWorkflows":true`)}, context.temp_allocator),
	}
	for text, i in off {
		s = cmt_supports(text)
		testing.expectf(t, .Ultracode not_in s["claude-opus-5-5"], "case %d: no Ultracode", i)
		testing.expectf(t, .Fast in s["claude-opus-5-5"], "case %d: Fast doesn't depend on it", i)
	}
	// It starts with a model that can't run workflows: that says nothing about the others.
	s = cmt_supports(strings.concatenate({CMT_INIT, cmt_settings("claude-opus-4-6", NO)}, context.temp_allocator))
	testing.expect(t, .Ultracode in s["claude-opus-5-5"], "the others still can")
	testing.expect(t, .Ultracode not_in s["claude-opus-4-6"], "that one can't")
}

// The Opus that Claude Code doesn't list doesn't take Fast from the one it does: on 2.1.354, 5.6 is
// listed without it and 5.5 has it. Claude is asked about the added one.
@(test)
test_claude_modes_added_model_is_asked :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	first_party, _ := strings.replace(CMT_INIT, `"response":{"models":`, `"response":{"account":{"apiProvider":"firstParty","email":"a@b.c"},"models":`, 1, context.temp_allocator)
	text := strings.concatenate({first_party, cmt_settings("claude-opus-5-5", `,"ultracodeAvailable":true`, `"env":{"A":"claude-opus-5-6"}`)}, context.temp_allocator) // named in the person's settings: that doesn't count
	s := cmt_supports(text)
	testing.expect_value(t, s["claude-opus-5-5"], Model_Supports{.Ultracode, .Fast, .Auto})
	testing.expect_value(t, s["claude-opus-5-6"], Model_Supports{.Ultracode, .Auto})
	testing.expect(t, models_claude_named(text, "claude-opus-5-5") && !models_claude_named(text, "claude-opus-5-6"))
	answer :: proc(state: string) -> string {
		return fmt.tprintf(`{{"type":"control_response","response":{{"subtype":"success","request_id":"diri-models","response":{{"models":[],"fast_mode_state":"%s"}}}}}}`, state)
	}
	testing.expect(t, models_claude_fast_answer(answer("on")))
	testing.expect(t, !models_claude_fast_answer(answer("off")))
	testing.expect(t, !models_claude_fast_answer(""))
}

// Kept in the model cache. A cache from an older Diri doesn't have it, so Claude is asked again.
@(test)
test_claude_modes_model_cache :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	al := context.temp_allocator
	per: [Agent_Provider][dynamic]Model_Entry
	for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 4, al)
	append(&per[.Claude], Model_Entry{id = "a", label = "A", provider = .Claude, listed = true, supports = {.Fast, .Ultracode}})
	append(&per[.Claude], Model_Entry{id = "b", label = "B", provider = .Claude, listed = true})
	b := model_bank_build(&per, {.Claude = .Ok, .Codex = .Unavailable, .Gemini = .Unavailable, .Grok = .Unavailable, .Acp = .Unavailable}, 1234, al)
	b.src[.Claude] = {1234, 5, 6}
	text := models_cache_encode(b, al)
	c, ok := models_cache_decode(text, al)
	testing.expect(t, ok)
	testing.expect_value(t, c.specs[0].supports, Model_Supports{.Fast, .Ultracode})
	testing.expect_value(t, c.specs[1].supports, Model_Supports{})
	testing.expect_value(t, c.src[.Claude], Model_Source{1234, 5, 6})
	old, _ := strings.replace_all(text, `,"supports":[]`, "", al)
	old, _ = strings.replace_all(old, `,"supports":["ultracode","fast"]`, "", al)
	testing.expect(t, !strings.contains(old, "supports"))
	c, ok = models_cache_decode(old, al)
	testing.expect(t, ok && c.listed == 2, "an older cache still loads")
	testing.expect_value(t, c.src[.Claude], Model_Source{1234, 5, 0})
}

@(private = "file")
cmt_settings_of :: proc(argv: [dynamic]cstring) -> (s: string, n: int) {
	for i in 0 ..< len(argv) - 1 do if argv[i] != nil && string(argv[i]) == "--settings" && argv[i + 1] != nil do s, n = string(argv[i + 1]), n + 1
	return
}

// One --settings, whatever is on: the CLI reads only the last.
@(test)
test_claude_modes_argv :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	spec := Model_Spec{id = "claude-opus-5-5", provider = .Claude, supports = {.Fast, .Ultracode}}
	for sid in ([]string{"", "sid-1"}) do for code in ([]bool{false, true}) do for bits in 0 ..< 4 {
		spec.modes = transmute(Claude_Modes)u8(bits)
		s, n := cmt_settings_of(build_provider_argv(spec, sid, "hi", context.temp_allocator, nil, nil, true, .Auto, code))
		if bits == 0 && !code {
			testing.expect_value(t, n, 0)
			continue
		}
		testing.expect_value(t, n, 1)
		o := cmt_obj(s)
		testing.expect_value(t, json_obj_bool(o, "ultracode", false), .Ultracode in spec.modes)
		testing.expect_value(t, json_obj_bool(o, "fastMode", false), .Fast in spec.modes)
		env, _ := o["env"].(json.Object)
		testing.expect_value(t, json_obj_str(env, "CLAUDE_CODE_EXPERIMENTAL_CODE_MODE", ""), code ? "1" : "")
	}
	r := cmt_obj(claude_modes_request({.Ultracode}))
	testing.expect_value(t, json_obj_str(r, "subtype", ""), "apply_flag_settings")
	set := r["settings"].(json.Object)
	testing.expect(t, json_obj_bool(set, "ultracode", false) && !json_obj_bool(set, "fastMode", true), "both are said, so off is off")

	// A chat keeps its picks when its model can't use them, and a turn asks only for what it can.
	th := Store_Thread{claude_modes = {.Ultracode, .Fast}}
	testing.expect_value(t, claude_modes_spec({provider = .Claude, supports = {.Ultracode}}, &th).modes, Claude_Modes{.Ultracode})
	testing.expect_value(t, claude_modes_spec({provider = .Codex, supports = {.Fast}}, &th).modes, Claude_Modes{})
}

// Saved with the chat; a state file without them reads as off.
@(test)
test_claude_modes_state_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Store_State
	store_state_init(&s)
	defer store_state_destroy(&s)
	append(&s.groups, Store_Group{name = strings.clone("p"), path = strings.clone("/w/p")})
	append(&s.threads, Store_Thread{id = strings.clone("t-ultra"), model_id = strings.clone("claude-opus-5-5"), claude_modes = {.Ultracode}, fast_off = .Credits})
	append(&s.threads, Store_Thread{id = strings.clone("t-fast"), model_id = strings.clone("claude-opus-5-5"), claude_modes = {.Fast}})
	append(&s.threads, Store_Thread{id = strings.clone("t-off"), model_id = strings.clone("claude-opus-5-5")})
	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &s, true, false)
	text := strings.to_string(sb)
	testing.expect_value(t, strings.count(text, "ultracode"), 1)
	testing.expect_value(t, strings.count(text, "fast_mode"), 1)
	out: Store_State
	store_state_init(&out)
	defer store_state_destroy(&out)
	testing.expect(t, store_state_parse_json(transmute([]u8)text, &out))
	at :: proc(s: ^Store_State, id: string) -> ^Store_Thread {return &s.threads[store_find_thread(s, id)]}
	testing.expect_value(t, at(&out, "t-ultra").claude_modes, Claude_Modes{.Ultracode})
	testing.expect_value(t, at(&out, "t-ultra").fast_off, Fast_Off.Credits)
	testing.expect_value(t, at(&out, "t-fast").claude_modes, Claude_Modes{.Fast})
	testing.expect_value(t, at(&out, "t-off").claude_modes, Claude_Modes{})
	b := store_thread_branch_clone(at(&out, "t-ultra"), 0, "t-b", "b")
	defer store_thread_destroy(&b)
	testing.expect_value(t, b.claude_modes, Claude_Modes{.Ultracode})
}

// Unlike Code Mode, a chat that has started takes the change too. Claude's refusal turns Fast off,
// and picking it again asks again.
@(test)
test_claude_modes_op_and_refusal :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	append(&d.state.groups, Store_Group{name = strings.clone("p"), path = strings.clone("/w/p")})
	append(&d.state.threads, Store_Thread{id = strings.clone("t-1"), model_id = strings.clone("claude-opus-5-5"), claude_sid = strings.clone("sess-1"), running = true})
	th := &d.state.threads[0]
	op :: proc(d: ^Daemon, mode: string, on: bool) {
		claude_modes_daemon_handle_op(d, cmt_obj(fmt.tprintf(`{{"op":"set_claude_mode","thread_id":"t-1","mode":"%s","on":%v}}`, mode, on)))
	}
	op(&d, "ultracode", true)
	op(&d, "fast_mode", true)
	op(&d, "someday", true)
	testing.expect_value(t, th.claude_modes, Claude_Modes{.Ultracode, .Fast})
	op(&d, "ultracode", false)
	testing.expect_value(t, th.claude_modes, Claude_Modes{.Fast})

	job := Daemon_Job{thread_id = "t-1"}
	result :: proc(d: ^Daemon, job: ^Daemon_Job, tail: string) {
		claude_modes_result(d, job, cmt_obj(fmt.tprintf(`{{"type":"result"%s}}`, tail)))
	}
	REFUSED :: `,"fast_mode_state":"off","fast_mode_disabled_reason":"extra_usage_disabled"`
	result(&d, &job, REFUSED)
	testing.expect(t, .Fast in th.claude_modes, "that turn started before Fast was picked: its answer isn't about it")
	job.live.modes = {.Fast}
	for tail in ([]string{"", `,"fast_mode_state":"on"`, `,"fast_mode_state":"cooldown"`, `,"fast_mode_state":"off"`, `,"fast_mode_state":"off","fast_mode_disabled_reason":"network_error"`}) {
		result(&d, &job, tail)
		testing.expectf(t, .Fast in th.claude_modes && th.fast_off == .None, "stays on after %q", tail)
	}
	result(&d, &job, REFUSED)
	testing.expect_value(t, th.claude_modes, Claude_Modes{})
	testing.expect_value(t, th.fast_off, Fast_Off.Credits)
	op(&d, "fast_mode", true)
	testing.expect_value(t, th.claude_modes, Claude_Modes{.Fast})
	testing.expect_value(t, th.fast_off, Fast_Off.None)
}

// A new chat takes the home composer's picks with it, and the one after it starts without them.
@(test)
test_claude_modes_new_chat_send :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // the draft is the app's
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	c: Daemon_Client
	store_state_init(&c.state)
	defer store_state_destroy(&c.state)
	append(&c.state.threads, Store_Thread{id = strings.clone("t-x"), model_id = strings.clone("claude-opus-5-5")})
	saved := g_claude_modes_draft
	defer g_claude_modes_draft = saved
	g_claude_modes_draft = {.Ultracode, .Fast}
	sb := strings.builder_make(context.temp_allocator)
	claude_modes_write_send(&sb, &c, "")
	testing.expect_value(t, strings.to_string(sb), `,"ultracode":true,"fast_mode":true`)
	strings.builder_reset(&sb)
	claude_modes_write_send(&sb, &c, "t-x")
	testing.expect_value(t, strings.to_string(sb), "")
	th: Store_Thread
	claude_modes_daemon_new_thread(&th, cmt_obj(`{"op":"send","ultracode":true,"fast_mode":true}`))
	testing.expect_value(t, th.claude_modes, Claude_Modes{.Ultracode, .Fast})
}

@(test)
test_effort_max_usage_note :: proc(t: ^testing.T) {
	cl, cx := Model_Spec{provider = .Claude}, Model_Spec{provider = .Codex}
	testing.expect(t, len(effort_usage_note(cl, .Max)) > 0)
	for e in Effort_Level do if e != .Max do testing.expect_value(t, effort_usage_note(cl, e), "")
	testing.expect_value(t, effort_usage_note(cx, .Max), "") // Claude's own claim
}

// Through the real app_frame: the words stand on the highlighted model's row, a click turns one on
// and leaves the names up, nothing else moves, and the composer says what is on.
// DIRI_CLAUDE_MODES_PNG=<dir> also writes the frames.
@(test)
test_claude_modes_picker_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/claude-modes-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_CLAUDE_MODES_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	draft := g_claude_modes_draft
	defer {
		g_claude_modes_draft = draft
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
		effort_clear()
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none() // acp_catalog.odin
	defer acp_test_unlock_dirs()
	g_sc.talk = true
	defer g_sc.talk = false
	if !sc_reset(t, home) do return

	prev := models_bank_published()
	defer models_bank_publish(prev)
	per: [Agent_Provider][dynamic]Model_Entry
	for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 8)
	all := Effort_Set{.Low, .Medium, .High, .XHigh, .Max}
	append(&per[.Claude], Model_Entry{id = "claude-opus-5-5", label = "Claude Opus 5.5", provider = .Claude, listed = true, efforts = all, supports = {.Ultracode, .Fast, .Auto}})
	append(&per[.Claude], Model_Entry{id = "claude-fable-5-2", label = "Claude Fable 5.2", provider = .Claude, listed = true, efforts = all, supports = {.Ultracode, .Fast, .Auto}})
	append(&per[.Claude], Model_Entry{id = "claude-sonnet-5-5", label = "Claude Sonnet 5.5", provider = .Claude, listed = true, efforts = all, supports = {.Ultracode, .Auto}})
	append(&per[.Claude], Model_Entry{id = "claude-opus-4-6", label = "Claude Opus 4.6", provider = .Claude, listed = true, efforts = all - {.XHigh}})
	append(&per[.Codex], Model_Entry{id = "gpt-6.3-astra", label = "GPT-6.3-Astra", provider = .Codex, listed = true, efforts = all})
	append(&per[.Gemini], Model_Entry{id = "gemini-4-carbon", label = "Gemini 4 Carbon", provider = .Gemini, listed = true, efforts = {.Low, .High}, default_effort = .High})
	models_bank_publish(model_bank_build(&per, {.Claude = .Ok, .Codex = .Ok, .Gemini = .Ok, .Grok = .Unavailable, .Acp = .Unavailable}, 1, runtime.heap_allocator()))
	effort_clear()
	model_select_id(&g_app, "claude-opus-5-5")
	effort_choose(model_current(&g_app), .Medium)

	open :: proc() {
		g_app.beh.overlay_count = 0
		sc_settle()
		_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_MODE_MENU, kind = .Dropdown, roving_count = 1})
		model_line_open(0, 0)
		sc_settle(30)
	}
	hover :: proc(r: Rect) { // the tooltip waits on the wall clock (tooltips.odin)
		sc_frame(Event{kind = .Mouse_Move, x = r.x - 200, y = r.y})
		sc_settle(3)
		sc_frame(Event{kind = .Mouse_Move, x = r.x + r.w * 0.5, y = r.y + r.h * 0.5})
		time.sleep(time.Duration(f64(TIP_DELAY) * 1.2 * f64(time.Second)))
		sc_settle(20)
	}
	click :: proc(r: Rect) {
		x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
		sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
		sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
		sc_settle(3)
	}
	tip_text :: proc() -> string {return g_tip.vis.value > 0.5 ? string(g_tip.text[:g_tip.text_n]) : ""}
	th := app_active_store_thread(&g_app)
	if !testing.expect(t, th != nil, "a chat is open") do return
	th.claude_modes = {}

	sc_shot("00-composer-off")
	open()
	ultra, fast := model_line_mode_rect(.Ultracode), model_line_mode_rect(.Fast)
	if !testing.expect(t, ultra.w > 0 && fast.w > 0, "both are on the row of a model that has them") do return
	testing.expect(t, fast.x >= ultra.x + ultra.w - 0.5, "side by side")
	sc_shot("01-off")
	hover(ultra)
	testing.expect_value(t, tip_text(), claude_mode_tip(.Ultracode, .None))
	sc_shot("02-ultracode-tip")
	click(ultra)
	th = app_active_store_thread(&g_app)
	if !testing.expect(t, th != nil, "the chat is still open") do return
	testing.expect_value(t, th.claude_modes, Claude_Modes{.Ultracode})
	testing.expect(t, g_app.beh.overlay_count > 0, "the names stay up")
	testing.expect_value(t, model_line_mode_rect(.Ultracode), ultra)
	testing.expect_value(t, model_line_mode_rect(.Fast), fast)
	click(fast)
	testing.expect_value(t, th.claude_modes, Claude_Modes{.Ultracode, .Fast})
	sc_shot("03-both-on")

	// On a model without one, only the other is offered, and the composer doesn't say it.
	testing.expect_value(t, model_chip(model_spec_by_id("claude-sonnet-5-5"), true).modes, Mln_Modes{.Ultracode})
	testing.expect_value(t, model_chip(model_spec_by_id("claude-opus-4-6"), true).modes, Mln_Modes{})
	testing.expect_value(t, model_chip(model_spec_by_id("gpt-6.3-astra"), true).modes, Mln_Modes{})
	for id in ([]string{"claude-sonnet-5-5", "claude-opus-4-6"}) {
		g, ok := model_line_row(id)
		if !testing.expect(t, ok) do return
		sc_frame(Event{kind = .Mouse_Move, x = g.hit.x + 20, y = g.cy})
		sc_settle(12)
		testing.expect_value(t, model_line_highlighted(), id)
		testing.expect_value(t, model_line_mode_rect(.Ultracode).w > 0, id == "claude-sonnet-5-5")
		testing.expect_value(t, model_line_mode_rect(.Fast).w > 0, false)
		sc_shot(id)
	}

	g_app.beh.overlay_count = 0
	sc_settle(30)
	c := model_chip(model_current(&g_app), true)
	testing.expect_value(t, c.modes, Mln_Modes{.Ultracode, .Fast})
	sc_shot("04-composer-on")

	// Claude refused Fast: it is off, and says why.
	th.claude_modes, th.fast_off = {.Ultracode}, .Credits
	open()
	hover(model_line_mode_rect(.Fast))
	testing.expect_value(t, tip_text(), fast_off_text(.Credits))
	sc_shot("05-fast-refused")

	// Max says what it costs while it is the level, without the pointer on it.
	effort_choose(model_current(&g_app), .Max)
	open()
	sc_frame(Event{kind = .Mouse_Move, x = 20, y = 20})
	time.sleep(time.Duration(f64(TIP_DELAY) * 1.2 * f64(time.Second)))
	sc_settle(20)
	testing.expect_value(t, tip_text(), effort_usage_note(model_current(&g_app), .Max))
	sc_shot("06-max")
	g_app.dark_mode = false
	sc_settle(5)
	sc_shot("07-max-light")
	g_app.dark_mode = true

	// Narrow windows: they stay on the chosen model's row down to where only its levels fit.
	g_app.beh.overlay_count = 0
	for size in ([][2]f32{{1000, 700}, {760, 520}, {700, 480}, {640, 420}}) {
		_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_MODE_MENU, kind = .Dropdown, roving_count = 1})
		model_line_open(0, 0)
		dark: bool
		ime: [4]f32
		for _ in 0 ..< 40 {
			diri_os_headless_frame_tick()
			_ = app_frame(nil, 0, size.x, size.y, 1.0 / 60, g_sc.quads, g_sc.qcap, &g_sc.qc, &g_sc.bg, &dark, &ime)
		}
		g, _ := model_line_row("claude-opus-5-5")
		testing.expectf(t, g.line.w > 0 && g.code.w > 0, "%v: the level and Code Mode never go", size)
		// Ultracode is on: it can be turned off at every size, both are there from 700 up, and a
		// narrow composer still says it.
		for m in Claude_Mode do if size.x >= 700 || m in th.claude_modes {
			r := model_line_mode_rect(m == .Ultracode ? .Ultracode : .Fast)
			testing.expectf(t, r.w > 0 && r.x + r.w <= size.x - 4, "%v: %v at %v", size, m, r)
		}
		if len(g_sc.png) > 0 {
			bg := g_sc.bg
			bg[3] = 1
			_ = diri_os_headless_render_png(strings.clone_to_cstring(fmt.tprintf("%s/narrow-%.0f.png", g_sc.png, size.x), context.temp_allocator), g_sc.qc, size.x, size.y, &bg[0])
		}
		if size.x == 640 {
			// Turned off there, neither word goes from under the pointer. Whether Fast is beside it at
			// all depends on the window's chrome: the chat runs to the edges off the Mac, and there the
			// level's word still fits with Ultracode alone.
			u, f := model_line_mode_rect(.Ultracode), model_line_mode_rect(.Fast)
			x, y := u.x + u.w * 0.5, u.y + u.h * 0.5
			for e in ([3]Event{{kind = .Mouse_Move, x = x, y = y}, {kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)}, {kind = .Mouse_Up, x = x, y = y}}) {
				ev := e
				diri_os_headless_frame_tick()
				_ = app_frame(&ev, 1, size.x, size.y, 1.0 / 60, g_sc.quads, g_sc.qcap, &g_sc.qc, &g_sc.bg, &dark, &ime)
			}
			th = app_active_store_thread(&g_app)
			testing.expect_value(t, th.claude_modes, Claude_Modes{})
			testing.expect_value(t, model_line_mode_rect(.Ultracode), u)
			testing.expect_value(t, model_line_mode_rect(.Fast), f)
			th.claude_modes = {.Ultracode}
		}
		g_app.beh.overlay_count = 0
	}
}
