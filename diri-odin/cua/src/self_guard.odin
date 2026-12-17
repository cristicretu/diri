package cua

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// SELF-PROTECTION GUARD — Block Automated Input Into Diri & Host Session Windows
//
// Protects against prompt-injected or runaway agents clicking "Approve",
// "Allow", "Run", or typing into Diri's own UI or an explicitly protected host
// session window. Read-only inspection (cua_list_surfaces, cua_observe,
// cua_find, read-only streams) remains allowed; all mutating input is blocked
// at the lowest common execution boundary with `self_target_blocked`.
//
// Escape hatch is strictly an environment variable (`DIRI_CUA_ALLOW_SELF_TARGET=1`),
// never exposed as an MCP tool argument.
// ═════════════════════════════════════════════════════════════════════════════

SELF_GUARD_ALLOW_ENV          :: "DIRI_CUA_ALLOW_SELF_TARGET"
SELF_GUARD_HOST_PID_ENV       :: "DIRI_CUA_HOST_PID"
SELF_GUARD_PROTECTED_PIDS_ENV :: "DIRI_CUA_PROTECTED_PIDS"

self_guard_current_pid :: proc() -> i32 {
	return i32(os.get_pid())
}

self_guard_allow_override :: proc() -> bool {
	raw := strings.trim_space(os.get_env(SELF_GUARD_ALLOW_ENV, context.temp_allocator))
	if len(raw) == 0 do return false
	return raw == "1" || strings.equal_fold(raw, "true") || strings.equal_fold(raw, "yes")
}

self_guard_is_diri_bundle :: proc(bundle_id: string) -> bool {
	b := strings.to_lower(strings.trim_space(bundle_id), context.temp_allocator)
	if len(b) == 0 do return false
	if b == "dev.dirijor" || strings.has_prefix(b, "dev.dirijor.") do return true
	if b == "com.dirijor" || strings.has_prefix(b, "com.dirijor.") do return true
	if strings.has_prefix(b, "com.cristicretu.diri") do return true
	if b == "app.diri" || strings.has_prefix(b, "app.diri.") do return true
	return false
}

self_guard_is_diri_app_name :: proc(app_name: string) -> bool {
	a := strings.to_lower(strings.trim_space(app_name), context.temp_allocator)
	if len(a) == 0 do return false
	// Never mistake a browser URL (e.g. https://github.com/cristicretu/diri) for the Diri app.
	if strings.has_prefix(a, "http://") || strings.has_prefix(a, "https://") ||
	   strings.has_prefix(a, "file://") || strings.has_prefix(a, "chrome://") ||
	   strings.has_prefix(a, "about:") || strings.has_prefix(a, "data:") {
		return false
	}
	if strings.has_suffix(a, ".app") do a = strings.trim_space(a[:len(a) - 4])
	if strings.has_suffix(a, ".exe") do a = strings.trim_space(a[:len(a) - 4])
	switch a {
	case "diri", "diri-odin", "diri-cua", "dirijor", "diri app", "diri dev", "diri beta":
		return true
	}
	return false
}

self_guard_pid_in_env_list :: proc(pid: i32, env_name: string) -> bool {
	if pid <= 0 do return false
	raw := strings.trim_space(os.get_env(env_name, context.temp_allocator))
	if len(raw) == 0 do return false
	// Split on commas, semicolons, or whitespace.
	i := 0
	for i < len(raw) {
		for i < len(raw) && (raw[i] == ',' || raw[i] == ';' || raw[i] == ' ' || raw[i] == '\t') {
			i += 1
		}
		start := i
		for i < len(raw) && raw[i] != ',' && raw[i] != ';' && raw[i] != ' ' && raw[i] != '\t' {
			i += 1
		}
		if i > start {
			if parsed, ok := strconv.parse_int(raw[start:i]); ok && i32(parsed) == pid {
				return true
			}
		}
	}
	return false
}

// Walks diri-cua's ancestor chain (stopping before PID 1) and returns true iff
// `target_pid` is a direct ancestor AND that ancestor process is Diri itself.
// Unrelated interactive terminals/IDEs (Ghostty, Cursor, Terminal) are NOT
// blocked unless explicitly listed in DIRI_CUA_HOST_PID / DIRI_CUA_PROTECTED_PIDS.
self_guard_is_diri_ancestor_pid :: proc(target_pid: i32) -> bool {
	if target_pid <= 1 do return false
	cur := self_guard_current_pid()
	for _ in 0 ..< 32 {
		ppid := cua_hal_parent_pid(cur)
		if ppid <= 1 || ppid == cur do break
		if ppid == target_pid {
			nbuf: [128]u8
			bbuf: [128]u8
			vbuf: [64]u8
			if cua_hal_app_bundle_info(ppid, &bbuf[0], i32(len(bbuf)), &nbuf[0], i32(len(nbuf)), &vbuf[0], i32(len(vbuf))) {
				if self_guard_is_diri_bundle(cstr_buf_to_string(bbuf[:])) || self_guard_is_diri_app_name(cstr_buf_to_string(nbuf[:])) {
					return true
				}
			}
			abuf: [128]u8
			if cua_hal_app_name(ppid, &abuf[0], i32(len(abuf))) > 0 {
				if self_guard_is_diri_app_name(cstr_buf_to_string(abuf[:])) {
					return true
				}
			}
			return false
		}
		cur = ppid
	}
	return false
}

// Evaluates whether automated mutating input targeting `(surface_id, pid, app_name, bundle_id, title)`
// must be refused. Returns `(true, "self_target_blocked: ...")` when blocked.
self_guard_check_target :: proc(
	surface_id: string,
	pid: i32,
	app_name: string,
	bundle_id: string,
	title: string,
	allocator := context.temp_allocator,
) -> (blocked: bool, reason: string) {
	if self_guard_allow_override() do return false, ""

	label := surface_id
	if len(label) == 0 do label = len(app_name) > 0 ? app_name : (len(bundle_id) > 0 ? bundle_id : title)
	if len(label) == 0 do label = fmt.tprintf("pid:%d", pid)

	if pid > 0 && pid == self_guard_current_pid() {
		return true, fmt.aprintf(
			"self_target_blocked: Refused automated input to protected Diri window (%s, pid=%d: own process)",
			label, pid, allocator = allocator,
		)
	}

	if self_guard_pid_in_env_list(pid, SELF_GUARD_HOST_PID_ENV) {
		return true, fmt.aprintf(
			"self_target_blocked: Refused automated input to protected host session window (%s, pid=%d: %s)",
			label, pid, SELF_GUARD_HOST_PID_ENV, allocator = allocator,
		)
	}

	if self_guard_pid_in_env_list(pid, SELF_GUARD_PROTECTED_PIDS_ENV) {
		return true, fmt.aprintf(
			"self_target_blocked: Refused automated input to protected host window (%s, pid=%d: %s)",
			label, pid, SELF_GUARD_PROTECTED_PIDS_ENV, allocator = allocator,
		)
	}

	eff_app := app_name
	eff_bid := bundle_id
	if pid > 0 && (len(eff_bid) == 0 || len(eff_app) == 0) && surface_id_prefix(surface_id) != "mock" {
		nbuf: [128]u8
		bbuf: [128]u8
		vbuf: [64]u8
		if cua_hal_app_bundle_info(pid, &bbuf[0], i32(len(bbuf)), &nbuf[0], i32(len(nbuf)), &vbuf[0], i32(len(vbuf))) {
			if len(eff_bid) == 0 do eff_bid = strings.clone(cstr_buf_to_string(bbuf[:]), context.temp_allocator)
			if len(eff_app) == 0 do eff_app = strings.clone(cstr_buf_to_string(nbuf[:]), context.temp_allocator)
		}
		if len(eff_app) == 0 {
			abuf: [128]u8
			if cua_hal_app_name(pid, &abuf[0], i32(len(abuf))) > 0 {
				eff_app = strings.clone(cstr_buf_to_string(abuf[:]), context.temp_allocator)
			}
		}
	}

	if self_guard_is_diri_bundle(eff_bid) {
		return true, fmt.aprintf(
			"self_target_blocked: Refused automated input to protected Diri window (%s, bundle=%s)",
			label, eff_bid, allocator = allocator,
		)
	}

	if self_guard_is_diri_app_name(eff_app) {
		return true, fmt.aprintf(
			"self_target_blocked: Refused automated input to protected Diri window (%s, app=%s)",
			label, eff_app, allocator = allocator,
		)
	}

	if self_guard_is_diri_ancestor_pid(pid) {
		return true, fmt.aprintf(
			"self_target_blocked: Refused automated input to protected Diri ancestor window (%s, pid=%d)",
			label, pid, allocator = allocator,
		)
	}

	return false, ""
}

self_guard_check_surface :: proc(
	info: Surface_Info,
	allocator := context.temp_allocator,
) -> (blocked: bool, reason: string) {
	// Browser tabs store a URL in `app_or_url`, never a desktop app name.
	app_name := info.kind == .Browser_Tab ? "" : info.app_or_url
	return self_guard_check_target(info.id, info.pid, app_name, info.bundle_id, info.title, allocator)
}

action_is_mutating :: proc(act: Action) -> bool {
	switch _ in act {
	case Act_Wait_Idle, Act_Watch, Act_Stream, Act_Mute:
		return false
	case Act_Click, Act_Fill, Act_Key, Act_Scroll, Act_Swipe, Act_Drag, Act_Gesture,
	     Act_Hover, Act_Clear, Act_Select, Act_Scroll_To, Act_Scroll_To_Top,
	     Act_Harvest_List, Act_Patch_Text, Act_Menu, Act_Goto, Act_Upload,
	     Act_Dialog, Act_Rewind:
		return true
	}
	return true
}
