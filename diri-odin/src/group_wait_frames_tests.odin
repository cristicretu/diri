package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// A chat whose agent waits for one tagged in it (group_wait.odin), through the real app_frame.
// DIRI_SIDEBAR_PNG=<dir> also writes the frames.

@(private = "file")
Wf :: struct {
	waits:  bool, // the chat's agent waits for @Astra
	kid:    string, // more of @Astra's session, as JSON
	second: bool, // @Haiku was tagged too, and waits for @Astra
}

@(private = "file")
wf_push :: proc(peer: i32, home: string, wf: Wf) {
	now := diri_now_unix()
	block :: proc(b: ^strings.Builder, id, model, text: string, pending: bool, at: i64) {
		fmt.sbprintf(b, `,{{"started_at":%d,"model_id":"%s","text":"%s","mention":{{"is_cross_agent":true,"sender_model_id":"%s","reply_to_sender":"You","reply_to_preview":"review it","child_thread_id":"%s","parent_thread_id":"t-100-1","pending":%v}}}}`, at, model, text, model, id, pending)
	}
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	fmt.sbprintf(&b, `{{"ev":"state","state":{{"groups":[{{"name":"Fennel","path":"%s/fennel"}}],"threads":[`, home)
	fmt.sbprintf(&b, `{{"id":"t-100-1","group_idx":0,"title":"Redesign Fennel","cwd":"%s/fennel","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d%s,"messages":[`, home, now, wf.waits ? `,"waits_on":"t-100-2"` : "")
	fmt.sbprintf(&b, `{{"from_user":true,"text":"Move the timer into the recipe."}},{{"started_at":%d,"worked_secs":70,"model_id":"claude-opus-5-5","text":"The timer now starts from the step it belongs to, and keeps running when you leave the recipe."}}`, now - 400)
	fmt.sbprintf(&b, `,{{"from_user":true,"model_id":"gpt-6.2-astra","text":"@Astra review it","mention":{{"is_cross_agent":true,"sender_model_id":"user","target_model_id":"gpt-6.2-astra","reply_to_sender":"You","child_thread_id":"t-100-2","parent_thread_id":"t-100-1"}}}}`)
	block(&b, "t-100-2", "gpt-6.2-astra", "", true, now - 130)
	if wf.second do block(&b, "t-100-3", "claude-haiku-4-5", "I'll check the wording once Astra's review is in.", false, now - 120)
	fmt.sbprintf(&b, `,{{"from_user":true,"text":"then wait for the response and fix it"}},{{"started_at":%d,"worked_secs":4,"model_id":"claude-opus-5-5","text":"I'll fix what Astra finds as soon as the review is in."}}]}}`, now - 100)
	fmt.sbprintf(&b, `,{{"id":"t-100-2","parent_id":"t-100-1","tagged_turn":true,"group_idx":0,"title":"@Astra · review it","cwd":"%s/fennel","model_id":"gpt-6.2-astra","updated_at":%d%s,"messages":[{{"from_user":true,"text":"@Astra review it"}},{{"started_at":%d,"model_id":"gpt-6.2-astra","text":"","steps":["Read src/Timer.swift"]}}]}}`, home, now, len(wf.kid) > 0 ? wf.kid : `,"running":true`, now - 130)
	if wf.second do fmt.sbprintf(&b, `,{{"id":"t-100-3","parent_id":"t-100-1","tagged_turn":true,"waits_on":"t-100-2","group_idx":0,"title":"@Haiku · check the wording","cwd":"%s/fennel","model_id":"claude-haiku-4-5","updated_at":%d,"messages":[{{"from_user":true,"text":"@Haiku check the wording"}},{{"started_at":%d,"model_id":"claude-haiku-4-5","text":"I'll check the wording once Astra's review is in."}}]}}`, home, now, now - 120)
	strings.write_string(&b, "]}}\n")
	s := strings.to_string(b)
	for len(s) > 0 {
		n := min(len(s), 2048)
		if diri_fd_write_all(peer, raw_data(s), i32(n)) != 0 do return
		s = s[n:]
		if len(s) > 0 do sc_frame()
	}
	sc_settle(8)
}

@(test)
test_group_wait_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/group-wait-%d", #directory, os.get_pid())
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
	line :: proc(id: string) -> string {
		return fam_text(fam_waiting(&g_app, app_store_thread_for_agent(&g_app, find_agent_idx_by_id(&g_app, id)), nil))
	}

	wf_push(peer, home, {})
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-100-1"))
	sc_settle(20)
	testing.expect_value(t, line("t-100-1"), "") // it types in the chat, and nobody waits for it
	sc_shot("wait-00-nobody")

	wf_push(peer, home, {waits = true})
	sc_settle(20)
	l := line("t-100-1")
	testing.expect(t, strings.has_prefix(l, "Waiting for ") && strings.contains(l, "review it"), l)
	testing.expect(t, g_fam.line_r.w > 0, "drawn over the message box")
	sc_shot("wait-01-waiting")

	wf_push(peer, home, {waits = true, second = true})
	sc_settle(20)
	l = line("t-100-3")
	testing.expect(t, strings.has_prefix(l, "Waiting for ") && strings.contains(l, "review it"), l)
	testing.expect(t, strings.contains(line("t-100-1"), "check the wording"), line("t-100-1"))
	testing.expect(t, limit_agent_quiet(&g_app, find_agent_idx_by_id(&g_app, "t-100-3")), "it isn't finished")
	testing.expect(t, g_app.agents[find_agent_idx_by_id(&g_app, "t-100-3")].unread == .No, "and not marked as such")
	sc_shot("wait-02-two")

	wf_push(peer, home, {waits = true, kid = fmt.tprintf(`,"limit_at":%d,"limit_known":true`, diri_now_unix() + 7200)})
	sc_settle(20)
	ch := &g_app.client.state.threads[store_find_thread(&g_app.client.state, "t-100-2")]
	testing.expect(t, strings.has_prefix(group_block_note(&g_app, ch), "Usage limit"), group_block_note(&g_app, ch))
	testing.expect(t, strings.has_prefix(line("t-100-1"), "Waiting for "), line("t-100-1"))
	sc_shot("wait-03-paused")

	wf_push(peer, home, {waits = true, kid = `,"running":true,"tool_approvals":[{"id":"ap-1","tool":"Bash","title":"Run a command","detail":"swift test","rule_label":""}]`})
	sc_settle(20)
	ch = &g_app.client.state.threads[store_find_thread(&g_app.client.state, "t-100-2")]
	testing.expect_value(t, group_block_note(&g_app, ch), tr(.EN, .Activity_Needs_Input))
	sc_shot("wait-04-asks")
}
