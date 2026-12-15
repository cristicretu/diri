package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

OPENCODE_VERBOSE_FIXTURE :: `opencode/big-pickle
{
  "id": "big-pickle",
  "providerID": "opencode",
  "name": "Big Pickle",
  "variants": {}
}
opencode/claude-opus-4-6
{
  "id": "claude-opus-4-6",
  "providerID": "opencode",
  "name": "Claude Opus 4.6",
  "note": "has {braces} inside a string",
  "variants": {
    "low": {"reasoningEffort": "low"},
    "medium": {"reasoningEffort": "medium"},
    "high": {"reasoningEffort": "high"},
    "max": {"reasoningEffort": "max"}
  }
}
anthropic/gpt-5.4
{
  "id": "gpt-5.4",
  "providerID": "anthropic",
  "name": "GPT-5.4",
  "variants": {
    "none": {},
    "low": {},
    "medium": {},
    "high": {},
    "xhigh": {}
  }
}
`

@(test)
test_opencode_models_verbose_and_efforts :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Parse `opencode models --verbose` with variants, empty variants, and braces inside strings.
	old := [?]Acp_Model{{id = "opencode/big-pickle", name = "OpenCode/Big Pickle"}}
	parsed, verbose := acp_models_parse_opencode_verbose(OPENCODE_VERBOSE_FIXTURE, old[:], context.temp_allocator)
	testing.expect(t, verbose, "detected verbose JSON output")
	testing.expect_value(t, len(parsed), 3)
	if len(parsed) == 3 {
		testing.expect_value(t, parsed[0].id, "opencode/big-pickle")
		testing.expect_value(t, parsed[0].name, "opencode/Big Pickle")
		testing.expect(t, parsed[0].efforts == {}, "big-pickle has no variants")

		testing.expect_value(t, parsed[1].id, "opencode/claude-opus-4-6")
		testing.expect_value(t, parsed[1].name, "opencode/Claude Opus 4.6")
		testing.expect(t, parsed[1].efforts == {.Low, .Medium, .High, .Max}, "claude-opus-4-6 variants parsed")

		testing.expect_value(t, parsed[2].id, "anthropic/gpt-5.4")
		testing.expect_value(t, parsed[2].name, "anthropic/GPT-5.4")
		testing.expect(t, parsed[2].efforts == {.Off, .Low, .Medium, .High, .XHigh}, "gpt-5.4 variants parsed")
	}

	// 2. Keep verbose models under a dedicated test agent id + default model from config.
	acp_models_keep_opencode_verbose("opencode-vtest", OPENCODE_VERBOSE_FIXTURE, "opencode/claude-opus-4-6")
	testing.expect(t, acp_model_efforts("acp:opencode-vtest/opencode/claude-opus-4-6") == {.Low, .Medium, .High, .Max})
	testing.expect(t, acp_model_efforts("acp:opencode-vtest/opencode/big-pickle") == {})
	testing.expect(t, acp_model_efforts("acp:opencode-vtest") == {.Low, .Medium, .High, .Max}, "bare agent inherits configured default model's efforts")

	// 3. Preserving efforts when a session/new model list omits per-model variants.
	session_list := [?]Acp_Model{
		{id = "opencode/big-pickle", name = "OpenCode/Big Pickle"},
		{id = "opencode/claude-opus-4-6", name = "OpenCode/Claude Opus 4.6"},
	}
	acp_models_keep("opencode-vtest", session_list[:])
	testing.expect(t, acp_model_efforts("acp:opencode-vtest/opencode/claude-opus-4-6") == {.Low, .Medium, .High, .Max}, "session list keeps verbose efforts")

	// 4. `acp_effort_choice` parsing from OpenCode 1.19.5 configOptions.
	v, _ := json.parse_string(`{"configOptions":[{"id":"model","category":"model","type":"select","currentValue":"opencode/claude-opus-4-6","options":[]},{"id":"effort","name":"Effort","category":"thought_level","type":"select","currentValue":"low","options":[{"value":"low","name":"Low"},{"value":"medium","name":"Medium"},{"value":"high","name":"High"},{"value":"max","name":"Max"},{"value":"default","name":"Default"}]}]}`, allocator = context.temp_allocator)
	ec := acp_effort_choice(v.(json.Object))
	testing.expect_value(t, ec.option, "effort")
	testing.expect_value(t, ec.current, "low")
	testing.expect(t, ec.efforts == {.Low, .Medium, .High, .Max})

	// 5. `opencode_config_default_model` reads opencode.json cleanly.
	tmp := fmt.tprintf("%s/diri-oc-cfg-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid(), diri_now_unix())
	_ = os.make_directory_all(fmt.tprintf("%s/.config/opencode", tmp))
	defer os.remove_all(tmp)
	_ = os.write_entire_file(fmt.tprintf("%s/.config/opencode/opencode.json", tmp), `{"model":"opencode/claude-opus-4-6"}`)
	testing.expect_value(t, opencode_config_default_model(tmp), "opencode/claude-opus-4-6")

	// 6. Plain line fallback (older opencode CLI without --verbose).
	acp_models_keep_opencode_verbose("opencode-plain", "opencode/alpha\nopencode/beta\n")
	testing.expect_value(t, len(acp_models("opencode-plain")), 2)
}

@(test)
test_opencode_acp_sends_effort_config_option :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := fmt.tprintf("%s/diri-oc-eff-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid(), diri_now_unix())
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	src, rerr := os.read_entire_file_from_path(fmt.tprintf("%s/testdata/fake_acp_agent.py", #directory), context.temp_allocator)
	if !testing.expect(t, rerr == nil, "fake_acp_agent.py") do return
	_ = os.write_entire_file(fmt.tprintf("%s/fake_acp_agent.py", dir), src)
	log := fmt.tprintf("%s/wire.jsonl", dir)
	wrapper := fmt.tprintf("%s/opencode", dir)
	_ = os.write_entire_file(wrapper, fmt.tprintf(
		"#!/bin/sh\nACP_FAKE_MODELS='opencode/big-pickle opencode/claude-opus-4-6' ACP_FAKE_EFFORTS='low medium high max' ACP_FAKE_LOG='%s' exec /usr/bin/python3 '%s/fake_acp_agent.py'\n",
		log, dir,
	))
	_ = os.chmod(wrapper, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()

	d: Daemon
	d.state.threads = make([dynamic]Store_Thread)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-oc-eff"), kind = strings.clone("chat"), model_id = strings.clone("acp:opencode/opencode/claude-opus-4-6")})
	defer {
		for &j in d.jobs {
			acp_run_free(&j)
			if j.stdin_fd > 0 do diri_fd_close(j.stdin_fd)
			if j.stdout_fd > 0 do diri_fd_close(j.stdout_fd)
			if j.stderr_fd > 0 do diri_fd_close(j.stderr_fd)
		}
		delete(d.jobs)
		store_state_destroy(&d.state)
	}

	run_turn :: proc(d: ^Daemon, eff: Effort_Level, prompt: string) {
		th := &d.state.threads[0]
		spec := model_spec_by_id("acp:opencode/opencode/claude-opus-4-6")
		spec.effort = eff
		argv := build_provider_argv(spec, "", prompt)
		pid, in_fd, out_fd, err_fd: i32 = -1, -1, -1, -1
		if diri_proc_spawn_argv_stdin(raw_data(argv), cstring("/tmp"), &pid, &in_fd, &out_fd, &err_fd) != 0 do return
		append(&th.messages, Store_Message{from_user = false, model_id = strings.clone(spec.id), text = strings.clone("")})
		th.running = true
		append(&d.jobs, Daemon_Job{
			thread_id = strings.clone(th.id), msg_idx = len(th.messages) - 1, provider = .Acp,
			model_id = strings.clone(spec.id), pid = pid, stdin_fd = in_fd, stdout_fd = out_fd, stderr_fd = err_fd,
		})
		acp_job_begin(d, &d.jobs[len(d.jobs) - 1], prompt, "", "/tmp", eff)
		deadline := time.tick_now()
		for len(d.jobs) > 0 && time.duration_seconds(time.tick_since(deadline)) < 5 {
			daemon_poll_jobs(d)
			time.sleep(5 * time.Millisecond)
		}
	}

	// Turn 1: High effort -> sets model first, learns thought_level from response, then sets effort="high".
	run_turn(&d, .High, "hello high")
	testing.expect_value(t, d.state.threads[0].last_error, "")
	testing.expect_value(t, d.state.threads[0].messages[0].text, "hello high")
	raw1, _ := os.read_entire_file_from_path(log, context.temp_allocator)
	wire1 := string(raw1)
	m_pos := strings.index(wire1, `"value":"opencode/claude-opus-4-6"`)
	e_pos := strings.index(wire1, `"configId":"effort"`)
	p_pos := strings.index(wire1, `"method":"session/prompt"`)
	testing.expect(t, m_pos > 0 && e_pos > m_pos && p_pos > e_pos, fmt.tprintf("model -> effort -> prompt order: %s", wire1))
	testing.expect(t, strings.contains(wire1, `"value":"high"`), wire1)
	testing.expect(t, acp_model_efforts("acp:opencode/opencode/claude-opus-4-6") == {.Low, .Medium, .High, .Max}, "efforts learned from live response")

	// Turn 2: Default effort -> must NOT send effort configOption.
	_ = os.write_entire_file(log, "")
	run_turn(&d, .Default, "hello default")
	testing.expect_value(t, d.state.threads[0].last_error, "")
	raw2, _ := os.read_entire_file_from_path(log, context.temp_allocator)
	wire2 := string(raw2)
	testing.expect(t, !strings.contains(wire2, `"configId":"effort"`), fmt.tprintf("Default sends no effort: %s", wire2))
}

@(private = "file")
oc_test_create_db :: proc(path: string) -> (Sqlite3, bool) {
	db, ok := search_db_open(path)
	if !ok do return nil, false
	schema_ok := sq_exec(db, `
		CREATE TABLE session (
			id TEXT PRIMARY KEY,
			project_id TEXT NOT NULL DEFAULT 'proj_1',
			parent_id TEXT,
			directory TEXT NOT NULL,
			title TEXT NOT NULL,
			time_created INTEGER NOT NULL,
			time_updated INTEGER NOT NULL,
			time_archived INTEGER
		);
		CREATE TABLE message (
			id TEXT PRIMARY KEY,
			session_id TEXT NOT NULL,
			time_created INTEGER NOT NULL,
			time_updated INTEGER NOT NULL,
			data TEXT NOT NULL
		);
		CREATE TABLE part (
			id TEXT PRIMARY KEY,
			message_id TEXT NOT NULL,
			session_id TEXT NOT NULL,
			time_created INTEGER NOT NULL,
			time_updated INTEGER NOT NULL,
			data TEXT NOT NULL
		);
	`)
	if !schema_ok {
		search_db_close(db)
		return nil, false
	}
	return db, true
}

@(test)
test_opencode_history_index_search_and_resume :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := fmt.tprintf("%s/../build/test-homes/oc-hist-%d-%d", #directory, os.get_pid(), diri_now_unix())
	oc_dir := fmt.tprintf("%s/.local/share/opencode", home)
	proj_dir := fmt.tprintf("%s/code/widget", home)
	_ = os.make_directory_all(oc_dir)
	_ = os.make_directory_all(proj_dir)
	defer os.remove_all(home)

	oc_db_path := fmt.tprintf("%s/opencode.db", oc_dir)
	oc, ok := oc_test_create_db(oc_db_path)
	if !testing.expect(t, ok, "create scratch opencode.db") do return

	now_ms := diri_now_unix() * 1000
	// Session 1: titled top-level session with user + assistant + synthetic + tool parts
	_ = sq_run(oc, "INSERT INTO session(id, directory, title, time_created, time_updated) VALUES(?,?,?,?,?)",
		"ses_oc_main1", proj_dir, "Fix menu triangle hover", now_ms - 600_000, now_ms - 120_000)
	_ = sq_run(oc, "INSERT INTO message(id, session_id, time_created, time_updated, data) VALUES(?,?,?,?,?)",
		"msg_u1", "ses_oc_main1", now_ms - 600_000, now_ms - 600_000,
		`{"role":"user","time":{"created":1790000001000},"model":{"providerID":"opencode","modelID":"claude-opus-4-6"}}`)
	_ = sq_run(oc, "INSERT INTO part(id, message_id, session_id, time_created, time_updated, data) VALUES(?,?,?,?,?,?)",
		"prt_u1_syn", "msg_u1", "ses_oc_main1", now_ms - 600_000, now_ms - 600_000,
		`{"type":"text","synthetic":true,"text":"system injected context"}`)
	_ = sq_run(oc, "INSERT INTO part(id, message_id, session_id, time_created, time_updated, data) VALUES(?,?,?,?,?,?)",
		"prt_u1_txt", "msg_u1", "ses_oc_main1", now_ms - 599_000, now_ms - 599_000,
		`{"type":"text","text":"investigate the falcon submenu hover bug"}`)
	_ = sq_run(oc, "INSERT INTO message(id, session_id, time_created, time_updated, data) VALUES(?,?,?,?,?)",
		"msg_a1", "ses_oc_main1", now_ms - 500_000, now_ms - 500_000,
		`{"role":"assistant","providerID":"opencode","modelID":"claude-opus-4-6"}`)
	_ = sq_run(oc, "INSERT INTO part(id, message_id, session_id, time_created, time_updated, data) VALUES(?,?,?,?,?,?)",
		"prt_a1_tool", "msg_a1", "ses_oc_main1", now_ms - 500_000, now_ms - 500_000,
		`{"type":"tool","tool":"read"}`)
	_ = sq_run(oc, "INSERT INTO part(id, message_id, session_id, time_created, time_updated, data) VALUES(?,?,?,?,?,?)",
		"prt_a1_txt", "msg_a1", "ses_oc_main1", now_ms - 499_000, now_ms - 499_000,
		`{"type":"text","text":"Found the submenu polygon threshold."}`)

	// Session 2: untitled ("New session - ...") -> title falls back to first user prompt
	_ = sq_run(oc, "INSERT INTO session(id, directory, title, time_created, time_updated) VALUES(?,?,?,?,?)",
		"ses_oc_new2", proj_dir, "New session - 2026-12-15T10:00:00.000Z", now_ms - 300_000, now_ms - 60_000)
	_ = sq_run(oc, "INSERT INTO message(id, session_id, time_created, time_updated, data) VALUES(?,?,?,?,?)",
		"msg_u2", "ses_oc_new2", now_ms - 300_000, now_ms - 300_000, `{"role":"user"}`)
	_ = sq_run(oc, "INSERT INTO part(id, message_id, session_id, time_created, time_updated, data) VALUES(?,?,?,?,?,?)",
		"prt_u2", "msg_u2", "ses_oc_new2", now_ms - 300_000, now_ms - 300_000, `{"type":"text","text":"add sparrow metrics dashboard"}`)

	// Session 3: subagent child (parent_id != NULL) -> must be skipped
	_ = sq_run(oc, "INSERT INTO session(id, parent_id, directory, title, time_created, time_updated) VALUES(?,?,?,?,?,?)",
		"ses_oc_child", "ses_oc_main1", proj_dir, "Subagent", now_ms - 400_000, now_ms - 400_000)
	_ = sq_run(oc, "INSERT INTO message(id, session_id, time_created, time_updated, data) VALUES(?,?,?,?,?)",
		"msg_c", "ses_oc_child", now_ms - 400_000, now_ms - 400_000, `{"role":"user"}`)
	_ = sq_run(oc, "INSERT INTO part(id, message_id, session_id, time_created, time_updated, data) VALUES(?,?,?,?,?,?)",
		"prt_c", "msg_c", "ses_oc_child", now_ms - 400_000, now_ms - 400_000, `{"type":"text","text":"child secret prompt"}`)

	// Session 4: archived -> must be skipped
	_ = sq_run(oc, "INSERT INTO session(id, directory, title, time_created, time_updated, time_archived) VALUES(?,?,?,?,?,?)",
		"ses_oc_arch", proj_dir, "Archived one", now_ms - 500_000, now_ms - 500_000, now_ms - 10_000)
	_ = sq_run(oc, "INSERT INTO message(id, session_id, time_created, time_updated, data) VALUES(?,?,?,?,?)",
		"msg_ar", "ses_oc_arch", now_ms - 500_000, now_ms - 500_000, `{"role":"user"}`)
	_ = sq_run(oc, "INSERT INTO part(id, message_id, session_id, time_created, time_updated, data) VALUES(?,?,?,?,?,?)",
		"prt_ar", "msg_ar", "ses_oc_arch", now_ms - 500_000, now_ms - 500_000, `{"type":"text","text":"archived zebra prompt"}`)

	// Session 5: empty session (0 messages) -> must be skipped
	_ = sq_run(oc, "INSERT INTO session(id, directory, title, time_created, time_updated) VALUES(?,?,?,?,?)",
		"ses_oc_empty", proj_dir, "New session - 2026-12-15T11:00:00.000Z", now_ms - 50_000, now_ms - 50_000)

	// Index into search.sqlite
	sdb, sok := search_db_open(fmt.tprintf("%s/search.sqlite", home))
	if !testing.expect(t, sok, "open search.sqlite") do return
	defer search_db_close(sdb)
	defer search_db_close(oc)

	st1 := search_index_transcripts(sdb, home)
	testing.expect_value(t, st1.files_parsed, 1)
	testing.expect_value(t, st1.prompts_added, 2) // falcon + sparrow (synthetic/child/archived/empty skipped)

	// Search by message text
	res: Search_Results
	search_db_query(sdb, "falcon", &res)
	testing.expect_value(t, res.older_count, 1)
	if res.older_count == 1 {
		h := &res.older[0]
		testing.expect_value(t, hit_key(h), "ses_oc_main1")
		testing.expect_value(t, h.source, SRC_OPENCODE)
		testing.expect_value(t, hit_title(h), "Fix menu triangle hover")
		testing.expect_value(t, hit_cwd(h), proj_dir)
		testing.expect(t, h.resumable)
	}
	// Synthetic / subagent / archived must NOT appear
	search_db_query(sdb, "injected", &res)
	testing.expect_value(t, res.older_count, 0)
	search_db_query(sdb, "child secret", &res)
	testing.expect_value(t, res.older_count, 0)
	search_db_query(sdb, "zebra", &res)
	testing.expect_value(t, res.older_count, 0)

	// Incremental skip when DB unchanged
	st2 := search_index_transcripts(sdb, home)
	testing.expect_value(t, st2.files_parsed, 0)

	// WAL write invalidates stamp and indexes new session
	_ = sq_run(oc, "INSERT INTO session(id, directory, title, time_created, time_updated) VALUES(?,?,?,?,?)",
		"ses_oc_wal3", proj_dir, "Kestrel build fix", now_ms, now_ms)
	_ = sq_run(oc, "INSERT INTO message(id, session_id, time_created, time_updated, data) VALUES(?,?,?,?,?)",
		"msg_u3", "ses_oc_wal3", now_ms, now_ms, `{"role":"user"}`)
	_ = sq_run(oc, "INSERT INTO part(id, message_id, session_id, time_created, time_updated, data) VALUES(?,?,?,?,?,?)",
		"prt_u3", "msg_u3", "ses_oc_wal3", now_ms, now_ms, `{"type":"text","text":"debug kestrel linker flag"}`)
	st3 := search_index_transcripts(sdb, home)
	testing.expect_value(t, st3.files_parsed, 1)
	testing.expect_value(t, st3.prompts_added, 1)

	// History rows (⌘Y)
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	tr_rows := make([dynamic]Hist_Row, context.temp_allocator)
	ls := history_load_transcript_rows(sdb, sdb, nil, &tr_rows, virtual.arena_allocator(&arena))
	testing.expect_value(t, ls.by_source[SRC_OPENCODE], 3)
	testing.expect_value(t, len(tr_rows), 3)
	found_main := false
	for &r in tr_rows {
		testing.expect_value(t, r.agent, Tui_Agent_Kind.OpenCode)
		testing.expect_value(t, r.origin, Hist_Origin.Gui)
		testing.expect(t, r.resumable)
		testing.expect_value(t, history_action_for(&r, false), Hist_Action.Resume_Chat)
		testing.expect_value(t, history_action_for(&r, true), Hist_Action.Resume_Terminal)
		argv := history_resume_argv(&r)
		testing.expect(t, len(argv) == 3 && argv[0] == "opencode" && argv[1] == "-s" && argv[2] == r.sid, "opencode -s <sid>")
		if r.sid == "ses_oc_main1" do found_main = true
		if r.sid == "ses_oc_new2" do testing.expect_value(t, r.title, "add sparrow metrics dashboard") // placeholder title skipped
	}
	testing.expect(t, found_main)

	// Deduplication against live Diri OpenCode chat
	th_live := Store_Thread{id = "t-live-oc", model_id = "acp:opencode/opencode/claude-opus-4-6", acp_agent = "acp:opencode", acp_sid = "ses_oc_main1", title = "Fix menu triangle hover", updated_at = diri_now_unix()}
	testing.expect_value(t, history_thread_agent(&th_live), Tui_Agent_Kind.OpenCode)
	diri_rows := [?]Hist_Row{{kind = .Diri_Chat, origin = .Gui, agent = .OpenCode, key = "t-live-oc", sid = "ses_oc_main1", ts = diri_now_unix()}}
	merged := make([dynamic]Hist_Row, context.temp_allocator)
	history_merge(diri_rows[:], tr_rows[:], &merged)
	testing.expect_value(t, len(merged), 3) // 1 live + 2 not-yet-in-Diri (ses_oc_main1 deduped!)

	// Full conversation import + model extraction
	msgs, cwd, mod := opencode_read_conversation(oc_db_path, "ses_oc_main1", context.temp_allocator)
	testing.expect_value(t, cwd, proj_dir)
	testing.expect_value(t, mod, "acp:opencode/opencode/claude-opus-4-6")
	testing.expect_value(t, len(msgs), 2)
	if len(msgs) == 2 {
		testing.expect(t, msgs[0].from_user && msgs[0].text == "investigate the falcon submenu hover bug")
		testing.expect(t, !msgs[1].from_user && msgs[1].text == "Found the submenu polygon threshold.")
	}

	// Daemon resume_session creates a resumable OpenCode chat thread
	d: Daemon
	defer store_state_destroy(&d.state)
	tid1 := daemon_resume_session_create(&d, "rs-ses_oc_main1", "opencode", "ses_oc_main1", "Fix menu triangle hover", proj_dir, "widget", proj_dir, msgs[:], mod)
	testing.expect_value(t, tid1, "rs-ses_oc_main1")
	testing.expect_value(t, len(d.state.threads), 1)
	if len(d.state.threads) == 1 {
		th := &d.state.threads[0]
		testing.expect_value(t, th.model_id, "acp:opencode/opencode/claude-opus-4-6")
		testing.expect_value(t, th.acp_agent, "acp:opencode")
		testing.expect_value(t, th.acp_sid, "ses_oc_main1")
		testing.expect_value(t, th.last_provider, "acp")
		testing.expect_value(t, len(th.messages), 2)
	}
	// Idempotent on second resume
	tid2 := daemon_resume_session_create(&d, "rs-other", "opencode", "ses_oc_main1", "dup", proj_dir, "widget", proj_dir, msgs[:], mod)
	testing.expect_value(t, tid2, "rs-ses_oc_main1")
	testing.expect_value(t, len(d.state.threads), 1)

	// Discovery / Welcome scan finds OpenCode project + session count
	disc: Discovery_Result
	discovery_init_defaults(&disc)
	scan_opencode_sessions(&disc, home)
	testing.expect_value(t, disc.agents[4].session_count, 3)
	testing.expect_value(t, disc.project_count, 1)
}

@(test)
test_opencode_legacy_json_history :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := fmt.tprintf("%s/diri-oc-leg-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid(), diri_now_unix())
	st_root := fmt.tprintf("%s/.local/share/opencode/storage", home)
	_ = os.make_directory_all(fmt.tprintf("%s/session/proj1", st_root))
	_ = os.make_directory_all(fmt.tprintf("%s/message/ses_leg1", st_root))
	_ = os.make_directory_all(fmt.tprintf("%s/part/msg_1", st_root))
	_ = os.make_directory_all(fmt.tprintf("%s/part/msg_2", st_root))
	defer os.remove_all(home)

	sess_path := fmt.tprintf("%s/session/proj1/ses_leg1.json", st_root)
	_ = os.write_entire_file(sess_path, `{"id":"ses_leg1","directory":"/Users/x/legacy","title":"Legacy pelican fix","time":{"created":1780000000000,"updated":1780000060000}}`)
	_ = os.write_entire_file(fmt.tprintf("%s/message/ses_leg1/msg_1.json", st_root), `{"id":"msg_1","role":"user","time":{"created":1780000000000},"model":{"providerID":"opencode","modelID":"gpt-5.4"}}`)
	_ = os.write_entire_file(fmt.tprintf("%s/part/msg_1/prt_1.json", st_root), `{"type":"text","text":"fix legacy osprey parser"}`)
	_ = os.write_entire_file(fmt.tprintf("%s/message/ses_leg1/msg_2.json", st_root), `{"id":"msg_2","role":"assistant","time":{"created":1780000010000},"providerID":"opencode","modelID":"gpt-5.4"}`)
	_ = os.write_entire_file(fmt.tprintf("%s/part/msg_2/prt_2.json", st_root), `{"type":"text","text":"Patched the osprey parser."}`)

	sdb, ok := search_db_open(fmt.tprintf("%s/search.sqlite", home))
	if !testing.expect(t, ok) do return
	defer search_db_close(sdb)
	st := search_index_transcripts(sdb, home)
	testing.expect_value(t, st.prompts_added, 1)
	res: Search_Results
	search_db_query(sdb, "osprey", &res)
	testing.expect_value(t, res.older_count, 1)
	if res.older_count == 1 {
		testing.expect_value(t, res.older[0].source, SRC_OPENCODE)
		testing.expect_value(t, hit_title(&res.older[0]), "Legacy pelican fix")
	}
	msgs, cwd, mod := opencode_read_conversation(sess_path, "ses_leg1", context.temp_allocator)
	testing.expect_value(t, cwd, "/Users/x/legacy")
	testing.expect_value(t, mod, "acp:opencode/opencode/gpt-5.4")
	testing.expect_value(t, len(msgs), 2)
}

// Visual verification frames (headless Metal) for OpenCode reasoning effort in the model picker
// and synced OpenCode sessions in ⌘Y History. Set DIRI_OPENCODE_PNG=<dir> to write Retina PNGs.
@(test)
test_opencode_visual_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/opencode-visual-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/bin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/.local/share/opencode", home))
	proj := fmt.aprintf("%s/code/anara", home)
	_ = os.make_directory_all(proj)
	defer {wl_remove_tree(home); delete(home); delete(proj)}

	// Fake installed opencode binary so OpenCode appears in the model picker
	oc_bin := fmt.tprintf("%s/bin/opencode", home)
	_ = os.write_entire_file(oc_bin, "#!/bin/sh\n")
	_ = os.chmod(oc_bin, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})

	// Seed realistic OpenCode SQLite sessions in scratch HOME
	oc_db := fmt.tprintf("%s/.local/share/opencode/opencode.db", home)
	if oc, oc_ok := oc_test_create_db(oc_db); oc_ok {
		now_ms := diri_now_unix() * 1000
		_ = sq_run(oc, "INSERT INTO session(id, directory, title, time_created, time_updated) VALUES(?,?,?,?,?)",
			"ses_vis_1", proj, "Dropdown submenu triangle rule hover fix", now_ms - 1_800_000, now_ms - 900_000)
		_ = sq_run(oc, "INSERT INTO message(id, session_id, time_created, time_updated, data) VALUES(?,?,?,?,?)",
			"m1", "ses_vis_1", now_ms - 1_800_000, now_ms - 1_800_000, `{"role":"user","model":{"providerID":"opencode","modelID":"claude-opus-4-6"}}`)
		_ = sq_run(oc, "INSERT INTO part(id, message_id, session_id, time_created, time_updated, data) VALUES(?,?,?,?,?,?)",
			"p1", "m1", "ses_vis_1", now_ms - 1_800_000, now_ms - 1_800_000, `{"type":"text","text":"Fix submenu triangle rule hover"}`)

		_ = sq_run(oc, "INSERT INTO session(id, directory, title, time_created, time_updated) VALUES(?,?,?,?,?)",
			"ses_vis_2", proj, "PDF viewer zoom persistence fix", now_ms - 7_200_000, now_ms - 3_600_000)
		_ = sq_run(oc, "INSERT INTO message(id, session_id, time_created, time_updated, data) VALUES(?,?,?,?,?)",
			"m2", "ses_vis_2", now_ms - 7_200_000, now_ms - 7_200_000, `{"role":"user","model":{"providerID":"opencode","modelID":"gpt-5.4"}}`)
		_ = sq_run(oc, "INSERT INTO part(id, message_id, session_id, time_created, time_updated, data) VALUES(?,?,?,?,?,?)",
			"p2", "m2", "ses_vis_2", now_ms - 7_200_000, now_ms - 7_200_000, `{"type":"text","text":"Persist PDF zoom across reloads"}`)
		search_db_close(oc)
	}

	png, has_png := os.lookup_env("DIRI_OPENCODE_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	bin := fmt.aprintf("%s/bin", home)
	defer delete(bin)
	acp_test_lock_dirs(bin)
	defer acp_test_unlock_dirs()
	// Seed realistic OpenCode models under the ACP test lock so parallel ACP tests cannot race on "opencode".
	acp_models_keep_opencode_verbose("opencode", OPENCODE_VERBOSE_FIXTURE, "opencode/claude-opus-4-6")
	prev_eff := effort_selected(.Acp)
	defer {
		effort_select(.Acp, prev_eff)
		history_close()
		g_hist.tr_loaded = false
		clear(&g_hist.tr_rows)
		g_acp_search_dirs_override = nil
		_ = models_reload_acp()
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return
	_ = models_reload_acp()

	open_picker :: proc() {
		g_app.beh.overlay_count = 0
		_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_MODE_MENU, kind = .Dropdown, roving_count = i32(len(model_catalog_slice())), roving_index = i32(model_row_by_id(model_selected_id()))})
		model_picker_open_reset(&g_app)
		sc_settle()
	}
	popup :: proc() -> Rect {
		top, _ := behavior_top_overlay(&g_app.beh)
		return top.bounds
	}
	typed :: proc(s: string) {
		ev := Event{kind = .Text, text_len = i32(len(s))}
		copy(ev.text[:], s)
		sc_frame(ev)
		sc_settle(3)
	}

	// Select OpenCode's Claude Opus 4.6 and High effort
	model_select_id(&g_app, "acp:opencode/opencode/claude-opus-4-6")
	effort_select(.Acp, .High)
	testing.expect_value(t, model_trigger_label(model_current(&g_app)), "Claude Opus 4.6 · High")

	// 1. Model picker open inside OpenCode with Intelligence slider visible + hover preview
	open_picker()
	cat := model_catalog_slice()
	tr := model_picker_slider_rect(popup(), cat)
	if !testing.expect(t, tr.w > 0, "OpenCode model shows Intelligence slider") do return
	// Hover over the slider to show step dots + preview bubble for Max
	sc_frame(Event{kind = .Mouse_Move, x = tr.x + tr.w - 8, y = tr.y + tr.h * 0.5})
	sc_settle(20)
	sc_shot("01-picker-slider-dark")

	// Click on the right end -> selects Max
	sc_frame(Event{kind = .Mouse_Down, x = tr.x + tr.w - 8, y = tr.y + tr.h * 0.5, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = tr.x + tr.w - 8, y = tr.y + tr.h * 0.5})
	sc_settle(20)
	testing.expect_value(t, effort_selected(.Acp), Effort_Level.Max)
	testing.expect_value(t, model_trigger_label(model_current(&g_app)), "Claude Opus 4.6 · Max")

	// Reset to High for Light mode comparison
	effort_select(.Acp, .High)
	g_app.dark_mode = false
	open_picker()
	tr_l := model_picker_slider_rect(popup(), cat)
	sc_frame(Event{kind = .Mouse_Move, x = tr_l.x + tr_l.w - 8, y = tr_l.y + tr_l.h * 0.5})
	sc_settle(20)
	sc_shot("02-picker-slider-light")

	// 2. Search "gpt xhigh" across providers -> OpenCode GPT-5.4 shows Extra high tag and applies it on Enter
	g_app.dark_mode = true
	open_picker()
	sc_key(.Left) // back to all providers
	typed("gpt-5.4 xhigh")
	sc_settle(10)
	sc_shot("03-search-level-dark")
	sc_key(.Enter)
	sc_settle(10)
	testing.expect_value(t, model_selected_id(), "acp:opencode/anthropic/gpt-5.4")
	testing.expect_value(t, effort_selected(.Acp), Effort_Level.XHigh)
	testing.expect_value(t, model_trigger_label(model_current(&g_app)), "GPT-5.4 · Extra high")

	// 3. Closed picker: composer pill with OpenCode icon + Claude Opus 4.6 · High
	model_select_id(&g_app, "acp:opencode/opencode/claude-opus-4-6")
	effort_select(.Acp, .High)
	g_app.beh.overlay_count = 0
	sc_settle(15)
	sc_shot("04-composer-dark")
	g_app.dark_mode = false
	sc_settle(15)
	sc_shot("05-composer-light")
	g_app.dark_mode = true

	// 4. ⌘Y Session History showing synced OpenCode sessions from opencode.db
	sdb, sok := search_db_open(fmt.tprintf("%s/search.sqlite", home))
	if !testing.expect(t, sok) do return
	defer search_db_close(sdb)
	_ = search_index_transcripts(sdb, home)

	if g_hist.tr_arena != nil do hist_arena_free(g_hist.tr_arena)
	g_hist.tr_arena = hist_arena_new()
	clear(&g_hist.tr_rows)
	_ = history_load_transcript_rows(sdb, sdb, nil, &g_hist.tr_rows, virtual.arena_allocator(g_hist.tr_arena))
	g_hist.tr_loaded = true
	g_hist.home = home

	history_open(&g_app)
	sc_settle(20)
	// Select the first OpenCode transcript row so the "Open chat" action hint shows
	for it, idx in g_hist.view.items {
		if g_hist.rows[it.row].source == SRC_OPENCODE {
			g_hist.sel = idx
			break
		}
	}
	sc_settle(15)
	sc_shot("06-history-opencode-dark")
	g_app.dark_mode = false
	sc_settle(15)
	sc_shot("07-history-opencode-light")
}
