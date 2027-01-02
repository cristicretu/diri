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
	measured_running := measure_chat_content_height(&g_app, &g_app.agents[g_app.active_agent], &g_app.client.state.threads[pi], 680.0, sm, &th, false, g_app.reply_inset)

	g_app.client.state.threads[ci].running = false
	frame_one()
	idle_h := g_app.chat_scroll.content_h
	measured_idle := measure_chat_content_height(&g_app, &g_app.agents[g_app.active_agent], &g_app.client.state.threads[pi], 680.0, sm, &th, false, g_app.reply_inset)
	testing.expectf(t, abs(running_h - idle_h) < 0.5, "untagged running child must not change parent height (%.1f vs %.1f)", running_h, idle_h)
	testing.expectf(t, abs(measured_running - measured_idle) < 0.5, "untagged running child must not change measured height (%.1f vs %.1f)", measured_running, measured_idle)

	// 2. Tagged child (pending block in parent): its loading state IS shown in the parent.
	g_app.client.state.threads[ci].running = true
	group_post_block(&g_app.client.state.threads[pi], "t-child", "gemini-4-neon-high", "You", "check", 0)
	frame_one()
	testing.expect_value(t, g_app.reply_hit_count, 1)
	testing.expect(t, g_app.chat_scroll.content_h > idle_h + 20.0, "tagged pending block draws in parent")
}

@(test)
test_group_multi_tag_sibling_visibility_and_prompt_cache :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sim: Sim
	sim_init(&sim)
	defer store_state_destroy(&sim.s)

	// Main turn settled first, then user tags BOTH @Neon and @Carbon in one message.
	sim_main_send(&sim, "suggest plugin ideas")
	sim_delta(&sim, "p", "Here are 4 ideas.")
	sim_finish_main(&sim)

	p := sim_thread(&sim, "p")
	// Add an internal agent_only report that must never leak to tagged children.
	append(&p.messages, Store_Message{
		from_user = false,
		model_id  = strings.clone("sub"),
		text      = strings.clone("secret internal subagent report"),
		mention   = Message_Mention_Info{is_cross_agent = true, agent_only = true, child_thread_id = strings.clone("c-sub")},
	})

	// Turn 1: @Neon @Carbon compare -> both blocks posted pending (indices 4 and 5).
	sim_tag(&sim, "@Neon @Carbon compare", "c-neon", "c-carbon")
	p = sim_thread(&sim, "p")
	plen := len(p.messages) // 6: [0]u [1]main [2]agent_only [3]u-tag [4]neon-block [5]carbon-block
	neon := sim_thread(&sim, "c-neon")
	carbon := sim_thread(&sim, "c-carbon")
	// Both children track sibling pending block at Turn 1 launch.
	group_apply_child_sync(neon, plen, {5})
	group_apply_child_sync(carbon, plen, {4})

	// Carbon settles in place at index 5; Neon settles at index 4 (len(p.messages) is STILL 6!).
	sim_delta(&sim, "c-carbon", "Carbon prefers Database Browser.")
	sim_finish_child(&sim, "c-carbon")
	sim_delta(&sim, "c-neon", "Neon prefers Local API Client.")
	sim_finish_child(&sim, "c-neon")

	// Turn 2: User tags @Neon asking about Carbon's point.
	pend_out: [dynamic]int
	defer delete(pend_out)
	p2, s2 := build_mention_context_prompt(p, "c-neon", neon.parent_synced_msg_count, "@Neon thoughts on Carbon?", context.temp_allocator, neon.parent_pending_idxs[:], &pend_out)
	testing.expect(t, strings.contains(p2, "Carbon prefers Database Browser."), "Neon must see sibling Carbon's settled reply")
	testing.expect(t, !strings.contains(p2, "secret internal subagent report"), "agent_only never leaks")
	testing.expect(t, !strings.contains(p2, "Neon prefers Local API Client."), "never echoes own reply")
	testing.expect(t, !strings.contains(p2, "@Neon @Carbon compare"), "never echoes own Turn 1 multi-tag prompt")
	testing.expect_value(t, len(pend_out), 0)
	group_apply_child_sync(neon, s2, pend_out[:])

	// Also verify Carbon (2nd tagged child, whose id != pmsg.mention.child_thread_id!) does NOT get Turn 1 prompt echoed!
	p2c, _ := build_mention_context_prompt(p, "c-carbon", 0, "@Carbon follow up", context.temp_allocator, nil, &pend_out)
	testing.expect(t, !strings.contains(p2c, "@Neon @Carbon compare"), "2nd sibling never gets multi-tag prompt echoed")

	// Turn 3: Nothing new settled on parent -> byte-identical raw prompt (100% prompt-cache hit!).
	p3, _ := build_mention_context_prompt(p, "c-neon", neon.parent_synced_msg_count, "@Neon ship it", context.temp_allocator, neon.parent_pending_idxs[:], &pend_out)
	testing.expect_value(t, p3, "@Neon ship it")
}

@(test)
test_group_main_agent_sees_user_tagged_replies_cache_safe :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sim: Sim
	sim_init(&sim)
	defer store_state_destroy(&sim.s)

	// Ordinary non-group turn: zero overhead.
	sim_main_send(&sim, "hello")
	sim_delta(&sim, "p", "hi there")
	sim_finish_main(&sim)
	p := sim_thread(&sim, "p")
	sync_to := 0
	pend: [dynamic]int
	defer delete(pend)
	raw := group_main_context_prompt(p, "next question", context.temp_allocator, &sync_to, &pend)
	testing.expect_value(t, raw, "next question")

	// User tags @Neon and @Carbon; Neon settles, Carbon is still streaming!
	sim_tag(&sim, "@Neon @Carbon better ideas?", "c-neon", "c-carbon")
	sim_delta(&sim, "c-neon", "Build a native SQLite browser.")
	sim_finish_child(&sim, "c-neon")

	p = sim_thread(&sim, "p")
	got1 := group_main_context_prompt(p, "build Neon's idea", context.temp_allocator, &sync_to, &pend)
	testing.expect(t, strings.contains(got1, "[Group chat updates since your last turn:]"), "main gets group delta")
	testing.expect(t, strings.contains(got1, "@Neon @Carbon better ideas?"), "main sees user tag prompt")
	testing.expect(t, strings.contains(got1, "Build a native SQLite browser."), "main sees Neon's settled reply")
	testing.expect(t, strings.has_suffix(got1, "\n[Message:]\nbuild Neon's idea"), "raw prompt at end")
	testing.expect_value(t, len(pend), 1) // Carbon's block is still pending!
	group_apply_main_sync(p, sync_to, pend[:])

	// Next turn while Carbon STILL hasn't settled: told so again, and nothing else.
	testing.expect(t, strings.contains(got1, "[No reply yet from:]") && strings.contains(got1, "(Diri session c-carbon) is still working (asked:"), got1)
	got2 := group_main_context_prompt(p, "keep going", context.temp_allocator, &sync_to, &pend)
	testing.expect(t, strings.has_prefix(got2, "[No reply yet from:]") && strings.has_suffix(got2, "\n[Message:]\nkeep going") && !strings.contains(got2, "SQLite"), got2)
	testing.expect_value(t, len(pend), 1)

	// Carbon settles in place -> main's NEXT turn sees Carbon's reply ONCE, never duplicating Neon!
	sim_delta(&sim, "c-carbon", "Also add a local API client.")
	sim_finish_child(&sim, "c-carbon")
	got3 := group_main_context_prompt(p, "combine both", context.temp_allocator, &sync_to, &pend)
	testing.expect(t, strings.contains(got3, "Also add a local API client."), "main receives newly settled Carbon reply")
	testing.expect(t, !strings.contains(got3, "Build a native SQLite browser."), "never duplicates Neon's already-seen reply")
	testing.expect_value(t, len(pend), 0)
	group_apply_main_sync(p, sync_to, pend[:])

	// Following turn: 0 bytes overhead (100% prompt-cache hit!).
	got4 := group_main_context_prompt(p, "done", context.temp_allocator, &sync_to, &pend)
	testing.expect_value(t, got4, "done")

	// Persistence roundtrip of pending watch lists & cursors.
	append(&p.main_pending_idxs, 3)
	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &sim.s)
	loaded: Store_State
	store_state_init(&loaded)
	defer store_state_destroy(&loaded)
	testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(sb), &loaded), "state parses")
	lp := &loaded.threads[store_find_thread(&loaded, "p")]
	testing.expect_value(t, lp.main_synced_msg_count, p.main_synced_msg_count)
	testing.expect_value(t, len(lp.main_pending_idxs), 1)
	testing.expect_value(t, lp.main_pending_idxs[0], 3)
}

@(test)
test_group_settle_preserves_steps_and_warm_standby_pool :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// 1. Settling copies child work-log steps + meta into parent block.
	sim: Sim
	sim_init(&sim)
	defer store_state_destroy(&sim.s)
	sim_tag(&sim, "@Neon audit", "c-neon")
	ct := sim_thread(&sim, "c-neon")
	cmsg := &ct.messages[len(ct.messages) - 1]
	append(&cmsg.steps, strings.clone("Read group_chat.odin"))
	msg_step_meta_set(cmsg, 0, {kind = .Read})
	sim_delta(&sim, "c-neon", "Looks clean.")
	testing.expect(t, group_settle_child_turn(&sim.s, "c-neon", cmsg.text, 5, "", cmsg.steps[:], cmsg.step_meta[:]))
	pb := &sim_thread(&sim, "p").messages[1]
	testing.expect_value(t, len(pb.steps), 1)
	testing.expect_value(t, pb.steps[0], "Read group_chat.odin")
	testing.expect_value(t, step_meta_at(pb.steps[:], pb.step_meta[:], 0).kind, Step_Kind.Read)

	// 2. Warm standby pool: group-chat participants stay warm without triggering `th.background`;
	// non-group single chats do not; LRU cap evicts oldest when > LIVE_WARM_MAX.
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer {
		for &j in d.jobs do daemon_job_destroy(&j)
		delete(d.jobs)
		store_state_destroy(&d.state)
	}
	append(&d.state.threads, Store_Thread{id = strings.clone("solo"), model_id = strings.clone("claude-opus-5-5")})
	append(&d.state.threads, Store_Thread{id = strings.clone("parent"), model_id = strings.clone("claude-opus-5-5")})
	append(&d.state.threads, Store_Thread{id = strings.clone("untagged-sub"), parent_id = strings.clone("parent"), model_id = strings.clone("claude-opus-5-5")})
	for k in 0 ..< 5 {
		cid := fmt.aprintf("kid-%d", k)
		append(&d.state.threads, Store_Thread{
			id        = cid,
			parent_id = strings.clone("parent"),
			model_id  = strings.clone("claude-opus-5-5"),
		})
		group_post_block(&d.state.threads[1], cid, "claude-opus-5-5", "You", "hi", 1000)
	}
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("solo"), provider = .Claude, model_id = strings.clone("claude-opus-5-5"), stdin_fd = 999, live = Live{way = .Claude_Stdin, ready = true, idle = true}})
	testing.expect(t, !live_group_warm_keep(&d, &d.jobs[0]), "solo chat does not enter warm standby")
	d.jobs[0].stdin_fd = -1

	append(&d.jobs, Daemon_Job{thread_id = strings.clone("untagged-sub"), provider = .Claude, model_id = strings.clone("claude-opus-5-5"), stdin_fd = 998, live = Live{way = .Claude_Stdin, ready = true, idle = true}})
	testing.expect(t, !live_group_warm_keep(&d, &d.jobs[1]), "untagged sub-session does not enter warm standby")
	d.jobs[1].stdin_fd = -1

	// Create 5 tagged child jobs; warm pool must cap at LIVE_WARM_MAX (4) and evict oldest (kid-0).
	for k in 0 ..< 5 {
		append(&d.jobs, Daemon_Job{
			thread_id  = fmt.aprintf("kid-%d", k),
			provider   = .Claude,
			model_id   = strings.clone("claude-opus-5-5"),
			stdin_fd   = 100 + i32(k),
			started_at = i64(1000 + k),
			live       = Live{way = .Claude_Stdin, ready = true, idle = true, idle_ms = i64(1000 + k)},
		})
		testing.expect(t, live_group_warm_keep(&d, &d.jobs[len(d.jobs) - 1]), "group child enters warm standby")
	}
	// Verify calm UI state: warm standby sets live_ok=true and background=false!
	kid4 := &d.state.threads[store_find_thread(&d.state, "kid-4")]
	live_sync_thread(&d, kid4)
	testing.expect(t, !kid4.background, "warm standby never shows working spinner")
	testing.expect(t, kid4.live_ok, "warm standby accepts instant live input")
	testing.expect(t, !d.jobs[2].live.warm, "oldest warm standby (kid-0) evicted by LRU cap")
	// Clear fake fds before destroy so we never close real fds.
	for &j in d.jobs do j.stdin_fd = -1
}

@(test)
test_group_optimistic_tag :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := new(App_State)
	defer free(app)
	store_state_init(&app.client.state)
	defer store_state_destroy(&app.client.state)
	app.client.has_state = true

	append(&app.client.state.threads, Store_Thread{id = strings.clone("p"), model_id = strings.clone("gemini-4-neon-high")})
	append(&app.client.state.threads, Store_Thread{id = strings.clone("c-claude"), parent_id = strings.clone("p"), model_id = strings.clone("claude-opus-5-5")})
	claude_spec, _ := mention_resolve_model("@Opus")
	main_too := group_optimistic_tag(app, "p", "@Opus audit this", nil, {claude_spec})
	testing.expect(t, !main_too, "tagging Claude in Neon thread does not mark Neon busy")
	pth := &app.client.state.threads[0]
	testing.expect_value(t, len(pth.messages), 2)
	testing.expect(t, pth.messages[0].from_user && pth.messages[0].text == "@Opus audit this")
	testing.expect(t, pth.messages[1].mention.pending && pth.messages[1].mention.child_thread_id == "c-claude")
}

@(test)
test_mention_file_rank_exact_parity_with_naive :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Build a diverse corpus of 1,500 paths including edge cases (mixed case, deep dirs, dots, >239B, Unicode).
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	dirs := [?]string{
		"src", "diri-odin/src", "Packages/UI/Components", "a/b/c/d/e",
		"tests/group_chat", "docs/guides", "scripts/bench", "services/API-v2",
	}
	names := [?]string{
		"main.odin", "group_chat.odin", "GroupChatView.tsx", "mention_picker.odin",
		"README.md", "handler_01.go", "index.ts", "cache.rs", "a.c", "config.json",
		"café_menu.md", "live_turns_tests.odin", "agent_mentions.odin",
	}
	files := make([dynamic]string, 0, 1500)
	defer delete(files)
	for i in 0 ..< 1498 {
		fmt.sbprintf(&sb, "%s/m%d/%s\x00", dirs[i % len(dirs)], i % 23, names[i % len(names)])
	}
	fmt.sbprintf(&sb, "%s/too_long.odin\x00", strings.repeat("x", 240, context.temp_allocator))
	fmt.sbprintf(&sb, "exact.odin\x00")
	raw := strings.to_string(sb)
	start := 0
	for i in 0 ..< len(raw) {
		if raw[i] != 0 do continue
		append(&files, raw[start:i])
		start = i + 1
	}

	masks, base_masks, path_bg, base_bg, base_offs := mention_build_file_index(files[:], context.allocator)
	defer { delete(masks); delete(base_masks); delete(path_bg); delete(base_bg); delete(base_offs) }
	fidx := Mention_File_Index{files[:], masks[:], base_masks[:], path_bg[:], base_bg[:], base_offs[:]}

	queries := [?]string{"c", "cl", "group", "GC", "main.od", "src/m1/main", "exact.odin", "API", "caf", "odin", "xyz_none", "a/b/main", "ts", "handler_01", "_tests"}
	for q in queries {
		// Reference naive implementation
		Hit :: struct { idx, score: int }
		ref: [MAX_MENTION_CANDIDATES]Hit
		nref := 0
		for p, i in files {
			if len(p) > 239 do continue
			base := p
			if sl := strings.last_index_byte(p, '/'); sl >= 0 do base = p[sl + 1:]
			sc := -1
			if s1, ok := folder_fuzzy(q, base); ok do sc = s1 * 2
			if s2, ok := folder_fuzzy(q, p, nil, strings.index_byte(q, '/') >= 0); ok do sc = max(sc, s2)
			if sc < 0 do continue
			pos := nref
			for pos > 0 && ref[pos - 1].score < sc do pos -= 1
			if pos >= len(ref) do continue
			if nref < len(ref) do nref += 1
			for k := nref - 1; k > pos; k -= 1 do ref[k] = ref[k - 1]
			ref[pos] = Hit{i, sc}
		}

		fast: [MAX_MENTION_CANDIDATES]Mention_Candidate
		nfast := mention_rank_file_candidates(q, fidx, fast[:], 0)
		testing.expectf(t, nfast == nref, "query %q count: fast=%d ref=%d", q, nfast, nref)
		for k in 0 ..< min(nfast, nref) {
			mf := fast[k].payload.(Mention_File)
			got_p := mention_path(&mf)
			want_p := files[ref[k].idx]
			testing.expectf(t, got_p == want_p && fast[k].score == ref[k].score,
				"query %q rank %d mismatch: got (%q, %d) want (%q, %d)", q, k, got_p, fast[k].score, want_p, ref[k].score)
		}
	}
}

// Who is still to answer, in the words the agent reads.
@(test)
test_group_open_says_what_holds_it :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sim: Sim
	sim_init(&sim)
	defer store_state_destroy(&sim.s)
	sim_tag(&sim, "@Neon review it", "c-neon")
	p := sim_thread(&sim, "p")
	p.messages[1].started_at = diri_now_unix() - 130
	ask :: proc(sim: ^Sim, tools := true) -> string {
		return group_main_context_prompt(sim_thread(sim, "p"), "then wait and fix it", s = &sim.s, tools = tools)
	}
	got := ask(&sim)
	testing.expect(t, strings.contains(got, "is still working (asked: \"@Neon review it\"), 2 min so far."), got)
	testing.expect(t, strings.contains(got, "mode \"notify\"") && !strings.contains(got, "mode \"cancel\""), got)
	testing.expect(t, strings.has_suffix(got, "then wait and fix it"), "the message itself comes last")

	group_waits_add(p, "c-neon")
	got = ask(&sim)
	testing.expect(t, strings.contains(got, "You are waiting for it") && strings.contains(got, "mode \"cancel\"") && !strings.contains(got, "mode \"notify\""), got)
	group_waits_clear(p)

	n := sim_thread(&sim, "c-neon")
	n.limit.resume_at = diri_now_unix() + 3600
	testing.expect(t, strings.contains(ask(&sim), "is paused by a usage limit until"), "a pause has an end")
	n.limit.resume_at = 0
	append(&n.tool_approvals, Tool_Approval{id = strings.clone("a")})
	testing.expect(t, strings.contains(ask(&sim), "needs the user's answer"), "a question holds it")

	// On another machine there are no Diri tools to call.
	got = ask(&sim, false)
	testing.expect(t, !strings.contains(got, "diri_wait_for_session") && strings.contains(got, "comes to you as a new message"), got)
}

// A failure and a stop are told apart from an answer, and each only once.
@(test)
test_group_main_hears_of_failures :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sim: Sim
	sim_init(&sim)
	defer store_state_destroy(&sim.s)
	sim_tag(&sim, "@Neon @Carbon review it", "c-neon", "c-carbon")
	sim_finish_child(&sim, "c-neon", "No credits left")
	sim_finish_child(&sim, "c-carbon")
	p := sim_thread(&sim, "p")
	sync := 0
	pend: [dynamic]int
	defer delete(pend)
	got := group_main_context_prompt(p, "so?", context.temp_allocator, &sync, &pend)
	testing.expect(t, strings.contains(got, "(could not reply: No credits left)") && strings.contains(got, "(was stopped before it answered)"), got)
	group_apply_main_sync(p, sync, pend[:])
	testing.expect_value(t, group_main_context_prompt(p, "and now?"), "and now?")
}

// A long review arrives whole; past the budget the oldest go, never the one the message is about.
@(test)
test_group_excerpt_keeps_the_newest :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sim: Sim
	sim_init(&sim)
	defer store_state_destroy(&sim.s)
	review := strings.concatenate({strings.repeat("finding ", 700, context.temp_allocator), "LAST FINDING"}, context.temp_allocator)
	for i in 0 ..< 6 {
		sim_tag(&sim, fmt.tprintf("@Neon pass %d", i), "c-neon")
		sim_delta(&sim, "c-neon", review)
		sim_finish_child(&sim, "c-neon")
	}
	got := group_main_context_prompt(sim_thread(&sim, "p"), "fix it")
	testing.expect(t, strings.contains(got, "@Neon pass 5") && strings.contains(got, "LAST FINDING\n\n[Message:]"), "the newest whole")
	testing.expect(t, !strings.contains(got, "@Neon pass 0") && strings.contains(got, "earlier messages left out: diri_read_session p has them"), got[:200])
	testing.expect(t, len(got) < GROUP_MAIN_MAX + 1024, "bounded")

	// A tagged agent: the reply "it" is, whole; the ones before it shortened.
	p := sim_thread(&sim, "p")
	kid, _ := build_mention_context_prompt(p, "c-carbon", 0, "@Carbon review it")
	testing.expect_value(t, strings.count(kid, "LAST FINDING"), 1)
	testing.expect(t, strings.contains(kid, "(cut short here: diri_read_session c-neon has the rest)"), "says where the rest is")
}

// A reply reaches the chat's agent once, whichever way it comes first.
@(test)
test_group_reply_is_given_once :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sim: Sim
	sim_init(&sim)
	defer store_state_destroy(&sim.s)
	sim_tag(&sim, "@Neon review it", "c-neon")
	p := sim_thread(&sim, "p")
	sync := 0
	pend: [dynamic]int
	defer delete(pend)
	_ = group_main_context_prompt(p, "wait for it", context.temp_allocator, &sync, &pend)
	group_apply_main_sync(p, sync, pend[:])
	group_waits_add(p, "c-neon")
	sim_delta(&sim, "c-neon", "Two bugs.")
	sim_finish_child(&sim, "c-neon")

	// diri_wait_for_session had it: no message brings it again, and nobody waits.
	group_relay_taken(&sim.s, "p", "c-neon")
	testing.expect_value(t, group_main_context_prompt(p, "next", context.temp_allocator, &sync, &pend), "next")
	testing.expect_value(t, p.waits_on, "")

	// The person's next message had it.
	sim_tag(&sim, "@Neon again", "c-neon")
	group_waits_add(p, "c-neon")
	sim_delta(&sim, "c-neon", "All fixed.")
	sim_finish_child(&sim, "c-neon")
	d := Daemon{state = sim.s} // the same threads
	_ = group_waits_settle(&d, 0, false)
	got := group_relay_prompt(&sim.s, 0, group_main_context_prompt(p, "well?", context.temp_allocator, &sync, &pend))
	testing.expect(t, strings.count(got, "All fixed.") == 1 && !strings.contains(got, "Two bugs."), got)
	group_apply_main_sync(p, sync, pend[:])
	group_relay_taken(&sim.s, "p")
	testing.expect_value(t, p.waits_on, "")
	testing.expect_value(t, group_main_context_prompt(p, "ok", context.temp_allocator, &sync, &pend), "ok")
}

// A tagged agent knows of the chat's own agent at work, unless that one is busy because of it.
@(test)
test_group_tagged_hears_of_main_and_peers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sim: Sim
	sim_init(&sim)
	defer store_state_destroy(&sim.s)
	sim_main_send(&sim, "build it")
	p := sim_thread(&sim, "p")
	got, _ := build_mention_context_prompt(p, "c-neon", 0, "@Neon review it when it's done", s = &sim.s)
	testing.expect(t, strings.contains(got, "(Diri session p) is still working") && strings.contains(got, "diri_wait_for_session"), got)
	got, _ = build_mention_context_prompt(p, "c-neon", 0, "@Neon review it", s = &sim.s, asked_by_agent = true)
	testing.expect(t, !strings.contains(got, "No reply yet"), got)
	sim_finish_main(&sim)
	got, _ = build_mention_context_prompt(p, "c-neon", len(p.messages), "@Neon review, then @Carbon fix", peers = {{"c-carbon", "Carbon"}}, s = &sim.s)
	testing.expect(t, strings.contains(got, "Carbon (Diri session c-carbon) got this same message") && strings.contains(got, "your part comes after theirs"), got)
}

// A copy of a chat with a tagged agent still typing in it: that reply is never coming there. What
// other agents reported to this chat's stays out of sight in the copy too.
@(test)
test_group_fork_has_no_endless_typing :: proc(t: ^testing.T) {
	sim: Sim
	sim_init(&sim)
	defer store_state_destroy(&sim.s)
	sim_tag(&sim, "@Neon review it", "c-neon")
	p := sim_thread(&sim, "p")
	append(&p.messages, Store_Message{text = strings.clone("for the agent"), mention = {is_cross_agent = true, agent_only = true, relay = true, child_thread_id = strings.clone("c-carbon")}})
	f := store_thread_branch_clone(p, len(p.messages), "fork", "Fork")
	defer store_thread_destroy(&f)
	testing.expect(t, !f.messages[1].mention.pending && p.messages[1].mention.pending, "only the original waits")
	testing.expect(t, reply_steered_away(&f.messages[1], false, "fork", 1), "and nothing is drawn in its place")
	testing.expect(t, group_agent_only(&f.messages[2]) && !f.messages[2].mention.relay, "a report stays the agent's, and is not owed again")
}

// An agent on another machine waits for what it was told is still to come, and nobody in a circle.
@(test)
test_group_waits_without_tools :: proc(t: ^testing.T) {
	sim: Sim
	sim_init(&sim)
	defer store_state_destroy(&sim.s)
	sim_tag(&sim, "@Neon @Carbon review it", "c-neon", "c-carbon")
	group_waits_toolless(&sim.s, "p", "p", {1, 2})
	testing.expect_value(t, sim_thread(&sim, "p").waits_on, "") // it has the tools
	for &th in sim.s.threads do th.host = strings.clone("devbox")
	group_waits_toolless(&sim.s, "p", "p", {1, 2, 99})
	testing.expect_value(t, sim_thread(&sim, "p").waits_on, "c-neon,c-carbon")
	group_waits_toolless(&sim.s, "c-neon", "p", {0, 1})
	testing.expect_value(t, sim_thread(&sim, "c-neon").waits_on, "")
}

// The chat, as a daemon has it. `sim` and `d` share the threads; free `d`'s.
@(private = "file")
sim_daemon :: proc(sim: ^Sim, d: ^Daemon) {
	d.state = sim.s
}

// What goes with a message to the chat's agent, as daemon_submit does it.
@(private = "file")
sim_main_told :: proc(sim: ^Sim, d: ^Daemon, prompt: string) -> string {
	pend: [dynamic]int
	defer delete(pend)
	sync := 0
	_ = group_waits_settle(d, store_find_thread(&d.state, "p"), false)
	got := group_main_context_prompt(sim_thread(sim, "p"), prompt, context.temp_allocator, &sync, &pend, s = &d.state)
	group_apply_main_sync(sim_thread(sim, "p"), sync, pend[:])
	return got
}

// A tagged agent waits for the chat's own: it gets that one's reply, not the last thing said in the chat.
@(test)
test_group_wait_for_the_chats_agent :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sim: Sim
	sim_init(&sim)
	sim_main_send(&sim, "review it")
	sim_tag(&sim, "@Neon fix after the review", "c-neon")
	d: Daemon
	sim_daemon(&sim, &d)
	defer store_state_destroy(&d.state)
	testing.expect_value(t, group_wait_on(&d, "c-neon", "p"), Group_Wait_Answer.Waiting)
	sim_delta(&sim, "c-neon", "Waiting for the review.")
	sim_finish_child(&sim, "c-neon")
	sim_delta(&sim, "p", "Two bugs.")
	sim_finish_main(&sim)
	daemon_wait_pump(&d)
	got := group_relay_text(&d.state, store_find_thread(&d.state, "c-neon"))
	testing.expect(t, strings.contains(got, "Two bugs.") && !strings.contains(got, "Waiting for the review."), got)
	testing.expect_value(t, mcp_latest_assistant_response(sim_thread(&sim, "p")), "Two bugs.") // diri_wait_for_session's own
}

// The chat's agent waits for one that waits itself. A message meanwhile doesn't end that, and it is told.
@(test)
test_group_wait_outlives_a_message :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sim: Sim
	sim_init(&sim)
	sim_tag(&sim, "@Neon review @Carbon fix", "c-neon", "c-carbon")
	d: Daemon
	sim_daemon(&sim, &d)
	defer store_state_destroy(&d.state)
	testing.expect_value(t, group_wait_on(&d, "c-carbon", "c-neon"), Group_Wait_Answer.Waiting)
	testing.expect_value(t, group_wait_on(&d, "p", "c-carbon"), Group_Wait_Answer.Waiting)
	sim_delta(&sim, "c-carbon", "Waiting for the review.")
	sim_finish_child(&sim, "c-carbon")
	for _ in 0 ..< 2 { // its last words are old news the second time; that it isn't done is not
		got := sim_main_told(&sim, &d, "how is it going?")
		testing.expect_value(t, sim_thread(&sim, "p").waits_on, "c-carbon")
		testing.expect(t, strings.contains(got, "Diri session c-carbon) is waiting for another agent's reply. You are waiting for it"), got)
	}
}

// Two asked for, and one answers before the agent gets to say it waits: both replies come, in one turn.
// One it has read already isn't brought again.
@(test)
test_group_wait_keeps_a_fast_reply :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for read in ([]bool{false, true}) {
		sim: Sim
		sim_init(&sim)
		sim_tag(&sim, "@Neon @Carbon review", "c-neon", "c-carbon")
		d: Daemon
		sim_daemon(&sim, &d)
		defer store_state_destroy(&d.state)
		_ = sim_main_told(&sim, &d, "wait for both")
		sim_delta(&sim, "c-neon", "First review")
		sim_finish_child(&sim, "c-neon")
		if read do _ = sim_main_told(&sim, &d, "anything?")
		daemon_handle_client_line(&d, -1, `{"op":"wait_on","thread_id":"p","session_ids":["c-neon","c-carbon"]}`)
		testing.expect_value(t, sim_thread(&sim, "p").waits_on, read ? "c-carbon" : "c-carbon,c-neon")
		daemon_wait_pump(&d)
		testing.expect_value(t, group_relay_text(&d.state, store_find_thread(&d.state, "p")), "") // not one by one
		sim_delta(&sim, "c-carbon", "Second review")
		sim_finish_child(&sim, "c-carbon")
		daemon_wait_pump(&d)
		got := group_relay_text(&d.state, store_find_thread(&d.state, "p"))
		testing.expect(t, strings.contains(got, "First review") != read && strings.contains(got, "Second review"), got)
	}
}

// Who is still working is known however long ago they were asked.
@(test)
test_group_open_however_old :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sim: Sim
	sim_init(&sim)
	defer store_state_destroy(&sim.s)
	sim_tag(&sim, "@Neon review", "c-neon")
	for _ in 0 ..< 6 {
		sim_main_send(&sim, "question")
		sim_delta(&sim, "p", "answer")
		sim_finish_main(&sim)
	}
	p := sim_thread(&sim, "p")
	pend: [dynamic]int
	defer delete(pend)
	got, _ := build_mention_context_prompt(p, "c-carbon", 0, "@Carbon fix what Neon finds", out_pending = &pend, s = &sim.s)
	testing.expect(t, strings.contains(got, "Diri session c-neon"), got)
	testing.expect_value(t, len(pend), 1) // and its reply is brought once it is there
	p.main_synced_msg_count = 0 // a chat from before this was counted
	got = group_main_context_prompt(p, "wait for it", s = &sim.s)
	testing.expect(t, strings.contains(got, "Diri session c-neon"), got)
}
