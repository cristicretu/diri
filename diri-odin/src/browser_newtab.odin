package diri

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

// ── Browser new tab + error page ─────────────────────────────────────────────
// A new browser tab opens on nothing: the address bar has the keyboard and the page lists real
// places to go, the project's running web servers (listening sockets whose process runs inside the
// project, confirmed by an HTML answer) and pages opened before. Nothing found, nothing listed.
// A failed load hides the web view and says what happened in one plain line, with Try again.

BROWSER_SUG_MAX :: 8
BROWSER_RECENT_MAX :: 12
BROWSER_ADDRESS_PLACEHOLDER :: "Search or enter address"

Browser_Sug_Kind :: enum u8 {
	Running,
	Recent,
}

Browser_Suggestion :: struct {
	url:        [256]u8,
	url_len:    int,
	detail:     [32]u8, // process name for a running server ("node", "bun")
	detail_len: int,
	kind:       Browser_Sug_Kind,
	port:       int,
	pid:        i32,
	folder:     [48]u8, // where a running server runs ("web")
	folder_len: int,
}

browser_sug_url :: proc(s: ^Browser_Suggestion) -> string {return string(s.url[:s.url_len])}
browser_sug_detail :: proc(s: ^Browser_Suggestion) -> string {return string(s.detail[:s.detail_len])}
browser_sug_folder :: proc(s: ^Browser_Suggestion) -> string {return string(s.folder[:s.folder_len])}

Browser_Suggest_Cache :: struct {
	running:       [BROWSER_SUG_MAX]Browser_Suggestion,
	running_n:     int,
	other:         [BROWSER_SUG_MAX]Browser_Suggestion, // running outside the project (browser_servers.odin)
	other_n:       int,
	other_at_ms:   i64,
	project:       [512]u8,
	project_len:   int,
	scanned_at_ms: i64,
	recent:        [BROWSER_RECENT_MAX][256]u8,
	recent_len:    [BROWSER_RECENT_MAX]int,
	recent_n:      int,
	recent_loaded: bool,
	in_flight:     bool,
	// Background job inputs/outputs (owned by the job while in_flight).
	job_project:   [512]u8,
	job_project_n: int,
	job_running:   [BROWSER_SUG_MAX]Browser_Suggestion,
	job_running_n: int,
	job_wide:      bool, // look outside the project too
	job_other:     [BROWSER_SUG_MAX]Browser_Suggestion,
	job_other_n:   int,
	job_load:      bool,
	job_recent:    [BROWSER_RECENT_MAX][256]u8,
	job_recent_len: [BROWSER_RECENT_MAX]int,
	job_recent_n:  int,
	// Recent-list save (tiny file, written off the main thread).
	save_buf:      [BROWSER_RECENT_MAX * 257]u8,
	save_len:      int,
	save_in_flight: bool,
	save_again:    bool,
}

g_bsug: Browser_Suggest_Cache

browser_recent_path :: proc() -> string {
	return fmt.tprintf("%s/browser_recent", diri_data_dir(context.temp_allocator))
}

// ── Tab lifecycle helpers (called from browser_apply_toolbar_action) ─────────

// The web view is created on first navigation, so an empty tab costs no WebKit process.
browser_ensure_native :: proc(bt: ^Browser_Tab_State) {
	if bt == nil || bt.native_slot >= 0 || bt.url_len == 0 do return
	when ODIN_OS == .Darwin && !ODIN_TEST { // tests that want a web view make their own
		bt.native_slot = diri_os_browser_create(strings.clone_to_cstring(browser_tab_url(bt), context.temp_allocator))
	}
}

browser_navigate :: proc(bt: ^Browser_Tab_State, url: string) {
	if bt == nil || len(url) == 0 do return
	bt.error_len = 0
	bt.sug_sel = -1
	browser_recent_add(url)
	if bt.native_slot < 0 {
		browser_ensure_native(bt)
		return
	}
	when ODIN_OS == .Darwin {
		diri_os_browser_navigate(bt.native_slot, strings.clone_to_cstring(url, context.temp_allocator))
	}
}

browser_reload :: proc(bt: ^Browser_Tab_State) {
	if bt == nil || bt.url_len == 0 do return
	bt.error_len = 0
	if bt.native_slot < 0 {
		browser_ensure_native(bt)
		return
	}
	when ODIN_OS == .Darwin {
		diri_os_browser_reload(bt.native_slot)
	}
}

browser_open_suggestion :: proc(bt: ^Browser_Tab_State) {
	if bt == nil || bt.sug_sel < 0 || bt.sug_sel >= bt.sug_count do return
	agent_tab_release(bt) // browser_agent_tab.odin
	browser_tab_go(bt, browser_sug_url(&bt.sug[bt.sug_sel]))
}

browser_tab_go :: proc(bt: ^Browser_Tab_State, u: string) {
	n := min(len(u), len(bt.url_buf))
	copy(bt.url_buf[:n], u[:n])
	bt.url_len = n
	bt.editing_url = false
	field_clear(&bt.url_field)
	field_append_text(&bt.url_field, browser_tab_url(bt), allow_newlines = false)
	browser_navigate(bt, browser_tab_url(bt))
}

// The native page is shown only when there is one to show: not on the new-tab page and not over
// a failed load (both are drawn by the app underneath).
browser_tab_shows_page :: proc(bt: ^Browser_Tab_State) -> bool {
	if bt == nil || bt.url_len == 0 do return false
	return !(bt.error_len > 0 && !bt.is_loading)
}

browser_tab_project :: proc(bt: ^Browser_Tab_State) -> string {
	if bt == nil do return ""
	base := uintptr(&g_app.browsers[0])
	p := uintptr(bt)
	if p < base do return ""
	slot := int((p - base) / size_of(Browser_Tab_State))
	if slot >= MAX_BROWSER_SESSIONS do return ""
	for i in 0 ..< g_app.agent_count {
		a := &g_app.agents[i]
		if at, open := row_browser_slot(a); open && at == slot && a.project_path_len > 0 {
			return strings.trim_right(string(a.project_path_buf[:a.project_path_len]), "/")
		}
	}
	return ""
}

// ── Recent pages ─────────────────────────────────────────────────────────────

browser_recent_add :: proc(url: string) {
	u := strings.trim_space(url)
	if len(u) == 0 || len(u) > 255 do return
	if strings.has_prefix(u, "https://www.google.com/search?") || strings.has_prefix(u, "about:") do return
	c := &g_bsug
	// Move to front, dedupe.
	keep: [BROWSER_RECENT_MAX][256]u8
	keep_len: [BROWSER_RECENT_MAX]int
	kn := 0
	copy(keep[0][:], u)
	keep_len[0] = len(u)
	kn = 1
	for i in 0 ..< c.recent_n {
		r := string(c.recent[i][:c.recent_len[i]])
		if r == u || kn >= BROWSER_RECENT_MAX do continue
		keep[kn] = c.recent[i]
		keep_len[kn] = c.recent_len[i]
		kn += 1
	}
	c.recent = keep
	c.recent_len = keep_len
	c.recent_n = kn
	if c.recent_loaded do browser_recent_save()
}

browser_recent_save :: proc() {
	c := &g_bsug
	if c.save_in_flight {
		c.save_again = true
		return
	}
	n := 0
	for i in 0 ..< c.recent_n {
		l := c.recent_len[i]
		copy(c.save_buf[n:], c.recent[i][:l])
		n += l
		c.save_buf[n] = '\n'
		n += 1
	}
	c.save_len = n
	c.save_in_flight = true
	when ODIN_OS == .Darwin {
		diri_os_dispatch_async_bg(browser_recent_save_bg, browser_recent_save_done, nil)
	}
}

browser_recent_save_bg :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	_ = diri_ensure_data_dir()
	path := browser_recent_path()
	_ = diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(g_bsug.save_buf[:]), i32(g_bsug.save_len))
}

browser_recent_save_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	g_bsug.save_in_flight = false
	if g_bsug.save_again {
		g_bsug.save_again = false
		browser_recent_save()
	}
}

// ── Running servers in the project (lsof, off the main thread) ───────────────

Browser_Listen :: struct {
	pid:  int,
	port: int,
	cmd:  string,
}

// Parses `lsof -nP -iTCP -sTCP:LISTEN -Fpcn`. Keeps sockets a browser on this Mac can reach.
browser_parse_lsof_listen :: proc(out: string, dst: []Browser_Listen) -> int {
	n := 0
	pid := -1
	cmd := ""
	s := out
	for line in strings.split_lines_iterator(&s) {
		if len(line) < 2 do continue
		switch line[0] {
		case 'p':
			pid = strconv.parse_int(line[1:]) or_else -1
			cmd = ""
		case 'c':
			cmd = line[1:]
		case 'n':
			addr := line[1:]
			colon := strings.last_index_byte(addr, ':')
			if colon <= 0 || pid < 0 do continue
			host := addr[:colon]
			port := strconv.parse_int(addr[colon + 1:]) or_else 0
			if port <= 0 || port > 65535 do continue
			if !(host == "*" || host == "127.0.0.1" || host == "[::1]" || host == "localhost" || host == "0.0.0.0" || host == "[::]") do continue
			dup := false
			for k in 0 ..< n do if dst[k].port == port do dup = true
			if dup || n >= len(dst) do continue
			dst[n] = Browser_Listen{pid = pid, port = port, cmd = cmd}
			n += 1
		}
	}
	return n
}

// Parses `lsof -a -d cwd -Fpn -p <pids>` into pid -> cwd pairs.
browser_parse_lsof_cwd :: proc(out: string, pids: []int, cwds: []string) -> int {
	n := 0
	pid := -1
	s := out
	for line in strings.split_lines_iterator(&s) {
		if len(line) < 2 do continue
		if line[0] == 'p' {
			pid = strconv.parse_int(line[1:]) or_else -1
		} else if line[0] == 'n' && pid >= 0 && n < len(pids) {
			pids[n] = pid
			cwds[n] = line[1:]
			n += 1
		}
	}
	return n
}

browser_path_inside :: proc(path, root: string) -> bool {
	if len(root) == 0 || len(path) == 0 do return false
	p := strings.trim_right(path, "/")
	r := strings.trim_right(root, "/")
	return p == r || (strings.has_prefix(p, r) && len(p) > len(r) && p[len(r)] == '/')
}

@(private = "file")
browser_run_capture :: proc(cmd: []string) -> string {
	_, stdout, _, err := proc_exec(os.Process_Desc{command = cmd}, context.temp_allocator)
	if err != nil do return ""
	return string(stdout) // lsof exits 1 when some pids were unreadable; the rows it printed still count
}

// One short HTTP request: true when the port answers with an HTML page (rules out debuggers,
// language servers and APIs that also listen inside the project).
browser_port_serves_html :: proc(port: int) -> bool {
	ep := net.Endpoint{address = net.IP4_Address{127, 0, 0, 1}, port = port}
	sock, err := net.dial_tcp_from_endpoint(ep)
	if err != nil do return false
	defer net.close(sock)
	_ = net.set_option(sock, .Receive_Timeout, time.Millisecond * 600)
	_ = net.set_option(sock, .Send_Timeout, time.Millisecond * 300)
	req := fmt.tprintf("GET / HTTP/1.0\r\nHost: localhost:%d\r\nAccept: text/html\r\n\r\n", port)
	if _, serr := net.send_tcp(sock, transmute([]u8)req); serr != nil do return false
	buf: [2048]u8
	got := 0
	for got < len(buf) {
		k, rerr := net.recv_tcp(sock, buf[got:])
		if rerr != nil || k <= 0 do break
		got += k
		if strings.contains(string(buf[:got]), "\r\n\r\n") do break
	}
	head := strings.to_lower(string(buf[:got]), context.temp_allocator)
	if !strings.has_prefix(head, "http/") do return false
	return strings.contains(head, "content-type: text/html")
}

// Servers inside the project go in `out`. `other`, when asked for, takes the rest a person is likely
// to have started (browser_server_elsewhere).
browser_scan_running :: proc(project: string, out: []Browser_Suggestion, other: []Browser_Suggestion = nil) -> (n, other_n: int) {
	if len(project) == 0 && len(other) == 0 do return
	listen: [32]Browser_Listen
	ln := browser_parse_lsof_listen(browser_run_capture({"/usr/sbin/lsof", "-nP", "-iTCP", "-sTCP:LISTEN", "-Fpcn"}), listen[:])
	if ln == 0 do return
	pid_list := strings.builder_make(context.temp_allocator)
	for i in 0 ..< ln {
		if i > 0 do strings.write_byte(&pid_list, ',')
		fmt.sbprintf(&pid_list, "%d", listen[i].pid)
	}
	pids: [32]int
	cwds: [32]string
	cn := browser_parse_lsof_cwd(browser_run_capture({"/usr/sbin/lsof", "-a", "-d", "cwd", "-Fpn", "-p", strings.to_string(pid_list)}), pids[:], cwds[:])
	home := os.get_env("HOME", context.temp_allocator)
	for i in 0 ..< ln {
		if listen[i].pid == os.get_pid() do continue
		cwd := ""
		for k in 0 ..< cn do if pids[k] == listen[i].pid do cwd = cwds[k]
		inside := browser_path_inside(cwd, project)
		if !inside && !browser_server_elsewhere(cwd, home) do continue
		if inside ? n >= len(out) : other_n >= len(other) do continue
		if !browser_port_serves_html(listen[i].port) do continue
		s := inside ? &out[n] : &other[other_n]
		s^ = {}
		s.url_len = len(fmt.bprintf(s.url[:], "http://localhost:%d", listen[i].port))
		s.detail_len = copy(s.detail[:], listen[i].cmd)
		s.folder_len = copy(s.folder[:], browser_truncate_utf8(path_base(cwd), len(s.folder) - 3))
		s.kind = .Running
		s.port = listen[i].port
		s.pid = i32(listen[i].pid)
		if inside do n += 1
		else do other_n += 1
	}
	by_port :: proc(a, b: Browser_Suggestion) -> bool {return a.port < b.port}
	slice.sort_by(out[:n], by_port)
	slice.sort_by(other[:other_n], by_port)
	return
}

browser_suggest_bg :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	c := &g_bsug
	c.job_running_n, c.job_other_n = browser_scan_running(string(c.job_project[:c.job_project_n]), c.job_running[:], c.job_wide ? c.job_other[:] : nil)
	if c.job_load {
		c.job_recent_n = 0
		data, err := os.read_entire_file_from_path(browser_recent_path(), context.temp_allocator)
		if err == nil {
			s := string(data)
			for line in strings.split_lines_iterator(&s) {
				l := strings.trim_space(line)
				if len(l) == 0 || len(l) > 255 || c.job_recent_n >= BROWSER_RECENT_MAX do continue
				copy(c.job_recent[c.job_recent_n][:], l)
				c.job_recent_len[c.job_recent_n] = len(l)
				c.job_recent_n += 1
			}
		}
	}
}

browser_suggest_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	browser_suggest_apply()
	when ODIN_OS == .Darwin {
		diri_os_request_render()
	}
}

browser_suggest_apply :: proc() {
	c := &g_bsug
	c.running = c.job_running
	c.running_n = c.job_running_n
	c.project = c.job_project
	c.project_len = c.job_project_n
	if c.job_load && !c.recent_loaded {
		// Pages opened before the file loaded stay first.
		for i in 0 ..< c.job_recent_n {
			if c.recent_n >= BROWSER_RECENT_MAX do break
			r := string(c.job_recent[i][:c.job_recent_len[i]])
			dup := false
			for k in 0 ..< c.recent_n do if string(c.recent[k][:c.recent_len[k]]) == r do dup = true
			if dup do continue
			c.recent[c.recent_n] = c.job_recent[i]
			c.recent_len[c.recent_n] = c.job_recent_len[i]
			c.recent_n += 1
		}
		c.recent_loaded = true
	}
	c.scanned_at_ms = time.to_unix_nanoseconds(time.now()) / 1_000_000
	if c.job_wide {
		c.other = c.job_other
		c.other_n = c.job_other_n
		c.other_at_ms = c.scanned_at_ms
	}
	c.in_flight = false
}

@(private = "file")
browser_suggest_prepare :: proc(project: string, wide := false) {
	c := &g_bsug
	c.job_wide = wide
	pn := min(len(project), len(c.job_project))
	copy(c.job_project[:pn], project[:pn])
	c.job_project_n = pn
	c.job_load = !c.recent_loaded
	c.in_flight = true
}

// Rescans when the new-tab page shows a different project or the last scan is a few seconds old.
browser_suggest_refresh :: proc(project: string, wide := false) {
	c := &g_bsug
	if c.in_flight do return
	now_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
	same := string(c.project[:c.project_len]) == project
	if same && c.scanned_at_ms > 0 && now_ms - c.scanned_at_ms < 4000 && (!wide || now_ms - c.other_at_ms < 4000) do return
	browser_suggest_prepare(project, wide)
	when ODIN_OS == .Darwin {
		diri_os_dispatch_async_bg(browser_suggest_bg, browser_suggest_done, nil)
	}
}

// Synchronous scan for headless renders and tests.
browser_suggest_scan_now :: proc(project: string, wide := false) {
	browser_suggest_prepare(project, wide)
	browser_suggest_bg(nil)
	browser_suggest_apply()
}

// Fills bt.sug from the cache: running servers first, then recent pages, filtered by what is
// typed in the address bar.
browser_tab_collect_suggestions :: proc(bt: ^Browser_Tab_State, query: string) {
	c := &g_bsug
	bt.sug_count = 0
	q := strings.trim_space(query)
	add :: proc(bt: ^Browser_Tab_State, url, detail: string, kind: Browser_Sug_Kind, pid: i32, q: string) {
		if bt.sug_count >= BROWSER_SUG_MAX || len(url) == 0 do return
		if len(q) > 0 && !contains_ci(url, q) do return
		for i in 0 ..< bt.sug_count {
			if browser_sug_url(&bt.sug[i]) == url do return
		}
		s := &bt.sug[bt.sug_count]
		s^ = {}
		un := min(len(url), len(s.url))
		copy(s.url[:un], url[:un])
		s.url_len = un
		dn := min(len(detail), len(s.detail))
		copy(s.detail[:dn], detail[:dn])
		s.detail_len = dn
		s.kind = kind
		s.pid = pid
		bt.sug_count += 1
	}
	for i in 0 ..< c.running_n do add(bt, browser_sug_url(&c.running[i]), browser_sug_detail(&c.running[i]), .Running, c.running[i].pid, q)
	for i in 0 ..< c.recent_n do add(bt, string(c.recent[i][:c.recent_len[i]]), "", .Recent, 0, q)
	if bt.sug_sel >= bt.sug_count do bt.sug_sel = bt.sug_count - 1
}

// ── Errors ───────────────────────────────────────────────────────────────────

browser_host_is_local :: proc(host: string) -> bool {
	h := strings.to_lower(host, context.temp_allocator)
	return strings.has_prefix(h, "localhost") || strings.has_prefix(h, "127.0.0.1") || strings.has_prefix(h, "[::1]") || strings.has_prefix(h, "0.0.0.0")
}

// Turns the bridge's "<code>\t<WebKit text>" into one plain sentence plus an optional detail line.
browser_error_message :: proc(err, url: string, buf: []u8) -> (title, detail: string) {
	code, desc := "", err
	if tab := strings.index_byte(err, '\t'); tab >= 0 {
		code, desc = err[:tab], err[tab + 1:]
	}
	hbuf: [256]u8
	host := browser_url_host_label(url, hbuf[:])
	if len(host) == 0 do host = "this page"
	switch code {
	case "-1004":
		if browser_host_is_local(host) do return fmt.bprintf(buf, "Nothing is running on %s", host), "Start the server, then try again."
		return fmt.bprintf(buf, "Can't connect to %s", host), ""
	case "-1003":
		return fmt.bprintf(buf, "Can't find %s", host), ""
	case "-1009", "-1018", "-1020":
		return fmt.bprintf(buf, "You're offline"), ""
	case "-1001":
		return fmt.bprintf(buf, "%s took too long to respond", host), ""
	case "-1005":
		return fmt.bprintf(buf, "%s closed the connection", host), ""
	case "-1200", "-1201", "-1202", "-1203", "-1204", "-1205", "-1206":
		return fmt.bprintf(buf, "Can't make a secure connection to %s", host), ""
	case "-1100":
		return fmt.bprintf(buf, "This file doesn't exist"), ""
	case "crashed":
		return fmt.bprintf(buf, "This page stopped working"), ""
	case "invalid":
		return fmt.bprintf(buf, "That address isn't valid"), ""
	}
	return fmt.bprintf(buf, "Can't open %s", host), strings.trim_space(desc)
}

// ── Page drawing + hit testing ───────────────────────────────────────────────

draw_browser_page_state :: proc(dl: ^Draw_List, bt: ^Browser_Tab_State, r: Rect, th: ^Theme, sm: Size_Metrics, mx, my: f32, blocked: bool) {
	bt.retry_r = {}
	for i in 0 ..< BROWSER_SUG_MAX {
		bt.sug_rects[i] = {}
		bt.sug_stop_rects[i] = {}
	}

	if bt.url_len == 0 {
		bt_proj := browser_tab_project(bt)
		browser_suggest_refresh(bt_proj)
		browser_tab_collect_suggestions(bt, bt.editing_url ? field_str(&bt.url_field) : "")
		if bt.sug_count == 0 do return
		col_w := min(520.0, max(200.0, r.w - 48.0))
		x := r.x + max(24.0, (r.w - col_w) * 0.5)
		y := r.y + 28.0
		row_h: f32 = 30.0
		last_kind := Browser_Sug_Kind(255)
		for i in 0 ..< bt.sug_count {
			s := &bt.sug[i]
			if s.kind != last_kind {
				if i > 0 do y += 10.0
				hdr := s.kind == .Running ? "Running in this project" : "Recent"
				draw_text_centered_y(dl, hdr, x + 8.0, Rect{x, y, col_w, 22.0}, sm.cap_pt - 0.5, th.text_muted, .Regular)
				y += 24.0
				last_kind = s.kind
			}
			rr := Rect{x, y, col_w, row_h}
			bt.sug_rects[i] = rr
			hov := !blocked && rect_contains(rr, mx, my)
			sel := i == bt.sug_sel
			if sel {
				if !skin_draw_selection_row(dl, rr, 7.0, th) do draw_rect(dl, rr, th.active_fill, 7.0)
			} else if hov {
				if !skin_draw_hover_row(dl, rr, 7.0, th) do draw_rect(dl, rr, th.hover_fill, 7.0)
			}
			icon_col := skin_selection_fg(th, sel, th.text_muted)
			text_col := skin_selection_fg(th, sel, th.text)
			det_col := skin_selection_fg(th, sel, th.text_muted)
			draw_browser_icon(dl, rr.x + 16.0, rr.y + rr.h * 0.5, icon_col, 12.5)
			det := browser_sug_detail(s)
			can_stop := s.kind == .Running && s.pid > 1
			show_stop := can_stop && hov
			stop_w: f32 = 0.0
			if show_stop {
				lbl := "Stop"
				sw := measure_text(lbl, sm.micro_pt, .Regular) + 26.0
				sr := Rect{rr.x + rr.w - sw - 6.0, rr.y + (rr.h - 22.0) * 0.5, sw, 22.0}
				bt.sug_stop_rects[i] = sr
				shov := rect_contains(sr, mx, my)
				sfill := shov ? th.active_fill : surface_color(th, 2)
				sbdr := shov ? th.border_strong : th.border
				skin_btn := skin_draw_button(dl, sr, sr.h * 0.5, th, .Secondary, shov, false, -1.0)
				if !skin_btn {
					draw_rect(dl, sr, sfill, 6.0, sbdr, 1.0)
				}
				scol := skin_btn ? th.text : (shov ? th.text : th.text_secondary)
				draw_ui_icon(dl, .Stop_Square, sr.x + 11.0, sr.y + sr.h * 0.5, 10.5, scol)
				draw_text_centered_y(dl, lbl, sr.x + 20.0, sr, sm.micro_pt, scol, .Regular)
				tip(sr, "Stop server", "", 420 + i, blocked)
				stop_w = sw + 14.0
			}
			det_w := (!show_stop && len(det) > 0) ? measure_text(det, sm.cap_pt, .Regular) + 12.0 : 0.0
			draw_text_ellipsized(dl, browser_url_display_compact(browser_sug_url(s)), rr.x + 32.0, rr, max(40.0, rr.w - 44.0 - det_w - stop_w), sm.body_pt, text_col, .Regular)
			if !show_stop && len(det) > 0 do draw_text_right(dl, det, rr, 10.0, sm.cap_pt, det_col, .Regular)
			y += row_h
		}
		return
	}

	if bt.error_len > 0 && !bt.is_loading {
		tbuf: [320]u8
		title, detail := browser_error_message(browser_tab_error(bt), browser_tab_url(bt), tbuf[:])
		col_w := min(420.0, max(180.0, r.w - 48.0))
		x := r.x + (r.w - col_w) * 0.5
		title_pt := sm.body_pt + 2.0
		_, th_h := measure_text_wrapped(title, col_w, title_pt, title_pt + 7.0, .Medium)
		det_h: f32 = 0
		if len(detail) > 0 do _, det_h = measure_text_wrapped(detail, col_w, sm.cap_pt + 0.5, 18.0, .Regular)
		btn_h: f32 = 28.0
		total := th_h + (det_h > 0 ? det_h + 6.0 : 0) + 18.0 + btn_h
		y := r.y + max(24.0, (r.h - total) * 0.4)
		_ = draw_text_wrapped(dl, title, x, y, col_w, title_pt, title_pt + 7.0, th.text, .Medium)
		y += th_h
		if det_h > 0 {
			y += 6.0
			_ = draw_text_wrapped(dl, detail, x, y, col_w, sm.cap_pt + 0.5, 18.0, th.text_secondary, .Regular)
			y += det_h
		}
		y += 18.0
		lbl := "Try again"
		bw := measure_text(lbl, sm.cap_pt + 0.5, .Regular) + 28.0
		br := Rect{x, y, bw, btn_h}
		bt.retry_r = br
		draw_ff_button(dl, br, lbl, .Outline, th, .Compact, !blocked && rect_contains(br, mx, my), false, false)
	}
}

browser_page_hit_test :: proc(g: Browser_Toolbar_Geom, bt: ^Browser_Tab_State, mx, my: f32) -> Browser_Toolbar_Action {
	if bt == nil || !rect_contains(g.webview_r, mx, my) do return .None
	if bt.retry_r.w > 0 && rect_contains(bt.retry_r, mx, my) do return .Reload
	if bt.url_len == 0 {
		for i in 0 ..< bt.sug_count {
			if bt.sug_stop_rects[i].w > 0 && rect_contains(bt.sug_stop_rects[i], mx, my) {
				bt.sug_sel = i
				return .Stop_Server
			}
			if bt.sug_rects[i].w > 0 && rect_contains(bt.sug_rects[i], mx, my) {
				bt.sug_sel = i
				return .Open_Suggestion
			}
		}
	}
	return .None
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_browser_new_tab_opens_empty :: proc(t: ^testing.T) {
	bt: Browser_Tab_State
	browser_tab_init(&bt, "")
	testing.expect_value(t, browser_tab_url(&bt), "")
	testing.expect(t, bt.editing_url, "new tab focuses the address bar")
	testing.expect_value(t, field_str(&bt.url_field), "")
	testing.expect(t, !browser_tab_shows_page(&bt), "no web view on the new-tab page")
	buf: [64]u8
	testing.expect_value(t, browser_tab_display_title(&bt, buf[:]), "New tab")

	// Toolbar: reload and open-external do nothing without a page.
	g := compute_browser_toolbar_geom(Rect{0, 0, 900, 600})
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt, g.reload_r.x + 5, g.reload_r.y + 5), Browser_Toolbar_Action.None)
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt, g.ext_r.x + 5, g.ext_r.y + 5), Browser_Toolbar_Action.None)

	// An explicit URL still opens directly.
	bt2: Browser_Tab_State
	browser_tab_init(&bt2, "5173")
	testing.expect_value(t, browser_tab_url(&bt2), "http://localhost:5173")
	testing.expect(t, !bt2.editing_url)
	testing.expect(t, browser_tab_shows_page(&bt2))
	e := "-1004\tCould not connect to the server."
	copy(bt2.error_buf[:], e)
	bt2.error_len = len(e)
	testing.expect(t, !browser_tab_shows_page(&bt2), "a failed load shows the error page, not the web view")
}

@(test)
test_browser_error_messages :: proc(t: ^testing.T) {
	buf: [256]u8
	ti, de := browser_error_message("-1004\tCould not connect to the server.", "http://localhost:5173/app", buf[:])
	testing.expect_value(t, ti, "Nothing is running on localhost:5173")
	testing.expect_value(t, de, "Start the server, then try again.")
	ti, de = browser_error_message("-1004\tCould not connect to the server.", "https://example.com", buf[:])
	testing.expect_value(t, ti, "Can't connect to example.com")
	ti, _ = browser_error_message("-1009\tThe Internet connection appears to be offline.", "https://example.com", buf[:])
	testing.expect_value(t, ti, "You're offline")
	ti, _ = browser_error_message("-1003\tA server with the specified hostname could not be found.", "https://nope.invalid", buf[:])
	testing.expect_value(t, ti, "Can't find nope.invalid")
	ti, _ = browser_error_message("crashed\t", "https://example.com", buf[:])
	testing.expect_value(t, ti, "This page stopped working")
	ti, de = browser_error_message("0\tFrame load interrupted", "https://example.com/x", buf[:])
	testing.expect_value(t, ti, "Can't open example.com")
	testing.expect_value(t, de, "Frame load interrupted")
}

@(test)
test_browser_lsof_parsing_and_project_filter :: proc(t: ^testing.T) {
	listen_out := "p501\ncControlCe\nf10\nn*:5000\nf11\nn*:7000\np900\ncnode\nf20\nn127.0.0.1:5173\nf21\nn[::1]:5173\np901\ncpostgres\nf5\nn192.168.1.4:5432\np902\ncbun\nf7\nn*:3000\n"
	ls: [8]Browser_Listen
	n := browser_parse_lsof_listen(listen_out, ls[:])
	testing.expect_value(t, n, 4) // 5000, 7000, 5173 (deduped), 3000; LAN-only postgres dropped
	testing.expect_value(t, ls[2].port, 5173)
	testing.expect_value(t, ls[2].cmd, "node")

	cwd_out := "p501\nfcwd\nn/\np900\nfcwd\nn/Users/me/app/web\np902\nfcwd\nn/Users/me/app-other\n"
	pids: [8]int
	cwds: [8]string
	cn := browser_parse_lsof_cwd(cwd_out, pids[:], cwds[:])
	testing.expect_value(t, cn, 3)
	testing.expect(t, browser_path_inside(cwds[1], "/Users/me/app"), "subdirectory of the project counts")
	testing.expect(t, !browser_path_inside(cwds[2], "/Users/me/app"), "sibling with a shared prefix does not")
	testing.expect(t, !browser_path_inside(cwds[0], "/Users/me/app"), "system services (AirPlay on 5000) are not project servers")
}

@(test)
test_browser_suggestions_filter_and_dedupe :: proc(t: ^testing.T) {
	saved := g_bsug
	defer g_bsug = saved
	g_bsug = {}
	r := &g_bsug.running[0]
	u := "http://localhost:5173"
	copy(r.url[:], u)
	r.url_len = len(u)
	copy(r.detail[:], "node")
	r.detail_len = 4
	g_bsug.running_n = 1
	browser_recent_add("http://localhost:5173")
	browser_recent_add("https://docs.example.com/guide")
	browser_recent_add("https://www.google.com/search?q=x")
	testing.expect_value(t, g_bsug.recent_n, 2)

	bt: Browser_Tab_State
	browser_tab_init(&bt, "")
	browser_tab_collect_suggestions(&bt, "")
	testing.expect_value(t, bt.sug_count, 2) // running server listed once, not again under recent
	testing.expect_value(t, browser_sug_url(&bt.sug[0]), "http://localhost:5173")
	testing.expect_value(t, bt.sug[0].kind, Browser_Sug_Kind.Running)
	testing.expect_value(t, bt.sug[1].kind, Browser_Sug_Kind.Recent)

	browser_tab_collect_suggestions(&bt, "docs")
	testing.expect_value(t, bt.sug_count, 1)

	// Arrow keys pick a suggestion; Enter opens it.
	browser_tab_collect_suggestions(&bt, "")
	act, _ := browser_toolbar_handle_event(&bt, Event{kind = .Key_Down, key = .Down})
	testing.expect_value(t, act, Browser_Toolbar_Action.None)
	testing.expect_value(t, bt.sug_sel, 0)
	act, _ = browser_toolbar_handle_event(&bt, Event{kind = .Key_Down, key = .Enter})
	testing.expect_value(t, act, Browser_Toolbar_Action.Open_Suggestion)
}
