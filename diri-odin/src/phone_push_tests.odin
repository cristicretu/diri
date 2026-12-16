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
saved_ids :: proc(dir: string) -> []string {
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/phone-push.json", dir), context.temp_allocator)
	if err != nil do return nil
	list: [dynamic]Push_Target
	defer {
		push_targets_clear(&list)
		delete(list)
	}
	push_targets_decode(&list, string(data))
	out := make([]string, len(list), context.temp_allocator)
	for t, i in list do out[i] = strings.clone(t.push_id, context.temp_allocator)
	return out
}

@(test)
test_push_router_registers_and_removes_a_phone :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_push_test_mu)
	dir := push_scratch("router")
	defer push_scratch_end(dir)

	res := push_call("POST", "/api/push", `{"push_id":"phone_one_1","secret":"0123456789abcdef0123","name":"Tudor's iPhone"}`)
	testing.expect_value(t, res.status, 200)
	testing.expect(t, push_has_targets())
	ids := saved_ids(dir)
	testing.expect_value(t, len(ids), 1)
	if len(ids) == 1 do testing.expect_value(t, ids[0], "phone_one_1")


	for bad in ([]string{`{"push_id":"x","secret":"0123456789abcdef0123"}`, `{"push_id":"phone_one_1","secret":"short"}`, `not json`, `{"push_id":"bad id!!","secret":"0123456789abcdef0123"}`}) {
		testing.expect_value(t, push_call("POST", "/api/push", bad).status, 400)
	}
	testing.expect_value(t, push_call("GET", "/api/push").status, 404)

	testing.expect_value(t, push_call("DELETE", "/api/push", `{"push_id":"phone_one_1"}`).status, 200)
	testing.expect(t, !push_has_targets())
	testing.expect_value(t, len(saved_ids(dir)), 0)
	testing.expect_value(t, push_call("DELETE", "/api/push", `{"push_id":"phone_one_1"}`).status, 200) // already gone is fine
	testing.expect_value(t, push_call("DELETE", "/api/push", `{}`).status, 400)

	// Health tells new phones the Mac can notify them.
	testing.expect(t, strings.contains(PHONE_FEATURES, `"push"`))
}

@(test)
test_push_targets_replace_cap_and_reload :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_push_test_mu)
	dir := push_scratch("targets")
	defer push_scratch_end(dir)

	list: [dynamic]Push_Target
	defer {
		push_targets_clear(&list)
		delete(list)
	}
	push_targets_add(&list, "phone_aaaa", "secret-one-0123456", "A", 1)
	push_targets_add(&list, "phone_aaaa", "secret-two-0123456", "A again", 2)
	testing.expect_value(t, len(list), 1)
	testing.expect_value(t, list[0].secret, "secret-two-0123456")
	for i in 0 ..< PUSH_TARGETS_MAX + 2 do push_targets_add(&list, fmt.tprintf("phone_%04d", i), "secret-many-012345", "", i64(10 + i))
	testing.expect_value(t, len(list), PUSH_TARGETS_MAX)
	for tg in list do testing.expect(t, tg.push_id != "phone_aaaa" && tg.push_id != "phone_0000" && tg.push_id != "phone_0001") // oldest went first

	// A name never grows the file without bound, and a bad entry is skipped on load.
	push_targets_add(&list, "phone_long", "secret-long-012345", strings.repeat("é", 200, context.temp_allocator), 99)
	for tg in list do if tg.push_id == "phone_long" do testing.expect(t, len(tg.name) <= 80)
	back: [dynamic]Push_Target
	defer {
		push_targets_clear(&back)
		delete(back)
	}
	push_targets_decode(&back, `{"v":1,"targets":[{"push_id":"phone_good1","secret":"0123456789abcdef0","added_at":5},{"push_id":"no","secret":"x"},7]}`)
	testing.expect_value(t, len(back), 1)

	// Registering through the gateway survives a restart (the next read comes from disk).
	testing.expect_value(t, push_call("POST", "/api/push", `{"push_id":"phone_disk1","secret":"0123456789abcdef0123"}`).status, 200)
	push_reset()
	testing.expect(t, push_has_targets())
}

@(test)
test_push_sends_only_when_away_and_caps_bursts :: proc(t: ^testing.T) {
	targets := []Push_Target{{push_id = "phone_aaaa", secret = "s1-0123456789abcd"}, {push_id = "phone_bbbb", secret = "s2-0123456789abcd"}}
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
	testing.expect_value(t, sends[1].push_id, "phone_bbbb")
	testing.expect_value(t, sends[1].secret, "s2-0123456789abcd")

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
test_push_relay_body_says_only_what_the_banner_says :: proc(t: ^testing.T) {
	body := push_relay_body("phone_aaaa", "t1", `Deploy "chat"`, alert_body(.EN, .Needs_Input), .Needs_Input, "toolu_req_9")
	v, err := json.parse(transmute([]u8)body, allocator = context.temp_allocator)
	testing.expect(t, err == .None)
	o := v.(json.Object)
	testing.expect_value(t, json_obj_str(o, "push_id", ""), "phone_aaaa")
	testing.expect_value(t, json_obj_str(o, "session_id", ""), "t1")
	testing.expect_value(t, json_obj_str(o, "title", ""), `Deploy "chat"`)
	testing.expect_value(t, json_obj_str(o, "body", ""), "Needs your input")
	testing.expect_value(t, json_obj_str(o, "kind", ""), "needs_input")
	testing.expect_value(t, json_obj_str(o, "approval_id", ""), "toolu_req_9")
	testing.expect_value(t, len(o), 6)

	no_aid := push_relay_body("phone_aaaa", "t1", "x", "y", .Needs_Input, "")
	testing.expect(t, !strings.contains(no_aid, "approval_id"))

	// Long titles are cut on a character boundary.
	long := push_relay_body("phone_aaaa", "t1", strings.repeat("日本", 100, context.temp_allocator), strings.repeat("b", 500, context.temp_allocator), .Needs_Input, "")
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
	sends := push_compose([]Push_Target{{push_id = "phone_aaaa", secret = "s"}}, &fresh, true, 0, .EN, .Needs_Input, "t1", "Clean up", push_approval_id(&st, "t1"))
	testing.expect_value(t, len(sends), 1)
	testing.expect(t, !strings.contains(sends[0].body, "rm -rf"))
	testing.expect(t, !strings.contains(sends[0].body, "Bash"))
}
