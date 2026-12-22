package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:strings"
import "core:testing"

@(private = "file")
ml_move :: proc(x, y: f32) {sc_frame(Event{kind = .Mouse_Move, x = x, y = y})}

// A pointer moving in a straight line, one event a frame.
@(private = "file")
ml_glide :: proc(a, b: [2]f32, n: int) {
	for i in 1 ..= n do ml_move(a.x + (b.x - a.x) * f32(i) / f32(n), a.y + (b.y - a.y) * f32(i) / f32(n))
}

@(private = "file")
ml_press :: proc(p: [2]f32) {sc_frame(Event{kind = .Mouse_Down, x = p.x, y = p.y, key = Key_Code(1)})}

@(private = "file")
ml_let_go :: proc(p: [2]f32) {sc_frame(Event{kind = .Mouse_Up, x = p.x, y = p.y})}

@(private = "file")
ml_mid :: proc(r: Rect) -> [2]f32 {return {r.x + r.w * 0.5, r.y + r.h * 0.5}}

@(private = "file")
ml_level :: proc(id: string) -> Effort_Level {return effort_current(&g_app, model_spec_by_id(id))}

@(private = "file")
ml_stop :: proc(g: Mln_Row_Geo, e: Effort_Level) -> [2]f32 {
	for x := g.line.x + 1; x < g.line.x + g.line.w; x += 1 do if g.opts[mln_level_at(g.line, g.n, x)] == e do return {x + 6, g.cy}
	return {}
}

// The composer's model picker through the real app_frame (headless Metal): opening it changes
// nothing, a look changes nothing, one click takes a model and its level, and a pointer on its way to
// a name keeps that name's provider. DIRI_PICKER_PNG=<dir> also writes the frames.
@(test)
test_model_line_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/model-line-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PICKER_PNG", context.allocator)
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

	g_frame_now = diri_os_frame_time()
	g_frame_test_dt = 1.0 / 60 // frame_clock.odin
	defer {
		g_frame_test_dt = 0
		g_app.clock_start_s = diri_os_media_time() - g_app.elapsed_sec // the clock doesn't go back
	}

	cat := model_catalog_slice()
	// Levels as the CLIs report them (the test catalog has none).
	saved_eff := make([]Effort_Set, len(cat), context.temp_allocator)
	for &m, i in cat {
		saved_eff[i] = m.efforts
		if m.provider == .Claude do m.efforts = {.Low, .Medium, .High, .XHigh, .Max}
		if m.provider == .Codex do m.efforts = {.Low, .Medium, .High, .XHigh, .Max, .Ultra, .Persistent}
	}
	defer for &m, i in model_catalog_slice() do if i < len(saved_eff) do m.efforts = saved_eff[i]
	effort_clear()
	defer effort_clear()
	g_mln = {at = -1, look = -1}
	spec := model_current(&g_app)
	if !testing.expect(t, spec.provider == .Claude, "a Claude model is chosen") do return
	effort_choose(spec, .High)
	sc_settle()
	sc_shot("01-closed")

	closed :: proc() -> bool {return g_app.beh.overlay_count == 0}
	away :: proc() {
		ml_move(700, 200)
		sc_settle(20)
	}
	typed :: proc(s: string) {
		ev := Event{kind = .Text, text_len = i32(len(s))}
		copy(ev.text[:], s)
		sc_frame(ev)
		sc_settle(3)
	}
	away()
	btn := g_mln.trigger
	if !testing.expect(t, btn.w > 0, "the model button is in the composer") do return
	cy := btn.y + btn.h * 0.5

	// 1. Opened from anywhere on the button, with the pointer not quite still: nothing changes, and
	// the name is where it was. Pressed again, it closes.
	for at in ([5]f32{COMPOSER_CHIP_LOGO_X, COMPOSER_CHIP_LABEL_X + 2, btn.w * 0.5, btn.w * 0.7, btn.w - 12}) {
		p := [2]f32{btn.x + at, cy}
		ml_press(p)
		ml_let_go(p)
		for d in ([5][2]f32{{1, 0}, {-1, 1}, {2, -1}, {3, 2}, {-4, -2}}) do ml_move(p.x + d.x, p.y + d.y)
		sc_settle(20)
		testing.expectf(t, !closed() && g_mln.tab == "claude" && model_line_highlighted() == spec.id && g_mln.look < 0, "opened at %.0f: %s %s %d", at, g_mln.tab, model_line_highlighted(), g_mln.look)
		g, _ := model_line_row(spec.id)
		testing.expect(t, abs(g.cy - cy) < 0.6 && abs(g.hit.x + 10 - (btn.x + COMPOSER_CHIP_LABEL_X)) < 0.6, "the name hasn't moved")
		testing.expect_value(t, ml_level(spec.id), Effort_Level.High)
		ml_press(p)
		ml_let_go(p)
		sc_settle(12)
		testing.expectf(t, closed() && model_selected_id() == spec.id && ml_level(spec.id) == .High, "pressed again at %.0f it closes as it was", at)
		away()
	}

	// 2. The entrance, and the pointer's ways.
	start := [2]f32{btn.x + 60, cy}
	ml_press(start)
	ml_let_go(start)
	for i in 0 ..< 8 {
		sc_shot(fmt.tprintf("02-opening-%d", i))
		sc_frame()
	}
	sc_settle()
	sc_shot("03-open")
	// The models Claude keeps apart come out with a click and go back with another; nothing else changes.
	{
		more_at :: proc(cat: []Model_Spec) -> (p: [2]f32, extra: int) {
			rows := mln_rows(cat)
			l := mln_layout(cat, rows)
			for r, k in rows {
				if r.kind == .More do p = {l.band - 20, l.y0 - f32(k) * MLN_ROW}
				if r.kind == .Model && cat[r.mi].more do extra += 1
			}
			return
		}
		p, extra := more_at(cat)
		testing.expect(t, p != {} && extra == 0, "kept apart until asked for")
		ml_glide(start, p, 12)
		sc_settle(12)
		ml_press(p)
		ml_let_go(p)
		sc_settle(20)
		sc_shot("03-open-more")
		p, extra = more_at(cat)
		testing.expect_value(t, extra, 3)
		testing.expect(t, !closed() && model_selected_id() == spec.id, "nothing is chosen by looking")
		testing.expect_value(t, model_line_code_rect(), Rect{}) // "Fewer models" isn't a model
		ml_move(p.x, p.y)
		ml_press(p)
		ml_let_go(p)
		sc_settle(20)
		_, extra = more_at(cat)
		testing.expect_value(t, extra, 0)
		ml_glide(p, start, 12)
		sc_settle(20)
	}
	codex, gemini := ml_mid(model_line_tab_rect("codex")), ml_mid(model_line_tab_rect("gemini"))
	ml_glide(start, codex, 20)
	sc_settle(20)
	testing.expect_value(t, g_mln.tab, "codex")
	sc_shot("04-codex")
	// Up and to the right, over the next logos, to the far end of a name.
	rows := mln_rows(cat)
	if !testing.expect(t, len(rows) > 2) do return
	far := picker_pick(cat, rows[1])
	for n in ([3]int{8, 20, 60}) {
		g, _ := model_line_row(far)
		to := [2]f32{g.hit.x + g.hit.w - 12, g.cy}
		for i in 1 ..= n {
			ml_move(codex.x + (to.x - codex.x) * f32(i) / f32(n), codex.y + (to.y - codex.y) * f32(i) / f32(n))
			testing.expectf(t, g_mln.tab == "codex", "on the way to a Codex name, %d frames: %s", n, g_mln.tab)
		}
		sc_settle(12)
		testing.expect_value(t, model_line_highlighted(), far)
		ml_move(codex.x, codex.y)
		sc_settle(20)
	}
	ml_glide(codex, gemini, 8)
	testing.expect_value(t, g_mln.tab, "gemini") // straight across: at once
	sc_settle(20)
	sc_shot("05-gemini")
	ml_glide(gemini, codex, 8)
	sc_settle(12)
	testing.expect_value(t, g_mln.tab, "codex")

	// The whole row is the pointer's, not only the name: straight up the empty space beside the names,
	// each is highlighted in turn and shows its levels there.
	{
		rows := make([]Picker_Row, len(rows)) // frames free temp memory
		defer delete(rows)
		copy(rows, mln_rows(cat))
		l := mln_layout(cat, rows)
		x := l.band - 20
		for r, k in rows {
			if !picker_selectable(r) do continue
			ml_glide({x, l.y0 - (f32(k) - 0.4) * MLN_ROW}, {x, l.y0 - f32(k) * MLN_ROW}, 3)
			testing.expectf(t, g_mln.at == k, "beside name %d: %d is highlighted", k, g_mln.at)
		}
		sc_settle(12)
		sc_shot("05-beside")
	}
	ml_move(codex.x, codex.y)
	sc_settle(20)

	// 3. The line: a wobble on the way there keeps the name, a look changes nothing, a click takes both.
	gpt := picker_pick(cat, mln_rows(cat)[0])
	g, _ := model_line_row(gpt)
	on := [2]f32{g.hit.x + 30, g.cy}
	ml_glide(codex, on, 10)
	sc_settle(12)
	g, _ = model_line_row(gpt)
	if !testing.expect(t, model_line_highlighted() == gpt && g.line.w > 0, "its levels are on the row") do return
	max_at := ml_stop(g, .Max)
	ml_glide(on, {(on.x + max_at.x) * 0.5, g.cy - MLN_ROW * 0.7}, 5)
	ml_glide({(on.x + max_at.x) * 0.5, g.cy - MLN_ROW * 0.7}, max_at, 8)
	sc_settle(4)
	testing.expect_value(t, model_line_highlighted(), gpt)
	testing.expect(t, g_mln.look >= 0 && g.opts[g_mln.look] == .Max && ml_level(gpt) == .Default, "looking changes nothing")
	sc_shot("06-level")
	ps := ml_stop(g, .Persistent)
	ml_move(ps.x, ps.y)
	sc_settle(4)
	sc_shot("07-persistent")
	{
		// Claude's line stays where it was, and going back onto it brings its names back.
		cat := model_catalog_slice()
		l := mln_layout(cat, mln_rows(cat))
		foot := mln_foot_geo(&l, cat)
		testing.expect(t, foot.line.w > 0 && foot.word + 20 < l.tab_x[1], "the composer's own line is still there")
		was := g_mln
		g_mln.at, g_mln.trail_n, g_mln.seeded = -1, 0, false
		model_line_hover(foot.line.x + foot.line.w * 0.5, foot.cy)
		testing.expect_value(t, g_mln.tab, provider_name(.Claude))
		testing.expect_value(t, model_line_highlighted(), spec.id)
		g, _ := model_line_row(spec.id)
		testing.expect_value(t, g.line, foot.line)
		g_mln = was
	}
	ml_move(max_at.x, max_at.y)
	ml_press(max_at)
	ml_let_go(max_at)
	testing.expect(t, closed() && model_selected_id() == gpt && ml_level(gpt) == .Max, "one click: the model and its level")
	testing.expect_value(t, ml_level(spec.id), Effort_Level.High)
	testing.expect(t, g_mln.fly.on, "the name goes to the composer")
	for i in 0 ..< 5 {
		sc_shot(fmt.tprintf("08-taking-%d", i))
		for _ in 0 ..< 2 do sc_frame()
	}
	sc_settle(20)
	testing.expect(t, !g_mln.fly.on && !model_line_showing())
	sc_shot("08-taken")

	// 4. A plain click on a name leaves its level alone; a press carried to a name takes it.
	model_select_id(&g_app, spec.id)
	away()
	ml_press(start)
	ml_glide(start, {start.x, cy - MLN_ROW}, 8)
	want := model_line_highlighted()
	testing.expect(t, want != spec.id && len(want) > 0)
	ml_let_go({start.x, cy - MLN_ROW})
	testing.expect(t, closed() && model_selected_id() == want, "press, pull up, let go")
	testing.expect_value(t, ml_level(want), Effort_Level.Default)
	model_select_id(&g_app, spec.id)
	away()

	// 5. With the picker closed the pointer moves nothing in the composer.
	ml_move(btn.x + btn.w - 20, cy)
	sc_settle(40)
	testing.expect(t, closed() && g_mln.trigger == btn)
	away()

	// 6. Keys. The chosen model's level changes at once, another's when it is taken.
	ml_press(start)
	ml_let_go(start)
	sc_settle(12)
	sc_key(.Left)
	testing.expect_value(t, ml_level(spec.id), Effort_Level.Medium)
	sc_key(.Up)
	up := model_line_highlighted()
	sc_key(.Right)
	testing.expect_value(t, ml_level(up), Effort_Level.Default)
	sc_key(.Enter)
	testing.expect(t, closed() && model_selected_id() == up && ml_level(up) == .Low)
	model_select_id(&g_app, spec.id)
	ml_press(start)
	ml_let_go(start)
	sc_key(.Tab)
	testing.expect_value(t, g_mln.tab, "codex")
	sc_frame(Event{kind = .Key_Down, key = .Tab, mods = MOD_SHIFT})
	testing.expect_value(t, g_mln.tab, "claude")
	sc_key(.Down)
	testing.expect(t, closed(), "down from the first name goes back to the composer")

	// 7. Search: every provider, forgiving, with a level after the name.
	ml_press(start)
	ml_let_go(start)
	typed("op55")
	sc_shot("10-search")
	testing.expect(t, strings.contains(model_line_highlighted(), "opus"), "op55 is Opus 5.5")
	for _ in 0 ..< 4 do sc_key(.Backspace)
	typed("son hi")
	testing.expect(t, len(mln_rows(cat)) > 0, "half-typed level keeps the rows")
	typed("gh")
	sc_shot("11-search-level")
	sc_key(.Enter)
	testing.expect(t, strings.contains(model_selected_id(), "sonnet") && ml_level(model_selected_id()) == .High && closed())
	model_select_id(&g_app, spec.id)
	ml_press(start)
	ml_let_go(start)
	typed("zzz")
	sc_shot("12-no-match")
	// ⌘A selects the query, typing replaces it, ⌥⌫ deletes a word, ⌘←/⌥⇧→ navigate & select, ⌘C/⌘X/⌘V/⌘Z/⌘⇧Z work.
	diri_os_clipboard_use_private(true)
	defer diri_os_clipboard_use_private(false)
	edit_history_reset_all()
	sc_frame(Event{kind = .Key_Down, key = .A, mods = MOD_CMD})
	sc_settle(2)
	sc_shot("12b-select-all")
	testing.expect(t, field_all_selected(&g_mln.field) && field_selected_text(&g_mln.field) == "zzz", "⌘A selects the search query")
	sc_frame(Event{kind = .Key_Down, key = .C, mods = MOD_CMD})
	typed("sonnet high")
	testing.expect_value(t, field_str(&g_mln.field), "sonnet high")
	sc_frame(Event{kind = .Key_Down, key = .Backspace, mods = MOD_ALT})
	testing.expect_value(t, field_str(&g_mln.field), "sonnet ")
	sc_frame(Event{kind = .Key_Down, key = .Left, mods = MOD_CMD})
	testing.expect_value(t, field_cursor(&g_mln.field), 0)
	sc_frame(Event{kind = .Key_Down, key = .Right, mods = MOD_SHIFT | MOD_ALT})
	testing.expect_value(t, field_selected_text(&g_mln.field), "sonnet")
	sc_shot("12c-word-select")
	sc_frame(Event{kind = .Key_Down, key = .X, mods = MOD_CMD})
	testing.expect_value(t, field_str(&g_mln.field), " ")
	sc_frame(Event{kind = .Key_Down, key = .Right, mods = MOD_CMD})
	sc_frame(Event{kind = .Key_Down, key = .Backspace, mods = MOD_CMD})
	testing.expect_value(t, field_str(&g_mln.field), "")
	sc_frame(Event{kind = .Key_Down, key = .V, mods = MOD_CMD})
	testing.expect_value(t, field_str(&g_mln.field), "sonnet")
	testing.expect(t, len(mln_rows(cat)) > 0, "pasting refreshes filtered rows")
	sc_frame(Event{kind = .Key_Down, key = .Z, mods = MOD_CMD})
	testing.expect_value(t, field_str(&g_mln.field), "")
	sc_frame(Event{kind = .Key_Down, key = .Z, mods = MOD_CMD | MOD_SHIFT})
	testing.expect_value(t, field_str(&g_mln.field), "sonnet")
	sc_frame(Event{kind = .Key_Down, key = .A, mods = MOD_CMD})
	sc_frame(Event{kind = .Key_Down, key = .Backspace})
	testing.expect(t, g_mln.qn == 0 && !closed(), "⌘A then Backspace clears the search")
	typed("zzz")
	sc_key(.Escape)
	testing.expect(t, g_mln.qn == 0 && !closed(), "Escape clears the search first")
	sc_key(.Escape)
	testing.expect(t, closed())

	// A chat on a model the list hasn't got: it keeps its own row, first, and nothing takes its place.
	sc_settle(20)
	model_select_id(&g_app, "claude-opus-4-1")
	away()
	ml_press(start)
	ml_let_go(start)
	sc_settle()
	testing.expect_value(t, model_line_highlighted(), "claude-opus-4-1")
	old_g, _ := model_line_row("claude-opus-4-1")
	testing.expect(t, abs(old_g.cy - cy) < 0.6)
	old_name, _ := mln_row_name(model_catalog_slice(), mln_rows(model_catalog_slice())[0])
	testing.expect(t, old_name.name == model_spec_by_id("claude-opus-4-1").label)
	sc_shot("15-unlisted")
	_, has_opus := model_line_row(spec.id)
	testing.expect(t, has_opus, "and the listed ones are all there")
	sc_key(.Escape)
	testing.expect(t, closed() && model_selected_id() == "claude-opus-4-1")
	model_select_id(&g_app, spec.id)
	away()

	// 8. Nowhere in particular closes it; light theme; nothing left running once it has faded.
	g_app.dark_mode = false
	ml_press(start)
	ml_let_go(start)
	sc_settle()
	sc_shot("13-light")
	ml_press({start.x + 300, cy - MLN_ROW * 6})
	ml_let_go({start.x + 300, cy - MLN_ROW * 6})
	testing.expect(t, closed())
	sc_shot("14-closing")
	away()
	testing.expect(t, !model_line_showing() && g_mln.held == .None)
}

// The longest names, every level, many agents, 1200 models, and a short, narrow window: everything
// stays inside it. DIRI_PICKER_PNG=<dir> writes the frames.
@(test)
test_model_line_worst_case :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/model-line-worst-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PICKER_PNG", context.allocator)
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
	if !sc_reset(t, home) do return

	// On the heap: every frame frees the temporary memory.
	all := Effort_Set{.Low, .Medium, .High, .XHigh, .Max, .Ultra, .Persistent}
	subs := make([dynamic]Acp_Model)
	defer delete(subs)
	append(&subs, Acp_Model{id = "or/deepseek", name = "OpenRouter/DeepSeek V4.1 Flash 1214 Thinking Preview (Free)", efforts = all})
	for i in 0 ..< 1200 do append(&subs, Acp_Model{id = fmt.aprintf("or/m%d", i), name = fmt.aprintf("OpenRouter/Nemotron %d", i), efforts = all})
	acp_models_keep("qwen-code", subs[:], preserve_efforts = false)
	prev := models_bank_published()
	per: [Agent_Provider][dynamic]Model_Entry
	for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 8)
	append(&per[.Claude], Model_Entry{id = "claude-opus-5-5", label = "Claude Opus 5.5", provider = .Claude, listed = true, efforts = {.Low, .Medium, .High, .XHigh, .Max}, supports = {.Ultracode, .Fast, .Auto}})
	append(&per[.Gemini], Model_Entry{id = "gemini-orchestrator", label = "Orchestrator (Carbon) with a very long name", provider = .Gemini, listed = true, efforts = {.Low, .High}, default_effort = .High})
	append(&per[.Acp], Model_Entry{id = "acp:qwen-code", label = "Qwen Code", provider = .Acp, listed = true})
	for i in 0 ..< 7 do append(&per[.Acp], Model_Entry{id = fmt.aprintf("acp:agent-%d", i), label = fmt.aprintf("Agent %d", i), provider = .Acp, listed = true})
	st := [Agent_Provider]Model_Provider_Status{.Claude = .Ok, .Codex = .Unavailable, .Gemini = .Ok, .Grok = .Unavailable, .Acp = .Ok}
	many := model_bank_build(&per, st, 1, runtime.heap_allocator())
	models_bank_publish(many)
	defer models_bank_publish(prev)
	effort_clear()
	defer effort_clear()

	frame :: proc(w, h: f32) {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		_ = app_frame(nil, 0, w, h, 1.0 / 60, g_sc.quads, g_sc.qcap, &g_sc.qc, &g_sc.bg, &dark, &ime)
	}
	saved_chrome := g_chrome
	defer g_chrome = saved_chrome
	for size, si in ([5][2]f32{{1280, 800}, {760, 520}, {640, 420}, {760, 520}, {640, 420}}) {
		g_chrome = si < 3 ? saved_chrome : chrome_default(.Linux) // there the chat runs to the window's edges
		for sel, k in ([3]string{"acp:qwen-code/or/deepseek", "claude-opus-5-5", "gemini-orchestrator"}) {
			models_bank_publish(many)
			model_select_id(&g_app, sel)
			testing.expect_value(t, model_selected_id(), sel)
			effort_choose(model_current(&g_app), .Persistent)
			for tab in ([3]string{"", "acp:qwen-code", "acp:agent-6"}) {
				g_app.beh.overlay_count = 0
				_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_MODE_MENU, kind = .Dropdown, roving_count = 1})
				model_line_open(0, 0)
				models_bank_publish(many) // opening looked for agents again, and there are none here
				model_line_go(len(tab) > 0 ? tab : mln_tab_of(model_catalog_slice(), sel))
				for _ in 0 ..< 30 do frame(size.x, size.y)
				cat := model_catalog_slice()
				testing.expect(t, len(mln_tabs(cat)) >= 10, "all the agents are there")
				rows := mln_rows(cat)
				l := mln_layout(cat, rows)
				testing.expectf(t, l.vp.y >= 0 && l.tab_x[len(l.tabs) - 1] + MLN_MARK_R <= size.x, "%v %s %s: %v %v", size, sel, tab, l.vp, l.tab_x[len(l.tabs) - 1])
				if len(rows) > 0 && g_mln.at >= 0 {
					g := mln_row_geo(&l, cat, rows[g_mln.at], g_mln.at)
					testing.expectf(t, g.hit.x + g.hit.w <= size.x - 5, "%v %s %s: the row ends at %.0f", size, sel, tab, g.hit.x + g.hit.w)
					testing.expectf(t, g.n == 0 || (g.line.w > 0 && g.word > 0), "%v %s %s: its level can be changed", size, sel, tab)
					testing.expectf(t, g.spec.provider != .Claude || g.code.w > 0, "%v %s %s: Code Mode is on the row", size, sel, tab)
					if len(tab) == 0 && g.n > 0 && g.line.w > 0 && sel == "claude-opus-5-5" {
						testing.expect_value(t, picker_pick(cat, rows[g_mln.at]), sel)
						low := ml_stop(g, g.opts[0])
						_, _ = model_line_click(low.x, low.y)
						testing.expect_value(t, model_line_release(low.x, low.y), sel)
						testing.expect_value(t, ml_level(sel), g.opts[0])
						effort_pick(&g_app, model_current(&g_app), .Persistent)
					}
				}
				if len(g_sc.png) > 0 {
					bg := g_sc.bg
					bg[3] = 1
					_ = diri_os_headless_render_png(strings.clone_to_cstring(fmt.tprintf("%s/worst-%d-%d-%s.png", g_sc.png, si, k, len(tab) == 0 ? "own" : tab[4:]), context.temp_allocator), g_sc.qc, size.x, size.y, &bg[0])
				}
			}
		}
	}

	// The narrow new-chat page, closed and then open.
	g_app.beh.overlay_count = 0
	models_bank_publish(many)
	model_select_id(&g_app, "claude-opus-5-5")
	effort_choose(model_current(&g_app), .Medium)
	chat := g_app.active_agent
	g_app.active_agent = -1
	defer g_app.active_agent = chat
	for open in ([2]bool{false, true}) {
		if open {
			_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_MODE_MENU, kind = .Dropdown, roving_count = 1})
			model_line_open(0, 0)
			models_bank_publish(many)
		}
		for _ in 0 ..< 60 do frame(640, 560)
		if len(g_sc.png) > 0 {
			bg := g_sc.bg
			bg[3] = 1
			_ = diri_os_headless_render_png(strings.clone_to_cstring(fmt.tprintf("%s/home-%v.png", g_sc.png, open), context.temp_allocator), g_sc.qc, 640, 560, &bg[0])
		}
	}
}

// A newer Codex is out: one row under Codex's models offers it; Enter starts the update and the
// menu stays open to show it; a failed update offers to try again; a finished one removes the row.
// DIRI_PICKER_PNG=<dir> also writes the frames.
@(test)
test_model_line_codex_update_row :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/model-picker-codex-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PICKER_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	saved_upd := g_codex_update
	defer {
		g_codex_update = saved_upd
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
	if !sc_reset(t, home) do return
	cat := model_catalog_slice()

	update_row :: proc(cat: []Model_Spec) -> int {
		for r, k in mln_rows(cat) do if r.kind == .Update do return k
		return -1
	}
	g_codex_update = {}
	codex_update_apply(false, false, "0.173.0", "0.177.4")
	g_app.beh.overlay_count = 0
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_MODE_MENU, kind = .Dropdown, roving_count = i32(len(cat)), roving_index = i32(model_row_by_id(model_selected_id()))})
	model_line_open(0, 0)
	model_line_go("codex")
	sc_settle(30)
	k := update_row(cat)
	if !testing.expect(t, k > 0, "the update row is listed") do return
	rows := mln_rows(cat)
	testing.expect(t, rows[k - 1].kind == .Model && cat[rows[k - 1].mi].provider == .Codex, "right after Codex's models")
	g_mln.at, g_mln.reveal = k, true
	sc_settle(20)
	sc_shot("codex-1-available")

	sc_key(.Enter)
	sc_settle(10)
	testing.expect_value(t, g_codex_update.state, Codex_Update_State.Running)
	testing.expect(t, g_app.beh.overlay_count > 0, "the menu stays open")
	sc_shot("codex-2-updating")

	codex_update_apply(true, false, "0.173.0", "0.177.4")
	sc_settle(10)
	sc_shot("codex-3-failed")

	codex_update_apply(true, true, "0.177.4", "0.177.4")
	sc_settle(10)
	testing.expect_value(t, update_row(cat), -1)
	sc_shot("codex-4-updated")
}

@(test)
test_model_line_names_and_order :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	Case :: struct {p: Agent_Provider, id, label, want: string}
	for c in ([?]Case{
		{.Claude, "claude-opus-5-5", "Claude Opus 5.5", "Opus 5.5"},
		{.Claude, "claude-opus-5-5", "Claude Opus", "Opus 5.5"}, // the CLI left the version out
		{.Claude, "claude-haiku-4-5-20251001", "Claude Haiku", "Haiku 4.5"},
		{.Claude, "claude-opus-4-1", "claude-opus-4-1", "claude-opus-4-1"}, // unknown: its ID
		{.Codex, "gpt-6.3-astra", "GPT-6.3-Astra", "Astra 6.3"},
		{.Codex, "gpt-6.1-terra", "GPT-6.1 Terra", "Terra 6.1"},
		{.Codex, "gpt-5.3-codex-spark", "GPT-5.3-Codex-Spark", "Codex Spark 5.3"},
		{.Codex, "gpt-5.4", "GPT-5.4", "GPT-5.4"},
		{.Gemini, "gemini-4-neon-high", "Gemini Neon", "Neon 4"},
		{.Gemini, "gemini-helium-high", "Gemini Helium", "Helium"},
		{.Gemini, "gemini-4-hydrogen-high", "Gemini 4 Hydrogen (High)", "Hydrogen 4 (High)"},
		{.Gemini, "gemini-pro-orchestrator", "Orchestrator (Carbon)", "Orchestrator (Carbon)"},
		{.Codex, CODEX_DEFAULT_MODEL_ID, "Codex (default)", "Codex default"},
		{.Grok, "grok-4.5", "Grok 4.5", "Grok 4.5"},
	}) {
		testing.expect_value(t, mln_name_text(mln_name({id = c.id, label = c.label, provider = c.p})), c.want)
	}
	testing.expect(t, mln_newer("6.1", "6") && mln_newer("6", "5.6") && mln_newer("6.10", "6.9") && !mln_newer("6", "6"))

	// In the composer a short name keeps its level; only a long one in a tight row loses it.
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	for l in ([?]string{"Claude Opus 5.5", "Claude O 5", "Claude Something Much Longer 5.5"}) {
		c := Model_Chip{spec = {id = "claude-x", label = l, provider = .Claude, efforts = {.Low, .High}}}
		w := model_chip_w(c)
		word := w - mln_text_w(mln_name(c.spec))
		testing.expectf(t, word > 9 && mln_word_fits(c, w, word), "%s loses its level", l)
		testing.expect(t, !mln_word_fits(c, word + 10, word))
	}

	// The narrowest composer shows the level, and whatever is left out leaves no hole.
	for w := f32(300); w <= 900; w += 4 {
		for code in ([2]bool{false, true}) {
			c := Model_Chip{spec = {id = "claude-opus-5-5", label = "Claude Opus 5.5", provider = .Claude, efforts = {.Low, .Medium, .High, .XHigh}, default_effort = .Medium}, level = .Medium, code = code}
			g := composer_geom_chip(Rect{0, 0, w, 120}, .Compact, c)
			name := mln_text_w(mln_name(c.spec))
			level := measure_text("Medium", MLN_PT, .Regular) + 9
			got := g.model.w - COMPOSER_CHIP_LABEL_X - COMPOSER_CHIP_CHEV_W
			if w >= 320 do testing.expectf(t, got >= name + level - 0.1, "%.0f wide: the level is out (%.1f of %.1f)", w, got, name + level)
			full := model_chip_w(c)
			testing.expectf(t, abs(got - full) < 1.1 || abs(got - name - level) < 0.1 || abs(got - name) < 0.1 || got < name, "%.0f wide: a hole after the name (%.1f)", w, got)
		}
	}

	entries := make([dynamic]Model_Entry, 0, 16, context.temp_allocator)
	for l in ([?]string{"6.3-Astra", "6.2-Astra", "6.2-Sol", "6.1 Terra", "6.1-Sol", "6-Astra", "6-Sol", "6-Luna", "5.6-Luna"}) {
		id, _ := strings.replace_all(strings.to_lower(l, context.temp_allocator), " ", "-", context.temp_allocator)
		append(&entries, Model_Entry{id = fmt.tprintf("gpt-%s", id), label = fmt.tprintf("GPT-%s", l), provider = .Codex, listed = true, efforts = {.Low, .Medium, .High}})
	}
	prev := models_bank_published()
	was := strings.clone(model_selected_id(), context.temp_allocator)
	defer {models_bank_publish(prev); model_select_id(&g_app, was)}
	models_bank_publish(models_bank_answered(new(Model_Bank, context.temp_allocator), .Codex, {}, .Ok, entries[:], true, 1, context.temp_allocator))
	order :: proc() -> string {
		cat := model_catalog_slice()
		out := make([dynamic]string, 0, 16, context.temp_allocator)
		for r in mln_rows_for(cat, "codex") {
			n, _ := mln_row_name(cat, r)
			append(&out, fmt.tprintf("%s%s", mln_name_text(n), r.old ? "*" : ""))
		}
		return strings.join(out[:], ", ", context.temp_allocator)
	}
	model_select_id(&g_app, "gpt-6.3-astra")
	testing.expect_value(t, order(), "Astra 6.3, Sol 6.2, Terra 6.1, Luna 6, Astra 6.2*, Sol 6.1*, Astra 6*, Sol 6*, Luna 5.6*, Codex default")
	model_select_id(&g_app, "gpt-6.1-sol") // the one in use comes first, whatever its age
	testing.expect_value(t, order(), "Sol 6.1*, Astra 6.3, Sol 6.2, Terra 6.1, Luna 6, Astra 6.2*, Astra 6*, Sol 6*, Luna 5.6*, Codex default")
	for q in ([?]string{"astra 6.3", "6.3 astra", "gpt-6.3"}) {
		cat := model_catalog_slice()
		rows := picker_rows_for(cat, q, "")
		testing.expectf(t, len(rows) > 0 && rows[0].kind == .Model && cat[rows[0].mi].id == "gpt-6.3-astra", "searching %q", q)
	}
}
