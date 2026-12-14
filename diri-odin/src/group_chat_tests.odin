package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// ── Group chat ordering under interleaved fake streams ───────────────────────
// A tiny model of the daemon: the parent thread "p" with main model "main", tagged children
// "c-neon" / "c-carbon". Each step mutates the state the way the daemon does; after every
// step the visible timeline must keep earlier entries exactly where they were.

@(private = "file")
Sim :: struct {
	s:        Store_State,
	main_idx: int, // the main agent's reply its job streams into (-1 none)
}

@(private = "file")
sim_init :: proc(sim: ^Sim) {
	store_state_init(&sim.s)
	append(&sim.s.threads, Store_Thread{id = strings.clone("p"), model_id = strings.clone("main")})
	for c in ([]string{"c-neon", "c-carbon"}) {
		append(&sim.s.threads, Store_Thread{id = strings.clone(c), parent_id = strings.clone("p"), model_id = strings.clone(c[2:])})
	}
	sim.main_idx = -1
}

@(private = "file")
sim_thread :: proc(sim: ^Sim, id: string) -> ^Store_Thread {
	return &sim.s.threads[store_find_thread(&sim.s, id)]
}

// The person tags `children` in one message (what daemon_tag_agent_op posts).
@(private = "file")
sim_tag :: proc(sim: ^Sim, text: string, children: ..string) {
	p := sim_thread(sim, "p")
	append(&p.messages, Store_Message{from_user = true, text = strings.clone(text), mention = Message_Mention_Info{is_cross_agent = true, child_thread_id = strings.clone(children[0])}})
	for c in children {
		ct := sim_thread(sim, c)
		group_post_block(sim_thread(sim, "p"), c, ct.model_id, "You", text, 0)
		ct = sim_thread(sim, c)
		append(&ct.messages, Store_Message{from_user = true, text = strings.clone(text)})
		append(&ct.messages, Store_Message{text = strings.clone("")})
		ct.running = true
	}
}

// The person messages the main agent (daemon_launch_thread_turn: prompt + empty reply).
@(private = "file")
sim_main_send :: proc(sim: ^Sim, text: string) {
	p := sim_thread(sim, "p")
	append(&p.messages, Store_Message{from_user = true, text = strings.clone(text)})
	append(&p.messages, Store_Message{model_id = strings.clone("main"), text = strings.clone("")})
	sim.main_idx = len(p.messages) - 1
	p.running = true
}

@(private = "file")
sim_delta :: proc(sim: ^Sim, id, chunk: string) {
	t := sim_thread(sim, id)
	m := id == "p" ? &t.messages[sim.main_idx] : &t.messages[len(t.messages) - 1]
	nt := strings.concatenate({m.text, chunk})
	delete(m.text)
	m.text = nt
}

@(private = "file")
sim_finish_child :: proc(sim: ^Sim, id: string, err := "") {
	ct := sim_thread(sim, id)
	ct.running = false
	txt := ct.messages[len(ct.messages) - 1].text
	testing_ok := group_settle_child_turn(&sim.s, id, txt, 3, err)
	assert(testing_ok)
}

@(private = "file")
sim_finish_main :: proc(sim: ^Sim) {
	sim_thread(sim, "p").running = false
}

// What the chat shows, one entry per message: "you:..", "main:..", "neon:.." with the text the
// block shows (the child's stream while pending), "neon:•••" while nothing arrived.
@(private = "file")
sim_timeline :: proc(sim: ^Sim) -> []string {
	p := sim_thread(sim, "p")
	out := make([dynamic]string, 0, len(p.messages), context.temp_allocator)
	for &m in p.messages {
		if m.from_user {
			append(&out, fmt.tprintf("you:%s", m.text))
			continue
		}
		who := m.model_id
		txt := m.text
		if m.mention.failed {
			txt = "failed"
		} else if m.mention.pending {
			ct := sim_thread(sim, m.mention.child_thread_id)
			txt, _ = group_block_live_text(ct)
			if len(txt) == 0 do txt = "•••"
		}
		append(&out, fmt.tprintf("%s:%s", who, txt))
	}
	return out[:]
}

// Earlier entries keep their place: every previous entry's author is unchanged at its index.
@(private = "file")
sim_expect_stable :: proc(t: ^testing.T, prev, cur: []string, loc := #caller_location) {
	testing.expect(t, len(cur) >= len(prev), "timeline never shrinks", loc = loc)
	for p, i in prev {
		if i >= len(cur) do break
		pa := p[:strings.index_byte(p, ':')]
		ca := cur[i][:strings.index_byte(cur[i], ':')]
		testing.expectf(t, pa == ca, "entry %d moved: %s -> %s", i, p, cur[i], loc = loc)
	}
}

@(private = "file")
sim_expect :: proc(t: ^testing.T, sim: ^Sim, want: []string, loc := #caller_location) {
	got := sim_timeline(sim)
	ok := len(got) == len(want)
	if ok do for w, i in want do if got[i] != w { ok = false; break }
	testing.expectf(t, ok, "timeline\n got  %v\n want %v", got, want, loc = loc)
}

@(test)
test_group_tagged_finishes_first_and_follow_up_after_both :: proc(t: ^testing.T) {
	sim: Sim
	sim_init(&sim)
	defer store_state_destroy(&sim.s)

	sim_tag(&sim, "@Neon thoughts?", "c-neon")
	sim_expect(t, &sim, {"you:@Neon thoughts?", "neon:•••"})
	// A follow-up to the main agent while Neon still types: after both, in send order.
	prev := sim_timeline(&sim)
	sim_main_send(&sim, "and you?")
	sim_expect_stable(t, prev, sim_timeline(&sim))
	testing.expect_value(t, group_live_msg_idx(sim_thread(&sim, "p").messages[:]), 3)
	// Both stream at once, token by token, interleaved: each grows in its own block.
	chunks := [?][2]string{{"c-neon", "I "}, {"p", "Main "}, {"c-neon", "think "}, {"p", "here."}, {"c-neon", "so."}}
	for c in chunks {
		prev = sim_timeline(&sim)
		sim_delta(&sim, c[0], c[1])
		sim_expect_stable(t, prev, sim_timeline(&sim))
	}
	sim_expect(t, &sim, {"you:@Neon thoughts?", "neon:I think so.", "you:and you?", "main:Main here."})
	sim_finish_child(&sim, "c-neon")
	sim_expect(t, &sim, {"you:@Neon thoughts?", "neon:I think so.", "you:and you?", "main:Main here."})
	testing.expect(t, !sim_thread(&sim, "p").messages[1].mention.pending, "settled")
	testing.expect_value(t, sim_thread(&sim, "p").messages[1].worked_secs, 3)
	sim_finish_main(&sim)
	sim_expect(t, &sim, {"you:@Neon thoughts?", "neon:I think so.", "you:and you?", "main:Main here."})
}

@(test)
test_group_main_finishes_first_and_mention_mid_turn :: proc(t: ^testing.T) {
	sim: Sim
	sim_init(&sim)
	defer store_state_destroy(&sim.s)

	sim_main_send(&sim, "plan it")
	sim_delta(&sim, "p", "Step one")
	// Mention while the main agent is mid-turn: Neon's block goes below the main reply.
	prev := sim_timeline(&sim)
	sim_tag(&sim, "@Neon check step one", "c-neon")
	sim_expect_stable(t, prev, sim_timeline(&sim))
	p := sim_thread(&sim, "p")
	testing.expect_value(t, group_live_msg_idx(p.messages[:]), 1) // still the main reply
	sim_delta(&sim, "p", ", two.")
	sim_delta(&sim, "c-neon", "Looks fine")
	sim_expect(t, &sim, {"you:plan it", "main:Step one, two.", "you:@Neon check step one", "neon:Looks fine"})
	sim_finish_main(&sim)
	sim_delta(&sim, "c-neon", ".")
	sim_expect(t, &sim, {"you:plan it", "main:Step one, two.", "you:@Neon check step one", "neon:Looks fine."})
	sim_finish_child(&sim, "c-neon")
	sim_expect(t, &sim, {"you:plan it", "main:Step one, two.", "you:@Neon check step one", "neon:Looks fine."})
}

@(test)
test_group_two_mentions_error_and_stop :: proc(t: ^testing.T) {
	sim: Sim
	sim_init(&sim)
	defer store_state_destroy(&sim.s)

	sim_tag(&sim, "@Neon @Carbon compare", "c-neon", "c-carbon")
	sim_expect(t, &sim, {"you:@Neon @Carbon compare", "neon:•••", "carbon:•••"})
	// Stop reaches both tagged agents.
	kids := group_pending_children(sim_thread(&sim, "p"))
	testing.expect_value(t, len(kids), 2)
	// Carbon streams first, Neon fails: neither moves.
	sim_delta(&sim, "c-carbon", "Carbon says A")
	sim_finish_child(&sim, "c-neon", "Agent exited with code 1")
	sim_expect(t, &sim, {"you:@Neon @Carbon compare", "neon:failed", "carbon:Carbon says A"})
	testing.expect_value(t, sim_thread(&sim, "p").messages[1].mention.error_text, "Agent exited with code 1")
	sim_finish_child(&sim, "c-carbon")
	sim_expect(t, &sim, {"you:@Neon @Carbon compare", "neon:failed", "carbon:Carbon says A"})
	testing.expect_value(t, len(group_pending_children(sim_thread(&sim, "p"))), 0)

	// Stopped with nothing written reads "(Stopped)"; a second tag of a busy agent gets a new block.
	sim_tag(&sim, "@Neon again", "c-neon")
	sim_thread(&sim, "c-neon").running = false
	_ = group_settle_child_turn(&sim.s, "c-neon", "", 0, "")
	sim_expect(t, &sim, {"you:@Neon @Carbon compare", "neon:failed", "carbon:Carbon says A", "you:@Neon again", "neon:(Stopped)"})
}

@(test)
test_group_order_persists_and_pending_repairs_on_reload :: proc(t: ^testing.T) {
	sim: Sim
	sim_init(&sim)
	defer store_state_destroy(&sim.s)
	sim_tag(&sim, "@Neon @Carbon go", "c-neon", "c-carbon")
	sim_main_send(&sim, "main too")
	sim_delta(&sim, "c-carbon", "partial")
	sim_finish_child(&sim, "c-neon", "boom")
	before := sim_timeline(&sim)

	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &sim.s)
	val, err := json.parse(transmute([]u8)strings.to_string(sb), allocator = context.temp_allocator)
	testing.expect(t, err == .None, "state json parses")
	loaded: Sim
	store_state_init(&loaded.s)
	defer store_state_destroy(&loaded.s)
	store_state_parse_obj(val.(json.Object), &loaded.s)
	loaded.main_idx = sim.main_idx
	// Same order, same pending/failed facts, rebuilt from saved state alone.
	after := sim_timeline(&loaded)
	testing.expect_value(t, len(after), len(before))
	for b, i in before do testing.expectf(t, after[i] == b, "entry %d: %s vs %s", i, after[i], b)
	lp := sim_thread(&loaded, "p")
	testing.expect(t, lp.messages[1].mention.failed && !lp.messages[1].mention.pending, "failed survives")
	testing.expect(t, lp.messages[2].mention.pending, "pending survives a save")

	// Daemon start: no job survives, so a pending block settles from its child's thread.
	testing.expect_value(t, group_repair_pending(&loaded.s), 1)
	lp = sim_thread(&loaded, "p")
	testing.expect(t, !lp.messages[2].mention.pending, "settled on boot")
	testing.expect_value(t, lp.messages[2].text, "partial")
	testing.expect_value(t, len(lp.messages), len(before)) // nothing appended, nothing moved
}

@(test)
test_group_reply_heads_name_blocks :: proc(t: ^testing.T) {
	sim: Sim
	sim_init(&sim)
	defer store_state_destroy(&sim.s)
	sim_tag(&sim, "@Neon hi", "c-neon")
	sim_main_send(&sim, "and you")
	p := sim_thread(&sim, "p")
	testing.expect(t, reply_head_kind(p.messages[:], 1, "main") == .Named, "tagged block shows its name")
	testing.expect(t, reply_head_kind(p.messages[:], 3, "main") == .Named, "main after a tagged block shows its name")
	testing.expect(t, reply_head_h(.Named) == REPLY_LEAD + REPLY_NAME_H)
	testing.expect(t, reply_head_key(1, .Named) != reply_head_key(1, .Switch))
}

@(test)
test_group_anchor_keeps_reading_position :: proc(t: ^testing.T) {
	c: Chat_Height_Cache
	defer chat_height_cache_destroy(&c)
	chat_height_cache_bind(&c, "p", 3)
	chat_height_cache_put(&c, 0, 11, 200, 180)
	off: f32 = 900
	// Block entirely above the viewport grew by 40: offset follows, later content stays put.
	testing.expect_value(t, group_anchor_adjust(&c, 0, 240, -500, 100, &off, false), f32(-40))
	testing.expect_value(t, off, f32(940))
	// Following the bottom, or a block reaching into the viewport: no adjustment.
	testing.expect_value(t, group_anchor_adjust(&c, 0, 260, -500, 100, &off, true), f32(0))
	testing.expect_value(t, group_anchor_adjust(&c, 0, 260, 0, 100, &off, false), f32(0))
	testing.expect_value(t, off, f32(940))
}

// Replies from sessions an agent tagged reach that agent with its next turn; the person's own tags
// only show in the chat.
@(test)
test_group_relay_agent_replies :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sim: Sim
	sim_init(&sim)
	defer store_state_destroy(&sim.s)
	sim_tag(&sim, "@Carbon look", "c-carbon") // the person
	group_post_block(sim_thread(&sim, "p"), "c-neon", "neon", "@Opus", "check", 0) // the main agent
	nt := sim_thread(&sim, "c-neon")
	append(&nt.messages, Store_Message{from_user = true, text = strings.clone("check")})
	append(&nt.messages, Store_Message{text = strings.clone("")})
	nt.title = strings.clone("Neon check")
	sim_delta(&sim, "c-neon", "All green.")
	sim_delta(&sim, "c-carbon", "Looks fine.")
	sim_finish_child(&sim, "c-neon")
	sim_finish_child(&sim, "c-carbon")

	p := sim_thread(&sim, "p")
	pi := store_find_thread(&sim.s, "p")
	got := group_relay_prompt(&sim.s, pi, "next")
	testing.expect(t, strings.contains(got, "All green.") && strings.contains(got, "c-neon") && strings.contains(got, "Neon check"), got)
	testing.expect(t, !strings.contains(got, "Looks fine."), "the person's tag stays in the chat")
	testing.expect(t, strings.has_suffix(got, "\n[Message:]\nnext"), got)

	// Saved and read back, it is still owed; once taken, never again.
	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &sim.s)
	val, _ := json.parse(transmute([]u8)strings.to_string(sb), allocator = context.temp_allocator)
	loaded: Store_State
	store_state_init(&loaded)
	defer store_state_destroy(&loaded)
	store_state_parse_obj(val.(json.Object), &loaded)
	testing.expect(t, strings.contains(group_relay_prompt(&loaded, store_find_thread(&loaded, "p"), "x"), "All green."), "survives a save")

	group_relay_taken(&sim.s, p.id)
	testing.expect_value(t, group_relay_prompt(&sim.s, pi, "next"), "next")
}


// Parent and child only: an answer to what a child asked goes back down to it; a turn some other
// session started sends nothing anywhere.
@(test)
test_relay_answer_goes_back_to_the_child_that_asked :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	append(&d.state.threads, Store_Thread{id = strings.clone("P"), title = strings.clone("Plan"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1})
	append(&d.state.threads, Store_Thread{id = strings.clone("C"), title = strings.clone("Kid"), parent_id = strings.clone("P"), task_by = strings.clone("P"), model_id = strings.clone("gpt-6.2-astra"), group_idx = -1})
	append(&d.state.threads, Store_Thread{id = strings.clone("X"), title = strings.clone("Other"), model_id = strings.clone("gpt-6.2-astra"), group_idx = -1})
	p := &d.state.threads[0]
	append(&p.messages, Store_Message{from_user = true, text = strings.clone("which version?")})
	append(&p.messages, Store_Message{text = strings.clone("Use v2.")})
	p.turn_by = strings.clone("C") // the child asked
	job := Daemon_Job{thread_id = "P", msg_idx = 1}
	_ = daemon_deliver_to_parent(&d, &job)
	c := &d.state.threads[store_find_thread(&d.state, "C")]
	testing.expect_value(t, len(c.messages), 1)
	if len(c.messages) == 1 {
		testing.expect_value(t, c.messages[0].text, "Use v2.")
		testing.expect(t, c.messages[0].mention.relay && c.messages[0].mention.child_thread_id == "P" && c.relay_check, "owed to the child's agent")
		testing.expect(t, strings.contains(group_relay_text(&d.state, store_find_thread(&d.state, "C")), `"Plan" (Diri session P) replied:`), "framed as the parent's reply")
	}

	// A session that is neither parent nor child gets nothing back.
	p = &d.state.threads[0]
	delete(p.turn_by)
	p.turn_by = strings.clone("X")
	_ = daemon_deliver_to_parent(&d, &job)
	testing.expect_value(t, len(d.state.threads[store_find_thread(&d.state, "X")].messages), 0)
	testing.expect_value(t, len(d.state.threads[store_find_thread(&d.state, "C")].messages), 1)
}

// Who gave an agent its work: the person or its parent. A child asking something doesn't change it,
// which is what keeps parent and child from answering each other forever.
@(test)
test_task_owner :: proc(t: ^testing.T) {
	th := Store_Thread{id = "C", parent_id = "P"}
	defer delete(th.task_by)
	group_task_from(&th, "P")
	testing.expect_value(t, th.task_by, "P")
	group_task_from(&th, "G") // its own child asking
	testing.expect_value(t, th.task_by, "P")
	group_task_from(&th, "") // the person
	testing.expect_value(t, th.task_by, "")
}

// A running sub-session opened by the parent (not @tagged) must not draw a loading bubble or add
// height to the parent's transcript; only a tagged child's pending block shows there.
@(test)
test_untagged_child_loading_stays_out_of_parent_chat :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/untagged-child-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		chat_height_cache_destroy(&g_app.chat_h_cache)
		g_app.chat_h_cache = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	state_json := fmt.tprintf(
		`{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"alerts_on":false,"sounds_on":false,"default_model":"gemini-4-neon-high"}},"groups":[{{"name":"dirijor","path":"%s"}}],"threads":[` +
		`{{"id":"t-parent","group_idx":0,"title":"Parent","cwd":"%s","model_id":"gemini-4-neon-high","running":false,"updated_at":2,"messages":[{{"from_user":true,"model_id":"gemini-4-neon-high","text":"Open a sub-session","steps":[]}},{{"from_user":false,"model_id":"gemini-4-neon-high","text":"Opened legal side.","steps":[]}}]}},` +
		`{{"id":"t-child","parent_id":"t-parent","group_idx":0,"title":"legal side","cwd":"%s","model_id":"gemini-4-neon-high","running":true,"updated_at":3,"messages":[{{"from_user":true,"model_id":"gemini-4-neon-high","text":"Do the work","steps":[]}},{{"from_user":false,"model_id":"gemini-4-neon-high","text":"","steps":["Read bench/excalidraw_arch_demo.py"]}}]}}]}}`,
		home, home, home,
	)
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)state_json) == nil) do return

	app_init()
	store_state_destroy(&g_app.client.state)
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-parent"))

	frame_one :: proc() {
		qcap, qc: i32
		quads := diri_os_headless_quad_buf(&qcap)
		bg, ime: [4]f32
		dark: bool
		diri_os_headless_frame_tick()
		_ = app_frame(nil, 0, 1440, 900, 1.0 / 60, quads, qcap, &qc, &bg, &dark, &ime)
	}

	// 1. Untagged running child: no typing bubble hit, no extra height vs idle child.
	frame_one()
	frame_one()
	running_h := g_app.chat_scroll.content_h
	testing.expect_value(t, g_app.reply_hit_count, 0)

	ci := store_find_thread(&g_app.client.state, "t-child")
	pi := store_find_thread(&g_app.client.state, "t-parent")
	th := theme_build(.Neutral, true, false)
	sm := size_metrics(g_app.size_tier)
	code_lines: [1]string
	measured_running := measure_chat_content_height(&g_app, &g_app.agents[g_app.active_agent], &g_app.client.state.threads[pi], 680.0, sm, &th, false, code_lines[:], g_app.reply_inset)

	g_app.client.state.threads[ci].running = false
	frame_one()
	idle_h := g_app.chat_scroll.content_h
	measured_idle := measure_chat_content_height(&g_app, &g_app.agents[g_app.active_agent], &g_app.client.state.threads[pi], 680.0, sm, &th, false, code_lines[:], g_app.reply_inset)
	testing.expectf(t, abs(running_h - idle_h) < 0.5, "untagged running child must not change parent height (%.1f vs %.1f)", running_h, idle_h)
	testing.expectf(t, abs(measured_running - measured_idle) < 0.5, "untagged running child must not change measured height (%.1f vs %.1f)", measured_running, measured_idle)

	// 2. Tagged child (pending block in parent): its loading state IS shown in the parent.
	g_app.client.state.threads[ci].running = true
	group_post_block(&g_app.client.state.threads[pi], "t-child", "gemini-4-neon-high", "You", "check", 0)
	frame_one()
	testing.expect_value(t, g_app.reply_hit_count, 1)
	testing.expect(t, g_app.chat_scroll.content_h > idle_h + 20.0, "tagged pending block draws in parent")
}
