package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "core:unicode"
import "core:unicode/utf8"

// Find in chat / terminal (chat_find.odin). The matching pieces are tested directly; the bar,
// its keys, highlights and scrolling go through the real app_frame (headless Metal) on a fixture
// chat in a scratch HOME. DIRI_FIND_PNG=<dir> also writes light and dark frames.

@(private = "file")
fq :: proc(q: string) -> []rune {
	out := make([dynamic]rune, context.temp_allocator)
	find_fold_query(q, &out)
	return out[:]
}

@(test)
test_find_ranges_case_insensitive :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	hits := make([dynamic][2]int, context.temp_allocator)
	find_ranges("Parser parser PARSER pars", fq("parser"), &hits)
	testing.expect_value(t, len(hits), 3)
	testing.expect_value(t, hits[0], [2]int{0, 6})
	testing.expect_value(t, hits[2], [2]int{14, 20})

	clear(&hits)
	find_ranges("Ärger, ärger und ÄRGER", fq("äRG"), &hits) // beyond ASCII
	testing.expect_value(t, len(hits), 3)

	clear(&hits)
	find_ranges("aaaa", fq("aa"), &hits) // no overlap
	testing.expect_value(t, len(hits), 2)

	clear(&hits)
	find_ranges("anything", fq(""), &hits)
	testing.expect_value(t, len(hits), 0)
	testing.expect_value(t, find_count("no match here", fq("zebra")), 0)
}

@(test)
test_find_step_wraps :: proc(t: ^testing.T) {
	testing.expect_value(t, find_step(0, 3, 1), 1)
	testing.expect_value(t, find_step(2, 3, 1), 0) // past the last: the first
	testing.expect_value(t, find_step(0, 3, -1), 2) // before the first: the last
	testing.expect_value(t, find_step(-1, 3, 1), 0)
	testing.expect_value(t, find_step(-1, 3, -1), 2)
	testing.expect_value(t, find_step(1, 0, 1), -1)
}

@(test)
test_find_plain_md_is_what_reads :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	p := find_plain_md("# Title\n\nSee **the parser** and [docs](https://parser.example).\n\n```\nlet parser = 1\n```\n")
	testing.expect(t, strings.contains(p, "See the parser and docs."), p)
	testing.expect(t, !strings.contains(p, "**") && !strings.contains(p, "https://"), "no markup or link targets")
	testing.expect(t, strings.contains(p, "let parser = 1"), "code lines")
	testing.expect_value(t, find_count(p, fq("parser")), 2)
	testing.expect_value(t, find_plain_user("one\r\ntwo"), "one\ntwo")
}

@(test)
test_find_pieces_highlight_ranges :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	run :: proc(x, y: f32, s: string) -> Words_Text_Run {
		return Words_Text_Run{r = Rect{x, y, f32(len(s)) * 7, 20}, y_doc = y, text = s, size_pt = 13}
	}
	// "The table parser" wrapped after "table ", then a new block starting "Parser".
	runs := []Words_Text_Run{
		run(0, 0, "The"), run(21, 0, " "), run(28, 0, "table"), run(63, 0, " "),
		run(0, 20, "parser"), run(0, 50, "Parser,"), run(49, 50, " "), run(56, 50, "again"),
	}
	pieces := make([dynamic]Find_Piece, context.temp_allocator)
	n := find_pieces(runs, fq("parser"), 5, &pieces)
	testing.expect_value(t, n, 2)
	testing.expect_value(t, len(pieces), 2)
	testing.expect_value(t, pieces[0], Find_Piece{run = 4, b0 = 0, b1 = 6, ord = 5})
	testing.expect_value(t, pieces[1], Find_Piece{run = 5, b0 = 0, b1 = 6, ord = 6})

	// A match across a wrapped line is one hit in two pieces.
	clear(&pieces)
	n = find_pieces(runs, fq("table parser"), 0, &pieces)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, len(pieces), 3) // "table", " ", "parser"
	testing.expect_value(t, pieces[0].run, 2)
	testing.expect_value(t, pieces[2].run, 4)

	// Blocks don't run together: "parser" + "Parser," is not "parserparser".
	clear(&pieces)
	testing.expect_value(t, find_pieces(runs, fq("parserparser"), 0, &pieces), 0)
	// Part of a word.
	clear(&pieces)
	_ = find_pieces(runs, fq("ars"), 0, &pieces)
	testing.expect_value(t, pieces[0], Find_Piece{run = 4, b0 = 1, b1 = 4, ord = 0})
}

@(test)
test_find_terminal_rows :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // g_find is app-wide
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	ts := term_session_create(40, 6)
	defer term_session_destroy(ts)
	for i in 0 ..< 30 {
		line := i % 10 == 3 ? fmt.tprintf("row %d: Needle here and needle\r\n", i) : fmt.tprintf("row %d: hay\r\n", i)
		term_feed(ts, transmute([]u8)line)
	}
	ms := make([dynamic]Find_Term_Match, context.temp_allocator)
	find_term_scan(ts, fq("needle"), &ms)
	testing.expect_value(t, len(ms), 6) // rows 3, 13, 23: two each
	testing.expect_value(t, ms[0].row, i64(3))
	testing.expect_value(t, ms[0].c0, i32(7))
	testing.expect_value(t, ms[0].c1, i32(13))
	testing.expect_value(t, ms[1].c0, i32(23))

	// Through the bar's state: the current match is painted apart from the others, and a match
	// in history scrolls into view.
	saved := g_find
	defer g_find = saved
	g_find = {}
	g_find.open, g_find.kind, g_find.term, g_find.cur = true, .Term, ts, -1
	g_find.field.ext = g_find.store[:]
	_ = field_append_text(&g_find.field, "NEEDLE", false)
	defer chat_find_close(nil)
	testing.expect(t, chat_find_term_on(ts), "matches found")
	cur, total := chat_find_count()
	testing.expect_value(t, total, 6)
	testing.expect(t, cur >= 1, "a current match is chosen")
	g_find.cur = 2 // row 13
	mask: [FIND_TERM_ROW_MAX]u8
	testing.expect(t, chat_find_term_row(13, mask[:]), "row 13 has matches")
	testing.expect_value(t, mask[8], u8(2)) // "row 13: " is one column wider than "row 3: "
	testing.expect_value(t, mask[13], u8(2))
	testing.expect_value(t, mask[14], u8(0))
	testing.expect_value(t, mask[24], u8(1))
	mask = {}
	testing.expect(t, !chat_find_term_row(14, mask[:]), "row 14 has none")

	ts.scroll_offset = 0
	g_find.reveal = 1
	quads := make([]Quad, 4096)
	defer delete(quads)
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = Rect{0, 0, 600, 200}}
	th := theme_dark()
	_ = chat_find_term_end(&dl, ts, Rect{0, 0, 600, 200}, &th)
	top := term_window_to_abs_row(ts, 0)
	testing.expectf(t, 13 >= top && 13 < top + i64(term_active_screen(ts).rows), "row 13 in view (top %d)", top)

	chat_find_close(nil)
	testing.expect(t, !g_find.open && len(g_find.tmatches) == 0, "closed: nothing left to paint")
	testing.expect(t, !chat_find_term_on(ts), "no highlights once closed")
}

// ── Through app_frame ────────────────────────────────────────────────────────

FT_W :: f32(1180)
FT_H :: f32(760)

@(private = "file")
g_ft: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	png:   string,
}

@(private = "file")
ft_frame :: proc(events: []Event = nil) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), FT_W, FT_H, 1.0 / 60, g_ft.quads, g_ft.qcap, &g_ft.qc, &g_ft.bg, &dark, &ime)
}

@(private = "file")
ft_settle :: proc(n := 12) {
	for _ in 0 ..< n do ft_frame()
}

@(private = "file")
ft_key :: proc(key: Key_Code, mods: u32 = 0) {
	ev := [1]Event{{kind = .Key_Down, key = key, mods = mods}}
	ft_frame(ev[:])
	ft_settle(4)
}

@(private = "file")
ft_type :: proc(s: string) {
	ev := Event{kind = .Text, text_len = i32(len(s))}
	copy(ev.text[:], s)
	evs := [1]Event{ev}
	ft_frame(evs[:])
	ft_settle(10)
}

@(private = "file")
ft_shot :: proc(name: string) {
	if len(g_ft.png) == 0 do return
	path := fmt.aprintf("%s/%s.png", g_ft.png, name)
	defer delete(path)
	ft_frame()
	bg := g_ft.bg
	bg[3] = 1
	cp := strings.clone_to_cstring(path)
	defer delete(cp)
	_ = diri_os_headless_render_png(cp, g_ft.qc, FT_W, FT_H, &bg[0])
}

// The current-match highlight drawn this frame, if any.
@(private = "file")
ft_current_quad :: proc() -> (Quad, bool) {
	th := theme_dark()
	want := find_hit_color(&th, true)
	for q in g_ft.quads[:g_ft.qc] {
		if q.kind == 0 && abs(q.r - want[0]) < 0.01 && abs(q.g - want[1]) < 0.01 && abs(q.b - want[2]) < 0.01 && q.w > 2 && q.h > 4 do return q, true
	}
	return {}, false
}

@(private = "file")
ft_state_json :: proc(home: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-find"}},"groups":[{{"name":"parser","path":"%s"}}],"threads":[`, home)
	fmt.sbprintf(&b, `{{"id":"t-find","group_idx":0,"title":"Table parser","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, home, diri_now_unix())
	msg :: proc(b: ^strings.Builder, user: bool, text: string, first := false) {
		if !first do strings.write_byte(b, ',')
		fmt.sbprintf(b, `{{"from_user":%v,"model_id":"claude-opus-5-5","text":`, user)
		json_write_str(b, text)
		strings.write_string(b, `,"steps":[]}`)
	}
	msg(&b, true, "Why does the table parser drop the last row?", true)
	msg(&b, false, "The **parser** stops one line early: `rows - 1` is used as the bound.\n\n```odin\nfor i in 0 ..< rows - 1 do parse_row(i)\n```\n\nChange it to `rows` and the last row comes back.")
	for k in 0 ..< 6 {
		msg(&b, true, fmt.tprintf("And step %d?", k + 1))
		msg(&b, false, fmt.tprintf("Step %d keeps the widths as they were measured. Nothing else in this reply mentions it, so the view has to move between matches.\n\nThe cache is keyed by width.", k + 1))
	}
	msg(&b, true, "Does the Parser handle empty tables?")
	msg(&b, false, "Yes. An empty table is a header with no rows; the parser returns it unchanged.")
	strings.write_string(&b, "]}]}")
	return strings.to_string(b)
}

@(test)
test_find_in_chat_bar :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/chat-find-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer { wl_remove_tree(home); delete(home) }
	defer {
		chat_find_close(&g_app)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
	}
	png, has_png := os.lookup_env("DIRI_FIND_PNG", context.allocator)
	g_ft.png = has_png ? png : ""
	defer if has_png do delete(png)

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	path := fmt.tprintf("%s/state.json", dir)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)ft_state_json(home)) == nil, "fixture written") do return
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state), "fixture loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-find" do select_agent(&g_app, ai)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_ft.quads = diri_os_headless_quad_buf(&g_ft.qcap)
	ft_settle(30)
	if !testing.expect(t, row_kind(&g_app.agents[g_app.active_agent]) == .Chat, "the fixture chat is open") do return
	back := g_app.beh.focused_id

	ft_shot("chat-dark")

	// ⌘F opens the bar with the keyboard; typing searches.
	ft_key(.F, MOD_CMD)
	testing.expect(t, chat_find_is_open() && chat_find_focused(&g_app), "⌘F opens the bar, focused")
	ft_shot("find-empty-dark")
	ft_type("PARSER")
	cur, total := chat_find_count()
	// Prompt 1, the reply (bold "parser"; the code block has none), the last prompt and reply.
	testing.expect_value(t, total, 4)
	testing.expectf(t, cur >= 1 && cur <= total, "a current match (%d of %d)", cur, total)
	q, seen := ft_current_quad()
	testing.expect(t, seen, "the current match is painted")
	vp_top := f32(40)
	testing.expectf(t, seen && q.y > vp_top && q.y + q.h < FT_H - 60, "and in view (y %.0f)", q.y)
	ft_shot("find-dark")

	// Return walks forward and wraps; ⇧Return and ⇧⌘G walk back.
	start := cur
	for _ in 0 ..< total do ft_key(.Enter)
	cur, _ = chat_find_count()
	testing.expect_value(t, cur, start)
	ft_key(.Enter, MOD_SHIFT)
	c2, _ := chat_find_count()
	testing.expect_value(t, c2, find_step(start - 1, total, -1) + 1)
	ft_key(.G, MOD_CMD)
	c3, _ := chat_find_count()
	testing.expect_value(t, c3, start)
	ft_key(.G, MOD_CMD | MOD_SHIFT)
	ft_key(.G, MOD_CMD | MOD_SHIFT)
	c4, _ := chat_find_count()
	testing.expect_value(t, c4, find_step(find_step(start - 1, total, -1), total, -1) + 1)
	// The first match is at the top of the chat, far above the end: it is brought into view.
	for {
		c, _ := chat_find_count()
		if c == 1 do break
		ft_key(.Enter)
	}
	ft_settle(10)
	q, seen = ft_current_quad()
	testing.expectf(t, seen && q.y > vp_top && q.y + q.h < FT_H - 60, "the first match scrolled into view (y %.0f)", q.y)

	// Light theme.
	toggle_dark_mode(&g_app)
	ft_settle(10)
	ft_shot("find-light")
	toggle_dark_mode(&g_app)
	ft_settle(4)

	// No results.
	ft_type("zz")
	_, total = chat_find_count()
	testing.expect_value(t, total, 0)
	_, seen = ft_current_quad()
	testing.expect(t, !seen, "nothing painted without matches")

	// Escape closes the bar, clears the highlights and gives the keyboard back.
	ft_key(.Escape)
	testing.expect(t, !chat_find_is_open(), "Escape closes")
	testing.expect_value(t, g_app.beh.focused_id, back)
	_, seen = ft_current_quad()
	testing.expect(t, !seen, "no highlight after closing")
	_, total = chat_find_count()
	testing.expect_value(t, total, 0)

	// Reopening keeps the last search, selected, so typing replaces it.
	ft_key(.F, MOD_CMD)
	testing.expect_value(t, chat_find_query(), "PARSERzz")
	ft_type("table")
	testing.expect_value(t, chat_find_query(), "table")
	_, total = chat_find_count()
	testing.expect_value(t, total, 3)
	ft_key(.Escape)

	// The key is chat.find's (keybindings.odin): moved to ⌘E, ⌘F no longer opens the bar.
	keys_load_text(&g_keys, `[{"key": "cmd+f", "command": "-chat.find"}, {"key": "cmd+e", "command": "chat.find"}]`)
	defer keys_load_text(&g_keys, "")
	ft_key(.F, MOD_CMD)
	testing.expect(t, !chat_find_is_open(), "⌘F does nothing once chat.find has another key")
	e_ev := Event{kind = .Key_Down, key = .Unknown, mods = MOD_CMD, text_len = 1}
	e_ev.text[0] = 'e'
	evs := [1]Event{e_ev}
	ft_frame(evs[:])
	ft_settle(4)
	testing.expect(t, chat_find_is_open() && chat_find_focused(&g_app), "its new key opens the bar")
	ft_key(.Escape)
}

// The terminal bar and its highlights, drawn straight from draw_terminal_pane.
@(test)
test_find_terminal_render :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	png, has_png := os.lookup_env("DIRI_FIND_PNG", context.allocator)
	defer if has_png do delete(png)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	ts := term_session_create(80, 20)
	defer term_session_destroy(ts)
	lines := []string{
		"$ grep -rn parser src/",
		"src/table.odin:12:  parser := table_parser_make()",
		"src/table.odin:40:  rows := parser_rows(&parser)",
		"src/notes.odin:8:   // the Parser keeps open blocks",
		"$ ",
	}
	for l in lines do term_feed(ts, transmute([]u8)fmt.tprintf("%s\r\n", l))
	saved := g_find
	defer g_find = saved
	for dark in ([]bool{true, false}) {
		g_find = {}
		g_find.open, g_find.kind, g_find.term, g_find.cur = true, .Term, ts, -1
		g_find.field.ext = g_find.store[:]
		_ = field_append_text(&g_find.field, "parser", false)
		th := dark ? theme_dark() : theme_light()
		dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, 760, 360}}
		draw_rect(&dl, Rect{0, 0, 760, 360}, surface_color(&th, 1))
		_ = draw_terminal_pane(&dl, ts, Rect{0, 0, 760, 360}, true, &th, 0)
		cur, total := chat_find_count()
		testing.expect_value(t, total, 6)
		testing.expect(t, cur >= 1, "current match")
		want := find_hit_color(&th, true)
		painted := false
		for q in quads[:dl.count] do if q.kind == 0 && abs(q.r - want[0]) < 0.01 && abs(q.g - want[1]) < 0.01 && abs(q.b - want[2]) < 0.01 do painted = true
		testing.expect(t, painted, "the current match is painted")
		if has_png {
			bg := surface_color(&th, 1)
			bg[3] = 1
			cp := strings.clone_to_cstring(fmt.tprintf("%s/find-terminal-%s.png", png, dark ? "dark" : "light"), context.temp_allocator)
			_ = diri_os_headless_render_png(cp, dl.count, 760, 360, &bg[0])
		}
		chat_find_close(nil)
	}
}

@(test)
test_find_key_leaves_web_pages_alone :: proc(t: ^testing.T) {
	// A focused web page keeps ⌘F / ⌘G; otherwise they reach the app's key handling.
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.F), MOD_CMD, 'f', true), 0)
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.G), MOD_CMD, 'g', true), 0)
}

@(private = "file")
find_fold_ref :: proc(r: rune) -> rune {
	if r < 0x80 {
		if r >= 'A' && r <= 'Z' do return r + 32
		return r
	}
	return unicode.to_lower(r)
}

@(private = "file")
find_ranges_reference :: proc(s: string, qr: []rune, out: ^[dynamic][2]int) {
	if len(qr) == 0 do return
	i := 0
	for i < len(s) {
		j, k := i, 0
		for k < len(qr) && j < len(s) {
			r, n := utf8.decode_rune_in_string(s[j:])
			if find_fold_ref(r) != qr[k] do break
			j += n
			k += 1
		}
		if k == len(qr) {
			append(out, [2]int{i, j})
			i = j
			continue
		}
		_, n := utf8.decode_rune_in_string(s[i:])
		i += max(n, 1)
	}
}

@(private = "file")
find_term_scan_reference :: proc(ts: ^Term_Session, qr: []rune, out: ^[dynamic]Find_Term_Match) {
	clear(out)
	if len(qr) == 0 do return
	sc := term_active_screen(ts)
	sb := ts.use_alt ? 0 : len(ts.sb_lines)
	runes := make([dynamic]rune, 0, max(sc.cols, 16), context.temp_allocator)
	cols := make([dynamic]i32, 0, max(sc.cols, 16), context.temp_allocator)
	ends := make([dynamic]i32, 0, max(sc.cols, 16), context.temp_allocator)
	for row in 0 ..< sb + sc.rows {
		cells: []Term_Cell
		if row < sb {
			cells = ts.sb_lines[row][:]
		} else {
			y := row - sb
			if (y + 1) * sc.cols > len(sc.cells) do break
			cells = sc.cells[y * sc.cols:(y + 1) * sc.cols]
		}
		clear(&runes)
		clear(&cols)
		clear(&ends)
		for c, x in cells {
			if c.wide_cont do continue
			ch := c.ch
			if ch == 0 do ch = ' '
			append(&runes, find_fold_ref(ch))
			append(&cols, i32(x))
			append(&ends, i32(x + (c.wide_lead ? 2 : 1)))
		}
		i := 0
		for i + len(qr) <= len(runes) {
			k := 0
			for k < len(qr) && runes[i + k] == qr[k] do k += 1
			if k == len(qr) {
				append(out, Find_Term_Match{row = i64(row), c0 = cols[i], c1 = ends[i + k - 1]})
				i += k
			} else {
				i += 1
			}
		}
	}
}

@(test)
test_find_ranges_parity_ascii_and_unicode :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	long_q := strings.repeat("Ab1!", 70, context.temp_allocator) // 280 runes (> 256 stack fast path)
	long_hay := fmt.tprintf("prefix %s suffix", long_q)
	cases := [?][2]string{
		{"Parser parser PARSER pars", "parser"},
		{"aaaaaaa", "aa"},
		{"0123-4567 0123-4567", "0123-"},
		{"   multiple   spaces   ", "   "},
		{"Ärger, ärger und ÄRGER", "äRG"},
		{"Привет мир ПРИВЕТ", "привет"},
		{"Kelvin and kelvin and KELVIN", "kelvin"}, // U+212A Kelvin sign folds to 'k'
		{"İstanbul and istanbul", "istanbul"},      // U+0130 dotted I folds to 'i'
		{"日本語テスト日本語", "テスト"},
		{"mixed 🎉 emoji and Parser 123!", "parser"},
		{"mixed 🎉 emoji and Parser 123!", "🎉"},
		{long_hay, long_q},
		{"", "abc"},
		{"abc", ""},
	}
	got := make([dynamic][2]int, context.temp_allocator)
	ref := make([dynamic][2]int, context.temp_allocator)
	for c in cases {
		clear(&got)
		clear(&ref)
		qr := fq(c[1])
		find_ranges(c[0], qr, &got)
		find_ranges_reference(c[0], qr, &ref)
		testing.expectf(t, len(got) == len(ref), "count mismatch for %q in %q: got %d ref %d", c[1], c[0], len(got), len(ref))
		for i in 0 ..< min(len(got), len(ref)) {
			testing.expectf(t, got[i] == ref[i], "range %d mismatch for %q: got %v ref %v", i, c[1], got[i], ref[i])
		}
	}
}

@(test)
test_find_term_scan_and_incremental_parity :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)

	ts := term_session_create(48, 8)
	defer term_session_destroy(ts)

	// Mix ASCII, spaces, wide CJK chars, and non-ASCII case folding.
	for i in 0 ..< 80 {
		switch i % 5 {
		case 0: term_feed(ts, transmute([]u8)fmt.tprintf("line %03d: Parser and PARSER here\r\n", i))
		case 1: term_feed(ts, transmute([]u8)fmt.tprintf("line %03d: 日本語Parser中文test\r\n", i))
		case 2: term_feed(ts, transmute([]u8)fmt.tprintf("line %03d: Ärger über ÄRGER\r\n", i))
		case 3: term_feed(ts, transmute([]u8)fmt.tprintf("line %03d: path/to/file:42\r\n", i))
		case 4:
			crlf := "\r\n"
			term_feed(ts, transmute([]u8)crlf)
		}
	}

	got := make([dynamic]Find_Term_Match, context.temp_allocator)
	ref := make([dynamic]Find_Term_Match, context.temp_allocator)
	for q in ([?]string{"parser", "日本語", "語par", "ärger", ":42", "   ", "p"}) {
		find_term_scan(ts, fq(q), &got)
		find_term_scan_reference(ts, fq(q), &ref)
		testing.expectf(t, len(got) == len(ref), "term scan count mismatch for %q: got %d ref %d", q, len(got), len(ref))
		for i in 0 ..< min(len(got), len(ref)) {
			testing.expectf(t, got[i] == ref[i], "term match %d mismatch for %q: got %v ref %v", i, q, got[i], ref[i])
		}
	}

	// Incremental scrollback cache parity across appends, resize, alt screen, and query changes.
	saved := g_find
	saved_sec := g_app.elapsed_sec
	defer { g_find = saved; g_app.elapsed_sec = saved_sec }
	g_find = {}
	g_find.open, g_find.kind, g_find.term, g_find.cur = true, .Term, ts, -1
	g_find.field.ext = g_find.store[:]
	_ = field_append_text(&g_find.field, "parser", false)
	defer chat_find_close(nil)

	check_sync :: proc(t: ^testing.T, ts: ^Term_Session, q: string, label: string) {
		g_app.elapsed_sec += 1.0
		_ = chat_find_term_on(ts)
		ref := make([dynamic]Find_Term_Match, context.temp_allocator)
		find_term_scan_reference(ts, fq(q), &ref)
		testing.expectf(t, len(g_find.tmatches) == len(ref), "%s: count got %d ref %d", label, len(g_find.tmatches), len(ref))
		for i in 0 ..< min(len(g_find.tmatches), len(ref)) {
			testing.expectf(t, g_find.tmatches[i] == ref[i], "%s[%d]: got %v ref %v", label, i, g_find.tmatches[i], ref[i])
		}
	}

	check_sync(t, ts, "parser", "initial")
	for i in 80 ..< 110 {
		term_feed(ts, transmute([]u8)fmt.tprintf("appended %d: Parser 中文\r\n", i))
	}
	check_sync(t, ts, "parser", "after append")

	// Grow height (pulls rows from scrollback) and shrink back.
	term_session_resize(ts, 48, 16)
	check_sync(t, ts, "parser", "after grow")
	term_session_resize(ts, 48, 8)
	check_sync(t, ts, "parser", "after shrink")

	// Alt screen switch and back.
	alt_on := "\x1b[?1049hAlt Parser line\r\n"
	alt_off := "\x1b[?1049l"
	term_feed(ts, transmute([]u8)alt_on)
	check_sync(t, ts, "parser", "alt screen")
	term_feed(ts, transmute([]u8)alt_off)
	check_sync(t, ts, "parser", "back to primary")

	// Query change invalidates scrollback cache.
	g_find.field.len = 0
	g_find.field.cursor = 0
	_ = field_append_text(&g_find.field, "ärger", false)
	check_sync(t, ts, "ärger", "query change")
}

@(test)
test_chat_find_cache_and_view_parity :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	saved := g_find
	defer { chat_find_close(nil); g_find = saved }
	g_find = {}

	live: Store_Thread
	live.id = "t-cache-parity"
	live.messages = make([dynamic]Store_Message, 200, context.temp_allocator)
	for i in 0 ..< 200 {
		live.messages[i] = Store_Message{
			from_user = (i % 2 == 0),
			text      = fmt.tprintf("Message %d mentions parser and Parser in layout.", i),
		}
	}

	g_find.open, g_find.kind, g_find.cur = true, .Chat, -1
	g_find.id_len = copy(g_find.id_buf[:], live.id)
	g_find.field.ext = g_find.store[:]
	_ = field_append_text(&g_find.field, "parser", false)

	wi := new(Words_Interact, context.temp_allocator)
	quads1 := make([]Quad, 8192, context.temp_allocator)
	quads2 := make([]Quad, 8192, context.temp_allocator)
	th := theme_dark()
	vp := Rect{0, 0, 800, 600}
	scroll := Scroll_Area{offset = 1000, content_h = 20000}
	saved_zoom := g_app.ui_zoom
	g_app.ui_zoom = 1.0
	defer g_app.ui_zoom = saved_zoom
	app := &g_app

	run_frame :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, wi: ^Words_Interact, vp: Rect, scroll: ^Scroll_Area, th: ^Theme, dy: f32) {
		words_interact_reset(wi, scroll.offset, vp)
		_ = chat_find_chat_begin(app, live)
		// Sparse msg_y (only 20 messages laid out out of 200)
		for mi in 10 ..< 30 {
			y_doc := f32(mi) * 100.0
			chat_find_note_msg(mi, y_doc)
			run_lo := wi.run_count
			seg_lo := wi.seg_count
			sy := y_doc - scroll.offset + dy
			words := [?]string{"Message", " ", "mentions", " ", "parser", " ", "and", " ", "Parser", " ", "in", " ", "layout."}
			cx: f32 = 20
			for w in words {
				rw := measure_text(w, 13.0, .Regular)
				wi.runs[wi.run_count] = Words_Text_Run{
					r       = Rect{cx, sy, rw, 20},
					y_doc   = y_doc,
					text    = w,
					size_pt = 13.0,
					style   = .Regular,
					vis_x0  = 0,
					vis_x1  = 800,
				}
				wi.run_count += 1
				cx += rw
			}
			chat_find_note_runs(mi, wi, run_lo, seg_lo)
		}
		_, _, _ = chat_find_chat_end(dl, app, live, wi, vp, scroll, th)
	}

	// Frame 1 (cold cache) vs Frame 2 (warm cache): must emit identical quads!
	dl1 := Draw_List{quads = raw_data(quads1), cap = i32(len(quads1)), clip = vp}
	run_frame(&dl1, app, &live, wi, vp, &scroll, &th, 0)
	// Verify view_lo / view_hi against O(M^2) reference
	ref_lo, ref_hi := max(int), -1
	for y, i in g_find.msg_y {
		if y < 0 do continue
		next := scroll.content_h
		for j in i + 1 ..< len(g_find.msg_y) do if g_find.msg_y[j] >= 0 { next = g_find.msg_y[j]; break }
		if y < scroll.offset + vp.h && next > scroll.offset {
			ref_lo = min(ref_lo, i)
			ref_hi = max(ref_hi, i)
		}
	}
	testing.expect_value(t, g_find.view_lo, ref_lo)
	testing.expect_value(t, g_find.view_hi, ref_hi)
	testing.expect(t, dl1.count > 0, "highlight quads emitted")

	dl2 := Draw_List{quads = raw_data(quads2), cap = i32(len(quads2)), clip = vp}
	run_frame(&dl2, app, &live, wi, vp, &scroll, &th, 0)
	testing.expect_value(t, dl2.count, dl1.count)
	for i in 0 ..< min(dl1.count, dl2.count) {
		testing.expectf(t, quads1[i] == quads2[i], "cached frame quad %d differs from cold frame", i)
	}

	// Vertical scroll frame (warm cache, shifted screen y): compare against freshly invalidated cache.
	dl_scroll_warm := Draw_List{quads = raw_data(quads1), cap = i32(len(quads1)), clip = vp}
	scroll.offset = 1042
	run_frame(&dl_scroll_warm, app, &live, wi, vp, &scroll, &th, 0)
	// Change query away and back to invalidate piece cache cleanly via public state.
	g_find.field.len = 0
	g_find.field.cursor = 0
	_ = field_append_text(&g_find.field, "layout", false)
	dl_tmp := Draw_List{quads = raw_data(quads2), cap = i32(len(quads2)), clip = vp}
	run_frame(&dl_tmp, app, &live, wi, vp, &scroll, &th, 0)
	g_find.field.len = 0
	g_find.field.cursor = 0
	_ = field_append_text(&g_find.field, "parser", false)
	dl_scroll_cold := Draw_List{quads = raw_data(quads2), cap = i32(len(quads2)), clip = vp}
	run_frame(&dl_scroll_cold, app, &live, wi, vp, &scroll, &th, 0)
	testing.expect_value(t, dl_scroll_warm.count, dl_scroll_cold.count)
	for i in 0 ..< min(dl_scroll_warm.count, dl_scroll_cold.count) {
		testing.expectf(t, quads1[i] == quads2[i], "scrolled cached quad %d differs from cold frame", i)
	}
}

@(test)
test_chat_find_perf_bench :: proc(t: ^testing.T) {
	if os.get_env("DIRI_SEARCH_BENCH", context.temp_allocator) != "1" do return
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	saved := g_find
	saved_sec := g_app.elapsed_sec
	defer { chat_find_close(nil); g_find = saved; g_app.elapsed_sec = saved_sec }

	// 1. chat_find_chat_end: 120 frames with ⌘F open on a 2,000-message chat
	g_find = {}
	live: Store_Thread
	live.id = "t-bench-2k"
	n_msgs :: 2000
	live.messages = make([dynamic]Store_Message, n_msgs)
	defer {
		for m in live.messages do delete(m.text)
		delete(live.messages)
	}
	for i in 0 ..< n_msgs {
		live.messages[i] = Store_Message{
			from_user = (i % 2 == 0),
			text      = fmt.aprintf("Turn %d: checking the table parser output and the Parser state machine for edge cases.", i),
		}
	}

	g_find.open, g_find.kind, g_find.cur = true, .Chat, -1
	g_find.id_len = copy(g_find.id_buf[:], live.id)
	g_find.field.ext = g_find.store[:]
	_ = field_append_text(&g_find.field, "parser", false)

	wi := new(Words_Interact)
	defer free(wi)
	quads := make([]Quad, 32768)
	defer delete(quads)
	th := theme_dark()
	vp := Rect{0, 0, 1000, 760}
	scroll := Scroll_Area{offset = 195000, content_h = 200000}
	saved_zoom := g_app.ui_zoom
	g_app.ui_zoom = 1.0
	defer g_app.ui_zoom = saved_zoom
	app := &g_app

	// Prebuild realistic full-line runs (25 visible messages x 8 wrapped lines = 200 distinct runs, 50 matches/frame).
	n_vis :: 25
	lines_per_msg :: 8
	vis_lines := make([]string, n_vis * lines_per_msg)
	vis_widths := make([]f32, n_vis * lines_per_msg)
	defer {
		for s in vis_lines do delete(s)
		delete(vis_lines)
		delete(vis_widths)
	}
	for vi in 0 ..< n_vis {
		mi := 1950 + vi
		for li in 0 ..< lines_per_msg {
			idx := vi * lines_per_msg + li
			if li % 4 == 1 {
				vis_lines[idx] = fmt.aprintf("Turn %d.%d: verify the table parser state and Parser fallback path for edge case %d", mi, li, idx)
			} else {
				vis_lines[idx] = fmt.aprintf("Turn %d.%d: layout caches the measured column widths and skips unchanged segments cleanly (%d)", mi, li, idx)
			}
			vis_widths[idx] = measure_text(vis_lines[idx], 13.0, .Regular)
		}
	}

	populate_chat_frame :: proc(app: ^App_State, live: ^Store_Thread, wi: ^Words_Interact, vp: Rect, scroll: ^Scroll_Area, vis_lines: []string, vis_widths: []f32) {
		words_interact_reset(wi, scroll.offset, vp)
		_ = chat_find_chat_begin(app, live)
		// Sparse msg_y across 2,000 messages (every 20th historical anchor + 25 visible messages)
		for mi := 0; mi < 1950; mi += 20 {
			chat_find_note_msg(mi, f32(mi) * 100.0)
		}
		for vi in 0 ..< n_vis {
			mi := 1950 + vi
			y_doc := f32(mi) * 100.0
			chat_find_note_msg(mi, y_doc)
			run_lo, seg_lo := wi.run_count, wi.seg_count
			for li in 0 ..< lines_per_msg {
				idx := vi * lines_per_msg + li
				ly := y_doc + f32(li) * 20.0
				wi.runs[wi.run_count] = Words_Text_Run{
					r       = Rect{24, ly - scroll.offset, vis_widths[idx], 20},
					y_doc   = ly,
					text    = vis_lines[idx],
					size_pt = 13.0,
					style   = .Regular,
					vis_x0  = 0,
					vis_x1  = 1000,
				}
				wi.run_count += 1
			}
			chat_find_note_runs(mi, wi, run_lo, seg_lo)
		}
	}

	// Warmup 1 frame (builds find_chat_sync plain texts)
	{
		populate_chat_frame(app, &live, wi, vp, &scroll, vis_lines, vis_widths)
		dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = vp}
		_, _, _ = chat_find_chat_end(&dl, app, &live, wi, vp, &scroll, &th)
		g_find.reveal = 0
		free_all(context.temp_allocator)
	}

	n_frames :: 120
	frame_ms: [n_frames]f64
	t_chat_total := time.now()
	for fi in 0 ..< n_frames {
		scroll.offset = 195000 + f32(fi % 16) * 2.0
		populate_chat_frame(app, &live, wi, vp, &scroll, vis_lines, vis_widths)
		dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = vp}
		t0 := time.now()
		_, _, _ = chat_find_chat_end(&dl, app, &live, wi, vp, &scroll, &th)
		frame_ms[fi] = time.duration_milliseconds(time.since(t0))
		free_all(context.temp_allocator)
	}
	chat_120_ms := time.duration_milliseconds(time.since(t_chat_total))
	slice.sort(frame_ms[:])
	chat_end_p50 := frame_ms[n_frames / 2]
	chat_end_p95 := frame_ms[(n_frames * 95) / 100]
	chat_find_close(nil)

	// 2. find_term_scan & incremental find_term_sync on a 10,000-row x 120-col terminal
	ts := term_session_create(120, 40)
	defer term_session_destroy(ts)
	n_sb :: 10000
	reserve(&ts.sb_lines, n_sb + 32)
	make_term_row :: proc(row_idx: int) -> [dynamic]Term_Cell {
		cells := make([dynamic]Term_Cell, 120)
		s: string
		if row_idx % 25 == 7 {
			s = fmt.tprintf("[%05d] WARN worker_pool: replaying table Parser state after cache flush (elapsed=12.4ms, ok=true)                ", row_idx)
		} else {
			s = fmt.tprintf("[%05d] INFO http_server: handled GET /api/v1/sessions/status 200 OK bytes=4096 latency=1.2ms worker=04                  ", row_idx)
		}
		for i in 0 ..< 120 {
			ch: rune = i < len(s) ? rune(s[i]) : ' '
			cells[i] = Term_Cell{ch = ch}
		}
		return cells
	}
	for r in 0 ..< n_sb {
		append(&ts.sb_lines, make_term_row(r))
		if r % 256 == 0 do free_all(context.temp_allocator)
	}
	free_all(context.temp_allocator)

	// Full find_term_scan (20 iterations)
	qr_dyn := make([dynamic]rune)
	defer delete(qr_dyn)
	find_fold_query("parser", &qr_dyn)
	tmatches := make([dynamic]Find_Term_Match, 0, 512)
	defer delete(tmatches)
	find_term_scan(ts, qr_dyn[:], &tmatches) // warmup
	testing.expect_value(t, len(tmatches), 400)

	n_t :: 20
	scan_ms: [n_t]f64
	for i in 0 ..< n_t {
		t0 := time.now()
		find_term_scan(ts, qr_dyn[:], &tmatches)
		scan_ms[i] = time.duration_milliseconds(time.since(t0))
		free_all(context.temp_allocator)
	}
	slice.sort(scan_ms[:])
	term_scan_p50 := scan_ms[n_t / 2]

	// Incremental find_term_sync (chat_find_term_on after 10 new scrollback lines appended, 20 iterations)
	g_find = {}
	g_find.open, g_find.kind, g_find.term, g_find.cur = true, .Term, ts, -1
	g_find.field.ext = g_find.store[:]
	_ = field_append_text(&g_find.field, "parser", false)
	g_app.elapsed_sec = 10.0
	_ = chat_find_term_on(ts) // initial full scan

	inc_ms: [n_t]f64
	for i in 0 ..< n_t {
		append(&ts.sb_lines, make_term_row(n_sb + i))
		ts.content_seq += 1
		g_app.elapsed_sec += 1.0
		t0 := time.now()
		_ = chat_find_term_on(ts)
		inc_ms[i] = time.duration_milliseconds(time.since(t0))
		free_all(context.temp_allocator)
	}
	slice.sort(inc_ms[:])
	term_inc_p50 := inc_ms[n_t / 2]
	chat_find_close(nil)

	fmt.printf("BENCH_FIND_JSON: {{\"chat_end_p50_ms\":%.4f,\"chat_end_p95_ms\":%.4f,\"chat_120_total_ms\":%.3f,\"term_scan_p50_ms\":%.4f,\"term_inc_sync_p50_ms\":%.4f}}\n",
		chat_end_p50, chat_end_p95, chat_120_ms, term_scan_p50, term_inc_p50)
}
