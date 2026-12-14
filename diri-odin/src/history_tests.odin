package diri

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
g_hist_test_mu: sync.Mutex

// Fixtures mirror the field shapes of real ~/.claude and ~/.codex files on this Mac;
// every value in them is invented.

@(private = "file")
hist_test_dir :: proc(tag: string) -> string {
	base, _ := os.temp_directory(context.temp_allocator)
	if len(base) == 0 do base = "/tmp"
	dir := fmt.tprintf("%s/diri-hist-%s-%d", strings.trim_right(base, "/"), tag, time.now()._nsec)
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
hist_test_write :: proc(path, content: string) {
	if slash := strings.last_index_byte(path, '/'); slash > 0 do _ = os.make_directory_all(path[:slash])
	_ = os.write_entire_file_from_string(path, content)
}

@(test)
test_history_origin_and_history_line_shapes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Claude Code transcript heads: interactive vs `claude -p`.
	cli := `{"type":"file-history-snapshot","messageId":"m1"}` + "\n" + `{"parentUuid":null,"isSidechain":false,"userType":"external","cwd":"/Users/x/app","sessionId":"aaaa","version":"2.1.0","gitBranch":"main","entrypoint":"cli","type":"user","message":{"role":"user","content":"hi"}}`
	sdk := `{"parentUuid":null,"cwd":"/w","sessionId":"bbbb","entrypoint":"sdk-cli","type":"user","message":{"role":"user","content":"x"}}`
	testing.expect_value(t, history_origin_from_head(cli, SRC_CLAUDE), Hist_Origin.Tui)
	testing.expect_value(t, history_origin_from_head(sdk, SRC_CLAUDE), Hist_Origin.Gui)
	testing.expect_value(t, history_origin_from_head(`{"type":"summary"}`, SRC_CLAUDE), Hist_Origin.Unknown)
	// Codex session_meta: originator first, then source.
	tui := `{"timestamp":"2026-11-02T09:00:00Z","type":"session_meta","payload":{"id":"c1","cwd":"/w","originator":"codex-tui","cli_version":"0.160.0","source":"cli"}}`
	exe := `{"type":"session_meta","payload":{"id":"c2","cwd":"/w","originator":"codex_exec","source":"exec"}}`
	desk := `{"type":"session_meta","payload":{"id":"c3","cwd":"/w","originator":"Codex Desktop","source":"vscode"}}`
	old := `{"type":"session_meta","payload":{"id":"c4","cwd":"/w","source":"cli"}}`
	testing.expect_value(t, history_origin_from_head(tui, SRC_CODEX), Hist_Origin.Tui)
	testing.expect_value(t, history_origin_from_head(exe, SRC_CODEX), Hist_Origin.Gui)
	testing.expect_value(t, history_origin_from_head(desk, SRC_CODEX), Hist_Origin.Gui)
	testing.expect_value(t, history_origin_from_head(old, SRC_CODEX), Hist_Origin.Tui)
	testing.expect_value(t, history_origin_from_head("", SRC_CLAUDE_HISTORY), Hist_Origin.Tui)

	// ~/.claude/history.jsonl lines
	l := claude_history_parse_line(`{"display":"  fix the  heron test ","pastedContents":{},"timestamp":1764000000123,"project":"/Users/x/app","sessionId":"dddd"}`)
	testing.expect_value(t, l.kind, Transcript_Line_Kind.Prompt)
	testing.expect_value(t, l.text, "fix the  heron test")
	testing.expect_value(t, l.sid, "dddd")
	testing.expect_value(t, l.cwd, "/Users/x/app")
	testing.expect_value(t, l.ts, i64(1764000000))
	testing.expect_value(t, claude_history_parse_line(`{"display":"/clear","timestamp":1,"project":"/w","sessionId":"d"}`).kind, Transcript_Line_Kind.None)
	testing.expect_value(t, claude_history_parse_line(`{"display":"/model opus","timestamp":1,"project":"/w","sessionId":"d"}`).kind, Transcript_Line_Kind.None)
	testing.expect_value(t, claude_history_parse_line(`{"display":"/usr/bin is missing from PATH, why?","timestamp":1,"project":"/w","sessionId":"d"}`).kind, Transcript_Line_Kind.Prompt)
	testing.expect_value(t, history_one_line("a\n\n  b\tc  ", 100), "a b c")
}

@(test)
test_history_index_and_load_rows :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := hist_test_dir("home")
	defer os.remove_all(home)
	sid_t :: "11111111-2222-3333-4444-555555555555"
	claude := fmt.tprintf("%s/.claude/projects/-Users-x-app/%s.jsonl", home, sid_t)
	hist_test_write(claude, strings.concatenate({
		`{"type":"user","message":{"role":"user","content":"investigate the pelican cache"},"timestamp":"2026-11-01T10:00:00Z","cwd":"/Users/x/app","sessionId":"` + sid_t + `","entrypoint":"cli"}` + "\n",
		`{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Locale."}]},"timestamp":"2026-11-01T10:00:05Z","entrypoint":"cli"}` + "\n",
	}, context.temp_allocator))
	codex := fmt.tprintf("%s/.codex/sessions/2026/11/02/rollout-2026-11-02T09-00-00-cdx1.jsonl", home)
	hist_test_write(codex, strings.concatenate({
		`{"timestamp":"2026-11-02T09:00:00Z","type":"session_meta","payload":{"id":"cdx1","cwd":"/Users/x/other","originator":"codex_exec","source":"exec"}}` + "\n",
		`{"timestamp":"2026-11-02T09:00:01Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"port the walrus parser"}]}}` + "\n",
	}, context.temp_allocator))
	// history.jsonl: the transcript's own prompt (ignored: the transcript holds it), a session whose
	// transcript is gone (kept, prompts only), interleaved, a slash command and an old line without id.
	hist_test_write(fmt.tprintf("%s/.claude/history.jsonl", home), strings.concatenate({
		`{"display":"investigate the pelican cache","pastedContents":{},"timestamp":1761991200000,"project":"/Users/x/app","sessionId":"` + sid_t + `"}` + "\n",
		`{"display":"/clear","pastedContents":{},"timestamp":1761000000000,"project":"/Users/x/old","sessionId":"gone-1"}` + "\n",
		`{"display":"why does the otter build fail","pastedContents":{},"timestamp":1761000001000,"project":"/Users/x/old","sessionId":"gone-1"}` + "\n",
		`{"display":"unrelated older line","pastedContents":{},"timestamp":1650000000000,"project":"/Users/x/old"}` + "\n",
		`{"display":"and the beaver lint","pastedContents":{},"timestamp":1761000002000,"project":"/Users/x/old2","sessionId":"gone-2"}` + "\n",
		`{"display":"otter build: try again","pastedContents":{},"timestamp":1761000003000,"project":"/Users/x/old","sessionId":"gone-1"}` + "\n",
	}, context.temp_allocator))

	db, ok := search_db_open(fmt.tprintf("%s/search.sqlite", home))
	testing.expect(t, ok)
	defer search_db_close(db)
	st := search_index_transcripts(db, home)
	testing.expect_value(t, st.files_parsed, 3) // claude, rollout, claude history

	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	rows := make([dynamic]Hist_Row, 0, 8, context.temp_allocator)
	ls := history_load_transcript_rows(db, db, nil, &rows, virtual.arena_allocator(&arena))
	testing.expect_value(t, ls.rows, 4)
	testing.expect_value(t, ls.by_source[SRC_CLAUDE], 1)
	testing.expect_value(t, ls.by_source[SRC_CODEX], 1)
	testing.expect_value(t, ls.by_source[SRC_CLAUDE_HISTORY], 2)
	testing.expect_value(t, ls.peeked, 4)
	// Newest first.
	testing.expect_value(t, rows[0].sid, "cdx1")
	testing.expect_value(t, rows[0].origin, Hist_Origin.Gui)
	testing.expect_value(t, rows[0].agent, Tui_Agent_Kind.Codex)
	testing.expect(t, rows[0].resumable)
	testing.expect_value(t, rows[1].sid, sid_t)
	testing.expect_value(t, rows[1].origin, Hist_Origin.Tui)
	testing.expect_value(t, rows[1].prompt, "investigate the pelican cache")
	testing.expect_value(t, rows[1].cwd, "/Users/x/app")
	testing.expect(t, rows[1].resumable)
	gone1: ^Hist_Row
	for &r in rows do if r.sid == "gone-1" do gone1 = &r
	testing.expect(t, gone1 != nil)
	if gone1 != nil {
		testing.expect_value(t, gone1.source, SRC_CLAUDE_HISTORY)
		testing.expect(t, !gone1.resumable)
		testing.expect_value(t, gone1.prompt, "why does the otter build fail") // "/clear" is not a prompt
		testing.expect_value(t, gone1.title, "why does the otter build fail")
		testing.expect_value(t, gone1.ts, i64(1761000003))
		testing.expect_value(t, gone1.cwd, "/Users/x/old")
	}
	// Full text reaches history-only prompts too.
	keys := make([dynamic]string, 0, 4, context.temp_allocator)
	history_fts_keys(db, "try again", &keys, context.temp_allocator)
	testing.expect_value(t, len(keys), 1)
	if len(keys) == 1 do testing.expect_value(t, keys[0], "gone-1")

	// Origins are cached: the second load reads no transcript heads.
	clear(&rows)
	ls2 := history_load_transcript_rows(db, db, nil, &rows, virtual.arena_allocator(&arena))
	testing.expect_value(t, ls2.peeked, 0)
	testing.expect_value(t, rows[1].origin, Hist_Origin.Tui)

	// Nothing changed: no rescan; an appended history line is read from the offset.
	testing.expect_value(t, search_index_transcripts(db, home).files_parsed, 0)
	f, ferr := os.open(fmt.tprintf("%s/.claude/history.jsonl", home), {.Write, .Append})
	testing.expect(t, ferr == nil)
	if ferr == nil {
		_, _ = os.write(f, transmute([]u8)string(`{"display":"one more otter","pastedContents":{},"timestamp":1761000009000,"project":"/Users/x/old","sessionId":"gone-1"}` + "\n"))
		os.close(f)
	}
	st3 := search_index_transcripts(db, home)
	testing.expect_value(t, st3.files_parsed, 1)
	testing.expect_value(t, st3.prompts_added, 1)
}

@(test)
test_history_day_buckets :: proc(t: ^testing.T) {
	today: i64 = 1_765_000_000
	testing.expect_value(t, history_day_bucket(today + 10, today), Hist_Bucket.Today)
	testing.expect_value(t, history_day_bucket(today, today), Hist_Bucket.Today)
	testing.expect_value(t, history_day_bucket(today - 1, today), Hist_Bucket.Yesterday)
	testing.expect_value(t, history_day_bucket(today - 86400, today), Hist_Bucket.Yesterday)
	testing.expect_value(t, history_day_bucket(today - 86401, today), Hist_Bucket.This_Week)
	testing.expect_value(t, history_day_bucket(today - 6 * 86400, today), Hist_Bucket.This_Week)
	testing.expect_value(t, history_day_bucket(today - 6 * 86400 - 1, today), Hist_Bucket.Older)

	rows := []Hist_Row{
		{key = "a", ts = today + 100},
		{key = "b", ts = today - 3600},
		{key = "c", ts = today - 3 * 86400},
		{key = "d", ts = today - 30 * 86400},
		{key = "e", ts = today - 40 * 86400},
	}
	v: Hist_View
	defer history_view_destroy(&v)
	history_build_view(rows, "", nil, today, today + 200, &v)
	testing.expect_value(t, len(v.items), 5)
	testing.expect_value(t, len(v.hdr_sec), 4)
	testing.expect_value(t, v.hdr_sec[0], Hist_Section.Today)
	testing.expect_value(t, v.hdr_sec[1], Hist_Section.Yesterday)
	testing.expect_value(t, v.hdr_sec[2], Hist_Section.This_Week)
	testing.expect_value(t, v.hdr_sec[3], Hist_Section.Older)
	// Rows sit below their header; a section gap separates groups.
	testing.expect_value(t, v.item_y[0], HIST_HDR_H)
	testing.expect_value(t, v.item_y[1], HIST_HDR_H + HIST_ROW_H + 6 + HIST_HDR_H)
	testing.expect_value(t, v.item_y[4], v.item_y[3] + HIST_ROW_H)
}

@(test)
test_history_ranking :: proc(t: ^testing.T) {
	now: i64 = 1_765_000_000
	rows := []Hist_Row{
		{key = "t1", title = "Recoding the parser", prompt = "", project = "/w/zoo", ts = now - 60},
		{key = "t2", title = "Parser rewrite", prompt = "", project = "/w/zoo", ts = now - 30 * 86400},
		{key = "t3", title = "Lunch", prompt = "please fix the parser tests", project = "/w/zoo", ts = now - 10},
		{key = "t4", title = "Unrelated", prompt = "", project = "/w/parser-lab", ts = now - 5},
		{key = "t5", title = "Nothing", prompt = "", project = "/w/zoo", ts = now - 5, sid = "sid-5"},
		{key = "t6", title = "Also nothing", prompt = "", project = "/w/zoo", ts = now - 1},
	}
	v: Hist_View
	defer history_view_destroy(&v)
	history_build_view(rows, "parser", []string{"sid-5", "t2", "missing"}, now - 3600, now, &v)
	order := make([dynamic]string, 0, 8, context.temp_allocator)
	for it in v.items do append(&order, rows[it.row].key)
	// Title word-start (newest first on ties) > first prompt > project; then message-only hits.
	testing.expect_value(t, len(order), 5)
	if len(order) == 5 {
		testing.expect_value(t, order[0], "t2") // "Parser" starts the title: beats a newer word match
		testing.expect_value(t, order[1], "t1") // "the parser": a word start inside the title
		testing.expect_value(t, order[2], "t3")
		testing.expect_value(t, order[3], "t4")
		testing.expect_value(t, order[4], "t5")
	}
	testing.expect_value(t, v.items[4].section, Hist_Section.In_Messages)
	testing.expect_value(t, v.items[0].section, Hist_Section.Matches)
	// Title highlight covers the match.
	testing.expect_value(t, int(v.items[0].hl_count), 1)
	testing.expect_value(t, v.items[0].hl[0], [2]u16{0, 6})

	// Every word must match somewhere; a whole phrase in the title ranks first.
	history_build_view(rows, "parser rewrite", nil, now - 3600, now, &v)
	testing.expect_value(t, len(v.items), 1)
	history_build_view(rows, "zoo lunch", nil, now - 3600, now, &v)
	testing.expect_value(t, len(v.items), 1)
	if len(v.items) == 1 do testing.expect_value(t, rows[v.items[0].row].key, "t3")
	// Mid-word matches count, below word starts.
	history_build_view(rows, "coding", nil, now - 3600, now, &v)
	testing.expect_value(t, len(v.items), 1)
}

@(test)
test_history_merge_dedupes_diri_sessions :: proc(t: ^testing.T) {
	diri := []Hist_Row{
		{kind = .Diri_Chat, key = "th-1", sid = "S1", ts = 100},
		{kind = .Diri_Chat, key = "rs-S-2", ts = 90},
		{kind = .Diri_Terminal, key = "term-1", agent = .Claude, cwd = "/w/app", ts = 1000},
	}
	tr := []Hist_Row{
		{kind = .Transcript, key = "S1", sid = "S1", agent = .Claude, ts = 200},
		{kind = .Transcript, key = "S/2", sid = "S/2", agent = .Codex, ts = 80}, // its resumed thread is rs-S-2
		{kind = .Transcript, key = "T3", sid = "T3", agent = .Claude, cwd = "/w/app/", ts = 1100, prompt = "first"},
		{kind = .Transcript, key = "T4", sid = "T4", agent = .Claude, cwd = "/w/app", ts = 500},
		{kind = .Transcript, key = "T5", sid = "T5", agent = .Codex, cwd = "/w/app", ts = 1200},
	}
	out := make([dynamic]Hist_Row, 0, 8, context.temp_allocator)
	history_merge(diri, tr, &out)
	keys := make([dynamic]string, 0, 8, context.temp_allocator)
	for r in out do append(&keys, r.key)
	// S1 and S/2 are already in Diri; T3 is the terminal's own conversation; T4 predates the
	// terminal; T5 is another agent.
	testing.expect_value(t, len(out), 5)
	if len(out) == 5 {
		testing.expect_value(t, keys[0], "T5")
		testing.expect_value(t, keys[1], "term-1")
		testing.expect_value(t, out[1].sid, "T3")
		testing.expect_value(t, out[1].prompt, "first")
		testing.expect_value(t, out[1].ts, i64(1100))
		testing.expect_value(t, keys[2], "T4")
		testing.expect_value(t, keys[3], "th-1")
		testing.expect_value(t, keys[4], "rs-S-2")
	}
}

@(test)
test_history_resume_plan_and_argv :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tui := Hist_Row{kind = .Transcript, agent = .Claude, source = SRC_CLAUDE, origin = .Tui, resumable = true, sid = "0c7a52e1-9a0e-4d2b-8f00-1b2c3d4e5f60"}
	testing.expect_value(t, history_action_for(&tui, false), Hist_Action.Resume_Terminal)
	testing.expect_value(t, history_action_for(&tui, true), Hist_Action.Resume_Chat)
	argv := history_resume_argv(&tui)
	testing.expect_value(t, len(argv), 3)
	if len(argv) == 3 {
		testing.expect_value(t, argv[0], "claude")
		testing.expect_value(t, argv[1], "--resume")
		testing.expect_value(t, argv[2], tui.sid)
	}
	gui := Hist_Row{kind = .Transcript, agent = .Codex, source = SRC_CODEX, origin = .Gui, resumable = true, sid = "019a-codex"}
	testing.expect_value(t, history_action_for(&gui, false), Hist_Action.Resume_Chat)
	testing.expect_value(t, history_action_for(&gui, true), Hist_Action.Resume_Terminal)
	cargv := history_resume_argv(&gui)
	testing.expect_value(t, len(cargv), 3)
	if len(cargv) == 3 {
		testing.expect_value(t, cargv[0], "codex")
		testing.expect_value(t, cargv[1], "resume")
		testing.expect_value(t, cargv[2], "019a-codex")
	}
	unknown := Hist_Row{kind = .Transcript, agent = .Claude, source = SRC_CLAUDE, origin = .Unknown, resumable = true, sid = "abc"}
	testing.expect_value(t, history_action_for(&unknown, false), Hist_Action.Resume_Terminal)
	// Transcript gone: the CLI cannot resume it, both ways come back as a chat.
	gone := Hist_Row{kind = .Transcript, agent = .Claude, source = SRC_CLAUDE_HISTORY, origin = .Tui, resumable = false, sid = "abc"}
	testing.expect_value(t, history_action_for(&gone, false), Hist_Action.Resume_Chat)
	testing.expect_value(t, history_action_for(&gone, true), Hist_Action.Resume_Chat)
	// Ids that would read as flags or shell syntax never reach an argv.
	bad := Hist_Row{agent = .Claude, sid = "--dangerously-skip-permissions"}
	testing.expect(t, history_resume_argv(&bad) == nil)
	bad2 := Hist_Row{agent = .Codex, sid = "x; rm -rf ~"}
	testing.expect(t, history_resume_argv(&bad2) == nil)
	none := Hist_Row{agent = .Claude}
	testing.expect(t, history_resume_argv(&none) == nil)

	live := Hist_Row{kind = .Diri_Chat}
	arch := Hist_Row{kind = .Diri_Terminal, archived = true}
	testing.expect_value(t, history_action_for(&live, false), Hist_Action.Select)
	testing.expect_value(t, history_action_for(&arch, true), Hist_Action.Unarchive)

	buf: [64]u8
	testing.expect_value(t, history_home_relative("/Users/x/fun/app/", "/Users/x", buf[:]), "~/fun/app")
	testing.expect_value(t, history_home_relative("/Users/xy/app", "/Users/x", buf[:]), "…/xy/app")
	testing.expect_value(t, history_home_relative("/private/tmp/s/scratch/work", "/Users/x", buf[:]), "…/scratch/work")
}

@(test)
test_history_unarchive_and_resume_in_terminal :: proc(t: ^testing.T) {
	test_app_wide_lock() // g_hist is the app's ⌘Y palette: while it is open, app_frame in other tests sends clicks to it
	defer test_app_wide_unlock()
	sync.mutex_lock(&g_hist_test_mu)
	defer sync.mutex_unlock(&g_hist_test_mu)
	defer free_all(context.temp_allocator)
	app := new(App_State)
	defer free(app)
	app.group_count = 1
	app.groups[0].path_len = set_buf(app.groups[0].path_buf[:], "/w/app")
	app.agent_count = 2
	app.agents[0] = Agent_Thread{kind = .Terminal, group = 0, term_slot = -1, browser_slot = -1, note_slot = -1, wt_pending = true}
	app.agents[0].id_len = set_buf(app.agents[0].id_buf[:], "term-1")
	app.agents[1] = Agent_Thread{kind = .Terminal, term_agent = .Claude, group = 0, term_slot = -1, browser_slot = -1, note_slot = -1, archived = true, wt_pending = true}
	app.agents[1].id_len = set_buf(app.agents[1].id_buf[:], "term-2")
	app.active_agent = 0

	g_hist.rows = make([dynamic]Hist_Row, 0, 4)
	defer { delete(g_hist.rows); g_hist.rows = nil; history_view_destroy(&g_hist.view) }
	append(&g_hist.rows, Hist_Row{kind = .Diri_Terminal, key = "term-2", archived = true, agent = .Claude})
	history_build_view(g_hist.rows[:], "", nil, 0, 0, &g_hist.view)
	g_hist.open = true
	history_activate(app, 0, false)
	testing.expect(t, !g_hist.open)
	testing.expect_value(t, app.agents[1].archived, false)
	testing.expect_value(t, app.active_agent, 1)

	// An on-disk TUI session opens as a lazy agent terminal carrying the resume id and folder
	// (the PTY is spawned on selection by ensure_terminal_spawned, not here).
	r := Hist_Row{kind = .Transcript, agent = .Codex, source = SRC_CODEX, origin = .Tui, resumable = true, sid = "019a-zz", cwd = "/w/app/sub-that-does-not-exist", title = "Walrus port"}
	idx := history_add_resume_terminal(app, &r)
	testing.expect_value(t, idx, 0)
	testing.expect_value(t, app.agent_count, 3)
	a := &app.agents[idx]
	testing.expect_value(t, a.kind, Session_Kind.Terminal)
	testing.expect_value(t, a.term_slot, -1)
	testing.expect_value(t, a.term_agent, Tui_Agent_Kind.Codex)
	testing.expect_value(t, string(a.term_resume_buf[:a.term_resume_len]), "019a-zz")
	testing.expect_value(t, string(a.term_cwd_buf[:a.term_cwd_len]), "") // missing folder: not passed to the PTY
	testing.expect_value(t, string(a.title_buf[:a.title_len]), "Walrus port")
	testing.expect_value(t, history_group_for_path(app, "/w/app/x"), 0)
	testing.expect_value(t, history_group_for_path(app, "/w/apple"), -1)
	// Opening it again selects the same terminal instead of adding a second one.
	a.wt_pending = true // keep the test from spawning a PTY
	app.active_agent = -1
	history_resume_in_terminal(app, &r)
	testing.expect_value(t, app.agent_count, 3)
	testing.expect_value(t, app.active_agent, 0)
}

@(private = "file")
hist_test_stage_job :: proc(entries: [][2]string, ts_base: i64) {
	arena := hist_arena_new()
	al := virtual.arena_allocator(arena)
	rows := make([dynamic]Hist_Row, 0, len(entries))
	for e, i in entries {
		k := strings.clone(e[0], al)
		append(&rows, Hist_Row{
			kind  = .Transcript,
			key   = k,
			sid   = k,
			title = strings.clone(e[1], al),
			ts    = ts_base + i64(i) * 10,
		})
	}
	g_hist.job_arena = arena
	g_hist.job_rows = rows
}

@(test)
test_history_reload_preserves_selection_without_uaf :: proc(t: ^testing.T) {
	test_app_wide_lock() // g_hist is the app's ⌘Y palette: while it is open, app_frame in other tests sends clicks to it
	defer test_app_wide_unlock()
	sync.mutex_lock(&g_hist_test_mu)
	defer sync.mutex_unlock(&g_hist_test_mu)
	defer free_all(context.temp_allocator)
	saved := g_hist
	g_hist = {}
	defer {
		delete(g_hist.tr_rows)
		hist_arena_free(g_hist.tr_arena)
		delete(g_hist.job_rows)
		hist_arena_free(g_hist.job_arena)
		delete(g_hist.diri_rows)
		hist_arena_free(g_hist.diri_arena)
		delete(g_hist.rows)
		history_view_destroy(&g_hist.view)
		g_hist = saved
	}

	app := new(App_State)
	defer free(app)

	// 1. Live background reload while the ⌘Y palette is open on a transcript row whose strings
	// live in `tr_arena`. `tr_arena` is unmapped on adoption; refreshing must not dereference it.
	hist_test_stage_job({
		{"sid-alpha-111111111", "Older transcript"},
		{"sid-beta-2222222222", "Selected transcript"},
	}, 1_765_000_000)
	history_adopt_job()
	history_open(app)
	testing.expect_value(t, len(g_hist.view.items), 2)
	g_hist.sel = 1 // "sid-alpha-111111111" (sorted newest-first)

	hist_test_stage_job({
		{"sid-alpha-111111111", "Older transcript"},
		{"sid-beta-2222222222", "Selected transcript"},
		{"sid-gamma-333333333", "Newest transcript"},
	}, 1_765_000_000)
	// Exact main-thread completion path from history_bg_load_done.
	history_finish_load(app)
	testing.expect_value(t, len(g_hist.view.items), 3)
	testing.expect_value(t, g_hist.sel, 2)
	if g_hist.sel >= 0 && g_hist.sel < len(g_hist.view.items) {
		testing.expect_value(t, g_hist.rows[g_hist.view.items[g_hist.sel].row].key, "sid-alpha-111111111")
	}

	// 2. Direct history_adopt_job while open followed by history_refresh must also never UAF.
	hist_test_stage_job({
		{"sid-alpha-111111111", "Older transcript"},
		{"sid-beta-2222222222", "Selected transcript"},
	}, 1_765_000_000)
	history_adopt_job()
	history_refresh(app, false)
	testing.expect_value(t, len(g_hist.view.items), 2)

	// 3. Background reload while the palette is closed, followed by pressing ⌘Y again.
	history_close()
	hist_test_stage_job({
		{"sid-delta-444444444", "Fresh transcript"},
	}, 1_765_000_100)
	history_finish_load(app)
	history_open(app)
	testing.expect_value(t, len(g_hist.view.items), 1)
	testing.expect_value(t, g_hist.sel, 0)
	if len(g_hist.view.items) == 1 {
		testing.expect_value(t, g_hist.rows[g_hist.view.items[0].row].key, "sid-delta-444444444")
	}
}
