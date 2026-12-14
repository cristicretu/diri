#+build windows
package cua

import "core:fmt"
import "core:os"
import "core:strings"
import win32 "core:sys/windows"

// ═════════════════════════════════════════════════════════════════════════════
// WINDOWS CROSS-PROCESS MULTI-AGENT COORDINATOR (Win32 `LockFileEx`)
//
// Same crash-safe kernel-backed locking semantics as POSIX `flock`:
// Windows kernel releases `LockFileEx` locks immediately when a handle or
// process terminates, so stale locks can never accumulate.
// ═════════════════════════════════════════════════════════════════════════════

Coord_Lease_Slot :: struct {
	active:     bool,
	surface_id: string,
	agent_id:   string,
	lock_path:  string,
	handle:     win32.HANDLE,
}

Coord_State :: struct {
	leases:          [MAX_SESSIONS]Coord_Lease_Slot,
	browser_client:  win32.HANDLE,
	browser_cl_path: string,
}

@(thread_local) g_coord: Coord_State

coord_dir :: proc(allocator := context.temp_allocator) -> string {
	if d := os.get_env("DIRI_CUA_COORD_DIR", context.temp_allocator); len(d) > 0 {
		return strings.clone(d, allocator)
	}
	when ODIN_TEST {
		return fmt.aprintf("%s/diri-cua-test-coord-%d", cua_tmp_dir(), os.get_pid(), allocator = allocator)
	}
	return fmt.aprintf("%s/Diri Odin/cua-coord", cua_local_appdata_dir(), allocator = allocator)
}

@(private = "file")
coord_ensure_dir :: proc(dir: string) -> bool {
	if len(dir) == 0 do return false
	if !os.exists(dir) {
		_ = os.make_directory_all(dir)
	}
	return os.exists(dir)
}

@(private = "file")
coord_open_lockfile :: proc(path: string, create := true) -> win32.HANDLE {
	w := win32.utf8_to_wstring(path, context.temp_allocator)
	disp: win32.DWORD = create ? win32.OPEN_ALWAYS : win32.OPEN_EXISTING
	// Non-inheritable (lpSecurityAttributes = nil): child processes (e.g. Chrome) never inherit locks!
	h := win32.CreateFileW(
		w,
		win32.GENERIC_READ | win32.GENERIC_WRITE,
		win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE,
		nil,
		disp,
		win32.FILE_ATTRIBUTE_NORMAL,
		nil,
	)
	return h
}

@(private = "file")
coord_lock_handle :: proc(h: win32.HANDLE, nonblocking: bool) -> bool {
	if h == nil || h == win32.INVALID_HANDLE_VALUE do return false
	ov: win32.OVERLAPPED
	flags: win32.DWORD = win32.LOCKFILE_EXCLUSIVE_LOCK
	if nonblocking do flags |= win32.LOCKFILE_FAIL_IMMEDIATELY
	return bool(win32.LockFileEx(h, flags, 0, 1, 0, &ov))
}

@(private = "file")
coord_unlock_handle :: proc(h: win32.HANDLE) {
	if h == nil || h == win32.INVALID_HANDLE_VALUE do return
	ov: win32.OVERLAPPED
	_ = win32.UnlockFileEx(h, 0, 1, 0, &ov)
}

@(private = "file")
coord_surface_lock_path :: proc(surface_id: string, allocator := context.temp_allocator) -> string {
	h := fnv1a_str(FNV1A_OFFSET, surface_id)
	return fmt.aprintf("%s/lease-%016x.lock", coord_dir(), h, allocator = allocator)
}

coord_lease_acquire :: proc(surface_id, agent_id: string) -> (ok: bool, owner_err: string) {
	if strings.has_prefix(surface_id, "mock:") do return true, ""
	dir := coord_dir()
	if !coord_ensure_dir(dir) do return true, ""

	for i in 0 ..< MAX_SESSIONS {
		s := &g_coord.leases[i]
		if s.active && s.surface_id == surface_id {
			if s.agent_id == agent_id || len(agent_id) == 0 do return true, ""
			return false, fmt.tprintf("surface %s is already leased by %s", surface_id, s.agent_id)
		}
	}

	free_idx := -1
	for i in 0 ..< MAX_SESSIONS {
		if !g_coord.leases[i].active {
			free_idx = i
			break
		}
	}
	if free_idx < 0 do return false, fmt.tprintf("all %d cross-process lease slots are in use", MAX_SESSIONS)

	path := coord_surface_lock_path(surface_id)
	h := coord_open_lockfile(path, true)
	if h == nil || h == win32.INVALID_HANDLE_VALUE do return true, ""

	if !coord_lock_handle(h, true) {
		win32.CloseHandle(h)
		holder := "another agent"
		if data, rerr := os.read_entire_file(path, context.temp_allocator); rerr == nil && len(data) > 0 {
			lines := strings.split_lines(string(data), context.temp_allocator)
			if len(lines) >= 2 && len(lines[1]) > 0 {
				holder = fmt.tprintf("%s (pid %s)", lines[1], lines[0])
			} else if len(lines) >= 1 && len(lines[0]) > 0 {
				holder = fmt.tprintf("pid %s", lines[0])
			}
		}
		return false, fmt.tprintf("surface %s is leased by %s", surface_id, holder)
	}

	// Write owner metadata cleanly (offset >= 1 is unlocked, or write at offset 0 while we own the lock)
	_ = win32.SetFilePointer(h, 0, nil, win32.FILE_BEGIN)
	_ = win32.SetEndOfFile(h)
	meta := fmt.tprintf("%d\n%s\n%s\n", os.get_pid(), agent_id, surface_id)
	written: win32.DWORD
	_ = win32.WriteFile(h, raw_data(meta), win32.DWORD(len(meta)), &written, nil)

	g_coord.leases[free_idx] = Coord_Lease_Slot{
		active     = true,
		surface_id = strings.clone(surface_id),
		agent_id   = strings.clone(agent_id),
		lock_path  = strings.clone(path),
		handle     = h,
	}
	return true, ""
}

coord_lease_release :: proc(surface_id: string) {
	if strings.has_prefix(surface_id, "mock:") do return
	for i in 0 ..< MAX_SESSIONS {
		s := &g_coord.leases[i]
		if s.active && s.surface_id == surface_id {
			coord_unlock_handle(s.handle)
			win32.CloseHandle(s.handle)
			_ = os.remove(s.lock_path)
			delete(s.surface_id)
			delete(s.agent_id)
			delete(s.lock_path)
			s^ = {}
			return
		}
	}
}

coord_lease_owner :: proc(surface_id: string, allocator := context.temp_allocator) -> string {
	if strings.has_prefix(surface_id, "mock:") do return ""
	for i in 0 ..< MAX_SESSIONS {
		if g_coord.leases[i].active && g_coord.leases[i].surface_id == surface_id {
			return strings.clone(g_coord.leases[i].agent_id, allocator)
		}
	}
	path := coord_surface_lock_path(surface_id)
	if !os.exists(path) do return ""
	h := coord_open_lockfile(path, false)
	if h == nil || h == win32.INVALID_HANDLE_VALUE do return ""
	defer win32.CloseHandle(h)
	if coord_lock_handle(h, true) {
		coord_unlock_handle(h)
		return ""
	}
	return strings.clone("other-agent", allocator)
}

coord_release_all :: proc() {
	for i in 0 ..< MAX_SESSIONS {
		s := &g_coord.leases[i]
		if !s.active do continue
		coord_unlock_handle(s.handle)
		win32.CloseHandle(s.handle)
		_ = os.remove(s.lock_path)
		delete(s.surface_id)
		delete(s.agent_id)
		delete(s.lock_path)
		s^ = {}
	}
	coord_browser_unregister_client()
}

Coord_Guard :: struct {
	handle: win32.HANDLE,
}

coord_pid_lock :: proc(pid: i32) -> Coord_Guard {
	if pid <= 0 do return {}
	dir := coord_dir()
	if !coord_ensure_dir(dir) do return {}
	path := fmt.tprintf("%s/pid-%d.lock", dir, pid)
	h := coord_open_lockfile(path, true)
	if h == nil || h == win32.INVALID_HANDLE_VALUE do return {}
	if !coord_lock_handle(h, false) {
		win32.CloseHandle(h)
		return {}
	}
	return {handle = h}
}

coord_pid_unlock :: proc(g: Coord_Guard) {
	if g.handle == nil || g.handle == win32.INVALID_HANDLE_VALUE do return
	coord_unlock_handle(g.handle)
	win32.CloseHandle(g.handle)
}

coord_browser_launch_lock :: proc(profile_dir: string) -> Coord_Guard {
	dir := coord_dir()
	if !coord_ensure_dir(dir) do return {}
	h := fnv1a_str(FNV1A_OFFSET, profile_dir)
	path := fmt.tprintf("%s/browser-launch-%016x.lock", dir, h)
	fh := coord_open_lockfile(path, true)
	if fh == nil || fh == win32.INVALID_HANDLE_VALUE do return {}
	if !coord_lock_handle(fh, false) {
		win32.CloseHandle(fh)
		return {}
	}
	return {handle = fh}
}

coord_browser_register_client :: proc(profile_dir: string) {
	if g_coord.browser_client != nil && g_coord.browser_client != win32.INVALID_HANDLE_VALUE do return
	dir := coord_dir()
	if !coord_ensure_dir(dir) do return
	h := fnv1a_str(FNV1A_OFFSET, profile_dir)
	path := fmt.tprintf("%s/browser-client-%016x-%d.lock", dir, h, os.get_pid())
	fh := coord_open_lockfile(path, true)
	if fh == nil || fh == win32.INVALID_HANDLE_VALUE do return
	if coord_lock_handle(fh, true) {
		g_coord.browser_client = fh
		g_coord.browser_cl_path = strings.clone(path)
	} else {
		win32.CloseHandle(fh)
	}
}

coord_browser_unregister_client :: proc() {
	if g_coord.browser_client != nil && g_coord.browser_client != win32.INVALID_HANDLE_VALUE {
		coord_unlock_handle(g_coord.browser_client)
		win32.CloseHandle(g_coord.browser_client)
		_ = os.remove(g_coord.browser_cl_path)
		delete(g_coord.browser_cl_path)
		g_coord.browser_client = nil
		g_coord.browser_cl_path = ""
	}
}

coord_browser_has_other_clients :: proc(profile_dir: string) -> bool {
	dir := coord_dir()
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return false
	h := fnv1a_str(FNV1A_OFFSET, profile_dir)
	prefix := fmt.tprintf("browser-client-%016x-", h)
	my_name := fmt.tprintf("browser-client-%016x-%d.lock", h, os.get_pid())

	for fi in entries {
		if !strings.has_prefix(fi.name, prefix) || !strings.has_suffix(fi.name, ".lock") do continue
		if fi.name == my_name do continue
		fh := coord_open_lockfile(fi.fullpath, false)
		if fh == nil || fh == win32.INVALID_HANDLE_VALUE do continue
		if !coord_lock_handle(fh, true) {
			win32.CloseHandle(fh)
			return true
		}
		coord_unlock_handle(fh)
		win32.CloseHandle(fh)
		_ = os.remove(fi.fullpath)
	}
	return false
}

coord_wait_stdin_ready :: proc(timeout_ms: i32) -> i32 {
	_ = timeout_ms
	return 1
}
