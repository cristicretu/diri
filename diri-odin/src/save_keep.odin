package diri

// What couldn't be written is kept in memory and written as soon as it can be.
//
// A full disk, or a folder that can't be written for a while, used to lose whatever was saved in
// that time: nobody looked at the result, and nothing tried again. Now the newest version of each
// file, and every record meant for a journal, waits here. A thread tries once a second and ends
// when nothing is left, so this costs nothing while saving works. The person is told after two
// seconds of it (store_notice.odin), and the line goes when everything is on the disk.
//
// Kept only as long as the process lives: a daemon with something here stays (daemon_rest.odin) and
// doesn't hand over to another one (daemon_handoff.odin).

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"

Save_Trouble :: enum u8 {
	None,
	Blocked,
	Full, // no room on the disk
}

@(private = "file")
Kept :: struct {
	path:   string,
	body:   [dynamic]u8, // the whole file, or the records to add to it, in order
	record: bool,
	full:   bool, // why the last try failed
	tries:  uint, // that failed although there seemed to be room
	wait:   int,  // passes to sit out, unless more room comes
	room:   i64,  // free when it failed
}

KEPT_RECORDS_MAX :: 64 << 20 // per journal

@(private = "file")
g_mu: sync.Mutex // also held while writing, so an older version never lands on a newer one
@(private = "file")
g_kept: [dynamic]Kept // heap
@(private = "file")
g_running: bool
@(private = "file")
g_passes: int // since something was first kept
@(private = "file")
g_trouble: Save_Trouble

@(private = "file")
kept_find :: proc(path: string) -> int {
	for &k, i in g_kept do if k.path == path do return i
	return -1
}

// Free room beyond what is written, for the disk's own bookkeeping.
@(private = "file")
fits :: proc(room: i64, n: int) -> bool {
	return room < 0 || room >= i64(n) + 64 << 10
}

@(private = "file")
kept_drop :: proc(i: int) {
	delete(g_kept[i].path)
	delete(g_kept[i].body)
	ordered_remove(&g_kept, i)
}

@(private = "file")
kept_put :: proc(path, body: string, record: bool, rc: i32) {
	context.allocator = runtime.heap_allocator()
	i := kept_find(path)
	if i < 0 {
		i = len(g_kept)
		append(&g_kept, Kept{path = strings.clone(path), record = record})
		dlog_as("diri", "%s: couldn't be saved (%s); trying until it can be", path, rc == -2 ? "the disk is full" : "can't be written")
	}
	k := &g_kept[i]
	k.full = rc == -2
	if !record do clear(&k.body)
	if len(k.body) + len(body) > KEPT_RECORDS_MAX do return
	append(&k.body, body)
	when !ODIN_TEST do if !g_running {
		g_running = true
		g_passes = 0
		_ = thread.create_and_start(kept_thread, init_context = runtime.default_context(), self_cleanup = true)
	}
}

// Replaces the file, as store_save does. False: not yet, but `body` is kept and will be.
save_or_keep :: proc(path, body: string) -> bool {
	if !store_may_write(path) do return false
	sync.mutex_guard(&g_mu)
	i := kept_find(path)
	if i >= 0 && !fits(diri_file_room(strings.clone_to_cstring(path, context.temp_allocator)), len(body)) {
		kept_put(path, body, false, -2)
		return false
	}
	rc := diri_atomic_write_file_keep_prev(strings.clone_to_cstring(path, context.temp_allocator), raw_data(body), i32(len(body)))
	if rc != 0 {
		kept_put(path, body, false, rc)
		return false
	}
	if i >= 0 do kept_drop(i)
	return true
}

// One record at the end of dir/name. `fd` is journal_open's, or is opened here. Records keep their order.
append_or_keep :: proc(fd: ^i32, dir, name, line: string, mode: Journal_Sync = .None, stats: ^Journal_Stats = nil) -> bool {
	if len(line) == 0 do return false
	if len(dir) == 0 do return journal_append(fd^, line, mode, stats) == 0
	sync.mutex_guard(&g_mu)
	path := fmt.tprintf("%s/%s", dir, name)
	rc: i32 = -1
	if i := kept_find(path); i >= 0 {
		rc = g_kept[i].full ? -2 : -1
	} else {
		if fd^ <= 0 do fd^ = journal_open(dir, name)
		rc = journal_append(fd^, line, mode, stats)
	}
	if rc == 0 do return true
	kept_put(path, fmt.tprintf("%s\n", line), true, rc)
	return false
}

// The newest version of a file that isn't on the disk yet.
save_kept_body :: proc(path: string, allocator := context.allocator) -> (body: []u8, ok: bool) {
	sync.mutex_guard(&g_mu)
	i := kept_find(path)
	if i < 0 || g_kept[i].record do return nil, false
	return transmute([]u8)strings.clone(string(g_kept[i].body[:]), allocator), true
}

save_kept_any :: proc() -> bool {
	sync.mutex_guard(&g_mu)
	return len(g_kept) > 0
}

save_trouble :: proc() -> Save_Trouble {
	return sync.atomic_load(&g_trouble)
}

// Tries everything once. True when nothing is left.
save_kept_retry :: proc(now := false) -> bool {
	sync.mutex_guard(&g_mu)
	for i := 0; i < len(g_kept); {
		k := &g_kept[i]
		cpath := strings.clone_to_cstring(k.path, context.temp_allocator)
		room := diri_file_room(cpath)
		if k.wait > 0 && !now && room <= k.room + 1 << 20 {
			k.wait -= 1
			i += 1
			continue
		}
		rc: i32 = -2
		if fits(room, len(k.body)) {
			if k.record {
				slash := strings.last_index_byte(k.path, '/')
				fd := journal_open(k.path[:slash], k.path[slash + 1:])
				rc = diri_append_record(fd, raw_data(k.body), i32(len(k.body)))
				if rc == 0 do journal_sync(fd, .Fsync)
				journal_close(&fd)
			} else {
				rc = diri_atomic_write_file_keep_prev(cpath, raw_data(k.body), i32(len(k.body)))
			}
			if rc == -2 { // a quota, or the room went again: don't write megabytes every second
				k.tries = min(k.tries + 1, 5)
				k.wait = min(1 << k.tries, 30)
				k.room = room
			}
		}
		k.full = rc == -2
		if rc == 0 {
			dlog_as("diri", "%s: saved", k.path)
			kept_drop(i)
		} else {
			i += 1
		}
	}
	g_passes += 1
	is := Save_Trouble.None
	if g_passes >= 2 do for &k in g_kept do is = max(is, k.full ? .Full : .Blocked)
	if sync.atomic_exchange(&g_trouble, is) != is && g_daemon_out == nil do diri_os_request_render() // the daemon's loop looks by itself
	return len(g_kept) == 0
}

@(private = "file")
kept_thread :: proc() {
	for {
		diri_sleep_ms(1000)
		done := save_kept_retry()
		free_all(context.temp_allocator)
		if !done do continue
		sync.mutex_guard(&g_mu)
		if len(g_kept) > 0 do continue // since
		g_running = false
		return
	}
}

save_kept_forget :: proc() { // tests
	sync.mutex_guard(&g_mu)
	for len(g_kept) > 0 do kept_drop(0)
	delete(g_kept)
	g_kept = {}
	g_passes = 0
	g_trouble = .None
}

@(test)
test_saves_wait_for_the_folder :: proc(t: ^testing.T) {
	defer save_kept_forget()
	root := fmt.tprintf("/tmp/diri-save-keep-%d", diri_getpid())
	_ = os.make_directory(root)
	defer os.remove_all(root)
	dir := fmt.tprintf("%s/d", root)
	path := fmt.tprintf("%s/state.json", dir)
	_ = os.write_entire_file(dir, "") // a file where the folder should be: nothing can be written in it

	testing.expect(t, !save_or_keep(path, `{"version":1,"n":2}`))
	testing.expect(t, !save_or_keep(path, `{"version":1,"n":3}`))
	fd := i32(-1)
	defer journal_close(&fd)
	for i in 1 ..= 3 do testing.expect(t, !append_or_keep(&fd, dir, "log.jsonl", fmt.tprintf(`{{"n":%d}}`, i)))
	body, has := save_kept_body(path, context.temp_allocator)
	testing.expect(t, has && string(body) == `{"version":1,"n":3}`, "the newest is what waits")
	testing.expect(t, !save_kept_retry() && save_trouble() == .None, "a blip isn't worth a word")
	testing.expect(t, !save_kept_retry() && save_trouble() == .Blocked)

	_ = os.remove(dir)
	_ = os.make_directory(dir)
	testing.expect(t, save_kept_retry() && save_trouble() == .None && !save_kept_any())
	state, _ := os.read_entire_file_from_path(path, context.temp_allocator)
	testing.expect_value(t, string(state), `{"version":1,"n":3}`)
	testing.expect(t, append_or_keep(&fd, dir, "log.jsonl", `{"n":4}`) && fd >= 0, "straight to the file again")
	log, _ := os.read_entire_file_from_path(fmt.tprintf("%s/log.jsonl", dir), context.temp_allocator)
	testing.expect_value(t, string(log), "{\"n\":1}\n{\"n\":2}\n{\"n\":3}\n{\"n\":4}\n")
}
