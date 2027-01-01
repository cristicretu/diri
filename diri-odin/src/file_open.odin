package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Where a file opens, whichever way it was clicked: a name or a picture in a chat, a side chat, a
// tool's details, a terminal, the Files list or Changes.
//
//   What you work in opens on the right: text in Files, pages and PDFs in a browser pane.
//   What you look at opens over the chat: pictures and videos (attachment_zoom.odin).
//   What you listen to plays where you are, in a bar at the top (audio_player.odin).
//   What Diri can't show goes to the default app.
//
// ⌘-click is always the default app; a right click offers that, its folder and its path.

File_Open_As :: enum u8 {
	Files,
	Viewer,
	Player,
	Browser,
	Default_App,
}

// What to do with the file a link names.
File_Act :: enum u8 {
	Open,
	Default_App,
	Reveal,
	Copy_Path,
}

FILE_PLAYABLE_EXTS :: [?]string{"mp4", "mov", "m4v"}
FILE_PLAYABLE_FFMPEG :: [?]string{"mp4", "mov", "m4v", "webm", "mkv"} // Linux, where ffmpeg reads them (plat_media.c)

file_is_playable_video :: proc(path: string) -> bool {
	when ODIN_OS == .Windows do return false
	buf: [8]u8
	low, ok := file_ext_lower(path, buf[:])
	if !ok do return false
	when ODIN_OS == .Linux {
		for e in FILE_PLAYABLE_FFMPEG do if low == e do return diri_os_video_plays()
		return false
	}
	for e in FILE_PLAYABLE_EXTS do if low == e do return true
	return false
}

// `line`: the link names one, so it is about the text. `listed`: clicked in Files or Changes, where
// a picture shows in the pane itself.
file_open_as :: proc(path: string, line: i32 = 0, listed := false) -> File_Open_As {
	if file_is_video_path(path) do return file_is_playable_video(path) ? .Viewer : .Default_App
	if audio_is(path) do return audio_plays(path) ? .Player : .Default_App
	if file_is_html_path(path) {
		if line > 0 do return .Files
		return HAS_BROWSER ? .Browser : .Default_App
	}
	if file_is_pdf_path(path) do return HAS_BROWSER ? .Browser : .Files
	if file_is_image_path(path) && !listed do return .Viewer
	return .Files
}

// Opens a file that doesn't open in Files. `from`: what was clicked, for the picture to grow out of.
file_open_shown :: proc(app: ^App_State, abs: string, as: File_Open_As, from: Rect, scrolls := false) -> bool {
	switch as {
	case .Files:
		return false
	case .Viewer:
		zoom_open_file(abs, from, scrolls)
		return true
	case .Player:
		audio_toggle(abs)
		return true
	case .Browser:
		if browser_pane_open(app, file_page_url(abs)) do return true
	case .Default_App:
	}
	return file_open_external(abs)
}

file_reveal_hook: proc(abs_path: string) // tests

file_act_run :: proc(act: File_Act, abs: string) {
	switch act {
	case .Open:
	case .Default_App:
		_ = file_open_external(abs)
	case .Reveal:
		if file_reveal_hook != nil do file_reveal_hook(abs)
		else do diri_os_reveal_in_finder(strings.clone_to_cstring(abs, context.temp_allocator))
	case .Copy_Path:
		diri_os_clipboard_set(raw_data(abs), i32(len(abs)))
	}
}

// Puts a picture on the clipboard: the picture itself, and the file for apps that take files.
file_copy_picture :: proc(path: string) -> bool {
	defer clip_peek_seen() // clip_peek.odin: Diri's own copy
	return diri_os_clipboard_set_picture(strings.clone_to_cstring(path, context.temp_allocator))
}

// file:// address of a local file, with what an address can't hold escaped.
file_page_url :: proc(abs: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "file://")
	for i in 0 ..< len(abs) {
		c := abs[i]
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '/', '-', '_', '.', '~':
			strings.write_byte(&b, c)
		case:
			fmt.sbprintf(&b, "%%%02X", c)
		}
	}
	return strings.to_string(b)
}

// ── Pages beside the chat ────────────────────────────────────────────────────

@(private = "file")
g_link_page: struct {
	id:  [64]u8, // the browser pane a link opened; the next one goes there while it is on screen
	len: int,
}

// Shows `url` in a browser pane on the right, or under the Files pane when that is there. False when
// there is no room for one more pane, or no browser on this system.
browser_pane_open :: proc(app: ^App_State, url: string) -> bool {
	when !HAS_BROWSER do return false
	src := app.active_agent
	if src < 0 || src >= app.agent_count || len(url) >= len(Browser_Tab_State{}.url_buf) do return false
	if bi := find_agent_idx_by_id(app, string(g_link_page.id[:g_link_page.len])); g_link_page.len > 0 && bi >= 0 && is_agent_visible(app, bi) {
		if bt := app_browser_for_agent(app, bi); bt != nil {
			browser_tab_go(bt, url)
			return true
		}
	}
	if si := split_active_index(app); si >= 0 && app.splits[si].pane_count >= MAX_SPLIT_PANES do return false
	anchor, side := src, Split_Drop_Side.Right
	if di := diff_agent_idx(app); di >= 0 && is_agent_visible(app, di) do anchor, side = di, .Below
	anchor_id := strings.clone(agent_id(&app.agents[anchor]), context.temp_allocator)
	group := app.agents[src].group
	idx := create_browser_session(app, group, url, show = false)
	if idx < 0 do return false
	g_link_page.len = copy(g_link_page.id[:], agent_id(&app.agents[idx]))
	if !split_put(app, idx, find_agent_idx_by_id(app, anchor_id), side, focus = false) do select_agent(app, idx)
	return true
}

// http(s) on this computer: what an agent has running.
page_url_is_local :: proc(url: string) -> bool {
	s := url
	switch {
	case strings.has_prefix(s, "http://"):  s = s[7:]
	case strings.has_prefix(s, "https://"): s = s[8:]
	case:                                   return false
	}
	for h in ([]string{"localhost", "127.0.0.1", "0.0.0.0", "[::1]"}) {
		if !strings.has_prefix(s, h) do continue
		if len(s) == len(h) do return true
		c := s[len(h)]
		return c == ':' || c == '/' || c == '?' || c == '#'
	}
	return false
}

// A web link: what runs on this computer opens beside the chat, everything else in the browser.
// ⌘ (`outside`) is always the browser.
page_link_open :: proc(app: ^App_State, url: string, mods: u32, outside: bool) {
	if !outside && page_url_is_local(url) && browser_pane_open(app, url) do return
	open_clicked_link(url, mods)
}

// ── A right click on a file ──────────────────────────────────────────────────

Ctx_File :: struct {
	valid:    bool,
	menu:     bool, // wants its menu opened (ctx_file_take_menu)
	url:      [1024]u8, // as clicked: a link, or a path
	url_len:  int,
	base:     [1024]u8,
	base_len: int,
}

g_ctx_file: Ctx_File

// A link this menu is for. A picture's is its whole path, whatever is in its name (media_paths.odin).
ctx_file_is :: proc(url: string) -> bool {return path_abs(url) || file_link_is_local(url)}

ctx_file_set :: proc(url, base: string) {
	g_ctx_file = {}
	if len(url) > len(g_ctx_file.url) || len(base) > len(g_ctx_file.base) do return
	g_ctx_file.valid = true
	g_ctx_file.url_len = copy(g_ctx_file.url[:], url)
	g_ctx_file.base_len = copy(g_ctx_file.base[:], base)
}

ctx_file_items :: proc(app: ^App_State, out: ^[CTX_MENU_MAX]Ctx_Menu_Item) -> (n: int) {
	if g_ctx_file_diff.valid {
		out[n] = Ctx_Menu_Item{.Open_In_Diff, "Open in diff", false, 0}
		n += 1
	}
	if !g_ctx_file.valid do return
	out[n + 0] = Ctx_Menu_Item{.File_Default_App, tr(app.locale, .Tip_Open_Default_App), false, 0}
	out[n + 1] = Ctx_Menu_Item{.File_Reveal, tr(app.locale, .Ctx_Show_In_Folder), false, 0}
	out[n + 2] = Ctx_Menu_Item{.File_Copy_Path, tr(app.locale, .Tip_Copy_Path), false, 0}
	return n + 3
}

// Another pane asked for the file menu (a row in Files): main.odin opens it where the click was.
ctx_file_take_menu :: proc(app: ^App_State, ev: Event) -> bool {
	if ev.kind != .Right_Mouse_Down || !g_ctx_file.menu do return false
	g_ctx_file.menu = false
	app.ctx_menu = Ctx_Menu_State{target_kind = .File_Link, target_idx = -1, pos_x = ev.x, pos_y = ev.y}
	return true
}

ctx_file_run :: proc(app: ^App_State, act: File_Act) {
	c := &g_ctx_file
	if !c.valid do return
	c.valid = false
	// A path as it is, whatever is in its name; a link is looked up.
	if p := string(c.url[:c.url_len]); path_abs(p) && os.exists(p) {
		file_act_run(act, p)
		return
	}
	_ = file_link_open(app, string(c.url[:c.url_len]), string(c.base[:c.base_len]), act = act)
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_file_open_as :: proc(t: ^testing.T) {
	mac := ODIN_OS == .Darwin
	testing.expect_value(t, file_open_as("src/app.ts"), File_Open_As.Files)
	testing.expect_value(t, file_open_as("PLAN.md", 4), File_Open_As.Files)
	testing.expect_value(t, file_open_as("out/shot.PNG"), File_Open_As.Viewer)
	testing.expect_value(t, file_open_as("out/shot.png", listed = true), File_Open_As.Files)
	plays := mac
	webm := File_Open_As.Default_App
	when ODIN_OS == .Linux {
		plays = diri_os_video_plays() // where ffmpeg is installed
		if plays do webm = .Viewer
	}
	testing.expect_value(t, file_open_as("clip.mp4"), plays ? File_Open_As.Viewer : .Default_App)
	testing.expect_value(t, file_open_as("clip.MOV", 1), plays ? File_Open_As.Viewer : .Default_App)
	testing.expect_value(t, file_open_as("a\\b\\clip.webm"), webm)
	testing.expect_value(t, file_open_as("out/vocals.WAV"), plays ? File_Open_As.Player : .Default_App)
	testing.expect_value(t, file_open_as("out/mix.mp3", listed = true), plays ? File_Open_As.Player : .Default_App)
	testing.expect_value(t, file_open_as("v2/index.HTM"), mac ? File_Open_As.Browser : .Default_App)
	testing.expect_value(t, file_open_as("index.html", 42), File_Open_As.Files)
	testing.expect_value(t, file_open_as("spec.pdf"), mac ? File_Open_As.Browser : .Files)
	testing.expect_value(t, file_open_as(".html"), File_Open_As.Files)
	testing.expect_value(t, file_open_as("a.html/readme.txt"), File_Open_As.Files)
}

@(test)
test_file_page_url_and_local_pages :: proc(t: ^testing.T) {
	testing.expect_value(t, file_page_url("/a b/x#1?.html"), "file:///a%20b/x%231%3F.html")
	for u in ([]string{"http://localhost:3000/x", "http://127.0.0.1", "https://localhost/", "http://[::1]:80", "http://0.0.0.0:8000?a"}) do testing.expect(t, page_url_is_local(u), u)
	for u in ([]string{"https://example.com", "http://localhost.evil.com", "http://127.0.0.11/", "localhost:3000", "file:///x"}) do testing.expect(t, !page_url_is_local(u), u)
}

@(test)
test_ctx_file_takes_any_name :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	path := fmt.tprintf("%s/../build/ctx file 10.30 (1):2.png", #directory)
	_ = os.write_entire_file(path, []u8{1})
	defer os.remove(path)
	@(static) got: struct {buf: [1024]u8, n: int}
	got.n = 0
	prev := file_reveal_hook
	file_reveal_hook = proc(abs: string) {got.n = copy(got.buf[:], abs)}
	defer file_reveal_hook = prev
	ctx_file_set(path, "")
	ctx_file_run(&g_app, .Reveal)
	testing.expect_value(t, string(got.buf[:got.n]), path)
	testing.expect(t, !g_ctx_file.valid)
}
