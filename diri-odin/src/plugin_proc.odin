package diri

// Diri's side of a plugin's own process (plugin_host.odin): starts it, moves messages, ends it.
//
// Each open plugin has two threads, one reading its socket and one writing. The window never waits
// for either: it takes the newest frame there is, leaves what it has to say, and goes on. A plugin
// that hangs, crashes or floods the socket ends as `stop`, and the tab offers to start it again.

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import posix "../sysport/posix"

PLUGIN_BACKLOG      :: 4 << 20 // unread bytes either way before the plugin counts as stuck
PLUGIN_LOG_LINES    :: 200
PLUGIN_LOG_LINE_MAX :: 4096
PLUGIN_LOG_FILE_MAX :: 1 << 20
PLUGIN_IMAGES       :: 4096
PLUGIN_EXIT_OTHER_BUILD :: 73
PLUGIN_HOST_BUILD       :: "build:" + DIRI_BUILD_TAG

Plugin_Stop :: enum {
	None,
	Changed,  // its files aren't the ones approved
	Error,    // its code threw while drawing or starting
	Too_Long,
	Crashed,
	Refused,  // the system wouldn't close its process off
	Updated,  // Diri was replaced on disk since it started
}

Plugin_Proc :: struct {
	refs:    int, // atomic: the tab, the two threads, and calls still running
	entry:   Plugin_Lock_Entry, // its own copy; read-only once the threads run
	log_to:  string, // a file for the log, when its author runs it from their folder
	perms:   Plugin_Perm_Spec,  // as approved; set before the process starts, read-only after

	mu:      sync.Mutex, // everything below
	cond:    sync.Cond,  // `out` has something, or `closed`/`io_done`
	closed:  bool,       // the tab/caller closed this run (no new work, abort startup)
	io_done: bool,       // the reader thread exited, so the writer thread should exit
	fd:      posix.FD,   // -1: none
	out:     [dynamic]u8,
	window:  [dynamic]u8, // messages only the window can answer, as they came
	fresh:   Plugin_Frame, // the newest frame, not taken yet
	has_fresh: bool,
	cwd:     string, // the project the tab is in
	side:    string, // what it tells the agent beside it
	log:       [dynamic]string,
	logged:    bool, // to its file, in this run
	log_bytes: int,
	stop:      Plugin_Stop,
	detail:  string, // the error, for the plugin's author
	images:  [dynamic]Plugin_Image, // from fs.image, by number; one stays as long as this does
	jobs:    [dynamic]^Plugin_Call, // plugin_calls.odin: waiting for a worker
	workers: int,
	files:    string, // digest of what runs, for one that runs from its author's folder
	checking: bool,
	outdated: bool, // the folder holds something else now

	watches:   [dynamic]Plugin_Watch, // the reading thread's own
	files_rev: u64, // atomic: counts changes in them
}

Plugin_Image :: struct {
	path: string,
	w, h: i32,
}

// A folder it may read, being watched (plugin_watch.c).
Plugin_Watch :: struct {
	folder: string, // "~/notes"
	on:     rawptr,
}

foreign import watch_lib { PLATFORM_LIB }

@(default_calling_convention = "c")
foreign watch_lib {
	diri_folder_watch_start :: proc(path: cstring, changed: proc "c" (rawptr), user: rawptr) -> rawptr ---
	diri_folder_watch_stop :: proc(w: rawptr) ---
}

plugin_proc_start :: proc(e: ^Plugin_Lock_Entry, cwd: string) -> ^Plugin_Proc {
	p := new(Plugin_Proc)
	p.refs = 2
	p.fd = -1
	p.entry = clone_lock_entry(e)
	p.cwd = strings.clone(cwd)
	if e.source == PLUGIN_FROM_FOLDER do p.log_to = strings.clone(plugin_log_path(e.id))
	th := thread.create_and_start_with_poly_data(p, plugin_proc_run, runtime.default_context(), .Normal, true)
	if th == nil {
		p.stop = .Crashed
		p.refs = 1
	}
	return p
}

// The tab is gone, or starts over. The process ends by itself or is ended.
plugin_proc_close :: proc(p: ^Plugin_Proc) {
	if p == nil do return
	sync.mutex_lock(&p.mu)
	p.closed = true
	if p.fd >= 0 do shutdown(c.int(p.fd), 2)
	sync.mutex_unlock(&p.mu)
	sync.cond_signal(&p.cond)
	plugin_proc_unref(p)
}

plugin_proc_ref :: proc(p: ^Plugin_Proc) {
	sync.atomic_add(&p.refs, 1)
}

plugin_proc_unref :: proc(p: ^Plugin_Proc) {
	if sync.atomic_sub(&p.refs, 1) != 1 do return
	plugin_lock_entry_destroy(&p.entry)
	plugin_perm_spec_destroy(&p.perms)
	plugin_frame_destroy(&p.fresh)
	delete(p.log_to)
	delete(p.out)
	delete(p.window)
	delete(p.cwd)
	delete(p.side)
	delete(p.detail)
	delete(p.files)
	for s in p.log do delete(s)
	delete(p.log)
	for im in p.images do delete(im.path)
	delete(p.images)
	for job in p.jobs do plugin_call_free(job)
	delete(p.jobs)
	free(p)
}

// Hands `msg` (whole messages, wire_begin to wire_end) to the plugin. Any thread; never blocks.
plugin_proc_send :: proc(p: ^Plugin_Proc, msg: []u8) {
	sync.mutex_lock(&p.mu)
	stuck := len(p.out) + len(msg) > PLUGIN_BACKLOG
	if stuck do plugin_proc_end(p, .Too_Long)
	else if p.stop == .None && !p.closed && !p.io_done do append(&p.out, ..msg)
	sync.mutex_unlock(&p.mu)
	sync.cond_signal(&p.cond)
}

plugin_proc_event :: proc(p: ^Plugin_Proc, name: string, body := "") {
	b := make([dynamic]u8, context.temp_allocator)
	at := wire_begin(&b, .Event)
	wire_put_str(&b, name)
	wire_put_str(&b, body)
	wire_end(&b, at)
	plugin_proc_send(p, b[:])
}

plugin_proc_reply :: proc(p: ^Plugin_Proc, id: u32, ok: bool, body: string) {
	ok, body := ok, body
	if len(body) > PLUGIN_BACKLOG / 2 do ok, body = false, "the answer is too large"
	b := make([dynamic]u8, context.temp_allocator)
	at := wire_begin(&b, .Reply)
	wire_put(&b, id)
	wire_put(&b, b32(ok))
	wire_put_str(&b, body)
	wire_end(&b, at)
	plugin_proc_send(p, b[:])
}

// Under p.mu. The first reason stays: what follows a stop is only its echo.
@(private = "file")
plugin_proc_end :: proc(p: ^Plugin_Proc, why: Plugin_Stop, detail := "") {
	if p.stop == .None && !p.closed {
		p.stop = why
		p.detail = strings.clone(detail)
	}
	if p.fd >= 0 do shutdown(c.int(p.fd), 2)
}

plugin_proc_log :: proc(p: ^Plugin_Proc, line_in: string) {
	line := line_in[:utf8_prefix_len(line_in, PLUGIN_LOG_LINE_MAX)]
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	if len(p.log) >= PLUGIN_LOG_LINES {
		delete(p.log[0])
		ordered_remove(&p.log, 0)
	}
	append(&p.log, strings.clone(line))
	// For whoever is writing it: `diri-odin --plugin log`.
	if len(p.log_to) == 0 || p.log_bytes >= PLUGIN_LOG_FILE_MAX do return
	flags := os.File_Flags{.Write, .Create} + (p.logged ? {.Append} : {.Trunc})
	p.logged = true
	f, err := os.open(p.log_to, flags, {.Read_User, .Write_User})
	if err != nil do return
	defer os.close(f)
	out := fmt.tprintf("%s\n", line)
	p.log_bytes += len(out)
	_, _ = os.write(f, transmute([]u8)out)
}

plugin_log_path :: proc(id: string) -> string {
	return fmt.tprintf("%s/%s.log", plugins_root_dir(), id)
}

// ── A plugin that is being written ───────────────────────────────────────────

@(private = "file")
plugin_folder_digest :: proc(p: ^Plugin_Proc) -> string {
	files, err := plugin_files_read(p.entry.install_dir)
	return strings.clone(len(err) > 0 ? err : plugin_files_digest(files))
}

// Something may have changed the folder: looks on a thread of its own. `plugin_proc_outdated` says
// what it found, in a frame it asks for.
plugin_proc_check_folder :: proc(p: ^Plugin_Proc) {
	sync.mutex_guard(&p.mu)
	if p.entry.source != PLUGIN_FROM_FOLDER || p.checking || p.closed do return
	p.checking = true
	plugin_proc_ref(p)
	look :: proc(p: ^Plugin_Proc) {
		defer plugin_proc_unref(p)
		defer free_all(context.temp_allocator)
		now := plugin_folder_digest(p)
		defer delete(now)
		sync.mutex_lock(&p.mu)
		p.checking = false
		p.outdated = len(p.files) > 0 && now != p.files
		sync.mutex_unlock(&p.mu)
		if p.outdated do diri_os_request_render()
	}
	if thread.create_and_start_with_poly_data(p, look, runtime.default_context(), .Normal, true) != nil do return
	p.checking = false
	sync.atomic_sub(&p.refs, 1) // not the last: the tab has one
}

plugin_proc_outdated :: proc(p: ^Plugin_Proc) -> bool {
	sync.mutex_guard(&p.mu)
	return p.outdated
}

// ── Pictures and folders it may read ─────────────────────────────────────────

// The number that stands for the picture at `path`. -1: it has too many.
plugin_proc_image_add :: proc(p: ^Plugin_Proc, path: string, w, h: int) -> int {
	sync.mutex_guard(&p.mu)
	for &im, i in p.images do if im.path == path {
		im.w, im.h = i32(w), i32(h) // the file may be another by now
		return i
	}
	if len(p.images) >= PLUGIN_IMAGES do return -1
	append(&p.images, Plugin_Image{strings.clone(path), i32(w), i32(h)})
	return len(p.images) - 1
}

// No path: there is none with that number.
plugin_proc_image :: proc(p: ^Plugin_Proc, id: int) -> Plugin_Image {
	sync.mutex_guard(&p.mu)
	return id >= 0 && id < len(p.images) ? p.images[id] : {}
}

// On the reading thread.
plugin_proc_watch :: proc(p: ^Plugin_Proc, folder: string) {
	for w in p.watches do if w.folder == folder do return
	changed :: proc "c" (user: rawptr) {
		sync.atomic_add(&(^Plugin_Proc)(user).files_rev, 1)
		diri_os_request_render()
	}
	on := diri_folder_watch_start(strings.clone_to_cstring(path_expand_home(folder), context.temp_allocator), changed, p)
	if on == nil do return
	append(&p.watches, Plugin_Watch{strings.clone(folder), on})
}

// ── The plugin's reading thread, from its files to the end of its process ────

@(private = "file")
plugin_proc_run :: proc(p: ^Plugin_Proc) {
	defer plugin_proc_unref(p)
	defer diri_os_request_render()
	defer free_all(context.temp_allocator)

	if p.entry.source == PLUGIN_FROM_FOLDER {
		now := plugin_folder_digest(p)
		sync.mutex_guard(&p.mu)
		p.files = now
	}
	files, m, why := plugin_files_verified(&p.entry)
	if len(why) > 0 {
		sync.mutex_guard(&p.mu)
		plugin_proc_end(p, .Changed, why)
		return
	}
	p.perms, m.perms = m.perms, {}
	code, _ := plugin_file(files, m.entry)
	name := strings.clone(m.entry, context.temp_allocator)
	plugin_manifest_destroy(&m)

	sync.mutex_lock(&p.mu)
	aborted := p.closed
	sync.mutex_unlock(&p.mu)
	if aborted do return

	pid, fd, ok := plugin_proc_spawn()
	if !ok {
		sync.mutex_guard(&p.mu)
		plugin_proc_end(p, .Crashed)
		return
	}
	load := make([dynamic]u8, 0, len(code) + 256, context.temp_allocator)
	at := wire_begin(&load, .Load)
	wire_put_str(&load, name)
	wire_put_str(&load, string(code))
	wire_end(&load, at)

	sync.mutex_lock(&p.mu)
	aborted = p.closed
	if !aborted {
		p.fd = fd
		inject_at(&p.out, 0, ..load[:])
	}
	sync.mutex_unlock(&p.mu)
	free_all(context.temp_allocator)
	if aborted {
		posix.kill(pid, .SIGKILL)
		st: c.int
		for posix.waitpid(pid, &st, {}) < 0 && posix.errno() == .EINTR {}
		posix.close(fd)
		return
	}

	plugin_proc_ref(p)
	writer := thread.create_and_start_with_poly_data(p, plugin_proc_write, runtime.default_context())
	if writer == nil do plugin_proc_unref(p)

	back: Plugin_Frame // filled here, then swapped with p.fresh
	defer plugin_frame_destroy(&back)
	data := make([dynamic]u8, 0, 64 << 10)
	defer delete(data)
	reading: for writer != nil {
		if cap(data) - len(data) < 64 << 10 do reserve(&data, max(2 * cap(data), len(data) + 64 << 10))
		room := raw_data(data)[len(data):cap(data)]
		n := posix.recv(fd, raw_data(room), c.size_t(len(room)), {})
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do break
		(^runtime.Raw_Dynamic_Array)(&data).len += int(n)
		pos := 0
		for {
			start := pos
			kind, body, whole, bad := wire_next(data[:], &pos)
			if bad || (whole && !plugin_proc_message(p, kind, body, data[start:pos], &back)) {
				sync.mutex_guard(&p.mu)
				plugin_proc_end(p, .Crashed)
				break reading
			}
			if !whole do break
		}
		remove_range(&data, 0, pos)
		free_all(context.temp_allocator)
	}

	for w in p.watches {
		diri_folder_watch_stop(w.on)
		delete(w.folder)
	}
	delete(p.watches)
	p.watches = nil
	// It has already given its exit code when the socket closes, so this can't change it.
	posix.kill(pid, .SIGKILL)
	status: c.int
	for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	sync.mutex_lock(&p.mu)
	switch posix.WEXITSTATUS(status) {
	case PLUGIN_EXIT_TOO_LONG:    plugin_proc_end(p, .Too_Long)
	case PLUGIN_EXIT_UNSAFE:      plugin_proc_end(p, .Refused)
	case PLUGIN_EXIT_OTHER_BUILD: plugin_proc_end(p, .Updated)
	case:                         plugin_proc_end(p, .Crashed)
	}
	p.fd = -1
	p.io_done = true
	sync.mutex_unlock(&p.mu)
	shutdown(c.int(fd), 2)
	sync.cond_signal(&p.cond)
	if writer != nil {
		thread.join(writer)
		thread.destroy(writer)
	}
	posix.close(fd)
}

@(private = "file")
plugin_proc_write :: proc(p: ^Plugin_Proc) {
	defer plugin_proc_unref(p)
	batch: [dynamic]u8
	defer delete(batch)
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	for {
		for len(p.out) == 0 && !p.closed && !p.io_done do sync.cond_wait(&p.cond, &p.mu)
		if p.closed || p.io_done do return
		clear(&batch)
		batch, p.out = p.out, batch
		fd := p.fd
		sync.mutex_unlock(&p.mu)
		rest := batch[:]
		for len(rest) > 0 {
			n := posix.send(fd, raw_data(rest), c.size_t(len(rest)), {})
			if n < 0 && posix.errno() == .EINTR do continue
			if n <= 0 do break // it closed: the reading thread finds out why
			rest = rest[n:]
		}
		sync.mutex_lock(&p.mu)
	}
}

@(private = "file")
plugin_proc_spawn :: proc() -> (pid: posix.pid_t, fd: posix.FD, ok: bool) {
	diri_posix_ignore_sigpipe()
	path: [1024]u8
	n := diri_exe_path(raw_data(path[:]), len(path) - 1)
	if n <= 0 do return
	sv: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, .IP, &sv) != .OK do return
	remote_fd_flags(sv[0], false)
	when ODIN_OS != .Windows { // room for a whole frame, so sending one is one step
		size := c.int(512 << 10)
		for s in sv {
			posix.setsockopt(s, posix.SOL_SOCKET, .SNDBUF, &size, size_of(size))
			posix.setsockopt(s, posix.SOL_SOCKET, .RCVBUF, &size, size_of(size))
		}
	}
	fa: [256]u8 // opaque, as in remote_spawn_proc
	at: [512]u8
	posix_spawn_file_actions_init(&fa)
	posix_spawn_file_actions_adddup2(&fa, c.int(sv[1]), 0)
	posix_spawn_file_actions_adddup2(&fa, c.int(sv[1]), 1)
	posix_spawn_file_actions_adddup2(&fa, 2, 2)
	posix_spawnattr_init(&at)
	posix_spawnattr_setflags(&at, REMOTE_SPAWN_FLAGS)
	argv := [?]cstring{cstring(raw_data(path[:])), "--plugin-host", PLUGIN_HOST_BUILD, nil}
	// Nothing of the person's environment, which can hold keys. These two are how a system finds its
	// own libraries.
	env := make([dynamic]cstring, 0, 4, context.temp_allocator)
	for key in ([]string{"SYSTEMROOT", "LD_LIBRARY_PATH"}) {
		if v, has := os.lookup_env(key, context.temp_allocator); has do append(&env, fmt.ctprintf("%s=%s", key, v))
	}
	append(&env, nil)
	r := posix.posix_spawn(&pid, argv[0], &fa, &at, raw_data(argv[:]), raw_data(env))
	posix_spawn_file_actions_destroy(&fa)
	posix_spawnattr_destroy(&at)
	posix.close(sv[1])
	if r != .NONE {
		posix.close(sv[0])
		return
	}
	return pid, sv[0], true
}

// One message from the plugin. False: it isn't one a plugin sends.
@(private = "file")
plugin_proc_message :: proc(p: ^Plugin_Proc, kind: Plugin_Msg, body, whole: []u8, back: ^Plugin_Frame) -> bool {
	r := Wire_Reader{data = body}
	#partial switch kind {
	case .Frame:
		plugin_frame_read(body, back) or_return
		sync.mutex_lock(&p.mu)
		p.fresh, back^ = back^, p.fresh
		p.has_fresh = true
		sync.mutex_unlock(&p.mu)
		diri_os_request_render()
	case .Call:
		id := wire_get(&r, u32)
		name, arg := wire_get_str(&r), wire_get_str(&r)
		if r.bad do return false
		if spec, known := plugin_call_find(name); known && spec.at == .Window do return plugin_proc_to_window(p, whole)
		plugin_call_start(p, id, name, arg) // plugin_calls.odin
	case .Measure, .Set_Input, .Scroll_To:
		return plugin_proc_to_window(p, whole)
	case .Context:
		text := wire_get_str(&r)
		text = text[:utf8_prefix_len(text, PLUGIN_SIDE_CTX_MAX * 4)]
		sync.mutex_guard(&p.mu)
		delete(p.side)
		p.side = strings.clone(text)
	case .Log:
		is_err := wire_get(&r, u32) != 0
		msg := wire_get_str(&r)
		msg = msg[:utf8_prefix_len(msg, PLUGIN_LOG_LINE_MAX)]
		plugin_proc_log(p, fmt.tprintf("%s%s", is_err ? "error: " : "", msg))
	case .Fault:
		too_long := bool(wire_get(&r, b32))
		text := wire_get_str(&r)
		text = text[:utf8_prefix_len(text, PLUGIN_LOG_LINE_MAX)]
		plugin_proc_log(p, fmt.tprintf("stopped%s: %s", too_long ? ", it took too long" : "", text))
		sync.mutex_guard(&p.mu)
		plugin_proc_end(p, too_long ? .Too_Long : .Error, text)
	case:
		return false
	}
	return !r.bad
}

@(private = "file")
plugin_proc_to_window :: proc(p: ^Plugin_Proc, msg: []u8) -> bool {
	sync.mutex_lock(&p.mu)
	room := len(p.window) + len(msg) <= PLUGIN_BACKLOG
	if room do append(&p.window, ..msg)
	sync.mutex_unlock(&p.mu)
	diri_os_request_render()
	return room
}

// Whether the process is there and hasn't stopped.
plugin_proc_stopped :: proc(p: ^Plugin_Proc) -> (why: Plugin_Stop, detail: string) {
	sync.mutex_guard(&p.mu)
	return p.stop, p.stop == .None ? "" : strings.clone(p.detail, context.temp_allocator)
}

// ── What the window takes and leaves ─────────────────────────────────────────

// Swaps the newest frame into `into`, if there is one it hasn't had.
plugin_proc_take_frame :: proc(p: ^Plugin_Proc, into: ^Plugin_Frame) {
	sync.mutex_guard(&p.mu)
	if !p.has_fresh do return
	p.has_fresh = false
	into^, p.fresh = p.fresh, into^
}

// Adds the messages for the window to `inbox`.
plugin_proc_take_window :: proc(p: ^Plugin_Proc, inbox: ^[dynamic]u8) {
	sync.mutex_guard(&p.mu)
	append(inbox, ..p.window[:])
	clear(&p.window)
}

plugin_proc_set_cwd :: proc(p: ^Plugin_Proc, cwd: string) {
	sync.mutex_guard(&p.mu)
	delete(p.cwd)
	p.cwd = strings.clone(cwd)
}

plugin_proc_side :: proc(p: ^Plugin_Proc) -> string {
	sync.mutex_guard(&p.mu)
	return strings.clone(p.side, context.temp_allocator)
}
