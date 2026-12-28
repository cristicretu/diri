package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// BACKGROUND-FIRST FOCUS POLICY
//
// Computer use runs while the person keeps working, so no tool activates an app or raises a
// window. Reads go through AX / CDP / per-window ScreenCaptureKit; actions go through AX
// press / set-value, CDP, or events posted to the target pid. Opening goes through
// NSWorkspace with activates = NO, or a Chrome background tab over CDP.
//
// Some apps still activate themselves (on launch, or on a synthetic mouse-down). After every
// action that could do that, the guard checks the frontmost app: if the TARGET took the front
// from the person's app, the person's app is put back, and the tool result says so
// (`foreground`). If the person switched apps themselves, the guard leaves it alone.
// ═════════════════════════════════════════════════════════════════════════════

// Injected so tests can fake the frontmost app without touching the real screen.
Focus_Ops :: struct {
	frontmost: proc() -> i32,
	activate:  proc(pid: i32) -> bool,
	app_name:  proc(pid: i32, allocator := context.temp_allocator) -> string,
}

focus_ops_native :: proc() -> Focus_Ops {
	return Focus_Ops{
		frontmost = proc() -> i32 { return cua_hal_frontmost_pid() },
		activate  = proc(pid: i32) -> bool { return cua_hal_activate_pid(pid) },
		app_name  = focus_native_app_name,
	}
}

focus_native_app_name :: proc(pid: i32, allocator := context.temp_allocator) -> string {
	buf: [128]u8
	n := cua_hal_app_name(pid, &buf[0], i32(len(buf)))
	if n <= 0 do return fmt.aprintf("pid %d", pid, allocator = allocator)
	return strings.clone(string(buf[:n]), allocator)
}

Focus_Report :: struct {
	taken:    bool, // the target came to the front during the action
	restored: bool, // and the person's previous app is frontmost again
	note:     string,
}

focus_frontmost :: proc() -> i32 {
	return cua_hal_frontmost_pid()
}

// Watches the frontmost app for up to `watch_ms` after an action on `target_pid` that began
// with `before` in front. Returns as soon as the target takes the front (and puts `before`
// back), or after the window passes quietly.
focus_guard_after :: proc(
	before: i32,
	target_pid: i32,
	action: string,
	watch_ms := 0,
	allocator := context.temp_allocator,
) -> Focus_Report {
	return focus_guard_with(focus_ops_native(), before, target_pid, action, watch_ms, allocator)
}

focus_guard_with :: proc(
	ops: Focus_Ops,
	before: i32,
	target_pid: i32,
	action: string,
	watch_ms := 0,
	allocator := context.temp_allocator,
) -> Focus_Report {
	rep: Focus_Report
	if before <= 0 || target_pid <= 0 || before == target_pid do return rep

	deadline := time.tick_now()
	after := ops.frontmost()
	for after != target_pid && time.duration_milliseconds(time.tick_since(deadline)) < f64(watch_ms) {
		time.sleep(40 * time.Millisecond)
		after = ops.frontmost()
	}
	if after != target_pid do return rep

	rep.taken = true
	rep.restored = ops.activate(before)
	target_name := ops.app_name(target_pid, context.temp_allocator)
	prev_name := ops.app_name(before, context.temp_allocator)
	if rep.restored {
		rep.note = fmt.aprintf("%s came to the front during %s; %s was put back in front.", target_name, action, prev_name, allocator = allocator)
	} else {
		rep.note = fmt.aprintf("%s came to the front during %s and %s could not be put back in front.", target_name, action, prev_name, allocator = allocator)
	}
	return rep
}

// ── Open (URLs, files, apps) in the background ──────────────────────────────

Open_Report :: struct {
	ok:         bool,
	error:      string,
	surface:    string, // tab:<id> or win:<id>
	snapshot:   string, // initial compact AX tree when a desktop window is ready
	app:        string,
	pid:        i32,
	display_id: u32,    // non-zero when hosted on a session-owned virtual display
	via:        string,
	foreground: string, // non-empty when an app came to the front (and whether it was undone)
}

open_is_web_url :: proc(s: string) -> bool {
	l := strings.to_lower(strings.trim_space(s), context.temp_allocator)
	return strings.has_prefix(l, "http://") || strings.has_prefix(l, "https://")
}

// Extracts the expected document filename (basename) when opening a local file path or file:// URL.
open_file_prefer_title :: proc(url: string) -> string {
	s := strings.trim_space(url)
	if len(s) == 0 || open_is_web_url(s) do return ""
	if strings.has_prefix(strings.to_lower(s, context.temp_allocator), "file://") {
		s = s[7:]
	}
	for len(s) > 1 && s[len(s) - 1] == '/' {
		s = s[:len(s) - 1]
	}
	if idx := strings.last_index_byte(s, '/'); idx >= 0 {
		s = s[idx + 1:]
	}
	return s
}

@(private = "file")
window_matches_prefer_title :: proc(title, prefer: string) -> bool {
	if len(title) == 0 || len(prefer) == 0 do return false
	tl := strings.to_lower(title, context.temp_allocator)
	pl := strings.to_lower(prefer, context.temp_allocator)
	if strings.contains(tl, pl) do return true
	// macOS apps often hide file extensions in window titles (e.g. "vendor-invoice" for "vendor-invoice.pdf").
	if dot := strings.last_index_byte(pl, '.'); dot >= 2 {
		stem := pl[:dot]
		if strings.contains(tl, stem) do return true
	}
	return false
}

// Picks the primary interactive window for `pid` when an app launches (skipping
// offscreen "Save Panel Accessory View" / tiny auxiliary windows in favor of the main window,
// while still surfacing modal NSOpenPanel / AXSheet / AXDialog choosers such as iWork's
// Pages/Keynote/Numbers template or file picker when no normal layer-0 document window exists).
// When `prefer_title` is non-empty (e.g. a filename passed to cua_open), strongly prefers
// the window displaying that document over pre-existing or restored windows of the same app.
select_best_app_window_ex :: proc(wins: []Cua_Window_Info, pid: i32, prefer_title := "") -> (wid: u32, is_mirror: bool, matched_title: bool) {
	best_score := -1_000_000
	for &w in wins {
		if w.pid != pid do continue
		is_modal := w.layer == 3 || (w.layer >= 8 && w.layer <= 10)
		if w.layer != 0 && !is_modal do continue
		score := 0
		if w.layer == 0 do score += 300
		if w.is_onscreen do score += 1000
		if w.w >= 160 && w.h >= 120 do score += 500
		else if w.w < 100 || w.h < 80 do score -= 800
		title := cstr_buf_to_string(w.title[:])
		if len(title) > 0 do score += 100
		hit_title := window_matches_prefer_title(title, prefer_title)
		if hit_title do score += 5000
		if strings.contains(title, "Accessory View") || strings.contains(title, "Item-0") {
			score -= 2000
		}
		if title == "Open" || title == "Save" {
			score -= 50 // prefer an actual document window over an Open/Save sheet if both exist
		}
		area_bonus := int(min(w.w * w.h / 10000.0, f32(400.0)))
		score += area_bonus
		if score > best_score {
			best_score = score
			wid = w.window_id
			is_mirror = w.is_iphone_mirror
			matched_title = hit_title
		}
	}
	return wid, is_mirror, matched_title
}

// The window an app opened on Linux, where the process that was started rarely owns it: a new one of
// that app or with the file's name in its title, then one that was there (a second start only raises
// it), again by that name first. Any other new window may be the person's own. `sure` is false while
// a better one could still come.
LINUX_RUNNING_APP_MS :: f64(1200) // how long a running app gets to open another window
linux_opened_window :: proc(wins: []Cua_Window_Info, started: i32, before: map[u32]bool, elapsed_ms: f64, file := "") -> (wid: u32, sure: bool) {
	when ODIN_OS != .Linux do return 0, false
	else {
		fresh, named_old, old: u32
		for &w in wins {
			ours := cua_linux_opened_app_owns(w.pid, cstring(&w.app_name[0]), started)
			named := window_matches_prefer_title(cstr_buf_to_string(w.title[:]), file)
			if w.window_id not_in before {
				if named do return w.window_id, true
				if ours && fresh == 0 do fresh = w.window_id
			} else {
				if named && named_old == 0 do named_old = w.window_id
				if ours && old == 0 do old = w.window_id
			}
		}
		if fresh != 0 do return fresh, true
		if elapsed_ms < LINUX_RUNNING_APP_MS do return 0, false
		if named_old != 0 do return named_old, true
		return old, false
	}
}

linux_window_owner :: proc(wins: []Cua_Window_Info, wid: u32) -> (pid: i32, name: string) {
	for &w in wins do if w.window_id == wid do return w.pid, cstr_buf_to_string(w.app_name[:])
	return 0, ""
}

// ── An open, watched by window (Linux) ──────────────────────────────────────
// What opens can be another window of the app the person is in, and the person can have several
// windows of one app, so a process id says neither what took the focus nor where to put it back.

Open_Watch_Ops :: struct {
	front:        proc() -> u32, // 0 where the desktop doesn't say
	focus:        proc(wid: u32) -> bool,
	owns:         proc(w: ^Cua_Window_Info, started: i32) -> bool, // the opened app's window
	person_chose: proc(wid: u32) -> bool,
}

Open_Watch :: struct {
	ops:      Open_Watch_Ops,
	before:   map[u32]bool, // the windows there were
	file:     string,
	started:  i32,
	prior:    u32, // the person's window, 0 when this desktop can't be watched by window
	front:    u32,
	taker:    u32, // the last window that took the focus
	pending:  bool, // and it hasn't left the front since
	tries:    int,
	restored: bool,
	app:      string, // the taker's
	pid:      i32,
	left:     u32, // a window in front that may be the person's own doing
	left_app: string,
}

when ODIN_OS == .Linux {
	open_watch_ops_native :: proc() -> Open_Watch_Ops {
		return {
			front = proc() -> u32 { return cua_linux_front_window() },
			focus = proc(wid: u32) -> bool { return cua_linux_focus_window(wid) },
			owns = proc(w: ^Cua_Window_Info, started: i32) -> bool {
				return cua_linux_opened_app_owns(w.pid, cstring(&w.app_name[0]), started)
			},
			person_chose = proc(wid: u32) -> bool { return cua_linux_person_chose(wid) },
		}
	}
}

// Looks once at what is in front. `wins` was listed just before.
open_watch_step :: proc(w: ^Open_Watch, wins: []Cua_Window_Info, allocator := context.temp_allocator) {
	if w.prior == 0 do return
	w.front = w.ops.front()
	if w.front == 0 do return
	if w.pending {
		if w.front == w.taker {
			// Some apps ask for the focus twice.
			if w.tries < 3 {
				w.tries += 1
				w.restored = w.ops.focus(w.prior)
			}
			return
		}
		w.pending = false
	}
	if w.front == w.prior do return
	for &win in wins {
		if win.window_id != w.front do continue
		fresh := w.front not_in w.before
		opened := w.ops.owns(&win, w.started) || window_matches_prefer_title(cstr_buf_to_string(win.title[:]), w.file)
		if opened && ((fresh && w.front != w.taker) || !w.ops.person_chose(w.front)) {
			w.taker, w.pending, w.tries = w.front, true, 1
			w.app, w.pid = strings.clone(cstr_buf_to_string(win.app_name[:]), allocator), win.pid
			w.restored = w.ops.focus(w.prior)
			return
		}
		if (opened || fresh) && w.front != w.left {
			w.left, w.left_app = w.front, strings.clone(cstr_buf_to_string(win.app_name[:]), allocator)
		}
		// The person went there, and from now on that is the window to put back. A new one can still
		// turn out to be what was opened, when its title comes.
		if opened || !fresh do w.prior = w.front
		return
	}
}

open_watch_report :: proc(w: ^Open_Watch, prior_pid: i32, prior_app: string, allocator := context.temp_allocator) -> (rep: Focus_Report) {
	rep.taken = w.taker != 0
	rep.restored = rep.taken && w.restored && !w.pending
	if w.left != 0 && w.front == w.left {
		rep.note = fmt.aprintf("%s came to the front during open and was left there, as it may be the person's own doing.", w.left_app, allocator = allocator)
	} else if rep.taken {
		back := w.pid == prior_pid ? "the window the person was in" : prior_app
		if rep.restored {
			rep.note = fmt.aprintf("%s came to the front during open; %s was put back in front.", w.app, back, allocator = allocator)
		} else {
			rep.note = fmt.aprintf("%s came to the front during open and %s could not be put back in front.", w.app, back, allocator = allocator)
		}
	}
	return
}

select_best_app_window :: proc(wins: []Cua_Window_Info, pid: i32, prefer_title := "") -> (wid: u32, is_mirror: bool) {
	w, m, _ := select_best_app_window_ex(wins, pid, prefer_title)
	return w, m
}

// Returns the canonical macOS AppleScript application name for apps that support
// zero-dialog `make new document` creation (iWork suite + TextEdit).
new_document_applescript_app :: proc(name: string) -> (canonical: string, ok: bool) {
	low := strings.to_lower(strings.trim_space(name), context.temp_allocator)
	switch low {
	case "pages", "com.apple.iwork.pages":
		return "Pages", true
	case "keynote", "com.apple.iwork.keynote":
		return "Keynote", true
	case "numbers", "com.apple.iwork.numbers":
		return "Numbers", true
	case "textedit", "com.apple.textedit":
		return "TextEdit", true
	}
	return "", false
}

@(private = "file")
is_chooser_or_panel_title :: proc(title: string) -> bool {
	t := strings.trim_space(title)
	if len(t) == 0 do return false
	low := strings.to_lower(t, context.temp_allocator)
	if low == "open" || low == "save" || low == "choose a template" || low == "template chooser" {
		return true
	}
	if strings.contains(low, "accessory view") || strings.contains(low, "item-0") {
		return true
	}
	return false
}

@(private = "file")
is_blank_document_title :: proc(title: string) -> bool {
	t := strings.trim_space(title)
	if len(t) == 0 do return false
	low := strings.to_lower(t, context.temp_allocator)
	return strings.has_prefix(low, "untitled") || strings.contains(low, "blank") || low == "new document"
}

@(private = "file")
has_chooser_window :: proc(wins: []Cua_Window_Info, pid: i32) -> bool {
	for &w in wins {
		if w.pid != pid || w.is_iphone_mirror do continue
		title := cstr_buf_to_string(w.title[:])
		if is_chooser_or_panel_title(title) do return true
		is_modal := w.layer == 3 || (w.layer >= 8 && w.layer <= 10)
		if is_modal && w.w >= 200 && w.h >= 120 do return true
	}
	return false
}

// Finds a freshly spawned untitled/blank editable document window for `pid` that
// did not exist in `before_wids` (excluding Open/Template chooser sheets and restored
// named user documents).
find_fresh_blank_document_window :: proc(
	wins: []Cua_Window_Info,
	pid: i32,
	before_wids: map[u32]bool,
) -> u32 {
	best_score := -1_000_000
	best_wid: u32 = 0
	for &w in wins {
		if w.pid != pid || w.layer != 0 || w.is_iphone_mirror do continue
		if w.w < 160 || w.h < 120 do continue
		if w.window_id in before_wids do continue
		title := cstr_buf_to_string(w.title[:])
		if is_chooser_or_panel_title(title) do continue
		if !is_blank_document_title(title) do continue
		score := 0
		if w.is_onscreen do score += 1000
		score += int(min(w.w * w.h / 10000.0, f32(400.0)))
		if score > best_score {
			best_score = score
			best_wid = w.window_id
		}
	}
	return best_wid
}

New_Doc_Wait_Decision :: enum u8 {
	Wait,         // wait briefly for a cold-launched app to auto-create its initial blank window
	Reuse_Window, // reuse `wid` (already created a fresh document window; do not send extra Cmd+N)
	Create_New,   // no blank window auto-created -> invoke make new document / Cmd+N
}

// Pure decision procedure for `open_target(..., new_document = true)`:
// - If a cold-launched app (e.g. TextEdit) already spawned a fresh untitled blank window
//   distinct from `before_wids`, reuses it immediately instead of issuing a redundant Cmd+N.
// - If a file/template chooser appeared, or the app was already warm with windows, or the
//   cold-launch grace period elapsed without a fresh blank window, requests `Create_New`.
decide_new_document_action :: proc(
	wins: []Cua_Window_Info,
	pid: i32,
	before_wids: map[u32]bool,
	cold_launch: bool,
	elapsed_ms: f64,
	created_attempts: int,
	cold_grace_ms: f64 = 550.0,
) -> (decision: New_Doc_Wait_Decision, wid: u32, is_new: bool) {
	if blank_wid := find_fresh_blank_document_window(wins, pid, before_wids); blank_wid > 0 {
		return .Reuse_Window, blank_wid, true
	}
	if created_attempts > 0 {
		if doc_wid, doc_is_new := select_best_new_document_window(wins, pid, before_wids); doc_wid > 0 && (doc_is_new || elapsed_ms >= 900) {
			return .Reuse_Window, doc_wid, doc_is_new
		}
		if created_attempts < 2 && elapsed_ms >= 1100 {
			return .Create_New, 0, false
		}
		return .Wait, 0, false
	}
	if has_chooser_window(wins, pid) {
		if elapsed_ms >= 120 {
			return .Create_New, 0, false
		}
		return .Wait, 0, false
	}
	if !cold_launch {
		if elapsed_ms >= 80 {
			return .Create_New, 0, false
		}
		return .Wait, 0, false
	}
	if elapsed_ms >= cold_grace_ms {
		return .Create_New, 0, false
	}
	return .Wait, 0, false
}

// Selects a real editable document window (`layer == 0`, not an Open/Template chooser sheet)
// spawned for `pid`, strongly preferring windows not present in `before_wids`.
select_best_new_document_window :: proc(
	wins: []Cua_Window_Info,
	pid: i32,
	before_wids: map[u32]bool,
) -> (wid: u32, is_new: bool) {
	best_score := -1_000_000
	for &w in wins {
		if w.pid != pid || w.layer != 0 || w.is_iphone_mirror do continue
		if w.w < 160 || w.h < 120 do continue
		title := cstr_buf_to_string(w.title[:])
		if is_chooser_or_panel_title(title) do continue
		score := 0
		fresh := !(w.window_id in before_wids)
		if fresh do score += 4000
		if w.is_onscreen do score += 1000
		if len(title) > 0 do score += 200
		tl := strings.to_lower(title, context.temp_allocator)
		if strings.has_prefix(tl, "untitled") || strings.contains(tl, "blank") {
			score += 300
		}
		score += int(min(w.w * w.h / 10000.0, f32(400.0)))
		if score > best_score {
			best_score = score
			wid = w.window_id
			is_new = fresh
		}
	}
	return wid, is_new
}

@(private = "file")
create_new_document_for_app :: proc(pid: i32, app_hint: string, resolved_app: string) -> bool {
	when ODIN_OS == .Darwin {
		target_app, is_scriptable := new_document_applescript_app(app_hint)
		if !is_scriptable {
			target_app, is_scriptable = new_document_applescript_app(resolved_app)
		}
		if is_scriptable {
			script := fmt.tprintf(`tell application "%s" to make new document`, target_app)
			st, _, _, err := os.process_exec(
				os.Process_Desc{command = {"/usr/bin/osascript", "-e", script}},
				context.temp_allocator,
			)
			if err == nil && st.success {
				return true
			}
		}
	}
	rc_m := cua_hal_ax_invoke_menu(pid, "File > New", nil, 0)
	if rc_m == CUA_ACT_OK_VERIFIED || rc_m == CUA_ACT_OK_UNVERIFIED do return true
	rc_k := cua_hal_ax_invoke_shortcut(pid, 0, "n", 8, nil, 0)
	return rc_k == CUA_ACT_OK_VERIFIED || rc_k == CUA_ACT_OK_UNVERIFIED
}

// Opens `url` and/or `app`. Background by default: a Chrome background tab when Chrome's
// debugging port is reachable and no app was named, else LaunchServices with activates = NO,
// followed by the focus guard. `foreground` = true only when the person asked to see it.
// When `new_document` is true (e.g. Pages/Keynote/Numbers/TextEdit), creates a fresh editable
// blank document window in one op and returns its `win:<id>` handle.
open_target :: proc(
	reg: ^Surface_Registry,
	url: string,
	app: string,
	foreground := false,
	allocator := context.allocator,
	new_document := false,
) -> Open_Report {
	rep: Open_Report
	if len(url) == 0 && len(app) == 0 {
		rep.error = strings.clone("pass url, app, or both", allocator)
		return rep
	}

	if !foreground && len(app) == 0 && open_is_web_url(url) && reg != nil && !reg.mock_only {
		if info, ok := cdp_spawn_background_tab(url, reg.cdp_port, context.temp_allocator); ok {
			rep.ok = true
			rep.surface = strings.clone(info.id, allocator)
			rep.app = strings.clone("Chrome", allocator)
			rep.via = strings.clone("background tab", allocator)
			return rep
		}
	}

	// Snapshot pre-existing window IDs & PIDs so we know which windows were genuinely spawned
	// by this open and whether the target app cold-launched (had no windows before launch).
	before_wids := make(map[u32]bool, 64, context.temp_allocator)
	before_pids := make(map[i32]bool, 32, context.temp_allocator)
	if reg != nil && !reg.mock_only {
		pre_wins: [128]Cua_Window_Info
		pn := cua_hal_list_windows(&pre_wins[0], i32(len(pre_wins)))
		for i in 0 ..< int(pn) {
			before_wids[pre_wins[i].window_id] = true
			if pre_wins[i].pid > 0 {
				before_pids[pre_wins[i].pid] = true
			}
		}
	}

	before := focus_frontmost()
	by_window: Open_Watch
	when ODIN_OS == .Linux {
		if !foreground && len(before_wids) > 0 {
			cua_linux_open_begins()
			by_window = {ops = open_watch_ops_native(), before = before_wids, file = open_file_prefer_title(url)}
			by_window.prior = by_window.ops.front()
		}
	}
	watch: u64 = !foreground && by_window.prior == 0 ? cua_hal_focus_watch_begin(before, 0) : 0
	r := cua_hal_open(
		strings.clone_to_cstring(url, context.temp_allocator),
		strings.clone_to_cstring(app, context.temp_allocator),
		foreground,
	)
	if !r.ok {
		if watch != 0 {
			taken, restored: bool
			cua_hal_focus_watch_end(watch, 550, &taken, &restored)
		}
		rep.error = strings.clone(cstr_buf_to_string(r.error[:]), allocator)
		return rep
	}
	rep.ok = true
	rep.pid = r.pid
	by_window.started = r.pid
	front_pid := r.pid // whose window may come to the front
	cold := !(r.pid in before_pids)
	cua_hal_focus_watch_target(watch, r.pid, 6_000) // longer than the wait for a window below
	rep.app = strings.clone(cstr_buf_to_string(r.app_name[:]), allocator)

	// Find the opened app's primary window right away so callers don't
	// have to spend 2 extra LLM turns on `cua_list_surfaces` + `cua_observe`.
	if r.pid > 0 && reg != nil && !reg.mock_only {
		prefer_title := open_file_prefer_title(url)
		max_wait_ms := len(prefer_title) > 0 ? f64(4500) : (new_document ? f64(5000) : f64(3500))
		when ODIN_OS == .Linux do max_wait_ms = max(max_wait_ms, 9000) // an app's first start; it returns as soon as there is a window
		tried_new_win := false
		new_doc_attempts := 0
		t_wait := time.tick_now()
		win_buf: [128]Cua_Window_Info
		opened_wid: u32
		n: i32
		wait_loop: for {
			elapsed := time.duration_milliseconds(time.tick_since(t_wait))
			n = cua_hal_list_windows(&win_buf[0], i32(len(win_buf)))
			open_watch_step(&by_window, win_buf[:n])
			if new_document && len(url) == 0 {
				dec, doc_wid, is_new := decide_new_document_action(
					win_buf[:n], r.pid, before_wids, cold, elapsed, new_doc_attempts,
				)
				switch dec {
				case .Reuse_Window:
					rep.surface = fmt.aprintf("win:%d", doc_wid, allocator = allocator)
					if is_new {
						reg.agent_opened_windows[doc_wid] = true
					}
					if !foreground && elapsed < 40 {
						time.sleep(time.Duration(40 - int(elapsed)) * time.Millisecond)
					}
					break wait_loop
				case .Create_New:
					new_doc_attempts += 1
					_ = create_new_document_for_app(r.pid, app, rep.app)
				case .Wait:
				}
			}
			found_wid, is_mirror, matched_title := select_best_app_window_ex(win_buf[:n], r.pid, prefer_title)
			when ODIN_OS == .Linux {
				if found_wid == 0 do found_wid, matched_title = linux_opened_window(win_buf[:n], r.pid, before_wids, elapsed, prefer_title)
			}
			if !new_document && found_wid > 0 && (len(prefer_title) == 0 || matched_title || elapsed >= 2500) {
				pref := is_mirror ? "mirror" : "win"
				rep.surface = fmt.aprintf("%s:%d", pref, found_wid, allocator = allocator)
				opened_wid = found_wid
				if !is_mirror && !(found_wid in before_wids) {
					reg.agent_opened_windows[found_wid] = true
				}
				// Brief settle (40ms) so self-activating apps are still caught by focus guard.
				if !foreground && elapsed < 40 {
					time.sleep(time.Duration(40 - int(elapsed)) * time.Millisecond)
				}
				break
			}
			// Some apps (e.g. Ghostty, iWork Pages/Keynote/Numbers) only create their initial
			// window/chooser on didBecomeActive or Cmd+N; invoke File > New Window or Cmd+N
			// via AXMenuBar in the background so they open a window with zero focus steal.
			if !new_document && found_wid == 0 && len(url) == 0 && !tried_new_win && elapsed >= 900 {
				tried_new_win = true
				rc_nw := cua_hal_ax_invoke_menu(r.pid, "File > New Window", nil, 0)
				if rc_nw != CUA_ACT_OK_VERIFIED && rc_nw != CUA_ACT_OK_UNVERIFIED {
					_ = cua_hal_ax_invoke_shortcut(r.pid, 0, "n", 8, nil, 0)
				}
			}
			if elapsed >= max_wait_ms {
				if new_document && found_wid > 0 {
					pref := is_mirror ? "mirror" : "win"
					rep.surface = fmt.aprintf("%s:%d", pref, found_wid, allocator = allocator)
					opened_wid = found_wid
					if !is_mirror && !(found_wid in before_wids) {
						reg.agent_opened_windows[found_wid] = true
					}
				}
				break
			}
			time.sleep(15 * time.Millisecond)
		}
		when ODIN_OS == .Linux {
			// `xdg-open` and an app's second start hand over to another process and end.
			// That one takes the focus, and it has the name to report.
			if pid, name := linux_window_owner(win_buf[:n], opened_wid); pid > 0 {
				rep.pid = pid
				if len(app) == 0 && len(name) > 0 do rep.app = strings.clone(name, allocator)
				if opened_wid not_in before_wids { // one that was there may be in front by the person's choice
					front_pid = pid
					cua_hal_focus_watch_target(watch, pid, 6_000)
				}
			}
			// The focus can come a little after the window.
			for t := time.tick_now(); by_window.prior != 0; {
				n = cua_hal_list_windows(&win_buf[0], i32(len(win_buf)))
				open_watch_step(&by_window, win_buf[:n])
				if time.duration_milliseconds(time.tick_since(t)) >= 200 do break
				time.sleep(15 * time.Millisecond)
			}
		}
	}

	if foreground {
		rep.via = strings.clone("opened in front, as asked", allocator)
		rep.foreground = fmt.aprintf("%s was brought to the front because foreground was requested.", rep.app, allocator = allocator)
		return rep
	}
	rep.via = strings.clone("opened behind the current app", allocator)
	watch_taken, watch_restored: bool
	if watch != 0 {
		cua_hal_focus_watch_end(watch, cold ? 3_000 : 550, &watch_taken, &watch_restored)
	}
	fr: Focus_Report
	when ODIN_OS == .Darwin {
		if watch == 0 do fr = focus_guard_after(before, r.pid, "open", 200, allocator) // else the watch stays on
	} else {
		if by_window.prior != 0 do fr = open_watch_report(&by_window, before, focus_native_app_name(before), allocator)
		else do fr = focus_guard_after(before, front_pid, "open", 200, allocator)
	}
	if !fr.taken && watch_taken {
		fr.taken = true
		fr.restored = watch_restored
		prev_name := focus_native_app_name(before, context.temp_allocator)
		fr.note = watch_restored ? fmt.aprintf("%s came to the front during open; %s was put back in front.", rep.app, prev_name, allocator = allocator) : fmt.aprintf("%s came to the front during open and %s could not be put back in front.", rep.app, prev_name, allocator = allocator)
	}
	trace_focus(fr.taken, fr.restored) // trace.odin
	rep.foreground = fr.note
	return rep
}

open_report_json :: proc(rep: Open_Report, allocator := context.allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, `{"ok":true`)
	if len(rep.surface) > 0 {
		strings.write_string(&sb, `,"surface":`)
		write_json_string(&sb, rep.surface)
	}
	strings.write_string(&sb, `,"app":`)
	write_json_string(&sb, rep.app)
	if rep.pid > 0 do fmt.sbprintf(&sb, `,"pid":%d`, rep.pid)
	if rep.display_id > 0 do fmt.sbprintf(&sb, `,"display_id":%d`, rep.display_id)
	strings.write_string(&sb, `,"how":`)
	write_json_string(&sb, rep.via)
	if len(rep.foreground) > 0 {
		strings.write_string(&sb, `,"foreground":`)
		write_json_string(&sb, rep.foreground)
	} else {
		strings.write_string(&sb, `,"foreground":false`)
	}
	if len(rep.snapshot) > 0 {
		strings.write_string(&sb, `,"snapshot":`)
		write_json_string(&sb, rep.snapshot)
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// Creates a Chrome tab without selecting it or raising Chrome (`Target.createTarget`
// background:true over the browser endpoint). `/json/new` would open it as the active tab.
// When `headless_own` is true (Diri's own invisible `--headless=new` browser), give each tab
// its own invisible headless window (`newWindow:true, background:false`) so Chromium's
// InputRouter ticks compositor frames immediately instead of stalling 5 s on mouse events
// while 10 parallel tabs stay active simultaneously with zero desktop focus impact.
cdp_spawn_background_tab :: proc(
	url: string,
	port := 0,
	allocator := context.temp_allocator,
	cached_browser_ws := "",
	headless_own := false,
	browser_conn: ^Cdp_Conn = nil,
) -> (Surface_Info, bool) {
	p := port > 0 ? port : cdp_resolve_port()

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"url":`)
	write_json_string(&sb, len(url) > 0 ? url : "about:blank")
	if headless_own {
		strings.write_string(&sb, `,"background":true,"newWindow":true,"width":1440,"height":900}`)
	} else {
		strings.write_string(&sb, `,"background":true,"newWindow":false}`)
	}
	params := strings.to_string(sb)

	raw: string
	rok: bool
	if browser_conn != nil && browser_conn.open {
		raw, rok = cdp_call(browser_conn, "Target.createTarget", params, context.temp_allocator)
		if !rok {
			cdp_close(browser_conn)
		}
	}

	if !rok {
		browser_ws := cached_browser_ws
		if len(browser_ws) == 0 {
			body, _, ok := cdp_http_request("127.0.0.1", p, "GET", "/json/version", "", "", 300, context.temp_allocator)
			if !ok || len(body) == 0 do return {}, false
			val, perr := json.parse(transmute([]u8)body, allocator = context.temp_allocator)
			if perr != .None do return {}, false
			obj, is_obj := val.(json.Object)
			if !is_obj do return {}, false
			browser_ws = cdp_json_str(obj, "webSocketDebuggerUrl")
			if len(browser_ws) == 0 do return {}, false
		}

		conn, cok := cdp_connect(browser_ws, 1500)
		if !cok do return {}, false
		raw, rok = cdp_call(&conn, "Target.createTarget", params, context.temp_allocator)
		if !rok {
			cdp_close(&conn)
			return {}, false
		}
		if browser_conn != nil {
			if browser_conn.open || browser_conn.rx_buf != nil do cdp_close(browser_conn)
			browser_conn^ = conn
		} else {
			cdp_close(&conn)
		}
	}
	rv, rerr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	if rerr != .None do return {}, false
	robj, r_ok := rv.(json.Object)
	if !r_ok do return {}, false
	res, has_res := robj["result"].(json.Object)
	if !has_res do return {}, false
	tid := cdp_json_str(res, "targetId")
	if len(tid) == 0 do return {}, false

	// Direct page websocket construction avoids an extra /json/list HTTP round trip!
	short := len(tid) > 12 ? tid[:12] : tid
	ws_page := fmt.aprintf("ws://127.0.0.1:%d/devtools/page/%s", p, tid, allocator = allocator)
	return Surface_Info{
		id         = fmt.aprintf("tab:%s", short, allocator = allocator),
		kind       = .Browser_Tab,
		app_or_url = strings.clone(url, allocator),
		ws_url     = ws_page,
	}, true
}
