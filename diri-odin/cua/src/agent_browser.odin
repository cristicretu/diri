package cua

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

when ODIN_OS == .Darwin {
	@(default_calling_convention = "c")
	foreign {
		cua_hal_spawn_detached :: proc(argv: [^]cstring) -> i32 ---
		cua_hal_wait_pid_ms    :: proc(pid: i32, timeout_ms: i32) ---
	}
}

// ═════════════════════════════════════════════════════════════════════════════
// AGENT BROWSER BRIDGE
//
// Web tasks run in a separate headless Chromium with its own profile, driven
// over CDP with one persistent websocket per tab:
//   - never the user's browser or profile (unless DIRI_CUA_CDP_PORT is set on
//     purpose to attach to a browser started with remote debugging);
//   - headless, so no window, no Dock icon, no focus change;
//   - observation is a compact text snapshot of the page (text + @eN refs
//     stamped on the DOM as data-diri-ref, stable for the document's life),
//     not a screenshot and not the macOS AX tree of the browser chrome.
// One browser is shared by every diri-cua process through the profile's
// DevToolsActivePort file. The last process to exit with no pages left
// closes it.
// ═════════════════════════════════════════════════════════════════════════════

AB_SOCKET_TIMEOUT_MS :: 8000
AB_DEFAULT_MAX_CHARS :: 6000
AB_DEFAULT_VIEWPORT_W :: 1440
AB_DEFAULT_VIEWPORT_H :: 900

Ab_XFrame :: struct {
	idx:        int,
	frame_id:   string,
	context_id: int,
	origin:     string,
	ws_url:     string,   // non-empty for Chrome Site-Isolation OOPIF targets (/json/list type="iframe")
	conn:       Cdp_Conn, // persistent CDP connection to the OOPIF target
}

Ab_Tab :: struct {
	surface_id:     string,
	target_id:      string,
	ws_url:         string,
	conn:           Cdp_Conn,
	last_snap:      string, // previous snapshot lines, for diffs
	last_url:       string,
	profile_info:   string, // e.g. "Research (Profile 1, Helium)" for extension tabs
	shot:           Shot_Size, // the last screenshot, for clicks given in its pixels
	xframes:        [dynamic]Ab_XFrame,
	seen_log_count: int,    // count of window.__diriPend.logs already surfaced as signals
	opened:         bool,   // opened by this process; closed at exit
	ext:            bool,   // a tab of the person's browser, through the extension (ext_bridge.odin)
}

Agent_Browser :: struct {
	port:         int,
	browser_ws:   string,   // cached browser-level CDP ws url (avoids /json/version every open)
	browser_conn: Cdp_Conn, // persistent browser-level CDP WebSocket
	clean_ua:     string,   // cached Chrome UA with "HeadlessChrome" stripped for stealth
	attached:     bool,     // using DIRI_CUA_CDP_PORT: someone else's browser, never close it
	process:      os.Process,
	spawned_pid:  i32,      // macOS posix_spawn child PID (fork-free, AppKit thread-safe)
	launched:     bool,
	tabs:         [dynamic]Ab_Tab,
}

g_ab: Agent_Browser
g_ab_step_frame_cb: proc(surface_id: string)

// ── Discovery and launch ─────────────────────────────────────────────────────

ab_profile_dir :: proc(allocator := context.temp_allocator) -> string {
	if p := os.get_env("DIRI_CUA_BROWSER_PROFILE", context.temp_allocator); len(p) > 0 {
		return strings.clone(p, allocator)
	}
	when ODIN_OS == .Darwin {
		home := cua_home_dir()
		return fmt.aprintf("%s/Library/Application Support/Diri Odin/agent-browser", home, allocator = allocator)
	} else when ODIN_OS == .Windows {
		return fmt.aprintf("%s/Diri Odin/agent-browser", cua_local_appdata_dir(), allocator = allocator)
	} else {
		home := cua_home_dir()
		return fmt.aprintf("%s/.local/share/diri-odin/agent-browser", home, allocator = allocator)
	}
}

when ODIN_OS == .Darwin {
	AB_BROWSER_CANDIDATES :: [?]string{
		"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
		"/Applications/Chromium.app/Contents/MacOS/Chromium",
		"/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
		"/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
		"/Applications/Helium.app/Contents/MacOS/Helium",
		"/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
	}
} else {
	AB_BROWSER_CANDIDATES :: [?]string{
		"/usr/bin/chromium",
		"/usr/bin/chromium-browser",
		"/usr/bin/google-chrome",
		"/usr/bin/google-chrome-stable",
		"/usr/bin/brave-browser",
		"/usr/bin/microsoft-edge",
	}
}

ab_find_browser :: proc() -> string {
	if p := os.get_env("DIRI_CUA_BROWSER", context.temp_allocator); len(p) > 0 && os.exists(p) {
		return p
	}
	when ODIN_OS == .Linux || ODIN_OS == .Windows {
		buf: [1024]u8
		if n := cua_hal_default_browser_path(&buf[0], i32(len(buf))); n > 0 {
			p := strings.clone(string(buf[:n]), context.temp_allocator)
			if os.exists(p) do return p
		}
		when ODIN_OS == .Windows do return ""
	}
	for c in AB_BROWSER_CANDIDATES {
		if os.exists(c) do return c
	}
	when ODIN_OS == .Darwin {
		home := cua_home_dir()
		for c in AB_BROWSER_CANDIDATES {
			p := fmt.tprintf("%s%s", home, c)
			if os.exists(p) do return p
		}
	}
	return ""
}

// Headless, separate profile, random debugging port published in DevToolsActivePort.
ab_launch_args :: proc(bin, profile: string, allocator := context.temp_allocator) -> []string {
	args := make([dynamic]string, 0, 20, allocator)
	append(&args,
		bin,
		"--headless=new",
		"--remote-debugging-port=0",
		"--remote-allow-origins=*",
		fmt.aprintf("--user-data-dir=%s", profile, allocator = allocator),
		"--no-first-run",
		"--no-default-browser-check",
		"--use-mock-keychain",
		"--password-store=basic",
		"--disable-extensions",
		"--disable-sync",
		"--disable-background-networking",
		"--disable-component-update",
		"--mute-audio",
		// Agent tabs are never focused; without these Chrome throttles their
		// timers to 1 Hz and settling a page takes seconds.
		"--disable-background-timer-throttling",
		"--disable-renderer-backgrounding",
		"--disable-backgrounding-occluded-windows",
		// Anti-bot hygiene + 1440x900 CUA training-aligned viewport.
		"--disable-blink-features=AutomationControlled",
		"--window-size=1440,900",
	)
	when ODIN_OS == .Linux {
		append(&args,
			"--disable-dev-shm-usage",
			"--disable-gpu",
			"--disable-software-rasterizer",
			"--no-service-autorun",
			"--disable-features=Translate,MediaRouter,Vulkan",
		)
		if cua_is_root() || os.get_env("DIRI_CUA_NO_SANDBOX", context.temp_allocator) == "1" {
			append(&args, "--no-sandbox", "--disable-setuid-sandbox")
		}
	} else when ODIN_OS == .Windows {
		append(&args, "--disable-gpu")
	}
	append(&args, "about:blank")
	return args[:]
}

ab_parse_devtools_port :: proc(text: string) -> int {
	line := text
	if nl := strings.index_byte(line, '\n'); nl >= 0 do line = line[:nl]
	v, ok := strconv.parse_int(strings.trim_space(line))
	if !ok || v <= 0 || v > 65535 do return 0
	return v
}

ab_read_port_file_ex :: proc(profile: string, allocator := context.temp_allocator) -> (port: int, ws_path: string) {
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/DevToolsActivePort", profile), context.temp_allocator)
	if err != nil do return 0, ""
	text := string(data)
	port = ab_parse_devtools_port(text)
	if port <= 0 do return 0, ""
	if nl := strings.index_byte(text, '\n'); nl >= 0 {
		rest := text[nl + 1:]
		if nl2 := strings.index_byte(rest, '\n'); nl2 >= 0 do rest = rest[:nl2]
		line2 := strings.trim_space(rest)
		if strings.has_prefix(line2, "/devtools/") {
			ws_path = strings.clone(line2, allocator)
		}
	}
	return port, ws_path
}

ab_read_port_file :: proc(profile: string) -> int {
	p, _ := ab_read_port_file_ex(profile)
	return p
}

@(private = "file")
ab_connect_browser_ws :: proc(ws: string) -> bool {
	if len(ws) == 0 do return false
	if g_ab.browser_conn.open && g_ab.browser_ws == ws do return true
	if g_ab.browser_conn.open || g_ab.browser_conn.rx_buf != nil {
		cdp_close(&g_ab.browser_conn)
	}
	conn, ok := cdp_connect(ws, 1200)
	if !ok do return false
	g_ab.browser_conn = conn
	if g_ab.browser_ws != ws {
		delete(g_ab.browser_ws)
		g_ab.browser_ws = strings.clone(ws)
	}
	return true
}

@(private = "file")
ab_browser_conn_ensure :: proc(port: int) -> bool {
	if g_ab.browser_conn.open do return true
	if len(g_ab.browser_ws) > 0 && ab_connect_browser_ws(g_ab.browser_ws) do return true
	if port > 0 && ab_alive(port) && len(g_ab.browser_ws) > 0 {
		return ab_connect_browser_ws(g_ab.browser_ws)
	}
	return false
}

ab_alive :: proc(port: int) -> bool {
	if port <= 0 do return false
	body, _, ok := cdp_http_request("127.0.0.1", port, "GET", "/json/version", "", "", 400, context.temp_allocator)
	if !ok do return false
	if len(body) > 0 {
		if val, perr := json.parse(transmute([]u8)body, allocator = context.temp_allocator); perr == .None {
			if obj, is_obj := val.(json.Object); is_obj {
				if ws := cdp_json_str(obj, "webSocketDebuggerUrl"); len(ws) > 0 && ws != g_ab.browser_ws {
					delete(g_ab.browser_ws)
					g_ab.browser_ws = strings.clone(ws)
				}
			}
		}
	}
	return true
}

// Finds a running agent browser without launching one.
ab_find_running :: proc() -> int {
	if g_ab.port > 0 && g_ab.browser_conn.open do return g_ab.port
	if g_ab.port > 0 && ab_alive(g_ab.port) do return g_ab.port
	if p := os.get_env("DIRI_CUA_CDP_PORT", context.temp_allocator); len(p) > 0 {
		port := cdp_resolve_port()
		if ab_alive(port) {
			g_ab.port = port
			g_ab.attached = true
			return port
		}
		return 0
	}
	port, ws_path := ab_read_port_file_ex(ab_profile_dir())
	if port > 0 && len(ws_path) > 0 {
		ws := fmt.tprintf("ws://127.0.0.1:%d%s", port, ws_path)
		if ab_connect_browser_ws(ws) {
			g_ab.port = port
			return port
		}
	}
	if ab_alive(port) {
		g_ab.port = port
		return port
	}
	return 0
}

// Returns the CDP port of the agent browser, launching it if needed.
// Serialized across parallel diri-cua processes via OS-kernel flock so 10 cold-starting
// agents launch exactly one shared headless Chromium without SingletonLock races.
ab_ensure :: proc() -> (port: int, err: string) {
	if p := ab_find_running(); p > 0 {
		if !g_ab.attached do coord_browser_register_client(ab_profile_dir())
		return p, ""
	}
	if len(os.get_env("DIRI_CUA_CDP_PORT", context.temp_allocator)) > 0 {
		return 0, fmt.tprintf("no browser answers on DIRI_CUA_CDP_PORT=%d", cdp_resolve_port())
	}

	profile := ab_profile_dir()
	launch_guard := coord_browser_launch_lock(profile)
	defer coord_pid_unlock(launch_guard)

	// Double-check after acquiring launch lock: a peer may have just launched it!
	if p := ab_find_running(); p > 0 {
		coord_browser_register_client(profile)
		return p, ""
	}

	trace_scope(.Launch) // trace.odin
	bin := ab_find_browser()
	if len(bin) == 0 {
		return 0, "no Chromium-family browser found (install Google Chrome or set DIRI_CUA_BROWSER)"
	}
	if merr := os.make_directory_all(profile, {.Read_User, .Write_User, .Execute_User}); merr != nil && !os.exists(profile) {
		return 0, fmt.tprintf("could not create the agent browser profile at %s", profile)
	}
	port_file := fmt.tprintf("%s/DevToolsActivePort", profile)
	_ = os.remove(port_file) // stale from a crashed run; we checked it is not alive

	when ODIN_OS == .Darwin {
		// Use fork-free kernel-atomic posix_spawn on macOS: Odin's os.process_start
		// uses fork() + execve(), which deadlocks intermittently when called from a
		// worker thread while NSApplication/ObjC is initializing on the main thread.
		launch_args := ab_launch_args(bin, profile)
		cargv := make([]cstring, len(launch_args) + 1, context.temp_allocator)
		for arg, idx in launch_args {
			cargv[idx] = strings.clone_to_cstring(arg, context.temp_allocator)
		}
		cargv[len(launch_args)] = nil
		spid := cua_hal_spawn_detached(raw_data(cargv))
		if spid <= 0 do return 0, fmt.tprintf("could not start %s", bin)
		g_ab.spawned_pid = spid
		g_ab.launched = true
	} else {
		devnull, _ := os.open(cua_devnull_path(), {.Read, .Write})
		child_env: []string
		when ODIN_OS == .Linux {
			// Prevent headless Chromium from blocking 25s on systemd/D-Bus portal activation
			// or probing X11/Wayland sockets on headless Linux VPSs & CI runners.
			if cur_env, eerr := os.environ(context.temp_allocator); eerr == nil {
				filtered := make([dynamic]string, 0, len(cur_env) + 1, context.temp_allocator)
				for kv in cur_env {
					if strings.has_prefix(kv, "DBUS_SESSION_BUS_ADDRESS=") ||
					   strings.has_prefix(kv, "DISPLAY=") ||
					   strings.has_prefix(kv, "WAYLAND_DISPLAY=") {
						continue
					}
					append(&filtered, kv)
				}
				append(&filtered, "DBUS_SESSION_BUS_ADDRESS=disabled:")
				child_env = filtered[:]
			}
		}
		proc_h, perr := os.process_start(os.Process_Desc{
			command = ab_launch_args(bin, profile),
			env     = child_env,
			stdin   = devnull,
			stdout  = devnull,
			stderr  = devnull,
		})
		if devnull != nil do os.close(devnull)
		if perr != nil do return 0, fmt.tprintf("could not start %s", bin)
		g_ab.process = proc_h
		g_ab.launched = true
	}

	deadline := time.tick_now()
	for time.duration_milliseconds(time.tick_since(deadline)) < 20_000 {
		if p, ws_path := ab_read_port_file_ex(profile); p > 0 {
			connected := false
			if len(ws_path) > 0 {
				connected = ab_connect_browser_ws(fmt.tprintf("ws://127.0.0.1:%d%s", p, ws_path))
			}
			if connected || ab_alive(p) {
				g_ab.port = p
				coord_browser_register_client(profile)
				return p, ""
			}
		}
		time.sleep(15 * time.Millisecond)
	}
	return 0, "the agent browser did not start within 20 s"
}

// ── Tabs and CDP calls ───────────────────────────────────────────────────────

ab_tab_find :: proc(surface_id: string) -> ^Ab_Tab {
	for &t in g_ab.tabs {
		if t.surface_id == surface_id do return &t
	}
	return nil
}

ab_tab_register :: proc(target_id, ws_url: string, opened: bool) -> ^Ab_Tab {
	tid := target_id
	short := len(tid) > 12 ? tid[:12] : tid
	sid := fmt.tprintf("tab:%s", short)
	if t := ab_tab_find(sid); t != nil do return t
	append(&g_ab.tabs, Ab_Tab{
		surface_id = strings.clone(sid),
		target_id  = strings.clone(target_id),
		ws_url     = strings.clone(ws_url),
		opened     = opened,
	})
	return &g_ab.tabs[len(g_ab.tabs) - 1]
}

// Resolves a `tab:` surface to a tab of the agent browser (or the attached browser).
ab_tab_for_surface :: proc(surface_id: string) -> ^Ab_Tab {
	if t := ab_tab_find(surface_id); t != nil do return t
	port := ab_find_running()
	if port <= 0 do return nil
	for info in cdp_list_tabs(port, context.temp_allocator) {
		if info.id != surface_id do continue
		// ws url ends in /devtools/page/<targetId>
		tid := info.ws_url
		if s := strings.last_index_byte(tid, '/'); s >= 0 do tid = tid[s + 1:]
		return ab_tab_register(tid, info.ws_url, false)
	}
	return nil
}

ab_tab_connect_ex :: proc(t: ^Ab_Tab, enable_page := true) -> bool {
	if t.conn.open do return true
	conn, ok := cdp_connect(t.ws_url, AB_SOCKET_TIMEOUT_MS)
	if !ok do return false
	t.conn = conn
	if enable_page {
		_, _ = cdp_call(&t.conn, "Page.enable", "{}", context.temp_allocator)
	}
	return true
}

ab_tab_connect :: proc(t: ^Ab_Tab) -> bool {
	return ab_tab_connect_ex(t, true)
}

ab_clear_xframes :: proc(t: ^Ab_Tab) {
	if t == nil do return
	for &xf in t.xframes {
		if xf.conn.open || xf.conn.rx_buf != nil do cdp_close(&xf.conn)
		delete(xf.frame_id)
		delete(xf.origin)
		delete(xf.ws_url)
	}
	clear(&t.xframes)
}

ab_tab_drop_conn :: proc(t: ^Ab_Tab) {
	if t.conn.open || t.conn.rx_buf != nil do cdp_close(&t.conn)
	ab_clear_xframes(t)
}

// One CDP call on the tab's persistent socket; reconnects once on a dead socket.
ab_call :: proc(t: ^Ab_Tab, method: string, params := "{}") -> (string, bool) {
	trace_scope_default(.Script) // trace.odin: a call inside a load wait stays load
	for attempt in 0 ..< 2 {
		if !ab_tab_connect(t) do return "", false
		res, ok := cdp_call(&t.conn, method, params, context.temp_allocator)
		if ok do return res, true
		// A JSON-RPC error reply (e.g. execution context destroyed during navigation)
		// leaves `t.conn.open == true`, so do NOT drop/reconnect the live WebSocket!
		if attempt == 0 && !t.conn.open {
			trace_retry()
			ab_tab_drop_conn(t)
			continue
		}
		return "", false
	}
	return "", false
}

// Pipelined CDP batch on the tab's persistent socket; reconnects once on a dead socket.
ab_call_batch :: proc(t: ^Ab_Tab, cmds: []Cdp_Cmd) -> (string, bool) {
	trace_scope_default(.Script)
	for attempt in 0 ..< 2 {
		if !ab_tab_connect(t) do return "", false
		res, ok := cdp_call_batch(&t.conn, cmds, context.temp_allocator)
		if ok do return res, true
		if attempt == 0 && !t.conn.open {
			trace_retry()
			ab_tab_drop_conn(t)
			continue
		}
		return "", false
	}
	return "", false
}

// Runtime.evaluate returning a string value (optionally inside a cross-origin frame's executionContextId).
ab_eval_ctx :: proc(t: ^Ab_Tab, expr: string, context_id := 0, await_promise := false) -> (value: string, ok: bool) {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"expression":`)
	write_json_string(&sb, expr)
	strings.write_string(&sb, `,"returnByValue":true`)
	if context_id > 0 do fmt.sbprintf(&sb, `,"contextId":%d`, context_id)
	if await_promise do strings.write_string(&sb, `,"awaitPromise":true`)
	strings.write_byte(&sb, '}')
	raw, rok := ab_call(t, "Runtime.evaluate", strings.to_string(sb))
	if !rok do return "", false
	return ab_eval_value(raw)
}

// Evaluates JS inside either an in-process cross-origin frame (contextId) or a
// Chrome Site-Isolation OOPIF target (direct CDP WebSocket to the iframe target).
ab_xframe_eval :: proc(t: ^Ab_Tab, xf: ^Ab_XFrame, expr: string) -> (value: string, ok: bool) {
	if xf == nil do return "", false
	if len(xf.ws_url) > 0 {
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, `{"expression":`)
		write_json_string(&sb, expr)
		strings.write_string(&sb, `,"returnByValue":true}`)
		params := strings.to_string(sb)
		for attempt in 0 ..< 2 {
			if !xf.conn.open {
				conn, cok := cdp_connect(xf.ws_url, AB_SOCKET_TIMEOUT_MS)
				if !cok do return "", false
				xf.conn = conn
			}
			raw, rok := cdp_call(&xf.conn, "Runtime.evaluate", params, context.temp_allocator)
			if rok do return ab_eval_value(raw)
			cdp_close(&xf.conn)
			if attempt == 1 do return "", false
		}
		return "", false
	}
	if xf.context_id > 0 {
		return ab_eval_ctx(t, expr, xf.context_id, false)
	}
	return "", false
}

ab_eval :: proc(t: ^Ab_Tab, expr: string, await_promise := false) -> (value: string, ok: bool) {
	return ab_eval_ctx(t, expr, 0, await_promise)
}

ab_eval_value :: proc(raw: string) -> (value: string, ok: bool) {
	val, perr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	if perr != .None do return "", false
	root, _ := val.(json.Object)
	res, _ := root["result"].(json.Object)
	if _, has_exc := res["exceptionDetails"]; has_exc do return "", false
	inner, _ := res["result"].(json.Object)
	switch v in inner["value"] {
	case json.String:  return v, true
	case json.Integer: return fmt.tprintf("%d", v), true
	case json.Float:   return fmt.tprintf("%v", v), true
	case json.Boolean: return v ? "true" : "false", true
	case json.Null, json.Array, json.Object:
	}
	return "", true
}

// Waits until the document is complete and the DOM has been quiet for
// `quiet_ms`, following navigations (a destroyed context means a new document
// is loading; try again on it).
ab_settle :: proc(t: ^Ab_Tab, cap_ms: int, quiet_ms: int) {
	trace_scope(.Load) // trace.odin
	start := time.tick_now()
	min_wait := len(t.xframes) > 0 ? min(quiet_ms, 10) : 0
	for {
		left := cap_ms - int(time.duration_milliseconds(time.tick_since(start)))
		if left <= 0 do return
		// Plain substitution: fmt treats the JS braces as format syntax.
		expr, _ := strings.replace_all(AB_SETTLE_JS, "__CAP__", fmt.tprintf("%d", left), context.temp_allocator)
		expr, _ = strings.replace_all(expr, "__QUIET__", fmt.tprintf("%d", quiet_ms), context.temp_allocator)
		expr, _ = strings.replace_all(expr, "__MINW__", fmt.tprintf("%d", min_wait), context.temp_allocator)
		if v, ok := ab_eval(t, expr, true); ok && v == "settled" do return
		time.sleep(2 * time.Millisecond)
	}
}

// Leaving the page (link, form submit) flips __diriLeaving so settle keeps
// waiting instead of returning on the old document.
AB_SETTLE_JS :: `new Promise((res) => {
  const cap = __CAP__, quiet = __QUIET__, minW = __MINW__, t0 = performance.now();
  if (!window.__diriHooked) {
    window.__diriHooked = true;
    addEventListener('beforeunload', () => { window.__diriLeaving = true; });
    addEventListener('submit', () => { window.__diriLeaving = true; }, true);
    addEventListener('pageshow', () => { window.__diriLeaving = false; });
  }
  const P = window.__diriPend;
  const later = (P && P.st) || setTimeout;
  const hasMo = !!(P && P.__mo);
  let localLast = t0;
  let mo = null;
  if (!hasMo) {
    mo = new MutationObserver((muts) => {
      for (const m of muts) {
        const tg = m.target;
        if (tg && (tg.id === '__diri_cua_cursor' || tg.id === '__diri_som')) continue;
        if (m.addedNodes.length === 1 && m.addedNodes[0].id && (m.addedNodes[0].id === '__diri_cua_cursor' || m.addedNodes[0].id === '__diri_som')) continue;
        localLast = performance.now();
        break;
      }
    });
    mo.observe(document, { subtree: true, childList: true, characterData: true });
  }
  const finish = (tag) => { if (mo) mo.disconnect(); res(tag); };
  let ticks = 0;
  const tick = () => {
    const now = performance.now();
    if (now - t0 >= cap) { finish('timeout'); return; }
    let busy = !!window.__diriLeaving || document.readyState !== 'complete';
    let need = quiet;
    let last = hasMo ? Math.max(P.lastMut || 0, P.loaded || 0) : localLast;
    if (P) {
      // Pending fetches, and short timers for 1.5 s after load, mean the
      // page is still building itself; once idle, 8 ms of quiet is enough.
      const sinceLoad = now - (P.loaded || now);
      busy = busy || P.f > 0 || (P.timers() > 0 && sinceLoad < 1500);
      need = Math.min(quiet, 8);
    }
    // Always yield at least 1 macrotask turn (ticks > 0) so queued postMessage /
    // setTimeout(0) callbacks from a just-finished action run before we settle.
    if (!busy && ticks > 0 && (now - t0 >= minW) && (now - last >= need)) { finish('settled'); return; }
    ticks++;
    later.call(window, tick, 2);
  };
  tick();
})`

// Installed in headless agent tabs before page scripts run so sites do not
// flag standard headless Chromium fingerprints (`navigator.webdriver`, missing
// `window.chrome`, empty `navigator.languages`).
AB_STEALTH_JS :: `(() => {
  try {
    Object.defineProperty(Navigator.prototype, 'webdriver', { get: () => undefined, configurable: true });
  } catch {}
  try {
    if (!window.chrome) Object.defineProperty(window, 'chrome', { value: { runtime: {} }, configurable: true });
    else if (!window.chrome.runtime) window.chrome.runtime = {};
  } catch {}
  try {
    if (!navigator.languages || navigator.languages.length === 0) {
      Object.defineProperty(Navigator.prototype, 'languages', { get: () => ['en-US', 'en'], configurable: true });
    }
  } catch {}
  try {
    if (navigator.permissions && navigator.permissions.query) {
      const origQuery = navigator.permissions.query.bind(navigator.permissions);
      navigator.permissions.query = (p) => (p && p.name === 'notifications' && typeof Notification !== 'undefined')
        ? Promise.resolve({ state: Notification.permission })
        : origQuery(p);
    }
  } catch {}
})()`

// Installed in every document of tabs we open, before page scripts run:
// counts in-flight fetch/XHR, pending short setTimeouts, and DOM mutation
// timestamps so settling knows instantly when a page is idle without sleeping.
AB_PENDING_JS :: `(() => {
  if (window.__diriPend) return;
  const P = window.__diriPend = { f: 0, loaded: 0, lastMut: performance.now(), logs: [] };
  const startMo = () => {
    if (P.__mo || !document.documentElement) return;
    P.__mo = new MutationObserver((muts) => {
      for (const m of muts) {
        const tg = m.target;
        if (tg && (tg.id === '__diri_cua_cursor' || tg.id === '__diri_som')) continue;
        if (m.addedNodes.length === 1 && m.addedNodes[0].id && (m.addedNodes[0].id === '__diri_cua_cursor' || m.addedNodes[0].id === '__diri_som')) continue;
        P.lastMut = performance.now();
        break;
      }
    });
    P.__mo.observe(document.documentElement, { subtree: true, childList: true, characterData: true });
  };
  if (document.documentElement) startMo();
  else addEventListener('DOMContentLoaded', startMo, { once: true });
  const push = (kind, msg) => {
    const s = String(msg || '').replace(/\s+/g, ' ').trim().slice(0, 240);
    if (!s) return;
    P.logs.push({ kind, msg: s, ms: Math.round(performance.now()) });
    if (P.logs.length > 30) P.logs.shift();
  };
  const fmtA = (a) => [...a].map((x) => x instanceof Error ? x.message : (typeof x === 'object' && x ? (() => { try { return JSON.stringify(x).slice(0, 120); } catch { return String(x); } })() : String(x))).join(' ');
  const ce = console.error, cw = console.warn;
  if (typeof ce === 'function') console.error = function (...a) { push('error', fmtA(a)); return ce.apply(this, a); };
  if (typeof cw === 'function') console.warn = function (...a) { push('warn', fmtA(a)); return cw.apply(this, a); };
  addEventListener('error', (ev) => push('error', (ev && ev.message) || 'uncaught error'));
  addEventListener('unhandledrejection', (ev) => { const r = ev && ev.reason; push('error', 'unhandledrejection: ' + (r && r.message ? r.message : String(r || 'unknown'))); });
  const st = window.setTimeout, ct = window.clearTimeout, live = new Set();
  P.st = st;
  P.timers = () => live.size;
  window.setTimeout = function (fn, ms, ...a) {
    const d = +ms || 0;
    if (d > 1000 || typeof fn !== 'function') return st.call(window, fn, ms, ...a);
    const id = st.call(window, function () { live.delete(id); return fn.apply(this, arguments); }, ms, ...a);
    live.add(id);
    return id;
  };
  window.clearTimeout = function (id) { live.delete(id); return ct.call(window, id); };
  const of = window.fetch;
  if (of) window.fetch = function (input, init) {
    P.f++;
    const m = ((init && init.method) || (input && input.method) || 'GET').toUpperCase();
    const u = (typeof input === 'string' ? input : (input && input.url) || '').split('?')[0].slice(0, 120);
    const p = of.apply(this, arguments);
    p.then((r) => { P.f--; if (r && !r.ok) push('net', m + ' ' + u + ' -> ' + r.status); }, (e) => { P.f--; push('net', m + ' ' + u + ' -> ' + ((e && e.message) || 'failed')); });
    return p;
  };
  const oo = XMLHttpRequest.prototype.open;
  const os = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.open = function (m, u) { this.__dm = m; this.__du = String(u || '').split('?')[0].slice(0, 120); return oo.apply(this, arguments); };
  XMLHttpRequest.prototype.send = function () {
    P.f++;
    this.addEventListener('loadend', () => { P.f--; if (this.status >= 400 || this.status === 0) push('net', String(this.__dm || 'GET').toUpperCase() + ' ' + (this.__du || '') + ' -> ' + (this.status || 'failed')); }, { once: true });
    return os.apply(this, arguments);
  };
  addEventListener('load', () => { P.loaded = performance.now(); startMo(); });
})()`

// ── Snapshot ────────────────────────────────────────────────────────────────

// The extension's checkbox helpers, for Diri's own browser. The local globalThis keeps them out
// of the page's window.
AB_CONTROLS_JS :: `const globalThis = {};` + #load("../chrome-ext/controls.js", string) + `const TG = globalThis.__diriTG;`

// Compact page text in reading order. Short blocks (list rows, paragraphs,
// headings) become one line with links inline as [text](@eN); controls get
// their own `@eN role "name"` line. Hidden elements are skipped.
AB_SNAPSHOT_JS :: `(() => {
  const INTER = 'a[href],button,input:not([type=hidden]),select,textarea,summary,[role=button],[role=link],[role=tab],[role=checkbox],[role=radio],[role=menuitem],[role=option],[role=switch],[role=combobox],[role=textbox],[role=searchbox],[role=gridcell],[role=columnheader],[aria-checked],[contenteditable=""],[contenteditable=true]';
`+AB_CONTROLS_JS+`  const FIELD = 'input:not([type=hidden]):not([type=submit]):not([type=button]):not([type=reset]),select,textarea,[contenteditable=""],[contenteditable=true],[role=textbox],[role=searchbox],[role=combobox]';
  const SKIP = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEMPLATE: 1, HEAD: 1, META: 1, LINK: 1, svg: 1, SVG: 1, 'MJX-ASSISTIVE-MML': 1 };
  const out = [];
  let n = window.__diriRefN || 0;
  const clean = (s) => (s || '').replace(/\s+/g, ' ').trim();
  const cut = (s, k) => (s.length > k ? s.slice(0, k - 1) + '…' : s);
  const q = JSON.stringify;
  const shown = (e) => {
    if (e.id === '__diri_cursor' || e.id === '__diri_cua_cursor' || e.id === '__diri_som') return false;
    if (e.checkVisibility) {
      if (e.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true })) return true;
      const cs = getComputedStyle(e);
      return cs.display === 'contents' && cs.visibility !== 'hidden' && cs.opacity !== '0';
    }
    const cs = getComputedStyle(e);
    return cs.display !== 'none' && cs.visibility !== 'hidden';
  };
  const ref = (e) => {
    let id = e.getAttribute('data-diri-ref');
    if (!id) { id = 'e' + (++n); e.setAttribute('data-diri-ref', id); }
    return id;
  };
  const fpMap = (window.__diriRefFp = window.__diriRefFp || Object.create(null));
  const recordFp = (el, id, rl, lb) => {
    if (!el || !id) return;
    try {
      const r = el.getBoundingClientRect ? el.getBoundingClientRect() : null;
      const vw = Math.max(window.innerWidth || 1280, 1);
      const vh = Math.max(window.innerHeight || 900, 1);
      const sx = window.scrollX || 0, sy = window.scrollY || 0;
      fpMap[id] = {
        tag: el.tagName || '',
        role: rl || kind(el),
        label: lb !== undefined ? lb : name(el),
        x: r ? +(r.left / vw).toFixed(4) : 0,
        y: r ? +(r.top / vh).toFixed(4) : 0,
        w: r ? +(r.width / vw).toFixed(4) : 0,
        h: r ? +(r.height / vh).toFixed(4) : 0,
        dx: r ? +((r.left + sx) / vw).toFixed(4) : 0,
        dy: r ? +((r.top + sy) / vh).toFixed(4) : 0,
        sx, sy,
      };
    } catch {}
  };
  const kind = (e) => {
    const r = e.getAttribute('role');
    if (r) return r;
    const t = e.tagName;
    if (t === 'A') return 'link';
    if (t === 'BUTTON' || t === 'SUMMARY') return 'button';
    if (t === 'SELECT') return 'select';
    if (t === 'TEXTAREA') return 'textbox';
    if (t === 'INPUT') {
      const ty = (e.type || 'text').toLowerCase();
      if (ty === 'checkbox' || ty === 'radio') return ty;
      if (/^(submit|button|reset|image)$/.test(ty)) return 'button';
      if (ty === 'search') return 'searchbox';
      return 'textbox';
    }
    if (e.hasAttribute('aria-checked')) return 'checkbox';
    return e.isContentEditable ? 'textbox' : 'el';
  };
  const name = (e) => {
    let s = e.getAttribute('aria-label') || '';
    if (!s && e.labels && e.labels.length) s = e.labels[0].innerText;
    if (!s && e.tagName !== 'INPUT' && e.tagName !== 'TEXTAREA' && e.tagName !== 'SELECT') s = e.innerText || e.textContent;
    if (!s) s = e.getAttribute('placeholder') || e.getAttribute('title') || e.getAttribute('data-tooltip') || e.getAttribute('alt') || '';
    if (!clean(s) && e.matches(TG.ANY)) s = TG.near(e);
    if (!s && /^(INPUT|SELECT|TEXTAREA)$/.test(e.tagName)) s = e.getAttribute('name') || e.id || '';
    if (!s && e.tagName === 'INPUT' && /^(submit|button|reset)$/i.test(e.type)) s = e.value;
    return cut(clean(s), 100);
  };
  // at: what takes the click when the input itself is hidden.
  const control = (e, at) => {
    const targetEl = at || e;
    const rid = ref(targetEl);
    const rk = kind(e);
    const l = name(e);
    recordFp(targetEl, rid, rk, l);
    let s = '@' + rid + ' ' + rk;
    if (l) s += ' ' + q(l);
    if (e.tagName === 'A') {
      const h = e.getAttribute('href') || '';
      if (h && !h.startsWith('javascript:')) s += ' -> ' + cut(h, 80);
    }
    if (e.matches(FIELD)) {
      let v = e.tagName === 'SELECT' ? (e.selectedOptions[0] ? e.selectedOptions[0].text : '') : (e.isContentEditable ? e.innerText : e.value);
      if (v && e.type === 'password') v = '••••';
      if (v) s += ' val=' + q(cut(clean(v), 80));
    }
    if (e.checked || e.getAttribute('aria-checked') === 'true') s += ' checked';
    else if (at || e.getAttribute('aria-checked') === 'false') s += ' unchecked';
    if (e.getAttribute('aria-expanded') === 'true') s += ' expanded';
    if (e.getAttribute('aria-selected') === 'true') s += ' selected';
    const sort = e.getAttribute('aria-sort');
    if (sort && sort !== 'none') s += ' sort=' + sort;
    if (e.required || e.getAttribute('aria-required') === 'true') s += ' required';
    if (e.disabled || e.getAttribute('aria-disabled') === 'true') s += ' disabled';
    if (document.activeElement === e) s += ' focused';
    return s;
  };
  const inline = (e) => {
    let s = '';
    for (const c of e.childNodes) {
      if (c.nodeType === 3) { s += c.data; continue; }
      if (c.nodeType !== 1 || SKIP[c.tagName] || !shown(c)) continue;
      if (c.matches(INTER)) {
        let lbl = name(c) || kind(c);
        const r = c.getAttribute('role');
        if (r === 'gridcell') {
          const val = cut(clean(c.innerText || c.textContent), 60);
          if (val && val !== lbl && !lbl.includes(val)) lbl += ': ' + val;
        }
        const sort = r === 'columnheader' ? c.getAttribute('aria-sort') : '';
        if (sort && sort !== 'none') lbl += ' sort=' + sort;
        const cid = ref(c);
        recordFp(c, cid, kind(c), name(c));
        s += ' [' + lbl + '](@' + cid + ') ';
      }
      else s += ' ' + inline(c) + ' ';
    }
    return s;
  };
  const seen = new WeakSet();
  let hasIframe = false;
  const walk = (e) => {
    if (!e || seen.has(e) || out.length > 6000 || SKIP[e.tagName] || !shown(e)) return;
    seen.add(e);
    if (e.tagName === 'IFRAME') {
      hasIframe = true;
      try { const d = e.contentDocument; if (d && d.body) { walk(d.body); return; } } catch {}
      const r = e.getBoundingClientRect();
      if (r.width >= 32 && r.height >= 24) out.push('@' + ref(e) + ' iframe ' + q(cut(clean(e.getAttribute('title') || e.getAttribute('aria-label') || e.getAttribute('src') || 'embedded frame'), 80)));
      return;
    }
    if (e.tagName === 'CANVAS') {
      const r = e.getBoundingClientRect();
      if (r.width >= 48 && r.height >= 32) out.push('@' + ref(e) + ' canvas ' + q(cut(clean(e.getAttribute('aria-label') || e.getAttribute('title') || (Math.round(r.width) + 'x' + Math.round(r.height))), 60)));
      return;
    }
    if (e.matches(INTER)) {
      out.push(control(e));
      if (e.getAttribute('role') === 'gridcell' && e.querySelector(INTER)) {
        for (const c of e.children) walk(c);
      } else if (e.isContentEditable && e.querySelector('[role=checkbox],input[type=checkbox]')) {
        for (const cb of e.querySelectorAll('[role=checkbox],input[type=checkbox]')) {
          if (!seen.has(cb) && shown(cb)) { seen.add(cb); out.push(control(cb)); }
        }
      }
      return;
    }
    const hidden = TG.box(e);
    if (hidden) {
      seen.add(hidden);
      out.push(control(hidden, e));
      for (const c of e.querySelectorAll(INTER)) if (!seen.has(c) && shown(c)) { seen.add(c); out.push(control(c)); }
      return;
    }
    if (e.getAttribute('role') === 'dialog' || e.getAttribute('aria-modal') === 'true' || (e.tagName === 'DIALOG' && e.open)) {
      const dl = clean(e.getAttribute('aria-label') || '');
      if (dl) out.push('## [dialog] ' + q(cut(dl, 80)));
    }
    const h = /^H([1-6])$/.exec(e.tagName);
    const pre = h ? '#'.repeat(+h[1]) + ' ' : (e.tagName === 'LI' ? '- ' : '');
    if (e.childElementCount === 0 && !e.shadowRoot) {
      const t = clean(e.textContent);
      if (t) {
        const line = pre + cut(t, 400);
        if (line !== out[out.length - 1]) out.push(line);
      }
      return;
    }
    if (e !== document.body && !e.shadowRoot && e.childElementCount <= 12) {
      const isRowTag = !!(h || /^(LI|P|TR|TD|TH|DT|DD|LABEL|FIGCAPTION|BLOCKQUOTE)$/.test(e.tagName));
      const noNestedBlock = isRowTag ? !e.querySelector('ul,ol,table,section,article') : !e.querySelector('h1,h2,h3,h4,h5,h6,p,li,tr,ul,ol,table,div,section,article');
      if (noNestedBlock) {
        const rawTxt = clean(e.textContent);
        if (rawTxt.length > 0 && rawTxt.length <= 240 && !e.querySelector(FIELD + ',iframe,canvas,[aria-checked],[role=checkbox],[role=radio],[role=switch]') && ![...e.querySelectorAll('label')].some(TG.box) && e.querySelectorAll(INTER).length <= 4) {
          const line = cut(clean(inline(e)), 400);
          if (line && line !== out[out.length - 1]) out.push(pre + line);
          return;
        }
      }
    }
    let buf = '';
    const flush = () => { const t = clean(buf); if (t) out.push(cut(t, 400)); buf = ''; };
    for (const c of e.childNodes) {
      if (c.nodeType === 3) buf += c.data;
      else if (c.nodeType === 1) { flush(); walk(c); }
    }
    flush();
    if (e.shadowRoot) for (const c of e.shadowRoot.children) walk(c);
  };
  if (document.body) {
    const dlgs = document.querySelectorAll('[role="dialog"],[aria-modal="true"],dialog[open],[role="listbox"],[role="menu"]');
    for (const dlg of dlgs) {
      if (!seen.has(dlg) && shown(dlg)) {
        const r = dlg.getBoundingClientRect();
        if (r.width >= 80 && r.height >= 28) walk(dlg);
      }
    }
    walk(document.body);
  }
  window.__diriRefN = n;
  if (!hasIframe && document.getElementsByTagName('iframe').length > 0) hasIframe = true;
  if (document.contentType === 'application/pdf' || (out.length === 0 && document.querySelector('embed[type="application/pdf"]'))) out.push('__DIRI_PDF__');
  return document.title + '\n' + location.href + '\t' + (hasIframe ? '1' : '0') + '\n' + out.join('\n');
})()`

Ab_Snapshot :: struct {
	title:       string,
	url:         string,
	lines:       string, // newline-separated body
	has_iframes: bool,
}

@(private = "file")
ab_collect_xframes_from_tree :: proc(node: json.Object, root_origin: string, out: ^[dynamic]Ab_XFrame, next_idx: ^int) {
	if fr, has_f := node["frame"].(json.Object); has_f {
		fid := cdp_json_str(fr, "id")
		orig := cdp_json_str(fr, "securityOrigin")
		if len(fid) > 0 && len(orig) > 0 && orig != "null" && orig != "://" && orig != root_origin {
			idx := next_idx^
			next_idx^ += 1
			append(out, Ab_XFrame{
				idx      = idx,
				frame_id = strings.clone(fid),
				origin   = strings.clone(orig),
			})
		}
	}
	if kids, has_c := node["childFrames"].(json.Array); has_c {
		for k in kids {
			if ko, ok := k.(json.Object); ok {
				ab_collect_xframes_from_tree(ko, root_origin, out, next_idx)
			}
		}
	}
}

ab_url_origin :: proc(url: string) -> string {
	s := strings.trim_space(url)
	scheme_end := strings.index(s, "://")
	if scheme_end < 0 do return s
	rest := s[scheme_end + 3:]
	if slash := strings.index_byte(rest, '/'); slash >= 0 {
		return s[:scheme_end + 3 + slash]
	}
	return s
}

@(private = "file")
ab_append_oopif_targets :: proc(t: ^Ab_Tab, out: ^[dynamic]Ab_XFrame, next_idx: ^int) {
	port := g_ab.port > 0 ? g_ab.port : ab_find_running()
	if port <= 0 || len(t.target_id) == 0 do return

	arr: json.Array
	have_arr := false
	from_cdp := false

	// Prefer Target.getTargets over the already-open persistent browser_conn (0 TCP handshakes!).
	if ab_browser_conn_ensure(port) {
		if raw, rok := cdp_call(&g_ab.browser_conn, "Target.getTargets", "{}", context.temp_allocator); rok && len(raw) > 0 {
			if val, perr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator); perr == .None {
				if root, ok_r := val.(json.Object); ok_r {
					if res, ok_res := root["result"].(json.Object); ok_res {
						if ti, ok_ti := res["targetInfos"].(json.Array); ok_ti {
							arr = ti
							have_arr = true
							from_cdp = true
						}
					}
				}
			}
		}
	}

	// Fallback to HTTP /json/list if browser_conn was unavailable.
	if !have_arr {
		body, _, ok := cdp_http_request("127.0.0.1", port, "GET", "/json/list", "", "", 500, context.temp_allocator)
		if !ok || len(body) == 0 do return
		val, perr := json.parse(transmute([]u8)body, allocator = context.temp_allocator)
		if perr != .None do return
		a, is_arr := val.(json.Array)
		if !is_arr do return
		arr = a
	}

	// Track all ancestor target IDs starting at this tab (supports nested cross-origin OOPIFs).
	ancestors := make([dynamic]string, 0, 8, context.temp_allocator)
	append(&ancestors, t.target_id)
	for pass in 0 ..< 4 {
		added := false
		for item in arr {
			obj, is_obj := item.(json.Object)
			if !is_obj do continue
			if cdp_json_str(obj, "type") != "iframe" do continue
			tid := from_cdp ? cdp_json_str(obj, "targetId") : cdp_json_str(obj, "id")
			pid := cdp_json_str(obj, "parentId")
			if len(pid) == 0 && from_cdp do pid = cdp_json_str(obj, "parentFrameId")
			ws := from_cdp ? fmt.tprintf("ws://127.0.0.1:%d/devtools/page/%s", port, tid) : cdp_json_str(obj, "webSocketDebuggerUrl")
			u := cdp_json_str(obj, "url")
			if len(tid) == 0 || len(pid) == 0 || len(ws) == 0 do continue
			is_descendant := false
			for a in ancestors {
				if a == pid { is_descendant = true; break }
			}
			if !is_descendant do continue
			already := false
			for existing in out^ {
				if existing.frame_id == tid { already = true; break }
			}
			if already do continue
			idx := next_idx^
			next_idx^ += 1
			append(out, Ab_XFrame{
				idx      = idx,
				frame_id = strings.clone(tid),
				origin   = strings.clone(ab_url_origin(u)),
				ws_url   = strings.clone(ws),
			})
			append(&ancestors, tid)
			added = true
		}
		if !added do break
	}
}

@(private = "file")
ab_append_xorigin_frames :: proc(t: ^Ab_Tab, snap: ^Ab_Snapshot) {
	old_xframes := t.xframes
	new_xframes := make([dynamic]Ab_XFrame, 0, max(len(old_xframes), 4))
	next_idx := 1
	if raw, ok := ab_call(t, "Page.getFrameTree", "{}"); ok && len(raw) > 0 {
		if val, perr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator); perr == .None {
			if root, ok_r := val.(json.Object); ok_r {
				if res, ok_res := root["result"].(json.Object); ok_res {
					if ft, ok_ft := res["frameTree"].(json.Object); ok_ft {
						root_origin := ""
						if rf, ok_rf := ft["frame"].(json.Object); ok_rf {
							root_origin = cdp_json_str(rf, "securityOrigin")
						}
						if kids, has_c := ft["childFrames"].(json.Array); has_c {
							for k in kids {
								if ko, ok_k := k.(json.Object); ok_k {
									ab_collect_xframes_from_tree(ko, root_origin, &new_xframes, &next_idx)
								}
							}
						}
					}
				}
			}
		}
	}
	// Also discover Site-Isolation OOPIF targets omitted by Page.getFrameTree.
	ab_append_oopif_targets(t, &new_xframes, &next_idx)

	// Reuse open OOPIF WebSocket connections (and isolated-world context IDs) for unchanged frames!
	for &nf in new_xframes {
		for &of in old_xframes {
			if len(of.frame_id) > 0 && of.frame_id == nf.frame_id && of.ws_url == nf.ws_url {
				nf.conn = of.conn
				if len(nf.ws_url) == 0 && of.context_id > 0 {
					nf.context_id = of.context_id
				}
				of.conn = {}
				break
			}
		}
	}
	for &of in old_xframes {
		if of.conn.open || of.conn.rx_buf != nil do cdp_close(&of.conn)
		delete(of.frame_id)
		delete(of.origin)
		delete(of.ws_url)
	}
	delete(old_xframes)
	t.xframes = new_xframes

	if len(t.xframes) == 0 do return

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, snap.lines)
	for &xf in t.xframes {
		if len(xf.ws_url) == 0 && xf.context_id <= 0 {
			wraw, wok := ab_call(t, "Page.createIsolatedWorld", fmt.tprintf(`{{"frameId":%s,"worldName":"diri_cua"}}`, ab_json_quote(xf.frame_id)))
			if !wok do continue
			if wv, werr := json.parse(transmute([]u8)wraw, allocator = context.temp_allocator); werr == .None {
				if wo, ok_wo := wv.(json.Object); ok_wo {
					if wr, ok_wr := wo["result"].(json.Object); ok_wr {
						xf.context_id = ext_obj_int(wr, "executionContextId")
					}
				}
			}
			if xf.context_id <= 0 do continue
		}
		fraw, fok := ab_xframe_eval(t, &xf, AB_SNAPSHOT_JS)
		if !fok && len(xf.ws_url) == 0 && xf.context_id > 0 {
			// Stale isolated world after frame navigation: recreate once.
			xf.context_id = 0
			wraw, wok := ab_call(t, "Page.createIsolatedWorld", fmt.tprintf(`{{"frameId":%s,"worldName":"diri_cua"}}`, ab_json_quote(xf.frame_id)))
			if wok {
				if wv, werr := json.parse(transmute([]u8)wraw, allocator = context.temp_allocator); werr == .None {
					if wo, ok_wo := wv.(json.Object); ok_wo {
						if wr, ok_wr := wo["result"].(json.Object); ok_wr {
							xf.context_id = ext_obj_int(wr, "executionContextId")
						}
					}
				}
				if xf.context_id > 0 {
					fraw, fok = ab_xframe_eval(t, &xf, AB_SNAPSHOT_JS)
				}
			}
		}
		if !fok || len(fraw) == 0 do continue
		fsnap := ab_split_snapshot(fraw)
		if len(strings.trim_space(fsnap.lines)) == 0 do continue
		pref, _ := strings.replace_all(fsnap.lines, "@e", fmt.tprintf("@f%de", xf.idx), context.temp_allocator)
		if strings.builder_len(sb) > 0 do strings.write_byte(&sb, '\n')
		fmt.sbprintf(&sb, "[frame f%d %s]\n%s", xf.idx, xf.origin, pref)
	}
	snap.lines = strings.to_string(sb)
}

ab_snapshot :: proc(t: ^Ab_Tab) -> (snap: Ab_Snapshot, ok: bool) {
	for attempt in 0 ..< 3 {
		raw, eok := ab_eval(t, AB_SNAPSHOT_JS)
		if eok {
			s := ab_split_snapshot(raw)
			if s.has_iframes {
				ab_append_xorigin_frames(t, &s)
			} else if len(t.xframes) > 0 {
				ab_clear_xframes(t)
			}
			return s, true
		}
		if attempt < 2 {
			trace_retry()
			ab_settle(t, 2000, 50) // navigating: wait for the new document
		}
	}
	return {}, false
}

ab_split_snapshot :: proc(raw: string) -> Ab_Snapshot {
	s: Ab_Snapshot
	rest := raw
	if nl := strings.index_byte(rest, '\n'); nl >= 0 {
		s.title = rest[:nl]
		rest = rest[nl + 1:]
	} else {
		s.title = rest
		return s
	}
	if nl := strings.index_byte(rest, '\n'); nl >= 0 {
		s.url = rest[:nl]
		s.lines = rest[nl + 1:]
	} else {
		s.url = rest
	}
	if strings.has_suffix(s.url, "\t1") {
		s.url = s.url[:len(s.url) - 2]
		s.has_iframes = true
	} else if strings.has_suffix(s.url, "\t0") {
		s.url = s.url[:len(s.url) - 2]
		s.has_iframes = false
	}
	return s
}

// Lines matching any `|`-separated term, case-insensitive. Empty find keeps all.
ab_filter_lines :: proc(lines, find: string, allocator := context.temp_allocator) -> (out: string, matched, total: int) {
	terms := make([dynamic]string, 0, 4, context.temp_allocator)
	for term in strings.split(find, "|", context.temp_allocator) {
		tt := strings.to_lower(strings.trim_space(term), context.temp_allocator)
		if len(tt) > 0 do append(&terms, tt)
	}
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	it := lines
	for line in strings.split_lines_iterator(&it) {
		if len(line) == 0 do continue
		total += 1
		keep := len(terms) == 0
		if !keep {
			low := strings.to_lower(line, context.temp_allocator)
			for tt in terms {
				if strings.contains(low, tt) {
					keep = true
					break
				}
			}
		}
		if keep {
			strings.write_string(&sb, line)
			strings.write_byte(&sb, '\n')
			matched += 1
		}
	}
	return strings.to_string(sb), matched, total
}

ab_maybe_extract_pdf :: proc(snap: ^Ab_Snapshot) {
	if snap == nil do return
	trimmed := strings.trim_space(snap.lines)
	if trimmed != "__DIRI_PDF__" && !(len(trimmed) == 0 && strings.contains(strings.to_lower(snap.url, context.temp_allocator), ".pdf")) {
		return
	}
	if txt := cua_extract_pdf_text(snap.url, 32000, context.temp_allocator); len(txt) > 0 {
		snap.lines = txt
	} else {
		snap.lines = "[PDF viewer — take a screenshot with mode:\"screenshot\" or download the file to inspect]"
	}
}

// Header + (filtered, paginated, capped) lines. This is the only page text the model sees.
ab_format_snapshot :: proc(surface_id: string, snap: Ab_Snapshot, find: string, max_chars: int, allocator := context.allocator, profile_info := "", offset := 0) -> string {
	s := snap
	ab_maybe_extract_pdf(&s)
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	if len(profile_info) > 0 {
		fmt.sbprintf(&sb, "[%s] %s | %s | profile: %s\n", surface_id, len(s.title) > 0 ? s.title : "(untitled)", s.url, profile_info)
	} else {
		fmt.sbprintf(&sb, "[%s] %s | %s\n", surface_id, len(s.title) > 0 ? s.title : "(untitled)", s.url)
	}

	body, matched, total := ab_filter_lines(s.lines, find)
	if len(find) > 0 && matched == 0 {
		fmt.sbprintf(&sb, "no line matches %q (0 of %d lines); showing summary:\n", find, total)
		body, matched, total = ab_filter_lines(s.lines, "")
		if len(body) > 1500 {
			body = utf8_truncate_bytes(body, 1500)
		}
	}
	start_line := max(0, offset)
	if start_line > 0 {
		skipped := 0
		idx := 0
		for idx < len(body) && skipped < start_line {
			if body[idx] == '\n' do skipped += 1
			idx += 1
		}
		if idx >= len(body) {
			fmt.sbprintf(&sb, "(offset %d is past end; %d total lines)\n", start_line, matched)
			return strings.to_string(sb)
		}
		body = body[idx:]
	}
	limit := max_chars > 0 ? max_chars : AB_DEFAULT_MAX_CHARS
	if len(body) > limit {
		cut := limit
		for cut > 0 && body[cut - 1] != '\n' do cut -= 1
		chunk := cut > 0 ? body[:cut] : utf8_truncate_bytes(body, limit)
		shown := strings.count(chunk, "\n")
		strings.write_string(&sb, chunk)
		if start_line > 0 {
			fmt.sbprintf(&sb, "(lines %d-%d of %d; pass offset:%d for next page, or find)\n", start_line + 1, start_line + shown, matched, start_line + shown)
		} else {
			fmt.sbprintf(&sb, "(%d more lines; pass find, or scroll, or offset:%d)\n", matched - shown, shown)
		}
	} else {
		strings.write_string(&sb, body)
		if start_line > 0 {
			fmt.sbprintf(&sb, "(lines %d-%d of %d)\n", start_line + 1, matched, matched)
		}
	}
	if len(find) > 0 && matched < total && matched > 0 {
		fmt.sbprintf(&sb, "(%d of %d lines match %q)\n", matched, total, find)
	}
	return strings.to_string(sb)
}

// Line-multiset diff: `+ line` / `- line`. Refs are stable per document, so a
// changed control shows as one removed and one added line.
ab_diff_lines :: proc(prev, curr: string, allocator := context.allocator) -> (text: string, changes: int) {
	counts := make(map[string]int, 64, context.temp_allocator)
	it := prev
	for line in strings.split_lines_iterator(&it) {
		if len(line) > 0 do counts[line] += 1
	}
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	it2 := curr
	for line in strings.split_lines_iterator(&it2) {
		if len(line) == 0 do continue
		if c := counts[line]; c > 0 {
			counts[line] = c - 1
			continue
		}
		strings.write_string(&sb, "+ ")
		strings.write_string(&sb, line)
		strings.write_byte(&sb, '\n')
		changes += 1
	}
	it3 := prev
	for line in strings.split_lines_iterator(&it3) {
		if len(line) == 0 do continue
		if c := counts[line]; c > 0 {
			counts[line] = c - 1
			strings.write_string(&sb, "- ")
			strings.write_string(&sb, line)
			strings.write_byte(&sb, '\n')
			changes += 1
		}
	}
	return strings.to_string(sb), changes
}

@(private = "file")
ab_remember :: proc(t: ^Ab_Tab, snap: Ab_Snapshot) {
	delete(t.last_snap)
	delete(t.last_url)
	t.last_snap = strings.clone(snap.lines)
	t.last_url = strings.clone(snap.url)
}

// Full snapshot when the document changed (or nothing to compare, or offset > 0); otherwise a diff.
ab_render_after :: proc(t: ^Ab_Tab, snap: Ab_Snapshot, find: string, max_chars: int, force_full: bool, allocator := context.allocator, offset := 0) -> string {
	s := snap
	ab_maybe_extract_pdf(&s)
	defer ab_remember(t, s)
	if force_full || offset > 0 || len(t.last_snap) == 0 || t.last_url != s.url {
		return ab_format_snapshot(t.surface_id, s, find, max_chars, allocator, t.profile_info, offset)
	}
	d, changes := ab_diff_lines(t.last_snap, s.lines, context.temp_allocator)
	if changes == 0 {
		if len(t.profile_info) > 0 {
			return fmt.aprintf("[%s] no changes | %s | profile: %s\n", t.surface_id, s.url, t.profile_info, allocator = allocator)
		}
		return fmt.aprintf("[%s] no changes | %s\n", t.surface_id, s.url, allocator = allocator)
	}
	if len(find) > 0 {
		fd, matched, _ := ab_filter_lines(d, find)
		if matched > 0 do d = fd
	}
	if len(d) > (max_chars > 0 ? max_chars : AB_DEFAULT_MAX_CHARS) {
		// A big rewrite reads better as the page itself.
		return ab_format_snapshot(t.surface_id, s, find, max_chars, allocator, t.profile_info, offset)
	}
	if len(t.profile_info) > 0 {
		return fmt.aprintf("[%s] changed | %s | %s | profile: %s\n%s", t.surface_id, s.title, s.url, t.profile_info, d, allocator = allocator)
	}
	return fmt.aprintf("[%s] changed | %s | %s\n%s", t.surface_id, s.title, s.url, d, allocator = allocator)
}

// ── Tool entry points ────────────────────────────────────────────────────────

@(private = "file")
ab_apply_stealth_and_viewport :: proc(t: ^Ab_Tab, width := AB_DEFAULT_VIEWPORT_W, height := AB_DEFAULT_VIEWPORT_H) {
	if t == nil || g_ab.attached do return
	w := clamp(width > 0 ? width : AB_DEFAULT_VIEWPORT_W, 320, 3840)
	h := clamp(height > 0 ? height : AB_DEFAULT_VIEWPORT_H, 240, 2160)
	_, _ = ab_call(t, "Emulation.setDeviceMetricsOverride", fmt.tprintf(
		`{{"width":%d,"height":%d,"deviceScaleFactor":1,"mobile":false}}`, w, h,
	))
	if len(g_ab.clean_ua) == 0 && g_ab.port > 0 {
		if body, _, ok := cdp_http_request("127.0.0.1", g_ab.port, "GET", "/json/version", "", "", 400, context.temp_allocator); ok && len(body) > 0 {
			if val, perr := json.parse(transmute([]u8)body, allocator = context.temp_allocator); perr == .None {
				if obj, is_obj := val.(json.Object); is_obj {
					ua := cdp_json_str(obj, "User-Agent")
					if len(ua) > 0 {
						cleaned, _ := strings.replace_all(ua, "HeadlessChrome/", "Chrome/", context.temp_allocator)
						g_ab.clean_ua = strings.clone(cleaned)
					}
				}
			}
		}
	}
	if len(g_ab.clean_ua) > 0 {
		_, _ = ab_call(t, "Emulation.setUserAgentOverride", fmt.tprintf(
			`{{"userAgent":%s,"acceptLanguage":"en-US,en;q=0.9"}}`, ab_json_quote(g_ab.clean_ua),
		))
	}
}

ab_set_viewport :: proc(surface_id: string, width, height: int) -> bool {
	t := ab_tab_for_surface(surface_id)
	if t == nil do return false
	w := clamp(width > 0 ? width : AB_DEFAULT_VIEWPORT_W, 320, 3840)
	h := clamp(height > 0 ? height : AB_DEFAULT_VIEWPORT_H, 240, 2160)
	_, ok := ab_call(t, "Emulation.setDeviceMetricsOverride", fmt.tprintf(
		`{{"width":%d,"height":%d,"deviceScaleFactor":1,"mobile":false}}`, w, h,
	))
	return ok
}

// Evaluates arbitrary JS inside a headless/CDP tab (awaiting promises) and returns JSON-encoded value.
ab_eval_js :: proc(surface_id: string, expr: string, await_promise := true, allocator := context.allocator) -> (result_json: string, err: string) {
	t := ab_tab_for_surface(surface_id)
	if t == nil do return "", fmt.aprintf("tab %s is gone; open the page again with cua_open", surface_id, allocator = allocator)
	wrapped := fmt.tprintf(
		`(async () => {{ const __v = await (async () => {{ return (%s); }})(); if (__v === undefined) return 'null'; try {{ return JSON.stringify(__v); }} catch {{ return JSON.stringify(String(__v)); }} }})()`,
		expr,
	)
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"expression":`)
	write_json_string(&sb, wrapped)
	strings.write_string(&sb, `,"returnByValue":true`)
	if await_promise do strings.write_string(&sb, `,"awaitPromise":true`)
	strings.write_byte(&sb, '}')
	raw, rok := ab_call(t, "Runtime.evaluate", strings.to_string(sb))
	if !rok do return "", strings.clone("page evaluation failed", allocator)
	val, perr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	if perr != .None do return "", strings.clone("invalid CDP response", allocator)
	root, _ := val.(json.Object)
	res, _ := root["result"].(json.Object)
	if exc, has_exc := res["exceptionDetails"].(json.Object); has_exc {
		emsg := cdp_json_str(exc, "text")
		if eo, has_eo := exc["exception"].(json.Object); has_eo {
			if desc := cdp_json_str(eo, "description"); len(desc) > 0 do emsg = desc
		}
		if len(emsg) == 0 do emsg = "JavaScript exception"
		return "", strings.clone(emsg, allocator)
	}
	if v, ok := ab_eval_value(raw); ok {
		return strings.clone(len(v) > 0 ? v : "null", allocator), ""
	}
	return strings.clone("null", allocator), ""
}

// Opens `url` in a new tab of the agent browser, waits for it to load and
// settle, and returns its snapshot.
ab_open :: proc(url: string, find: string, max_chars: int, allocator := context.allocator) -> (text: string, surface_id: string, err: string) {
	port, perr := ab_ensure()
	if len(perr) > 0 do return "", "", perr

	// Target.createTarget: own invisible headless browser uses a headless window per tab
	// so Input.dispatchMouseEvent never stalls 5 s waiting on a backgrounded compositor;
	// an attached headed browser always keeps background:true so the user's tab stays put.
	tprev := trace_switch_to(.Browser)
	headless_own := !g_ab.attached
	info, ok := cdp_spawn_background_tab("about:blank", port, context.temp_allocator, g_ab.browser_ws, headless_own, &g_ab.browser_conn)
	if !ok && len(g_ab.browser_ws) > 0 {
		delete(g_ab.browser_ws)
		g_ab.browser_ws = ""
		info, ok = cdp_spawn_background_tab("about:blank", port, context.temp_allocator, "", headless_own, &g_ab.browser_conn)
	}
	trace_leave(tprev)
	if !ok || len(info.ws_url) == 0 do return "", "", "the agent browser refused to open a tab"
	tid := info.ws_url
	if sl := strings.last_index_byte(tid, '/'); sl >= 0 do tid = tid[sl + 1:]
	t := ab_tab_register(tid, info.ws_url, true)

	// Connect tab without a redundant Page.enable RTT, apply 1440x900 viewport & stealth
	// override on headless tabs, then pipeline Page.enable + init scripts + Page.navigate!
	if !ab_tab_connect_ex(t, false) do return "", t.surface_id, "could not connect to browser tab"

	init_src := AB_PENDING_JS
	if !g_ab.attached {
		ab_apply_stealth_and_viewport(t)
		init_src = fmt.tprintf("%s;\n%s", AB_STEALTH_JS, init_src)
	}
	install_cursor := !cdp_cursor_disabled()
	if install_cursor {
		init_src = fmt.tprintf("%s;\n%s", init_src, CDP_CURSOR_HELPER_JS)
	}
	init_params := fmt.tprintf(`{{"source":%s}}`, ab_json_quote(init_src))
	if len(url) > 0 && url != "about:blank" {
		u := ab_normalize_url(url)
		nsb: strings.Builder
		strings.builder_init(&nsb, context.temp_allocator)
		strings.write_string(&nsb, `{"url":`)
		write_json_string(&nsb, u)
		strings.write_byte(&nsb, '}')
		cmds := [3]Cdp_Cmd{
			{"Page.enable", "{}"},
			{"Page.addScriptToEvaluateOnNewDocument", init_params},
			{"Page.navigate", strings.to_string(nsb)},
		}
		raw, nok := cdp_call_batch(&t.conn, cmds[:], context.temp_allocator)
		if !nok do return "", t.surface_id, fmt.tprintf("could not open %s", u)
		if install_cursor do t.conn.cursor_on_new_doc = true
		if strings.contains(raw, `"errorText"`) {
			if v, jerr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator); jerr == .None {
				root, _ := v.(json.Object)
				res, _ := root["result"].(json.Object)
				if e := cdp_json_str(res, "errorText"); len(e) > 0 do return "", t.surface_id, fmt.tprintf("could not open %s: %s", u, e)
			}
		}
		ab_settle(t, 8000, 80)
	} else {
		cmds := [2]Cdp_Cmd{
			{"Page.enable", "{}"},
			{"Page.addScriptToEvaluateOnNewDocument", init_params},
		}
		_, _ = cdp_call_batch(&t.conn, cmds[:], context.temp_allocator)
	}
	ab_show_presence_cursor(t, 0.5, 0.28)
	snap, sok := ab_snapshot(t)
	if !sok do return "", t.surface_id, "could not read the page"
	return ab_render_after(t, snap, find, max_chars, true, allocator), t.surface_id, ""
}

ab_is_file_web_url :: proc(s: string) -> bool {
	u := strings.to_lower(strings.trim_space(s), context.temp_allocator)
	if !strings.has_prefix(u, "file://") do return false
	path := u
	if q := strings.index_byte(path, '?'); q >= 0 do path = path[:q]
	if h := strings.index_byte(path, '#'); h >= 0 do path = path[:h]
	return strings.has_suffix(path, ".html") ||
		strings.has_suffix(path, ".htm") ||
		strings.has_suffix(path, ".xhtml") ||
		strings.has_suffix(path, ".svg") ||
		strings.has_suffix(path, ".pdf")
}

// A URL or bare host name ("cretu.dev"), or a `file://` web document (.html/.htm/.xhtml/.svg/.pdf).
ab_is_web_target :: proc(s: string) -> bool {
	u := strings.to_lower(strings.trim_space(s), context.temp_allocator)
	if len(u) == 0 do return false
	if strings.has_prefix(u, "http://") || strings.has_prefix(u, "https://") do return true
	if strings.has_prefix(u, "file://") do return ab_is_file_web_url(u)
	if strings.contains(u, "://") || strings.has_prefix(u, "/") || strings.has_prefix(u, "~") || strings.has_prefix(u, ".") do return false
	if strings.contains_any(u, " \t") do return false
	host := u
	if sl := strings.index_byte(host, '/'); sl >= 0 do host = host[:sl]
	return strings.contains(host, ".") || strings.has_prefix(host, "localhost")
}

@(private = "file")
ab_normalize_url :: proc(url: string) -> string {
	u := url
	if !strings.contains(u, "://") && !strings.has_prefix(u, "about:") && !strings.has_prefix(u, "data:") {
		local := strings.has_prefix(u, "localhost") || strings.has_prefix(u, "127.") || strings.has_prefix(u, "0.0.0.0") || strings.has_prefix(u, "[::1]")
		u = fmt.tprintf("%s://%s", local ? "http" : "https", u)
	}
	return u
}

ab_navigate :: proc(t: ^Ab_Tab, url: string) -> string {
	u := ab_normalize_url(url)
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"url":`)
	write_json_string(&sb, u)
	strings.write_byte(&sb, '}')
	raw, ok := ab_call(t, "Page.navigate", strings.to_string(sb))
	if !ok do return fmt.tprintf("could not open %s", u)
	if strings.contains(raw, `"errorText"`) {
		if v, perr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator); perr == .None {
			root, _ := v.(json.Object)
			res, _ := root["result"].(json.Object)
			if e := cdp_json_str(res, "errorText"); len(e) > 0 do return fmt.tprintf("could not open %s: %s", u, e)
		}
	}
	// 80 ms fallback quiet (25 ms when __diriPend confirms 0 fetches & 0 timers).
	ab_settle(t, 8000, 80)
	return ""
}

ab_observe :: proc(surface_id: string, mode: string, find: string, max_chars: int, allocator := context.allocator, annotate := false, offset := 0) -> (text: string, image_b64: string, err: string) {
	t := ab_tab_for_surface(surface_id)
	if t == nil do return "", "", fmt.tprintf("tab %s is gone; open the page again with cua_open", surface_id)

	if mode == "console" {
		raw, ok := ab_eval(t, `JSON.stringify((window.__diriPend && window.__diriPend.logs) || [])`)
		if !ok do return "", "", "could not read console logs"
		return ab_format_console_logs(surface_id, raw, "", allocator), "", ""
	}

	if mode == "screenshot" || mode == "vision" {
		if annotate {
			_, _ = ab_eval(t, AB_ANNOTATE_ON_JS)
		}
		defer if annotate {
			_, _ = ab_eval(t, `(() => { const h = document.getElementById('__diri_som'); if (h) h.remove(); return ''; })()`)
		}
		dims, dok := ab_eval(t, `innerWidth + 'x' + innerHeight`)
		w, h := AB_DEFAULT_VIEWPORT_W, AB_DEFAULT_VIEWPORT_H
		if dok {
			if x := strings.index_byte(dims, 'x'); x > 0 {
				w = strconv.parse_int(dims[:x]) or_else AB_DEFAULT_VIEWPORT_W
				h = strconv.parse_int(dims[x + 1:]) or_else AB_DEFAULT_VIEWPORT_H
			}
		}
		scale := min(1.0, 800.0 / f64(max(w, 1)))
		tprev := trace_switch_to(.Shot)
		defer trace_leave(tprev)
		raw, ok := ab_call(t, "Page.captureScreenshot", fmt.tprintf(
			`{{"format":"jpeg","quality":60,"clip":{{"x":0,"y":0,"width":%d,"height":%d,"scale":%.3f}}}}`, w, h, scale))
		if !ok {
			raw, ok = ab_call(t, "Page.captureScreenshot", `{"format":"jpeg","quality":60}`)
		}
		if !ok do return "", "", "screenshot failed"
		v, perr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
		if perr != .None do return "", "", "screenshot failed"
		root, _ := v.(json.Object)
		res, _ := root["result"].(json.Object)
		data := cdp_json_str(res, "data")
		size := Shot_Size{css_w = w, css_h = h}
		size.w, size.h = shot_jpeg_size(data)
		if size.w <= 0 do size.w, size.h = int(f64(w) * scale), int(f64(h) * scale)
		t.shot = size
		return shot_header(surface_id, size, annotate, "", allocator), strings.clone(data, allocator), ""
	}

	snap, ok := ab_snapshot(t)
	if !ok do return "", "", "could not read the page"
	return ab_render_after(t, snap, find, max_chars, mode != "diff", allocator, offset), "", ""
}

AB_ANNOTATE_ON_JS :: `(() => {
  const prev = document.getElementById('__diri_som'); if (prev) prev.remove();
  const INTER = 'a[href],button,input:not([type=hidden]),select,textarea,summary,[role=button],[role=link],[role=tab],[role=checkbox],[role=radio],[role=menuitem],[role=option],[role=switch],[role=combobox],[role=textbox],[role=searchbox],[role=gridcell],[role=columnheader],[aria-checked],[contenteditable=""],[contenteditable=true]';
`+AB_CONTROLS_JS+`  let n = window.__diriRefN || 0, cnt = 0;
  const host = document.createElement('div'); host.id = '__diri_som'; host.style.cssText = 'position:fixed;inset:0;pointer-events:none;z-index:2147483646;';
  const sh = host.attachShadow({mode:'closed'});
  const st = document.createElement('style'); st.textContent = '.b{position:fixed;border:1.5px solid #e11d48;border-radius:3px;box-sizing:border-box}.t{position:fixed;background:#e11d48;color:#fff;font:700 10px/1.2 monospace;padding:1px 4px;border-radius:3px}'; sh.appendChild(st);
  for (const c of document.querySelectorAll(INTER)) {
    if (cnt >= 120) break;
    const el = c.matches(TG.BOX) ? TG.stand(c) || c : c;
    const r = el.getBoundingClientRect(); if (r.width < 6 || r.height < 6 || r.bottom < 0 || r.top > innerHeight) continue;
    let id = el.getAttribute('data-diri-ref'); if (!id) { id = 'e' + (++n); el.setAttribute('data-diri-ref', id); }
    const b = document.createElement('div'); b.className = 'b'; b.style.cssText = 'left:'+Math.round(r.left)+'px;top:'+Math.round(r.top)+'px;width:'+Math.round(r.width)+'px;height:'+Math.round(r.height)+'px;';
    const t = document.createElement('div'); t.className = 't'; t.textContent = '@'+id; t.style.cssText = 'left:'+Math.max(0,Math.round(r.left))+'px;top:'+Math.max(0,Math.round(r.top-14))+'px;';
    sh.appendChild(b); sh.appendChild(t); cnt++;
  }
  window.__diriRefN = n; document.documentElement.appendChild(host); return String(cnt);
})()`

ab_format_console_logs :: proc(surface_id: string, logs_json: string, profile_info: string, allocator := context.allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	v, perr := json.parse(transmute([]u8)logs_json, allocator = context.temp_allocator)
	arr: json.Array
	if perr == .None {
		if a, ok := v.(json.Array); ok do arr = a
	}
	if len(profile_info) > 0 {
		fmt.sbprintf(&sb, "[%s] console (%d events) | profile: %s\n", surface_id, len(arr), profile_info)
	} else {
		fmt.sbprintf(&sb, "[%s] console (%d events)\n", surface_id, len(arr))
	}
	if len(arr) == 0 {
		strings.write_string(&sb, "(no console errors, warnings, or failed network requests recorded)\n")
		return strings.to_string(sb)
	}
	for item in arr {
		o := item.(json.Object) or_continue
		fmt.sbprintf(&sb, "[%s] %s\n", ext_obj_str(o, "kind"), ext_obj_str(o, "msg"))
	}
	return strings.to_string(sb)
}

ab_observe_ref :: proc(surface_id: string, ref: string, max_chars: int, allocator := context.allocator) -> (text: string, err: string) {
	t := ab_tab_for_surface(surface_id)
	if t == nil do return "", fmt.tprintf("tab %s is gone; open the page again with cua_open", surface_id)
	lim := max_chars > 0 ? max_chars : 16000
	expr := fmt.tprintf(
		`(() => {{ const e = %s; if (!e) return 'MISSING'; const d = e.ownerDocument || document; const w = d.defaultView || window; let v = e.tagName === 'SELECT' ? (e.selectedOptions[0] ? e.selectedOptions[0].text : '') : (e.isContentEditable ? e.innerText : ('value' in e ? (e.type === 'password' ? '••••' : String(e.value || '')) : (e.innerText || ''))); const tot = v.length; const tr = tot > %d; if (tr) v = v.slice(0, %d); let s0 = -1, s1 = -1, sel = '', fmts = [], marks = []; if (e.tagName === 'INPUT' || e.tagName === 'TEXTAREA') {{ s0 = e.selectionStart ?? -1; s1 = e.selectionEnd ?? -1; if (s0 >= 0 && s1 > s0) sel = String(e.value || '').slice(s0, s1).slice(0, 200); }} else if (e.isContentEditable) {{ try {{ const q = (s) => e.querySelectorAll(s).length; const m = [['bold','strong,b,[style*="font-weight: 700"],[style*="font-weight: 600"],[style*="font-weight: bold"]'],['italic','em,i,[style*="font-style: italic"]'],['underline','u,[style*="text-decoration: underline"]'],['heading','h1,h2,h3,h4,h5,h6'],['bullet_list','ul li'],['ordered_list','ol li'],['code','code,pre'],['link','a[href]']]; for (const [k,s] of m) {{ const c = q(s); if (c) marks.push(k+'('+c+')'); }} }} catch {{}} if (w.getSelection) {{ const s = w.getSelection(); if (s && s.rangeCount > 0 && s.anchorNode && e.contains(s.anchorNode)) {{ sel = s.toString().slice(0, 200); try {{ const rg = s.getRangeAt(0); const r = d.createRange(); r.selectNodeContents(e); r.setEnd(rg.startContainer, rg.startOffset); s0 = Math.min(tot, r.toString().length); s1 = Math.min(tot, s0 + sel.length); }} catch {{}} try {{ for (const f of ['bold','italic','underline']) if (d.queryCommandState && d.queryCommandState(f)) fmts.push(f); }} catch {{}} }} }} }} const rc = e.getBoundingClientRect ? e.getBoundingClientRect() : null; const bbox = rc ? (Math.round(rc.left)+','+Math.round(rc.top)+','+Math.round(rc.width)+','+Math.round(rc.height)+' ('+(w.innerWidth||0)+'x'+(w.innerHeight||0)+')') : ''; return JSON.stringify({{role: e.getAttribute('role') || e.tagName.toLowerCase(), label: (e.getAttribute('aria-label') || e.placeholder || '').slice(0, 120), len: tot, s0, s1, sel, fmt: fmts.join(','), marks: marks.join(','), bbox, tr, ce: !!e.isContentEditable, val: v}}); }})()`,
		ab_ref_js(ref), lim, lim,
	)
	raw, ok := ab_eval(t, expr)
	if !ok do return "", "could not read element"
	if raw == "MISSING" do return "", fmt.tprintf("@%s is not on the page any more; observe again", strings.trim_prefix(ref, "@"))
	v, perr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	if perr != .None do return "", "could not parse element state"
	o, is_o := v.(json.Object)
	if !is_o do return "", "could not parse element state"
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	fmt.sbprintf(&sb, "[%s] @%s %s", surface_id, strings.trim_prefix(ref, "@"), ext_obj_str(o, "role"))
	if lbl := ext_obj_str(o, "label"); len(lbl) > 0 do fmt.sbprintf(&sb, " %q", lbl)
	fmt.sbprintf(&sb, " | len=%d", ext_obj_int(o, "len"))
	if s0 := ext_obj_int(o, "s0"); s0 >= 0 do fmt.sbprintf(&sb, " | caret=%d..%d", s0, ext_obj_int(o, "s1"))
	if sel := ext_obj_str(o, "sel"); len(sel) > 0 do fmt.sbprintf(&sb, " | sel=%q", sel)
	if fmt_s := ext_obj_str(o, "fmt"); len(fmt_s) > 0 do fmt.sbprintf(&sb, " | fmt=%s", fmt_s)
	if marks_s := ext_obj_str(o, "marks"); len(marks_s) > 0 do fmt.sbprintf(&sb, " | marks=%s", marks_s)
	if bbox := ext_obj_str(o, "bbox"); len(bbox) > 0 do fmt.sbprintf(&sb, " | bbox=%s", bbox)
	if ce, _ := o["ce"].(json.Boolean); ce do strings.write_string(&sb, " | contenteditable")
	if tr, _ := o["tr"].(json.Boolean); tr do strings.write_string(&sb, " | truncated")
	strings.write_byte(&sb, '\n')
	strings.write_string(&sb, ext_obj_str(o, "val"))
	return strings.to_string(sb), ""
}

Ab_Act_Report :: struct {
	executed: int,
	error:    string,
}

// Runs a batch of steps in the tab, waits for loads, and returns what changed.
// The lane whose cursor moves during the current ab_act (nil outside it).
@(private = "file")
g_ab_lane: struct {
	sm:   ^Session_Manager,
	sess: ^Agent_Session,
}

@(private = "file")
Ab_Guard_State :: struct {
	mode:           Fast_Path_Mode,
	checks:         int,
	total_ms:       f64,
	refused:        bool,
	shadow_drifted: bool,
	reason:         string,
	ref_label:      string,
	detail:         string,
	region:         string,
}

@(private = "file")
g_ab_guard: Ab_Guard_State

// Mounts/refreshes the visible agent cursor immediately on open/observe so the user always sees it.
ab_show_presence_cursor :: proc(t: ^Ab_Tab, nx: f32 = 0.5, ny: f32 = 0.28) {
	if t == nil || !t.conn.open do return
	ev := Motion_Event{
		kind       = .Move,
		to_x       = nx,
		to_y       = ny,
		rgba       = 0x059669FF,
		agent_name = ext_label(),
	}
	cdp_inject_cursor_motion(&t.conn, &ev)
}

// Moves the agent's cursor in the page (the in-tab cursor that screenshots
// show; a headless tab has no window for the desktop overlay to sit over)
// and records the motion like every other surface does.
@(private = "file")
ab_cursor :: proc(t: ^Ab_Tab, kind: Motion_Kind, nx, ny: f64, label: string, target := Rect{}) {
	if g_ab_lane.sm != nil && g_ab_lane.sess != nil {
		ev := session_record_motion(g_ab_lane.sm, g_ab_lane.sess, kind, f32(nx), f32(ny), target, label)
		if t.conn.open do cdp_inject_cursor_motion(&t.conn, &ev)
		return
	}
	if t != nil && t.conn.open {
		ev := Motion_Event{
			kind       = kind,
			to_x       = f32(nx),
			to_y       = f32(ny),
			target     = target,
			rgba       = 0x059669FF,
			agent_name = ext_label(),
		}
		cdp_inject_cursor_motion(&t.conn, &ev)
	}
}

ab_act :: proc(surface_id: string, actions: []Action, find: string, max_chars: int, allocator := context.allocator, sm: ^Session_Manager = nil, sess: ^Agent_Session = nil, fast_batch := false, fast_path := Fast_Path_Mode.Off) -> (text: string, err: string) {
	g_ab_lane.sm = sm
	g_ab_lane.sess = sess
	defer g_ab_lane = {}
	g_ab_guard = Ab_Guard_State{mode = fast_path}
	defer g_ab_guard = {}
	t := ab_tab_for_surface(surface_id)
	if t == nil do return "", fmt.tprintf("tab %s is gone; open the page again with cua_open", surface_id)

	t0 := time.tick_now()
	executed := 0
	step_err := ""
	url_before := strings.clone(t.last_url, context.temp_allocator)
	watch_dl := false
	if !fast_batch && fast_path != .Guard {
		for act in actions {
			#partial switch _ in act {
			case Act_Click, Act_Key, Act_Goto: watch_dl = true
			}
		}
	}
	// Clear prior dialog notice and snapshot open page targets before the batch so
	// async popups (`target="_blank"`, `window.open`), dialogs, and downloads surface as signals.
	delete(t.conn.last_dialog_type)
	delete(t.conn.last_dialog_msg)
	t.conn.last_dialog_type = ""
	t.conn.last_dialog_msg = ""
	tabs_before := make(map[string]bool, 16, context.temp_allocator)
	port := g_ab.port > 0 ? g_ab.port : ab_find_running()
	if watch_dl && port > 0 {
		for ti in cdp_list_tabs(port, context.temp_allocator) {
			tabs_before[ti.id] = true
		}
	}
	dl_before: map[string]i64
	if watch_dl do dl_before = cua_downloads_snapshot(context.temp_allocator)
	for idx := 0; idx < len(actions); idx += 1 {
		act := actions[idx]
		// Fuse `[Act_Fill, Act_Key("Enter")]` into one pipelined CDP batch (saves 1 RTT)
		// when no per-step frame callback is active.
		if (g_ab_step_frame_cb == nil || fast_batch) && idx + 1 < len(actions) {
			if fill, is_fill := act.(Act_Fill); is_fill && !fill.submit && !strings.contains(fill.text, "\n") {
				if key, is_key := actions[idx + 1].(Act_Key); is_key && key.mods == 0 {
					kl := strings.to_lower(key.key, context.temp_allocator)
					if kl == "enter" || kl == "return" {
						fused := fill
						fused.submit = true
						is_last := (idx + 1 == len(actions) - 1)
						if e := ab_exec(t, fused, is_last, fast_path); len(e) > 0 {
							step_err = e
							break
						}
						executed += 2
						idx += 1
						continue
					}
				}
			}
		}
		is_last := (idx == len(actions) - 1)
		if e := ab_exec(t, act, is_last, fast_path); len(e) > 0 {
			step_err = e
			break
		}
		executed += 1
		if g_ab_step_frame_cb != nil && !fast_batch {
			g_ab_step_frame_cb(surface_id)
		}
	}
	if (fast_batch || fast_path == .Guard) && len(step_err) == 0 {
		if fast_path == .Guard {
			return fmt.aprintf(
				"%d/%d steps in %d ms | fast_path=guard checks=%d guard_ms=%.2f\n",
				executed, len(actions), int(time.duration_milliseconds(time.tick_since(t0))),
				g_ab_guard.checks, g_ab_guard.total_ms,
				allocator = allocator,
			), ""
		}
		ab_settle(t, 2000, 15)
		return fmt.aprintf("%d/%d steps in %d ms\n", executed, len(actions), int(time.duration_milliseconds(time.tick_since(t0))), allocator = allocator), ""
	}
	if g_ab_guard.refused {
		// On fast_path refusal, immediately grab a fresh snapshot without waiting 5s settle.
		snap, ok := ab_snapshot(t)
		sb: strings.Builder
		strings.builder_init(&sb, allocator)
		fmt.sbprintf(&sb, "%d/%d steps in %d ms\n", executed, len(actions), int(time.duration_milliseconds(time.tick_since(t0))))
		fmt.sbprintf(&sb, "target_changed: reason=%s ref=%s detail=%s", g_ab_guard.reason, g_ab_guard.ref_label, g_ab_guard.detail)
		if len(g_ab_guard.region) > 0 do fmt.sbprintf(&sb, " region=[%s]", g_ab_guard.region)
		strings.write_byte(&sb, '\n')
		fmt.sbprintf(&sb, "stopped: %s\n", step_err)
		if ok {
			body := ab_render_after(t, snap, find, max_chars, true, context.temp_allocator)
			strings.write_string(&sb, body)
		}
		return strings.to_string(sb), ""
	}
	ab_settle(t, 5000, 30)
	snap, ok := ab_snapshot(t)
	if !ok do return "", "could not read the page after the steps"

	if snap.url != url_before {
		t.seen_log_count = 0
	}
	body := ab_render_after(t, snap, find, max_chars, snap.url != url_before, context.temp_allocator)
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	fmt.sbprintf(&sb, "%d/%d steps in %d ms\n", executed, len(actions), int(time.duration_milliseconds(time.tick_since(t0))))
	if g_ab_guard.shadow_drifted {
		fmt.sbprintf(&sb, "guard_shadow: drifted reason=%s ref=%s detail=%s", g_ab_guard.reason, g_ab_guard.ref_label, g_ab_guard.detail)
		if len(g_ab_guard.region) > 0 do fmt.sbprintf(&sb, " region=[%s]", g_ab_guard.region)
		strings.write_byte(&sb, '\n')
	}
	if len(step_err) > 0 do fmt.sbprintf(&sb, "stopped: %s\n", step_err)
	// Async steering signals: dialog, popup/new tab, navigation, downloads, new console/net errors.
	if len(t.conn.last_dialog_type) > 0 {
		fmt.sbprintf(&sb, "signal: dialog (%s): %q\n", t.conn.last_dialog_type, t.conn.last_dialog_msg)
	}
	if watch_dl && port > 0 {
		for ti in cdp_list_tabs(port, context.temp_allocator) {
			if tabs_before[ti.id] do continue
			ntid := ti.ws_url
			if sl := strings.last_index_byte(ntid, '/'); sl >= 0 do ntid = ntid[sl + 1:]
			nt := ab_tab_register(ntid, ti.ws_url, true)
			fmt.sbprintf(&sb, "signal: opened_tab: %s | %s | %s\n", nt.surface_id, ti.title, ti.app_or_url)
		}
	}
	if len(url_before) > 0 && len(snap.url) > 0 && snap.url != url_before {
		fmt.sbprintf(&sb, "signal: navigated: %s -> %s\n", url_before, snap.url)
	}
	if watch_dl {
		for dl in cua_downloads_diff(dl_before, context.temp_allocator) {
			fmt.sbprintf(&sb, "signal: downloaded: %s (%s)\n", dl.path, cua_format_size(dl.size))
		}
	}
	if log_cnt_s, lok := ab_eval(t, `(() => { const L = (window.__diriPend && window.__diriPend.logs) || []; return L.length + ',' + L.filter(x => x.kind === 'error' || x.kind === 'net').length; })()`); lok {
		if comma := strings.index_byte(log_cnt_s, ','); comma > 0 {
			total_l := strconv.parse_int(log_cnt_s[:comma]) or_else 0
			err_l := strconv.parse_int(log_cnt_s[comma + 1:]) or_else 0
			if total_l > t.seen_log_count && err_l > 0 {
				delta := total_l - t.seen_log_count
				fmt.sbprintf(&sb, "signal: %d new console/network event(s) (%d error/net total; observe mode:\"console\" to inspect)\n", delta, err_l)
			}
			t.seen_log_count = total_l
		}
	}
	strings.write_string(&sb, body)
	return strings.to_string(sb), ""
}

@(private = "file")
ab_parse_frame_ref :: proc(ref: string) -> (frame_idx: int, local_ref: string, is_xframe: bool) {
	r := strings.trim_prefix(strings.trim_space(ref), "@")
	if len(r) < 3 || r[0] != 'f' do return 0, r, false
	epos := strings.index_byte(r, 'e')
	if epos <= 1 do return 0, r, false
	fidx, ok := strconv.parse_int(r[1:epos])
	if !ok || fidx <= 0 do return 0, r, false
	return fidx, r[epos:], true
}

@(private = "file")
ab_xframe_find :: proc(t: ^Ab_Tab, frame_idx: int) -> ^Ab_XFrame {
	for &xf in t.xframes {
		if xf.idx == frame_idx do return &xf
	}
	return nil
}

@(private = "file")
ab_ref_js :: proc(ref: string) -> string {
	r := ref
	if strings.has_prefix(r, "@") do r = r[1:]
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `((sel) => { const f = (root) => { if (!root) return null; const h = root.querySelector && root.querySelector(sel); if (h) return h; for (const el of root.querySelectorAll('*')) { if (el.shadowRoot) { const r = f(el.shadowRoot); if (r) return r; } if (el.tagName === 'IFRAME') { try { if (el.contentDocument) { const r = f(el.contentDocument); if (r) return r; } } catch {} } } return null; }; return f(document); })('[data-diri-ref=' + JSON.stringify(`)
	write_json_string(&sb, r)
	strings.write_string(&sb, `) + ']')`)
	return strings.to_string(sb)
}

@(private = "file")
ab_ref_or_err :: proc(sref: string, ref: u16) -> (string, bool) {
	if len(sref) > 0 do return sref, true
	if ref > 0 do return fmt.tprintf("e%d", ref), true
	return "", false
}

ab_semantic_js :: proc(role, name: string, nth := 0, include_dropzones := false) -> string {
	sel_extra := include_dropzones ? `,[draggable=true],[role=region],[data-col],[data-card],[data-droppable]` : ``
	dz_fb := include_dropzones ? `if (nl) { const SKIP = {SCRIPT:1,STYLE:1,NOSCRIPT:1,TEMPLATE:1,HEAD:1,META:1,LINK:1,SVG:1,HTML:1,BODY:1}; let best = null, bestSc = -1e9; const scanDz = (root) => { if (!root) return; for (const el of root.querySelectorAll('*')) { if (SKIP[el.tagName] || !shown(el)) continue; if (rl && !rm(kind(el))) continue; const w = (el.ownerDocument && el.ownerDocument.defaultView) || window; const cur = (w.getComputedStyle(el).cursor || ''); if (el.childElementCount > 2 && !/grab|move|pointer/.test(cur)) continue; const l = lbl(el); if (!l || (l !== nl && !l.includes(nl))) continue; const rc = el.getBoundingClientRect(); let sc = (l === nl ? 100 : (l.startsWith(nl) ? 60 : 25)) + (/grab|move/.test(cur) ? 15 : 0) - Math.min(25, Math.log10(Math.max(1, rc.width * rc.height)) * 4); if (sc > bestSc) { bestSc = sc; best = el; } } for (const el of root.querySelectorAll('*')) { if (el.shadowRoot) scanDz(el.shadowRoot); if (el.tagName === 'IFRAME') { try { if (el.contentDocument) scanDz(el.contentDocument); } catch {} } } }; scanDz(document); if (best) return best; }` : ``
	return fmt.tprintf(
		`((rl, nl, nth) => {{ const INTER = 'a[href],button,input:not([type=hidden]),select,textarea,summary,[role=button],[role=link],[role=tab],[role=checkbox],[role=radio],[role=menuitem],[role=option],[role=switch],[role=combobox],[role=textbox],[role=searchbox],[role=gridcell],[role=columnheader],[aria-checked],[contenteditable=""],[contenteditable=true]%s'; %s const clean = (s) => (s || '').replace(/\s+/g, ' ').trim().toLowerCase(); const shown = (e) => {{ if (!e || e.id === '__diri_cursor' || e.id === '__diri_cua_cursor' || e.id === '__diri_som') return false; if (e.checkVisibility) {{ try {{ return e.checkVisibility({{ checkOpacity: true, checkVisibilityCSS: true }}); }} catch {{}} }} const w = (e.ownerDocument && e.ownerDocument.defaultView) || window; const cs = w.getComputedStyle(e); if (cs.display === 'none' || cs.visibility === 'hidden' || cs.opacity === '0') return false; const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0; }}; const kind = (e) => {{ const r = e.getAttribute('role'); if (r) return r.toLowerCase(); const t = e.tagName; if (t === 'A') return 'link'; if (t === 'BUTTON' || t === 'SUMMARY') return 'button'; if (t === 'SELECT') return 'select'; if (t === 'TEXTAREA') return 'textbox'; if (t === 'INPUT') {{ const ty = (e.type || 'text').toLowerCase(); if (ty === 'checkbox' || ty === 'radio') return ty; if (/^(submit|button|reset|image)$/.test(ty)) return 'button'; if (ty === 'search') return 'searchbox'; return 'textbox'; }} if (e.hasAttribute('aria-checked')) return 'checkbox'; return e.isContentEditable ? 'textbox' : 'el'; }}; const lbl = (e) => clean(e.getAttribute('aria-label') || (e.labels && e.labels[0] && e.labels[0].innerText) || (e.dataset && e.dataset.col) || (e.tagName !== 'INPUT' && e.tagName !== 'TEXTAREA' && e.tagName !== 'SELECT' ? (e.innerText || e.textContent) : '') || e.getAttribute('placeholder') || e.getAttribute('title') || (e.matches(TG.ANY) && TG.near(e)) || e.getAttribute('name') || ''); const rm = (k) => !rl || k === rl || ((rl === 'input' || rl === 'textfield' || rl === 'textarea') && (k === 'textbox' || k === 'searchbox' || k === 'combobox')) || ((rl === 'select' || rl === 'dropdown') && (k === 'select' || k === 'combobox')) || (rl === 'btn' && k === 'button') || (rl === 'check' && (k === 'checkbox' || k === 'radio' || k === 'switch')) || ((rl === 'cell' || rl === 'gridcell') && (k === 'gridcell' || k === 'cell')) || ((rl === 'colheader' || rl === 'columnheader') && k === 'columnheader'); const inM = (e) => !!(e.closest && e.closest('[role=dialog],[aria-modal=true],dialog[open],[role=listbox],[role=menu]')); const hasModal = !![...document.querySelectorAll('[role=dialog],[aria-modal=true],dialog[open]')].find(shown); const exact = [], partial = [], cands = []; const scan = (root) => {{ if (!root) return; for (const c of root.querySelectorAll(INTER)) {{ const box = c.matches(TG.BOX); const el = shown(c) ? c : (box ? TG.stand(c) : null); if (!el) continue; if (!rm(kind(c))) continue; const l = lbl(c); const id = box ? clean(c.getAttribute('name') || c.id) : ''; const m = hasModal && inM(el) ? 1 : 0; if (!nl || l === nl || id === nl) exact.push([el, m]); else if (l.includes(nl) || id.includes(nl)) partial.push([el, m]); else if (nl.length >= 3 && l.length >= 2) cands.push([el, l, m]); }} for (const el of root.querySelectorAll('*')) {{ if (el.shadowRoot) scan(el.shadowRoot); if (el.tagName === 'IFRAME') {{ try {{ if (el.contentDocument) scan(el.contentDocument); }} catch {{}} }} }} }}; scan(document); const prio = (a) => a.filter(x => x[1]).concat(a.filter(x => !x[1])).map(x => x[0]); const exL = prio(exact), paL = prio(partial); const list = exL.length > nth ? exL : exL.concat(paL); if (list[nth]) return list[nth]; if (nl.length >= 3 && cands.length > 0 && nth === 0) {{ const toks = nl.split(/[^a-z0-9]+/).filter(t => t.length >= 2); const nums = nl.match(/\d+/g) || []; if (toks.length > 0) {{ if ([...document.querySelectorAll('h1,h2,h3,h4,h5,h6,p,span,div,td,li,legend,label')].some(x => x.childElementCount < 3 && shown(x) && clean(x.textContent) === nl)) return null; let best = null, bestSc = 0; for (const [el, l, m] of cands) {{ if (nums.length > 0) {{ const ln = l.match(/\d+/g) || []; if (!nums.every(nm => ln.includes(nm))) continue; }} const lt = l.split(/[^a-z0-9]+/).filter(t => t.length >= 2); if (!lt.length) continue; let hit = 0; for (const wt of toks) {{ if (lt.some(ct => ct === wt || (wt.length >= 4 && ct.length >= 4 && (ct.startsWith(wt.slice(0, 4)) || wt.startsWith(ct.slice(0, 4)))))) hit++; }} const sc = (hit / toks.length) + (m ? 0.25 : 0); if ((hit / toks.length) >= 0.5 && sc > bestSc) {{ bestSc = sc; best = el; }} }} if (best) return best; }} }} %s return null; }})(%s, %s, %d)`,
		sel_extra,
		AB_CONTROLS_JS,
		dz_fb,
		ab_json_quote(strings.to_lower(strings.trim_space(role), context.temp_allocator)),
		ab_json_quote(strings.to_lower(strings.trim_space(name), context.temp_allocator)),
		nth,
	)
}

// Scrolls the element into view, waits briefly if a modal/async control is mounting,
// accumulates same-origin iframe offsets, and returns its centre in top-viewport CSS pixels.
// When `fast_path != .Off` and `ref_key` is non-empty, verifies `[data-diri-ref]` against
// its read-time fingerprint (`window.__diriRefFp[ref_key]`) inside the SAME fused JS call!
@(private = "file")
ab_locate_expr :: proc(
	t: ^Ab_Tab,
	target_js: string,
	label: string,
	kind := Motion_Kind.Click,
	wait_ms := 1500,
	fast_path := Fast_Path_Mode.Off,
	ref_key := "",
) -> (x, y: f64, err: string) {
	do_guard := fast_path != .Off && len(ref_key) > 0
	clean_ref := strings.trim_prefix(strings.trim_space(ref_key), "@")
	guard_t0 := time.tick_now()
	expr: string
	if do_guard {
		fp_mode := fast_path == .Guard ? "guard" : "shadow"
		expr = fmt.tprintf(
			`(() => {{ const e = %s; const rk = %s; const mode = %q; const fp = (window.__diriRefFp && window.__diriRefFp[rk]) || null; const vw = Math.max(window.innerWidth || 1280, 1); const vh = Math.max(window.innerHeight || 900, 1); const regStr = (r) => {{ const rw = Math.min(0.5, Math.max(0.12, (r ? r.width / vw : 0.12) * 2)); const rh = Math.min(0.5, Math.max(0.12, (r ? r.height / vh : 0.12) * 2)); const cx = r ? (r.left + r.width / 2) / vw : (fp ? fp.x + fp.w / 2 : 0.5); const cy = r ? (r.top + r.height / 2) / vh : (fp ? fp.y + fp.h / 2 : 0.5); const rx = Math.max(0, Math.min(1 - rw, cx - rw / 2)); const ry = Math.max(0, Math.min(1 - rh, cy - rh / 2)); return rx.toFixed(3) + ',' + ry.toFixed(3) + ',' + rw.toFixed(3) + ',' + rh.toFixed(3); }}; const clean = (s) => (s || '').replace(/\s+/g, ' ').trim(); const norm = (s) => clean(s).toLowerCase(); %s const elKind = (el) => {{ const r = el.getAttribute && el.getAttribute('role'); if (r) return r; const tg = el.tagName; if (tg === 'A') return 'link'; if (tg === 'BUTTON' || tg === 'SUMMARY') return 'button'; if (tg === 'SELECT') return 'select'; if (tg === 'TEXTAREA') return 'textbox'; if (tg === 'INPUT') {{ const ty = (el.type || 'text').toLowerCase(); if (ty === 'checkbox' || ty === 'radio') return ty; if (/^(submit|button|reset|image)$/.test(ty)) return 'button'; if (ty === 'search') return 'searchbox'; return 'textbox'; }} if (el.hasAttribute && el.hasAttribute('aria-checked')) return 'checkbox'; return el.isContentEditable ? 'textbox' : 'el'; }}; const elName = (el) => {{ let s = (el.getAttribute && el.getAttribute('aria-label')) || ''; if (!s && el.labels && el.labels.length) s = el.labels[0].innerText; if (!s && el.tagName !== 'INPUT' && el.tagName !== 'TEXTAREA' && el.tagName !== 'SELECT') s = el.innerText || el.textContent; if (!s && el.getAttribute) s = el.getAttribute('placeholder') || el.getAttribute('title') || el.getAttribute('data-tooltip') || el.getAttribute('alt') || ''; if (!clean(s) && el.matches && el.matches(TG.ANY)) s = TG.near(el); if (!s && /^(INPUT|SELECT|TEXTAREA)$/.test(el.tagName)) s = el.getAttribute('name') || el.id || ''; if (!s && el.tagName === 'INPUT' && /^(submit|button|reset)$/i.test(el.type)) s = el.value; const cs = clean(s); return cs.length > 100 ? cs.slice(0, 99) + '…' : cs; }}; const elShown = (el) => {{ if (!el || !el.isConnected) return false; const w = (el.ownerDocument && el.ownerDocument.defaultView) || window; const cs = w.getComputedStyle(el); if (cs.display === 'none' || cs.visibility === 'hidden' || cs.opacity === '0') return false; const rc = el.getBoundingClientRect(); return rc.width > 0 && rc.height > 0; }}; let gReason = '', gDetail = '', gReg = regStr(null); if (!e || !elShown(e)) {{ gReason = 'gone'; gDetail = e ? 'element is hidden or zero-size' : 'element removed from DOM'; }} else if (fp) {{ const r0 = e.getBoundingClientRect(); gReg = regStr(r0); const curTag = e.tagName || ''; const curRole = elKind(e); const curLbl = elName(e); const curW = r0.width / vw, curH = r0.height / vh; const sameScroll = Math.abs((window.scrollX || 0) - (fp.sx || 0)) < 2 && Math.abs((window.scrollY || 0) - (fp.sy || 0)) < 2; const curX = sameScroll ? (r0.left / vw) : ((r0.left + (window.scrollX || 0)) / vw); const curY = sameScroll ? (r0.top / vh) : ((r0.top + (window.scrollY || 0)) / vh); const expX = sameScroll ? fp.x : fp.dx; const expY = sameScroll ? fp.y : fp.dy; const pd = Math.max(Math.abs((curX + curW / 2) - (expX + fp.w / 2)), Math.abs((curY + curH / 2) - (expY + fp.h / 2))); const dwA = Math.abs(curW - fp.w), dhA = Math.abs(curH - fp.h); const sd = Math.max(dwA / Math.max(fp.w, 0.005), dhA / Math.max(fp.h, 0.005)); if ((fp.tag && curTag !== fp.tag) || (fp.role && curRole && curRole !== fp.role)) {{ gReason = 'role_changed'; gDetail = 'expected ' + fp.tag + '/' + fp.role + ', got ' + curTag + '/' + curRole; }} else if (norm(fp.label) && norm(curLbl) !== norm(fp.label)) {{ gReason = 'relabelled'; gDetail = 'label changed from ' + JSON.stringify(fp.label) + ' to ' + JSON.stringify(curLbl); }} else if (fp.w > 0.001 && fp.h > 0.001 && pd > 0.04) {{ gReason = 'moved'; gDetail = 'center shifted by ' + pd.toFixed(3); }} else if (fp.w > 0.001 && fp.h > 0.001 && sd > 0.35 && Math.max(dwA, dhA) > 0.015) {{ gReason = 'resized'; gDetail = 'size changed by ' + Math.round(sd * 100) + '%%'; }} else if (r0.bottom > 0 && r0.top < vh && r0.right > 0 && r0.left < vw) {{ const doc = e.ownerDocument || document; const hit = doc.elementFromPoint(r0.left + r0.width / 2, r0.top + r0.height / 2); if (hit && hit !== e && !e.contains(hit) && !hit.contains(e)) {{ gReason = 'hit_test_mismatch'; gDetail = 'occluded by ' + (hit.tagName || 'EL') + (hit.id ? '#' + hit.id : ''); }} }} }} if (gReason && mode === 'guard') return 'GUARD|' + gReason + '|' + gDetail.replace(/\|/g, '/') + '|' + gReg; if (!e) return 'missing'; e.scrollIntoView({{block:'center',inline:'center'}}); const r = e.getBoundingClientRect(); const p = TG.box(e) ? TG.spot(e) : {{ x: r.width / 2, y: r.height / 2 }}; let ox = 0, oy = 0, cw = e.ownerDocument && e.ownerDocument.defaultView; while (cw && cw !== window && cw.frameElement) {{ const fe = cw.frameElement; const fr = fe.getBoundingClientRect(); ox += fr.left + (fe.clientLeft || 0); oy += fr.top + (fe.clientTop || 0); cw = cw.parent; }} let res = (ox + r.left + p.x) + ',' + (oy + r.top + p.y) + ',' + r.width + ',' + r.height + ',' + innerWidth + ',' + innerHeight + ',' + (ox + r.left) + ',' + (oy + r.top); if (gReason && mode === 'shadow') res += '|SHADOW|' + gReason + '|' + gDetail.replace(/\|/g, '/') + '|' + gReg; return res; }})()`,
			target_js, ab_json_quote(clean_ref), fp_mode, AB_CONTROLS_JS,
		)
	} else {
		expr = fmt.tprintf(`(() => {{ const e = %s; if (!e) return 'missing'; e.scrollIntoView({{block:'center',inline:'center'}}); const r = e.getBoundingClientRect(); %s const p = TG.box(e) ? TG.spot(e) : {{ x: r.width / 2, y: r.height / 2 }}; let ox = 0, oy = 0, cw = e.ownerDocument && e.ownerDocument.defaultView; while (cw && cw !== window && cw.frameElement) {{ const fe = cw.frameElement; const fr = fe.getBoundingClientRect(); ox += fr.left + (fe.clientLeft || 0); oy += fr.top + (fe.clientTop || 0); cw = cw.parent; }} return (ox + r.left + p.x) + ',' + (oy + r.top + p.y) + ',' + r.width + ',' + r.height + ',' + innerWidth + ',' + innerHeight + ',' + (ox + r.left) + ',' + (oy + r.top); }})()`, target_js, AB_CONTROLS_JS)
	}
	start := time.tick_now()
	for {
		v, ok := ab_eval(t, expr)
		if !ok do return 0, 0, "page is loading; try again"
		if do_guard && strings.has_prefix(v, "GUARD|") {
			g_ab_guard.checks += 1
			g_ab_guard.total_ms += time.duration_milliseconds(time.tick_since(guard_t0))
			gparts := strings.split(v, "|", context.temp_allocator)
			reason := len(gparts) >= 2 ? gparts[1] : "gone"
			detail := len(gparts) >= 3 ? gparts[2] : "target changed"
			region := len(gparts) >= 4 ? gparts[3] : ""
			g_ab_guard.refused = true
			g_ab_guard.reason = strings.clone(reason, context.temp_allocator)
			g_ab_guard.ref_label = strings.clone(label, context.temp_allocator)
			g_ab_guard.detail = strings.clone(detail, context.temp_allocator)
			g_ab_guard.region = strings.clone(region, context.temp_allocator)
			return 0, 0, fmt.tprintf("target_changed (%s) %s: %s", reason, label, detail)
		}
		if v != "missing" {
			coords_str := v
			if do_guard {
				g_ab_guard.checks += 1
				g_ab_guard.total_ms += time.duration_milliseconds(time.tick_since(guard_t0))
				if sp := strings.index(v, "|SHADOW|"); sp >= 0 {
					coords_str = v[:sp]
					sparts := strings.split(v[sp + len("|SHADOW|"):], "|", context.temp_allocator)
					g_ab_guard.shadow_drifted = true
					g_ab_guard.reason = strings.clone(len(sparts) >= 1 ? sparts[0] : "changed", context.temp_allocator)
					g_ab_guard.ref_label = strings.clone(label, context.temp_allocator)
					g_ab_guard.detail = strings.clone(len(sparts) >= 2 ? sparts[1] : "", context.temp_allocator)
					g_ab_guard.region = strings.clone(len(sparts) >= 3 ? sparts[2] : "", context.temp_allocator)
				}
			}
			parts := strings.split(coords_str, ",", context.temp_allocator)
			if len(parts) < 6 do return 0, 0, "could not locate element"
			x = strconv.parse_f64(parts[0]) or_else 0
			y = strconv.parse_f64(parts[1]) or_else 0
			vw := max(strconv.parse_f64(parts[4]) or_else 1280, 1)
			vh := max(strconv.parse_f64(parts[5]) or_else 900, 1)
			w := strconv.parse_f64(parts[2]) or_else 0
			h := strconv.parse_f64(parts[3]) or_else 0
			rx := len(parts) >= 8 ? (strconv.parse_f64(parts[6]) or_else (x - w * 0.5)) : (x - w * 0.5)
			ry := len(parts) >= 8 ? (strconv.parse_f64(parts[7]) or_else (y - h * 0.5)) : (y - h * 0.5)
			trect := Rect{x = f32(rx / vw), y = f32(ry / vh), w = f32(w / vw), h = f32(h / vh)}
			if w > 0 && h > 0 {
				ab_cursor(t, kind, x / vw, y / vh, label, trect)
				return x, y, ""
			}
			if int(time.duration_milliseconds(time.tick_since(start))) >= wait_ms {
				ab_cursor(t, kind, x / vw, y / vh, label, trect)
				return x, y, "zero-size"
			}
		} else if wait_ms <= 0 || int(time.duration_milliseconds(time.tick_since(start))) >= wait_ms {
			return 0, 0, fmt.tprintf("%s is not on the page any more; observe again", label)
		}
		time.sleep(15 * time.Millisecond)
	}
}

// Scrolls the element into view and returns its centre in CSS pixels.
@(private = "file")
ab_locate :: proc(t: ^Ab_Tab, ref: string, kind := Motion_Kind.Click) -> (x, y: f64, err: string) {
	return ab_locate_expr(t, ab_ref_js(ref), fmt.tprintf("@%s", strings.trim_prefix(ref, "@")), kind)
}

Ab_Key :: struct {
	key:  string,
	code: string,
	vk:   int,
	text: string,
}

ab_key_info :: proc(name: string) -> Ab_Key {
	switch strings.to_lower(name, context.temp_allocator) {
	case "enter", "return": return {"Enter", "Enter", 13, "\r"}
	case "tab":             return {"Tab", "Tab", 9, ""}
	case "escape", "esc":   return {"Escape", "Escape", 27, ""}
	case "backspace":       return {"Backspace", "Backspace", 8, ""}
	case "delete":          return {"Delete", "Delete", 46, ""}
	case "space", " ":      return {" ", "Space", 32, " "}
	case "arrowdown", "down":   return {"ArrowDown", "ArrowDown", 40, ""}
	case "arrowup", "up":       return {"ArrowUp", "ArrowUp", 38, ""}
	case "arrowleft", "left":   return {"ArrowLeft", "ArrowLeft", 37, ""}
	case "arrowright", "right": return {"ArrowRight", "ArrowRight", 39, ""}
	case "pagedown":        return {"PageDown", "PageDown", 34, ""}
	case "pageup":          return {"PageUp", "PageUp", 33, ""}
	case "home":            return {"Home", "Home", 36, ""}
	case "end":             return {"End", "End", 35, ""}
	}
	if len(name) == 1 {
		c := name[0]
		up := c >= 'a' && c <= 'z' ? c - 32 : c
		code := (up >= 'A' && up <= 'Z') ? fmt.tprintf("Key%c", up) : ""
		return {name, code, int(up), name}
	}
	return {name, name, 0, ""}
}

// Our mods (1 shift, 2 ctrl, 4 alt, 8 cmd) -> CDP (1 alt, 2 ctrl, 4 meta, 8 shift).
ab_cdp_modifiers :: proc(mods: u8) -> int {
	m := 0
	if mods & 1 != 0 do m |= 8
	if mods & 2 != 0 do m |= 2
	if mods & 4 != 0 do m |= 1
	if mods & 8 != 0 do m |= 4
	return m
}

@(private = "file")
ab_key_down_params :: proc(k: Ab_Key, mods: u8) -> string {
	m := ab_cdp_modifiers(mods)
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, len(k.text) > 0 && (m | 8) == 8 ? `{"type":"keyDown","key":` : `{"type":"rawKeyDown","key":`)
	write_json_string(&sb, k.key)
	strings.write_string(&sb, `,"code":`)
	write_json_string(&sb, k.code)
	fmt.sbprintf(&sb, `,"windowsVirtualKeyCode":%d,"modifiers":%d`, k.vk, m)
	if len(k.text) > 0 && (m | 8) == 8 {
		strings.write_string(&sb, `,"text":`)
		write_json_string(&sb, k.text)
	}
	if ((mods & 8) != 0 || (mods & 2) != 0) && (mods & 4) == 0 {
		low := strings.to_lower(k.key, context.temp_allocator)
		cmd := ""
		if low == "a" && (mods & 1) == 0 { cmd = "selectAll" }
		else if low == "z" { cmd = (mods & 1) != 0 ? "redo" : "undo" }
		else if low == "b" && (mods & 1) == 0 { cmd = "toggleBold" }
		else if low == "i" && (mods & 1) == 0 { cmd = "toggleItalic" }
		else if low == "u" && (mods & 1) == 0 { cmd = "toggleUnderline" }
		if len(cmd) > 0 {
			fmt.sbprintf(&sb, `,"commands":[%q]`, cmd)
		}
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

@(private = "file")
ab_key_up_params :: proc(k: Ab_Key, mods: u8) -> string {
	m := ab_cdp_modifiers(mods)
	return fmt.tprintf(`{{"type":"keyUp","key":%q,"code":%q,"windowsVirtualKeyCode":%d,"modifiers":%d}}`, k.key, k.code, k.vk, m)
}

@(private = "file")
ab_press :: proc(t: ^Ab_Tab, name: string, mods: u8) -> string {
	k := ab_key_info(name)
	cmds := [2]Cdp_Cmd{
		{"Input.dispatchKeyEvent", ab_key_down_params(k, mods)},
		{"Input.dispatchKeyEvent", ab_key_up_params(k, mods)},
	}
	if _, ok := ab_call_batch(t, cmds[:]); !ok do return "key press failed"
	return ""
}

@(private = "file")
ab_click_at :: proc(t: ^Ab_Tab, x, y: f64, right, double: bool) -> string {
	btn := right ? "right" : "left"
	clicks := double ? 2 : 1
	cmds: [5]Cdp_Cmd
	n := 0
	cmds[n] = {"Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mouseMoved","x":%.1f,"y":%.1f}}`, x, y)}
	n += 1
	for c in 1 ..= clicks {
		cmds[n] = {"Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mousePressed","x":%.1f,"y":%.1f,"button":"%s","clickCount":%d}}`, x, y, btn, c)}
		n += 1
		cmds[n] = {"Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mouseReleased","x":%.1f,"y":%.1f,"button":"%s","clickCount":%d}}`, x, y, btn, c)}
		n += 1
	}
	if _, ok := ab_call_batch(t, cmds[:n]); !ok do return "click failed"
	return ""
}

// Fuses locate + optional act-time target guard + scrollIntoView + cursor bbox + fill preparation into ONE CDP eval!
@(private = "file")
ab_locate_and_prep_fill :: proc(
	t: ^Ab_Tab,
	target_js, label, mode_str, text: string,
	wait_ms := 1500,
	fast_path := Fast_Path_Mode.Off,
	ref_key := "",
) -> (status: string, err: string) {
	do_guard := fast_path != .Off && len(ref_key) > 0
	clean_ref := strings.trim_prefix(strings.trim_space(ref_key), "@")
	guard_t0 := time.tick_now()
	guard_prefix := ""
	shadow_suffix := ""
	if do_guard {
		fp_mode := fast_path == .Guard ? "guard" : "shadow"
		guard_prefix = fmt.tprintf(
			`const rk = %s; const gmode = %q; const fp = (window.__diriRefFp && window.__diriRefFp[rk]) || null; const gvw = Math.max(window.innerWidth || 1280, 1); const gvh = Math.max(window.innerHeight || 900, 1); const regStr = (r) => {{ const rw = Math.min(0.5, Math.max(0.12, (r ? r.width / gvw : 0.12) * 2)); const rh = Math.min(0.5, Math.max(0.12, (r ? r.height / gvh : 0.12) * 2)); const cx = r ? (r.left + r.width / 2) / gvw : (fp ? fp.x + fp.w / 2 : 0.5); const cy = r ? (r.top + r.height / 2) / gvh : (fp ? fp.y + fp.h / 2 : 0.5); const rx = Math.max(0, Math.min(1 - rw, cx - rw / 2)); const ry = Math.max(0, Math.min(1 - rh, cy - rh / 2)); return rx.toFixed(3) + ',' + ry.toFixed(3) + ',' + rw.toFixed(3) + ',' + rh.toFixed(3); }}; const gclean = (s) => (s || '').replace(/\s+/g, ' ').trim(); const gnorm = (s) => gclean(s).toLowerCase(); %s const elKind = (el) => {{ const r = el.getAttribute && el.getAttribute('role'); if (r) return r; const tg = el.tagName; if (tg === 'A') return 'link'; if (tg === 'BUTTON' || tg === 'SUMMARY') return 'button'; if (tg === 'SELECT') return 'select'; if (tg === 'TEXTAREA') return 'textbox'; if (tg === 'INPUT') {{ const ty = (el.type || 'text').toLowerCase(); if (ty === 'checkbox' || ty === 'radio') return ty; if (/^(submit|button|reset|image)$/.test(ty)) return 'button'; if (ty === 'search') return 'searchbox'; return 'textbox'; }} if (el.hasAttribute && el.hasAttribute('aria-checked')) return 'checkbox'; return el.isContentEditable ? 'textbox' : 'el'; }}; const elName = (el) => {{ let s = (el.getAttribute && el.getAttribute('aria-label')) || ''; if (!s && el.labels && el.labels.length) s = el.labels[0].innerText; if (!s && el.tagName !== 'INPUT' && el.tagName !== 'TEXTAREA' && el.tagName !== 'SELECT') s = el.innerText || el.textContent; if (!s && el.getAttribute) s = el.getAttribute('placeholder') || el.getAttribute('title') || el.getAttribute('data-tooltip') || el.getAttribute('alt') || ''; if (!gclean(s) && el.matches && el.matches(TG.ANY)) s = TG.near(el); if (!s && /^(INPUT|SELECT|TEXTAREA)$/.test(el.tagName)) s = el.getAttribute('name') || el.id || ''; if (!s && el.tagName === 'INPUT' && /^(submit|button|reset)$/i.test(el.type)) s = el.value; const cs = gclean(s); return cs.length > 100 ? cs.slice(0, 99) + '…' : cs; }}; const elShown = (el) => {{ if (!el || !el.isConnected) return false; const w = (el.ownerDocument && el.ownerDocument.defaultView) || window; const cs = w.getComputedStyle(el); if (cs.display === 'none' || cs.visibility === 'hidden' || cs.opacity === '0') return false; const rc = el.getBoundingClientRect(); return rc.width > 0 && rc.height > 0; }}; let gReason = '', gDetail = '', gReg = regStr(null); if (!e || !elShown(e)) {{ gReason = 'gone'; gDetail = e ? 'element is hidden or zero-size' : 'element removed from DOM'; }} else if (fp) {{ const r0 = e.getBoundingClientRect(); gReg = regStr(r0); const curTag = e.tagName || ''; const curRole = elKind(e); const curLbl = elName(e); const curW = r0.width / gvw, curH = r0.height / gvh; const sameScroll = Math.abs((window.scrollX || 0) - (fp.sx || 0)) < 2 && Math.abs((window.scrollY || 0) - (fp.sy || 0)) < 2; const curX = sameScroll ? (r0.left / gvw) : ((r0.left + (window.scrollX || 0)) / gvw); const curY = sameScroll ? (r0.top / gvh) : ((r0.top + (window.scrollY || 0)) / gvh); const expX = sameScroll ? fp.x : fp.dx; const expY = sameScroll ? fp.y : fp.dy; const pd = Math.max(Math.abs((curX + curW / 2) - (expX + fp.w / 2)), Math.abs((curY + curH / 2) - (expY + fp.h / 2))); const dwA = Math.abs(curW - fp.w), dhA = Math.abs(curH - fp.h); const sd = Math.max(dwA / Math.max(fp.w, 0.005), dhA / Math.max(fp.h, 0.005)); if ((fp.tag && curTag !== fp.tag) || (fp.role && curRole && curRole !== fp.role)) {{ gReason = 'role_changed'; gDetail = 'expected ' + fp.tag + '/' + fp.role + ', got ' + curTag + '/' + curRole; }} else if (gnorm(fp.label) && gnorm(curLbl) !== gnorm(fp.label)) {{ gReason = 'relabelled'; gDetail = 'label changed from ' + JSON.stringify(fp.label) + ' to ' + JSON.stringify(curLbl); }} else if (fp.w > 0.001 && fp.h > 0.001 && pd > 0.04) {{ gReason = 'moved'; gDetail = 'center shifted by ' + pd.toFixed(3); }} else if (fp.w > 0.001 && fp.h > 0.001 && sd > 0.35 && Math.max(dwA, dhA) > 0.015) {{ gReason = 'resized'; gDetail = 'size changed by ' + Math.round(sd * 100) + '%%'; }} else if (r0.bottom > 0 && r0.top < gvh && r0.right > 0 && r0.left < gvw) {{ const doc0 = e.ownerDocument || document; const hit = doc0.elementFromPoint(r0.left + r0.width / 2, r0.top + r0.height / 2); if (hit && hit !== e && !e.contains(hit) && !hit.contains(e)) {{ gReason = 'hit_test_mismatch'; gDetail = 'occluded by ' + (hit.tagName || 'EL') + (hit.id ? '#' + hit.id : ''); }} }} }} if (gReason && gmode === 'guard') return 'GUARD|' + gReason + '|' + gDetail.replace(/\|/g, '/') + '|' + gReg;`,
			ab_json_quote(clean_ref), fp_mode, AB_CONTROLS_JS,
		)
		shadow_suffix = ` + ((gReason && gmode === 'shadow') ? ('|SHADOW|' + gReason + '|' + gDetail.replace(/\|/g, '/') + '|' + gReg) : '')`
	}
	expr := fmt.tprintf(
		`(() => {{ const e = %s; %s if (!e) return 'missing'; const fin = (s) => s%s; const doc = e.ownerDocument || document; const win = doc.defaultView || window; e.scrollIntoView({{block:'center',inline:'center'}}); const r = e.getBoundingClientRect(); let ox = 0, oy = 0, cw = e.ownerDocument && e.ownerDocument.defaultView; while (cw && cw !== window && cw.frameElement) {{ const fe = cw.frameElement; const fr = fe.getBoundingClientRect(); ox += fr.left + (fe.clientLeft || 0); oy += fr.top + (fe.clientTop || 0); cw = cw.parent; }} const geom = (ox + r.left + r.width / 2) + ',' + (oy + r.top + r.height / 2) + ',' + r.width + ',' + r.height + ',' + innerWidth + ',' + innerHeight + ',' + (ox + r.left) + ',' + (oy + r.top); const md = %q; const val = %s; if (e.tagName === 'SELECT') {{ e.focus(); const o = [...e.options].find(o => o.value === val || o.text.trim() === val || o.text.trim().toLowerCase() === val.toLowerCase()); if (o) {{ e.value = o.value; e.dispatchEvent(new Event('input', {{bubbles:true}})); e.dispatchEvent(new Event('change', {{bubbles:true}})); return fin('done|' + geom); }} return fin('no-option|' + geom); }} const ty = e.tagName === 'INPUT' ? (e.type || 'text').toLowerCase() : ''; if (e.tagName === 'INPUT' && /^(date|time|datetime-local|month|week|range|color)$/.test(ty)) {{ e.focus({{preventScroll:true}}); const d = Object.getOwnPropertyDescriptor((win.HTMLInputElement || HTMLInputElement).prototype, 'value'); if (d && d.set) d.set.call(e, val); else e.value = val; e.dispatchEvent(new Event('input', {{bubbles:true}})); e.dispatchEvent(new Event('change', {{bubbles:true}})); return fin('done|' + geom); }} if (doc !== document && (e.tagName === 'INPUT' || e.tagName === 'TEXTAREA')) {{ e.focus({{preventScroll:true}}); const proto = e.tagName === 'TEXTAREA' ? (win.HTMLTextAreaElement || HTMLTextAreaElement).prototype : (win.HTMLInputElement || HTMLInputElement).prototype; const d = Object.getOwnPropertyDescriptor(proto, 'value'); const next = md === 'start' ? val + e.value : (md === 'end' ? e.value + val : val); if (d && d.set) d.set.call(e, next); else e.value = next; e.dispatchEvent(new Event('input', {{bubbles:true}})); e.dispatchEvent(new Event('change', {{bubbles:true}})); return fin('done|' + geom); }} if (e.isContentEditable) {{ const PRES = '.gmail_signature_prefix,.gmail_signature,[data-smartmail="gmail_signature"],.gmail_quote,.gmail_extra,.gmail_attr,blockquote.gmail_quote,blockquote[type="cite"],#AppleMailSignature,#Signature,#divRplyFwdMsg,.protonmail_signature_block,.protonmail_quote,[data-signature],[data-testid*="signature" i],[class*="email-signature" i],[class*="mail-signature" i]'; const isSep = (n) => {{ if (!n) return false; if (n.nodeType === 3) {{ const s = (n.data || '').replace(/\u00a0/g, ' ').trim(); return s === '' || s === '--'; }} if (n.nodeType === 1) {{ if (n.tagName === 'BR') return n.getAttribute('clear') === 'all'; if (n.matches && n.matches('.gmail_signature_prefix')) return true; const s = (n.textContent || '').replace(/\u00a0/g, ' ').trim(); if (s === '--' && !n.querySelector('img,a,input,textarea')) return true; }} return false; }}; const hit = e.querySelector(PRES); let b = (hit && hit !== e) ? hit : null; if (b) {{ while (b.parentNode && b.parentNode !== e) {{ let hb = false; for (let p = b.previousSibling; p; p = p.previousSibling) {{ if (!isSep(p) && !(p.nodeType === 1 && p.tagName === 'BR')) {{ hb = true; break; }} }} if (hb) break; b = b.parentNode; }} while (b.previousSibling && isSep(b.previousSibling)) b = b.previousSibling; }} const inside = doc.activeElement === e || (doc.activeElement && e.contains(doc.activeElement)); if (!inside) e.focus({{preventScroll:true}}); const sl = win.getSelection(); if (b && sl) {{ const beforeB = (nd) => nd && nd !== b && !(b.contains && b.contains(nd)) && !!(nd.compareDocumentPosition(b) & 4); if (md === 'replace') {{ const del = doc.createRange(); del.setStart(e, 0); del.setEndBefore(b); del.deleteContents(); const slot = doc.createElement('div'); slot.appendChild(doc.createElement('br')); b.parentNode.insertBefore(slot, b); if (!(b.nodeType === 1 && b.tagName === 'BR')) {{ const gap = doc.createElement('div'); gap.setAttribute('data-diri-sig-gap', '1'); gap.appendChild(doc.createElement('br')); b.parentNode.insertBefore(gap, b); }} const r = doc.createRange(); r.setStart(slot, 0); r.collapse(true); sl.removeAllRanges(); sl.addRange(r); return fin('preserved|' + geom); }} if (md === 'insert' && sl.rangeCount > 0 && sl.anchorNode && e.contains(sl.anchorNode) && beforeB(sl.anchorNode)) return fin('preserved|' + geom); if (md === 'start') {{ const r = doc.createRange(); if (e.firstChild && e.firstChild !== b && beforeB(e.firstChild)) r.setStart(e.firstChild, 0); else {{ const slot = doc.createElement('div'); slot.appendChild(doc.createElement('br')); e.insertBefore(slot, e.firstChild || b); r.setStart(slot, 0); }} r.collapse(true); sl.removeAllRanges(); sl.addRange(r); return fin('preserved|' + geom); }} let an = b.previousSibling; while (an && an.nodeType === 1 && an.getAttribute && an.getAttribute('data-diri-sig-gap') === '1') an = an.previousSibling; const r = doc.createRange(); if (an && beforeB(an)) {{ if (an.nodeType === 3) r.setStart(an, an.data.length); else {{ r.selectNodeContents(an); r.collapse(false); }} }} else {{ const slot = doc.createElement('div'); slot.appendChild(doc.createElement('br')); b.parentNode.insertBefore(slot, b); r.setStart(slot, 0); }} r.collapse(true); sl.removeAllRanges(); sl.addRange(r); return fin('preserved|' + geom); }} }} if (md === 'replace') {{ e.focus(); if (e.select) e.select(); else doc.execCommand('selectAll'); return fin('ok|' + geom); }} if (e.tagName === 'INPUT' || e.tagName === 'TEXTAREA') {{ if (doc.activeElement !== e) e.focus({{preventScroll:true}}); const n = e.value.length; if (md === 'start') {{ try {{ e.setSelectionRange(0, 0); }} catch {{}} }} else if (md === 'end') {{ try {{ e.setSelectionRange(n, n); }} catch {{}} }} }} else if (e.isContentEditable) {{ const inside = doc.activeElement === e || (doc.activeElement && e.contains(doc.activeElement)); if (!inside) e.focus({{preventScroll:true}}); const sl = win.getSelection(); if (sl && !(md === 'insert' && sl.rangeCount > 0 && sl.anchorNode && e.contains(sl.anchorNode))) {{ const r = doc.createRange(); r.selectNodeContents(e); r.collapse(md === 'start'); sl.removeAllRanges(); sl.addRange(r); }} }} return fin('ok|' + geom); }})()`,
		target_js, guard_prefix, shadow_suffix, mode_str, ab_json_quote(text),
	)
	start := time.tick_now()
	for {
		v, ok := ab_eval(t, expr)
		if !ok do return "", "page is loading; try again"
		if do_guard && strings.has_prefix(v, "GUARD|") {
			g_ab_guard.checks += 1
			g_ab_guard.total_ms += time.duration_milliseconds(time.tick_since(guard_t0))
			gparts := strings.split(v, "|", context.temp_allocator)
			reason := len(gparts) >= 2 ? gparts[1] : "gone"
			detail := len(gparts) >= 3 ? gparts[2] : "target changed"
			region := len(gparts) >= 4 ? gparts[3] : ""
			g_ab_guard.refused = true
			g_ab_guard.reason = strings.clone(reason, context.temp_allocator)
			g_ab_guard.ref_label = strings.clone(label, context.temp_allocator)
			g_ab_guard.detail = strings.clone(detail, context.temp_allocator)
			g_ab_guard.region = strings.clone(region, context.temp_allocator)
			return "", fmt.tprintf("target_changed (%s) %s: %s", reason, label, detail)
		}
		if v != "missing" {
			payload := v
			if do_guard {
				g_ab_guard.checks += 1
				g_ab_guard.total_ms += time.duration_milliseconds(time.tick_since(guard_t0))
				if sp := strings.index(v, "|SHADOW|"); sp >= 0 {
					payload = v[:sp]
					sparts := strings.split(v[sp + len("|SHADOW|"):], "|", context.temp_allocator)
					g_ab_guard.shadow_drifted = true
					g_ab_guard.reason = strings.clone(len(sparts) >= 1 ? sparts[0] : "changed", context.temp_allocator)
					g_ab_guard.ref_label = strings.clone(label, context.temp_allocator)
					g_ab_guard.detail = strings.clone(len(sparts) >= 2 ? sparts[1] : "", context.temp_allocator)
					g_ab_guard.region = strings.clone(len(sparts) >= 3 ? sparts[2] : "", context.temp_allocator)
				}
			}
			bar := strings.index_byte(payload, '|')
			if bar < 0 do return payload, ""
			st := payload[:bar]
			parts := strings.split(payload[bar + 1:], ",", context.temp_allocator)
			if len(parts) >= 6 {
				x := strconv.parse_f64(parts[0]) or_else 0
				y := strconv.parse_f64(parts[1]) or_else 0
				w := strconv.parse_f64(parts[2]) or_else 0
				h := strconv.parse_f64(parts[3]) or_else 0
				vw := max(strconv.parse_f64(parts[4]) or_else 1280, 1)
				vh := max(strconv.parse_f64(parts[5]) or_else 900, 1)
				rx := len(parts) >= 8 ? (strconv.parse_f64(parts[6]) or_else (x - w * 0.5)) : (x - w * 0.5)
				ry := len(parts) >= 8 ? (strconv.parse_f64(parts[7]) or_else (y - h * 0.5)) : (y - h * 0.5)
				trect := Rect{x = f32(rx / vw), y = f32(ry / vh), w = f32(w / vw), h = f32(h / vh)}
				ab_cursor(t, .Fill, x / vw, y / vh, label, trect)
			}
			return st, ""
		}
		if wait_ms <= 0 || int(time.duration_milliseconds(time.tick_since(start))) >= wait_ms {
			return "", fmt.tprintf("%s is not on the page any more; observe again", label)
		}
		time.sleep(15 * time.Millisecond)
	}
}

AB_SCENE_NODES_JS :: `(() => {
  const vw = Math.max(window.innerWidth || 1280, 1);
  const vh = Math.max(window.innerHeight || 900, 1);
  const INTER = 'a[href],button,input:not([type=hidden]),select,textarea,summary,[role=button],[role=link],[role=tab],[role=checkbox],[role=radio],[role=menuitem],[role=option],[role=switch],[role=combobox],[role=textbox],[role=searchbox],[role=gridcell],[role=columnheader],[contenteditable=""],[contenteditable=true],[draggable=true],[data-diri-ref]';
  const SKIP = {SCRIPT:1,STYLE:1,NOSCRIPT:1,TEMPLATE:1,HEAD:1,META:1,LINK:1,SVG:1,PATH:1,DEFS:1};
  const clean = (s) => (s || '').replace(/\s+/g, ' ').trim();
  const shown = (e) => {
    if (!e || e.id === '__diri_cursor' || e.id === '__diri_cua_cursor' || e.id === '__diri_som') return false;
    const w = (e.ownerDocument && e.ownerDocument.defaultView) || window;
    const cs = w.getComputedStyle(e);
    if (cs.display === 'none' || cs.visibility === 'hidden' || cs.opacity === '0') return false;
    const r = e.getBoundingClientRect();
    return r.width > 1 && r.height > 1 && r.bottom > 0 && r.right > 0 && r.top < vh * 1.2 && r.left < vw * 1.2;
  };
  const kind = (e) => {
    const r = e.getAttribute && e.getAttribute('role');
    if (r) return r.toLowerCase();
    const t = e.tagName;
    if (t === 'A') return 'link';
    if (t === 'BUTTON' || t === 'SUMMARY') return 'button';
    if (t === 'SELECT') return 'select';
    if (t === 'TEXTAREA') return 'textbox';
    if (t === 'INPUT') {
      const ty = (e.type || 'text').toLowerCase();
      if (ty === 'checkbox' || ty === 'radio') return ty;
      if (/^(submit|button|reset|image)$/.test(ty)) return 'button';
      return 'textbox';
    }
    if (t === 'IMG') return 'image';
    if (t === 'TR') return 'row';
    if (t === 'TD' || t === 'TH') return 'cell';
    return e.isContentEditable ? 'textbox' : 'text';
  };
  const lbl = (e) => {
    const a = clean(e.getAttribute && (e.getAttribute('aria-label') || e.getAttribute('title') || e.getAttribute('alt') || e.getAttribute('data-icon') || e.getAttribute('placeholder') || e.getAttribute('name')));
    if (a) return a.slice(0, 120);
    if (e.labels && e.labels[0]) { const lt = clean(e.labels[0].innerText); if (lt) return lt.slice(0, 120); }
    if (e.tagName !== 'INPUT' && e.tagName !== 'TEXTAREA' && e.tagName !== 'SELECT') {
      const tx = clean(e.innerText || e.textContent);
      if (tx) return tx.slice(0, 120);
    }
    return '';
  };
  let nextN = window.__diriRefN || 0;
  const ensureRef = (e) => {
    let r = e.getAttribute && e.getAttribute('data-diri-ref');
    if (!r) { nextN += 1; r = 'e' + nextN; try { e.setAttribute('data-diri-ref', r); } catch {} }
    return r;
  };
  const out = [];
  const seen = new WeakSet();
  const scan = (root, ox, oy) => {
    if (!root || out.length >= 420) return;
    for (const el of root.querySelectorAll('*')) {
      if (out.length >= 420) break;
      if (seen.has(el) || SKIP[el.tagName] || !shown(el)) continue;
      const isInter = !!(el.matches && el.matches(INTER));
      const isLeafText = !isInter && (el.childElementCount === 0 || /^(H[1-6]|LABEL|SPAN|P|TD|TH|LI|DT|DD|FIGCAPTION|SECTION|ARTICLE|DIALOG)$/.test(el.tagName) && el.childElementCount <= 4);
      const isContainer = !isInter && (el.getAttribute('role') === 'dialog' || el.getAttribute('role') === 'region' || el.getAttribute('aria-modal') === 'true' || el.hasAttribute('data-col') || el.hasAttribute('data-droppable') || el.hasAttribute('data-lane') || el.tagName === 'DIALOG' || (el.classList && (el.classList.contains('col') || el.classList.contains('column') || el.classList.contains('lane') || el.classList.contains('droppable'))));
      if (isInter || isLeafText || isContainer) {
        const l = isContainer ? clean(el.getAttribute('aria-label') || el.getAttribute('data-col') || (el.querySelector && el.querySelector('h1,h2,h3,h4,strong,[data-col-title]') && el.querySelector('h1,h2,h3,h4,strong,[data-col-title]').innerText) || '') : lbl(el);
        const val = (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') ? clean(String(el.value || '')).slice(0, 80) : '';
        if (isInter || l.length > 0) {
          seen.add(el);
          const r = el.getBoundingClientRect();
          const ref = isInter ? ensureRef(el) : (el.getAttribute('data-diri-ref') || '');
          out.push({ref, role: kind(el), label: l, value: val, x: +((ox + r.left) / vw).toFixed(4), y: +((oy + r.top) / vh).toFixed(4), w: +(r.width / vw).toFixed(4), h: +(r.height / vh).toFixed(4), i: isInter});
        }
      }
      if (el.shadowRoot) scan(el.shadowRoot, ox, oy);
      if (el.tagName === 'IFRAME') {
        try {
          if (el.contentDocument) {
            const fr = el.getBoundingClientRect();
            scan(el.contentDocument, ox + fr.left + (el.clientLeft || 0), oy + fr.top + (el.clientTop || 0));
          }
        } catch {}
      }
    }
  };
  scan(document, 0, 0);
  window.__diriRefN = nextN;
  return JSON.stringify(out);
})()`

ab_capture_scene_graph :: proc(t: ^Ab_Tab, allocator := context.temp_allocator) -> (Scene_Graph, bool) {
	raw, ok := ab_eval(t, AB_SCENE_NODES_JS)
	if !ok || len(raw) == 0 do return {}, false
	return scene_graph_from_dom_nodes_json(t.surface_id, raw, allocator)
}

ab_find_spatial :: proc(surface_id: string, q: Scene_Query, allocator := context.allocator) -> (text: string, err: string) {
	t := ab_tab_for_surface(surface_id)
	if t == nil do return "", fmt.aprintf("browser tab %s is gone; open it again", surface_id, allocator = allocator)
	g, ok := ab_capture_scene_graph(t, context.temp_allocator)
	if !ok do return "", strings.clone("could not build browser DOM scene graph", allocator)
	matches := scene_graph_query_all(&g, q, 8, context.temp_allocator)
	return scene_format_find_results(surface_id, matches, q, allocator), ""
}

@(private = "file")
ab_resolve_spatial_ref :: proc(
	t: ^Ab_Tab,
	role, name: string,
	nth: int,
	spatial: Spatial_Anchor,
	legacy_anchor := "",
	legacy_relation := "",
	target_kind := "",
) -> (sref: string, match: Scene_Match, ok: bool, err: string) {
	g, gok := ab_capture_scene_graph(t, context.temp_allocator)
	if !gok do return "", {}, false, "could not build browser DOM scene graph"
	q := Scene_Query{
		role            = role,
		name            = name,
		nth             = nth,
		spatial         = spatial,
		legacy_anchor   = legacy_anchor,
		legacy_relation = legacy_relation,
		target_kind     = target_kind,
	}
	m, mok := scene_graph_query(&g, q)
	if !mok {
		return "", {}, false, fmt.tprintf("no browser spatial target matched role=%q name=%q icon=%q", role, name, spatial.icon)
	}
	return m.node.sref, m, true, ""
}

// Executes one step. Input goes through CDP Input.* (trusted events) into
// the headless tab: no window, cursor or focus on the user's desktop moves.
ab_exec :: proc(t: ^Ab_Tab, act: Action, is_last := false, fast_path := Fast_Path_Mode.Off) -> string {
	switch a in act {
	case Act_Click:
		ref, has_ref := ab_ref_or_err(a.sref, a.ref)
		if !has_ref && (spatial_anchor_active(a.spatial) || (len(a.anchor) > 0 && len(a.relation) > 0)) {
			sr, sm, sok, serr := ab_resolve_spatial_ref(t, a.role, a.name, a.nth, a.spatial, a.anchor, a.relation, a.target_kind)
			if !sok do return serr
			if len(sr) > 0 {
				ref = sr
				has_ref = true
			} else {
				dims, _ := ab_eval(t, `innerWidth + ',' + innerHeight`)
				parts := strings.split(dims, ",", context.temp_allocator)
				w := len(parts) == 2 ? (strconv.parse_f64(parts[0]) or_else 1280) : 1280
				h := len(parts) == 2 ? (strconv.parse_f64(parts[1]) or_else 900) : 900
				if e := ab_click_at(t, f64(sm.node.center_x) * w, f64(sm.node.center_y) * h, a.right, a.double); len(e) > 0 do return e
				if !is_last do ab_settle(t, 1500, 15)
				return ""
			}
		}
		has_sem := !has_ref && (len(a.role) > 0 || len(a.name) > 0)
		if has_ref {
			if fidx, lref, is_xf := ab_parse_frame_ref(ref); is_xf {
				xf := ab_xframe_find(t, fidx)
				if xf == nil do return fmt.tprintf("@%s frame not available; observe again", ref)
				v, ok := ab_xframe_eval(t, xf, fmt.tprintf(`(() => {{ const e = %s; if (!e) return 'missing'; e.scrollIntoView({{block:'center'}}); e.focus(); e.click(); return 'ok'; }})()`, ab_ref_js(lref)))
				if !ok || v == "missing" do return fmt.tprintf("@%s is not on the page any more; observe again", ref)
				if !is_last do ab_settle(t, 500, 15)
				return ""
			}
		}
		if !has_ref && !has_sem {
			dims, _ := ab_eval(t, `innerWidth + ',' + innerHeight`)
			parts := strings.split(dims, ",", context.temp_allocator)
			w := len(parts) == 2 ? (strconv.parse_f64(parts[0]) or_else 1280) : 1280
			h := len(parts) == 2 ? (strconv.parse_f64(parts[1]) or_else 900) : 900
			cx := f64(a.x) > 1.0 ? f64(a.x) : f64(a.x) * w
			cy := f64(a.y) > 1.0 ? f64(a.y) : f64(a.y) * h
			return ab_click_at(t, cx, cy, a.right, a.double)
		}
		target_js := has_ref ? ab_ref_js(ref) : ab_semantic_js(a.role, a.name, a.nth)
		lbl := has_ref ? fmt.tprintf("@%s", strings.trim_prefix(ref, "@")) : fmt.tprintf("%s %q", a.role, a.name)
		// If cross-origin frames are attached, probe top doc once (0 ms wait) then immediately try xframes!
		probe_ms := (has_sem && len(t.xframes) > 0) ? 0 : 1500
		x, y, lerr := ab_locate_expr(t, target_js, lbl, .Click, probe_ms, fast_path, has_ref ? ref : "")
		if lerr == "zero-size" {
			_, _ = ab_eval(t, fmt.tprintf(`(() => {{ const e = %s; if (e) e.click(); return ''; }})()`, target_js))
			return ""
		}
		if len(lerr) > 0 && has_sem && len(t.xframes) > 0 {
			for &xf in t.xframes {
				v, ok := ab_xframe_eval(t, &xf, fmt.tprintf(`(() => {{ const e = %s; if (!e) return 'missing'; e.scrollIntoView({{block:'center'}}); e.focus(); e.click(); return 'ok'; }})()`, target_js))
				if ok && v == "ok" {
					if !is_last do ab_settle(t, 500, 15)
					return ""
				}
			}
			// Not in top doc or xframes yet: wait briefly in case an async modal/control is mounting.
			x, y, lerr = ab_locate_expr(t, target_js, lbl, .Click, 1200)
			if lerr == "zero-size" {
				_, _ = ab_eval(t, fmt.tprintf(`(() => {{ const e = %s; if (e) e.click(); return ''; }})()`, target_js))
				return ""
			}
		}
		if len(lerr) > 0 do return lerr
		if e := ab_click_at(t, x, y, a.right, a.double); len(e) > 0 do return e
		if !is_last do ab_settle(t, 1500, 15)
		return ""

	case Act_Fill:
		ref, has_ref := ab_ref_or_err(a.sref, a.ref)
		if !has_ref && spatial_anchor_active(a.spatial) {
			sr, _, sok, serr := ab_resolve_spatial_ref(t, a.role, a.name, a.nth, a.spatial)
			if !sok do return serr
			if len(sr) > 0 {
				ref = sr
				has_ref = true
			}
		}
		has_sem := !has_ref && (len(a.role) > 0 || len(a.name) > 0)
		mode_str := "replace"
		switch a.mode {
		case .Replace: mode_str = "replace"
		case .Insert:  mode_str = "insert"
		case .Start:   mode_str = "start"
		case .End:     mode_str = "end"
		}
		if has_ref {
			if fidx, lref, is_xf := ab_parse_frame_ref(ref); is_xf {
				xf := ab_xframe_find(t, fidx)
				if xf == nil do return fmt.tprintf("@%s frame not available; observe again", ref)
				v, ok := ab_xframe_eval(t, xf, fmt.tprintf(
					`(() => {{ const e = %s; if (!e) return 'missing'; e.focus(); const val = %s; if (e.tagName === 'INPUT' || e.tagName === 'TEXTAREA') {{ const proto = e.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype; const d = Object.getOwnPropertyDescriptor(proto, 'value'); const next = %q === 'start' ? val + e.value : (%q === 'end' ? e.value + val : val); if (d && d.set) d.set.call(e, next); else e.value = next; e.dispatchEvent(new Event('input', {{bubbles:true}})); e.dispatchEvent(new Event('change', {{bubbles:true}})); return 'ok'; }} return 'ok'; }})()`,
					ab_ref_js(lref), ab_json_quote(a.text), mode_str, mode_str,
				))
				if !ok || v == "missing" do return fmt.tprintf("@%s is not on the page any more; observe again", ref)
				return ""
			}
		}
		if has_ref || has_sem {
			target_js := has_ref ? ab_ref_js(ref) : ab_semantic_js(a.role, a.name, a.nth)
			lbl := has_ref ? fmt.tprintf("@%s", strings.trim_prefix(ref, "@")) : fmt.tprintf("%s %q", a.role, a.name)
			probe_ms := (has_sem && len(t.xframes) > 0) ? 0 : 1500
			if len(a.select_text) > 0 {
				_, _, lerr := ab_locate_expr(t, target_js, lbl, .Fill, probe_ms, fast_path, has_ref ? ref : "")
				if len(lerr) > 0 && lerr != "zero-size" {
					if has_sem && len(t.xframes) > 0 {
						_, _, lerr = ab_locate_expr(t, target_js, lbl, .Fill, 1200, fast_path, has_ref ? ref : "")
					}
					if len(lerr) > 0 && lerr != "zero-size" do return lerr
				}
				sel_js := fmt.tprintf(
					`((el, needle, wantNth) => {{ if (!el) return 'missing'; const doc = el.ownerDocument || document; const win = doc.defaultView || window; el.scrollIntoView({{block:'center'}}); el.focus({{preventScroll:true}}); if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') {{ const v = String(el.value || ''); let pos = -1, from = 0; for (let k = 0; k <= wantNth; k++) {{ pos = v.indexOf(needle, from); if (pos < 0) return 'not-found'; from = pos + needle.length; }} try {{ el.setSelectionRange(pos, pos + needle.length); }} catch {{}} return 'selected'; }} if (el.isContentEditable) {{ const tw = doc.createTreeWalker(el, NodeFilter.SHOW_TEXT); const segs = []; let full = '', nd; while ((nd = tw.nextNode())) {{ const st = nd.data || ''; if (!st.length) continue; segs.push({{node:nd, start:full.length, end:full.length + st.length}}); full += st; }} let pos = -1, from = 0; for (let k = 0; k <= wantNth; k++) {{ pos = full.indexOf(needle, from); if (pos < 0) return 'not-found'; from = pos + needle.length; }} const endPos = pos + needle.length; let sn = null, so = 0, en = null, eo = 0; for (const sg of segs) {{ if (!sn && pos >= sg.start && pos < sg.end) {{ sn = sg.node; so = pos - sg.start; }} if (endPos > sg.start && endPos <= sg.end) {{ en = sg.node; eo = endPos - sg.start; break; }} }} const sl = win.getSelection(); if (!sn || !en || !sl) return 'not-found'; const r = doc.createRange(); r.setStart(sn, so); r.setEnd(en, eo); sl.removeAllRanges(); sl.addRange(r); return 'selected'; }} return 'not-found'; }})(%s, %s, %d)`,
					target_js, ab_json_quote(a.select_text), a.nth,
				)
				sv, sok := ab_eval(t, sel_js)
				if !sok do return "page is loading; try again"
				if sv == "missing" do return fmt.tprintf("%s is not on the page any more; observe again", lbl)
				if sv != "selected" do return fmt.tprintf("select_text %q not found", a.select_text)
				if len(a.text) > 0 {
					if a.submit {
						k := ab_key_info("Enter")
						cmds := [3]Cdp_Cmd{
							{"Input.insertText", fmt.tprintf(`{{"text":%s}}`, ab_json_quote(a.text))},
							{"Input.dispatchKeyEvent", ab_key_down_params(k, 0)},
							{"Input.dispatchKeyEvent", ab_key_up_params(k, 0)},
						}
						if _, iok := ab_call_batch(t, cmds[:]); !iok do return "fill failed"
						return ""
					}
					if _, iok := ab_call(t, "Input.insertText", fmt.tprintf(`{{"text":%s}}`, ab_json_quote(a.text))); !iok do return "fill failed"
				}
				if a.submit do return ab_press(t, "Enter", 0)
				return ""
			}
			// Fused locate + optional guard + scrollIntoView + cursor bbox + prep in ONE CDP round-trip!
			v, lerr := ab_locate_and_prep_fill(t, target_js, lbl, mode_str, a.text, probe_ms, fast_path, has_ref ? ref : "")
			if len(lerr) > 0 {
				if has_sem && len(t.xframes) > 0 {
					for &xf in t.xframes {
						xv, xok := ab_xframe_eval(t, &xf, fmt.tprintf(
							`(() => {{ const e = %s; if (!e) return 'missing'; e.focus(); const val = %s; if (e.tagName === 'INPUT' || e.tagName === 'TEXTAREA') {{ const proto = e.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype; const d = Object.getOwnPropertyDescriptor(proto, 'value'); const next = %q === 'start' ? val + e.value : (%q === 'end' ? e.value + val : val); if (d && d.set) d.set.call(e, next); else e.value = next; e.dispatchEvent(new Event('input', {{bubbles:true}})); e.dispatchEvent(new Event('change', {{bubbles:true}})); return 'ok'; }} return 'ok'; }})()`,
							target_js, ab_json_quote(a.text), mode_str, mode_str,
						))
						if xok && xv == "ok" do return ""
					}
					v, lerr = ab_locate_and_prep_fill(t, target_js, lbl, mode_str, a.text, 1200)
				}
				if len(lerr) > 0 do return lerr
			}
			if v == "no-option" do return fmt.tprintf("no option %q", a.text)
			if v == "done" {
				if a.submit do return ab_press(t, "Enter", 0)
				return ""
			}
			if v == "preserved" && len(a.text) == 0 {
				if a.submit do return ab_press(t, "Enter", 0)
				return ""
			}
		} else if len(a.select_text) > 0 {
			sel_js := fmt.tprintf(
				`((el, needle, wantNth) => {{ if (!el) return 'missing'; const doc = el.ownerDocument || document; const win = doc.defaultView || window; el.focus({{preventScroll:true}}); if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') {{ const v = String(el.value || ''); let pos = -1, from = 0; for (let k = 0; k <= wantNth; k++) {{ pos = v.indexOf(needle, from); if (pos < 0) return 'not-found'; from = pos + needle.length; }} try {{ el.setSelectionRange(pos, pos + needle.length); }} catch {{}} return 'selected'; }} if (el.isContentEditable) {{ const tw = doc.createTreeWalker(el, NodeFilter.SHOW_TEXT); const segs = []; let full = '', nd; while ((nd = tw.nextNode())) {{ const st = nd.data || ''; if (!st.length) continue; segs.push({{node:nd, start:full.length, end:full.length + st.length}}); full += st; }} let pos = -1, from = 0; for (let k = 0; k <= wantNth; k++) {{ pos = full.indexOf(needle, from); if (pos < 0) return 'not-found'; from = pos + needle.length; }} const endPos = pos + needle.length; let sn = null, so = 0, en = null, eo = 0; for (const sg of segs) {{ if (!sn && pos >= sg.start && pos < sg.end) {{ sn = sg.node; so = pos - sg.start; }} if (endPos > sg.start && endPos <= sg.end) {{ en = sg.node; eo = endPos - sg.start; break; }} }} const sl = win.getSelection(); if (!sn || !en || !sl) return 'not-found'; const r = doc.createRange(); r.setStart(sn, so); r.setEnd(en, eo); sl.removeAllRanges(); sl.addRange(r); return 'selected'; }} return 'not-found'; }})(document.activeElement, %s, %d)`,
				ab_json_quote(a.select_text), a.nth,
			)
			sv, sok := ab_eval(t, sel_js)
			if !sok do return "page is loading; try again"
			if sv == "missing" do return "nothing is focused"
			if sv != "selected" do return fmt.tprintf("select_text %q not found", a.select_text)
			if len(a.text) > 0 {
				if _, iok := ab_call(t, "Input.insertText", fmt.tprintf(`{{"text":%s}}`, ab_json_quote(a.text))); !iok do return "fill failed"
			}
			if a.submit do return ab_press(t, "Enter", 0)
			return ""
		} else if a.mode == .Start || a.mode == .End {
			_, _ = ab_eval(t, fmt.tprintf(
				`(() => {{ const e = document.activeElement; if (!e) return ''; const md = %q; if (e.tagName === 'INPUT' || e.tagName === 'TEXTAREA') {{ const n = e.value.length; try {{ e.setSelectionRange(md === 'start' ? 0 : n, md === 'start' ? 0 : n); }} catch {{}} }} else if (e.isContentEditable) {{ const sl = window.getSelection(); if (sl) {{ const r = document.createRange(); r.selectNodeContents(e); r.collapse(md === 'start'); sl.removeAllRanges(); sl.addRange(r); }} }} return ''; }})()`,
				mode_str,
			))
		}
		if len(a.text) == 0 {
			if a.mode == .Replace {
				bcmds := [2]Cdp_Cmd{
					{"Input.dispatchKeyEvent", `{"type":"rawKeyDown","key":"Backspace","code":"Backspace","windowsVirtualKeyCode":8}`},
					{"Input.dispatchKeyEvent", `{"type":"keyUp","key":"Backspace","code":"Backspace","windowsVirtualKeyCode":8}`},
				}
				if _, ok := ab_call_batch(t, bcmds[:]); !ok do return "fill failed"
			}
		} else {
			is_chat := false
			if strings.contains(a.text, "\n") {
				if a.submit {
					is_chat = true
				} else {
					cv, _ := ab_eval(t, `(() => { const e = document.activeElement; if (!e) return ''; if (e.getAttribute && e.getAttribute('enterkeyhint') === 'send') return 'yes'; const s = ((e.getAttribute && e.getAttribute('aria-label')) || '') + ' ' + ((e.getAttribute && e.getAttribute('placeholder')) || '') + ' ' + ((e.getAttribute && e.getAttribute('data-qa')) || '') + ' ' + (e.id || '') + ' ' + (e.className || ''); if (/\b(message|chat|reply|prompt|comment|channel|dm|thread|slack|discord|composer)\b/i.test(s) && !/message body/i.test((e.getAttribute && e.getAttribute('aria-label')) || '')) return 'yes'; return ''; })()`)
					is_chat = (cv == "yes")
				}
			}
			if is_chat && strings.contains(a.text, "\n") {
				lines := strings.split(a.text, "\n", context.temp_allocator)
				for ln, idx in lines {
					if len(ln) > 0 {
						if _, ok := ab_call(t, "Input.insertText", fmt.tprintf(`{{"text":%s}}`, ab_json_quote(ln))); !ok do return "fill failed"
					}
					if idx + 1 < len(lines) {
						if perr := ab_press(t, "Enter", 1); len(perr) > 0 do return perr
					}
				}
			} else if a.submit {
				k := ab_key_info("Enter")
				cmds := [3]Cdp_Cmd{
					{"Input.insertText", fmt.tprintf(`{{"text":%s}}`, ab_json_quote(a.text))},
					{"Input.dispatchKeyEvent", ab_key_down_params(k, 0)},
					{"Input.dispatchKeyEvent", ab_key_up_params(k, 0)},
				}
				if _, ok := ab_call_batch(t, cmds[:]); !ok do return "fill failed"
				return ""
			} else {
				if _, ok := ab_call(t, "Input.insertText", fmt.tprintf(`{{"text":%s}}`, ab_json_quote(a.text))); !ok do return "fill failed"
			}
		}
		if a.submit do return ab_press(t, "Enter", 0)
		return ""

	case Act_Key:
		if strings.to_lower(a.key, context.temp_allocator) == "c" && ((a.mods & 8) != 0 || (a.mods & 2) != 0) && (a.mods & 5) == 0 {
			copied, cok := ab_eval(t, `(() => { const t = document.activeElement || document.body; let txt = ''; if (t && (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA')) { const s = t.selectionStart ?? 0, en = t.selectionEnd ?? 0; if (en > s) txt = t.value.slice(s, en); } else { const sl = window.getSelection && window.getSelection(); if (sl) txt = sl.toString(); } try { const dt = new DataTransfer(); if (txt) dt.setData('text/plain', txt); t.dispatchEvent(new ClipboardEvent('copy', {bubbles:true,cancelable:true,composed:true,clipboardData:dt})); const fromDt = dt.getData('text/plain'); if (fromDt) txt = fromDt; } catch {} return txt; })()`)
			if cok && len(copied) > 0 {
				_ = cua_clipboard_write(copied)
				return ""
			}
		}
		if strings.to_lower(a.key, context.temp_allocator) == "v" && ((a.mods & 8) != 0 || (a.mods & 2) != 0) && (a.mods & 4) == 0 {
			clip_text, clip_html := cua_clipboard_read(context.temp_allocator)
			plain_only := (a.mods & 1) != 0
			if plain_only do clip_html = ""
			if len(clip_text) > 0 || len(clip_html) > 0 {
				res, _ := ab_eval(t, fmt.tprintf(
					`(() => {{ const t = document.activeElement || document.body; const txt = %s; const html = %s; let prevented = false; try {{ const dt = new DataTransfer(); if (txt) dt.setData('text/plain', txt); if (html) dt.setData('text/html', html); prevented = !t.dispatchEvent(new ClipboardEvent('paste', {{bubbles:true,cancelable:true,composed:true,clipboardData:dt}})); }} catch {{}} if (prevented) return 'done'; if (t && t.isContentEditable && html && document.execCommand('insertHTML', false, html)) return 'done'; return 'insert'; }})()`,
					ab_json_quote(clip_text), ab_json_quote(clip_html),
				))
				if res != "done" && len(clip_text) > 0 {
					if _, ok := ab_call(t, "Input.insertText", fmt.tprintf(`{{"text":%s}}`, ab_json_quote(clip_text))); !ok do return "paste failed"
				}
				return ""
			}
		}
		return ab_press(t, a.key, a.mods)

	case Act_Scroll:
		dy := a.dy != 0 ? a.dy : (a.dx == 0 ? f32(600) : f32(0))
		ref, has_ref := ab_ref_or_err(a.sref, a.ref)
		target := has_ref ? ab_ref_js(ref) : "null"
		_, _ = ab_eval(t, fmt.tprintf(
			`new Promise((res) => {{ const dx = %.0f, dy = %.0f; const start = %s; const canS = (el) => {{ if (!el || el === document.body || el === document.documentElement) return false; const cs = getComputedStyle(el); return (dy !== 0 && /^(auto|scroll|overlay)$/.test(cs.overflowY) && el.scrollHeight > el.clientHeight + 2) || (dx !== 0 && /^(auto|scroll|overlay)$/.test(cs.overflowX) && el.scrollWidth > el.clientWidth + 2); }}; let sc = null; if (start) {{ let c = start; for (let g = 0; g < 32 && c; g++) {{ if (canS(c)) {{ sc = c; break; }} c = c.parentElement || (c.getRootNode && c.getRootNode().host) || null; }} if (!sc) sc = start; }} else {{ const se = document.scrollingElement || document.documentElement; if (se && ((dy > 0 && se.scrollTop + se.clientHeight < se.scrollHeight - 1) || (dy < 0 && se.scrollTop > 1))) {{ sc = window; }} else {{ let best = null, bs = 0; for (const el of document.querySelectorAll('*')) {{ if (canS(el)) {{ const r = el.getBoundingClientRect(); const ar = r.width * r.height; if (ar > 4000 && ar > bs) {{ bs = ar; best = el; }} }} }} sc = best || window; }} }} let done = false; const fin = () => {{ if (done) return; done = true; res(''); }}; const evTarget = (sc === window) ? document : sc; const px = (sc === window) ? window.scrollX : sc.scrollLeft; const py = (sc === window) ? window.scrollY : sc.scrollTop; evTarget.addEventListener('scroll', fin, {{ once: true }}); sc.scrollBy(dx, dy); const nx = (sc === window) ? window.scrollX : sc.scrollLeft; const ny = (sc === window) ? window.scrollY : sc.scrollTop; if (nx === px && ny === py) {{ evTarget.removeEventListener('scroll', fin); fin(); return; }} requestAnimationFrame(() => requestAnimationFrame(() => {{ evTarget.removeEventListener('scroll', fin); fin(); }})); }})`,
			a.dx, dy, target,
		), true)
		return ""

	case Act_Swipe:
		_, _ = ab_eval(t, fmt.tprintf(`(() => {{ window.scrollBy(%.0f, %.0f); return ''; }})()`, (a.x0 - a.x1) * 1280, (a.y0 - a.y1) * 900))
		return ""

	case Act_Gesture:
		px: f64 = f64(a.x) * 1280.0
		py: f64 = f64(a.y) * 800.0
		ref, has_ref := ab_ref_or_err(a.sref, a.ref)
		if !has_ref && spatial_anchor_active(a.spatial) {
			sr, sm, sok, serr := ab_resolve_spatial_ref(t, a.role, a.name, 0, a.spatial)
			if !sok do return serr
			if len(sr) > 0 {
				ref = sr
				has_ref = true
			} else {
				px = f64(sm.node.center_x) * 1280.0
				py = f64(sm.node.center_y) * 800.0
			}
		}
		if has_ref {
			if lx, ly, lerr := ab_locate_expr(t, ab_ref_js(ref), ref, .Move); len(lerr) == 0 {
				px = f64(lx)
				py = f64(ly)
			}
		} else if len(a.role) > 0 || len(a.name) > 0 {
			if lx, ly, lerr := ab_locate_expr(t, ab_semantic_js(a.role, a.name, 0, false), a.name, .Move); len(lerr) == 0 {
				px = f64(lx)
				py = f64(ly)
			}
		} else {
			vp, _ := ab_eval(t, `(() => (window.innerWidth || 1280) + "," + (window.innerHeight || 800))()`)
			if comma := strings.index_byte(vp, ','); comma > 0 {
				vw, okw := strconv.parse_f64(vp[:comma])
				vh, okh := strconv.parse_f64(vp[comma + 1:])
				if okw && okh && vw > 1 && vh > 1 {
					nx := a.has_xy ? f64(a.x) : 0.5
					ny := a.has_xy ? f64(a.y) : 0.5
					px = nx > 1.0 ? nx : nx * vw
					py = ny > 1.0 ? ny : ny * vh
				}
			}
		}
		steps := clamp(a.steps > 0 ? a.steps : 12, 1, 60)
		dur_ms := clamp(a.duration_ms > 0 ? a.duration_ms : 220, 16, 5000)
		switch a.gesture {
		case .Pinch, .Smart_Zoom:
			delta := a.gesture == .Smart_Zoom ? 0.5 : a.value
			scale_factor := clamp(1.0 + delta, 0.1, 10.0)
			rel_speed := max(100, int(800.0 * (220.0 / f64(dur_ms))))
			pinch_params := fmt.tprintf(
				`{{"x":%.1f,"y":%.1f,"scaleFactor":%.4f,"relativeSpeed":%d,"gestureSourceType":"default"}}`,
				px, py, scale_factor, rel_speed,
			)
			if _, ok_p := ab_call(t, "Input.synthesizePinchGesture", pinch_params); !ok_p {
				// Fallback for canvas apps & desktop Chromium builds: stepped Ctrl+wheel zoom
				curve := gesture_build_phase_curve(.Pinch, -delta * 240.0, 0, 0, steps, context.temp_allocator)
				step_sleep := max(4, dur_ms / steps)
				for sample in curve {
					if sample.phase != .Changed do continue
					_, _ = ab_call(t, "Input.dispatchMouseEvent", fmt.tprintf(
						`{{"type":"mouseWheel","x":%.1f,"y":%.1f,"deltaX":0,"deltaY":%.2f,"modifiers":2}}`,
						px, py, sample.delta,
					))
					time.sleep(time.Duration(step_sleep) * time.Millisecond)
				}
			}
			return ""
		case .Pan, .Swipe:
			mult: f64 = (a.gesture == .Swipe && abs(a.dx) <= 2.0 && abs(a.dy) <= 2.0) ? 320.0 : 1.0
			curve := gesture_build_phase_curve(.Pan, 0, a.dx * mult, a.dy * mult, steps, context.temp_allocator)
			step_sleep := max(4, dur_ms / steps)
			for sample in curve {
				if sample.phase != .Changed do continue
				_, _ = ab_call(t, "Input.dispatchMouseEvent", fmt.tprintf(
					`{{"type":"mouseWheel","x":%.1f,"y":%.1f,"deltaX":%.2f,"deltaY":%.2f}}`,
					px, py, sample.dx, sample.dy,
				))
				time.sleep(time.Duration(step_sleep) * time.Millisecond)
			}
			return ""
		case .Rotate:
			_, _ = ab_eval(t, fmt.tprintf(
				`(() => {{ const el = document.elementFromPoint(%.1f, %.1f) || document.body; if (el) {{ for (const n of ['gesturestart','gesturechange','gestureend']) {{ try {{ el.dispatchEvent(new CustomEvent(n, {{bubbles:true,cancelable:true,detail:{{rotation: n==='gesturestart' ? 0 : %.2f}}}})); }} catch {{}} }} }} return ''; }})()`,
				px, py, a.value,
			))
			return ""
		}
		return ""

	case Act_Drag:
		da := a
		fref, has_fref := ab_ref_or_err(da.from_sref, da.from_ref)
		src_bounds: Rect
		if !has_fref && spatial_anchor_active(da.spatial) {
			sr, sm, sok, serr := ab_resolve_spatial_ref(t, da.from_role, da.from_name, 0, da.spatial)
			if !sok do return serr
			src_bounds = sm.node.bounds
			if len(sr) > 0 {
				fref = sr
				has_fref = true
			} else {
				da.x0, da.y0 = sm.node.center_x, sm.node.center_y
			}
		}
		has_fsem := !has_fref && (len(da.from_role) > 0 || len(da.from_name) > 0)
		tref, has_tref := ab_ref_or_err(da.to_sref, da.to_ref)
		if !has_tref && drag_dest_anchor_active(da.to_spatial) {
			g, gok := ab_capture_scene_graph(t, context.temp_allocator)
			if !gok do return "could not build browser DOM scene graph for drag destination"
			land := scene_graph_drag_landing(&g, da.to_spatial, src_bounds)
			if !land.ok do return "relational drag destination anchor not found"
			da.x1, da.y1 = land.x, land.y
		}
		has_tsem := !has_tref && !drag_dest_anchor_active(da.to_spatial) && (len(da.to_role) > 0 || len(da.to_name) > 0)
		src_js := has_fref ? ab_ref_js(fref) : (has_fsem ? ab_semantic_js(da.from_role, da.from_name, 0, true) : "null")
		dst_js := has_tref ? ab_ref_js(tref) : (has_tsem ? ab_semantic_js(da.to_role, da.to_name, 0, true) : "null")
		if has_fref || has_fsem || has_tref || has_tsem {
			if has_fref || has_fsem {
				_, _, lerr := ab_locate_expr(t, src_js, len(da.from_name) > 0 ? da.from_name : fref, .Drag)
				if len(lerr) > 0 && lerr != "zero-size" do return lerr
			}
			if has_tref || has_tsem {
				_, _, lerr := ab_locate_expr(t, dst_js, len(da.to_name) > 0 ? da.to_name : tref, .Drag)
				if len(lerr) > 0 && lerr != "zero-size" do return lerr
			}
		}
		edge_str := strings.to_lower(strings.trim_space(da.from_edge), context.temp_allocator)
		geom_js := fmt.tprintf(
			`(() => {{ const vw = innerWidth || 1280, vh = innerHeight || 900; const se = %s; const de = %s; const edge = %q; const sr = se ? se.getBoundingClientRect() : null; const dr = de ? de.getBoundingClientRect() : null; let x0 = (%.4f > 1 ? %.4f : %.4f * vw), y0 = (%.4f > 1 ? %.4f : %.4f * vh); if (sr) {{ const ix = Math.min(4, sr.width * 0.25), iy = Math.min(4, sr.height * 0.25); x0 = sr.left + sr.width * %.4f; y0 = sr.top + sr.height * %.4f; if (edge === 'top') y0 = sr.top + iy; else if (edge === 'bottom') y0 = sr.bottom - iy; else if (edge === 'left') x0 = sr.left + ix; else if (edge === 'right') x0 = sr.right - ix; }} let x1 = (%.4f > 1 ? %.4f : %.4f * vw), y1 = (%.4f > 1 ? %.4f : %.4f * vh); if (dr) {{ x1 = dr.left + dr.width * %.4f; y1 = dr.top + dr.height * %.4f; }} else if (%s) {{ x1 = x0 + %.2f; y1 = y0 + %.2f; }} const hit = se || document.elementFromPoint(x0, y0); const isDnd = !!(hit && (hit.draggable || (hit.getAttribute && hit.getAttribute('draggable') === 'true'))); return x0.toFixed(1) + ',' + y0.toFixed(1) + ',' + x1.toFixed(1) + ',' + y1.toFixed(1) + ',' + (isDnd ? '1' : '0'); }})()`,
			src_js, dst_js, edge_str,
			da.x0, da.x0, da.x0, da.y0, da.y0, da.y0,
			da.has_from_xy ? da.from_x : f32(0.5), da.has_from_xy ? da.from_y : f32(0.5),
			da.x1, da.x1, da.x1, da.y1, da.y1, da.y1,
			da.has_to_xy ? da.to_x : f32(0.5), da.has_to_xy ? da.to_y : f32(0.5),
			da.has_delta ? "true" : "false", da.dx, da.dy,
		)
		gv, gok := ab_eval(t, geom_js)
		if !gok do return "drag failed"
		gp := strings.split(gv, ",", context.temp_allocator)
		if len(gp) != 5 do return "drag failed"
		x0 := strconv.parse_f64(gp[0]) or_else 0
		y0 := strconv.parse_f64(gp[1]) or_else 0
		x1 := strconv.parse_f64(gp[2]) or_else 0
		y1 := strconv.parse_f64(gp[3]) or_else 0
		is_dnd := gp[4] == "1"

		if is_dnd {
			// HTML5 draggable="true" elements need DataTransfer DragEvents in headless Chromium.
			dnd_js := fmt.tprintf(
				`(() => {{ const x0 = %.1f, y0 = %.1f, x1 = %.1f, y1 = %.1f, mods = %d; const src = %s || document.elementFromPoint(x0, y0) || document.body; const dst = %s || document.elementFromPoint(x1, y1) || document.body; const mf = {{shiftKey:!!(mods&1),ctrlKey:!!(mods&2),altKey:!!(mods&4),metaKey:!!(mods&8)}}; const fire = (el, type, init, Ctor) => el && el.dispatchEvent(new Ctor(type, Object.assign({{bubbles:true,cancelable:true,composed:true,view:window}}, mf, init))); const dt = typeof DataTransfer === 'function' ? new DataTransfer() : undefined; const p0 = {{clientX:x0,clientY:y0,button:0,buttons:1}}; const p1 = {{clientX:x1,clientY:y1,button:0,buttons:0}}; fire(src, 'pointerdown', p0, PointerEvent); fire(src, 'mousedown', p0, MouseEvent); if (typeof DragEvent === 'function') fire(src, 'dragstart', Object.assign({{dataTransfer:dt}}, p0), DragEvent); for (let i = 1; i <= 6; i++) {{ const f = i / 6; const pm = {{clientX:x0+(x1-x0)*f,clientY:y0+(y1-y0)*f,buttons:1}}; const over = document.elementFromPoint(pm.clientX, pm.clientY) || dst; fire(over, 'pointermove', pm, PointerEvent); fire(over, 'mousemove', pm, MouseEvent); if (typeof DragEvent === 'function') fire(over, 'dragover', Object.assign({{dataTransfer:dt}}, pm), DragEvent); }} if (typeof DragEvent === 'function') {{ fire(dst, 'dragenter', Object.assign({{dataTransfer:dt}}, p1), DragEvent); fire(dst, 'dragover', Object.assign({{dataTransfer:dt}}, p1), DragEvent); fire(dst, 'drop', Object.assign({{dataTransfer:dt}}, p1), DragEvent); fire(src, 'dragend', Object.assign({{dataTransfer:dt}}, p1), DragEvent); }} fire(dst, 'pointerup', p1, PointerEvent); fire(dst, 'mouseup', p1, MouseEvent); return 'ok'; }})()`,
				x0, y0, x1, y1, int(a.mods), src_js, dst_js,
			)
			v, ok := ab_eval(t, dnd_js)
			if !ok || v != "ok" do return "drag failed"
			return ""
		}

		// Direct pointer/mouse drag via real trusted CDP Input.dispatchMouseEvent (calendars, time-grids,
		// resize handles, canvases, sliders, dnd-kit) — supports setPointerCapture, isTrusted, modifiers!
		cdp_mods := ab_cdp_modifiers(a.mods)
		_, _ = ab_call(t, "Emulation.setFocusEmulationEnabled", `{"enabled":true}`)
		_, _ = ab_call(t, "Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mouseMoved","x":%.1f,"y":%.1f,"modifiers":%d}}`, x0, y0, cdp_mods))
		if _, ok := ab_call(t, "Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mousePressed","x":%.1f,"y":%.1f,"button":"left","buttons":1,"clickCount":1,"modifiers":%d}}`, x0, y0, cdp_mods)); !ok {
			return "drag failed"
		}
		steps := 10
		step_ms := clamp(int(a.duration_ms) / steps, 4, 25)
		for i in 1 ..= steps {
			ft := f64(i) / f64(steps)
			e := ft * ft * ft * (10.0 + ft * (-15.0 + 6.0 * ft))
			mx := x0 + (x1 - x0) * e
			my := y0 + (y1 - y0) * e
			_, _ = ab_call(t, "Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mouseMoved","x":%.1f,"y":%.1f,"buttons":1,"modifiers":%d}}`, mx, my, cdp_mods))
			time.sleep(time.Duration(step_ms) * time.Millisecond)
		}
		_, _ = ab_call(t, "Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mouseReleased","x":%.1f,"y":%.1f,"button":"left","clickCount":1,"modifiers":%d}}`, x1, y1, cdp_mods))
		if !is_last do ab_settle(t, 400, 15)
		return ""

	case Act_Hover:
		ref, has_ref := ab_ref_or_err(a.sref, a.ref)
		if !has_ref && spatial_anchor_active(a.spatial) {
			sr, sm, sok, serr := ab_resolve_spatial_ref(t, a.role, a.name, 0, a.spatial)
			if !sok do return serr
			if len(sr) > 0 {
				ref = sr
				has_ref = true
			} else {
				dims, _ := ab_eval(t, `innerWidth + ',' + innerHeight`)
				parts := strings.split(dims, ",", context.temp_allocator)
				w := len(parts) == 2 ? (strconv.parse_f64(parts[0]) or_else 1280) : 1280
				h := len(parts) == 2 ? (strconv.parse_f64(parts[1]) or_else 900) : 900
				_, _ = ab_call(t, "Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mouseMoved","x":%.1f,"y":%.1f}}`, f64(sm.node.center_x) * w, f64(sm.node.center_y) * h))
				return ""
			}
		}
		has_sem := !has_ref && (len(a.role) > 0 || len(a.name) > 0)
		hx, hy: f64 = f64(a.x) * 1280, f64(a.y) * 900
		target_js := "null"
		if has_ref {
			x, y, lerr := ab_locate(t, ref, .Move)
			if len(lerr) > 0 do return lerr
			hx, hy = x, y
			target_js = ab_ref_js(ref)
		} else if has_sem {
			// Match interactive control first; fall back to tightest visible message/content block by text!
			sem_js := ab_semantic_js(a.role, a.name, 0, true)
			block_js := fmt.tprintf(
				`(() => {{ const s = %s; if (s) return s; const nl = %s; if (!nl) return null; const clean = (v) => (v || '').replace(/\s+/g, ' ').trim().toLowerCase(); const shown = (e) => {{ if (!e) return false; if (e.checkVisibility) {{ try {{ return e.checkVisibility({{checkOpacity:true,checkVisibilityCSS:true}}); }} catch {{}} }} const rc = e.getBoundingClientRect(); return rc.width > 0 && rc.height > 0; }}; let best = null, ba = Infinity; for (const el of document.querySelectorAll('[role="listitem"],article,li,[data-message-id],[data-qa*="message"],[class*="message" i],tr,p,div')) {{ if (!shown(el)) continue; const tx = clean(el.innerText || el.textContent); if (!tx || !tx.includes(nl)) continue; const rc = el.getBoundingClientRect(); if (rc.width < 12 || rc.height < 10) continue; const sc = el.matches('[role="listitem"],article,li,[data-message-id],[data-qa*="message"]') ? rc.width * rc.height * 0.25 : rc.width * rc.height; if (sc < ba) {{ ba = sc; best = el; }} }} return best; }})()`,
				sem_js, ab_json_quote(strings.to_lower(strings.trim_space(a.name), context.temp_allocator)),
			)
			lbl := fmt.tprintf("%s %q", a.role, a.name)
			x, y, lerr := ab_locate_expr(t, block_js, lbl, .Move)
			if len(lerr) > 0 do return lerr
			hx, hy = x, y
			target_js = block_js
		}
		_, _ = ab_call(t, "Emulation.setFocusEmulationEnabled", `{"enabled":true}`)
		_, _ = ab_call(t, "Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mouseMoved","x":%.1f,"y":%.1f}}`, hx, hy))
		_, _ = ab_eval(t, fmt.tprintf(
			`(() => {{ const t = %s || document.elementFromPoint(%.1f, %.1f) || document.body; const pt = {{bubbles:true,cancelable:true,composed:true,clientX:%.1f,clientY:%.1f,view:window}}; for (const [ev, C] of [['pointerover', PointerEvent], ['mouseover', MouseEvent], ['pointerenter', PointerEvent], ['mouseenter', MouseEvent], ['pointermove', PointerEvent], ['mousemove', MouseEvent]]) {{ try {{ t.dispatchEvent(new C(ev, pt)); }} catch {{}} }} return ''; }})()`,
			target_js, hx, hy, hx, hy,
		))
		return ""

	case Act_Clear:
		ref, has_ref := ab_ref_or_err(a.sref, a.ref)
		if !has_ref && spatial_anchor_active(a.spatial) {
			sr, _, sok, serr := ab_resolve_spatial_ref(t, a.role, a.name, 0, a.spatial)
			if !sok do return serr
			if len(sr) > 0 {
				ref = sr
				has_ref = true
			}
		}
		if has_ref {
			_, _ = ab_eval(t, fmt.tprintf(`(() => {{ const e = %s; if (!e) return ''; e.focus(); if ('value' in e) {{ e.value = ''; e.dispatchEvent(new Event('input', {{bubbles:true}})); e.dispatchEvent(new Event('change', {{bubbles:true}})); }} else if (e.isContentEditable) {{ const PRES = '.gmail_signature_prefix,.gmail_signature,[data-smartmail="gmail_signature"],.gmail_quote,.gmail_extra,.gmail_attr,blockquote.gmail_quote,blockquote[type="cite"],#AppleMailSignature,#Signature,#divRplyFwdMsg,.protonmail_signature_block,.protonmail_quote,[data-signature],[data-testid*="signature" i],[class*="email-signature" i],[class*="mail-signature" i]'; const hit = e.querySelector(PRES); if (hit && hit !== e) {{ let b = hit; while (b.parentNode && b.parentNode !== e) {{ let hb = false; for (let p = b.previousSibling; p; p = p.previousSibling) {{ if (p.nodeType === 3 ? (p.data || '').trim() !== '' && (p.data || '').trim() !== '--' : (p.tagName !== 'BR' && !(p.matches && p.matches('.gmail_signature_prefix')))) {{ hb = true; break; }} }} if (hb) break; b = b.parentNode; }} while (b.previousSibling && ((b.previousSibling.nodeType === 1 && b.previousSibling.tagName === 'BR' && b.previousSibling.getAttribute('clear') === 'all') || (b.previousSibling.nodeType === 3 && ((b.previousSibling.data || '').trim() === '' || (b.previousSibling.data || '').trim() === '--')) || (b.previousSibling.nodeType === 1 && b.previousSibling.matches && b.previousSibling.matches('.gmail_signature_prefix')))) b = b.previousSibling; const del = document.createRange(); del.setStart(e, 0); del.setEndBefore(b); del.deleteContents(); const slot = document.createElement('div'); slot.appendChild(document.createElement('br')); b.parentNode.insertBefore(slot, b); const sl = window.getSelection(); if (sl) {{ const r = document.createRange(); r.setStart(slot, 0); r.collapse(true); sl.removeAllRanges(); sl.addRange(r); }} }} else {{ document.execCommand('selectAll'); document.execCommand('delete'); }} }} return ''; }})()`, ab_ref_js(ref)))
		}
		return ""

	case Act_Select:
		ref, has_ref := ab_ref_or_err(a.sref, a.ref)
		if !has_ref && spatial_anchor_active(a.spatial) {
			sr, _, sok, serr := ab_resolve_spatial_ref(t, a.role, a.name, a.nth, a.spatial)
			if !sok do return serr
			if len(sr) > 0 {
				ref = sr
				has_ref = true
			}
		}
		has_sem := !has_ref && (len(a.role) > 0 || len(a.name) > 0)
		if !has_ref && !has_sem do return "select requires a ref or {role, name}"
		target_js := has_ref ? ab_ref_js(ref) : ab_semantic_js(a.role, a.name, a.nth)
		lbl := has_ref ? fmt.tprintf("@%s", strings.trim_prefix(ref, "@")) : fmt.tprintf("%s %q", a.role, a.name)
		x, y, lerr := ab_locate_expr(t, target_js, lbl, .Click, 1500, fast_path, has_ref ? ref : "")
		if len(lerr) > 0 && lerr != "zero-size" do return lerr
		v, ok := ab_eval(t, fmt.tprintf(`(() => {{ const e = %s; if (!e) return 'missing'; if (e.tagName === 'SELECT') {{ const want = %s.toLowerCase(); const o = [...e.options].find(o => o.value.toLowerCase() === want || o.text.trim().toLowerCase() === want) || [...e.options].find(o => o.text.trim().toLowerCase().includes(want)); if (!o) return 'no-option'; e.value = o.value; e.dispatchEvent(new Event('input', {{bubbles:true}})); e.dispatchEvent(new Event('change', {{bubbles:true}})); return 'ok'; }} return 'custom'; }})()`, target_js, ab_json_quote(a.text)))
		if !ok do return "select failed"
		if v == "missing" do return fmt.tprintf("%s is not on the page any more", lbl)
		if v == "no-option" do return fmt.tprintf("no option %q", a.text)
		if v == "ok" do return ""
		// Custom ARIA combobox / listbox / menu dropdown: click trigger, wait for option portal, click matching option!
		if lerr != "zero-size" {
			_ = ab_click_at(t, x, y, false, false)
		} else {
			_, _ = ab_eval(t, fmt.tprintf(`(() => {{ const e = %s; if (e) e.click(); return ''; }})()`, target_js))
		}
		opt_js := fmt.tprintf(
			`((want) => {{ const clean = (s) => (s || '').replace(/\s+/g, ' ').trim().toLowerCase(); const shown = (e) => {{ if (!e) return false; if (e.checkVisibility) {{ try {{ return e.checkVisibility({{checkOpacity:true,checkVisibilityCSS:true}}); }} catch {{}} }} const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0; }}; const opts = [...document.querySelectorAll('[role=option],[role=menuitem],[role=menuitemradio],[role=listbox] li,[role=menu] button')].filter(shown); const hit = opts.find(o => clean(o.innerText || o.getAttribute('aria-label')) === want) || opts.find(o => clean(o.innerText || o.getAttribute('aria-label')).includes(want)); if (!hit) return 'missing'; hit.scrollIntoView({{block:'nearest'}}); hit.click(); return 'ok'; }})(%s)`,
			ab_json_quote(strings.to_lower(strings.trim_space(a.text), context.temp_allocator)),
		)
		wstart := time.tick_now()
		for int(time.duration_milliseconds(time.tick_since(wstart))) < 900 {
			ov, ook := ab_eval(t, opt_js)
			if ook && ov == "ok" do return ""
			time.sleep(30 * time.Millisecond)
		}
		return fmt.tprintf("no option %q in dropdown %s", a.text, lbl)

	case Act_Scroll_To:
		ref, has_ref := ab_ref_or_err(a.sref, a.ref)
		if !has_ref do return "scroll_to requires a ref"
		_, _ = ab_eval(t, fmt.tprintf(`(() => {{ const e = %s; if (e) e.scrollIntoView({{block:'center',inline:'center'}}); return ''; }})()`, ab_ref_js(ref)))
		return ""

	case Act_Scroll_To_Top:
		_, _ = ab_eval(t, `(() => { window.scrollTo({top:0, behavior:'instant'}); return ''; })()`)
		return ""

	case Act_Harvest_List:
		return ""

	case Act_Patch_Text:
		if len(a.find_text) == 0 do return "patch_text requires non-empty find_text"
		// Step A: If `section` is specified, scroll matching section into view first.
		if len(a.section) > 0 {
			sec_js := fmt.tprintf(
				`((sec) => {{ const sl = sec.toLowerCase(); const tw = document.createTreeWalker(document.body || document.documentElement, NodeFilter.SHOW_TEXT); let nd; while ((nd = tw.nextNode())) {{ if ((nd.data || '').toLowerCase().includes(sl)) {{ const el = nd.parentElement; if (el) el.scrollIntoView({{block:'center'}}); return 'found'; }} }} return 'none'; }})(%s)`,
				ab_json_quote(a.section),
			)
			_, _ = ab_eval(t, sec_js)
		}
		// Step B: Select exact span in targeted input/textarea/contentEditable (or active editable) and replace.
		ref, has_ref := ab_ref_or_err(a.sref, a.ref)
		target_expr := "null"
		if has_ref {
			target_expr = ab_ref_js(ref)
		} else if len(a.role) > 0 || len(a.name) > 0 {
			target_expr = ab_semantic_js(a.role, a.name, 0)
		}
		patch_js := fmt.tprintf(
			`((explicitEl, needle, wantNth) => {{
				const cands = [];
				if (explicitEl) cands.push(explicitEl);
				if (document.activeElement && (document.activeElement.tagName === 'INPUT' || document.activeElement.tagName === 'TEXTAREA' || document.activeElement.isContentEditable)) cands.push(document.activeElement);
				for (const e of document.querySelectorAll('textarea,input,[contenteditable="true"],[contenteditable=""]')) cands.push(e);
				const seen = new Set();
				for (const el of cands) {{
					if (!el || seen.has(el)) continue;
					seen.add(el);
					const doc = el.ownerDocument || document;
					const win = doc.defaultView || window;
					if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') {{
						const v = String(el.value || '');
						let pos = -1, from = 0;
						for (let k = 0; k <= wantNth; k++) {{ pos = v.indexOf(needle, from); if (pos < 0) break; from = pos + needle.length; }}
						if (pos < 0) continue;
						el.scrollIntoView({{block:'center'}});
						el.focus({{preventScroll:true}});
						try {{ el.setSelectionRange(pos, pos + needle.length); }} catch {{}}
						return 'selected';
					}}
					if (el.isContentEditable) {{
						const tw = doc.createTreeWalker(el, NodeFilter.SHOW_TEXT);
						const segs = []; let full = '', nd;
						while ((nd = tw.nextNode())) {{ const st = nd.data || ''; if (!st.length) continue; segs.push({{node:nd, start:full.length, end:full.length + st.length}}); full += st; }}
						let pos = -1, from = 0;
						for (let k = 0; k <= wantNth; k++) {{ pos = full.indexOf(needle, from); if (pos < 0) break; from = pos + needle.length; }}
						if (pos < 0) continue;
						const endPos = pos + needle.length;
						let sn = null, so = 0, en = null, eo = 0;
						for (const sg of segs) {{
							if (!sn && pos >= sg.start && pos < sg.end) {{ sn = sg.node; so = pos - sg.start; }}
							if (endPos > sg.start && endPos <= sg.end) {{ en = sg.node; eo = endPos - sg.start; break; }}
						}}
						const sl = win.getSelection();
						if (!sn || !en || !sl) continue;
						el.scrollIntoView({{block:'center'}});
						el.focus({{preventScroll:true}});
						const r = doc.createRange();
						r.setStart(sn, so); r.setEnd(en, eo);
						sl.removeAllRanges(); sl.addRange(r);
						return 'selected';
					}}
				}}
				return 'not-found';
			}})(%s, %s, %d)`,
			target_expr, ab_json_quote(a.find_text), max(0, a.occurrence),
		)
		sv, sok := ab_eval(t, patch_js)
		if !sok do return "page is loading; try again"
		if sv != "selected" do return fmt.tprintf("patch_text: %q not found in editable DOM", a.find_text)
		if len(a.replace_text) == 0 {
			_ = ab_press(t, "Backspace", 0)
		} else {
			if _, iok := ab_call(t, "Input.insertText", fmt.tprintf(`{{"text":%s}}`, ab_json_quote(a.replace_text))); !iok {
				return "patch_text insert failed"
			}
		}
		return ""

	case Act_Menu:
		return "menu action applies to desktop apps, not browser tabs"

	case Act_Wait_Idle:
		trace_scope(.Wait)
		if len(a.text) > 0 {
			start := time.tick_now()
			limit := a.timeout_ms > 80 ? int(a.timeout_ms) : 5000
			needle := ab_json_quote(strings.to_lower(a.text, context.temp_allocator))
			for {
				left := limit - int(time.duration_milliseconds(time.tick_since(start)))
				if left <= 0 do break
				wait_js := fmt.tprintf(
					`new Promise((res) => {{ const needle = %s, cap = %d; const hit = () => {{ const bt = (document.body ? document.body.innerText : '').toLowerCase(); if (bt.includes(needle)) return true; const els = document.querySelectorAll('[aria-label],[title],[placeholder],[alt]'); for (const el of els) {{ if (el.disabled || el.getAttribute('aria-disabled') === 'true') continue; const a = ((el.getAttribute('aria-label') || '') + ' ' + (el.getAttribute('title') || '') + ' ' + (el.getAttribute('placeholder') || '') + ' ' + (el.getAttribute('alt') || '')).toLowerCase(); if (a.includes(needle)) {{ const r = el.getBoundingClientRect(); if (r.width > 0 && r.height > 0) return true; }} }} return false; }}; if (hit()) {{ res('yes'); return; }} const P = window.__diriPend; const later = (P && P.st) || setTimeout; let done = false; let tid = 0; const mo = new MutationObserver(() => {{ if (!done && hit()) {{ done = true; mo.disconnect(); clearTimeout(tid); res('yes'); }} }}); mo.observe(document.documentElement || document, {{ subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ['aria-label', 'title', 'disabled', 'aria-disabled', 'class'] }}); tid = later.call(window, () => {{ if (!done) {{ done = true; mo.disconnect(); res(hit() ? 'yes' : 'no'); }} }}, cap); }})`,
					needle, left,
				)
				if v, ok := ab_eval(t, wait_js, true); ok {
					if v == "yes" do return ""
					break
				}
				time.sleep(10 * time.Millisecond)
			}
			return fmt.tprintf("%q did not appear within %d ms", a.text, limit)
		}
		time.sleep(time.Duration(min(int(a.timeout_ms), 10_000)) * time.Millisecond)
		return ""

	case Act_Goto:
		if a.url == "back" {
			_, _ = ab_eval(t, `(() => { history.back(); return ''; })()`)
			ab_settle(t, 5000, 80)
			return ""
		}
		return ab_navigate(t, a.url)

	case Act_Upload:
		if len(a.paths) == 0 do return "upload requires paths"
		_, _ = ab_call(t, "DOM.getDocument", `{"depth":0}`)
		ref, has_ref := ab_ref_or_err(a.sref, a.ref)
		sel_expr := has_ref ? ab_ref_js(ref) : "null"
		// Build JSON file_data for paste/drop fallback when targeting a contenteditable or when no <input type="file"> exists.
		build_fdata :: proc(paths: []string) -> string {
			fb: strings.Builder
			strings.builder_init(&fb, context.temp_allocator)
			strings.write_byte(&fb, '[')
			added := 0
			total := 0
			for p in paths {
				raw_b, rerr := os.read_entire_file_from_path(p, context.temp_allocator)
				if rerr != nil || len(raw_b) == 0 || total + len(raw_b) > 6 * 1024 * 1024 do continue
				total += len(raw_b)
				if added > 0 do strings.write_byte(&fb, ',')
				b64 := base64.encode(raw_b, allocator = context.temp_allocator)
				strings.write_string(&fb, `{"name":`)
				write_json_string(&fb, ext_basename(p))
				strings.write_string(&fb, `,"mime":`)
				write_json_string(&fb, ext_mime_for_path(p))
				strings.write_string(&fb, `,"b64":`)
				write_json_string(&fb, b64)
				strings.write_byte(&fb, '}')
				added += 1
			}
			strings.write_byte(&fb, ']')
			return added > 0 ? strings.to_string(fb) : ""
		}
		if has_ref {
			is_ce, _ := ab_eval(t, fmt.tprintf(`(() => {{ const e = %s; return e && e.isContentEditable ? 'yes' : 'no'; }})()`, sel_expr))
			if is_ce == "yes" {
				fd := build_fdata(a.paths)
				if len(fd) > 0 {
					res, rok := ab_eval(t, fmt.tprintf(
						`(() => {{ const target = %s; if (!target) return 'no'; const fdata = %s; target.focus({{preventScroll:true}}); const dt = new DataTransfer(); for (const f of fdata) {{ const bin = atob(f.b64); const u = new Uint8Array(bin.length); for (let i = 0; i < bin.length; i++) u[i] = bin.charCodeAt(i); dt.items.add(new File([u], f.name, {{type:f.mime}})); }} let handled = false; try {{ handled = !target.dispatchEvent(new ClipboardEvent('paste', {{bubbles:true,cancelable:true,composed:true,clipboardData:dt}})); }} catch {{}} if (!handled && typeof DragEvent === 'function') {{ const rc = target.getBoundingClientRect(); const pt = {{bubbles:true,cancelable:true,composed:true,clientX:rc.left+rc.width/2,clientY:rc.top+rc.height/2,dataTransfer:dt}}; target.dispatchEvent(new DragEvent('dragenter', pt)); target.dispatchEvent(new DragEvent('dragover', pt)); target.dispatchEvent(new DragEvent('drop', pt)); }} return 'ok'; }})()`,
						sel_expr, fd,
					))
					if rok && res == "ok" {
						if !is_last do ab_settle(t, 500, 30)
						return ""
					}
				}
			}
		}
		expr := fmt.tprintf(
			`(() => {{ const toFi = (el) => {{ if (!el) return null; if (el.tagName === 'INPUT' && el.type === 'file') return el; if (el.tagName === 'LABEL' && el.htmlFor) {{ const l = document.getElementById(el.htmlFor); if (l && l.type === 'file') return l; }} return (el.querySelector && el.querySelector('input[type="file"]')) || (el.parentElement && el.parentElement.querySelector('input[type="file"]')) || null; }}; const hit = %s; return toFi(hit) || document.querySelector('input[type="file"]'); }})()`,
			sel_expr,
		)
		raw, ok := ab_call(t, "Runtime.evaluate", fmt.tprintf(`{{"expression":%s,"returnByValue":false}}`, ab_json_quote(expr)))
		if !ok do return "upload failed"
		oid := ""
		if v, perr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator); perr == .None {
			if root, ok_r := v.(json.Object); ok_r {
				if res, ok_rs := root["result"].(json.Object); ok_rs {
					if r2, ok_r2 := res["result"].(json.Object); ok_r2 {
						oid = cdp_json_str(r2, "objectId")
					}
				}
			}
		}
		if len(oid) == 0 {
			// Fallback for apps like Gmail Compose with lazy file inputs: drop directly on dialog/editor.
			fd := build_fdata(a.paths)
			if len(fd) > 0 {
				res, rok := ab_eval(t, fmt.tprintf(
					`(() => {{ const fdata = %s; const shown = (e) => e && (!e.checkVisibility || e.checkVisibility({{checkOpacity:true,checkVisibilityCSS:true}})); const target = %s || [...document.querySelectorAll('[role="dialog"],[aria-modal="true"],dialog[open]')].reverse().find(shown) || [...document.querySelectorAll('[contenteditable="true"],[role="textbox"]')].reverse().find(shown) || document.body; if (!target) return 'no'; const dt = new DataTransfer(); for (const f of fdata) {{ const bin = atob(f.b64); const u = new Uint8Array(bin.length); for (let i = 0; i < bin.length; i++) u[i] = bin.charCodeAt(i); dt.items.add(new File([u], f.name, {{type:f.mime}})); }} const rc = target.getBoundingClientRect(); const pt = {{bubbles:true,cancelable:true,composed:true,clientX:rc.left+rc.width/2,clientY:rc.top+rc.height/2,dataTransfer:dt}}; target.dispatchEvent(new DragEvent('dragenter', pt)); target.dispatchEvent(new DragEvent('dragover', pt)); target.dispatchEvent(new DragEvent('drop', pt)); return 'ok'; }})()`,
					fd, sel_expr,
				))
				if rok && res == "ok" {
					if !is_last do ab_settle(t, 500, 30)
					return ""
				}
			}
			return `no <input type="file"> found on the page`
		}
		nraw, nok := ab_call(t, "DOM.requestNode", fmt.tprintf(`{{"objectId":%s}}`, ab_json_quote(oid)))
		if !nok do return "could not resolve file input"
		nid := 0
		if v, perr := json.parse(transmute([]u8)nraw, allocator = context.temp_allocator); perr == .None {
			if root, ok_r := v.(json.Object); ok_r {
				if res, ok_rs := root["result"].(json.Object); ok_rs {
					nid = ext_obj_int(res, "nodeId")
				}
			}
		}
		if nid <= 0 do return "could not resolve file input node"
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		fmt.sbprintf(&sb, `{{"nodeId":%d,"files":[`, nid)
		for p, i in a.paths {
			if i > 0 do strings.write_byte(&sb, ',')
			write_json_string(&sb, p)
		}
		strings.write_string(&sb, `]}`)
		_, _ = ab_call(t, "Runtime.callFunctionOn", fmt.tprintf(`{{"objectId":%s,"functionDeclaration":"function(){{ this.__diriChg = false; this.addEventListener('change', () => {{ this.__diriChg = true; }}, {{once:true}}); }}"}}`, ab_json_quote(oid)))
		if _, sok := ab_call(t, "DOM.setFileInputFiles", strings.to_string(sb)); !sok do return "setFileInputFiles failed"
		_, _ = ab_call(t, "Runtime.callFunctionOn", fmt.tprintf(`{{"objectId":%s,"functionDeclaration":"function(){{ if (!this.__diriChg) {{ this.dispatchEvent(new Event('input', {{bubbles:true}})); this.dispatchEvent(new Event('change', {{bubbles:true}})); }} delete this.__diriChg; }}"}}`, ab_json_quote(oid)))
		if !is_last do ab_settle(t, 500, 30)
		return ""

	case Act_Dialog:
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		fmt.sbprintf(&sb, `{{"accept":%s`, a.accept ? "true" : "false")
		if len(a.text) > 0 {
			strings.write_string(&sb, `,"promptText":`)
			write_json_string(&sb, a.text)
		}
		strings.write_byte(&sb, '}')
		if _, ok := ab_call(t, "Page.handleJavaScriptDialog", strings.to_string(sb)); ok {
			return ""
		}
		// No dialog is open yet: arm a one-shot handler for the next confirm/alert/prompt in this batch!
		cdp_arm_dialog(&t.conn, a.accept, a.text)
		return ""
	case Act_Rewind, Act_Mute, Act_Watch, Act_Stream:
		return ""
	}
	return "unsupported step"
}

ab_json_quote :: proc(s: string) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	write_json_string(&sb, s)
	return strings.to_string(sb)
}

@(private = "file")
ab_close_target_fast :: proc(port: int, target_id: string) {
	if len(target_id) == 0 do return
	if g_ab.browser_conn.open {
		params := fmt.tprintf(`{{"targetId":%s}}`, ab_json_quote(target_id))
		if _, ok := cdp_call(&g_ab.browser_conn, "Target.closeTarget", params, context.temp_allocator); ok {
			return
		}
	}
	if port > 0 {
		_, _, _ = cdp_http_request("127.0.0.1", port, "GET", fmt.tprintf("/json/close/%s", target_id), "", "", 500, context.temp_allocator)
	}
}

ab_close :: proc(surface_id: string) -> (ok: bool, err: string) {
	port := g_ab.port > 0 ? g_ab.port : ab_find_running()
	for i := 0; i < len(g_ab.tabs); i += 1 {
		if g_ab.tabs[i].surface_id != surface_id do continue
		t := &g_ab.tabs[i]
		ab_tab_drop_conn(t)
		ab_close_target_fast(port, t.target_id)
		delete(t.surface_id)
		delete(t.target_id)
		delete(t.ws_url)
		delete(t.last_snap)
		delete(t.last_url)
		delete(t.profile_info)
		ab_clear_xframes(t)
		delete(t.xframes)
		ordered_remove(&g_ab.tabs, i)
		return true, ""
	}
	return false, fmt.tprintf("tab %s not found", surface_id)
}

// Called when `diri-cua mcp` exits: close our tabs, and close the agent
// browser ONLY once no other live diri-cua client holds a refcount lock and no pages remain.
ab_shutdown :: proc() {
	port := g_ab.port
	profile := ab_profile_dir()
	for &t in g_ab.tabs {
		ab_tab_drop_conn(&t)
		if t.opened && port > 0 {
			ab_close_target_fast(port, t.target_id)
		}
		delete(t.surface_id)
		delete(t.target_id)
		delete(t.ws_url)
		delete(t.last_snap)
		delete(t.last_url)
		delete(t.profile_info)
		ab_clear_xframes(&t)
		delete(t.xframes)
	}
	delete(g_ab.tabs)
	g_ab.tabs = nil
	delete(g_ab.clean_ua)

	if port > 0 && !g_ab.attached && !coord_browser_has_other_clients(profile) && (g_ab.browser_conn.open || ab_alive(port)) {
		busy := false
		for info in cdp_list_tabs(port, context.temp_allocator) {
			if info.app_or_url != "about:blank" {
				busy = true
				break
			}
		}
		if !busy do ab_close_browser(port)
	}
	if g_ab.browser_conn.open || g_ab.browser_conn.rx_buf != nil {
		cdp_close(&g_ab.browser_conn)
	}
	delete(g_ab.browser_ws)
	coord_browser_unregister_client()
	if g_ab.launched {
		when ODIN_OS == .Darwin {
			if g_ab.spawned_pid > 0 {
				cua_hal_wait_pid_ms(g_ab.spawned_pid, 3000)
			}
		} else {
			_, _ = os.process_wait(g_ab.process, 3 * time.Second)
		}
	}
	g_ab = {}
}

@(private = "file")
ab_close_browser :: proc(port: int) {
	if g_ab.browser_conn.open {
		_, _ = cdp_call(&g_ab.browser_conn, "Browser.close", "{}", context.temp_allocator)
		return
	}
	body, _, ok := cdp_http_request("127.0.0.1", port, "GET", "/json/version", "", "", 400, context.temp_allocator)
	if !ok do return
	v, perr := json.parse(transmute([]u8)body, allocator = context.temp_allocator)
	if perr != .None do return
	obj, _ := v.(json.Object)
	ws := cdp_json_str(obj, "webSocketDebuggerUrl")
	if len(ws) == 0 do return
	conn, cok := cdp_connect(ws, 1500)
	if !cok do return
	defer cdp_close(&conn)
	_, _ = cdp_call(&conn, "Browser.close", "{}", context.temp_allocator)
}

// ── Background-Tab-Safe Reactive UI Watch (CDP `Runtime.evaluate`) ───────────
// Each CDP tab owns its own WebSocket, so `ab_watch_*` observes any background
// tab with zero tab switching and zero focus steal.

ab_watch_create :: proc(surface_id: string, cfg_json: string, allocator := context.temp_allocator) -> (res_json: string, err: string) {
	t := ab_tab_for_surface(surface_id)
	if t == nil do return "", fmt.aprintf("unknown browser tab: %s", surface_id, allocator = allocator)
	js := fmt.tprintf("%s%s)", WATCH_CDP_CREATE_JS_PREFIX, cfg_json)
	val, ok := ab_eval(t, js)
	if !ok || len(val) == 0 {
		return "", fmt.aprintf("failed to inject watch observer on %s", surface_id, allocator = allocator)
	}
	return strings.clone(val, allocator), ""
}

ab_watch_poll :: proc(surface_id: string, watch_id: string, allocator := context.temp_allocator) -> (res_json: string, err: string) {
	t := ab_tab_for_surface(surface_id)
	if t == nil do return "", fmt.aprintf("unknown browser tab: %s", surface_id, allocator = allocator)
	js := fmt.tprintf("%s%s)", WATCH_CDP_POLL_JS_PREFIX, ab_json_quote(watch_id))
	val, ok := ab_eval(t, js)
	if !ok || len(val) == 0 {
		return "", fmt.aprintf("failed to poll watch %s on %s", watch_id, surface_id, allocator = allocator)
	}
	return strings.clone(val, allocator), ""
}

ab_watch_remove :: proc(surface_id: string, watch_id: string) -> bool {
	t := ab_tab_for_surface(surface_id)
	if t == nil do return false
	js := fmt.tprintf("%s%s)", WATCH_CDP_REMOVE_JS_PREFIX, ab_json_quote(watch_id))
	_, ok := ab_eval(t, js)
	return ok
}
