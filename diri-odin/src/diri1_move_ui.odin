package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"

// Where Diri 1.0 lives, and bringing its schedules over (paused) when the app starts. Nothing
// here asks the person anything: the daemon turns them on itself once 1.0 has closed
// (diri1_takeover.odin).

D1m_State :: struct {
	auto_done:  bool,
	auto_lines: [dynamic]string,
	// Renders and tests: never touch the network or the disk
	fixture:    bool,
}

g_d1m: D1m_State

d1m_dir :: proc() -> string {
	if v, ok := os.lookup_env("DIRIJOR_APP_SUPPORT", context.temp_allocator); ok && len(v) > 1 && v[0] == '/' do return strings.trim_right(v, "/")
	home := strings.trim_right(os.get_env("HOME", context.temp_allocator), "/")
	return fmt.tprintf("%s/Library/Application Support/Dirijor", home)
}

d1m_sock :: proc() -> string {
	return fmt.tprintf("%s/daemon.sock", d1m_dir())
}

// ── Schedules at launch ─────────────────────────────────────────────────────

// First schedule state from the daemon: bring 1.0's schedules over (paused) if there are new
// ones. Read-only on 1.0's side; the daemon skips ids it already has.
d1_sched_auto_import :: proc() {
	when ODIN_TEST do return
	if g_d1m.auto_done || wl.headless || g_d1m.fixture do return
	g_d1m.auto_done = true
	if wl_diri1_import_off() do return
	diri_os_dispatch_async_bg(d1m_auto_work, d1m_auto_done, nil)
}

@(private = "file")
d1m_auto_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	dir := d1m_dir()
	list := d1_sched_read_db(fmt.tprintf("%s/%s", dir, D1_SCHED_DB), context.temp_allocator)
	if len(list) == 0 do return
	p := D1_Plan{list = list, hosts = d1_read_hosts(dir, context.temp_allocator)}
	d1_plan_import_lines(&p, &g_d1m.auto_lines, runtime.heap_allocator())
}

@(private = "file")
d1m_auto_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	for l in g_d1m.auto_lines {
		_ = daemon_client_write_line(&g_app.client, l)
		delete(l, runtime.heap_allocator())
	}
	delete(g_d1m.auto_lines)
	g_d1m.auto_lines = nil
}
