#+build !windows
package cua

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

// ═════════════════════════════════════════════════════════════════════════════
// CROSS-PROCESS MULTI-AGENT COORDINATOR (OS-KERNEL POSIX `flock`)
//
// Enables 10+ independent `diri-cua mcp` processes to run in full parallel
// without a single-point-of-failure daemon and with ZERO stale locks on crash:
//   1. Per-surface exclusive leases (`lease-<hash>.lock`):
//      Two agents targeting the SAME desktop window, simulator, or tab get a
//      clean `surface_leased` error; agents on DIFFERENT surfaces run with
//      zero contention. Kernel releases locks instantly if a process dies.
//   2. Per-PID background mutation lock (`pid-<pid>.lock`):
//      Serializes only the microsecond SkyLight/CGEvent post to the SAME PID
//      so two agents hitting different windows of one app never interleave
//      MouseDown/MouseUp. Different PIDs run 100% concurrently.
//   3. Headless browser launch & client refcount (`browser-launch.lock`,
//      `browser-client-<pid>.lock`):
//      Prevents SingletonLock races when 10 agents cold-start simultaneously
//      and stops exiting agents from closing Chrome under active peers.
// ═════════════════════════════════════════════════════════════════════════════

LOCK_SH :: c.int(1)
LOCK_EX :: c.int(2)
LOCK_NB :: c.int(4)
LOCK_UN :: c.int(8)

foreign import libc_coord "system:c"
@(default_calling_convention = "c")
foreign libc_coord {
	flock :: proc(fd: c.int, operation: c.int) -> c.int ---
}

Coord_Lease_Slot :: struct {
	active:     bool,
	surface_id: string,
	agent_id:   string,
	lock_path:  string,
	fd:         posix.FD,
}

Coord_State :: struct {
	leases:          [MAX_SESSIONS]Coord_Lease_Slot,
	browser_client:  posix.FD,
	browser_cl_path: string,
}

@(thread_local) g_coord: Coord_State

coord_dir :: proc(allocator := context.temp_allocator) -> string {
	if d := os.get_env("DIRI_CUA_COORD_DIR", context.temp_allocator); len(d) > 0 {
		return strings.clone(d, allocator)
	}
	when ODIN_TEST {
		tmp := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
		return fmt.aprintf("%s/diri-cua-test-coord-%d", len(tmp) > 0 ? tmp : "/tmp", posix.getpid(), allocator = allocator)
	}
	when ODIN_OS == .Darwin {
		home := os.get_env("HOME", context.temp_allocator)
		if len(home) == 0 do return strings.clone("/tmp/diri-cua-coord", allocator)
		return fmt.aprintf("%s/Library/Application Support/Diri Odin/cua-coord", home, allocator = allocator)
	} else {
		if xdg := os.get_env("XDG_RUNTIME_DIR", context.temp_allocator); len(xdg) > 0 {
			return fmt.aprintf("%s/diri-odin/cua-coord", strings.trim_right(xdg, "/"), allocator = allocator)
		}
		home := os.get_env("HOME", context.temp_allocator)
		if len(home) == 0 do return strings.clone("/tmp/diri-cua-coord", allocator)
		return fmt.aprintf("%s/.local/share/diri-odin/cua-coord", home, allocator = allocator)
	}
}

@(private = "file")
coord_ensure_dir :: proc(dir: string) -> bool {
	if len(dir) == 0 do return false
	if !os.exists(dir) {
		_ = os.make_directory_all(dir, {.Read_User, .Write_User, .Execute_User})
	}
	cpath := strings.clone_to_cstring(dir, context.temp_allocator)
	_ = posix.chmod(cpath, {.IRUSR, .IWUSR, .IXUSR})
	return os.exists(dir)
}

@(private = "file")
coord_open_lockfile :: proc(path: string) -> posix.FD {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	return posix.open(cpath, {.RDWR, .CREAT, .CLOEXEC}, {.IRUSR, .IWUSR})
}

@(private = "file")
coord_surface_lock_path :: proc(surface_id: string, allocator := context.temp_allocator) -> string {
	h := fnv1a_str(FNV1A_OFFSET, surface_id)
	return fmt.aprintf("%s/lease-%016x.lock", coord_dir(), h, allocator = allocator)
}

// Acquires a kernel-backed cross-process exclusive lease on `surface_id`.
// Mock surfaces bypass disk locking so unit tests stay pure in-memory.
coord_lease_acquire :: proc(surface_id, agent_id: string) -> (ok: bool, owner_err: string) {
	if strings.has_prefix(surface_id, "mock:") do return true, ""
	dir := coord_dir()
	if !coord_ensure_dir(dir) do return true, "" // degrade open if dir unavailable

	// Already held by this process?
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
	fd := coord_open_lockfile(path)
	if fd < 0 do return true, ""

	if flock(c.int(fd), LOCK_EX | LOCK_NB) != 0 {
		// Read holder metadata from the locked file (non-blocking read).
		buf: [256]u8
		n := posix.read(fd, &buf[0], len(buf) - 1)
		posix.close(fd)
		holder := "another agent"
		if n > 0 {
			lines := strings.split_lines(string(buf[:n]), context.temp_allocator)
			if len(lines) >= 2 && len(lines[1]) > 0 {
				holder = fmt.tprintf("%s (pid %s)", lines[1], lines[0])
			} else if len(lines) >= 1 && len(lines[0]) > 0 {
				holder = fmt.tprintf("pid %s", lines[0])
			}
		}
		return false, fmt.tprintf("surface %s is leased by %s", surface_id, holder)
	}

	// Write owner metadata cleanly.
	_ = posix.ftruncate(fd, 0)
	_ = posix.lseek(fd, 0, .SET)
	meta := fmt.tprintf("%d\n%s\n%s\n", posix.getpid(), agent_id, surface_id)
	_ = posix.write(fd, raw_data(meta), len(meta))

	g_coord.leases[free_idx] = Coord_Lease_Slot{
		active     = true,
		surface_id = strings.clone(surface_id),
		agent_id   = strings.clone(agent_id),
		lock_path  = strings.clone(path),
		fd         = fd,
	}
	return true, ""
}

coord_lease_release :: proc(surface_id: string) {
	if strings.has_prefix(surface_id, "mock:") do return
	for i in 0 ..< MAX_SESSIONS {
		s := &g_coord.leases[i]
		if s.active && s.surface_id == surface_id {
			_ = flock(c.int(s.fd), LOCK_UN)
			posix.close(s.fd)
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
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fd := posix.open(cpath, {.CLOEXEC})
	if fd < 0 do return ""
	defer posix.close(fd)
	// If we can grab LOCK_EX|LOCK_NB, no live process holds it!
	if flock(c.int(fd), LOCK_EX | LOCK_NB) == 0 {
		_ = flock(c.int(fd), LOCK_UN)
		return ""
	}
	buf: [256]u8
	n := posix.read(fd, &buf[0], len(buf) - 1)
	if n <= 0 do return strings.clone("other-agent", allocator)
	lines := strings.split_lines(string(buf[:n]), context.temp_allocator)
	if len(lines) >= 2 && len(lines[1]) > 0 {
		return strings.clone(lines[1], allocator)
	}
	return strings.clone("other-agent", allocator)
}

coord_release_all :: proc() {
	for i in 0 ..< MAX_SESSIONS {
		s := &g_coord.leases[i]
		if !s.active do continue
		_ = flock(c.int(s.fd), LOCK_UN)
		posix.close(s.fd)
		_ = os.remove(s.lock_path)
		delete(s.surface_id)
		delete(s.agent_id)
		delete(s.lock_path)
		s^ = {}
	}
	coord_browser_unregister_client()
}

// ── Per-PID Background Mutation Serialization ────────────────────────────────

Coord_Guard :: struct {
	fd: posix.FD,
}

coord_pid_lock :: proc(pid: i32) -> Coord_Guard {
	if pid <= 0 do return {fd = -1}
	dir := coord_dir()
	if !coord_ensure_dir(dir) do return {fd = -1}
	path := fmt.tprintf("%s/pid-%d.lock", dir, pid)
	fd := coord_open_lockfile(path)
	if fd < 0 do return {fd = -1}
	if flock(c.int(fd), LOCK_EX) != 0 {
		posix.close(fd)
		return {fd = -1}
	}
	return {fd = fd}
}

coord_pid_unlock :: proc(g: Coord_Guard) {
	if g.fd < 0 do return
	_ = flock(c.int(g.fd), LOCK_UN)
	posix.close(g.fd)
}

// ── Headless Browser Launch Lock & Live-Client Refcounting ───────────────────

coord_browser_launch_lock :: proc(profile_dir: string) -> Coord_Guard {
	dir := coord_dir()
	if !coord_ensure_dir(dir) do return {fd = -1}
	h := fnv1a_str(FNV1A_OFFSET, profile_dir)
	path := fmt.tprintf("%s/browser-launch-%016x.lock", dir, h)
	fd := coord_open_lockfile(path)
	if fd < 0 do return {fd = -1}
	if flock(c.int(fd), LOCK_EX) != 0 {
		posix.close(fd)
		return {fd = -1}
	}
	return {fd = fd}
}

coord_browser_register_client :: proc(profile_dir: string) {
	if g_coord.browser_client > 0 do return
	dir := coord_dir()
	if !coord_ensure_dir(dir) do return
	h := fnv1a_str(FNV1A_OFFSET, profile_dir)
	path := fmt.tprintf("%s/browser-client-%016x-%d.lock", dir, h, posix.getpid())
	fd := coord_open_lockfile(path)
	if fd < 0 do return
	if flock(c.int(fd), LOCK_EX | LOCK_NB) == 0 {
		g_coord.browser_client = fd
		g_coord.browser_cl_path = strings.clone(path)
	} else {
		posix.close(fd)
	}
}

coord_browser_unregister_client :: proc() {
	if g_coord.browser_client > 0 {
		_ = flock(c.int(g_coord.browser_client), LOCK_UN)
		posix.close(g_coord.browser_client)
		_ = os.remove(g_coord.browser_cl_path)
		delete(g_coord.browser_cl_path)
		g_coord.browser_client = 0
		g_coord.browser_cl_path = ""
	}
}

// Returns true if ANY OTHER live `diri-cua` process is currently using this headless browser profile.
coord_browser_has_other_clients :: proc(profile_dir: string) -> bool {
	dir := coord_dir()
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return false
	h := fnv1a_str(FNV1A_OFFSET, profile_dir)
	prefix := fmt.tprintf("browser-client-%016x-", h)
	my_name := fmt.tprintf("browser-client-%016x-%d.lock", h, posix.getpid())

	for fi in entries {
		if !strings.has_prefix(fi.name, prefix) || !strings.has_suffix(fi.name, ".lock") do continue
		if fi.name == my_name do continue
		cpath := strings.clone_to_cstring(fi.fullpath, context.temp_allocator)
		fd := posix.open(cpath, {.RDWR, .CLOEXEC})
		if fd < 0 do continue
		if flock(c.int(fd), LOCK_EX | LOCK_NB) != 0 {
			posix.close(fd)
			return true // Another live process holds this client lock!
		}
		// Stale leftover from a crashed peer: clean it up safely.
		_ = flock(c.int(fd), LOCK_UN)
		posix.close(fd)
		_ = os.remove(fi.fullpath)
	}
	return false
}

// Waits up to `timeout_ms` for stdin to become readable (returns 1 if ready/EOF, 0 on timeout).
// Used by `mcp_run_stdio` to periodically reap idle surface leases while awaiting the next tool call.
coord_wait_stdin_ready :: proc(timeout_ms: i32) -> i32 {
	pfd := posix.pollfd{
		fd     = posix.STDIN_FILENO,
		events = {.IN},
	}
	rc := posix.poll(&pfd, 1, c.int(timeout_ms))
	if rc > 0 do return 1
	if rc == 0 do return 0
	return 1 // on EINTR/error, let caller proceed to read/handle
}
