package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
search_test_dir :: proc(tag: string) -> string {
	base, _ := os.temp_directory(context.temp_allocator)
	if len(base) == 0 do base = "/tmp"
	dir := fmt.tprintf("%s/diri-search-%s-%d", strings.trim_right(base, "/"), tag, time.now()._nsec)
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
search_test_write :: proc(path, content: string) {
	if slash := strings.last_index_byte(path, '/'); slash > 0 do _ = os.make_directory_all(path[:slash])
	_ = os.write_entire_file_from_string(path, content)
}

@(private = "file")
search_test_append :: proc(path, content: string) {
	f, err := os.open(path, {.Write, .Append})
	if err != nil do return
	defer os.close(f)
	_, _ = os.write(f, transmute([]u8)content)
}

@(private = "file")
hit_has_highlight :: proc(h: ^Search_Hit, word: string) -> bool {
	snip := hit_snip(h)
	for i in 0 ..< h.hl_count {
		r := h.hl[i]
		if strings.to_lower(snip[r[0]:r[1]], context.temp_allocator) == strings.to_lower(word, context.temp_allocator) do return true
	}
	return false
}

@(test)
test_search_index_query_and_snippet :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := search_test_dir("query")
	defer os.remove_all(dir)
	db, ok := search_db_open(fmt.tprintf("%s/search.sqlite", dir))
	testing.expect(t, ok)
	defer search_db_close(db)

	msgs := []Search_Msg_In{
		{text = "Can you fix the flaky deploy script?", from_user = true},
		{text = "Sure. The **Deploy** step races the `migrate` job; I moved it after the health check.", from_user = false},
		{text = "Unrelated: what is for lunch", from_user = true},
	}
	search_db_index_thread(db, "t-1", "Deploy fixes", 0, msgs, 3, len(msgs[2].text), 1_700_000_000)
	search_db_index_thread(db, "t-2", "Other", 0, []Search_Msg_In{{text = "nothing relevant here", from_user = true}}, 1, 21, 1_700_000_100)

	res: Search_Results
	search_db_query(db, "deploy", &res)
	testing.expect_value(t, res.msg_count, 2)
	testing.expect_value(t, res.older_count, 0)
	for i in 0 ..< res.msg_count {
		h := &res.msgs[i]
		testing.expect_value(t, hit_key(h), "t-1")
		testing.expect_value(t, hit_title(h), "Deploy fixes")
		testing.expect(t, hit_has_highlight(h, "deploy"), "match highlighted")
		testing.expect(t, !strings.contains(hit_snip(h), "`"), "code marks dropped")
	}

	// Case-insensitive, multi-word AND, and a short word narrows via LIKE.
	search_db_query(db, "MIGRATE health", &res)
	testing.expect_value(t, res.msg_count, 1)
	testing.expect_value(t, res.msgs[0].idx, 1)
	search_db_query(db, "deploy I", &res)
	testing.expect_value(t, res.msg_count, 2)
	search_db_query(db, "deploy zz", &res)
	testing.expect_value(t, res.msg_count, 0)
	// A word-start match outranks a newer mid-word one.
	search_db_index_thread(db, "t-3", "Coding", 0, []Search_Msg_In{{text = "decoding the stream", from_user = true}}, 1, 19, 1_800_000_000)
	search_db_index_thread(db, "t-4", "Older", 0, []Search_Msg_In{{text = "code review notes", from_user = true}}, 1, 17, 1_600_000_000)
	search_db_query(db, "cod", &res)
	testing.expect_value(t, res.msg_count, 2)
	testing.expect_value(t, hit_key(&res.msgs[0]), "t-4")
	// No 3+ character token: nothing to search.
	search_db_query(db, "de", &res)
	testing.expect_value(t, res.msg_count, 0)
	// Quotes in a query cannot break the FTS expression.
	search_db_query(db, `"deploy`, &res)
	testing.expect_value(t, res.msg_count, 0)
}

@(test)
test_search_incremental_thread_updates :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := search_test_dir("incr")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/search.sqlite", dir)
	db, ok := search_db_open(path)
	testing.expect(t, ok)

	search_db_index_thread(db, "t-9", "Thread", 0, []Search_Msg_In{{text = "first question", from_user = true}, {text = "partial answ", from_user = false}}, 2, 12, 100)
	// The streamed reply finished: re-index from the last message on.
	search_db_index_thread(db, "t-9", "Thread renamed", 1, []Search_Msg_In{{text = "complete answer about pelicans", from_user = false}}, 2, 30, 200)
	res: Search_Results
	search_db_query(db, "partial answ", &res)
	testing.expect_value(t, res.msg_count, 0)
	search_db_query(db, "pelicans", &res)
	testing.expect_value(t, res.msg_count, 1)
	testing.expect_value(t, hit_title(&res.msgs[0]), "Thread renamed")
	search_db_query(db, "first question", &res)
	testing.expect_value(t, res.msg_count, 1)

	search_db_close(db)
	// Signatures survive a reopen, so the app only sends what changed.
	db2, ok2 := search_db_open(path)
	testing.expect(t, ok2)
	defer search_db_close(db2)
	sigs := make(map[string]Search_Thread_Sig, 4, context.temp_allocator)
	search_db_load_thread_sigs(db2, &sigs, context.temp_allocator)
	sig, has := sigs["t-9"]
	testing.expect(t, has)
	testing.expect_value(t, sig.msg_count, 2)
	testing.expect_value(t, sig.last_len, 30)

	search_db_delete_thread(db2, "t-9")
	search_db_query(db2, "pelicans", &res)
	testing.expect_value(t, res.msg_count, 0)
}

@(test)
test_search_snippet_builder :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	long := strings.concatenate({strings.repeat("lorem ipsum ", 30, context.temp_allocator), "the needle\n\n  is   here and the NEEDLE again ", strings.repeat("tail ", 80, context.temp_allocator)}, context.temp_allocator)
	toks := search_tokenize("needle")
	buf: [120]u8
	hl: [4][2]u16
	n, hc := search_build_snippet(long, &toks, buf[:], &hl)
	snip := string(buf[:n])
	testing.expect(t, strings.has_prefix(snip, "…"), "cut start marked")
	testing.expect(t, strings.has_suffix(snip, "…"), "cut end marked")
	testing.expect(t, !strings.contains(snip, "  "), "whitespace collapsed")
	testing.expect_value(t, hc, 2)
	testing.expect_value(t, snip[hl[0][0]:hl[0][1]], "needle")
	testing.expect_value(t, snip[hl[1][0]:hl[1][1]], "NEEDLE")
	// The match sits near the start so a one-line row shows it.
	testing.expect(t, int(hl[0][0]) <= SEARCH_SNIPPET_LEAD + len("…"))

	short := "needle at start"
	n2, hc2 := search_build_snippet(short, &toks, buf[:], &hl)
	testing.expect_value(t, string(buf[:n2]), short)
	testing.expect_value(t, hc2, 1)
	testing.expect_value(t, hl[0], [2]u16{0, 6})
}

@(test)
test_search_transcript_line_parsing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, parse_iso8601_unix("2026-12-07T20:00:03.154Z"), i64(1796673603))
	testing.expect_value(t, parse_iso8601_unix("1970-01-01T00:00:00Z"), i64(0))
	testing.expect_value(t, parse_iso8601_unix("garbage"), i64(0))

	// Claude Code
	u := claude_parse_line(`{"parentUuid":null,"isSidechain":false,"type":"user","message":{"role":"user","content":"fix the login bug"},"timestamp":"2026-12-07T20:00:03Z","cwd":"/Users/x/app","sessionId":"abc"}`)
	testing.expect_value(t, u.kind, Transcript_Line_Kind.Prompt)
	testing.expect_value(t, u.text, "fix the login bug")
	testing.expect_value(t, u.cwd, "/Users/x/app")
	testing.expect_value(t, u.ts, i64(1796673603))
	ul := claude_parse_line(`{"type":"user","message":{"role":"user","content":[{"type":"text","text":"look at this"},{"type":"image","source":{}}]},"cwd":"/a"}`)
	testing.expect_value(t, ul.kind, Transcript_Line_Kind.Prompt)
	testing.expect_value(t, ul.text, "look at this")
	tr_ := claude_parse_line(`{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"ok"}]}}`)
	testing.expect_value(t, tr_.kind, Transcript_Line_Kind.None)
	meta := claude_parse_line(`{"type":"user","isMeta":true,"message":{"role":"user","content":"Caveat: the messages below"}}`)
	testing.expect_value(t, meta.kind, Transcript_Line_Kind.None)
	cmd := claude_parse_line(`{"type":"user","message":{"role":"user","content":"<command-name>/clear</command-name>"}}`)
	testing.expect_value(t, cmd.kind, Transcript_Line_Kind.None)
	compact := claude_parse_line(`{"type":"user","isCompactSummary":true,"message":{"role":"user","content":"This session is being continued from a previous conversation"}}`)
	testing.expect_value(t, compact.kind, Transcript_Line_Kind.None)
	side := claude_parse_line(`{"isSidechain":true,"type":"user","message":{"role":"user","content":"subagent task"}}`)
	testing.expect_value(t, side.kind, Transcript_Line_Kind.None)
	ti := claude_parse_line(`{"type":"ai-title","aiTitle":"Login bug fix","sessionId":"abc"}`)
	testing.expect_value(t, ti.kind, Transcript_Line_Kind.Title)
	testing.expect_value(t, ti.text, "Login bug fix")
	testing.expect_value(t, ti.title_rank, 3)
	asst_line := `{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Done."},{"type":"tool_use","name":"Bash"}]}}`
	testing.expect_value(t, claude_parse_line(asst_line).kind, Transcript_Line_Kind.None)
	a := claude_parse_line(asst_line, true)
	testing.expect_value(t, a.kind, Transcript_Line_Kind.Assistant)
	testing.expect_value(t, a.text, "Done.")

	// Codex
	m := codex_parse_line(`{"timestamp":"2026-12-03T21:12:56Z","type":"session_meta","payload":{"id":"01a2","cwd":"/w","source":"cli","thread_source":"user"}}`)
	testing.expect_value(t, m.kind, Transcript_Line_Kind.Meta)
	testing.expect_value(t, m.sid, "01a2")
	testing.expect_value(t, m.cwd, "/w")
	testing.expect(t, !m.skip_file)
	g := codex_parse_line(`{"type":"session_meta","payload":{"id":"g1","cwd":"/w","source":{"subagent":{"other":"guardian"}},"thread_source":"guardian_review"}}`)
	testing.expect(t, g.skip_file)
	p := codex_parse_line(`{"timestamp":"2026-12-03T21:13:00Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"# AGENTS.md instructions for /w"},{"type":"input_text","text":"<environment_context>x</environment_context>"},{"type":"input_text","text":"rename the cli flag"}]}}`)
	testing.expect_value(t, p.kind, Transcript_Line_Kind.Prompt)
	testing.expect_value(t, p.text, "rename the cli flag")
	dev := codex_parse_line(`{"type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"input_text","text":"system stuff"}]}}`)
	testing.expect_value(t, dev.kind, Transcript_Line_Kind.None)
	ev := codex_parse_line(`{"type":"event_msg","payload":{"type":"user_message","message":"older format prompt"}}`)
	testing.expect_value(t, ev.kind, Transcript_Line_Kind.Prompt)
	ca := codex_parse_line(`{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Renamed."}]}}`, true)
	testing.expect_value(t, ca.kind, Transcript_Line_Kind.Assistant)
}

@(test)
test_search_transcripts_incremental_index :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := search_test_dir("home")
	defer os.remove_all(home)
	claude := fmt.tprintf("%s/.claude/projects/-Users-x-app/11111111-2222-3333-4444-555555555555.jsonl", home)
	search_test_write(claude, strings.concatenate({
		`{"type":"user","message":{"role":"user","content":"investigate the pelican cache"},"timestamp":"2026-11-01T10:00:00Z","cwd":"/Users/x/app","sessionId":"11111111-2222-3333-4444-555555555555"}` + "\n",
		`{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"The cache key ignores locale."}]},"timestamp":"2026-11-01T10:00:05Z"}` + "\n",
		`{"type":"ai-title","aiTitle":"Pelican cache locale bug"}` + "\n",
	}, context.temp_allocator))
	codex := fmt.tprintf("%s/.codex/sessions/2026/11/02/rollout-2026-11-02T09-00-00-cdx1.jsonl", home)
	search_test_write(codex, strings.concatenate({
		`{"timestamp":"2026-11-02T09:00:00Z","type":"session_meta","payload":{"id":"cdx1","cwd":"/Users/x/other","source":"cli","thread_source":"user"}}` + "\n",
		`{"timestamp":"2026-11-02T09:00:01Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context/>"},{"type":"input_text","text":"port the walrus parser"}]}}` + "\n",
	}, context.temp_allocator))
	guardian := fmt.tprintf("%s/.codex/sessions/2026/11/02/rollout-2026-11-02T09-00-09-grd1.jsonl", home)
	search_test_write(guardian, strings.concatenate({
		`{"type":"session_meta","payload":{"id":"grd1","cwd":"/w","source":{"subagent":{"other":"guardian"}},"thread_source":"guardian_review"}}` + "\n",
		`{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"review walrus approval"}]}}` + "\n",
	}, context.temp_allocator))
	search_test_write(fmt.tprintf("%s/.codex/history.jsonl", home), strings.concatenate({
		`{"session_id":"cdx1","ts":1793610000,"text":"port the walrus parser"}` + "\n",
		`{"session_id":"gone7","ts":1700000000,"text":"old walrus question with no rollout"}` + "\n",
	}, context.temp_allocator))
	search_test_write(fmt.tprintf("%s/.codex/session_index.jsonl", home), `{"id":"cdx1","thread_name":"Walrus parser port","updated_at":"2026-11-02T09:00:00Z"}` + "\n")

	db, ok := search_db_open(fmt.tprintf("%s/search.sqlite", home))
	testing.expect(t, ok)
	defer search_db_close(db)

	st1 := search_index_transcripts(db, home)
	testing.expect_value(t, st1.files_parsed, 4) // claude, 2 rollouts, history (titles not counted)
	testing.expect_value(t, st1.prompts_added, 3) // pelican, walrus, history-only "gone7"

	res: Search_Results
	search_db_query(db, "pelican", &res)
	testing.expect_value(t, res.older_count, 1)
	h := &res.older[0]
	testing.expect_value(t, hit_key(h), "11111111-2222-3333-4444-555555555555")
	testing.expect_value(t, h.source, SRC_CLAUDE)
	testing.expect_value(t, hit_title(h), "Pelican cache locale bug")
	testing.expect_value(t, hit_cwd(h), "/Users/x/app")
	testing.expect(t, h.resumable)
	testing.expect(t, hit_has_highlight(h, "pelican"))

	search_db_query(db, "walrus", &res)
	testing.expect_value(t, res.older_count, 2) // cdx1 once (rollout + history merged), gone7; guardian skipped
	saw_rollout, saw_history := false, false
	for i in 0 ..< res.older_count {
		o := &res.older[i]
		switch hit_key(o) {
		case "cdx1":
			saw_rollout = true
			testing.expect_value(t, o.source, SRC_CODEX)
			testing.expect_value(t, hit_title(o), "Walrus parser port")
			testing.expect(t, o.resumable)
		case "gone7":
			saw_history = true
			testing.expect_value(t, o.source, SRC_CODEX_HISTORY)
			testing.expect(t, !o.resumable)
		case:
			testing.expect(t, false, "unexpected session")
		}
	}
	testing.expect(t, saw_rollout && saw_history)
	search_db_query(db, "approval", &res)
	testing.expect_value(t, res.older_count, 0)
	// Titles are searchable on their own.
	search_db_query(db, "locale bug", &res)
	testing.expect_value(t, res.older_count, 1)

	// Nothing changed: no file is re-read.
	st2 := search_index_transcripts(db, home)
	testing.expect_value(t, st2.files_parsed, 0)

	// An appended prompt is read from the saved offset only.
	search_test_append(claude, `{"type":"user","message":{"role":"user","content":"now add a flamingo test"},"timestamp":"2026-11-01T11:00:00Z","cwd":"/Users/x/app"}` + "\n")
	st3 := search_index_transcripts(db, home)
	testing.expect_value(t, st3.files_parsed, 1)
	testing.expect_value(t, st3.prompts_added, 1)
	search_db_query(db, "flamingo", &res)
	testing.expect_value(t, res.older_count, 1)
	search_db_query(db, "pelican", &res)
	testing.expect_value(t, res.older_count, 1) // earlier prompts kept, not duplicated

	// Bringing a session back reads its conversation (prompts + replies).
	msgs, cwd := transcript_read_conversation(claude, SRC_CLAUDE, context.temp_allocator)
	testing.expect_value(t, cwd, "/Users/x/app")
	testing.expect_value(t, len(msgs), 3)
	if len(msgs) == 3 {
		testing.expect(t, msgs[0].from_user && msgs[0].text == "investigate the pelican cache")
		testing.expect(t, !msgs[1].from_user && msgs[1].text == "The cache key ignores locale.")
		testing.expect(t, msgs[2].from_user)
	}
	hp := search_db_session_prompts(db, "gone7", context.temp_allocator)
	testing.expect_value(t, len(hp), 1)
}

@(test)
test_search_palette_sections_layout :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // g_cmd_layout is app-wide: tests driving app_frame rebuild it
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved := g_cmd_layout
	defer g_cmd_layout = saved
	g_cmd_layout = {}
	entries: [20]Cmd_Entry
	for i in 0 ..< 4 do entries[i].kind = .New_Chat
	for i in 4 ..< 8 do entries[i].kind = .Select_Agent
	for i in 8 ..< 14 do entries[i].kind = .Open_Message
	for i in 14 ..< 20 do entries[i].kind = .Resume_Session
	cmd_layout_build(entries[:])
	L := &g_cmd_layout
	testing.expect_value(t, L.hdr_count, 4)
	testing.expect_value(t, L.hdr_sec[3], Cmd_Section.Older)
	testing.expect_value(t, L.row_y[0], CMD_HDR_H)
	testing.expect_value(t, L.row_y[4], CMD_HDR_H * 2 + CMD_ROW_H * 4)
	testing.expect_value(t, cmd_list_height(), CMD_LIST_MAX_H)
	cmd_r := Rect{0, 0, 480, 400}
	testing.expect(t, cmd_row_visible(cmd_r, 0))
	testing.expect(t, !cmd_row_visible(cmd_r, 19))
	// Selecting the last row scrolls it fully into view; the first row then leaves.
	cmd_layout_follow(19)
	testing.expect(t, cmd_row_visible(cmd_r, 19))
	testing.expect(t, !cmd_row_visible(cmd_r, 0))
	r := cmd_row_rect(cmd_r, 19)
	testing.expect(t, r.y + r.h <= CMD_LIST_TOP + cmd_list_height() + 0.5)
	// Back to the first row: its section header comes back too.
	cmd_layout_follow(0)
	testing.expect_value(t, L.scroll, f32(0))
	// Wheel down moves the selection to the first row still fully visible.
	cmd_layout_scroll_by(200)
	ns := cmd_layout_visible_sel(cmd_r, 0)
	testing.expect(t, ns > 0 && cmd_row_visible(cmd_r, ns))
}

@(test)
test_search_resume_session_creates_resumable_thread :: proc(t: ^testing.T) {
	d: Daemon
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	append(&d.state.groups, Store_Group{name = strings.clone("app"), path = strings.clone("/Users/x/app")})
	line := `{"op":"resume_session","thread_id":"rs-abc","provider":"claude","sid":"abc","title":"Pelican cache","cwd":"/Users/x/app/sub","group_name":"app","group_path":"/Users/x/app/","messages":[{"from_user":true,"text":"investigate"},{"from_user":false,"text":"The key ignores locale."}]}`
	val, err := json.parse(transmute([]u8)line)
	testing.expect(t, err == .None)
	defer json.destroy_value(val)
	obj := val.(json.Object)
	daemon_handle_resume_session(&d, obj)
	testing.expect_value(t, len(d.state.threads), 1)
	th := &d.state.threads[0]
	testing.expect_value(t, th.id, "rs-abc")
	testing.expect_value(t, th.claude_sid, "abc")
	testing.expect_value(t, th.last_provider, Agent_Provider.Claude)
	testing.expect_value(t, th.group_idx, 0) // merged into the existing project by path
	testing.expect_value(t, len(th.messages), 2)
	testing.expect_value(t, model_spec_by_id(th.model_id).provider, Agent_Provider.Claude)
	// The runner resumes the native session on the next prompt.
	argv := build_provider_argv(model_spec_by_id(th.model_id), thread_provider_sid(th, .Claude), "next", context.temp_allocator)
	found := false
	for a, i in argv {
		if a != nil && string(a) == "--resume" && i + 1 < len(argv) && string(argv[i + 1]) == "abc" do found = true
	}
	testing.expect(t, found, "--resume abc")
	// Choosing it again does not duplicate the thread.
	daemon_handle_resume_session(&d, obj)
	testing.expect_value(t, len(d.state.threads), 1)
	free_all(context.temp_allocator)
}

// A long session is read in the background. Opening another one meanwhile must not give it the
// first one's conversation.
@(test)
test_search_resume_keeps_its_own_thread :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	peer := ac_connect(&g_app.client)
	defer ac_disconnect(&g_app.client, peer)
	defer g_search.pending_open_len, g_search.resume_in_flight = 0, false

	h := &g_search.resume_hit // what Enter on an older session starts
	h^ = {source = SRC_CLAUDE, resumable = true}
	h.key_len = copy(h.key_buf[:], "9f31-cart")
	h.title_len = copy(h.title_buf[:], "Fix the cart total")
	g_search.pending_open_len = copy(g_search.pending_open_tid[:], "rs-9f31-cart")
	g_search.resume_in_flight = true
	journal_gui_reopen(&g_app, "t-release-notes")
	_ = ac_drain(peer)

	search_bg_resume_done(nil)
	sent := ac_drain(peer)
	testing.expectf(t, strings.contains(sent, `"thread_id":"rs-9f31-cart"`), "sent: %s", sent)
	testing.expect(t, !strings.contains(sent, "t-release-notes"), "not into the one opened since")
	testing.expect_value(t, string(g_search.pending_open_tid[:g_search.pending_open_len]), "t-release-notes")
}
