package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"

// A chat that sent seven sessions and two subagents, through the real app_frame on made-up work.
// DIRI_SIDEBAR_PNG=<dir> also writes the frames.

@(private = "file")
Fx :: struct {
	asks:     []string, // ids of the children that ask
	nested:   bool, // Cooking mode has a child of its own, which asks
	approval: bool, // Pantry wants to run a command
	done:     []string,
	long:     bool, // the chat and its subagents' work run past the window
	stopped:  bool, // every child was stopped
	subs:     bool,
	prompts:  bool, // its subagents came with whole prompts
	roles:    bool, // and with a role each
	few:      bool, // three children only
	many:     int, // this many more children, with long names
	light:    bool,
	alone:    bool, // it sent nobody
	commands: string, // what the chat's agent left running, its own turn over
}

@(private = "file")
FX_KIDS := [7][3]string{{"pr", "Pull request", "gpt-6.2-sol"}, {"recipes", "Recipes", "claude-opus-5-5"}, {"cooking", "Cooking mode", "claude-opus-5-5"}, {"shopping", "Shopping list", "gemini-4-neon"}, {"meal", "Meal plan", "claude-sonnet-5-5"}, {"pantry", "Pantry", "claude-opus-5-5"}, {"settings", "Settings", "gpt-6.2-sol"}}

@(private = "file")
FX_PROMPTS := [4][2]string{
	{"Recipes and Search Reviewer", "Review these 5 open changes to recipes and search by reading their descriptions and full diffs in `/Users/fennel/work/changes`"},
	{"Draft Timer Reviewer", "Review these 3 draft changes to the timer by reading their descriptions and diffs in `/Users/fennel/work/changes`"},
	{"Large Feature Reviewer", "Review these 2 large draft features by reading their descriptions and diffs in `/Users/fennel/work/changes`"},
	{"Conflicting Changes Reviewer", "Review these 3 conflicting changes by reading their descriptions and diffs in `/Users/fennel/work/changes`"},
}

@(private = "file")
has :: proc(l: []string, s: string) -> bool {
	for v in l do if v == s do return true
	return false
}

@(private = "file")
fx_ask :: proc(b: ^strings.Builder, id, q: string) {
	fmt.sbprintf(b, `,"pending_ask":{{"id":"q-%s","provider":"claude","tool_use_id":"tu","msg_idx":1,"questions":[{{"question":"%s","header":"","multiSelect":false,"options":[{{"label":"Keep both"}},{{"label":"Only on the recipe"}},{{"label":"Only on the recipe, but keep the last choice"}}]}}]}}`, id, q)
}

// Sends the chats as the daemon would.
@(private = "file")
fx_push :: proc(peer: i32, home: string, fx: Fx) {
	now := diri_now_unix()
	@(static) first: i64 // the ids have it in them
	if first == 0 do first = now
	t0 := first - 13 * 60 - 50 // when the person asked
	b := strings.builder_make() // a frame clears the temp allocator, and a long line takes several
	defer strings.builder_destroy(&b)
	fmt.sbprintf(&b, `{{"ev":"state","state":{{"groups":[{{"name":"Fennel","path":"%s/fennel"}}],"threads":[`, home)
	fmt.sbprintf(&b, `{{"id":"t-%d-1","group_idx":0,"title":"Redesign Fennel","cwd":"%s/fennel","model_id":"claude-opus-5-5","last_provider":"claude","running":%v,"updated_at":%d`, t0 - 5000, home, len(fx.commands) == 0, now)
	if len(fx.commands) > 0 {
		strings.write_string(&b, `,"background":true,"live_ok":true,"commands":`)
		json_write_str(&b, fx.commands)
	}
	strings.write_string(&b, `,"messages":[`)
	fmt.sbprintf(&b, `{{"from_user":true,"text":"The timer picker is great. Hand its pull request to another session, then do the rest of the app the same way. One session for each part, all at once."}}`)
	fmt.sbprintf(&b, `,{{"started_at":%d,"worked_secs":70,"model_id":"claude-opus-5-5","text":"I'll put the results together when they're back."}}`, t0)
	for id, i in fx.done {
		fmt.sbprintf(&b, `,{{"started_at":%d,"model_id":"claude-opus-5-5","text":"The search field moved into the list, and a recipe now opens in one tap instead of three. The comparison is in recipes.html.","mention":{{"is_cross_agent":true,"agent_only":true,"reply_to_sender":"You","child_thread_id":"t-%d-%s","parent_thread_id":"p"}}}}`, now - 360 + i64(i), t0 + 30, id)
	}
	fmt.sbprintf(&b, `,{{"started_at":%d,"model_id":"claude-opus-5-5","text":"`, now - 300)
	if fx.long do for i in 0 ..< 60 do fmt.sbprintf(&b, `Part %d shares its header and its list with the others.\\n\\n`, i)
	strings.write_string(&b, `Meanwhile I'll check what the parts have in common."`)
	if fx.subs {
		S, F :: "\x01", "\x1f"
		_ = S; _ = F
		recs := [?]string{
			subagent_make_record('S', {"x1", fmt.tprint(now - 280), "0", "Explore", "Compare colours across the app"}, context.temp_allocator),
			subagent_make_record('C', {"x1", "", "Read styles/theme.css"}, context.temp_allocator),
			subagent_make_record('S', {"x2", fmt.tprint(now - 280), "0", "Explore", "Find screens nobody covers"}, context.temp_allocator),
			subagent_make_record('C', {"x2", "", "Search screens"}, context.temp_allocator),
		}
		strings.write_string(&b, `,"steps":[`)
		if fx.prompts do for p, i in FX_PROMPTS {
			if i > 0 do strings.write_byte(&b, ',')
			json_write_str(&b, subagent_make_record('S', {fmt.tprintf("p%d", i), fmt.tprint(now - 280), "0", fx.roles ? p[0] : "subagent", p[1]}, context.temp_allocator))
		}
		else do for r, i in recs {
			if i > 0 do strings.write_byte(&b, ',')
			json_write_str(&b, r)
		}
		if fx.long do for i in 0 ..< 40 {
			strings.write_byte(&b, ',')
			json_write_str(&b, subagent_make_record('C', {"x1", "", i % 2 == 0 ? "Find src/*.swift" : "Read Recipes.swift"}, context.temp_allocator))
		}
		strings.write_byte(&b, ']')
	}
	strings.write_string(&b, `}]}`)
	kid :: proc(b: ^strings.Builder, fx: Fx, home, parent, id, title, model: string, made, now: i64, i: int) {
		done := has(fx.done, id)
		idle := done || fx.stopped
		fmt.sbprintf(b, `,{{"id":"t-%d-%s","parent_id":"%s","task_by":"%s","turn_by":"%s","group_idx":0,"title":"%s","cwd":"%s/fennel","model_id":"%s","running":%v,"updated_at":%d,"messages":[{{"from_user":true,"text":"Do the same for this part of the app: find what takes too long, try one idea, and show it.","mention":{{"direct":true,"parent_thread_id":"%s"}}}},{{"started_at":%d,"model_id":"%s","text":"I read the screen first.","steps":["Read src/%s.swift"]}}]`, made, id, parent, parent, parent, title, home, model, !idle, idle ? now - 360 : now, parent, made, model, id)
		if fx.stopped do strings.write_string(b, `,"stopped":true`)
		if has(fx.asks, id) do fx_ask(b, id, "Units can be set in two places: on each recipe, and here in Settings. Should I keep both?")
		if fx.approval && id == "pantry" do strings.write_string(b, `,"tool_approvals":[{"id":"ap-1","tool":"Bash","title":"Run a command","detail":"npm run build","rule_label":""}]`)
		strings.write_byte(b, '}')
	}
	parent := fmt.tprintf("t-%d-1", t0 - 5000)
	for k, i in FX_KIDS {
		if fx.alone do break
		if fx.few && i != 1 && i != 5 && i != 6 do continue
		kid(&b, fx, home, parent, k[0], k[1], k[2], t0 + 30, now, i)
		if fx.nested && k[0] == "cooking" {
			f2 := fx
			f2.asks = {"timer"}
			kid(&b, f2, home, fmt.tprintf("t-%d-cooking", t0 + 30), "timer", "Timer", "claude-opus-5-5", t0 + 60, now, 0)
		}
	}
	for i in 0 ..< fx.many do kid(&b, fx, home, parent, fmt.tprintf("m%d", i), fmt.tprintf("Compare how every other cooking app lets people change portions, part %d", i + 1), "claude-opus-5-5", t0 + 30, now, i)
	fmt.sbprintf(&b, `,{{"id":"t-9-9","group_idx":0,"title":"Weekly email","cwd":"%s/fennel","model_id":"claude-opus-5-5","updated_at":%d,"messages":[]}}`, home, now - 90000)
	strings.write_string(&b, "]}}\n")
	s := strings.to_string(b)
	for len(s) > 0 {
		n := min(len(s), 2048) // the app reads it all in the frame after each piece
		if diri_fd_write_all(peer, raw_data(s), i32(n)) != 0 do return
		s = s[n:]
		if len(s) > 0 do sc_frame()
	}
	sc_settle(6)
}

@(private = "file")
fx_id :: proc(tail: string) -> string {
	for i in 0 ..< g_app.agent_count do if strings.has_suffix(agent_id(&g_app.agents[i]), tail) do return agent_id(&g_app.agents[i])
	return ""
}

@(private = "file")
press :: proc(r: Rect, dx: f32 = -1) {
	x, y := r.x + (dx >= 0 ? dx : r.w * 0.5), r.y + r.h * 0.5
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
}

@(private = "file")
line :: proc() -> string {return fam_text(fam_waiting(&g_app, app_active_store_thread(&g_app), nil))}

@(private = "file")
open_title :: proc() -> string {return g_app.active_agent < 0 ? "" : agent_title(&g_app.agents[g_app.active_agent], .EN)}

@(private = "file")
door :: proc(tail: string) -> Rect {
	for d in g_fam_doors[:g_fam_door_n] do if d.agent >= 0 && strings.has_suffix(agent_id(&g_app.agents[d.agent]), tail) do return d.r
	return {}
}

// A comma stays on the line of the name before it, however narrow the column.
@(test)
test_family_sentence_commas :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	name := measure_text("Pantry", 13.5, .Regular)
	comma := measure_text(",", 13.5, .Regular)
	segs := []Fam_Seg{{text = "Pantry", door = true}, {text = ", "}, {text = "Pantry", door = true}}
	th: Theme
	testing.expect_value(t, fam_sentence(nil, segs, 0, 0, name + comma, 13.5, 22, &th, 0, 0, true), f32(44))
	testing.expect_value(t, fam_sentence(nil, segs, 0, 0, name + comma * 0.5, 13.5, 22, &th, 0, 0, true), f32(44)) // the name gives way
	testing.expect_value(t, fam_sentence(nil, segs, 0, 0, name * 3, 13.5, 22, &th, 0, 0, true), f32(22))
}

@(test)
test_family_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/family-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_fam, g_fam_page = {}, {}
		ask_ui_reset(&g_fam_ask.u)
		g_fam_ask = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return
	peer := ac_connect(&g_app.client)
	defer ac_disconnect(&g_app.client, peer)
	defer g_app.active_agent = -1

	// 1. Seven at work are counted; the sentence under the reply that opened them names them all.
	fx_push(peer, home, {})
	select_agent(&g_app, find_agent_idx_by_id(&g_app, fx_id("-1")))
	sc_settle()
	testing.expect_value(t, line(), "Waiting for 7 sessions · 13m")
	testing.expect(t, g_fam.line_r.w > 0)
	testing.expect(t, door("-recipes").w > 0 && door("-settings").w > 0, "the names are doors")
	sc_shot("fam-01-seven")

	// 2. With subagents: two groups, and the names stand up over the blurred chat.
	fx_push(peer, home, {subs = true})
	testing.expect_value(t, line(), "Waiting for 7 sessions and 2 subagents · 13m")
	lr := g_fam.line_r
	sc_frame(Event{kind = .Mouse_Down, x = lr.x + 30, y = lr.y + 14, key = Key_Code(1)})
	sc_settle(5)
	sc_shot("fam-02-unfolding")
	sc_frame(Event{kind = .Mouse_Up, x = lr.x + 30, y = lr.y + 14})
	sc_settle(40)
	testing.expect(t, g_fam.open && g_fam.row_n == 9, "a click leaves them open")
	testing.expect_value(t, g_fam.hl, -1) // quiet until the pointer moves
	sc_shot("fam-03-open")
	r := g_fam.rows[2].r
	sc_frame(Event{kind = .Mouse_Move, x = r.x + 60, y = r.y + 10})
	sc_settle(20)
	testing.expect_value(t, g_fam.hl, 2)
	testing.expect(t, g_fam.rows[2].stop_r.w > 0 && g_fam.all_r.w > 0, "stopping is there under the pointer")
	testing.expect(t, g_fam.rows[8].stop_r.w == 0, "a subagent can't be stopped on its own")
	sc_shot("fam-04-hover")
	g_app.dark_mode = false
	sc_settle(10)
	sc_shot("fam-05-light")
	g_app.dark_mode = true
	_ = ac_drain(peer)
	press(g_fam.rows[2].stop_r)
	sc_settle(3)
	sent := ac_drain(peer)
	testing.expect(t, strings.count(sent, `"op":"stop"`) == 1, sent)

	// 3. Typing with a name lit is for that agent, and the chat keeps its own draft apart from it.
	sc_frame(Event{kind = .Mouse_Move, x = r.x + 60, y = r.y + 10})
	sc_settle(3)
	who := agent_title(&g_app.agents[fx_lit()], .EN)
	ac_type("Use metric")
	testing.expect(t, !g_fam.open && fam_to(&g_app) >= 0, "the words go to the composer, for it")
	testing.expect_value(t, agent_title(&g_app.agents[fam_to(&g_app)], .EN), who)
	testing.expect_value(t, ac_composer(), "Use metric")
	sc_settle(20)
	sc_shot("fam-06-to")
	_ = ac_drain(peer)
	sc_key(.Enter)
	sent = ac_drain(peer)
	testing.expect(t, strings.contains(sent, `"op":"family_send"`) && strings.contains(sent, `"prompt":"Use metric"`), sent)
	testing.expect(t, !strings.contains(sent, `"op":"prompt"`), "not to the chat's own agent")
	testing.expect(t, fam_to(&g_app) < 0 && ac_composer() == "", "once")

	// 3b. "@" raises the same names first; picking one writes to it, and the "@..." goes.
	ac_type("@pant")
	sc_settle(3)
	testing.expect(t, g_app.mention_popup.open && mention_candidate_kind(&g_app.mention_popup.candidates[0]) == .Family)
	testing.expect_value(t, mention_candidate_handle(&g_app.mention_popup.candidates[0]), "Pantry")
	sc_shot("fam-06b-at")
	sc_key(.Enter)
	testing.expect(t, fam_to(&g_app) >= 0 && ac_composer() == "", ac_composer())
	if ai := fam_to(&g_app); ai >= 0 do testing.expect_value(t, agent_title(&g_app.agents[ai], .EN), "Pantry")
	sc_key(.Backspace)
	testing.expect(t, fam_to(&g_app) < 0, "Backspace takes it back")
	ac_type("see @pant")
	sc_settle(3)
	testing.expect(t, g_app.mention_popup.open && mention_candidate_kind(&g_app.mention_popup.candidates[0]) != .Family, "inside a sentence it names a chat")
	sc_key(.Escape)
	field_clear(&g_app.composer_field)
	sc_settle(3)

	// 4. Keys: up with nothing typed opens them, up again takes the nearest, Enter goes in.
	sc_key(.Up)
	testing.expect(t, g_fam.open)
	sc_key(.Up)
	testing.expect_value(t, g_fam.hl, 0)
	sc_key(.Escape)
	testing.expect(t, !g_fam.open)

	// 5. In through a name and back by the header, on the same place. The draft stays.
	ac_type("draft")
	d := door("-pantry")
	press(d)
	sc_settle(4)
	sc_shot("fam-07-zoom-in")
	sc_settle(40)
	testing.expect_value(t, open_title(), "Pantry")
	testing.expect_value(t, ac_composer(), "")
	testing.expect(t, door("-1").w > 0, "its first bubble names who sent it")
	sc_shot("fam-08-child")
	c := g_bc.slots[BC_MAIN_SLOT].lay
	press(c.crumbs[c.n - 2].r)
	sc_settle(5)
	sc_shot("fam-09-zoom-out")
	sc_settle(40)
	testing.expect_value(t, open_title(), "Redesign Fennel")
	testing.expect_value(t, ac_composer(), "draft")
	// A pinch does the same, one step a pinch, and at the top it is the canvas's.
	press(door("-pantry"))
	sc_settle(40)
	mx, my := f32(700), f32(300)
	sc_frame(Event{kind = .Magnify, x = mx, y = my, key = Key_Code(CANVAS_MAG_BEGAN)})
	for _ in 0 ..< 8 do sc_frame(Event{kind = .Magnify, x = mx, y = my, dx = -0.05})
	sc_frame(Event{kind = .Magnify, x = mx, y = my, key = Key_Code(CANVAS_MAG_ENDED)})
	sc_settle(40)
	testing.expect_value(t, open_title(), "Redesign Fennel")
	testing.expect(t, !canvas_is_open(), "a level at a time")

	// 6. A subagent opens the same way, over this chat.
	for dd in g_fam_doors[:g_fam_door_n] do if dd.agent < 0 {press(dd.r); break}
	sc_settle(40)
	testing.expect(t, fam_page_on(&g_app), "its page")
	testing.expect_value(t, open_title(), "Redesign Fennel")
	sc_shot("fam-10-subagent")
	// At rest the marks run in Core Animation, which hides their quads: never the page's own words.
	words_seen := page_words()
	g_ca_marks_force = true
	sc_settle(3)
	testing.expect(t, g_ca_mark_hosted_last > 0, "the sidebar's marks are handed over")
	testing.expect_value(t, page_words(), words_seen)
	g_ca_marks_force = false
	testing.expect(t, words_seen > 30 && g_app.steps_hit_count == 0 && g_work_log_hit_count == 0, "nothing of the chat under it")
	sc_key(.Escape)
	sc_settle(40)
	testing.expect(t, !fam_page_on(&g_app))
	field_clear(&g_app.composer_field)

	// 7. A child's question is a card here. The composer stays this chat's and digits are text.
	fx_push(peer, home, {subs = true, asks = {"settings"}})
	testing.expect_value(t, line(), "Waiting for 6 sessions and 2 subagents · 13m")
	testing.expect(t, g_fam_ask.hit.card_r.w > 0 && g_fam_ask.hit.opt_n == 3)
	testing.expect(t, g_fam.line_r.y + g_fam.line_r.h <= g_fam_ask.hit.card_r.y, "under the line")
	_ = ac_drain(peer)
	ac_type("2 eggs")
	testing.expect_value(t, ac_composer(), "2 eggs")
	testing.expect_value(t, ac_answers(peer), "")
	sc_settle(20)
	sc_shot("fam-11-question")
	// Put aside, it is still there to come back to.
	press(g_fam_ask.hit.dismiss_r)
	sc_settle(10)
	testing.expect(t, g_fam_ask.hit.card_r.w == 0 && g_fam.tail_r.w > 0)
	testing.expect_value(t, ac_answers(peer), "")
	sc_shot("fam-12-aside")
	press(g_fam.tail_r)
	sc_settle(10)
	testing.expect(t, g_fam_ask.hit.card_r.w > 0)
	press(g_fam_ask.hit.opt_r[1])
	time.sleep(350 * time.Millisecond)
	sc_settle(5)
	sent = ac_answers(peer)
	testing.expect(t, strings.contains(sent, `-settings","id":"q-settings","answers":["Only on the recipe"]`), sent)
	testing.expect(t, g_fam_ask.hit.card_r.w == 0)
	testing.expect_value(t, ac_composer(), "2 eggs")

	// 8. Two ask: one card at a time. Words typed in its own row answer it, not the composer's.
	fx_push(peer, home, {asks = {"recipes", "pantry"}})
	_ = ac_drain(peer)
	press(g_fam_ask.hit.field_r, 20)
	ac_type("Ask each time, 1 by 1")
	sc_shot("fam-13-two-typed")
	testing.expect_value(t, ac_composer(), "2 eggs")
	sc_key(.Enter)
	sent = ac_answers(peer)
	testing.expect(t, strings.contains(sent, `"answers":["Ask each time, 1 by 1"]`), sent)
	testing.expect(t, g_fam_ask.hit.card_r.w > 0, "the other one's turn")
	testing.expect_value(t, g_app.beh.focused_id, ID_COMPOSER_INPUT)
	sc_settle(10)
	field_clear(&g_app.composer_field)

	// 9. A child's child: seen from the top, with where it is. And an approval looks the same.
	fx_push(peer, home, {nested = true})
	sc_settle(10)
	testing.expect(t, g_fam_ask.hit.card_r.w > 0)
	sc_shot("fam-14-nested")
	fx_push(peer, home, {approval = true})
	sc_settle(10)
	sc_shot("fam-15-approval")
	_ = ac_drain(peer)
	press(g_fam_ask.hit.opt_r[0])
	sc_settle(3)
	sent = ac_answers(peer)
	testing.expect(t, strings.contains(sent, `"op":"approval_decide"`) && strings.contains(sent, "-pantry"), sent)

	// 10. Results are one line each; three or fewer are named; nobody left, no line.
	fx_push(peer, home, {few = true, done = {"recipes"}})
	testing.expect_value(t, line(), "Waiting for Pantry and Settings · 13m")
	sc_settle(10)
	sc_shot("fam-16-result")
	fx_push(peer, home, {few = true, done = {"recipes", "pantry", "settings"}})
	testing.expect_value(t, line(), "")
	testing.expect_value(t, g_fam.line_r.w, 0)

	// 11. Stopped ones can go on.
	fx_push(peer, home, {stopped = true})
	testing.expect_value(t, line(), "You stopped 7 sessions")
	for &ag in g_app.agents[:g_app.agent_count] do testing.expect(t, ag.unread == .No, "stopped is not an answer to read")
	sc_settle(10)
	sc_shot("fam-17-stopped")
	_ = ac_drain(peer)
	press(g_fam.go_on_r)
	sent = ac_drain(peer)
	testing.expect_value(t, strings.count(sent, `"op":"family_continue"`), 7)

	// 12. Thirty with long names still fit, and scroll.
	fx_push(peer, home, {many = 23, subs = true})
	sc_settle(40)
	press(g_fam.line_r, 30)
	sc_settle(40)
	testing.expect(t, g_fam.vp.y > 40 && g_fam.scroll.offset > 0, "from the composer up, inside the chat")
	sc_shot("fam-18-thirty")
	sc_key(.Escape)
	sc_settle(20)

	// 13. The smallest window: lines, card and header stay inside it.
	small(24)
	small_shot("fam-19-small")
	small(1, Event{kind = .Mouse_Move, x = g_fam.line_r.x + 30, y = g_fam.line_r.y + 14})
	small(1, Event{kind = .Mouse_Down, x = g_fam.line_r.x + 30, y = g_fam.line_r.y + 14, key = Key_Code(1)})
	small(1, Event{kind = .Mouse_Up, x = g_app.mouse_x, y = g_app.mouse_y})
	small(40)
	testing.expect(t, g_fam.open && g_fam.vp.y > 30 && g_fam.vp.x + g_fam.vp.w <= SMALL_W)
	small_shot("fam-20-small-open")
	small(1, Event{kind = .Key_Down, key = .Escape})
	fx_push(peer, home, {asks = {"shopping"}})
	small(40)
	small_shot("fam-21-small-card")

	// 13b. A subagent's page over a long chat. The chat waits, not the subagent: no line here, nothing to
	// open with the arrow, and nothing of the chat's left over the page.
	fx_push(peer, home, {long = true, subs = true, done = {"recipes", "pr", "settings"}})
	sc_settle(40)
	fam_page_open(&g_app, fx_sub_mi(), 0, {}, 13)
	sc_settle(60)
	testing.expect(t, fam_page_on(&g_app))
	sc_shot("fam-22-page-long")
	{ // the hidden chat's scrollbar neither shows nor takes a press
		chat_off := g_app.chat_scroll.offset
		sx := g_fam_page.vp.x + g_fam_page.vp.w - 5
		for yy in ([3]f32{0.2, 0.5, 0.8}) do press(Rect{sx - 1, g_fam_page.vp.y + g_fam_page.vp.h * yy, 2, 2}, 4)
		testing.expect(t, !g_app.chat_scroll.dragging && !g_app.msg_scroller.scrubbing)
		testing.expect_value(t, g_app.chat_scroll.offset, chat_off)
		testing.expect(t, fam_page_on(&g_app))
	}
	for rg in g_composer_blur_regions[:g_composer_blur_count] do testing.expect(t, rg.q0 == rg.q1, "no strip of what is not drawn")
	testing.expect(t, g_fam.line_r.w == 0 && g_fam.tail_r.w == 0 && g_fam.go_on_r.w == 0, "no waiting line")
	sc_key(.Up)
	sc_settle(5)
	testing.expect(t, !g_fam.open)
	sc_key(.Escape)
	sc_settle(60)
	testing.expect(t, !fam_page_on(&g_app) && g_fam.line_r.w > 0, "back in the chat, which waits")

	// Every line in turn under the pointer: its name and note are whole at rest too.
	press(g_fam.line_r, 30)
	sc_settle(60)
	testing.expect(t, g_fam.open)
	for k in 0 ..< g_fam.row_n {
		at := g_fam.rows[k].r
		if at.y < g_fam.vp.y || at.y + at.h > g_fam.vp.y + g_fam.vp.h do continue
		g_ca_marks_force = false
		sc_frame(Event{kind = .Mouse_Move, x = at.x + 60, y = at.y + at.h * 0.5})
		sc_settle(40)
		testing.expect_value(t, g_fam.hl, k)
		whole := row_letters()
		g_ca_marks_force = true
		sc_settle(3)
		testing.expect_value(t, row_letters(), whole)
		if k == 0 do sc_shot("fam-23-lines-hover")
	}
	g_ca_marks_force = false
	sc_key(.Escape)
	sc_settle(60)

	// 13b2. Subagents that came with whole prompts go by their roles, in a sentence. Without roles the
	// prompts are a list, a line each with nothing between them.
	{
		subs :: proc(out: ^[dynamic]Fam_Door) {
			clear(out)
			for d in g_fam_doors[:g_fam_door_n] do if d.agent < 0 && d.mi >= 0 do append(out, d)
		}
		ds := make([dynamic]Fam_Door)
		defer delete(ds)
		fx_push(peer, home, {alone = true, subs = true, prompts = true, roles = true})
		sc_settle(40)
		subs(&ds)
		sc_shot("fam-24-roles")
		if testing.expect_value(t, len(ds), 4) {
			testing.expect(t, ds[1].r.y == ds[0].r.y, "short names share a line")
			testing.expect(t, ds[0].r.w < 260, "the role, not the prompt")
		}
		fx_push(peer, home, {alone = true, subs = true, prompts = true})
		sc_settle(40)
		subs(&ds)
		sc_shot("fam-25-prompts")
		if testing.expect_value(t, len(ds), 4) {
			for i in 1 ..< 4 do testing.expect_value(t, ds[i].r.y - ds[i - 1].r.y, FAM_ROW_LH)
		}
	}

	// 13c. Commands left running are named too, and say nothing to press. They are gone with the chat's work.
	{
		none := []string{"recipes", "pantry", "settings"}
		at := diri_now_unix() - 12 * 60 - 5
		fx_push(peer, home, {few = true, done = none, commands = fmt.tprintf("%d\x1fBuild the Mac app", at)})
		testing.expect_value(t, line(), "Still running: Build the Mac app · 12m")
		testing.expect(t, g_fam.line_r.w > 0 && g_fam.go_on_r.w == 0)
		fx_push(peer, home, {few = true, done = {"recipes"}, subs = true, commands = fmt.tprintf("%d\x1fBuild the Mac app\x1e%d\x1f", at, at + 60)})
		testing.expect_value(t, line(), "Waiting for 2 sessions, 2 subagents and 2 commands · 13m")
		fx_push(peer, home, {few = true, done = {"recipes"}, commands = fmt.tprintf("%d\x1fBuild the Mac app\x1e%d\x1f", at, at + 60)})
		testing.expect_value(t, line(), "Waiting for Pantry, Settings and 2 commands · 13m")
		press(g_fam.line_r, 30)
		sc_settle(60)
		testing.expect_value(t, g_fam.row_n, 5) // the finished session is a line too
		last := g_fam.rows[4]
		testing.expect(t, last.cmd && last.r.y >= g_fam.vp.y)
		sc_frame(Event{kind = .Mouse_Move, x = last.r.x + 60, y = last.r.y + 10})
		sc_settle(5)
		testing.expect_value(t, g_fam.hl, -1)
		sc_shot("fam-24-commands")
		for _ in 0 ..< 8 do sc_key(.Up)
		testing.expect_value(t, g_fam.hl, 2) // the keys stop at the last session
		press(last.r, 60)
		testing.expect(t, !fam_page_on(&g_app) && open_title() == "Redesign Fennel")
		sc_key(.Escape)
		sc_settle(40)
		fx_push(peer, home, {alone = true, commands = fmt.tprintf("%d\x1fA\x1e%d\x1fB\x1e%d\x1fC\x1e%d\x1fD", at, at, at, at)})
		testing.expect_value(t, line(), "Still running: 4 commands · 12m")
		press(g_fam.line_r, 30)
		sc_settle(40)
		sc_key(.Up)
		testing.expect(t, g_fam.open && g_fam.hl == -1, "only commands: the keys have nowhere to go")
		sc_key(.Enter)
		testing.expect(t, !g_fam.open)
	}

	// 14. Nothing moving: no line, card or zoom asks for another frame.
	fx_push(peer, home, {few = true, done = {"recipes", "pantry", "settings"}})
	sc_settle(60)
	testing.expect(t, !g_fam.open && g_fam.sp.value == 0, "at rest")
}

SMALL_W :: 640
SMALL_H :: 420

@(private = "file")
small :: proc(n: int, events: ..Event) {
	dark: bool
	ime: [4]f32
	for i in 0 ..< n {
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(events), i == 0 ? i32(len(events)) : 0, SMALL_W, SMALL_H, 1.0 / 60, g_sc.quads, g_sc.qcap, &g_sc.qc, &g_sc.bg, &dark, &ime)
	}
}

@(private = "file")
small_shot :: proc(name: string) {
	if len(g_sc.png) == 0 do return
	bg := g_sc.bg
	bg[3] = 1
	_ = diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", g_sc.png, name), g_sc.qc, SMALL_W, SMALL_H, &bg[0])
}

@(private = "file")
row_letters :: proc() -> (n: int) {
	for q in g_sc.quads[:g_sc.qc] do if q.kind == 1 && q.a > 0.01 && rect_contains(g_fam.vp, q.x, q.y) do n += 1
	return
}

@(private = "file")
fx_sub_mi :: proc() -> int {
	for it in fam_items(&g_app, app_active_store_thread(&g_app)) do if it.agent < 0 do return it.mi
	return -1
}

// Letters that show in the chat's sheet above the composer.
@(private = "file")
page_words :: proc() -> (n: int) {
	for q in g_sc.quads[:g_sc.qc] do if q.kind == 1 && q.a > 0.01 && q.x > g_fam_page.vp.x && q.y < g_fam_page.vp.y + g_fam_page.vp.h do n += 1
	return
}

@(private = "file")
fx_lit :: proc() -> int {
	for ai in 0 ..< g_app.agent_count do if fam_key(agent_id(&g_app.agents[ai])) == g_fam.rows[2].key do return ai
	return 0
}

// The box that goes to a line (composer_go.odin) beside the waiting line and a subagent's page.
@(test)
test_family_and_the_box_in_the_chat :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/family-box-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_GO_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		cgo_go(&g_app, {})
		field_clear(&g_app.composer_field)
		thread_drafts_destroy(&g_app)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.active_agent = -1
		_ = cgo_frame(&g_app, nil, false, 0, 0, 0)
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_fam, g_fam_page = {}, {}
		ask_ui_reset(&g_fam_ask.u)
		g_fam_ask = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return
	peer := ac_connect(&g_app.client)
	defer ac_disconnect(&g_app.client, peer)
	fx_push(peer, home, {subs = true})
	select_agent(&g_app, find_agent_idx_by_id(&g_app, fx_id("-1")))
	sc_settle(20)

	// Up with nothing typed is the waiting line's while there is one.
	sc_key(.Up)
	testing.expect(t, g_fam.open && !cgo_away(&g_app), "up opens the names")
	sc_key(.Escape)
	sc_settle(20)

	// At a line, the arrows are the box's.
	us := cgo_all_units(&g_app)
	if !testing.expect(t, len(us) >= 1, "a line to go to: the finished reply's, the one at work is on a page") do return
	cgo_go(&g_app, cgo_unit_place(&g_app, &us[len(us) - 1]))
	sc_settle(20)
	testing.expect(t, cgo_away(&g_app) && g_fam.line_r.w > 0, "the waiting line stays")
	sc_shot("fam-box-away")
	sc_key(.Up)
	testing.expect(t, !g_fam.open && cgo_away(&g_app), "up stays in the chat")
	ac_type("Why this one?")
	sc_settle(3)

	// A subagent's page covers the chat: the box is at its end again, the words wait at their line.
	fam_page_open(&g_app, fx_sub_mi(), 0, {}, 13)
	sc_settle(30)
	testing.expect(t, fam_page_on(&g_app) && !cgo_away(&g_app), "home")
	testing.expect_value(t, len(cgo_all_units(&g_app)), 0)
	testing.expect_value(t, ac_composer(), "")
	sc_shot("fam-box-page")
	vp := g_fam_page.vp
	press(Rect{vp.x, vp.y + vp.h * 0.5, vp.w, 20})
	testing.expect(t, !cgo_away(&g_app), "nothing under the page can be pressed")
	fam_page_close(&g_app)
	sc_settle(30)
	testing.expect(t, cgo_has_notes(), "the note is still there")
	sc_shot("fam-box-back")
}
