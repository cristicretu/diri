package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
g_push_test_mu: sync.Mutex // g_push and its folder are global

@(private = "file")
TOK_A :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
@(private = "file")
TOK_B :: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
@(private = "file")
TOK_C :: "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"

@(private = "file")
push_tok_n :: proc(n: int) -> string {
	return fmt.tprintf("%064x", n + 1)
}

@(private = "file")
push_scratch :: proc(name: string) -> string {
	dir := fmt.aprintf("%s/diri-push-%s-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid())
	os.remove_all(dir)
	_ = os.make_directory(dir)
	g_push_dir_override = dir
	push_reset()
	return dir
}

@(private = "file")
push_scratch_end :: proc(dir: string) {
	push_reset()
	g_push_dir_override = ""
	os.remove_all(dir)
	delete(dir)
}

@(private = "file")
push_call :: proc(method, target: string, body := "") -> Phone_Response {
	r: Phone_Request
	raw := fmt.tprintf("%s %s HTTP/1.1\r\nHost: 127.0.0.1:7380\r\nContent-Length: %d\r\n\r\n", method, target, len(body))
	_, _ = phone_parse_head(raw, &r)
	if len(body) > 0 do r.body = transmute([]u8)body
	c: Phone_Conn
	res: Phone_Response
	phone_route(&c, &r, &res)
	return res
}

@(private = "file")
saved_targets :: proc(dir: string) -> []Push_Target {
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/phone-push.json", dir), context.temp_allocator)
	if err != nil do return nil
	list: [dynamic]Push_Target
	defer {
		push_targets_clear(&list)
		delete(list)
	}
	push_targets_decode(&list, string(data))
	out := make([]Push_Target, len(list), context.temp_allocator)
	for t, i in list {
		out[i] = Push_Target{
			id       = strings.clone(t.id, context.temp_allocator),
			token    = strings.clone(t.token, context.temp_allocator),
			sandbox  = t.sandbox,
			name     = strings.clone(t.name, context.temp_allocator),
			added_at = t.added_at,
		}
	}
	return out
}

@(test)
test_push_router_registers_and_removes_a_phone :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_push_test_mu)
	dir := push_scratch("router")
	defer push_scratch_end(dir)

	upper := strings.to_upper(TOK_A, context.temp_allocator)
	body := fmt.tprintf(`{{"id":"phone_one_1","token":"%s","sandbox":true,"name":"Tudor's iPhone"}}`, upper)
	res := push_call("POST", "/api/push", body)
	testing.expect_value(t, res.status, 200)
	testing.expect(t, push_has_targets())
	saved := saved_targets(dir)
	testing.expect_value(t, len(saved), 1)
	if len(saved) == 1 {
		testing.expect_value(t, saved[0].id, "phone_one_1")
		testing.expect_value(t, saved[0].token, TOK_A) // normalized lowercase
		testing.expect_value(t, saved[0].sandbox, true)
	}

	// Owner-only 0600 permissions on phone-push.json on Unix.
	when ODIN_OS != .Windows {
		st, serr := os.stat(fmt.tprintf("%s/phone-push.json", dir), context.temp_allocator)
		testing.expect(t, serr == nil && st.mode == {.Read_User, .Write_User})
	}

	for bad in ([]string{
		fmt.tprintf(`{{"id":"x","token":"%s"}}`, TOK_A),
		`{"id":"phone_one_1","token":"short"}`,
		fmt.tprintf(`{{"id":"phone_one_1","token":"%s","sandbox":"yes"}}`, TOK_A),
		`not json`,
		fmt.tprintf(`{{"id":"bad id!!","token":"%s"}}`, TOK_A),
	}) {
		testing.expect_value(t, push_call("POST", "/api/push", bad).status, 400)
	}
	testing.expect_value(t, push_call("GET", "/api/push").status, 404)

	testing.expect_value(t, push_call("DELETE", "/api/push", `{"id":"phone_one_1"}`).status, 200)
	testing.expect(t, !push_has_targets())
	testing.expect_value(t, len(saved_targets(dir)), 0)
	testing.expect_value(t, push_call("DELETE", "/api/push", `{"id":"phone_one_1"}`).status, 200) // already gone is fine
	testing.expect_value(t, push_call("DELETE", "/api/push", `{}`).status, 400)

	// Health tells new phones the Mac can notify them.
	testing.expect(t, strings.contains(PHONE_FEATURES, `"push"`))
}

@(test)
test_push_targets_replace_dedup_cap_and_reload :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_push_test_mu)
	dir := push_scratch("targets")
	defer push_scratch_end(dir)

	list: [dynamic]Push_Target
	defer {
		push_targets_clear(&list)
		delete(list)
	}
	push_targets_add(&list, "phone_aaaa", TOK_A, false, "A", 1)
	push_targets_add(&list, "phone_aaaa", TOK_B, true, "A again", 2)
	testing.expect_value(t, len(list), 1)
	testing.expect_value(t, list[0].token, TOK_B)
	testing.expect_value(t, list[0].sandbox, true)

	// Re-enabling push on the same iPhone creates a new id with the same APNs token: replaces old entry.
	push_targets_add(&list, "phone_bbbb", TOK_B, false, "A re-enabled", 3)
	testing.expect_value(t, len(list), 1)
	testing.expect_value(t, list[0].id, "phone_bbbb")

	for i in 0 ..< PUSH_TARGETS_MAX + 2 do push_targets_add(&list, fmt.tprintf("phone_%04d", i), push_tok_n(i), false, "", i64(10 + i))
	testing.expect_value(t, len(list), PUSH_TARGETS_MAX)
	for tg in list do testing.expect(t, tg.id != "phone_bbbb" && tg.id != "phone_0000" && tg.id != "phone_0001") // oldest went first

	// A name never grows the file without bound, and a bad/legacy entry is skipped on load.
	push_targets_add(&list, "phone_long", TOK_C, false, strings.repeat("é", 200, context.temp_allocator), 99)
	for tg in list do if tg.id == "phone_long" do testing.expect(t, len(tg.name) <= 80)
	back: [dynamic]Push_Target
	defer {
		push_targets_clear(&back)
		delete(back)
	}
	push_targets_decode(&back, fmt.tprintf(`{{"v":2,"targets":[{{"id":"phone_good1","token":"%s","sandbox":false,"added_at":5}},{{"push_id":"legacy_row","secret":"old"}},{{"id":"no","token":"x"}},7]}}`, TOK_A))
	testing.expect_value(t, len(back), 1)

	// Registering through the gateway survives a restart (the next read comes from disk).
	testing.expect_value(t, push_call("POST", "/api/push", fmt.tprintf(`{{"id":"phone_disk1","token":"%s"}}`, TOK_A)).status, 200)
	push_reset()
	testing.expect(t, push_has_targets())
}

@(test)
test_push_410_prune_persists_without_resurrection_or_clobbering_fresh_token :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_push_test_mu)
	dir := push_scratch("prune")
	defer push_scratch_end(dir)

	testing.expect_value(t, push_call("POST", "/api/push", fmt.tprintf(`{{"id":"phone_dead1","token":"%s"}}`, TOK_A)).status, 200)
	testing.expect_value(t, push_call("POST", "/api/push", fmt.tprintf(`{{"id":"phone_live1","token":"%s"}}`, TOK_B)).status, 200)

	// 410 with a stale token does NOT remove a device that has already rotated to a newer token.
	testing.expect(t, !push_prune_target("phone_live1", TOK_C))
	testing.expect_value(t, push_target_count(), 2)

	// 410 matching (id, token) removes it on disk so reloading after restart never resurrects it.
	testing.expect(t, push_prune_target("phone_dead1", TOK_A))
	push_reset()
	saved := saved_targets(dir)
	testing.expect_value(t, len(saved), 1)
	if len(saved) == 1 do testing.expect_value(t, saved[0].id, "phone_live1")

	// App-side 410 queues a daemon prune op and drops the target in memory immediately.
	push_record_410("phone_live1", TOK_B)
	testing.expect(t, sync.atomic_load(&g_push.has_prunes))
	op_json := push_prune_op_json("phone_live1", TOK_B)
	v, err := json.parse(transmute([]u8)op_json, allocator = context.temp_allocator)
	testing.expect(t, err == .None)
	o := v.(json.Object)
	testing.expect_value(t, json_obj_str(o, "op", ""), "phone_push_prune")
	testing.expect_value(t, json_obj_str(o, "id", ""), "phone_live1")
	testing.expect_value(t, json_obj_str(o, "token", ""), TOK_B)
}

@(test)
test_push_sends_only_when_away_and_caps_bursts :: proc(t: ^testing.T) {
	targets := []Push_Target{
		{id = "phone_aaaa", token = TOK_A, sandbox = false},
		{id = "phone_bbbb", token = TOK_B, sandbox = true},
	}
	r: Push_Rate

	testing.expect(t, push_away(false, 0))
	testing.expect(t, push_away(true, PUSH_AWAY_IDLE_S))
	testing.expect(t, !push_away(true, 30))

	// At the Mac: nothing. Finished or failed: nothing. No phones: nothing.
	testing.expect_value(t, len(push_compose(targets, &r, false, 0, .EN, .Needs_Input, "t1", "Fix the build", "")), 0)
	testing.expect_value(t, len(push_compose(targets, &r, true, 0, .EN, .Finished, "t1", "Fix the build", "")), 0)
	testing.expect_value(t, len(push_compose(nil, &r, true, 0, .EN, .Needs_Input, "t1", "Fix the build", "")), 0)
	testing.expect_value(t, r.n, 0) // none of those used up the budget

	// Away: one request per phone.
	sends := push_compose(targets, &r, true, 1, .EN, .Needs_Input, "t1", "Fix the build", "req_1")
	testing.expect_value(t, len(sends), 2)
	testing.expect_value(t, sends[1].id, "phone_bbbb")
	testing.expect_value(t, sends[1].token, TOK_B)

	// Ten sessions at once: three, then one summary pointing at the first, then quiet.
	got: [Push_Verdict]int
	first_summary := ""
	for i in 0 ..< 9 {
		before := r
		s := push_compose(targets[:1], &r, true, 2, .EN, .Needs_Input, fmt.tprintf("t%d", i + 2), "x", "req")
		if len(s) == 0 {
			got[.Drop] += 1
			continue
		}
		if r.summarized && !before.summarized {
			got[.Summary] += 1
			first_summary = s[0].body
		} else do got[.Send] += 1
	}
	testing.expect_value(t, got[.Send], 2) // t1 already took one of the three
	testing.expect_value(t, got[.Summary], 1)
	testing.expect_value(t, got[.Drop], 6)
	v, _ := json.parse(transmute([]u8)first_summary, allocator = context.temp_allocator)
	o := v.(json.Object)
	testing.expect_value(t, json_obj_str(o, "session_id", ""), "t1")
	testing.expect_value(t, json_obj_str(o, "title", ""), "4 sessions need you")
	_, has_aid := o["approval_id"]
	testing.expect(t, !has_aid)

	// The window clears: sending again.
	testing.expect_value(t, len(push_compose(targets[:1], &r, true, 2 + PUSH_RATE_WINDOW_S, .EN, .Needs_Input, "t20", "x", "")), 1)
	testing.expect(t, !r.summarized)
}

@(test)
test_push_signer_body_says_only_what_the_banner_says :: proc(t: ^testing.T) {
	body := push_signer_body(TOK_A, true, "t1", `Deploy "chat"`, alert_body(.EN, .Needs_Input), "toolu_req_9")
	v, err := json.parse(transmute([]u8)body, allocator = context.temp_allocator)
	testing.expect(t, err == .None)
	o := v.(json.Object)
	testing.expect_value(t, json_obj_str(o, "token", ""), TOK_A)
	testing.expect_value(t, json_obj_bool(o, "sandbox", false), true)
	testing.expect_value(t, json_obj_str(o, "session_id", ""), "t1")
	testing.expect_value(t, json_obj_str(o, "title", ""), `Deploy "chat"`)
	testing.expect_value(t, json_obj_str(o, "body", ""), "Needs your input")
	testing.expect_value(t, json_obj_str(o, "approval_id", ""), "toolu_req_9")
	testing.expect_value(t, len(o), 6)

	no_aid := push_signer_body(TOK_A, false, "t1", "x", "y", "")
	testing.expect(t, !strings.contains(no_aid, "approval_id"))

	// Long titles are cut on a character boundary.
	long := push_signer_body(TOK_A, false, "t1", strings.repeat("日本", 100, context.temp_allocator), strings.repeat("b", 500, context.temp_allocator), "")
	lv, lerr := json.parse(transmute([]u8)long, allocator = context.temp_allocator)
	testing.expect(t, lerr == .None)
	lo := lv.(json.Object)
	testing.expect(t, len(json_obj_str(lo, "title", "")) <= PUSH_TITLE_MAX)
	testing.expect(t, len(json_obj_str(lo, "body", "")) <= PUSH_BODY_MAX)

	// The pending approval is read from the session's queue, never its command.
	st: Store_State
	append(&st.threads, Store_Thread{id = "t1"})
	append(&st.threads[0].tool_approvals, Tool_Approval{id = "toolu_req_9", tool = "Bash", detail = "rm -rf build"})
	defer {
		delete(st.threads[0].tool_approvals)
		delete(st.threads)
	}
	testing.expect_value(t, push_approval_id(&st, "t1"), "toolu_req_9")
	testing.expect_value(t, push_approval_id(&st, "t2"), "")
	fresh: Push_Rate
	sends := push_compose([]Push_Target{{id = "phone_aaaa", token = TOK_A}}, &fresh, true, 0, .EN, .Needs_Input, "t1", "Clean up", push_approval_id(&st, "t1"))
	testing.expect_value(t, len(sends), 1)
	testing.expect(t, !strings.contains(sends[0].body, "rm -rf"))
	testing.expect(t, !strings.contains(sends[0].body, "Bash"))
}

@(test)
test_push_approval_ref_names_one_request :: proc(t: ^testing.T) {
	th := Store_Thread{id = strings.clone("t1")}
	defer store_thread_destroy(&th)
	a := approval_next_seq()
	b := approval_next_seq()
	testing.expect(t, b > a && a >= now_unix_ms() - 60_000)
	append(&th.tool_approvals, Tool_Approval{id = strings.clone("codex-1"), seq = b})

	testing.expect_value(t, approval_ref(&th.tool_approvals[0]), fmt.tprintf("codex-1@%d", b))
	testing.expect_value(t, approval_find_ref(&th, "codex-1"), 0) // the Mac's own cards still answer by id
	testing.expect_value(t, approval_find_ref(&th, fmt.tprintf("codex-1@%d", b)), 0)
	// A notification for an earlier request that reused the id answers nothing.
	testing.expect_value(t, approval_find_ref(&th, fmt.tprintf("codex-1@%d", a)), -1)
	for bad in ([]string{"codex-1@", "codex-1@1x", "@5", "codex-2@5", "codex-1@99999999999999999999999"}) do testing.expect_value(t, approval_find_ref(&th, bad), -1)

	// The number survives both JSON helpers and state_store's fast snapshot parser.
	sb := strings.builder_make(context.temp_allocator)
	approvals_write_thread_json(&sb, &th, true)
	v, err := json.parse(transmute([]u8)fmt.tprintf("{{%s}}", strings.to_string(sb)[1:]), allocator = context.temp_allocator)
	testing.expect(t, err == .None)
	back := Store_Thread{id = strings.clone("t1")}
	defer store_thread_destroy(&back)
	approvals_parse_thread_json(v.(json.Object), &back)
	testing.expect_value(t, len(back.tool_approvals), 1)
	if len(back.tool_approvals) == 1 do testing.expect_value(t, back.tool_approvals[0].seq, b)

	// Fast snapshot parser round-trip (state_store.odin).
	snap_st: Store_State
	defer store_state_destroy(&snap_st)
	snap_json := fmt.tprintf(`{{"version":2,"groups":[],"threads":[{{"id":"t1","title":"T"%s}}]}}`, strings.to_string(sb))
	snap_ok := store_state_parse_json(transmute([]u8)snap_json, &snap_st)
	testing.expect(t, snap_ok)
	testing.expect_value(t, len(snap_st.threads), 1)
	if len(snap_st.threads) == 1 && len(snap_st.threads[0].tool_approvals) == 1 {
		testing.expect_value(t, snap_st.threads[0].tool_approvals[0].seq, b)
		testing.expect_value(t, push_approval_id(&snap_st, "t1"), fmt.tprintf("codex-1@%d", b))
	}
}

@(test)
test_push_label_never_carries_a_title :: proc(t: ^testing.T) {
	prompt := "deploy the billing fix to prod, the key is in ~/notes/stripe.txt"
	st: Store_State
	defer {
		for &th in st.threads do store_thread_destroy(&th)
		delete(st.threads)
		delete(st.groups)
	}
	append(&st.groups, Store_Group{name = "unriddle", path = "/Users/x/Repos/unriddle/"})
	// Runs in a private subdirectory of the project: the project folder goes out, not the cwd.
	append(&st.threads, Store_Thread{id = strings.clone("t-chat"), group_idx = 0, title = strings.clone(clean_provisional_title(prompt)), cwd = strings.clone("/Users/x/Repos/unriddle/secret-customer-acme"), last_provider = .Codex})
	append(&st.threads, Store_Thread{id = strings.clone("t-tag"), group_idx = -1, title = strings.clone("Codex · inspect private-file"), cwd = strings.clone(""), last_provider = nil})
	append(&st.threads, Store_Thread{id = strings.clone("t-loose"), group_idx = -1, title = strings.clone("x"), cwd = strings.clone("/Users/x/private-dir"), last_provider = .Codex})

	a := new(Agent_Thread)
	defer free(a)
	set_id :: proc(a: ^Agent_Thread, id: string) {
		a.id_len = copy(a.id_buf[:], id)
	}
	a.data = Chat_Data{}
	set_id(a, "t-chat")
	testing.expect_value(t, push_session_label(&st, a), "Codex · unriddle")
	set_id(a, "t-tag") // a tagged child: its title is the tag text
	testing.expect_value(t, push_session_label(&st, a), "Claude Code")
	set_id(a, "t-loose") // outside any project: no folder at all
	testing.expect_value(t, push_session_label(&st, a), "Codex")
	set_id(a, "t-missing")
	testing.expect_value(t, push_session_label(&st, a), "Diri")

	// A terminal's title is whatever the program set: only the agent and its folder go out.
	td := Terminal_Data{agent = .Claude}
	td.cwd_len = copy(td.cwd_buf[:], "/Users/x/private-dir")
	a.data = td
	a.title_len = copy(a.title_buf[:], prompt)
	a.project_path_len = copy(a.project_path_buf[:], "/Users/x/Repos/site")
	testing.expect_value(t, push_session_label(&st, a), "Claude Code · site")
	td.agent = .Shell
	a.data = td
	a.project_path_len = 0
	testing.expect_value(t, push_session_label(&st, a), "Terminal")

	for i in 0 ..< 2 {
		set_id(a, i == 0 ? "t-chat" : "t-tag")
		a.data = Chat_Data{}
		body := push_signer_body(TOK_A, false, "t-chat", push_session_label(&st, a), "Needs your input", "")
		testing.expect(t, !strings.contains(body, "billing") && !strings.contains(body, "private-file"))
	}
}

@(test)
test_push_registry_follows_the_file :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_push_test_mu)
	dir := push_scratch("follow")
	defer push_scratch_end(dir)
	path := fmt.tprintf("%s/phone-push.json", dir)

	testing.expect(t, !push_has_targets())
	// The daemon (another process) registers a phone: the app sees it without a restart.
	one := []Push_Target{{id = "phone_other1", token = TOK_A, name = "A"}}
	_ = os.write_entire_file(path, transmute([]u8)push_targets_encode(one))
	testing.expect(t, push_has_targets())
	two := []Push_Target{one[0], {id = "phone_other2", token = TOK_B, name = "Bee"}}
	_ = os.write_entire_file(path, transmute([]u8)push_targets_encode(two))
	testing.expect_value(t, push_target_count(), 2)
	// ...and unregisters it.
	_ = os.remove(path)
	testing.expect(t, !push_has_targets())
}

@(test)
test_push_forget_all_and_failed_writes :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_push_test_mu)
	dir := push_scratch("forget")
	defer push_scratch_end(dir)
	defer g_push_test_fail_write = false

	testing.expect_value(t, push_call("POST", "/api/push", fmt.tprintf(`{{"id":"phone_keep1","token":"%s"}}`, TOK_A)).status, 200)
	// A write that fails changes nothing: the phone stays registered in memory and on disk.
	g_push_test_fail_write = true
	testing.expect_value(t, push_call("DELETE", "/api/push", `{"id":"phone_keep1"}`).status, 500)
	testing.expect_value(t, push_call("POST", "/api/push", fmt.tprintf(`{{"id":"phone_new01","token":"%s"}}`, TOK_B)).status, 500)
	g_push_test_fail_write = false
	saved := saved_targets(dir)
	testing.expect_value(t, len(saved), 1)
	{
		sync.mutex_guard(&g_push.mu)
		testing.expect_value(t, len(g_push.targets), 1)
		if len(g_push.targets) == 1 do testing.expect_value(t, g_push.targets[0].id, "phone_keep1")
	}
	// The retry does the work.
	testing.expect_value(t, push_call("DELETE", "/api/push", `{"id":"phone_keep1"}`).status, 200)
	testing.expect(t, !push_has_targets())

	// A real atomic write failure: blocking phone-push.json with a non-empty directory fails on
	// every OS (EISDIR from rename on Unix, ERROR_ACCESS_DENIED from MoveFileExW on Windows).
	path := fmt.tprintf("%s/phone-push.json", dir)
	_ = os.remove(path)
	_ = os.make_directory_all(fmt.tprintf("%s/blocker", path))
	testing.expect_value(t, push_call("POST", "/api/push", fmt.tprintf(`{{"id":"phone_block","token":"%s"}}`, TOK_B)).status, 500)
	testing.expect(t, !push_has_targets())
	os.remove_all(path)

	// Phone access off, a new code or a removed phone: everyone is forgotten.
	testing.expect_value(t, push_call("POST", "/api/push", fmt.tprintf(`{{"id":"phone_gone1","token":"%s"}}`, TOK_A)).status, 200)
	push_forget_all()
	testing.expect(t, !push_has_targets())
	testing.expect(t, !os.exists(path))

	// Revoked between admitting the request and saving: nothing is saved.
	g_push_test_admitted = false
	testing.expect_value(t, push_call("POST", "/api/push", fmt.tprintf(`{{"id":"phone_late1","token":"%s"}}`, TOK_A)).status, 401)
	g_push_test_admitted = true
	testing.expect(t, !push_has_targets())
	testing.expect(t, !os.exists(path))
}

@(test)
test_push_follows_the_phone_access_switch :: proc(t: ^testing.T) {
	dir := fmt.aprintf("%s/diri-push-switch-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid())
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	os.remove_all(dir)
	_ = os.make_directory(dir)
	state := fmt.tprintf("%s/state.json", dir)
	testing.expect(t, push_access_on(state)) // never changed: the registry decides
	_ = os.write_entire_file(fmt.tprintf("%s/phone.json", dir), transmute([]u8)string(`{"version":1,"enabled":false,"tailnet_identity":false}`))
	testing.expect(t, !push_access_on(state))
	_ = os.write_entire_file(fmt.tprintf("%s/phone.json", dir), transmute([]u8)string(`{"version":1,"enabled":true}`))
	testing.expect(t, push_access_on(state))
	_ = os.write_entire_file(fmt.tprintf("%s/phone.json", dir), transmute([]u8)string(`not json`))
	testing.expect(t, !push_access_on(state))
}

@(test)
test_push_endpoint_url_default_and_override :: proc(t: ^testing.T) {
	old := os.get_env("DIRI_PUSH_URL", context.temp_allocator)
	defer {
		if len(old) > 0 do _ = os.set_env("DIRI_PUSH_URL", old)
		else do _ = os.unset_env("DIRI_PUSH_URL")
	}
	_ = os.unset_env("DIRI_PUSH_URL")
	testing.expect_value(t, push_endpoint_url(), "https://push.diri.sh/v1/send")
	_ = os.set_env("DIRI_PUSH_URL", "https://my-push.example.workers.dev/")
	testing.expect_value(t, push_endpoint_url(), "https://my-push.example.workers.dev/v1/send")
}
