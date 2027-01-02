package diri

// ── Pages agents write ───────────────────────────────────────────────────────
//
// When an agent in a chat writes a whole HTML page, the page opens in a browser pane beside the chat,
// and loads again when the agent changes it or a file next to it. The keyboard stays where it was. A
// chat that isn't on screen gets its page when it is next looked at. Closing the pane is an answer:
// that page doesn't open by itself again. Settings › Browser turns this off.
//
// Only pages that work from disk: templates, and shells that need a build or a server, would open blank.
// Chats on this Mac only; what a terminal agent writes isn't reported to Diri.

import "base:runtime"
import "core:encoding/json"
import "core:os"
import "core:strings"

WRITTEN_SETTLE_MS :: 300       // agents often write a file more than once in a row
WRITTEN_HEAD_MAX  :: 64 * 1024 // how much of a page decides
WRITTEN_PAGES_MAX :: 8
WRITTEN_SEEN_MAX  :: 64

Written_Look :: enum u8 {Not_Yet, Looking, Opens, Not_A_Page}

Written_File :: struct {
	thread: string, // heap
	path:   string, // heap
	at_ms:  i64,
	page:   bool, // a whole HTML page: may open. Else it only makes an open page load again.
	look:   Written_Look,
}

// A page that was opened for a chat, and the tab it went to.
Written_Seen :: struct {
	thread, path, tab: string, // heap
}

Written_State :: struct {
	off:      bool, // the setting; stored as pages_stay_closed
	files:    [WRITTEN_PAGES_MAX]Written_File,
	n:        int,
	seen:     [WRITTEN_SEEN_MAX]Written_Seen,
	seen_n:   int,
	job_path: string, // heap; the file being looked at off the main thread
	job_busy: bool,
	job_ok:   bool,
	inline_:  bool, // tests: look on the spot
}

g_written: Written_State

written_ext :: proc(path: string) -> (page, part: bool) {
	low := strings.to_lower(path_base(path), context.temp_allocator)
	dot := strings.last_index_byte(low, '.')
	if dot <= 0 do return
	switch low[dot + 1:] {
	case "html", "htm":
		return true, false
	case "css", "js", "mjs", "json", "svg", "png", "jpg", "jpeg", "gif", "webp", "avif", "woff", "woff2":
		return false, true
	}
	return
}

// Folders whose HTML isn't a page to look at.
written_skip_dir :: proc(path: string) -> bool {
	rest := path
	for part in strings.split_iterator(&rest, "/") {
		switch part {
		case "node_modules", ".git", "templates", "_includes", "_layouts", "fixtures", "testdata", "__tests__", "__snapshots__":
			return true
		}
	}
	return false
}

// Would this page show something when opened from disk?
written_is_page :: proc(head: string) -> bool {
	if strings.index_byte(head, 0) >= 0 do return false
	low := strings.to_lower(head, context.temp_allocator)
	if !strings.contains(low, "<html") && !strings.contains(low, "<!doctype html") && !strings.contains(low, "<body") do return false
	// Template marks, outside scripts and styles, where braces are ordinary.
	rest := low
	for len(rest) > 0 {
		a, b := strings.index(rest, "<script"), strings.index(rest, "<style")
		cut := a < 0 ? b : b < 0 ? a : min(a, b)
		text := cut < 0 ? rest : rest[:cut]
		for mark in ([?]string{"{{", "{%", "<%", "<?php", "<?="}) do if strings.contains(text, mark) do return false
		if cut < 0 do break
		rest = rest[cut:]
		close := strings.has_prefix(rest, "<script") ? "</script" : "</style"
		tag_end := strings.index_byte(rest, '>')
		if strings.has_prefix(rest, "<script") && tag_end > 0 && written_needs_server(rest[:tag_end]) do return false
		end := strings.index(rest, close)
		if end < 0 do break
		rest = rest[end + len(close):]
	}
	// A stylesheet at the site's root isn't there on disk.
	rest = low
	for {
		i := strings.index(rest, "<link")
		if i < 0 do break
		rest = rest[i + 5:]
		end := strings.index_byte(rest, '>')
		if end < 0 do break
		if strings.contains(rest[:end], "stylesheet") && written_at_root(written_attr(rest[:end], "href")) do return false
	}
	return true
}

@(private = "file")
written_at_root :: proc(u: string) -> bool {
	return strings.has_prefix(u, "/") && !strings.has_prefix(u, "//")
}

@(private = "file")
written_attr :: proc(tag, name: string) -> string {
	rest := tag
	for {
		i := strings.index(rest, name)
		if i < 0 do return ""
		before := i == 0 || rest[i - 1] == ' ' || rest[i - 1] == '\n' || rest[i - 1] == '\t'
		rest = strings.trim_left_space(rest[i + len(name):])
		if !before || !strings.has_prefix(rest, "=") do continue
		rest = strings.trim_left_space(rest[1:])
		if len(rest) == 0 do return ""
		if q := rest[0]; q == '"' || q == '\'' {
			end := strings.index_byte(rest[1:], q)
			return end < 0 ? rest[1:] : rest[1:][:end]
		}
		end := strings.index_any(rest, " \t\n>")
		return end < 0 ? rest : rest[:end]
	}
}

// A script tag for a page that comes from a server: at the site's root, not yet compiled, or a local
// module (WebKit doesn't load those from disk).
@(private = "file")
written_needs_server :: proc(tag: string) -> bool {
	src := written_attr(tag, "src")
	if len(src) == 0 do return false
	if written_at_root(src) do return true
	for ext in ([?]string{".ts", ".tsx", ".jsx"}) do if strings.has_suffix(src, ext) do return true
	remote := strings.has_prefix(src, "http:") || strings.has_prefix(src, "https:") || strings.has_prefix(src, "//")
	return !remote && written_attr(tag, "type") == "module"
}

// file:///Users/me/my%20page.html
written_url :: proc(path: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, "file://")
	hex := "0123456789ABCDEF"
	for i in 0 ..< len(path) {
		switch b := path[i]; b {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '/', '-', '_', '.', '~':
			strings.write_byte(&sb, b)
		case:
			strings.write_byte(&sb, '%')
			strings.write_byte(&sb, hex[b >> 4])
			strings.write_byte(&sb, hex[b & 15])
		}
	}
	return strings.to_string(sb)
}

// The file a tab shows, "" when it shows something else.
written_url_path :: proc(url: string) -> string {
	if !strings.has_prefix(url, "file://") do return ""
	s := url[len("file://"):]
	if strings.has_prefix(s, "localhost/") do s = s[len("localhost"):]
	if i := strings.index_any(s, "?#"); i >= 0 do s = s[:i]
	sb := strings.builder_make(context.temp_allocator)
	nib :: proc(c: u8) -> int {
		switch c {
		case '0' ..= '9': return int(c - '0')
		case 'a' ..= 'f': return int(c - 'a') + 10
		case 'A' ..= 'F': return int(c - 'A') + 10
		}
		return -1
	}
	for i := 0; i < len(s); i += 1 {
		if s[i] == '%' && i + 2 < len(s) && nib(s[i + 1]) >= 0 && nib(s[i + 2]) >= 0 {
			strings.write_byte(&sb, u8(nib(s[i + 1]) << 4 | nib(s[i + 2])))
			i += 2
		} else {
			strings.write_byte(&sb, s[i])
		}
	}
	return strings.to_string(sb)
}

// A finished tool call from a chat (client.odin, "tool_detail"). Main thread.
written_note :: proc(obj: json.Object) {
	when !HAS_BROWSER do return
	if g_written.off do return
	d, ok := obj["d"].(json.Object)
	if !ok || json_obj_int(d, "st", 0) != int(Step_Status.Done) || json_obj_int(d, "k", 0) != int(Step_Kind.Edit) do return
	path := json_obj_str(d, "fp", "")
	if !strings.has_prefix(path, "/") do return
	tool := json_obj_str(d, "tn", "")
	whole := tool == "Write"
	if !whole && tool != "Edit" && tool != "MultiEdit" && tool != "NotebookEdit" {
		whole = len(json_obj_str(d, "old", "")) == 0 && json_obj_int(d, "del", 0) == 0 && json_obj_int(d, "add", 0) > 0
	}
	written_add(json_obj_str(obj, "thread_id", ""), path, whole)
}

written_add :: proc(thread, path: string, whole: bool) {
	page, part := written_ext(path)
	if len(thread) == 0 || (!page && !part) || written_skip_dir(path) do return
	w := &g_written
	now := live_now_ms()
	for &f in w.files[:w.n] do if f.path == path && f.thread == thread {
		f.at_ms = now
		f.page |= page && whole
		f.look = .Not_Yet
		return
	}
	if w.n == WRITTEN_PAGES_MAX do written_drop(0)
	heap := runtime.heap_allocator()
	w.files[w.n] = Written_File{thread = strings.clone(thread, heap), path = strings.clone(path, heap), at_ms = now, page = page && whole}
	w.n += 1
	when HAS_BROWSER do if !w.inline_ do diri_os_request_render_after(WRITTEN_SETTLE_MS + 20)
}

// The agent asked for a page itself: what it wrote before that no longer opens by itself, which would
// put an older page in the new one's place. Pages already open still load again.
written_superseded :: proc(thread: string) {
	if len(thread) == 0 do return
	for &f in g_written.files[:g_written.n] do if f.thread == thread do f.page = false
}

@(private = "file")
written_drop :: proc(i: int) {
	w := &g_written
	heap := runtime.heap_allocator()
	delete(w.files[i].thread, heap)
	delete(w.files[i].path, heap)
	for k in i ..< w.n - 1 do w.files[k] = w.files[k + 1]
	w.n -= 1
	w.files[w.n] = {}
}

written_forget :: proc() {
	w := &g_written
	for w.n > 0 do written_drop(w.n - 1)
	heap := runtime.heap_allocator()
	for s in w.seen[:w.seen_n] {
		delete(s.thread, heap)
		delete(s.path, heap)
		delete(s.tab, heap)
	}
	w.seen_n = 0
}

written_look_file :: proc(path: string) -> bool {
	f, err := os.open(path)
	if err != nil do return false
	defer os.close(f)
	buf := make([]u8, WRITTEN_HEAD_MAX, context.temp_allocator)
	n := 0
	for n < len(buf) {
		k, rerr := os.read(f, buf[n:])
		if k <= 0 || rerr != nil do break
		n += k
	}
	return written_is_page(string(buf[:n]))
}

@(private = "file")
written_look_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_written.job_ok = written_look_file(g_written.job_path)
}

@(private = "file")
written_look_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	w := &g_written
	for &f in w.files[:w.n] do if f.look == .Looking && f.path == w.job_path do f.look = w.job_ok ? .Opens : .Not_A_Page
	delete(w.job_path, runtime.heap_allocator())
	w.job_path = ""
	w.job_busy = false
	remote_request_render()
}

@(private = "file")
written_look :: proc(f: ^Written_File) {
	w := &g_written
	if w.inline_ {
		f.look = written_look_file(f.path) ? .Opens : .Not_A_Page
		return
	}
	if w.job_busy do return // the next frame after it is done
	w.job_busy = true
	w.job_path = strings.clone(f.path, runtime.heap_allocator())
	f.look = .Looking
	when HAS_BROWSER do diri_os_dispatch_async_bg(written_look_work, written_look_done, nil)
}

written_tick :: proc(app: ^App_State) {
	w := &g_written
	if w.n == 0 do return
	if w.off {
		for w.n > 0 do written_drop(w.n - 1)
		return
	}
	now := live_now_ms()
	for i := 0; i < w.n; {
		f := &w.files[i]
		if now - f.at_ms < WRITTEN_SETTLE_MS {
			i += 1
			continue
		}
		showing, held := written_reload(app, f.path)
		if held { // being marked up: after that
			i += 1
			continue
		}
		ai := find_agent_idx_by_id(app, f.thread)
		if showing || !f.page || f.look == .Not_A_Page || ai < 0 || len(remote_row_host(&app.agents[ai])) > 0 || written_was_closed(app, f.thread, f.path) {
			written_drop(i)
			continue
		}
		if !is_agent_visible(app, ai) || app.sb_drag.phase != nil {
			i += 1
			continue
		}
		if f.look == .Not_Yet do written_look(f)
		if f.look == .Opens {
			written_open(app, ai, f.path)
			written_drop(i)
			continue
		}
		if f.look != .Not_A_Page do i += 1
	}
}

// Loads again every open page that is this file or sits above it.
@(private = "file")
written_reload :: proc(app: ^App_State, path: string) -> (showing, held: bool) {
	is_page, _ := written_ext(path)
	for &bt, i in app.browsers {
		if !app.browser_used[i] do continue
		at := written_url_path(browser_tab_url(&bt))
		if len(at) == 0 do continue
		if at != path {
			dir := at[:len(at) - len(path_base(at))]
			if is_page || len(dir) < 2 || !strings.has_prefix(path, dir) do continue
		}
		if annot_is_on(&bt) do return true, true
		showing = true
		if bt.native_slot >= 0 do browser_reload(&bt)
	}
	return
}

// It opened before for this chat and that tab is gone.
@(private = "file")
written_was_closed :: proc(app: ^App_State, thread, path: string) -> bool {
	for s in g_written.seen[:g_written.seen_n] {
		if s.thread == thread && s.path == path && find_agent_idx_by_id(app, s.tab) < 0 do return true
	}
	return false
}

written_remember :: proc(thread, path, tab: string) {
	w := &g_written
	heap := runtime.heap_allocator()
	for &s in w.seen[:w.seen_n] do if s.thread == thread && s.path == path {
		delete(s.tab, heap)
		s.tab = strings.clone(tab, heap)
		return
	}
	if w.seen_n == WRITTEN_SEEN_MAX {
		delete(w.seen[0].thread, heap)
		delete(w.seen[0].path, heap)
		delete(w.seen[0].tab, heap)
		copy(w.seen[:], w.seen[1:])
		w.seen_n -= 1
	}
	w.seen[w.seen_n] = {strings.clone(thread, heap), strings.clone(path, heap), strings.clone(tab, heap)}
	w.seen_n += 1
}

@(private = "file")
written_open :: proc(app: ^App_State, chat: int, path: string) {
	url := written_url(path)
	if len(url) >= BROWSER_URL_MAX do return
	thread := strings.clone(agent_id(&app.agents[chat]), context.temp_allocator)
	// The chat's tab, when it shows a page from disk: no second pane (browser_agent_tab.odin).
	if ti := agent_tab_find(app, thread, "", url, from_disk = true); ti >= 0 {
		browser_tab_go(app_browser_for_agent(app, ti), url)
		g_agent_tab_rev += 1
		written_remember(thread, path, agent_id(&app.agents[ti]))
		return
	}
	if si, _ := find_split_for_agent(app, chat); si >= 0 ? app.splits[si].pane_count >= MAX_SPLIT_PANES : split_free(app) < 0 do return
	idx := create_browser_session(app, app.agents[chat].group, url, show = false)
	if idx < 0 do return
	agent_tab_mark(app_browser_for_agent(app, idx), thread)
	if !agent_pane_put(app, idx, find_agent_idx_by_id(app, thread), .Right) do return
	written_remember(thread, path, agent_id(&app.agents[idx]))
}
