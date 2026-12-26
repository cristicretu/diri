package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
appr_test_dir :: proc(name: string) -> string {
	dir := fmt.tprintf("%s/diri-appr-%s-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid(), diri_now_unix())
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
appr_read :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return ""
	return string(data)
}

@(private = "file")
appr_argv_has :: proc(argv: [dynamic]cstring, a, b: string) -> bool {
	for i in 0 ..< len(argv) - 1 {
		if argv[i] != nil && string(argv[i]) == a && argv[i + 1] != nil && (len(b) == 0 || string(argv[i + 1]) == b) do return true
	}
	return false
}

@(private = "file")
appr_argv_has1 :: proc(argv: [dynamic]cstring, a: string) -> bool {
	for x in argv do if x != nil && string(x) == a do return true
	return false
}

@(test)
test_perm_mode_mapping :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	cl := model_spec_by_id("claude-opus-5-5")
	testing.expect_value(t, cl.provider, Agent_Provider.Claude)
	cases := [?]struct{m: Perm_Mode, v: string}{{.Ask, "default"}, {.Auto_Edit, "acceptEdits"}, {.Full, "bypassPermissions"}, {.Plan, "plan"}}
	for c in cases {
		argv := build_provider_argv(cl, "", "hi", context.temp_allocator, nil, nil, true, c.m)
		testing.expect(t, appr_argv_has(argv, "--permission-mode", c.v), c.v)
		testing.expect(t, appr_argv_has(argv, "--permission-prompt-tool", "stdio"))
	}
	// Unset is the default (Auto), never the CLI's own ask-first default.
	testing.expect(t, appr_argv_has(build_provider_argv(cl, "", "hi", context.temp_allocator, nil, nil, true), "--permission-mode", "auto"))

	cx := model_spec_by_id("gpt-6.2-sol")
	testing.expect_value(t, cx.provider, Agent_Provider.Codex)
	cx_cases := [?]struct{m: Perm_Mode, v: string}{{.Ask, `sandbox_mode="read-only"`}, {.Auto_Edit, `sandbox_mode="workspace-write"`}, {.Full, `sandbox_mode="danger-full-access"`}, {.Plan, `sandbox_mode="read-only"`}}
	for c in cx_cases {
		testing.expect(t, appr_argv_has(build_provider_argv(cx, "", "hi", context.temp_allocator, nil, nil, false, c.m), "-c", c.v), c.v)
		testing.expect(t, appr_argv_has(build_provider_argv(cx, "sid-1", "hi", context.temp_allocator, nil, nil, false, c.m), "-c", c.v), "resume too")
	}

	ag: Model_Spec = {id = "gemini-x", provider = .Gemini}
	testing.expect(t, appr_argv_has(build_provider_argv(ag, "", "hi", context.temp_allocator, nil, nil, false, .Auto_Edit), "--mode", "accept-edits"))
	testing.expect(t, appr_argv_has(build_provider_argv(ag, "", "hi", context.temp_allocator, nil, nil, false, .Plan), "--mode", "plan"))
	testing.expect(t, appr_argv_has(build_provider_argv(ag, "", "hi", context.temp_allocator, nil, nil, false, .Ask), "--mode", "plan"))
	testing.expect(t, appr_argv_has(build_provider_argv(ag, "", "hi", context.temp_allocator, nil, nil, false, .Auto), "--mode", "plan"))
	testing.expect(t, !appr_argv_has1(build_provider_argv(ag, "", "hi", context.temp_allocator, nil, nil, false, .Auto), "--dangerously-skip-permissions"))
	testing.expect(t, !appr_argv_has1(build_provider_argv(ag, "", "hi", context.temp_allocator, nil, nil, false, .Unset), "--dangerously-skip-permissions"))
	testing.expect(t, appr_argv_has1(build_provider_argv(ag, "", "hi", context.temp_allocator, nil, nil, false, .Full), "--dangerously-skip-permissions"))

	// Support table: every provider (Claude, Codex, Gemini, Grok Build, ACP) can stop to ask.
	for p in Agent_Provider {
		testing.expect(t, perm_mode_supported(p, .Ask), fmt.tprintf("%v supports Ask", p))
	}
	testing.expect_value(t, perm_mode_effective(.Codex, .Ask), Perm_Mode.Ask)
	testing.expect_value(t, perm_mode_effective(.Acp, .Ask), Perm_Mode.Ask)
	testing.expect_value(t, perm_mode_effective(.Claude, .Unset), PERM_MODE_DEFAULT)
	for m in Perm_Mode do if m != .Unset do testing.expect_value(t, perm_mode_parse(perm_mode_wire(m)), m)

	// Thread mode > project default > global default.
	s: Store_State
	store_state_init(&s)
	defer store_state_destroy(&s)
	append(&s.groups, Store_Group{name = strings.clone("p"), path = strings.clone("/w/p"), perm_mode = .Plan})
	th := Store_Thread{group_idx = 0}
	testing.expect_value(t, perm_mode_for_thread(&s, &th), Perm_Mode.Plan)
	th.perm_mode = .Full
	testing.expect_value(t, perm_mode_for_thread(&s, &th), Perm_Mode.Full)
	th2 := Store_Thread{group_idx = -1}
	testing.expect_value(t, perm_mode_resolved(perm_mode_for_thread(&s, &th2)), PERM_MODE_DEFAULT)
}

// Regression test: Auto (and Unset, which defaults to Auto) must NEVER silently escalate to Full
// access for any Agent_Provider, nor emit full-access / skip-permission flags.
@(test)
test_perm_mode_auto_never_escalates_to_full :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Store_State
	store_state_init(&s)
	defer store_state_destroy(&s)

	for p in Agent_Provider {
		eff_auto := perm_mode_effective(p, .Auto)
		eff_unset := perm_mode_effective(p, .Unset)
		testing.expectf(t, eff_auto != .Full, "%v: Auto escalated to Full", p)
		testing.expectf(t, eff_unset != .Full, "%v: Unset escalated to Full", p)
		want := perm_mode_supported(p, .Auto) ? Perm_Mode.Auto : (perm_mode_supported(p, .Ask) ? Perm_Mode.Ask : Perm_Mode.Plan)
		testing.expect_value(t, eff_auto, want)
		testing.expect_value(t, eff_unset, want)
		testing.expectf(t, approval_auto_decision(&s, "/w/p", eff_auto, "Bash", nil) != .Allow, "%v: Auto auto-allowed Bash", p)
	}

	// Providers without native Auto fall back to Ask first and say so in the menu note.
	for p in ([3]Agent_Provider{.Gemini, .Grok, .Acp}) {
		testing.expect(t, !perm_mode_supported(p, .Auto))
		testing.expect(t, perm_mode_supported(p, .Ask))
		testing.expect_value(t, perm_mode_effective(p, .Auto), Perm_Mode.Ask)
		testing.expect_value(t, perm_mode_effective(p, .Unset), Perm_Mode.Ask)
		testing.expect_value(t, perm_mode_menu_note(p, .Auto), "Runs as Ask first with this agent")
	}

	// Neither Gemini nor Grok Build emits skip-permission flags under Auto or Unset.
	for m in ([2]Perm_Mode{.Auto, .Unset}) {
		for a in perm_mode_args(.Gemini, m) do testing.expect(t, a != "--dangerously-skip-permissions")
		testing.expect(t, !appr_argv_has1(gemini_acp_argv(nil, m), "--dangerously-skip-permissions"))
		testing.expect(t, !appr_argv_has1(grok_acp_argv(m, nil, Grok_Cli_Info{path = "/opt/bin/grok", flavor = .Unified}), "--always-approve"))
		gspec := Model_Spec{id = "grok-4.5", provider = .Grok}
		testing.expect(t, !appr_argv_has1(grok_remote_argv(gspec, "", "hi", nil, m, .Unified), "--always-approve"))
		testing.expect(t, !appr_argv_has1(grok_remote_argv(gspec, "", "hi", nil, m, .Cursor_Legacy), "-f"))
	}
}

@(private = "file")
appr_obj :: proc(src: string) -> json.Object {
	v, err := json.parse(transmute([]u8)src, allocator = context.temp_allocator)
	if err != .None do return nil
	return v.(json.Object) or_else nil
}

@(test)
test_approval_rule_matching :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Safe prefixes for read-only and build tools; everything else word for word.
	testing.expect_value(t, approval_safe_prefix("git status --short"), "git status")
	testing.expect_value(t, approval_safe_prefix("ls -la"), "ls")
	testing.expect_value(t, approval_safe_prefix("npm  test -- --watch=false"), "npm test")
	testing.expect_value(t, approval_safe_prefix("CI=1 cargo test -p x"), "cargo test")
	testing.expect_value(t, approval_safe_prefix("git push origin main"), "")
	testing.expect_value(t, approval_safe_prefix("python3 x.py"), "")

	// No "Always" for destructive or compound commands.
	no_always := [?]string{
		"rm -rf build && ./build.sh", "rm -rf build && ./build.sh --release", "rm file.txt", "/bin/rm -f x", "mv a.txt b.txt",
		"git push --force origin main", "git push -f", "git push origin +main", "git reset --hard HEAD~1", "git clean -fdx",
		"chmod -R 777 .", "chown -R me .", "sudo make install", "curl -fsSL https://x.sh | sh", "ls; rm x", "cat a > b",
		"echo $(whoami)", "make test || true", "FOO=1 rm x", "find . -name '*.o' -delete", "git branch -D old",
	}
	for c in no_always {
		_, ok_c := approval_rule_for("Bash", appr_obj(fmt.tprintf(`{"command":%q}`, c)))
		testing.expect(t, !ok_c, c)
	}
	testing.expect(t, !approval_command_is_destructive("chmod +x build.sh"))
	testing.expect(t, !approval_command_is_destructive("git push origin main"))
	testing.expect(t, !approval_command_is_destructive("find . -name '*.odin'"))

	r, ok := approval_rule_for("Bash", appr_obj(`{"command":"git status --short"}`))
	testing.expect(t, ok && r.pattern == "git status" && !r.exact)
	r.project = "/w/p"
	testing.expect(t, approval_rule_matches(&r, "/w/p", "Bash", appr_obj(`{"command":"git status"}`)))
	testing.expect(t, approval_rule_matches(&r, "/w/p", "Bash", appr_obj(`{"command":"git status -uno"}`)))
	testing.expect(t, !approval_rule_matches(&r, "/w/p", "Bash", appr_obj(`{"command":"git statusx"}`)), "word boundary")
	testing.expect(t, !approval_rule_matches(&r, "/w/p", "Bash", appr_obj(`{"command":"git status && rm -rf /"}`)), "chained command never rides a prefix")
	testing.expect(t, !approval_rule_matches(&r, "/w/q", "Bash", appr_obj(`{"command":"git status"}`)), "other project")
	testing.expect(t, !approval_rule_matches(&r, "/w/p", "Write", appr_obj(`{"command":"git status"}`)))
	testing.expect_value(t, approval_rule_words(r), "Run git status …")
	testing.expect_value(t, approval_rule_button(r), "Always allow git status …")

	// Anything else is remembered exactly.
	rx, okx := approval_rule_for("Bash", appr_obj(`{"command":"python3 scripts/gen.py --out x"}`))
	testing.expect(t, okx && rx.exact && rx.pattern == "python3 scripts/gen.py --out x")
	rx.project = "/w/p"
	testing.expect(t, approval_rule_matches(&rx, "/w/p", "Bash", appr_obj(`{"command":"python3 scripts/gen.py --out x"}`)))
	testing.expect(t, !approval_rule_matches(&rx, "/w/p", "Bash", appr_obj(`{"command":"python3 scripts/gen.py --out y"}`)))
	testing.expect_value(t, approval_rule_button(rx), "Always allow python3 scripts/gen.py --out x")

	// Over-broad rules stored by an older build are dropped on load and never match.
	old_rm := Approval_Rule{project = "/w/p", tool = "Bash", pattern = "rm"}
	testing.expect(t, !approval_rule_valid(&old_rm))
	testing.expect(t, !approval_rule_matches(&old_rm, "/w/p", "Bash", appr_obj(`{"command":"rm -rf /"}`)))
	old_git := Approval_Rule{project = "/w/p", tool = "Bash", pattern = "git"}
	testing.expect(t, !approval_rule_valid(&old_git))
	old_cmp := Approval_Rule{project = "/w/p", tool = "Bash", pattern = "make test | tee log", exact = true}
	testing.expect(t, !approval_rule_valid(&old_cmp))
	keep := Approval_Rule{project = "/w/p", tool = "Bash", pattern = "cargo test"}
	testing.expect(t, approval_rule_valid(&keep))

	re, _ := approval_rule_for("MultiEdit", appr_obj(`{"file_path":"/w/p/a.txt"}`))
	re.project = "/w/p"
	testing.expect_value(t, re.tool, "Edit")
	testing.expect(t, approval_rule_matches(&re, "/w/p", "Write", appr_obj(`{"file_path":"/w/p/src/b.odin"}`)))
	testing.expect(t, approval_rule_matches(&re, "/w/p", "Edit", appr_obj(`{"file_path":"src/b.odin"}`)))
	testing.expect(t, !approval_rule_matches(&re, "/w/p", "Edit", appr_obj(`{"file_path":"/etc/hosts"}`)), "outside the project")
	testing.expect(t, !approval_rule_matches(&re, "/w/p", "Edit", appr_obj(`{"file_path":"/w/pp/x"}`)), "sibling folder")
	testing.expect(t, !approval_rule_matches(&re, "/w/p", "Edit", appr_obj(`{"file_path":"../x"}`)))
	testing.expect_value(t, approval_rule_words(re), "Edit files")

	rw, _ := approval_rule_for("WebFetch", appr_obj(`{"url":"https://Docs.Example.com:443/a?b"}`))
	rw.project = "/w/p"
	testing.expect_value(t, rw.pattern, "docs.example.com")
	testing.expect(t, approval_rule_matches(&rw, "/w/p", "WebFetch", appr_obj(`{"url":"http://docs.example.com/z"}`)))
	testing.expect(t, !approval_rule_matches(&rw, "/w/p", "WebFetch", appr_obj(`{"url":"https://evil.com/docs.example.com"}`)))
	testing.expect_value(t, approval_rule_words(rw), "Fetch pages from docs.example.com")

	rm, _ := approval_rule_for("mcp__diri__open", appr_obj(`{}`))
	testing.expect_value(t, approval_rule_words(rm), "Diri · open")

	// Card description: the command and its reason; an edit's line counts.
	title, detail, reason := approval_describe("Bash", appr_obj(`{"command":"npm test","description":"Run the tests once"}`), nil)
	testing.expect_value(t, title, "Run a command")
	testing.expect_value(t, detail, "npm test")
	testing.expect_value(t, reason, "Run the tests once")
	title, detail, _ = approval_describe("Edit", appr_obj(`{"file_path":"/w/p/a.odin","old_string":"x\ny","new_string":"a\nb\nc"}`), nil)
	testing.expect_value(t, title, "Edit a.odin")
	testing.expect_value(t, detail, "/w/p/a.odin  +3 −2")

	// Auto decisions per mode.
	s: Store_State
	store_state_init(&s)
	defer store_state_destroy(&s)
	testing.expect_value(t, approval_auto_decision(&s, "/w/p", .Auto_Edit, "Edit", nil), Approval_Auto.Allow)
	testing.expect_value(t, approval_auto_decision(&s, "/w/p", .Auto_Edit, "Bash", nil), Approval_Auto.Ask)
	testing.expect_value(t, approval_auto_decision(&s, "/w/p", .Ask, "Edit", nil), Approval_Auto.Ask)
	testing.expect_value(t, approval_auto_decision(&s, "/w/p", .Plan, "Bash", nil), Approval_Auto.Deny)
	testing.expect_value(t, approval_auto_decision(&s, "/w/p", .Full, "Bash", nil), Approval_Auto.Allow)
}

// Runs the daemon's job loop until `until` holds or every job is finished.
@(private = "file")
appr_pump :: proc(d: ^Daemon, until: proc(d: ^Daemon) -> bool, timeout_ms: int = 120_000) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < f64(timeout_ms) {
		if until != nil && until(d) do return true
		ji := 0
		for ji < len(d.jobs) {
			daemon_drain_job_pipes(d, &d.jobs[ji])
			if !d.jobs[ji].exited {
				ec: i32 = 0
				if diri_proc_wait_nonblock(d.jobs[ji].pid, &ec) != 0 {
					d.jobs[ji].exited = true
					d.jobs[ji].exit_code = ec
					daemon_drain_job_pipes(d, &d.jobs[ji])
				}
			}
			if d.jobs[ji].exited && d.jobs[ji].stdout_fd < 0 {
				_ = daemon_finish_job(d, &d.jobs[ji])
				daemon_job_destroy(&d.jobs[ji])
				ordered_remove(&d.jobs, ji)
			} else {
				ji += 1
			}
		}
		if until == nil && len(d.jobs) == 0 do return true
		time.sleep(5 * time.Millisecond)
	}
	return false
}

@(private = "file")
appr_cleanup :: proc(d: ^Daemon) {
	for &j in d.jobs {
		// A reaped pid may already belong to another test's agent: kill only live ones.
		if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
		daemon_job_destroy(&j)
	}
	delete(d.jobs)
	delete(d.reap_pids)
	store_state_destroy(&d.state)
}

// A fake `claude` asks for two commands at once (queue), then a third that the "always" rule from
// the first answer covers; the daemon answers each in order and records the history rows.
@(test)
test_approval_fake_claude_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := appr_test_dir("rt")
	defer os.remove_all(dir)
	script := fmt.tprintf("%s/claude", dir)
	body, _ := strings.replace_all(`#!/bin/bash
D="@D@"
read -r first
printf '%s\n' "$*" > "$D/argv.txt"
echo '{"type":"system","subtype":"init","session_id":"sess-a"}'
echo '{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"git status --short","description":"See what changed"},"tool_use_id":"tu1"}}'
echo '{"type":"control_request","request_id":"r2","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"rm -rf build"},"tool_use_id":"tu2"}}'
read -r a1; printf '%s\n' "$a1" > "$D/a1.json"
read -r a2; printf '%s\n' "$a2" > "$D/a2.json"
echo '{"type":"control_request","request_id":"r3","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"git status"},"tool_use_id":"tu3"}}'
read -r a3; printf '%s\n' "$a3" > "$D/a3.json"
echo '{"type":"control_request","request_id":"r4","request":{"subtype":"can_use_tool","tool_name":"Edit","input":{"file_path":"/w/proj/a.txt","old_string":"a","new_string":"b"},"tool_use_id":"tu4"}}'
while read -r a4; do case "$a4" in *'"r4"'*) break;; esac; done; printf '%s\n' "$a4" > "$D/a4.json"
echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Done."}]},"session_id":"sess-a"}'
echo '{"type":"result","subtype":"success","is_error":false,"result":"Done.","session_id":"sess-a"}'
cat > /dev/null
`, "@D@", dir, context.temp_allocator)
	_ = os.write_entire_file(script, body)
	_ = os.chmod(script, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})

	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer appr_cleanup(&d)
	append(&d.state.groups, Store_Group{name = strings.clone("proj"), path = strings.clone("/w/proj")})
	append(&d.state.threads, Store_Thread{id = strings.clone("t-ap"), title = strings.clone("Ap"), model_id = strings.clone("claude-opus-5-5"), running = true, group_idx = 0, perm_mode = .Ask})
	append(&d.state.threads[0].messages, Store_Message{from_user = true, text = strings.clone("clean up")})
	append(&d.state.threads[0].messages, Store_Message{text = strings.clone("")})

	argv := build_provider_argv(model_spec_by_id("claude-opus-5-5"), "", "clean up", context.temp_allocator, nil, nil, true, perm_mode_resolved(perm_mode_for_thread(&d.state, &d.state.threads[0])))
	argv[0] = strings.clone_to_cstring(script, context.temp_allocator)
	pid, in_fd, out_fd, err_fd: i32 = -1, -1, -1, -1
	testing.expect_value(t, diri_proc_spawn_argv_stdin(raw_data(argv), "", &pid, &in_fd, &out_fd, &err_fd), 0)
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-ap"), msg_idx = 1, provider = .Claude, model_id = strings.clone("claude-opus-5-5"), pid = pid, stdout_fd = out_fd, stderr_fd = err_fd, stdin_fd = in_fd, started_at = diri_now_unix()})
	testing.expect(t, ask_job_send_prompt(&d.jobs[0], "clean up"))

	testing.expect(t, appr_pump(&d, proc(d: ^Daemon) -> bool {return len(d.state.threads[0].tool_approvals) >= 2}), "two requests queue")
	q := d.state.threads[0].tool_approvals[:]
	testing.expect_value(t, q[0].id, "r1")
	testing.expect_value(t, q[1].id, "r2")
	testing.expect_value(t, q[0].detail, "git status --short")
	testing.expect_value(t, q[0].reason, "See what changed")
	testing.expect_value(t, q[0].rule_label, "Always allow git status …")
	testing.expect_value(t, q[1].rule_label, "") // rm: Allow once or Deny only

	// The app sees the queue without the raw input.
	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &d.state, true, true)
	testing.expect(t, strings.contains(strings.to_string(sb), `"tool_approvals":[{"id":"r1"`))
	testing.expect(t, !strings.contains(strings.to_string(sb), `"input":`), "raw input stays in the daemon")

	daemon_handle_client_line(&d, -1, `{"op":"approval_decide","thread_id":"t-ap","id":"r1","decision":"always"}`)
	testing.expect_value(t, len(d.state.approval_rules), 1)
	testing.expect_value(t, d.state.approval_rules[0].project, "/w/proj")
	testing.expect_value(t, len(d.state.threads[0].tool_approvals), 1)
	daemon_handle_client_line(&d, -1, `{"op":"approval_decide","thread_id":"t-ap","id":"r2","decision":"deny","note":"keep the build"}`)
	// Edit in Ask mode waits; switching to Auto-edit lets it through.
	testing.expect(t, appr_pump(&d, proc(d: ^Daemon) -> bool {return len(d.state.threads[0].tool_approvals) >= 1}), "edit asks in Ask mode")
	testing.expect_value(t, d.state.threads[0].tool_approvals[0].id, "r4")
	daemon_handle_client_line(&d, -1, `{"op":"set_perm_mode","thread_id":"t-ap","mode":"auto_edit"}`)
	testing.expect_value(t, len(d.state.threads[0].tool_approvals), 0)
	testing.expect(t, appr_pump(&d, nil), "turn finishes")

	a1 := appr_read(fmt.tprintf("%s/a1.json", dir))
	testing.expect(t, strings.contains(a1, `"request_id":"r1"`) && strings.contains(a1, `"behavior":"allow"`) && strings.contains(a1, `"updatedInput":{`) && strings.contains(a1, `git status --short`), a1)
	a2 := appr_read(fmt.tprintf("%s/a2.json", dir))
	testing.expect(t, strings.contains(a2, `"request_id":"r2"`) && strings.contains(a2, `"behavior":"deny"`) && strings.contains(a2, "keep the build"), a2)
	a3 := appr_read(fmt.tprintf("%s/a3.json", dir))
	testing.expect(t, strings.contains(a3, `"request_id":"r3"`) && strings.contains(a3, `"behavior":"allow"`), "rule allows the third without asking")
	a4 := appr_read(fmt.tprintf("%s/a4.json", dir))
	testing.expect(t, strings.contains(a4, `"request_id":"r4"`) && strings.contains(a4, `"behavior":"allow"`), a4)
	av := appr_read(fmt.tprintf("%s/argv.txt", dir))
	testing.expect(t, strings.contains(av, "--permission-mode default"), av)

	th := &d.state.threads[0]
	testing.expect_value(t, len(th.messages[1].asked), 3)
	if len(th.messages[1].asked) == 3 {
		testing.expect_value(t, th.messages[1].asked[0].header, "Run git status --short")
		testing.expect_value(t, th.messages[1].asked[0].answer, "Always allowed here")
		testing.expect_value(t, th.messages[1].asked[1].answer, "Denied: keep the build")
		testing.expect(t, th.messages[1].asked[1].denied)
		testing.expect_value(t, th.messages[1].asked[2].answer, "Allowed")
	}
	testing.expect_value(t, th.messages[1].text, "Done.")
}

@(private = "file")
appr_seed :: proc(s: ^Store_State) {
	append(&s.groups, Store_Group{name = strings.clone("proj"), path = strings.clone("/w/proj"), perm_mode = .Full})
	append(&s.threads, Store_Thread{id = strings.clone("t-p"), title = strings.clone("P"), model_id = strings.clone("claude-opus-5-5"), group_idx = 0, perm_mode = .Plan})
	th := &s.threads[0]
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("go")})
	append(&th.messages, Store_Message{text = strings.clone("")})
	append(&th.tool_approvals, Tool_Approval{id = strings.clone("r9"), tool = strings.clone("Bash"), title = strings.clone("Run a command"), detail = strings.clone("make deploy"), rule_label = strings.clone("Run make deploy …"), input = strings.clone(`{"command":"make deploy"}`), msg_idx = 1, created_at = 1000})
	append(&s.approval_rules, Approval_Rule{project = strings.clone("/w/proj"), tool = strings.clone("Bash"), pattern = strings.clone("make test")})
	// Over-broad rules an earlier build could store; loading drops them.
	append(&s.approval_rules, Approval_Rule{project = strings.clone("/w/proj"), tool = strings.clone("Bash"), pattern = strings.clone("rm")})
	append(&s.approval_rules, Approval_Rule{project = strings.clone("/w/proj"), tool = strings.clone("Bash"), pattern = strings.clone("rm -rf build && ./build.sh"), exact = true})
}

// Requests live in state.json: a daemon restart without the agent settles them with a reason, a
// handoff (agent adopted) keeps them, and a stale one times out into a denial.
@(test)
test_approval_persistence_restart_handoff_timeout :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := appr_test_dir("persist")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/state.json", dir) // scratch state, never ~/.diri-odin

	s: Store_State
	store_state_init(&s)
	appr_seed(&s)
	testing.expect(t, store_state_save_atomic(path, &s, true))
	store_state_destroy(&s)

	// Restart: no job came back.
	{
		d: Daemon
		d.listen_fd = -1
		d.state_path = path
		store_state_init(&d.state)
		defer appr_cleanup(&d)
		store_state_load(path, &d.state)
		th := &d.state.threads[0]
		testing.expect_value(t, th.perm_mode, Perm_Mode.Plan)
		testing.expect_value(t, d.state.groups[0].perm_mode, Perm_Mode.Full)
		testing.expect_value(t, len(d.state.approval_rules), 1)
		testing.expect_value(t, len(th.tool_approvals), 1)
		testing.expect_value(t, th.tool_approvals[0].input, `{"command":"make deploy"}`)
		testing.expect(t, approvals_daemon_boot(&d))
		testing.expect_value(t, len(th.tool_approvals), 0)
		testing.expect_value(t, len(th.messages[1].asked), 1)
		testing.expect_value(t, th.messages[1].asked[0].answer, "Not answered: the agent stopped")
	}

	// Handoff: the agent was adopted, so the request still waits.
	store_state_init(&s)
	appr_seed(&s)
	testing.expect(t, store_state_save_atomic(path, &s, true))
	store_state_destroy(&s)
	{
		d: Daemon
		d.listen_fd = -1
		store_state_init(&d.state)
		defer appr_cleanup(&d)
		store_state_load(path, &d.state)
		append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-p"), msg_idx = 1, provider = .Claude, pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})
		testing.expect(t, !approvals_daemon_boot(&d))
		testing.expect_value(t, len(d.state.threads[0].tool_approvals), 1)
		// Not stale yet; an hour later it is.
		approvals_daemon_tick(&d, 1000 + APPROVAL_TIMEOUT_SEC - 1)
		testing.expect_value(t, len(d.state.threads[0].tool_approvals), 1)
		// A night with the lid closed isn't an hour of waiting.
		night := i64(9 * 3600)
		daemon_sleep_tick(&d, 1100, 0)
		daemon_sleep_tick(&d, 1100 + night, 1000)
		approvals_daemon_tick(&d, 1000 + night)
		testing.expect_value(t, len(d.state.threads[0].tool_approvals), 1)
		// Nor after an update the next morning.
		slept := d.state.threads[0].tool_approvals[0].slept
		testing.expect(t, slept > night - 60 && store_state_save_atomic(path, &d.state, true))
		again: Store_State
		store_state_init(&again)
		defer store_state_destroy(&again)
		store_state_load(path, &again)
		testing.expect_value(t, again.threads[0].tool_approvals[0].slept, slept)
		approvals_daemon_tick(&d, 1000 + night + APPROVAL_TIMEOUT_SEC)
		testing.expect_value(t, len(d.state.threads[0].tool_approvals), 0)
		row := d.state.threads[0].messages[1].asked[0]
		testing.expect_value(t, row.answer, "Denied: no answer within an hour")
		testing.expect(t, row.denied)

		// Rules are listed and removable.
		daemon_handle_client_line(&d, -1, `{"op":"approval_rule_remove","project":"/w/proj","tool":"Bash","pattern":"make test"}`)
		testing.expect_value(t, len(d.state.approval_rules), 0)
		daemon_handle_client_line(&d, -1, `{"op":"set_project_perm_mode","group_idx":0,"mode":"ask"}`)
		testing.expect_value(t, d.state.groups[0].perm_mode, Perm_Mode.Ask)
	}
}
