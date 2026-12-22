package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// What codex-cli 0.172 answers to model/list for a model with two faster tiers (trimmed).
@(private = "file")
CXM_APPSERVER_LIST :: `{"id":3,"result":{"data":[{"id":"gpt-6.2-sol","model":"gpt-6.2-sol","displayName":"GPT-6.2-Sol","hidden":false,"supportedReasoningEfforts":[{"reasoningEffort":"low"},{"reasoningEffort":"high"}],"additionalSpeedTiers":["fast","ultrafast"],"serviceTiers":[{"id":"priority","name":"Fast","description":"2x speed, increased usage"},{"id":"ultrafast","name":"Ultrafast","description":"The fastest available responses for latency-sensitive work."}],"defaultServiceTier":null},{"id":"gpt-6-luna","model":"gpt-6-luna","displayName":"GPT-6-Luna","hidden":false,"serviceTiers":[]}]}}`

@(private = "file")
cxm_obj :: proc(text: string) -> json.Object {
	v, _ := json.parse_string(text, allocator = context.temp_allocator)
	o, _ := v.(json.Object)
	return o
}

@(private = "file")
cxm_entry :: proc(es: []Model_Entry, id: string) -> (Model_Entry, bool) {
	for e in es do if e.id == id do return e, true
	return {}, false
}

// The tiers are the CLI's own: ids, names and descriptions from model/list and models_cache.json,
// none from the deprecated additionalSpeedTiers (whose "fast" is no tier id).
@(test)
test_codex_tiers_from_the_cli :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	es := make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
	listed, _ := models_parse_codex_appserver(CXM_APPSERVER_LIST, &es, context.temp_allocator)
	testing.expect(t, listed)
	sol, ok := cxm_entry(es[:], "gpt-6.2-sol")
	if !testing.expect(t, ok && len(sol.tiers) == 2) do return
	testing.expect_value(t, sol.tiers[0].id, "priority")
	testing.expect_value(t, sol.tiers[0].name, "Fast")
	testing.expect_value(t, sol.tiers[0].desc, "2x speed, increased usage")
	testing.expect_value(t, sol.tiers[1].id, "ultrafast")
	luna, _ := cxm_entry(es[:], "gpt-6-luna")
	testing.expect_value(t, len(luna.tiers), 0)

	// models_cache.json (the fixture under every test) has them as service_tiers.
	fx := model_spec_by_id("gpt-6.2-astra")
	testing.expect(t, len(fx.tiers) == 1 && fx.tiers[0].id == "priority" && fx.tiers[0].name == "Fast")
	testing.expect_value(t, len(model_spec_by_id("gpt-6.1-terra").tiers), 0)
}

// model-cache.json keeps them (an additive "tiers" key), and a cache from before has none.
@(test)
test_codex_tiers_cache_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	text := models_cache_encode(models_bank(), context.temp_allocator)
	testing.expect(t, strings.contains(text, `"tiers":[{"id":"priority","name":"Fast","description":"2x speed, increased usage"},{"id":"ultrafast"`))
	b, ok := models_cache_decode(text, context.temp_allocator)
	if !testing.expect(t, ok && b != nil) do return
	found := false
	for s in b.specs[:b.count] do if s.id == "gpt-6.2-sol" {
		found = true
		testing.expect(t, len(s.tiers) == 2 && s.tiers[1].id == "ultrafast" && s.tiers[1].name == "Ultrafast")
		testing.expect(t, strings.has_prefix(s.tiers[1].desc, "The fastest"))
	}
	testing.expect(t, found)
	old, ok_old := models_cache_decode(`{"version":2,"fetched_at":1,"providers":{"codex":{"status":"ok","models":[{"id":"gpt-6.2-sol","label":"GPT-6.2-Sol","short":"GPT-6.2-Sol","listed":true}]}}}`, context.temp_allocator)
	testing.expect(t, ok_old && old.count == 1 && len(old.specs[0].tiers) == 0)
}

// What a new chat starts with holds for all its models; a model without the chosen tier runs at standard; never chosen,
// nothing is sent. The picker's click goes standard, each tier, standard.
@(test)
test_codex_speed_choice :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer effort_clear()
	effort_clear()
	sol, astra, terra := model_spec_by_id("gpt-6.2-sol"), model_spec_by_id("gpt-6.2-astra"), model_spec_by_id("gpt-6.1-terra")
	testing.expect_value(t, speed_wire_for_model("gpt-6.2-sol", nil), "")
	_, on := speed_for_spec(sol, nil)
	testing.expect(t, !on)

	speed_select(.Codex, speed_next(sol, nil))
	testing.expect_value(t, speed_selected(.Codex), "priority")
	testing.expect_value(t, speed_wire_for_model("gpt-6.2-astra", nil), "priority")
	testing.expect_value(t, speed_wire_for_model("gpt-6.1-terra", nil), SPEED_STANDARD) // has none
	testing.expect_value(t, model_trigger_label(sol, nil), "GPT-6.2-Sol · Fast")
	speed_select(.Codex, speed_next(sol, nil))
	testing.expect_value(t, speed_selected(.Codex), "ultrafast")
	testing.expect_value(t, speed_wire_for_model("gpt-6.2-astra", nil), SPEED_STANDARD) // Ultrafast is Sol's only
	_, astra_on := speed_for_spec(astra, nil)
	testing.expect(t, !astra_on)
	speed_select(.Codex, speed_next(sol, nil))
	testing.expect_value(t, speed_selected(.Codex), SPEED_STANDARD)
	testing.expect_value(t, speed_wire_for_model("gpt-6.2-sol", nil), SPEED_STANDARD)
	testing.expect_value(t, model_trigger_label(sol, nil), "GPT-6.2-Sol")
	speed_select(.Codex, speed_next(astra, nil))
	speed_select(.Codex, speed_next(astra, nil))
	testing.expect_value(t, speed_selected(.Codex), SPEED_STANDARD) // Fast, then standard again
	speed_select(.Codex, speed_next(terra, nil)) // nothing to choose
	testing.expect_value(t, speed_selected(.Codex), SPEED_STANDARD)
	testing.expect_value(t, speed_selected(.Claude), "")
	testing.expect_value(t, speed_wire_for_model("claude-opus-5-5", nil), "")
	testing.expect_value(t, speed_wire_for_model("codex", nil), "") // the CLI's own default: its config decides
}

// effort.json gets a "speed" object beside what was there, and reads back; a file without it is
// standard everywhere.
@(test)
test_codex_speed_effort_file :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer effort_clear()
	effort_clear()
	effort_decode(`{"codex":"high","models":[{"id":"gpt-6.2-sol","level":"low"}]}`)
	testing.expect_value(t, speed_selected(.Codex), "")
	speed_select(.Codex, "priority")
	text := effort_encode()
	testing.expect_value(t, text, `{"codex":"high","models":[{"id":"gpt-6.2-sol","level":"low"}],"speed":{"codex":"priority"}}` + "\n")
	effort_clear()
	effort_decode(text)
	testing.expect_value(t, speed_selected(.Codex), "priority")
	testing.expect_value(t, effort_selected(.Codex), Effort_Level.High)
	effort_clear()
	speed_select(.Codex, "ultrafast")
	testing.expect_value(t, effort_encode(), `{"speed":{"codex":"ultrafast"}}` + "\n")
	speed_select(.Codex, strings.repeat("x", CODEX_TIER_ID_MAX + 1, context.temp_allocator)) // not a tier any CLI lists
	testing.expect_value(t, speed_selected(.Codex), "ultrafast")
}

@(private = "file")
cxm_argv_has :: proc(argv: [dynamic]cstring, want: string) -> bool {
	for a in argv do if a != nil && string(a) == want do return true
	return false
}

// Remote chats run `codex exec`: the tier goes as -c service_tier=, fresh or resumed; standard sends nothing.
@(test)
test_codex_speed_exec_argv :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer effort_clear()
	effort_clear()
	sol := model_spec_by_id("gpt-6.2-sol")
	sol.speed = "priority"
	for sid in ([]string{"", "sid-1"}) do testing.expect(t, cxm_argv_has(build_provider_argv(sol, sid, "hi"), `service_tier="priority"`), "fast")
	sol.speed = SPEED_STANDARD
	for sid in ([]string{"", "sid-1"}) {
		argv := build_provider_argv(sol, sid, "hi")
		for a in argv do if a != nil do testing.expect(t, !strings.has_prefix(string(a), "service_tier="), "standard: nothing")
	}
}

// Saved with the chat and read back by both state readers; absent means off and no goal.
@(test)
test_codex_modes_state_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Store_State
	store_state_init(&s)
	defer store_state_destroy(&s)
	append(&s.groups, Store_Group{name = strings.clone("p"), path = strings.clone("/w/p")})
	append(&s.threads, Store_Thread{id = strings.clone("t-on"), model_id = strings.clone("gpt-6.2-sol"), codex_persistent = true, codex_goal = .Budget_Limited})
	append(&s.threads, Store_Thread{id = strings.clone("t-off"), model_id = strings.clone("gpt-6.2-sol")})
	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &s, true, false)
	text := strings.to_string(sb)
	testing.expect(t, strings.contains(text, `"codex_persistent":true,"codex_goal":"budgetLimited"`))
	testing.expect_value(t, strings.count(text, `"codex_persistent"`), 1)
	out: Store_State
	store_state_init(&out)
	defer store_state_destroy(&out)
	testing.expect(t, store_state_parse_json(transmute([]u8)text, &out))
	on := &out.threads[store_find_thread(&out, "t-on")]
	off := &out.threads[store_find_thread(&out, "t-off")]
	testing.expect(t, on.codex_persistent && on.codex_goal == .Budget_Limited)
	testing.expect(t, !off.codex_persistent && off.codex_goal == .None)
	for g in Codex_Goal do testing.expect_value(t, codex_goal_parse(codex_goal_wire(g)), g)
	testing.expect(t, !codex_goal_open(.None) && !codex_goal_open(.Complete) && codex_goal_open(.Paused) && codex_goal_open(.Active))
}

// A new chat takes the composer's pick; a chat's own is changed with set_codex_persistent, which a
// running Codex process hears too; the send for an existing chat carries nothing.
@(test)
test_codex_persistent_ops :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer {
		for &j in d.jobs do daemon_job_destroy(&j)
		delete(d.jobs)
		store_state_destroy(&d.state)
	}
	th := Store_Thread{id = strings.clone("t-p"), model_id = strings.clone("gpt-6.2-sol"), group_idx = -1}
	obj := cxm_obj(`{"codex_persistent":true}`)
	codex_modes_daemon_new_thread(&th, obj)
	testing.expect(t, th.codex_persistent)
	th.codex_goal = .Active
	append(&d.state.threads, th)
	r := new(Codex_Run)
	r.persistent, r.goal = true, .Active
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-p"), provider = .Codex, codex = r, pid = -1, stdin_fd = -1, stdout_fd = -1, stderr_fd = -1}) // no fds: destroying it must close none
	codex_modes_daemon_handle_op(&d, cxm_obj(`{"op":"set_codex_persistent","thread_id":"t-p","on":false}`))
	testing.expect(t, !d.state.threads[0].codex_persistent)
	testing.expect(t, !r.persistent && r.goal_clear, "the next turn clears the goal")
	codex_modes_daemon_handle_op(&d, cxm_obj(`{"op":"set_codex_persistent","thread_id":"t-p","on":true}`))
	testing.expect(t, d.state.threads[0].codex_persistent && r.persistent)
	codex_modes_daemon_handle_op(&d, cxm_obj(`{"op":"set_codex_persistent","thread_id":"nope","on":true}`))

	c: Daemon_Client
	store_state_init(&c.state)
	defer store_state_destroy(&c.state)
	g_codex_persistent_draft = true
	defer g_codex_persistent_draft = false
	sb := strings.builder_make(context.temp_allocator)
	codex_modes_write_send(&sb, &c, "", "claude-opus-5-5")
	testing.expect_value(t, strings.to_string(sb), `,"codex_persistent":true`)
	append(&c.state.threads, Store_Thread{id = strings.clone("t-x")})
	strings.builder_reset(&sb)
	codex_modes_write_send(&sb, &c, "t-x", "gpt-6.2-sol")
	testing.expect_value(t, strings.to_string(sb), "")
}

// The picker's words for a model: Codex has Persistent and its speed (when the CLI lists one) after
// the level; Gemini none. The speed says what a click turns on, with room for its longest name.
@(test)
test_codex_picker_switches :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer effort_clear()
	effort_clear()
	g_codex_persistent_draft = false
	defer g_codex_persistent_draft = false
	had := g_app.client.has_state // the composer of no chat: its picks are the drafts
	g_app.client.has_state = false
	defer g_app.client.has_state = had

	sol := model_spec_by_id("gpt-6.2-sol")
	offered, on, _ := mln_modes_for(sol)
	testing.expect_value(t, offered, Mln_Modes{.Persistent, .Speed})
	testing.expect_value(t, on, Mln_Modes{})
	testing.expect_value(t, mln_mode_label(sol, .Persistent), "Persistent")
	testing.expect_value(t, mln_mode_label(sol, .Speed), "Fast")
	testing.expect_value(t, speed_longest_name(sol), "Ultrafast")
	testing.expect_value(t, mln_mode_tip(sol, .Speed, .None), "2x speed, increased usage")
	testing.expect_value(t, model_chip(sol, true).modes, Mln_Modes{}) // all off: the composer says nothing

	speed_cycle(&g_app, sol)
	speed_cycle(&g_app, model_spec_by_id("gpt-6.2-sol"))
	g_codex_persistent_draft = true
	sol = model_spec_by_id("gpt-6.2-sol")
	_, on, _ = mln_modes_for(sol)
	testing.expect_value(t, on, Mln_Modes{.Persistent, .Speed})
	testing.expect_value(t, mln_mode_label(sol, .Speed), "Ultrafast")
	testing.expect_value(t, model_chip(sol, true).modes, Mln_Modes{.Persistent, .Speed})
	testing.expect_value(t, model_chip(sol).modes, Mln_Modes{}) // only the composer in use
	testing.expect(t, !model_chip(sol, true).code, "Code Mode is Claude's")

	offered, _, _ = mln_modes_for(model_spec_by_id("gpt-6.1-terra")) // no faster tier
	testing.expect_value(t, offered, Mln_Modes{.Persistent})
	offered, _, _ = mln_modes_for(model_spec_by_id("gemini-4-neon-high"))
	testing.expect_value(t, offered, Mln_Modes{})
}

// The words in the picker, dark and light, over a Codex chat: a click on the speed goes Fast,
// Ultrafast, standard; a click on Persistent turns it on; nothing beside the name moves; the
// composer then says what is on. DIRI_CODEX_MODES_PNG=<dir> also writes the frames.
@(test)
test_codex_modes_picker_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/codex-modes-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_CODEX_MODES_PNG", context.allocator)
	g_sc.png = ""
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
		g_sc.png = ""
		effort_clear()
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none() // acp_catalog.odin
	defer acp_test_unlock_dirs()

	// Codex's models as codex-cli 0.172 listed them (model/list), levels and tiers included.
	lv := `[{"reasoningEffort":"low"},{"reasoningEffort":"medium"},{"reasoningEffort":"high"},{"reasoningEffort":"xhigh"},{"reasoningEffort":"max"},{"reasoningEffort":"ultra"}]`
	fast := `{"id":"priority","name":"Fast","description":"2x speed, increased usage"}`
	list := fmt.tprintf(`{{"id":3,"result":{{"data":[{{"model":"gpt-6.3-astra","displayName":"GPT-6.3-Astra","supportedReasoningEfforts":%s,"serviceTiers":[%s]}},{{"model":"gpt-6.2-sol","displayName":"GPT-6.2-Sol","supportedReasoningEfforts":%s,"serviceTiers":[%s,{{"id":"ultrafast","name":"Ultrafast","description":"The fastest available responses for latency-sensitive work."}}]}},{{"model":"gpt-6.1-terra","displayName":"GPT-6.1-Terra","supportedReasoningEfforts":%s,"serviceTiers":[{{"id":"priority","name":"Fast","description":"1.5x speed"}}]}},{{"model":"gpt-6-luna","displayName":"GPT-6-Luna","supportedReasoningEfforts":%s,"serviceTiers":[%s]}}]}}}}`, lv, fast, lv, fast, lv, lv, fast)
	es := make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
	_, _ = models_parse_codex_appserver(list, &es, runtime.heap_allocator())
	was := models_bank_published()
	b := models_bank()
	models_bank_publish(model_bank_with(b, .Codex, es[:], .Ok, b.src[.Codex], runtime.heap_allocator()))
	defer models_bank_publish(was)

	SOL :: "gpt-6.2-sol"
	open :: proc() {
		g_app.beh.overlay_count = 0
		_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_MODE_MENU, kind = .Dropdown, roving_count = i32(len(model_catalog_slice())), roving_index = i32(model_row_by_id(model_selected_id()))})
		model_line_open(0, 0)
		sc_settle()
	}
	row :: proc() -> Mln_Row_Geo {
		g, _ := model_line_row(SOL)
		return g
	}
	at :: proc(m: Mln_Mode) -> Rect {return row().modes[m]}
	click :: proc(r: Rect) {
		x, y := r.x + r.w * 0.6, r.y + r.h * 0.5
		sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
		sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
		sc_settle(12)
	}

	talk := `{"from_user":true,"text":"The nightly import keeps timing out on the larger tenants. Can you find where the time goes?"},{"text":"Most of it is in the dedupe pass. It loads every existing row for the tenant before it writes anything, so the big tenants spend minutes reading before the first insert.\n\n- The read is one query with no limit\n- Each batch compares against the whole set in memory\n- The timeout is the job runner's, at ten minutes\n\nA unique index on the source id lets the insert skip duplicates by itself, and the dedupe pass can go."}`
	for dark in ([2]bool{true, false}) {
		effort_clear()
		g_sc.png = ""
		dir: string // on the heap: each frame frees the temp allocator (app_frame)
		defer delete(dir)
		if has_png {
			dir = fmt.aprintf("%s/%s", png, dark ? "dark" : "light")
			_ = os.make_directory_all(dir)
			g_sc.png = dir
		}
		state := fmt.tprintf(`{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":%v,"ui_zoom":1.0,"sidebar_width":260.0,"alerts_on":false,"sounds_on":false,"default_model":"%s","last_active_thread_id":"s-a"}},"groups":[{{"name":"importer","path":"%s/importer"}}],"threads":[{{"id":"s-a","group_idx":0,"title":"Nightly import timeouts","cwd":"%s","model_id":"%s","last_provider":"codex","running":false,"updated_at":%d,"messages":[%s]}}]}}`, dark, SOL, home, home, SOL, diri_now_unix(), talk)
		if !sc_load(t, home, state, "s-a") do return
		model_select_id(&g_app, SOL)
		effort_choose(model_spec_by_id(SOL), .High)
		th := app_active_store_thread(&g_app)
		if !testing.expect(t, th != nil, "the chat is open") do return

		open()
		g := row()
		if !testing.expect(t, g.modes[.Persistent].w > 0 && g.modes[.Speed].w > 0, "Persistent and the speed after the level") do return
		testing.expect(t, g.modes[.Persistent].x > g.line.x + g.line.w && g.modes[.Speed].x > g.modes[.Persistent].x, "in that order, past the line")
		SPEED :: Mln_Mode.Speed
		PERSIST :: Mln_Mode.Persistent
		line_x := g.line.x
		speed_r := g.modes[.Speed]
		sc_shot("01-off")
		click(at(SPEED))
		testing.expect_value(t, chat_speed(app_active_store_thread(&g_app)), "priority")
		testing.expect_value(t, row().line.x, line_x)
		testing.expect_value(t, row().modes[.Speed], speed_r) // room was kept for the longest name
		sc_shot("02-fast")
		click(at(SPEED))
		testing.expect_value(t, chat_speed(app_active_store_thread(&g_app)), "ultrafast")
		testing.expect_value(t, row().line.x, line_x)
		sc_shot("03-ultrafast")
		click(at(SPEED))
		testing.expect_value(t, chat_speed(app_active_store_thread(&g_app)), SPEED_STANDARD)
		click(at(SPEED))
		click(at(PERSIST))
		testing.expect_value(t, speed_selected(.Codex), "") // new chats are left alone
		th = app_active_store_thread(&g_app)
		if !testing.expect(t, th != nil, "the chat is still open") do return // a crash here would hold g_dterm_test_mu for good
		testing.expect(t, th.codex_persistent, "a click turns Persistent on")
		testing.expect(t, g_app.beh.overlay_count > 0, "the names stay up")
		testing.expect_value(t, row().line.x, line_x)
		sc_shot("04-fast-persistent")
		if dark {
			r := at(SPEED)
			sc_frame(Event{kind = .Mouse_Move, x = r.x + r.w * 0.5, y = r.y + r.h * 0.5})
			time.sleep(time.Duration(f64(TIP_DELAY) * 1.2 * f64(time.Second))) // tooltips.odin waits on the wall clock
			sc_settle(20)
			sc_shot("05-tip")
		}
		sc_frame(Event{kind = .Key_Down, key = .Escape})
		sc_frame(Event{kind = .Mouse_Move, x = 900, y = 200}) // no tooltip over the composer
		sc_settle(40)
		testing.expect_value(t, model_chip(model_current(&g_app), true).modes, Mln_Modes{.Persistent, .Speed}) // the composer says what is on
		sc_shot("06-composer")
	}
}
