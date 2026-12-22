package diri

// Pages agents write, marking up a page, the dev servers menu, and Settings › Browser with cookies.
// PNGs: -define:BROWSER_TOOLS_PNG_OUT=<dir>.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

BROWSER_TOOLS_PNG_OUT :: #config(BROWSER_TOOLS_PNG_OUT, "")

BT_PAGE :: `<!doctype html><html><head><style>a{color:red}</style></head><body><h1>Report</h1></body></html>`

// ── Pages agents write ───────────────────────────────────────────────────────

@(test)
test_written_is_page :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	C :: struct {html: string, page: bool, why: string}
	for c in ([?]C{
		{`<!doctype html><html><body>Hi</body></html>`, true, "a plain page"},
		{`<body><script>const t = "{{x}}"; if (a <% b) {}</script>ok</body>`, true, "braces in a script"},
		{`<html><style>.a{}{{}}</style><body>`, true, "braces in a style"},
		{`<html><script src="app.js"></script><script src="https://cdn.x/y.js" type="module"></script>`, true, "a file beside it and a CDN"},
		{`<html><script src="//cdn.x/y.js"></script><link rel="stylesheet" href="style.css">`, true, "protocol-relative"},
		{`<html><body>{{ title }}</body></html>`, false, "a template"},
		{`<html><body><style></style>{% for x in y %}</body>`, false, "a template after a style"},
		{`<html><body><?php echo 1 ?></body>`, false, "PHP"},
		{`<html><div id="root"></div><script type="module" src="/src/main.tsx"></script>`, false, "a Vite shell"},
		{`<html><script type=module src="./main.js"></script>`, false, "a local module"},
		{`<html><script src="./app.jsx"></script>`, false, "not compiled"},
		{`<html><link rel="stylesheet" href="/assets/a.css">`, false, "a stylesheet at the root"},
		{`<div>part</div>`, false, "a part of a page"},
		{"<html>\x00", false, "not text"},
		{"", false, "nothing"},
	}) {
		testing.expectf(t, written_is_page(c.html) == c.page, "%s", c.why)
	}

	for p in ([?]string{"/a/node_modules/x/i.html", "/a/templates/i.html", "/a/.git/i.html", "/a/__tests__/i.html"}) do testing.expect(t, written_skip_dir(p), p)
	testing.expect(t, !written_skip_dir("/Users/me/site/index.html"))
	page, part := written_ext("/a/B.HTML")
	testing.expect(t, page && !part)
	page, part = written_ext("/a/style.css")
	testing.expect(t, !page && part)
	page, part = written_ext("/a.html/README")
	testing.expect(t, !page && !part)

	for p in ([?]string{"/Users/me/a page.html", "/tmp/ünï#1?.html", "/tmp/100%.html"}) {
		u := written_url(p)
		testing.expect(t, strings.index_any(u, " #?") < 0, u)
		testing.expect_value(t, written_url_path(u), p)
	}
	testing.expect_value(t, written_url_path("file:///a.html#top"), "/a.html")
	testing.expect_value(t, written_url_path("http://localhost:3000/a.html"), "")
}

@(private = "file")
bt_wire :: proc(thread, tool, path: string, st := 2, k := int(Step_Kind.Edit), old := "", add := 0) {
	s := fmt.tprintf(`{{"thread_id":"%s","d":{{"mi":0,"si":0,"k":%d,"st":%d,"tn":"%s","fp":"%s","old":"%s","add":%d}}}}`, thread, k, st, tool, path, old, add)
	v, _ := json.parse_string(s, .JSON, false, context.temp_allocator)
	obj, _ := v.(json.Object)
	written_note(obj)
	for &f in g_written.files[:g_written.n] do f.at_ms = 0 // settled
}

@(private = "file")
bt_browsers :: proc(app: ^App_State) -> (n: int) {
	for i in 0 ..< app.agent_count do if row_kind(&app.agents[i]) == .Browser do n += 1
	return
}

@(test)
test_written_page_opens_beside_its_chat :: proc(t: ^testing.T) {
	when !HAS_BROWSER do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	saved := new(App_State)
	saved^ = g_app
	saved_w := g_written
	g_written = {inline_ = true}
	defer {
		written_forget()
		g_written = saved_w
		g_app = saved^
		free(saved)
	}
	dir := fmt.tprintf("%s/diri-written-%d", TEST_TMP, os.get_pid())
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	one, two, shell := fmt.tprintf("%s/one.html", dir), fmt.tprintf("%s/two.html", dir), fmt.tprintf("%s/shell.html", dir)
	css := fmt.tprintf("%s/one.css", dir)
	_ = os.write_entire_file(one, BT_PAGE)
	_ = os.write_entire_file(two, BT_PAGE)
	_ = os.write_entire_file(shell, `<html><script type="module" src="/src/main.tsx"></script>`)

	app := &g_app
	app.splits, app.browser_used, app.sb_drag = {}, {}, {}
	app.group_count, app.agent_count = 0, 2
	for id, i in ([2]string{"t-a", "t-b"}) {
		app.agents[i] = {group = -1, data = Chat_Data{}}
		app.agents[i].id_len = copy(app.agents[i].id_buf[:], id)
	}
	app.active_agent, app.prev_active_agent, app.new_chat_group, app.split_vis.resizing_div = 0, -1, -1, -1
	app.beh.focused_id = ID_COMPOSER_INPUT
	active :: proc() -> string {return agent_id(&g_app.agents[g_app.active_agent])}
	tab :: proc() -> ^Browser_Tab_State {
		for i in 0 ..< g_app.agent_count do if bt := app_browser_for_agent(&g_app, i); bt != nil do return bt
		return nil
	}

	// Not finished, not an edit, a page that needs a server: nothing.
	bt_wire("t-a", "Write", one, st = int(Step_Status.Running))
	bt_wire("t-a", "Read", one, k = int(Step_Kind.Read))
	bt_wire("t-a", "Write", "one.html")
	testing.expect_value(t, g_written.n, 0)
	bt_wire("t-a", "Write", shell)
	written_tick(app)
	testing.expect_value(t, bt_browsers(app), 0)
	// A change to a page nobody opened doesn't open it.
	bt_wire("t-a", "Edit", one, old = "x", add = 1)
	written_tick(app)
	testing.expect_value(t, bt_browsers(app), 0)

	// A whole page: beside the chat, and the keyboard stays in the box.
	bt_wire("t-a", "Write", one)
	written_tick(app)
	testing.expect_value(t, bt_browsers(app), 1)
	testing.expect_value(t, active(), "t-a")
	testing.expect_value(t, app.beh.focused_id, ID_COMPOSER_INPUT)
	si := split_active_index(app)
	testing.expect(t, si >= 0 && app.splits[si].pane_count == 2, "a split of two")
	testing.expect_value(t, written_url_path(browser_tab_url(tab())), one)

	// Written again, or its stylesheet: the same pane. A second page takes that pane over.
	bt_wire("t-a", "Write", one)
	bt_wire("t-a", "Write", css)
	written_tick(app)
	testing.expect_value(t, g_written.n, 0)
	testing.expect_value(t, bt_browsers(app), 1)
	bt_wire("t-a", "fileChange", two, add = 4)
	written_tick(app)
	testing.expect_value(t, bt_browsers(app), 1)
	testing.expect_value(t, written_url_path(browser_tab_url(tab())), two)

	// While it is marked up it holds still.
	tab().native_slot = 0
	annot_start(tab())
	bt_wire("t-a", "Write", two)
	written_tick(app)
	testing.expect_value(t, g_written.n, 1)
	annot_stop(tab())
	tab().native_slot = -1
	written_tick(app)
	testing.expect_value(t, g_written.n, 0)

	// A chat that isn't on screen: when it is looked at.
	bt_wire("t-b", "Write", one)
	written_tick(app)
	testing.expect_value(t, bt_browsers(app), 1)
	testing.expect_value(t, g_written.n, 1)
	select_agent(app, find_agent_idx_by_id(app, "t-b"))
	written_tick(app)
	testing.expect_value(t, bt_browsers(app), 2)
	testing.expect_value(t, active(), "t-b")

	// Closed: it stays closed.
	idx := -1
	for i in 0 ..< app.agent_count do if bt := app_browser_for_agent(app, i); bt != nil && is_agent_visible(app, i) do idx = i
	if !testing.expect(t, idx >= 0) do return
	app.browser_used[row_browser_slot(&app.agents[idx]) or_else 0] = false
	for j in idx ..< app.agent_count - 1 do app.agents[j] = app.agents[j + 1]
	app.agent_count -= 1
	split_on_agent_closed(app, idx)
	app.active_agent = find_agent_idx_by_id(app, "t-b")
	bt_wire("t-b", "Write", one)
	written_tick(app)
	testing.expect_value(t, bt_browsers(app), 1)
	testing.expect_value(t, g_written.n, 0)

	// Turned off.
	g_written.off = true
	bt_wire("t-b", "Write", two)
	testing.expect_value(t, g_written.n, 0)
}

// ── Marking up a page ────────────────────────────────────────────────────────

@(private = "file")
BT_EL :: `{"kind":"element","url":"http://localhost:3000/settings","selector":"main > button.primary","tag":"button","text":"Save changes","html":"<button class=\"primary\">Save changes</button>","rect":{"x":%d,"y":%d,"w":140,"h":34}}`

@(private = "file")
bt_el :: proc(x, y: int) -> string {
	s, _ := strings.replace(BT_EL, "%d", fmt.tprint(x), 1, context.temp_allocator)
	s, _ = strings.replace(s, "%d", fmt.tprint(y), 1, context.temp_allocator)
	return s
}

@(private = "file")
bt_annot_begin :: proc(bt: ^Browser_Tab_State, w, h: f32) {
	browser_tab_init(bt, "http://localhost:3000/settings")
	annot_start(bt)
	g_annot.base_w, g_annot.base_h = w, h
	g_annot.shown = true
}

@(test)
test_annot_marks :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	bt := new(Browser_Tab_State)
	defer free(bt)
	bt_annot_begin(bt, 800, 600)
	defer annot_stop(bt)
	g := &g_annot
	testing.expect(t, annot_is_on(bt) && annot_empty())
	drag :: proc(tool: Annot_Tool, pts: ..[2]f32) -> bool {
		g_annot.tool = tool
		annot_press(pts[0])
		for p in pts[1:] do annot_drag(p)
		return annot_release()
	}

	// Nothing marked: the page itself.
	testing.expect_value(t, annot_crop(), Rect{0, 0, 800, 600})
	q, who := annot_quote("http://localhost:3000/settings")
	testing.expect_value(t, q, "Page http://localhost:3000/settings")
	testing.expect_value(t, who, "localhost:3000")

	// Elements: taken, let go by a second click, and the numbers close up.
	annot_element_toggle(bt_el(40, 200))
	c := annot_crop()
	testing.expect(t, c.w < 200 && c.h < 90 && rect_contains(c, 45, 205), "one element: the picture is of it")
	q, _ = annot_quote("http://localhost:3000/settings")
	testing.expect(t, strings.contains(q, "Element `main > button.primary` (140×34 at 40, 200)"), q)
	annot_element_toggle(bt_el(40, 300))
	annot_element_toggle(bt_el(40, 400))
	testing.expect_value(t, g.element_n, 3)
	testing.expect_value(t, annot_crop(), Rect{0, 0, 800, 600})
	annot_element_toggle(bt_el(40, 300))
	testing.expect_value(t, g.element_n, 2)
	testing.expect_value(t, len(g.marks), 2)
	testing.expect_value(t, g.marks[1].num, 2)
	testing.expect_value(t, g.elements[1].y, 400)
	annot_element_toggle("")
	annot_element_toggle("{}")
	testing.expect_value(t, g.element_n, 2)
	q, _ = annot_quote("http://localhost:3000/settings")
	testing.expect(t, strings.contains(q, "\n1. `main > button.primary` \"Save changes\"\n2. `"), q)

	// Ink: a pen, a box, an arrow. A box nobody dragged is not a mark.
	testing.expect(t, !drag(.Pen, [2]f32{10, 10}, [2]f32{20, 20}, [2]f32{20.5, 20.5}, [2]f32{30, 10}))
	testing.expect_value(t, len(g.pts), 3)
	drag(.Box, [2]f32{100, 100}, [2]f32{101, 101})
	testing.expect_value(t, len(g.marks), 3)
	drag(.Box, [2]f32{200, 200}, [2]f32{100, 100})
	drag(.Arrow, [2]f32{300, 300}, [2]f32{400, 350})
	drag(.Pen, [2]f32{50, 50}, [2]f32{60, 60})
	testing.expect_value(t, len(g.marks), 6)
	annot_undo()
	testing.expect_value(t, len(g.pts), 3)
	annot_undo()
	testing.expect_value(t, g.marks[len(g.marks) - 1].kind, Annot_Kind.Box)

	// The Select tool: a click asks for the element, a drag takes an area.
	testing.expect(t, drag(.Select, [2]f32{10, 10}, [2]f32{12, 11}), "a click")
	testing.expect(t, !drag(.Select, [2]f32{300, 200}, [2]f32{100, 80}))
	testing.expect_value(t, annot_crop(), Rect{100, 80, 200, 120})

	// Words: kept by the next press, which doesn't start another.
	key :: proc(k: Key_Code, mods: u32 = 0) -> bool {return annot_key(Event{kind = .Key_Down, key = k, mods = mods})}
	type :: proc(s: string) {
		ev := Event{kind = .Text}
		ev.text_len = i32(copy(ev.text[:], s))
		_ = annot_key(ev)
	}
	g.tool = .Text
	annot_press({780, 300})
	type("Too wide")
	annot_press({10, 10})
	m := g.marks[len(g.marks) - 1]
	testing.expect_value(t, m.kind, Annot_Kind.Text)
	testing.expect_value(t, string(g.text[m.at:][:m.n]), "Too wide")
	testing.expect(t, m.x1 <= 800, "it stays on the page")
	testing.expect(t, !g.writing)
	annot_press({10, 10})
	type("z")
	testing.expect(t, key(.Escape) && !g.writing && annot_is_on(bt), "Escape leaves the words, not the page")
	n := len(g.marks)
	annot_press({10, 100})
	testing.expect(t, key(.Enter) && len(g.marks) == n, "empty words are no mark")
	for _ in 0 ..< ANNOT_TEXT_MAX + 40 do type("")
	annot_press({10, 100})
	for _ in 0 ..< ANNOT_TEXT_MAX + 40 do type("a")
	_ = key(.Enter)
	testing.expect(t, g.marks[len(g.marks) - 1].n <= ANNOT_TEXT_MAX)
	testing.expect(t, key(.Z, MOD_CMD) && len(g.marks) == n, "⌘Z")
	testing.expect(t, !key(.K, MOD_CMD), "other shortcuts pass")
	q, _ = annot_quote("http://localhost:3000/settings")
	testing.expect(t, strings.has_prefix(q, "Region on http://localhost:3000/settings (200×120 at 100, 80)\nNote: Too wide\n"), q)

	annot_clear()
	testing.expect(t, annot_empty() && len(g.pts) == 0 && len(g.text) == 0 && g.element_n == 0)
	testing.expect(t, key(.Escape) && !annot_is_on(bt), "Escape with nothing being written ends it")
}

// A page that was hidden shows live again before its picture is taken anew, marks and all.
@(test)
test_annot_covers_again_after_being_away :: proc(t: ^testing.T) {
	when !HAS_BROWSER do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	app := new(App_State)
	defer free(app)
	bt := &app.browsers[3]
	bt_annot_begin(bt, 800, 600)
	app.browser_used[3] = true
	append(&g_annot.marks, Annot_Mark{kind = .Box, x1 = 9, y1 = 9})
	testing.expect(t, annot_covers(bt))
	annot_tick(app)
	testing.expect(t, annot_covers(bt), "still there")
	annot_tick(app)
	annot_tick(app) // a frame without it
	testing.expect(t, !annot_covers(bt), "the live page first")
	annot_tick(app)
	testing.expect(t, !annot_covers(bt))
	annot_tick(app)
	testing.expect(t, annot_covers(bt) && len(g_annot.marks) == 1)
	app.browser_used[3] = false
	annot_tick(app)
	testing.expect(t, !annot_is_on(bt), "its tab was closed")
}

// ── Dev servers ──────────────────────────────────────────────────────────────

@(private = "file")
bt_server :: proc(s: ^Browser_Suggestion, port: int, folder: string) {
	s^ = {kind = .Running, port = port, pid = 4242}
	s.url_len = len(fmt.bprintf(s.url[:], "http://localhost:%d", port))
	s.folder_len = copy(s.folder[:], folder)
}

@(test)
test_browser_servers_menu :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	for p in ([?]string{"/Users/me/code/web", "/Users/me/code", "/Users/me/.diri-odin/worktrees/x"}) do testing.expect(t, browser_server_elsewhere(p, "/Users/me"), p)
	for p in ([?]string{"/", "/Users/me", "/Users/me/", "/Users/mel/code", "/Users/me/Library/App", "/Users/me/.cache/x", "/Users/me/.diri-odin", ""}) do testing.expect(t, !browser_server_elsewhere(p, "/Users/me"), p)

	saved_app := new(App_State)
	saved_app^ = g_app
	saved_sug := g_bsug
	saved_menu := g_browser_srv_menu
	defer {
		g_app = saved_app^
		g_bsug = saved_sug
		g_browser_srv_menu = saved_menu
		free(saved_app)
	}
	g_app.beh = {}
	g_app.agent_count = 0
	g_app.browser_used[0] = true
	bt := &g_app.browsers[0]
	browser_tab_init(bt, "http://localhost:3000/settings")
	g_bsug = {in_flight = true} // no real look
	browser_srv_menu_open(&g_app, bt, Rect{600, 10, 28, 28}, 900, 600)
	testing.expect(t, browser_srv_menu_is_for(bt))
	_, _, known := browser_srv_rows("")
	testing.expect(t, !known, "still looking")

	bt_server(&g_bsug.running[0], 3000, "web")
	bt_server(&g_bsug.running[1], 6006, "storybook")
	bt_server(&g_bsug.other[0], 5173, "landing")
	g_bsug.running_n, g_bsug.other_n, g_bsug.other_at_ms = 2, 1, live_now_ms() + 1000
	browser_srv_menu_tick(&g_app)
	pr := g_browser_srv_menu.popup_r
	last := browser_srv_row_rect(pr, 2, 2)
	testing.expect(t, last.y + last.h <= pr.y + pr.h && pr.x + pr.w <= 900, "it fits what there is")
	browser_srv_menu_hover(&g_app, last.x + 5, last.y + 5)
	top, _ := behavior_top_overlay(&g_app.beh)
	testing.expect_value(t, top.roving_index, 2)
	browser_srv_menu_click(&g_app, last.x + 5, last.y + 5)
	testing.expect_value(t, browser_tab_url(bt), "http://localhost:5173")
	testing.expect_value(t, g_app.beh.overlay_count, 0)
}

// ── Cookies ──────────────────────────────────────────────────────────────────

BT_COOKIES :: "# Netscape HTTP Cookie File\r\n" +
	"\r\n" +
	".github.com\tTRUE\t/\tTRUE\t4000000000\tlogged_in\tyes\r\n" +
	"#HttpOnly_github.com\tFALSE\t/\tTRUE\t4000000000\tuser_session\tSECRET-ONE\r\n" +
	"app.linear.app\tFALSE\t/\tTRUE\t0\ttab\tSECRET-TWO\r\n" +
	"example.co.uk\tTRUE\t/a\tFALSE\t4000000000.5\tk\tv=\twith tab\r\n" +
	"old.example.com\tFALSE\t/\tTRUE\t1000\tgone\tx\r\n" +
	"not a cookie\r\n"

@(private = "file")
g_bt_set: [dynamic]string

@(private = "file")
bt_set :: proc(l: ^Cookie_Line, domain: string) -> bool {
	append(&g_bt_set, fmt.tprintf("%s|%s|%s|%s|%d|%v|%v", domain, l.path, l.name, l.value, l.expires, l.secure, l.http_only))
	return true
}

@(test)
test_cookies_import_only_ticked_sites :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	for c in ([?][2]string{
		{".accounts.google.com", "google.com"}, {"github.com", "github.com"}, {"a.b.example.co.uk", "example.co.uk"},
		{"me.github.io", "me.github.io"}, {"x.me.github.io", "me.github.io"}, {"localhost", "localhost"}, {"127.0.0.1", "127.0.0.1"}, {"x.io", "x.io"},
	}) {
		testing.expect_value(t, cookie_site(c[0]), c[1])
	}

	path := fmt.tprintf("%s/diri-cookies-%d.txt", TEST_TMP, os.get_pid())
	_ = os.write_entire_file(path, BT_COOKIES)
	defer os.remove(path)
	saved := g_cookies
	g_cookies = {}
	g_bt_set = make([dynamic]string, context.temp_allocator)
	defer {
		cookies_forget()
		g_cookies = saved
		g_bt_set = nil
	}
	c := &g_cookies
	cookies_load(path, 2000)
	testing.expect_value(t, len(c.lines), 4)
	if !testing.expect_value(t, len(c.sites), 3) do return
	testing.expect_value(t, c.sites[0].name, "example.co.uk")
	testing.expect_value(t, c.sites[1].name, "github.com")
	testing.expect_value(t, c.sites[2].name, "linear.app")
	testing.expect(t, !cookies_any_on(), "none ticked to begin with")
	cookies_import(bt_set)
	testing.expect(t, len(g_bt_set) == 0 && len(c.sites) == 3, "nothing ticked, nothing done")

	c.sites[1].on = true
	cookies_import(bt_set)
	testing.expect_value(t, len(g_bt_set), 2)
	testing.expect_value(t, g_bt_set[0], ".github.com|/|logged_in|yes|4000000000|true|false")
	testing.expect_value(t, g_bt_set[1], "github.com|/|user_session|SECRET-ONE|4000000000|true|true")
	testing.expect(t, c.data == nil && len(c.lines) == 0 && len(c.sites) == 0, "the file is let go")
	testing.expect_value(t, c.status, Bw_Str.Added_One)

	// Files that have nothing to bring.
	_ = os.write_entire_file(path, "PNG\x00\x01 nothing here")
	cookies_load(path, 2000)
	testing.expect(t, c.status_on && c.status == .Bad_File && len(c.sites) == 0)
	_ = os.write_entire_file(path, "a.com\tFALSE\t/\tTRUE\t1000\tn\tv\n")
	cookies_load(path, 2000)
	testing.expect_value(t, c.status, Bw_Str.None_Left)
	cookies_load("/private/tmp/no-such-cookies.txt", 2000)
	testing.expect_value(t, c.status, Bw_Str.Bad_File)
	for loc in Locale do for s in Bw_Str do testing.expectf(t, len(BW_STRINGS[loc][s]) > 0, "%v %v", loc, s)
}

// ── The picture that goes to the chat ────────────────────────────────────────

@(private = "file")
bt_mock_page :: proc(dl: ^Draw_List, r: Rect, dark: bool) {
	th := theme_build(.Neutral, dark, false)
	draw_rect(dl, r, dark ? rgba_hex(0x131315) : rgba_hex(0xFFFFFF))
	draw_text(dl, "Account settings", r.x + 32, r.y + 50, 20, th.text, .Medium)
	for l, i in ([3]string{"Display name", "Email", "Time zone"}) {
		y := r.y + 84 + f32(i) * 62
		draw_text(dl, l, r.x + 32, y + 10, 12.5, th.text_secondary)
		draw_rect(dl, Rect{r.x + 32, y + 18, 320, 30}, {}, 6, th.border_strong, 1)
	}
	draw_rect(dl, Rect{r.x + 32, r.y + 280, 140, 34}, th.primary_bg, 8)
	draw_text_center(dl, "Save changes", Rect{r.x + 32, r.y + 280, 140, 34}, 13, th.primary_fg, .Medium)
}

@(private = "file")
bt_mark_all :: proc() {
	g := &g_annot
	annot_element_toggle(bt_el(32, 280))
	g.tool = .Pen
	annot_press({400, 60})
	for i in 0 ..< 60 do annot_drag({400 + f32(i) * 3, 60 + 14 * f32(i % 12 < 6 ? i % 6 : 6 - i % 6)})
	_ = annot_release()
	g.tool = .Box
	annot_press({24, 144})
	annot_drag({366, 198})
	_ = annot_release()
	g.tool = .Arrow
	annot_press({470, 240})
	annot_drag({376, 176})
	_ = annot_release()
	g.tool = .Text
	annot_press({476, 246})
	_ = field_append_text(&g.field, "Read only after sign-up", false)
	annot_write_end()
}

@(test)
test_annot_compose_png :: proc(t: ^testing.T) {
	when !HAS_BROWSER do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init")
	out := BROWSER_TOOLS_PNG_OUT == "" ? fmt.tprintf("%s/diri-annot-%d", TEST_TMP, os.get_pid()) : BROWSER_TOOLS_PNG_OUT
	_ = os.make_directory_all(out)
	defer if BROWSER_TOOLS_PNG_OUT == "" do os.remove_all(out)
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	W, H :: f32(760), f32(420)
	dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, W, H}}
	bt_mock_page(&dl, Rect{0, 0, W, H}, false)
	bg := [4]f32{1, 1, 1, 1}
	src := fmt.ctprintf("%s/page.png", out)
	testing.expect(t, diri_os_headless_render_png(src, dl.count, W, H, &bg[0]))

	bt := new(Browser_Tab_State)
	defer free(bt)
	bt_annot_begin(bt, W, H)
	defer annot_stop(bt)
	bt_mark_all()
	save :: proc(t: ^testing.T, src: cstring, dst: string, c: Rect, w, h: i32) {
		g := &g_annot
		crop := [4]f32{c.x, c.y, c.w, c.h}
		d := strings.clone_to_cstring(dst, context.temp_allocator)
		testing.expect(t, diri_os_browser_annot_compose_file(src, d, g.base_w, g.base_h, &crop, raw_data(g.marks), i32(len(g.marks)), raw_data(g.pts), i32(len(g.pts)), raw_data(g.text), i32(len(g.text))), dst)
		b, err := os.read_entire_file_from_path(dst, context.temp_allocator)
		if !testing.expect(t, err == nil && len(b) > 24, dst) do return
		be :: proc(b: []u8) -> i32 {return i32(b[0]) << 24 | i32(b[1]) << 16 | i32(b[2]) << 8 | i32(b[3])}
		testing.expect_value(t, be(b[16:]), w)
		testing.expect_value(t, be(b[20:]), h)
	}
	save(t, src, fmt.tprintf("%s/annot-composed.png", out), annot_crop(), 1520, 840)
	save(t, src, fmt.tprintf("%s/annot-cropped.png", out), Rect{0, 120, 400, 220}, 800, 440)
}

@(test)
test_browser_tools_png :: proc(t: ^testing.T) {
	when BROWSER_TOOLS_PNG_OUT == "" do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init")
	_ = os.make_directory_all(BROWSER_TOOLS_PNG_OUT)
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	saved := new(App_State)
	saved^ = g_app
	saved_sug := g_bsug
	saved_menu := g_browser_srv_menu
	saved_c := g_cookies
	saved_tip := g_tip
	defer {
		g_app = saved^
		g_bsug = saved_sug
		g_browser_srv_menu = saved_menu
		g_cookies = saved_c
		g_tip = saved_tip
		free(saved)
	}
	ime: [4]f32
	for dark in ([2]bool{true, false}) {
		th := theme_build(.Neutral, dark, false)
		bg := th.surfaces[0]
		bg[3] = 1
		tone := dark ? "dark" : "light"
		W, H :: f32(800), f32(520)
		start :: proc(quads: [^]Quad, qcap: i32, w, h: f32, bg: [4]f32, th: ^Theme) -> Draw_List {
			dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, w, h}}
			draw_rect(&dl, Rect{0, 0, w, h}, bg)
			draw_surface(&dl, Rect{12, 12, w - 24, h - 24}, 1, 14, th, 0)
			return dl
		}
		shot :: proc(t: ^testing.T, dl: ^Draw_List, name, tone: string, w, h: f32, bg: [4]f32) {
			bg := bg
			p := fmt.ctprintf("%s/%s-%s.png", BROWSER_TOOLS_PNG_OUT, name, tone)
			testing.expect(t, diri_os_headless_render_png(p, dl.count, w, h, &bg[0]), string(p))
		}
		g_app.locale = .EN
		g_app.agent_count = 0
		g_app.beh = {}
		g_app.browser_used[0] = true
		bt := &g_app.browsers[0]
		sheet := Rect{12, 12, W - 24, H - 24}

		// Marks over a page, then the words being written, an area, and a page as narrow as a phone.
		for pass in 0 ..< 4 {
			browser_tab_init(bt, "http://localhost:3000/settings")
			if pass == 3 do bt.vp_preset = .Mobile
			dl := start(quads, qcap, W, H, bg, &th)
			annot_start(bt)
			geom, _ := draw_browser_toolbar(&dl, sheet, bt, true, &th, .Default, -1, -1, false, 0)
			pg := geom.page_r
			bt_mock_page(&dl, pg, dark)
			g_annot.base_w, g_annot.base_h = pg.w, pg.h
			mx, my := f32(-1), f32(-1)
			if pass != 3 do bt_mark_all()
			g_annot.tool = .Pen
			if pass == 1 {
				g_annot.tool = .Text
				annot_press({420, 330})
				_ = field_append_text(&g_annot.field, "Full width on mobile", false)
			}
			if pass == 2 {
				annot_clear()
				g_annot.tool = .Select
				g_annot.has_area = true
				g_annot.area = {20, 130, 380, 200}
			}
			if pass == 3 {
				g_annot.tool = .Select
				g_annot.hover, g_annot.hover_on = {32, 280, 140, 34}, true
				mx, my = pg.x + 60, pg.y + 290
			}
			_ = annot_draw(&dl, bt, pg, 1, &th, mx, my, false, &ime)
			names := [4]string{"annotate", "annotate-text", "annotate-area", "annotate-narrow"}
			shot(t, &dl, names[pass], tone, W, H, bg)
			annot_stop(bt)
		}

		// The servers menu, and with nothing running.
		for pass in 0 ..< 2 {
			browser_tab_init(bt, "http://localhost:3000/settings")
			g_bsug = {in_flight = true, other_at_ms = live_now_ms() + 1000}
			if pass == 0 {
				bt_server(&g_bsug.running[0], 3000, "web")
				bt_server(&g_bsug.running[1], 6006, "storybook")
				bt_server(&g_bsug.other[0], 5173, "a-folder-with-a-very-long-name-indeed")
				bt_server(&g_bsug.other[1], 8787, "telemetry")
				g_bsug.running_n, g_bsug.other_n = 2, 2
			}
			dl := start(quads, qcap, W, H, bg, &th)
			g_app.beh = {}
			geom, _ := draw_browser_toolbar(&dl, sheet, bt, true, &th, .Default, -1, -1, false, 0)
			browser_srv_menu_open(&g_app, bt, geom.servers_r, W, H)
			geom, _ = draw_browser_toolbar(&dl, sheet, bt, true, &th, .Default, -1, -1, true, 0)
			bt_mock_page(&dl, geom.page_r, dark)
			browser_srv_menu_draw(&dl, &g_app, pass == 0 ? 1 : -1, 1, &th)
			shot(t, &dl, pass == 0 ? "servers" : "servers-none", tone, W, H, bg)
			g_app.beh = {}
		}

		// Settings › Browser: as it is, with a file's sites, after an import.
		SW, SH :: f32(560), f32(420)
		for pass in 0 ..< 3 {
			g_cookies = {}
			if pass == 1 {
				path := fmt.tprintf("%s/_cookies.txt", BROWSER_TOOLS_PNG_OUT)
				_ = os.write_entire_file(path, BT_COOKIES)
				cookies_load(path, 2000)
				os.remove(path)
				g_cookies.sites[1].on = true
			}
			if pass == 2 do g_cookies.status, g_cookies.status_on = .Added_One, true
			dl := start(quads, qcap, SW, SH, bg, &th)
			draw_text(&dl, bw_tr(.Title), 40, 50, 17, th.text, .Medium)
			_ = browser_settings_draw(&dl, &g_app, 40, 82, SW - 80, Rect{0, 0, SW, SH}, &th, -1, -1, true)
			names := [3]string{"settings-browser", "settings-cookies", "settings-imported"}
			shot(t, &dl, names[pass], tone, SW, SH, bg)
			cookies_forget()
		}
	}
}
