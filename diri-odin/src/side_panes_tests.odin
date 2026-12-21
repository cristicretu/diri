package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "../sysport/posix"

// Side panes (side_panes.odin) through the real app_frame (headless Metal): a chat with Files beside
// it, then three panes, two chats, and a terminal agent with Files. The app's daemon connection is a
// socketpair (answer_cards_tests.odin): the test reads the prompt the app sends and plays the daemon
// asking for pane context. DIRI_SIDE_PNG=<dir> also writes frames and the tool's JSON there.

SPT_W :: f32(1600)
SPT_H :: f32(820)

@(private = "file")
g_spt: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	out:   string,
}

@(private = "file")
spt_frame :: proc(events: []Event = nil) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), SPT_W, SPT_H, 1.0 / 60, g_spt.quads, g_spt.qcap, &g_spt.qc, &g_spt.bg, &dark, &ime)
}

@(private = "file")
spt_settle :: proc(n := 10) {
	for _ in 0 ..< n do spt_frame()
}

@(private = "file")
spt_shot :: proc(name: string) {
	if len(g_spt.out) == 0 do return
	spt_frame()
	bg := g_spt.bg
	bg[3] = 1
	_ = diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", g_spt.out, name), g_spt.qc, SPT_W, SPT_H, &bg[0])
}

@(private = "file")
spt_save :: proc(name, text: string) {
	if len(g_spt.out) == 0 do return
	_ = os.write_entire_file(fmt.tprintf("%s/%s", g_spt.out, name), transmute([]u8)text)
}

@(private = "file")
SPT_PARSER :: `package table

// Parses a pipe table into rows of cells.
Table :: struct {
	header: []string,
	rows:   [][]string,
}

parse_table :: proc(lines: []string) -> (t: Table, ok: bool) {
	if len(lines) < 2 do return {}, false
	t.header = split_cells(lines[0])
	rows := len(lines) - 2
	for i in 0 ..< rows {
		append(&t.rows, split_cells(lines[i + 2]))
	}
	return t, true
}

/* Cells are trimmed; escaped pipes stay
   inside their cell. */
split_cells :: proc(line: string) -> []string {
	out := make([dynamic]string)
	for cell in strings.split_iterator(&line, "|") {
		append(&out, strings.trim_space(cell))
	}
	return out[:]
}
`

@(private = "file")
spt_repo :: proc(home: string) -> string {
	repo := fmt.aprintf("%s/table", home)
	_ = os.make_directory_all(fmt.tprintf("%s/src", repo))
	_ = os.make_directory_all(fmt.tprintf("%s/assets", repo))
	_ = os.write_entire_file(fmt.tprintf("%s/src/parser.odin", repo), transmute([]u8)string(SPT_PARSER))
	_ = os.write_entire_file(fmt.tprintf("%s/assets/table.bin", repo), []u8{0x7F, 'E', 'L', 'F', 2, 1, 1, 0, 0, 0, 0xFF, 0xFE})
	big := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 4000 do fmt.sbprintf(&big, "value_%d := compute(%d)\n", i, i)
	_ = os.write_entire_file(fmt.tprintf("%s/src/big.odin", repo), transmute([]u8)strings.to_string(big))
	_, _ = cp_git(repo, {"init", "-q", "-b", "main"})
	_, _ = cp_git(repo, {"add", "-A"})
	_, _ = cp_git(repo, {"-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-m", "init"})
	return repo
}

@(private = "file")
spt_state_json :: proc(repo: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-files"}},"groups":[{{"name":"table","path":"%s"}}],"threads":[`, repo)
	msg :: proc(b: ^strings.Builder, user: bool, text: string, first := false) {
		if !first do strings.write_byte(b, ',')
		fmt.sbprintf(b, `{{"from_user":%v,"model_id":"claude-opus-5-5","text":`, user)
		json_write_str(b, text)
		strings.write_string(b, `,"steps":[]}`)
	}
	fmt.sbprintf(&b, `{{"id":"t-files","group_idx":0,"title":"Table parser","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, repo, diri_now_unix())
	msg(&b, true, "Why does the table parser drop the last row?", true)
	msg(&b, false, "The loop stopped one row early. I changed the bound to `rows`.")
	fmt.sbprintf(&b, `]}},{{"id":"t-other","group_idx":0,"title":"Escaped pipes","cwd":"%s","model_id":"gpt-5.5","last_provider":"codex","running":false,"updated_at":%d,"messages":[`, repo, diri_now_unix() - 60)
	msg(&b, true, "Do escaped pipes survive split_cells?", true)
	msg(&b, false, "No. `strings.split_iterator` splits on every `|`, so `a\\|b` becomes two cells. Unescape after splitting, or scan for unescaped pipes.")
	strings.write_string(&b, "]}]}")
	return strings.to_string(b)
}

// The app's reply to a pane_context_req, as the tool returns it.
@(private = "file")
spt_pull :: proc(peer: i32, sid: string) -> (ctx: string, obj: json.Object) {
	_ = ac_drain(peer)
	line := fmt.tprintf(`{{"ev":"pane_context_req","request_id":"r-%s","session_id":"%s"}}`+"\n", sid, sid)
	posix.write(posix.FD(peer), raw_data(line), uint(len(line)))
	spt_settle(2)
	rest := ac_drain(peer)
	for l in strings.split_lines_iterator(&rest) {
		if !strings.contains(l, `"op":"pane_context_reply"`) do continue
		v, err := json.parse(transmute([]u8)l, allocator = context.temp_allocator)
		if err != .None do continue
		o := v.(json.Object) or_continue
		ctx = json_obj_str(o, "context", "")
		cv, cerr := json.parse(transmute([]u8)ctx, allocator = context.temp_allocator)
		if cerr == .None do obj, _ = cv.(json.Object)
		return
	}
	return
}

@(private = "file")
spt_pane :: proc(obj: json.Object, i: int) -> json.Object {
	arr, _ := obj["panes"].(json.Array)
	if i >= len(arr) do return nil
	o, _ := arr[i].(json.Object)
	return o
}

// The prompt of the last send the app wrote.
@(private = "file")
spt_sent_prompt :: proc(peer: i32) -> string {
	rest := ac_drain(peer)
	out := ""
	for l in strings.split_lines_iterator(&rest) {
		if !strings.contains(l, `"op":"send"`) do continue
		v, err := json.parse(transmute([]u8)l, allocator = context.temp_allocator)
		if err != .None do continue
		o := v.(json.Object) or_continue
		out = json_obj_str(o, "prompt", "")
	}
	return out
}

// A scripted web view (the real one needs WebKit and a window): what the page answers, and whether
// it has answered yet.
@(private = "file")
g_spt_page: struct {
	json:  string,
	ready: bool,
	reads: int,
}

@(private = "file")
spt_page_hook :: proc(bt: ^Browser_Tab_State) -> (string, bool) {
	g_spt_page.reads += 1
	return g_spt_page.json, g_spt_page.ready
}

// Sets what the scripted page answers (kept on the heap: app_frame frees the temp allocator).
@(private = "file")
spt_set_page :: proc(selection, text: string, loading := false, ready := true) {
	delete(g_spt_page.json)
	g_spt_page.json = strings.clone(spt_page(selection, text, loading))
	g_spt_page.ready = ready
}

@(private = "file")
spt_page :: proc(selection, text: string, loading := false) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"selection":`)
	json_write_str(&b, selection)
	strings.write_string(&b, `,"text":`)
	json_write_str(&b, text)
	fmt.sbprintf(&b, `,"loading":%v}}`, loading)
	return strings.to_string(b)
}

// Pulls, giving the app up to `wait` to answer (a page read can hold the answer back).
@(private = "file")
spt_pull_wait :: proc(peer: i32, sid: string, wait: time.Duration) -> (ctx: string, obj: json.Object, took: time.Duration) {
	_ = ac_drain(peer)
	line := fmt.tprintf(`{{"ev":"pane_context_req","request_id":"r-%s","session_id":"%s"}}`+"\n", sid, sid)
	posix.write(posix.FD(peer), raw_data(line), uint(len(line)))
	start := time.tick_now()
	got := strings.builder_make(context.temp_allocator)
	for time.tick_since(start) < wait {
		spt_frame()
		strings.write_string(&got, ac_drain(peer))
		rest := strings.to_string(got)
		for l in strings.split_lines_iterator(&rest) {
			if !strings.contains(l, `"op":"pane_context_reply"`) do continue
			v, err := json.parse(transmute([]u8)l, allocator = context.temp_allocator)
			if err != .None do continue
			o := v.(json.Object) or_continue
			ctx = json_obj_str(o, "context", "")
			cv, cerr := json.parse(transmute([]u8)ctx, allocator = context.temp_allocator)
			if cerr == .None do obj, _ = cv.(json.Object)
			return ctx, obj, time.tick_since(start)
		}
		time.sleep(5 * time.Millisecond)
	}
	return "", nil, time.tick_since(start)
}

@(test)
test_side_panes_through_app_frame :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	// A clean path: the Files index root is git's real path, and a doc outside it is dropped.
	home_raw := fmt.tprintf("%s/../build/test-homes/side-%d", #directory, os.get_pid())
	home, _ := filepath.clean(home_raw, context.allocator)
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer { wl_remove_tree(home); delete(home) }
	peer: i32 = -1
	term_slot := -1
	defer {
		ac_disconnect(&g_app.client, peer)
		if term_slot >= 0 && g_app.terms[term_slot] != nil {
			term_session_destroy(g_app.terms[term_slot])
			g_app.terms[term_slot] = nil
		}
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_dv.mode = .Changes
		field_clear(&g_app.composer_field)
	}
	out, has_out := os.lookup_env("DIRI_SIDE_PNG", context.allocator)
	g_spt.out = has_out ? out : ""
	defer if has_out do delete(out)

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	repo := spt_repo(home)
	defer delete(repo)
	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	path := fmt.tprintf("%s/state.json", dir)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)spt_state_json(repo)) == nil, "fixture written") do return
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state), "fixture loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_spt.quads = diri_os_headless_quad_buf(&g_spt.qcap)
	peer = ac_connect(&g_app.client)
	if !testing.expect(t, peer >= 0, "socketpair") do return
	// Nobody reads while the app writes: room for the largest reply (a daemon reads as it comes).
	when ODIN_OS != .Windows {
		for fd in ([]i32{peer, g_app.client.fd.?}) {
			sz: i32 = 512 * 1024
			posix.setsockopt(posix.FD(fd), posix.SOL_SOCKET, .SNDBUF, &sz, size_of(sz))
			posix.setsockopt(posix.FD(fd), posix.SOL_SOCKET, .RCVBUF, &sz, size_of(sz))
		}
	}
	// Rows move when new ones are added in front: look them up each time.
	F :: proc() -> int {return find_agent_idx_by_id(&g_app, "t-files")}
	O :: proc() -> int {return find_agent_idx_by_id(&g_app, "t-other")}
	if !testing.expect(t, F() >= 0 && O() >= 0, "both chats are rows") do return
	select_agent(&g_app, F())
	spt_settle(20)

	// No split yet: nothing rides along, and the tool says so.
	testing.expect_value(t, side_panes_block(&g_app, F()), "")
	_, none := spt_pull(peer, "t-files")
	testing.expect_value(t, json_obj_bool(none, "in_split", true), false)

	// ── Chat + Files ─────────────────────────────────────────────────────────
	// The index first: fv_open resolves against the loaded index's root, which another test may have left.
	fv_index_load_now(repo)
	testing.expect(t, diff_view_open_file(&g_app, repo, fmt.tprintf("%s/src/parser.odin", repo), 21, 1), "Files opens beside the chat")
	spt_settle(10)
	if !testing.expectf(t, g_fv.doc != nil && g_fv.doc.rel == "src/parser.odin", "parser.odin is open (doc %v, rel %q, want %q, cwd %q)", g_fv.doc != nil, g_fv.doc != nil ? g_fv.doc.rel : "", string(g_fv.want_rel[:g_fv.want_rel_len]), diff_view_cwd()) do return
	// The person selects split_cells (lines 21–27) and goes back to the chat.
	g_fv.doc.anc = Fd_Pos{20, 0}
	g_fv.doc.cur = Fd_Pos{26, 1}
	select_agent(&g_app, F())
	spt_settle(6)
	si, _ := find_split_for_agent(&g_app, F())
	if !testing.expect(t, si >= 0 && g_app.splits[si].pane_count == 2, "chat and Files share a split") do return

	block := side_panes_block(&g_app, F())
	testing.expect(t, strings.contains(block, "- Files (right): src/parser.odin, lines ") && strings.contains(block, " of 28, selected"), block)
	testing.expect(t, strings.contains(block, "selected 21:1–27:2"), block)
	testing.expect(t, strings.contains(block, "```odin\nsplit_cells :: proc(line: string) -> []string {"), block)

	// Sending carries it; the bubble shows its line, not the code; an unchanged view goes once.
	submit_prompt(&g_app, "What does this function do?")
	sent := spt_sent_prompt(peer)
	testing.expect(t, strings.has_prefix(sent, "What does this function do?\n\n<side-panes>\n"), sent)
	testing.expect(t, strings.has_suffix(sent, "\n</side-panes>"), sent)
	body, side := prompt_split_side(sent)
	testing.expect_value(t, body, "What does this function do?")
	testing.expect_value(t, user_bubble_body(sent), "What does this function do?")
	caption := side_caption_lines(side)
	if testing.expect_value(t, len(caption), 1) do testing.expect(t, strings.has_prefix(caption[0], "Files (right): src/parser.odin"), caption[0])
	spt_save("push-chat-files.txt", sent)
	submit_prompt(&g_app, "And who calls it?")
	testing.expect_value(t, spt_sent_prompt(peer), "And who calls it?")
	g_fv.doc.cur = Fd_Pos{11, 4} // the selection moves: the new view goes along
	g_fv.doc.anc = g_fv.doc.cur
	submit_prompt(&g_app, "What about this line?")
	again := spt_sent_prompt(peer)
	testing.expect(t, strings.contains(again, "cursor at 12:5"), again)
	g_fv.doc.anc = Fd_Pos{20, 0}
	g_fv.doc.cur = Fd_Pos{26, 1}

	// The sent message as the chat draws it.
	if ti := store_find_thread(&g_app.client.state, "t-files"); ti >= 0 {
		th := &g_app.client.state.threads[ti]
		append(&th.messages, Store_Message{from_user = true, model_id = strings.clone("claude-opus-5-5"), text = strings.clone(sent)})
		append(&th.messages, Store_Message{model_id = strings.clone("claude-opus-5-5"), text = strings.clone("`split_cells` splits one table row on `|` and trims each cell. Escaped pipes (`\\|`) are not handled: they split too, which is why `a\\|b` comes back as two cells.")})
		g_app.client.dirty_version += 1
		g_app.client.roster_version += 1
	}
	g_app.chat_follow.mode = Chat_End{}
	spt_settle(20)
	spt_shot("chat-files-sent")

	// Pulled: the Files pane with its selection.
	ctx, obj := spt_pull(peer, "t-files")
	spt_save("pull-chat-files.json", ctx)
	testing.expect_value(t, json_obj_bool(obj, "in_split", false), true)
	fp := spt_pane(obj, 0)
	testing.expect_value(t, json_obj_str(fp, "kind", ""), "files")
	testing.expect_value(t, json_obj_str(fp, "position", ""), "right")
	testing.expect_value(t, json_obj_str(fp, "path", ""), "src/parser.odin")
	if sel, ok := fp["selection"].(json.Object); testing.expect(t, ok, ctx) {
		testing.expect(t, strings.has_prefix(json_obj_str(sel, "text", ""), "split_cells :: proc"), ctx)
	}
	// Files asks too (it isn't an agent, but its id resolves): it sees the chat on its left.
	_, fobj := spt_pull(peer, DIFF_AGENT_ID)
	cp := spt_pane(fobj, 0)
	testing.expect_value(t, json_obj_str(cp, "kind", ""), "chat")
	testing.expect_value(t, json_obj_str(cp, "position", ""), "left")

	// Huge selection: capped in the prompt, longer when pulled.
	fv_open("src/big.odin", sync = true)
	if testing.expect(t, g_fv.doc != nil && g_fv.doc.rel == "src/big.odin", "big file open") {
		g_fv.doc.anc = Fd_Pos{0, 0}
		g_fv.doc.cur = Fd_Pos{fd_line_count(g_fv.doc) - 1, 0}
		spt_settle(3)
		hb := side_panes_block(&g_app, F())
		testing.expectf(t, len(hb) < SIDE_SEL_PUSH + 600, "huge selection block is %d bytes", len(hb))
		testing.expect(t, strings.contains(hb, "(first "), hb)
		hctx, hobj := spt_pull(peer, "t-files")
		testing.expectf(t, len(hctx) < SIDE_SEL_PULL + 2000, "pulled huge selection is %d bytes", len(hctx))
		if sel, ok := spt_pane(hobj, 0)["selection"].(json.Object); ok do testing.expect_value(t, json_obj_bool(sel, "truncated", false), true)
	}
	// Binary file: no bytes, just what it is.
	fv_open("assets/table.bin", sync = true)
	spt_settle(3)
	bb := side_panes_block(&g_app, F())
	testing.expect(t, strings.contains(bb, "Files (right): assets/table.bin, binary (12 bytes)"), bb)
	testing.expect(t, !strings.contains(bb, "```"), bb)
	_, bobj := spt_pull(peer, "t-files")
	testing.expect_value(t, json_obj_str(spt_pane(bobj, 0), "content", ""), "binary")
	// A remote chat has no Diri tools: the block doesn't point at them.
	if ti := store_find_thread(&g_app.client.state, "t-files"); ti >= 0 {
		th := &g_app.client.state.threads[ti]
		th.host = strings.clone("forge")
		rb := side_panes_block(&g_app, F(), hint = false)
		testing.expect(t, !strings.contains(rb, "diri_whoami"), rb)
		delete(th.host)
		th.host = ""
	}
	fv_open("src/parser.odin", sync = true)
	g_fv.doc.anc = Fd_Pos{20, 0}
	g_fv.doc.cur = Fd_Pos{26, 1}
	spt_settle(3)

	// ── Three panes: chat | Files | chat ─────────────────────────────────────
	select_agent(&g_app, F())
	spt_settle(3)
	focus_split_pane(&g_app, si, 1)
	testing.expect(t, split_put(&g_app, O(), g_app.active_agent, .Right, true), "a second chat joins")
	spt_settle(10)
	if !testing.expect_value(t, g_app.splits[si].pane_count, 3) do return
	_, tobj := spt_pull(peer, "t-other")
	tp0, tp1 := spt_pane(tobj, 0), spt_pane(tobj, 1)
	testing.expect_value(t, json_obj_str(tp0, "kind", ""), "chat")
	testing.expect_value(t, json_obj_str(tp0, "position", ""), "left")
	testing.expect_value(t, json_obj_str(tp1, "kind", ""), "files")
	spt_save("pull-three-panes.json", side_panes_json(&g_app, "t-other"))

	// ── Chat + chat: Files closes ────────────────────────────────────────────
	_, dpi := find_split_for_agent(&g_app, diff_agent_idx(&g_app))
	split_remove_pane(&g_app, si, dpi)
	spt_settle(6)
	cctx, cobj := spt_pull(peer, "t-other")
	spt_save("pull-chat-chat.json", cctx)
	if testing.expect_value(t, len(cobj["panes"].(json.Array) or_else nil), 1) {
		c0 := spt_pane(cobj, 0)
		testing.expect_value(t, json_obj_str(c0, "session_id", ""), "t-files")
		msgs, _ := c0["recent_messages"].(json.Array)
		testing.expect(t, len(msgs) >= 2, cctx)
		// Its own side-panes block stays out of the other chat's view of it.
		testing.expect(t, !strings.contains(cctx, "<side-panes>"), cctx)
	}
	_, back := spt_pull(peer, "t-files")
	testing.expect_value(t, json_obj_str(spt_pane(back, 0), "session_id", ""), "t-other")
	spt_shot("chat-chat")

	// ── Pane closed: nothing beside it any more ──────────────────────────────
	si2, opi := find_split_for_agent(&g_app, O())
	split_remove_pane(&g_app, si2, opi)
	spt_settle(4)
	_, gone := spt_pull(peer, "t-files")
	testing.expect_value(t, json_obj_bool(gone, "in_split", true), false)

	// ── Terminal agent + Files ───────────────────────────────────────────────
	ti := alloc_agent_at_front(&g_app)
	if !testing.expect(t, ti >= 0, "terminal row") do return
	for s in 0 ..< MAX_TERM_SESSIONS do if g_app.terms[s] == nil {term_slot = s; break}
	if !testing.expect(t, term_slot >= 0, "terminal slot") do return
	ts := term_session_create(100, 24)
	ts.agent_kind = .Codex
	g_app.terms[term_slot] = ts
	term_feed(ts, transmute([]u8)fmt.tprintf("\x1b]0;codex\x07› codex\r\n\r\n  I read src/parser.odin. split_cells drops escaped pipes.\r\n\r\n› fix it in place\r\n"))
	a := &g_app.agents[ti]
	a^ = Agent_Thread{data = Terminal_Data{slot = term_slot, agent = .Codex}, group = 0, sort_ts = diri_now_unix()}
	ws_set(a.id_buf[:], &a.id_len, "term-codex-1")
	ws_set(a.title_buf[:], &a.title_len, "Codex")
	ws_set(row_terminal(a).cwd_buf[:], &row_terminal(a).cwd_len, repo)
	select_agent(&g_app, ti)
	spt_settle(4)
	testing.expect(t, diff_view_open_file(&g_app, repo, fmt.tprintf("%s/src/parser.odin", repo), 21, 1), "Files opens beside the terminal")
	g_fv.doc.anc = Fd_Pos{20, 0}
	g_fv.doc.cur = Fd_Pos{26, 1}
	spt_settle(8)
	tctx, tobj2 := spt_pull(peer, "term-codex-1")
	spt_save("pull-terminal-files.json", tctx)
	testing.expect_value(t, json_obj_str(spt_pane(tobj2, 0), "kind", ""), "files")
	testing.expect_value(t, json_obj_str(spt_pane(tobj2, 0), "position", ""), "right")
	// And Files sees the terminal's screen.
	_, fobj2 := spt_pull(peer, DIFF_AGENT_ID)
	tp := spt_pane(fobj2, 0)
	testing.expect_value(t, json_obj_str(tp, "kind", ""), "terminal")
	testing.expect_value(t, json_obj_str(tp, "program", ""), "Codex")
	testing.expect(t, strings.contains(json_obj_str(tp, "screen", ""), "split_cells drops escaped pipes"), json_obj_str(tp, "screen", ""))
	spt_shot("terminal-files")

	// ── Changes beside the terminal: the diff lines themselves ───────────────
	// parser.odin gains a guard and a comment; big.odin is rewritten (a 4,000-line hunk, listed first).
	edited, _ := strings.replace(SPT_PARSER, "\tt.header = split_cells(lines[0])\n", "\tt.header = split_cells(lines[0])\n\tif len(t.header) == 0 do return {}, false\n", 1, context.temp_allocator)
	edited, _ = strings.replace(edited, "rows := len(lines) - 2\n", "rows := len(lines) - 2 // skip the --- row\n", 1, context.temp_allocator)
	_ = os.write_entire_file(fmt.tprintf("%s/src/parser.odin", repo), transmute([]u8)edited)
	big2 := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 4000 do fmt.sbprintf(&big2, "value_%d := compute(%d) * 2\n", i, i)
	_ = os.write_entire_file(fmt.tprintf("%s/src/big.odin", repo), transmute([]u8)strings.to_string(big2))
	g_dv.mode = .Changes
	{
		r := new(Diff_Result)
		p, label, err := diff_load(diff_view_cwd(), diff_view_tid(), .Uncommitted, runtime.heap_allocator())
		r.cwd = strings.clone(diff_view_cwd(), runtime.heap_allocator())
		r.tid = strings.clone(diff_key_tid(.Uncommitted, diff_view_tid()), runtime.heap_allocator())
		r.scope = .Uncommitted
		r.patch = p
		r.label = strings.clone(label, runtime.heap_allocator())
		r.err = strings.clone(err, runtime.heap_allocator())
		diff_cache_install(r)
	}
	g_dv.dirty = true
	spt_settle(8)
	T :: proc() -> int {return find_agent_idx_by_id(&g_app, "term-codex-1")}
	if testing.expect(t, g_dv.res != nil && len(g_dv.rows) > 0 && len(g_dv.res.patch.files) == 2, "the diff is shown") {
		// Nothing selected: the hunk at the top of the view, big.odin's 8,000 lines, cut to size.
		hctx2, hobj2 := spt_pull(peer, "term-codex-1")
		cp0 := spt_pane(hobj2, 0)
		testing.expect_value(t, json_obj_str(cp0, "kind", ""), "changes")
		testing.expectf(t, len(hctx2) < SIDE_SEL_PULL + 2000, "pulled hunk is %d bytes", len(hctx2))
		if d, ok := cp0["diff"].(json.Object); testing.expect(t, ok, hctx2) {
			testing.expect_value(t, json_obj_str(d, "of", ""), "hunk_in_view")
			testing.expect(t, strings.has_prefix(json_obj_str(d, "hunk", ""), "@@ -1,4000 +1,4000 @@"), json_obj_str(d, "hunk", ""))
			testing.expect(t, strings.has_prefix(json_obj_str(d, "text", ""), "-value_0 := compute(0)\n"), hctx2)
			testing.expect_value(t, json_obj_bool(d, "truncated", false), true)
		}
		hb2 := side_panes_block(&g_app, T())
		testing.expectf(t, len(hb2) < SIDE_SEL_PUSH + 600, "pushed hunk block is %d bytes", len(hb2))
		testing.expect(t, strings.contains(hb2, ", hunk @@ -1,4000 +1,4000 @@") && strings.contains(hb2, "```diff\n-value_0") && strings.contains(hb2, "(first "), hb2)
		// New lines 11–13 of parser.odin selected: just those, signed.
		pf := -1
		for f, k in g_dv.res.patch.files do if f.new_path == "src/parser.odin" do pf = k
		g_dv.sel = Diff_Sel{active = true, file = i32(pf), side = DIFF_SIDE_NEW, head_side = DIFF_SIDE_NEW, anchor = 11, head = 13}
		diff_view_sel_rows(&g_dv)
		spt_settle(3)
		want :: " \tt.header = split_cells(lines[0])\n-\trows := len(lines) - 2\n+\tif len(t.header) == 0 do return {}, false\n+\trows := len(lines) - 2 // skip the --- row"
		sctx, sobj := spt_pull(peer, "term-codex-1")
		spt_save("pull-changes-selection.json", sctx)
		if d, ok := spt_pane(sobj, 0)["diff"].(json.Object); testing.expect(t, ok, sctx) {
			testing.expect_value(t, json_obj_str(d, "of", ""), "selection")
			testing.expect_value(t, json_obj_str(d, "text", ""), want)
			testing.expect_value(t, json_obj_bool(d, "truncated", true), false)
		}
		db := side_panes_block(&g_app, T())
		spt_save("push-changes-selection.txt", db)
		testing.expect(t, strings.contains(db, "selected lines 11–13\n```diff\n" + want + "\n```"), db)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/src/parser.odin", repo), transmute([]u8)string(SPT_PARSER))
	g_dv.sel = {}
	g_dv.mode = .Files

	// ── Chat + browser ───────────────────────────────────────────────────────
	g_side_page_hook = spt_page_hook
	bslot := -1
	defer {
		g_side_page_hook = nil
		delete(g_spt_page.json)
		g_spt_page = {}
		if bslot >= 0 {
			g_app.browser_used[bslot] = false
			pg := &g_side_pages[bslot]
			delete(pg.url); delete(pg.selection); delete(pg.text)
			pg^ = {}
		}
	}
	select_agent(&g_app, F())
	spt_settle(3)
	bi := create_browser_session(&g_app, 0, "") // no URL: no web view is made
	if !testing.expect(t, bi >= 0, "browser row") do return
	bslot = row_browser_slot(&g_app.agents[bi]) or_else -1
	bt := &g_app.browsers[bslot]
	ws_set(bt.url_buf[:], &bt.url_len, "https://odin-lang.org/docs/overview/")
	ws_set(bt.title_buf[:], &bt.title_len, "Overview | Odin Programming Language")
	B :: proc() -> int {
		for i in 0 ..< g_app.agent_count do if row_kind(&g_app.agents[i]) == .Browser do return i
		return -1
	}
	select_agent(&g_app, F())
	spt_settle(3)
	testing.expect(t, split_put(&g_app, B(), g_app.active_agent, .Right, true), "the browser joins the chat")
	spt_settle(6)
	page_text := "Overview\nOdin is a general-purpose programming language with distinct typing.\nstrings.split_iterator splits a string by a separator, returning one piece per call."
	sel_text :: "strings.split_iterator splits a string by a separator, returning one piece per call."

	// The page answers in time: the selection and the visible text come back.
	spt_set_page(sel_text, page_text)
	bctx, brobj, _ := spt_pull_wait(peer, "t-files", 2 * time.Second)
	spt_save("pull-chat-browser.json", bctx)
	bp := spt_pane(brobj, 0)
	testing.expect_value(t, json_obj_str(bp, "kind", ""), "browser")
	testing.expect_value(t, json_obj_str(bp, "url", ""), "https://odin-lang.org/docs/overview/")
	testing.expect_value(t, json_obj_bool(bp, "page_read", false), true)
	testing.expect_value(t, json_obj_str(bp, "visible_text", ""), page_text)
	if sel, ok := bp["selection"].(json.Object); testing.expect(t, ok, bctx) do testing.expect_value(t, json_obj_str(sel, "text", ""), sel_text)
	// Sending uses that read: the selection rides along without asking the page again.
	reads := g_spt_page.reads
	select_agent(&g_app, F())
	spt_settle(2)
	submit_prompt(&g_app, "Is this why escaped pipes split?")
	bsent := spt_sent_prompt(peer)
	spt_save("push-chat-browser.txt", bsent)
	testing.expect(t, strings.contains(bsent, "- Browser (right), text selected: \"Overview | Odin Programming Language\" https://odin-lang.org/docs/overview/\n```text\n" + sel_text + "\n```"), bsent)
	testing.expect_value(t, g_spt_page.reads, reads)
	if ti := store_find_thread(&g_app.client.state, "t-files"); ti >= 0 {
		th := &g_app.client.state.threads[ti]
		append(&th.messages, Store_Message{from_user = true, model_id = strings.clone("claude-opus-5-5"), text = strings.clone(bsent)})
		g_app.client.dirty_version += 1
		g_app.client.roster_version += 1
	}
	g_app.chat_follow.mode = Chat_End{}
	spt_settle(20)
	spt_shot("chat-browser-sent")

	// No selection on the page: the visible text, no selection, and the push is the title line alone.
	spt_set_page("", page_text)
	_, nobj, _ := spt_pull_wait(peer, "t-files", 2 * time.Second)
	np := spt_pane(nobj, 0)
	_, has_sel := np["selection"]
	testing.expect(t, !has_sel, "no selection field")
	testing.expect_value(t, json_obj_str(np, "visible_text", ""), page_text)
	nb := side_panes_block(&g_app, F())
	testing.expect(t, strings.contains(nb, "odin-lang.org/docs/overview/\n") && !strings.contains(nb, "```"), nb)

	// Still loading: said so, with what has loaded.
	spt_set_page("", "Overview", loading = true)
	_, lobj, _ := spt_pull_wait(peer, "t-files", 2 * time.Second)
	testing.expect_value(t, json_obj_bool(spt_pane(lobj, 0), "loading", false), true)

	// A huge page and selection: the visible text cut to 4 KB, the selection to 16 KB / 1,500 bytes.
	huge := strings.repeat("A long paragraph of documentation text. ", 3000)
	defer delete(huge)
	spt_set_page(huge, huge)
	hpctx, hpobj, _ := spt_pull_wait(peer, "t-files", 2 * time.Second)
	hp := spt_pane(hpobj, 0)
	testing.expectf(t, len(json_obj_str(hp, "visible_text", "")) <= SIDE_SCREEN_MAX, "visible text %d bytes", len(json_obj_str(hp, "visible_text", "")))
	testing.expect_value(t, json_obj_bool(hp, "visible_text_truncated", false), true)
	if sel, ok := hp["selection"].(json.Object); testing.expect(t, ok, "huge selection") {
		testing.expect_value(t, json_obj_bool(sel, "truncated", false), true)
		testing.expect_value(t, json_obj_int(sel, "bytes", 0), len(strings.trim_space(huge)))
	}
	testing.expectf(t, len(hpctx) < SIDE_SEL_PULL + SIDE_SCREEN_MAX + 2000, "pulled huge page is %d bytes", len(hpctx))
	hpb := side_panes_block(&g_app, F())
	testing.expectf(t, len(hpb) < SIDE_SEL_PUSH + 600, "pushed huge page block is %d bytes", len(hpb))

	// The page never answers: the reply goes after the wait with title and URL only.
	spt_set_page("", "", ready = false)
	g_side_pages[bslot].have = false
	tctx3, tobj3, took := spt_pull_wait(peer, "t-files", 3 * time.Second)
	spt_save("pull-chat-browser-timeout.json", tctx3)
	tp3 := spt_pane(tobj3, 0)
	testing.expect_value(t, json_obj_str(tp3, "url", ""), "https://odin-lang.org/docs/overview/")
	testing.expect_value(t, json_obj_bool(tp3, "page_read", true), false)
	testing.expectf(t, took >= 350 * time.Millisecond && took < 1500 * time.Millisecond, "timed-out answer took %v", took)
	testing.expect_value(t, len(g_side_pending), 0)
	// Focus leaving the browser for the chat starts a read, so the next send knows the selection.
	spt_set_page(sel_text, page_text)
	if sp_i, bpi := find_split_for_agent(&g_app, B()); sp_i >= 0 {
		focus_split_pane(&g_app, sp_i, bpi)
		_, cpi := find_split_for_agent(&g_app, F())
		focus_split_pane(&g_app, sp_i, cpi)
	}
	testing.expect(t, strings.contains(side_panes_block(&g_app, F()), sel_text), "selection read on leaving the page")

	// No web view at all (Linux, Windows, an empty tab): title and URL, at once.
	g_side_page_hook = nil
	g_side_pages[bslot].have = false
	g_side_pages[bslot].reading = false
	_, wobj, wtook := spt_pull_wait(peer, "t-files", 2 * time.Second)
	testing.expect_value(t, json_obj_bool(spt_pane(wobj, 0), "page_read", true), false)
	testing.expectf(t, wtook < 300 * time.Millisecond, "no-web-view answer took %v", wtook)

	log.infof("side panes: push %d bytes, pull %d bytes (chat + Files); browser push %d, pull %d", len(sent), len(ctx), len(bsent), len(bctx))
}

@(test)
test_side_panes_prompt_block_parsing :: proc(t: ^testing.T) {
	p := "Fix this\n\n<side-panes>\nOpen beside this chat (diri_whoami reads more):\n- Files (right): a.odin, lines 1–9 of 9, selected 2:1–3:4\n```odin\n- not a pane\n```\n- Chat (left): \"x\", session t-1\n</side-panes>"
	body, block := prompt_split_side(p)
	testing.expect_value(t, body, "Fix this")
	lines := side_caption_lines(block)
	if testing.expect_value(t, len(lines), 2) {
		testing.expect_value(t, lines[0], "Files (right): a.odin, lines 1–9 of 9, selected 2:1–3:4")
		testing.expect_value(t, lines[1], "Chat (left): \"x\"")
	}
	// Quotes in front still come apart; the block is not body text.
	q := strings.concatenate({"> quoted\n\nmine", p[len("Fix this"):]}, context.temp_allocator)
	testing.expect_value(t, user_bubble_body(q), "mine")
	// Text that merely mentions the tag is left alone.
	testing.expect_value(t, prompt_strip_side("what is <side-panes>?"), "what is <side-panes>?")
	testing.expect_value(t, prompt_strip_side("ends with </side-panes>"), "ends with </side-panes>")
	// A provisional title is about the typed text.
	testing.expect_value(t, clean_provisional_title(strings.concatenate({"hi", p[len("Fix this"):]}, context.temp_allocator)), "hi")
}

@(test)
test_side_panes_relation :: proc(t: ^testing.T) {
	// (0 | (1 / 2)): 1 sits above 2, both right of 0.
	sp := Split_Tab{active = true, pane_count = 3, node_count = 5}
	sp.nodes[0] = Split_Node{dir = .Row, a = 1, b = 2, ratio = 0.5}
	sp.nodes[1] = Split_Node{dir = .Leaf, pane = 0}
	sp.nodes[2] = Split_Node{dir = .Column, a = 3, b = 4, ratio = 0.5}
	sp.nodes[3] = Split_Node{dir = .Leaf, pane = 1}
	sp.nodes[4] = Split_Node{dir = .Leaf, pane = 2}
	testing.expect_value(t, side_relation(&sp, 0, 1), "right")
	testing.expect_value(t, side_relation(&sp, 0, 2), "right")
	testing.expect_value(t, side_relation(&sp, 1, 0), "left")
	testing.expect_value(t, side_relation(&sp, 1, 2), "below")
	testing.expect_value(t, side_relation(&sp, 2, 1), "above")
}

// The daemon hands the question to the app and the answer back to the asker; with no app it
// answers at once, and an asker that goes away leaves nothing behind.
@(test)
test_side_panes_daemon_route :: proc(t: ^testing.T) {
	d: Daemon
	d.listen_fd = -1
	defer {
		for &c in d.clients {
			delete(c.rx_buf)
			delete(c.tx)
		}
		delete(d.clients)
		delete(g_side_routes)
		g_side_routes = nil
	}
	ask, app: [2]posix.FD
	testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &ask) == .OK)
	testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &app) == .OK)
	defer for fd in ([]posix.FD{ask[0], ask[1], app[0], app[1]}) do posix.close(fd)
	diri_fd_set_blocking(i32(ask[1]), 0)
	diri_fd_set_blocking(i32(app[1]), 0)
	append(&d.clients, Daemon_Client_Conn{fd = i32(ask[0])})

	// No app connected: answered at once, empty.
	daemon_handle_client_line(&d, i32(ask[0]), `{"op":"pane_context","request_id":"r1","session_id":"t-1"}`)
	testing.expect_value(t, side_panes_await(i32(ask[1]), "r1", 200, context.temp_allocator), "")
	testing.expect_value(t, len(g_side_routes), 0)

	// With the app: the question goes to it only, the answer back to the asker.
	append(&d.clients, Daemon_Client_Conn{fd = i32(app[0]), is_app = true})
	daemon_handle_client_line(&d, i32(ask[0]), `{"op":"pane_context","request_id":"r2","session_id":"t-1"}`)
	testing.expect_value(t, strings.trim_space(ac_drain(i32(app[1]))), `{"ev":"pane_context_req","request_id":"r2","session_id":"t-1"}`)
	daemon_handle_client_line(&d, i32(app[0]), `{"op":"pane_context_reply","request_id":"r2","context":"{\"in_split\":true,\"panes\":[]}"}`)
	testing.expect_value(t, side_panes_await(i32(ask[1]), "r2", 500, context.temp_allocator), `{"in_split":true,"panes":[]}`)
	testing.expect_value(t, len(g_side_routes), 0)

	// The asker gives up before the app answers.
	daemon_handle_client_line(&d, i32(ask[0]), `{"op":"pane_context","request_id":"r3","session_id":"t-1"}`)
	testing.expect_value(t, len(g_side_routes), 1)
	side_panes_client_gone(i32(ask[0]))
	testing.expect_value(t, len(g_side_routes), 0)
	daemon_handle_client_line(&d, i32(app[0]), `{"op":"pane_context_reply","request_id":"r3","context":"{}"}`) // goes nowhere
}

// diri_whoami end to end against a scripted daemon: its state, then the app's answer about the
// panes, which arrives after a state frame on the same connection.
@(private = "file")
Spt_Fake :: struct {
	lfd:  i32,
	done: bool,
}

@(private = "file")
spt_fake_serve :: proc(f: ^Spt_Fake) {
	for _ in 0 ..< 2 {
		fd: i32 = -1
		for _ in 0 ..< 300 {
			if fd = diri_uds_accept(f.lfd); fd >= 0 do break
			time.sleep(10 * time.Millisecond)
		}
		if fd < 0 do return
		rx: [dynamic]u8
		line, ok := mcp_uds_read_line(fd, &rx, 2000)
		if ok && line == GREET_QUIET_LINE do line, ok = mcp_uds_read_line(fd, &rx, 2000)
		delete(rx)
		if !ok {
			diri_fd_close(fd)
			continue
		}
		state := `{"ev":"state","state":{"version":1,"prefs":{},"groups":[],"threads":[{"id":"t-1","group_idx":0,"title":"Parser","cwd":"/tmp","model_id":"claude-opus-5-5","messages":[]}]}}` + "\n"
		_ = diri_fd_write_all(fd, raw_data(state), i32(len(state)))
		if strings.contains(line, `"op":"pane_context"`) {
			v, _ := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
			rid := json_obj_str(v.(json.Object), "request_id", "")
			reply := strings.concatenate({side_reply_line(rid, `{"session_id":"t-1","in_split":true,"panes":[{"kind":"files","path":"src/parser.odin"}]}`), "\n"}, context.temp_allocator)
			_ = diri_fd_write_all(fd, raw_data(reply), i32(len(reply)))
		}
		time.sleep(50 * time.Millisecond)
		diri_fd_close(fd)
	}
}

@(test)
test_side_panes_in_whoami :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	base := os.get_env("TMPDIR", context.temp_allocator)
	if len(base) == 0 do base = "/tmp"
	sock := fmt.tprintf("%s/diri-side-%d.sock", strings.trim_right(base, "/"), diri_getpid())
	os.remove(sock)
	f := new(Spt_Fake)
	defer free(f)
	f.lfd = diri_uds_listen(strings.clone_to_cstring(sock, context.temp_allocator))
	defer { diri_fd_close(f.lfd); os.remove(sock) }
	if !testing.expect(t, f.lfd >= 0, "fake daemon listens") do return
	th := thread.create_and_start_with_poly_data(f, spt_fake_serve, init_context = runtime.default_context())
	defer { thread.join(th); thread.destroy(th) }

	srv := Mcp_Server{sock_path = sock, caller_session_id = "t-1"}
	reply, _ := mcp_handle_jsonrpc_line(&srv, `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"diri_whoami","arguments":{}}}`, context.temp_allocator)
	v, err := json.parse(transmute([]u8)reply, allocator = context.temp_allocator)
	if !testing.expect(t, err == .None, reply) do return
	content := v.(json.Object)["result"].(json.Object)["content"].(json.Array)[0].(json.Object)
	text := json_obj_str(content, "text", "")
	w, werr := json.parse(transmute([]u8)text, allocator = context.temp_allocator)
	if !testing.expect(t, werr == .None, text) do return
	sp, ok := w.(json.Object)["side_panes"].(json.Object)
	if !testing.expect(t, ok, text) do return
	testing.expect_value(t, json_obj_bool(sp, "in_split", false), true)
	testing.expect(t, strings.contains(text, `"path":"src/parser.odin"`), text)
}
