package diri

import "base:runtime"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "../sysport/posix"

// Hermetic tests for attaching images and files inside AskUserQuestion / interactive question
// answers: Claude / Codex / ACP wire serialization + Office extracted sidecars + --add-dir /
// readable path grants, thread-scoped draft preservation across thread switches, zero memory
// leaks, and real 2x Retina headless Metal visual captures (DIRI_ASK_ATT_PNG=<dir>).

@(private = "file")
g_ask_att_dir_seq: int

@(private = "file")
ask_att_test_dir :: proc(name: string) -> string {
	g_ask_att_dir_seq += 1
	tmp := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	if len(tmp) == 0 do tmp = "/tmp"
	dir := fmt.aprintf("%s/diri-ask-att-%s-%d-%d-%d", tmp, name, os.get_pid(), diri_now_unix(), g_ask_att_dir_seq)
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
ask_att_make_png :: proc() -> []u8 {
	@(static) data := [?]u8{
		0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A,
		0x00, 0x00, 0x00, 0x0D, 'I', 'H', 'D', 'R',
		0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
		0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53, 0xDE,
	}
	return data[:]
}

@(private = "file")
ask_att_make_docx :: proc(body_text: string, allocator := context.temp_allocator) -> []u8 {
	name := "word/document.xml"
	xml := fmt.tprintf(`<?xml version="1.0"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p><w:r><w:t>%s</w:t></w:r></w:p></w:body></w:document>`, body_text)
	crc := hash.crc32(transmute([]u8)xml)
	sz := u32(len(xml))

	buf := make([dynamic]u8, 0, 512, allocator)
	put16 :: proc(b: ^[dynamic]u8, v: u16) {
		tmp: [2]u8
		_ = endian.put_u16(tmp[:], .Little, v)
		append(b, ..tmp[:])
	}
	put32 :: proc(b: ^[dynamic]u8, v: u32) {
		tmp: [4]u8
		_ = endian.put_u32(tmp[:], .Little, v)
		append(b, ..tmp[:])
	}

	// Local file header
	put32(&buf, 0x04034B50)
	put16(&buf, 20)
	put16(&buf, 0)
	put16(&buf, 0)
	put16(&buf, 0)
	put16(&buf, 0)
	put32(&buf, crc)
	put32(&buf, sz)
	put32(&buf, sz)
	put16(&buf, u16(len(name)))
	put16(&buf, 0)
	append(&buf, ..transmute([]u8)name)
	append(&buf, ..transmute([]u8)xml)

	cd_off := u32(len(buf))
	// Central directory header
	put32(&buf, 0x02014B50)
	put16(&buf, 20)
	put16(&buf, 20)
	put16(&buf, 0)
	put16(&buf, 0)
	put16(&buf, 0)
	put16(&buf, 0)
	put32(&buf, crc)
	put32(&buf, sz)
	put32(&buf, sz)
	put16(&buf, u16(len(name)))
	put16(&buf, 0)
	put16(&buf, 0)
	put16(&buf, 0)
	put16(&buf, 0)
	put32(&buf, 0)
	put32(&buf, 0)
	append(&buf, ..transmute([]u8)name)
	cd_sz := u32(len(buf)) - cd_off

	// End of central directory
	put32(&buf, 0x06054B50)
	put16(&buf, 0)
	put16(&buf, 0)
	put16(&buf, 1)
	put16(&buf, 1)
	put32(&buf, cd_sz)
	put32(&buf, cd_off)
	put16(&buf, 0)
	return buf[:]
}

@(private = "file")
ask_att_pump :: proc(d: ^Daemon, until: proc(d: ^Daemon) -> bool, timeout_ms: int = 30_000) -> bool {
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
ask_att_daemon_cleanup :: proc(d: ^Daemon) {
	for &j in d.jobs {
		if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
		daemon_job_destroy(&j)
	}
	delete(d.jobs)
	delete(d.reap_pids); delete(d.reap_hard)
	store_state_destroy(&d.state)
}

// 1. Claude wire serialization: attached PNG + Office .docx sidecar extraction +
//    updatedPermissions addDirectories + state_store roundtrip + subsequent --add-dir.
@(test)
test_ask_attachments_claude_wire_and_office_sidecar :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)

	saved := test_home_save()
	defer test_home_restore(saved)
	dir := ask_att_test_dir("claude")
	defer {os.remove_all(dir); delete(dir)}
	_ = os.set_env("HOME", dir)

	att_dir := fmt.tprintf("%s/files", dir)
	_ = os.make_directory_all(att_dir)
	png_path := fmt.tprintf("%s/mock.png", att_dir)
	docx_path := fmt.tprintf("%s/spec.docx", att_dir)
	testing.expect(t, os.write_entire_file(png_path, ask_att_make_png()) == nil)
	testing.expect(t, os.write_entire_file(docx_path, ask_att_make_docx("Use crisp monochrome borders")) == nil)

	sidecar, sok := office_text_ensure_sidecar(docx_path, context.temp_allocator)
	testing.expect(t, sok && len(sidecar) > 0 && os.exists(sidecar), "Office text sidecar extracted")
	cache_dir := office_text_cache_dir(context.temp_allocator)

	// Wire serialization with attachments includes paths, sidecar path, and updatedPermissions addDirectories.
	qs := make([dynamic]Agent_Question, 0, 1, context.temp_allocator)
	append(&qs, Agent_Question{header = "Layout", question = "Which layout?"})
	p := Pending_Ask{id = "req-att", tool_use_id = "tu-att", questions = qs}
	q_atts := [1][]string{{png_path, docx_path}}
	pairs := ask_pair_answers(&p, {"Match [Image 1] and [File 2]"}, q_atts[:])
	wire := ask_claude_allow_answers(p.id, p.tool_use_id, `[{"question":"Which layout?"}]`, pairs)

	val, err := json.parse(transmute([]u8)wire, allocator = context.temp_allocator)
	if !testing.expect(t, err == .None, wire) do return
	resp := val.(json.Object)["response"].(json.Object)["response"].(json.Object)
	ans_map := resp["updatedInput"].(json.Object)["answers"].(json.Object)
	ans_str := ans_map["Which layout?"].(json.String)
	testing.expect(t, strings.contains(ans_str, "Match [Image 1] and [File 2]"), ans_str)
	testing.expect(t, strings.contains(ans_str, png_path), ans_str)
	testing.expect(t, strings.contains(ans_str, docx_path), ans_str)
	testing.expect(t, strings.contains(ans_str, fmt.tprintf("(text extracted to: %s)", sidecar)), ans_str)

	up_arr, has_up := resp["updatedPermissions"].(json.Array)
	if testing.expect(t, has_up && len(up_arr) == 1, wire) {
		up0 := up_arr[0].(json.Object)
		testing.expect_value(t, json_obj_str(up0, "type", ""), "addDirectories")
		testing.expect_value(t, json_obj_str(up0, "destination", ""), "session")
		dirs := up0["directories"].(json.Array)
		has_att_dir, has_cache_dir := false, false
		for dv in dirs {
			ds := dv.(json.String)
			if ds == att_dir do has_att_dir = true
			if ds == cache_dir do has_cache_dir = true
		}
		testing.expect(t, has_att_dir, "addDirectories grants attachment parent dir")
		testing.expect(t, has_cache_dir, "addDirectories grants Office extracted text cache dir")
	}

	// No attachments -> updatedPermissions omitted (exact backwards compatibility).
	plain_pairs := ask_pair_answers(&p, {"Compact"})
	plain_wire := ask_claude_allow_answers(p.id, p.tool_use_id, `[]`, plain_pairs)
	testing.expect(t, !strings.contains(plain_wire, "updatedPermissions"), plain_wire)

	// Full daemon round-trip with fake claude + state_store JSON round-trip + follow-up --add-dir.
	script := fmt.tprintf("%s/claude", dir)
	body, _ := strings.replace_all(`#!/bin/bash
D="@D@"
read -r first
echo '{"type":"system","subtype":"init","session_id":"sess-att"}'
echo '{"type":"control_request","request_id":"req-a1","request":{"subtype":"can_use_tool","tool_name":"AskUserQuestion","input":{"questions":[{"question":"Which layout?","header":"Layout","options":[{"label":"Compact"},{"label":"Spacious"}],"multiSelect":false}]},"tool_use_id":"tu-a1"}}'
read -r answer; printf '%s\n' "$answer" > "$D/answer.json"
echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Applied your mockup."}]},"session_id":"sess-att"}'
echo '{"type":"result","subtype":"success","is_error":false,"result":"Applied your mockup.","session_id":"sess-att"}'
cat > /dev/null
`, "@D@", dir, context.temp_allocator)
	_ = os.write_entire_file(script, body)
	_ = os.chmod(script, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})

	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer ask_att_daemon_cleanup(&d)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-cl"), title = strings.clone("Ask"), model_id = strings.clone("claude-opus-5-5"), running = true})
	append(&d.state.threads[0].messages, Store_Message{from_user = true, text = strings.clone("ask me")})
	append(&d.state.threads[0].messages, Store_Message{text = strings.clone("")})

	argv := build_provider_argv(model_spec_by_id("claude-opus-5-5"), "", "ask me", context.temp_allocator, nil, nil, true)
	argv[0] = strings.clone_to_cstring(script, context.temp_allocator)
	pid, in_fd, out_fd, err_fd: i32 = -1, -1, -1, -1
	testing.expect_value(t, diri_proc_spawn_argv_stdin(raw_data(argv), "", &pid, &in_fd, &out_fd, &err_fd), 0)
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-cl"), msg_idx = 1, provider = .Claude, model_id = strings.clone("claude-opus-5-5"), pid = pid, stdout_fd = out_fd, stderr_fd = err_fd, stdin_fd = in_fd, started_at = diri_now_unix()})
	testing.expect(t, ask_job_send_prompt(&d.jobs[0], "ask me"))
	testing.expect(t, ask_att_pump(&d, proc(d: ^Daemon) -> bool {return len(d.state.threads) > 0 && pending_ask_active(&d.state.threads[0].pending_ask)}))

	cmd_sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&cmd_sb, `{"op":"ask_answer","thread_id":"t-cl","id":"req-a1","answers":["Match [Image 1]"],"attachments":[[`)
	json_write_str(&cmd_sb, png_path)
	strings.write_byte(&cmd_sb, ',')
	json_write_str(&cmd_sb, docx_path)
	strings.write_string(&cmd_sb, `]]}`)
	daemon_handle_client_line(&d, -1, strings.to_string(cmd_sb))
	testing.expect(t, ask_att_pump(&d, nil), "claude turn completes")

	got_bytes, _ := os.read_entire_file(fmt.tprintf("%s/answer.json", dir), context.temp_allocator)
	got_wire := string(got_bytes)
	testing.expect(t, strings.contains(got_wire, png_path), got_wire)
	testing.expect(t, strings.contains(got_wire, sidecar), got_wire)
	testing.expect(t, strings.contains(got_wire, `"type":"addDirectories"`), got_wire)

	th := &d.state.threads[0]
	testing.expect_value(t, len(th.messages[1].asked), 1)
	if len(th.messages[1].asked) == 1 {
		testing.expect_value(t, len(th.messages[1].asked[0].attachments), 2)
		if len(th.messages[1].asked[0].attachments) == 2 {
			testing.expect_value(t, th.messages[1].asked[0].attachments[0], png_path)
			testing.expect_value(t, th.messages[1].asked[0].attachments[1], docx_path)
		}
	}

	// State JSON persistence roundtrip (exercises sjp fast parser too!).
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	store_state_write_json(&sb, &d.state, true)
	s2: Store_State
	store_state_init(&s2)
	defer store_state_destroy(&s2)
	testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(sb), &s2))
	testing.expect_value(t, len(s2.threads[0].messages[1].asked), 1)
	if len(s2.threads[0].messages[1].asked) == 1 {
		testing.expect_value(t, len(s2.threads[0].messages[1].asked[0].attachments), 2)
		testing.expect_value(t, s2.threads[0].messages[1].asked[0].attachments[0], png_path)
	}

	// Follow-up turn automatically grants --add-dir for attachments from earlier AskUserQuestion answers.
	readable := handoff_attachments(th, nil, "follow up")
	argv2 := build_provider_argv(model_spec_by_id("claude-opus-5-5"), th.claude_sid, "follow up", context.temp_allocator, readable, nil, true)
	has_ad_files, has_ad_cache := false, false
	for i := 0; i + 1 < len(argv2); i += 1 {
		if argv2[i] != nil && string(argv2[i]) == "--add-dir" && argv2[i + 1] != nil {
			if string(argv2[i + 1]) == att_dir do has_ad_files = true
			if string(argv2[i + 1]) == cache_dir do has_ad_cache = true
		}
	}
	testing.expect(t, has_ad_files, "follow-up --add-dir includes ask attachment dir")
	testing.expect(t, has_ad_cache, "follow-up --add-dir includes Office cache dir")
}

// 2. Codex wire serialization + multi-question ref shifting + fake app-server daemon round-trip.
@(test)
test_ask_attachments_codex_wire_and_roundtrip :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)

	saved := test_home_save()
	defer test_home_restore(saved)
	dir := ask_att_test_dir("codex")
	defer {os.remove_all(dir); delete(dir)}
	_ = os.set_env("HOME", dir)

	png_path := fmt.tprintf("%s/theme.png", dir)
	docx_path := fmt.tprintf("%s/notes.docx", dir)
	testing.expect(t, os.write_entire_file(png_path, ask_att_make_png()) == nil)
	testing.expect(t, os.write_entire_file(docx_path, ask_att_make_docx("Ship dark theme")) == nil)
	sidecar, sok := office_text_ensure_sidecar(docx_path, context.temp_allocator)
	testing.expect(t, sok)

	// Direct ask_codex_answer_prompt (include_attachments = true) formats paths + Office sidecar per question.
	qs := make([dynamic]Agent_Question, 0, 2, context.temp_allocator)
	append(&qs, Agent_Question{question = "Theme?"}, Agent_Question{question = "Spec?"})
	p := Pending_Ask{questions = qs}
	q_atts := [2][]string{{png_path}, {docx_path}}
	pairs := ask_pair_answers(&p, {"Dark", "See [File 1]"}, q_atts[:])
	standalone := ask_codex_answer_prompt(pairs)
	testing.expect(t, strings.contains(standalone, png_path), standalone)
	testing.expect(t, strings.contains(standalone, docx_path), standalone)
	testing.expect(t, strings.contains(standalone, fmt.tprintf("(text extracted to: %s)", sidecar)), standalone)

	// Send-turn mode (include_attachments = false) shifts Q2's [File 1] -> [File 2] and tags Q1 -> [Image 1].
	send_prompt := ask_codex_answer_prompt(pairs, include_attachments = false)
	testing.expect_value(t, send_prompt, "Theme?\nDark [Image 1]\n\nSpec?\nSee [File 2]")

	// Full daemon round-trip with fake codex app-server verifies localImage + [Attached files] + stored asked.attachments.
	_ = os.write_entire_file(fmt.tprintf("%s/fake.py", dir), FAKE_CODEX_APP_SERVER)
	script := fmt.tprintf("%s/codex", dir)
	sc_body, _ := strings.replace_all("#!/bin/sh\nCODEX_FAKE_LOG=\"@D@/log.jsonl\" exec /usr/bin/python3 \"@D@/fake.py\"\n", "@D@", dir, context.temp_allocator)
	_ = os.write_entire_file(script, sc_body)
	_ = os.chmod(script, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})

	g_ask_agent_bin_override[.Codex] = script
	defer g_ask_agent_bin_override[.Codex] = ""

	spec := model_spec_by_id("gpt-6.2-sol")
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer ask_att_daemon_cleanup(&d)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-cx-att"), title = strings.clone("Codex"), model_id = strings.clone(spec.id), group_idx = -1})

	daemon_handle_client_line(&d, -1, `{"op":"send","thread_id":"t-cx-att","group_idx":-1,"model_id":"gpt-6.2-sol","prompt":"ask","cwd":""}`)
	testing.expect(t, ask_att_pump(&d, nil), "first codex turn finishes")
	testing.expect(t, pending_ask_active(&d.state.threads[0].pending_ask), "async question raised")

	cmd_sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&cmd_sb, `{"op":"ask_answer","thread_id":"t-cx-att","id":"call_q1","answers":["Tea"],"attachments":[[`)
	json_write_str(&cmd_sb, png_path)
	strings.write_string(&cmd_sb, `]]}`)
	daemon_handle_client_line(&d, -1, strings.to_string(cmd_sb))
	testing.expect(t, ask_att_pump(&d, nil), "codex answer turn finishes")

	log_bytes, _ := os.read_entire_file(fmt.tprintf("%s/log.jsonl", dir), context.temp_allocator)
	log_str := string(log_bytes)
	testing.expect(t, strings.contains(log_str, `"type":"localImage"`), log_str)
	testing.expect(t, strings.contains(log_str, png_path), log_str)
	testing.expect(t, strings.contains(log_str, "[Attached files]"), log_str)

	th := &d.state.threads[0]
	testing.expect_value(t, len(th.messages[1].asked), 1)
	if len(th.messages[1].asked) == 1 {
		testing.expect_value(t, len(th.messages[1].asked[0].attachments), 1)
		testing.expect_value(t, th.messages[1].asked[0].attachments[0], png_path)
	}
	if len(th.messages) >= 3 {
		testing.expect_value(t, len(th.messages[2].attachments), 1)
		if len(th.messages[2].attachments) == 1 {
			testing.expect_value(t, th.messages[2].attachments[0], png_path)
		}
	}
}

// 3. ACP user-input response: _meta attachments + Office sidecar context + r.add_dirs readable grant
//    + fs/read_text_file access + gemini_acp_argv --add-dir.
@(test)
test_ask_attachments_acp_wire_and_readable_dirs :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)

	saved := test_home_save()
	defer test_home_restore(saved)
	dir := ask_att_test_dir("acp")
	defer {os.remove_all(dir); delete(dir)}
	_ = os.set_env("HOME", dir)

	att_dir := fmt.tprintf("%s/refs", dir)
	_ = os.make_directory_all(att_dir)
	png_path := fmt.tprintf("%s/ui.png", att_dir)
	docx_path := fmt.tprintf("%s/brief.docx", att_dir)
	testing.expect(t, os.write_entire_file(png_path, ask_att_make_png()) == nil)
	testing.expect(t, os.write_entire_file(docx_path, ask_att_make_docx("Use SQLite WAL mode")) == nil)
	sidecar, sok := office_text_ensure_sidecar(docx_path, context.temp_allocator)
	testing.expect(t, sok)
	cache_dir := office_text_cache_dir(context.temp_allocator)

	// Socketpair stands in for the ACP child's stdin so we can read the exact JSON-RPC reply.
	sv: [2]posix.FD
	testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &sv) == .OK)
	defer {
		posix.close(sv[0])
		posix.close(sv[1])
	}
	diri_fd_set_blocking(i32(sv[0]), 0)
	diri_fd_set_blocking(i32(sv[1]), 0)

	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer {
		for &j in d.jobs {
			j.stdin_fd = -1 // sv[0] closed by defer above
			daemon_job_destroy(&j)
		}
		delete(d.jobs)
		store_state_destroy(&d.state)
	}
	append(&d.state.threads, Store_Thread{id = strings.clone("t-acp"), title = strings.clone("ACP")})
	append(&d.state.threads[0].messages, Store_Message{from_user = true, text = strings.clone("go")})
	append(&d.state.threads[0].messages, Store_Message{text = strings.clone("")})

	r := new(Acp_Run)
	r.provider = .Gemini
	r.cwd = strings.clone(dir)
	perm := Acp_Pending_Perm{
		rpc_id     = strings.clone("7"),
		request_id = strings.clone("acp-ask-1"),
		tool_call  = strings.clone("interaction_1"),
		is_ask     = true,
	}
	append(&perm.options, Acp_Perm_Option{id = strings.clone("opt_sqlite"), name = strings.clone("SQLite")})
	append(&r.perms, perm)
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-acp"), msg_idx = 1, provider = .Gemini, stdout_fd = -1, stderr_fd = -1, stdin_fd = i32(sv[0]), acp = r})

	chosen, ok := acp_ask_resolve(&d, "t-acp", "acp-ask-1", "SQLite", false, {png_path, docx_path})
	testing.expect(t, ok)
	testing.expect_value(t, chosen, "SQLite")

	// Flush daemon_out queue and read reply from sv[1].
	time.sleep(20 * time.Millisecond)
	reply := ac_drain(i32(sv[1]))
	testing.expect(t, strings.contains(reply, `"optionId":"opt_sqlite"`), reply)
	testing.expect(t, strings.contains(reply, `"_meta"`), reply)
	testing.expect(t, strings.contains(reply, png_path), reply)
	testing.expect(t, strings.contains(reply, sidecar), reply)

	// r.add_dirs now grants readable path access to both the attachment dir and the Office sidecar dir.
	has_att, has_cache := false, false
	for ad in r.add_dirs {
		if ad == att_dir do has_att = true
		if ad == cache_dir do has_cache = true
	}
	testing.expect(t, has_att, "ACP r.add_dirs grants attachment dir")
	testing.expect(t, has_cache, "ACP r.add_dirs grants Office cache dir")

	// fs/read_text_file can immediately read the extracted Office text sidecar!
	read_params_raw := fmt.tprintf(`{{"path":"%s"}}`, sidecar)
	rp_val, _ := json.parse(transmute([]u8)read_params_raw, allocator = context.temp_allocator)
	content, ecode, emsg := acp_read_client_text_file(r.cwd, r.add_dirs[:], rp_val.(json.Object))
	testing.expectf(t, ecode == 0, "fs/read_text_file sidecar failed: %d %s", ecode, emsg)
	testing.expect(t, strings.contains(content, "Use SQLite WAL mode"), content)

	// gemini_acp_argv includes --add-dir for attachment dir AND Office cache dir.
	gargv := gemini_acp_argv({png_path, docx_path}, .Auto_Edit)
	g_has_att, g_has_cache := false, false
	for i := 0; i + 1 < len(gargv); i += 1 {
		if gargv[i] != nil && string(gargv[i]) == "--add-dir" && gargv[i + 1] != nil {
			if string(gargv[i + 1]) == att_dir do g_has_att = true
			if string(gargv[i + 1]) == cache_dir do g_has_cache = true
		}
	}
	testing.expect(t, g_has_att && g_has_cache, "gemini_acp_argv grants --add-dir for attachments and Office cache")
}

// 4. Composer attachments scoped per-question and per-thread across thread switches,
//    single-select option supplementation, multi-select option + attachment, and removal.
@(test)
test_ask_attachments_thread_switching_and_scoping :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/ask-att-scope-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/proj", home))
	defer {wl_remove_tree(home); delete(home)}

	img1 := fmt.aprintf("%s/proj/shot1.png", home)
	img2 := fmt.aprintf("%s/proj/shot2.png", home)
	img3 := fmt.aprintf("%s/proj/shot3.png", home)
	defer {
		delete(img1)
		delete(img2)
		delete(img3)
	}
	testing.expect(t, os.write_entire_file(img1, ask_att_make_png()) == nil)
	testing.expect(t, os.write_entire_file(img2, ask_att_make_png()) == nil)
	testing.expect(t, os.write_entire_file(img3, ask_att_make_png()) == nil)

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	peer: i32 = -1
	defer {
		ac_disconnect(&g_app.client, peer)
		diri_os_wake_owner_only(false)
		ask_ui_reset(&g_ask_ui)
		ask_ui_saved_clear_all()
		composer_clear_attachments(&g_app)
		field_clear(&g_app.composer_field)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.dark_mode = true
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return
	peer = ac_connect(&g_app.client)
	if !testing.expect(t, peer >= 0, "socketpair") do return

	push_two :: proc(peer: i32, home: string, ask_a, ask_b: string) {
		b := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&b, `{{"ev":"state","state":{{"groups":[{{"name":"proj","path":"%s/proj"}}],"threads":[`, home)
		fmt.sbprintf(&b, `{{"id":"s-a","group_idx":0,"title":"Thread A","cwd":"%s/proj","model_id":"claude-opus-5-5","last_provider":"claude","running":true,"updated_at":%d,"messages":[{{"from_user":true,"text":"Design header"}},{{"text":"Pick a style."}}]`, home, diri_now_unix())
		if len(ask_a) > 0 do fmt.sbprintf(&b, `,"pending_ask":%s`, ask_a)
		strings.write_string(&b, `},`)
		fmt.sbprintf(&b, `{{"id":"s-b","group_idx":0,"title":"Thread B","cwd":"%s/proj","model_id":"claude-opus-5-5","last_provider":"claude","running":true,"updated_at":%d,"messages":[{{"from_user":true,"text":"Check tests"}},{{"text":"Which suite?"}}]`, home, diri_now_unix() - 30)
		if len(ask_b) > 0 do fmt.sbprintf(&b, `,"pending_ask":%s`, ask_b)
		strings.write_string(&b, `}]}}` + "\n")
		s := strings.to_string(b)
		posix.write(posix.FD(peer), raw_data(s), uint(len(s)))
		sc_settle(4)
	}

	ASK_A :: `{"id":"r-a","provider":"claude","tool_use_id":"tu-a","msg_idx":1,"questions":[{"question":"Which header style?","header":"Style","multiSelect":false,"options":[{"label":"Compact"},{"label":"Tall"}]},{"question":"When should it ship?","header":"Release","multiSelect":false,"options":[{"label":"Today"},{"label":"Tomorrow"}]}]}`
	ASK_B :: `{"id":"r-b","provider":"claude","tool_use_id":"tu-b","msg_idx":1,"questions":[{"question":"Which checks?","header":"Checks","multiSelect":true,"options":[{"label":"Lint"},{"label":"Tests"}]}]}`

	push_two(peer, home, ASK_A, ASK_B)
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle(4)
	_ = ac_drain(peer)

	// Attach img1 + words on Thread A's Q0.
	ac_type("Match ")
	testing.expect(t, composer_add_attachment(&g_app, img1))
	sc_settle(3)
	testing.expect_value(t, len(g_app.composer_attachments), 1)
	testing.expect_value(t, ask_keys_owner(&g_app), Ask_Keys_Owner.None) // composer non-empty -> digits type text

	// Switch to Thread B: Thread A's attachment does NOT leak into Thread B or Thread A's chat draft.
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-b"))
	sc_settle(4)
	testing.expect_value(t, app_active_thread_id(&g_app), "s-b")
	testing.expect_value(t, len(g_app.composer_attachments), 0)
	testing.expect_value(t, ac_composer(), "")
	testing.expect_value(t, thread_draft_preview(&g_app, td_key_make("s-a")), "")
	testing.expect_value(t, thread_draft_attached(&g_app, find_agent_idx_by_id(&g_app, "s-a")), 0)

	// On Thread B (multi-select): pick option 0 ("Lint") + attach img2 (supplementing the pick!).
	ac_type("1")
	testing.expect(t, composer_add_attachment(&g_app, img2))
	sc_settle(3)
	testing.expect_value(t, len(g_app.composer_attachments), 1)

	// Switch back to Thread A -> Thread A restores its exact text and img1!
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle(4)
	testing.expect_value(t, len(g_app.composer_attachments), 1)
	testing.expect_value(t, g_app.composer_attachments[0], img1)
	testing.expect(t, strings.has_prefix(ac_composer(), "Match "), ac_composer())

	// Switch back to Thread B -> Thread B restores its multi-select pick + img2, then submit with ⌘↵!
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-b"))
	sc_settle(4)
	testing.expect_value(t, len(g_app.composer_attachments), 1)
	testing.expect_value(t, g_app.composer_attachments[0], img2)
	sc_key(.Enter, MOD_CMD)
	ans_b := ac_answers(peer)
	testing.expect(t, strings.contains(ans_b, `"thread_id":"s-b"`), ans_b)
	testing.expect(t, strings.contains(ans_b, `"answers":["Lint"]`), ans_b)
	testing.expect(t, strings.contains(ans_b, img2), ans_b)
	testing.expect_value(t, len(g_app.composer_attachments), 0)

	// Switch back to Thread A -> Thread A's Q0 text + img1 are STILL intact!
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle(4)
	testing.expect_value(t, len(g_app.composer_attachments), 1)
	testing.expect_value(t, g_app.composer_attachments[0], img1)

	// Submit Q0 via Enter -> advances to Q1 with clean composer.
	sc_key(.Enter)
	testing.expect_value(t, g_ask_ui.q_index, 1)
	testing.expect_value(t, len(g_app.composer_attachments), 0)
	testing.expect_value(t, ac_composer(), "")

	// On Q1 (single-select): attach img3 ONLY (no extra text), then click option 1 ("Tomorrow") to supplement it!
	testing.expect(t, composer_add_attachment(&g_app, img3))
	sc_settle(3)
	testing.expect_value(t, len(g_app.composer_attachments), 1)
	opt1 := g_ask_ui.hit.opt_r[1]
	sc_frame(Event{kind = .Mouse_Move, x = opt1.x + opt1.w * 0.5, y = opt1.y + opt1.h * 0.5})
	sc_frame(Event{kind = .Mouse_Down, x = opt1.x + opt1.w * 0.5, y = opt1.y + opt1.h * 0.5, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = opt1.x + opt1.w * 0.5, y = opt1.y + opt1.h * 0.5})
	time.sleep(300 * time.Millisecond)
	sc_settle(4)

	ans_a := ac_answers(peer)
	testing.expect(t, strings.contains(ans_a, `"thread_id":"s-a"`), ans_a)
	testing.expect(t, strings.contains(ans_a, `"answers":["Match [Image 1]","Tomorrow"]`), ans_a)
	testing.expect(t, strings.contains(ans_a, img1) && strings.contains(ans_a, img3), ans_a)
	testing.expect_value(t, len(g_app.composer_attachments), 0)
	testing.expect_value(t, ac_composer(), "")
}

// 5. Strict zero-leak check across ask attachment structs, JSON serialization, and state cleanup.
@(test)
test_ask_attachments_zero_leaks :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	ta := mem.tracking_allocator(&track)

	{
		context.allocator = ta

		// Store_State with Message_Ask_Answer attachments write + parse + destroy.
		s: Store_State
		store_state_init(&s)
		append(&s.threads, Store_Thread{id = strings.clone("t-leak"), title = strings.clone("Leak")})
		th := &s.threads[0]
		append(&th.messages, Store_Message{text = strings.clone("Which one?")})
		atts := make([dynamic]string, 0, 2)
		append(&atts, strings.clone("/tmp/a.png"), strings.clone("/tmp/b.pdf"))
		append(&th.messages[0].asked, Message_Ask_Answer{
			header      = strings.clone("Design"),
			question    = strings.clone("Which layout?"),
			answer      = strings.clone("Match [Image 1]"),
			attachments = atts,
			step        = 1,
		})

		sb: strings.Builder
		strings.builder_init(&sb)
		store_state_write_json(&sb, &s, true)
		s2: Store_State
		store_state_init(&s2)
		testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(sb), &s2))
		testing.expect_value(t, len(s2.threads[0].messages[0].asked[0].attachments), 2)
		strings.builder_destroy(&sb)
		store_state_destroy(&s2)
		store_state_destroy(&s)

		// Wire helpers allocated into tracking allocator and freed cleanly.
		qs := make([dynamic]Agent_Question, 0, 1)
		append(&qs, Agent_Question{header = strings.clone("H"), question = strings.clone("Q?")})
		p := Pending_Ask{id = strings.clone("r1"), tool_use_id = strings.clone("tu1"), questions = qs}
		pa := [1][]string{{"/tmp/shot.png"}}
		pairs := ask_pair_answers(&p, {"Use this"}, pa[:], ta)
		w_cl := ask_claude_allow_answers(p.id, p.tool_use_id, `[]`, pairs, ta)
		w_cx := ask_codex_answer_prompt(pairs, true, ta)
		delete(w_cl)
		delete(w_cx)
		for &pr in pairs do delete(pr.attachments)
		delete(pairs)
		pending_ask_destroy(&p)
	}

	testing.expect_value(t, len(track.bad_free_array), 0)
	testing.expect_value(t, len(track.allocation_map), 0)
}

// 6. Real 2x Retina headless Metal screenshots (dark + light) showing:
//    - Active AskUserQuestion card with a pasted screenshot thumbnail + removable 'x' badge
//    - Answered question row in chat history with neat compact thumbnail
//    - Clean active AskUserQuestion card with no attachment (verifying zero extra chrome)
//    Run with DIRI_ASK_ATT_PNG=<out_dir> to emit PNGs.
@(test)
test_ask_attachments_visual_render :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/ask-att-vis-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/app", home))
	defer {wl_remove_tree(home); delete(home)}

	png_out, has_png := os.lookup_env("DIRI_ASK_ATT_PNG", context.allocator)
	g_sc.png = has_png ? png_out : ""
	defer {
		g_sc.png = ""
		if has_png do delete(png_out)
	}

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	peer: i32 = -1
	defer {
		ac_disconnect(&g_app.client, peer)
		diri_os_wake_owner_only(false)
		ask_ui_reset(&g_ask_ui)
		ask_ui_saved_clear_all()
		composer_clear_attachments(&g_app)
		field_clear(&g_app.composer_field)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.dark_mode = true
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return
	peer = ac_connect(&g_app.client)
	if !testing.expect(t, peer >= 0, "socketpair") do return

	// Use a real crisp UI screenshot from docs/images so the thumbnail shows real pixels.
	shot_path := fmt.aprintf("%s/../../docs/images/status-diagnostics.png", #directory)
	if !os.exists(shot_path) {
		delete(shot_path)
		shot_path = fmt.aprintf("%s/app/screenshot.png", home)
		_ = os.write_entire_file(shot_path, ask_att_make_png())
	}
	defer delete(shot_path)

	wait_thumb :: proc(path: string) {
		cp := strings.clone_to_cstring(path, context.temp_allocator)
		for _ in 0 ..< 80 {
			sc_frame()
			if diri_os_image_slot(cp, nil, nil, nil, nil, nil, nil) == 1 do break
			time.sleep(10 * time.Millisecond)
		}
		sc_settle(6)
	}

	// Push active AskUserQuestion state with realistic diagnostics popover thread context.
	ask_q := `{"question":"Which layout should the diagnostics popover use?","header":"Diagnostics layout","multiSelect":false,"options":[{"label":"Compact summary","description":"Status badge and key metrics in one column"},{"label":"Detailed table","description":"Expandable rows with full latency breakdown"},{"label":"Match attached mockup","description":"Follow the visual reference you share"}]}`
	{
		sb_act := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb_act, `{{"ev":"state","state":{{"groups":[{{"name":"diri","path":"%s/app"}}],"threads":[{{"id":"s-a","group_idx":0,"title":"Diagnostics popover","cwd":"%s/app","model_id":"claude-opus-5-5","last_provider":"claude","running":true,"updated_at":%d,"messages":[{{"from_user":true,"text":"Redesign the diagnostics popover layout"}},{{"text":"Before updating the popover, I want to confirm which layout direction you prefer."}}],"pending_ask":{{"id":"vis-1","provider":"claude","tool_use_id":"tu-vis","msg_idx":1,"questions":[%s]}}}}]}}}` + "\n", home, home, diri_now_unix(), ask_q)
		s_act := strings.to_string(sb_act)
		posix.write(posix.FD(peer), raw_data(s_act), uint(len(s_act)))
		sc_settle(6)
	}
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle(8)

	// Shot 5 (clean baseline): no attachment -> zero extra chrome.
	g_app.dark_mode = true
	sc_settle(6)
	sc_shot("05-ask-clean-no-att-dark")

	// Attach screenshot + concise custom answer.
	ac_type("Match this spacing and divider ")
	testing.expect(t, composer_add_attachment(&g_app, shot_path))
	wait_thumb(shot_path)
	testing.expect_value(t, len(g_app.composer_attachments), 1)
	testing.expect(t, g_ask_ui.hit.card_r.h > 0, "question card rendered")

	// Shots 1 & 2: Active AskUserQuestion card with pasted screenshot thumbnail (Dark + Light).
	g_app.dark_mode = true
	sc_settle(6)
	sc_shot("01-ask-active-dark")

	g_app.dark_mode = false
	sc_settle(6)
	sc_shot("02-ask-active-light")

	// Shots 3 & 4: Answered state in chat history showing compact answered row + thumbnail (Dark + Light).
	composer_clear_attachments(&g_app)
	field_clear(&g_app.composer_field)
	ask_ui_reset(&g_ask_ui)

	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"ev":"state","state":{{"groups":[{{"name":"diri","path":"%s/app"}}],"threads":[{{"id":"s-a","group_idx":0,"title":"Diagnostics popover","cwd":"%s/app","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"text":"Redesign the diagnostics popover layout"}},{{"text":"Updated the diagnostics popover to match your screenshot's spacing, 1px hairline divider, and muted caption alignment.","asked":[{{"h":"Diagnostics layout","q":"Which layout should the diagnostics popover use?","a":"Match this spacing and divider [Image 1]","atts":[`, home, home, diri_now_unix())
	json_write_str(&sb, shot_path)
	strings.write_string(&sb, `]}]}]}]}}` + "\n")
	st_line := strings.to_string(sb)
	posix.write(posix.FD(peer), raw_data(st_line), uint(len(st_line)))
	sc_settle(8)
	wait_thumb(shot_path)
	live_after := app_active_store_thread(&g_app)
	testing.expect(t, live_after != nil && !pending_ask_active(&live_after.pending_ask), "answered state cleared pending_ask")
	testing.expect(t, live_after != nil && len(live_after.messages) == 2 && len(live_after.messages[1].asked) == 1 && len(live_after.messages[1].asked[0].attachments) == 1, "answered state has 1 asked row with 1 attachment")

	g_app.dark_mode = true
	sc_settle(6)
	sc_shot("03-ask-answered-dark")

	g_app.dark_mode = false
	sc_settle(6)
	sc_shot("04-ask-answered-light")
}
