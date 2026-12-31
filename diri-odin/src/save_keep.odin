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
import "core:hash"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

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
	since:  time.Tick,
	note:   bool, // an agent or the phone may write the file too: theirs is merged in, not replaced
	base:   [dynamic]u8, // a note's: what was on the disk when it was last read
	stamp:  u64,
	note_hash: u64,
	lost:   bool, // past KEPT_RECORDS_MAX
}

KEPT_RECORDS_MAX :: 64 << 20 // per journal
KEPT_STUCK       :: 10 * time.Minute

@(private = "file")
g_mu: sync.Mutex // also held while writing, so an older version never lands on a newer one
@(private = "file")
g_kept: [dynamic]Kept // heap
@(private = "file")
g_waiting: bool // g_kept has something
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
	context.allocator = runtime.heap_allocator()
	delete(g_kept[i].path)
	delete(g_kept[i].body)
	delete(g_kept[i].base)
	ordered_remove(&g_kept, i)
	if len(g_kept) == 0 do sync.atomic_store(&g_waiting, false)
}

@(private = "file")
kept_put :: proc(path, body: string, record: bool, rc: i32) -> ^Kept {
	context.allocator = runtime.heap_allocator()
	i := kept_find(path)
	if i < 0 {
		i = len(g_kept)
		append(&g_kept, Kept{path = strings.clone(path), record = record, since = time.tick_now()})
		sync.atomic_store(&g_waiting, true)
		dlog_as("diri", "%s: couldn't be saved (%s); trying until it can be", path, rc == -2 ? "the disk is full" : "can't be written")
	}
	k := &g_kept[i]
	k.full = rc == -2
	if !record do clear(&k.body)
	if !record || len(k.body) + len(body) <= KEPT_RECORDS_MAX {
		append(&k.body, body)
	} else {
		if !k.lost do dlog_as("diri", "%s: too much is waiting; some of what comes now is lost", path)
		k.lost = true
	}
	when !ODIN_TEST do if !g_running {
		g_running = true
		g_passes = 0
		_ = thread.create_and_start(kept_thread, init_context = runtime.default_context(), self_cleanup = true)
	}
	return k
}

// Replaces the file, as store_save does. False: not yet, but `body` is kept and will be.
save_or_keep :: proc(path, body: string) -> bool {
	if !store_may_write(path) do return false
	sync.mutex_guard(&g_mu)
	i := kept_find(path)
	if i >= 0 && !fits(diri_file_room(strings.clone_to_cstring(path, context.temp_allocator)), len(body)) {
		_ = kept_put(path, body, false, -2)
		return false
	}
	rc := diri_atomic_write_file_keep_prev(strings.clone_to_cstring(path, context.temp_allocator), raw_data(body), i32(len(body)))
	if rc != 0 {
		_ = kept_put(path, body, false, rc)
		return false
	}
	if i >= 0 do kept_drop(i)
	return true
}

// A note, saved by someone who tries again themselves: nothing is kept, and an older version that
// waits is dropped once this one is on the disk.
save_note :: proc(path, body: string, expected: Maybe(u64) = nil, wait := false) -> Note_Write {
	// Lock a stable sibling: removing it after unlock can split the lock
	// between processes that opened the old and new inode.
	fd := note_lock(path, wait)
	if fd == NOTE_LOCK_HELD do return .Busy
	defer diri_lock_file_release(fd)
	sync.mutex_guard(&g_mu)
	if h, check := expected.?; check {
		if h == 0 {
			if os.exists(path) do return .Changed
		} else {
			data, err := os.read_entire_file_from_path(path, context.temp_allocator)
			// Someone took the file away while the note was open: these words are all that is left of it.
			if err != nil && os.exists(path) do return .Failed
			if err == nil && hash.fnv64a(data) != h do return .Changed
		}
	}
	if diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(body), i32(len(body))) != 0 do return .Failed
	if i := kept_find(path); i >= 0 do kept_drop(i)
	return .Saved
}

NOTE_LOCK_HELD :: i32(-1)

// NOTE_LOCK_HELD = someone else is writing. Any other negative: this folder can't lock files (some
// network homes), and the hash check in save_note has to do on its own.
note_lock :: proc(path: string, wait := false) -> i32 {
	name := strings.clone_to_cstring(fmt.tprintf("%s.lock", path), context.temp_allocator)
	fd := diri_lock_file_try(name)
	// Only background writers may wait, never the UI or a caller holding g_mu.
	if wait do for ms in ([4]i32{2, 4, 8, 16}) {
		if fd != NOTE_LOCK_HELD do break
		diri_sleep_ms(ms)
		fd = diri_lock_file_try(name)
	}
	return fd
}

// A note nobody will try to save again. `base` is what was on the disk when it was last read.
save_note_or_keep :: proc(path, body, base: string, stamp: u64, expected: Maybe(u64) = nil) -> bool {
	if save_note(path, body, expected) == .Saved do return true
	sync.mutex_guard(&g_mu)
	context.allocator = runtime.heap_allocator()
	k := kept_put(path, body, false, fits(diri_file_room(strings.clone_to_cstring(path, context.temp_allocator)), len(body)) ? -1 : -2)
	k.note = true
	clear(&k.base)
	append(&k.base, base)
	k.stamp = stamp
	k.note_hash = expected.? or_else 0
	return false
}

// The file is being deleted.
save_note_drop :: proc(path: string) {
	sync.mutex_guard(&g_mu)
	if i := kept_find(path); i >= 0 do kept_drop(i)
}

// Someone else wrote the note since: both stay (notes_merge.odin).
@(private = "file")
kept_note_merge :: proc(k: ^Kept) -> bool {
	if !k.note do return true
	context.allocator = runtime.heap_allocator()
	stamp := note_path_stamp(k.path)
	if stamp == 0 do return !os.exists(k.path) // gone since: written again, as save_note does
	data, err := os.read_entire_file_from_path(k.path, context.temp_allocator)
	if err != nil do return false
	h := hash.fnv64a(data)
	if h == k.note_hash do return true
	mine, base, theirs: Note_Doc
	defer for doc in ([3]^Note_Doc{&mine, &base, &theirs}) do note_doc_destroy(doc)
	if !note_doc_parse_json(data, &theirs) || !note_doc_parse_json(k.body[:], &mine) do return false
	_ = note_doc_parse_json(k.base[:], &base)
	renamed := make(map[string]string, context.temp_allocator)
	note_doc_merge(&mine, &base, &theirs, &renamed)
	mine.version = max(mine.version, theirs.version + 1)
	sb := strings.builder_make(context.temp_allocator)
	note_doc_to_json(&sb, &mine)
	clear(&k.body)
	append(&k.body, strings.to_string(sb))
	clear(&k.base)
	append(&k.base, ..data)
	k.stamp = stamp
	k.note_hash = h
	return true
}

// One record at the end of dir/name. `fd` is journal_open's, or is opened here. Records keep their order.
append_or_keep :: proc(fd: ^i32, dir, name, line: string, mode: Journal_Sync = .None, stats: ^Journal_Stats = nil) -> bool {
	if len(line) == 0 do return false
	if len(dir) == 0 do return journal_append(fd^, line, mode, stats) == 0
	// Nothing waits, as almost always: don't wait for another file's save either.
	if fd^ > 0 && !sync.atomic_load(&g_waiting) && journal_append(fd^, line, mode, stats) == 0 do return true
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
	_ = kept_put(path, fmt.tprintf("%s\n", line), true, rc)
	return false
}

// What a kept note was changed from: its next save tells by this which side wrote what.
Kept_Base :: struct {
	kept:  bool,
	body:  string, // temp allocator
	stamp: u64,
}

// The newest version of a file that isn't on the disk yet.
save_kept_body :: proc(path: string, allocator := context.allocator, note_hash: ^u64 = nil, base: ^Kept_Base = nil) -> (body: []u8, ok: bool) {
	sync.mutex_guard(&g_mu)
	i := kept_find(path)
	if i < 0 || g_kept[i].record do return nil, false
	// Read-only snapshot. A save must still match its hash under note_lock.
	_ = kept_note_merge(&g_kept[i])
	if note_hash != nil do note_hash^ = g_kept[i].note_hash
	if base != nil do base^ = {true, strings.clone(string(g_kept[i].base[:]), context.temp_allocator), g_kept[i].stamp}
	return transmute([]u8)strings.clone(string(g_kept[i].body[:]), allocator), true
}

save_kept_any :: proc() -> bool {
	sync.mutex_guard(&g_mu)
	return len(g_kept) > 0
}

// What a daemon that quits or hands over would lose. Not a journal that can't be opened for good:
// the chats are in state.json, and an update must still get through.
save_kept_holds :: proc() -> bool {
	sync.mutex_guard(&g_mu)
	for &k in g_kept do if !k.record || k.full || time.tick_since(k.since) < KEPT_STUCK do return true
	return false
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
		fd := k.note ? note_lock(k.path) : NOTE_LOCK_HELD
		defer if fd >= 0 do diri_lock_file_release(fd)
		if k.note && (fd == NOTE_LOCK_HELD || !kept_note_merge(k)) {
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
			} else if k.note {
				rc = diri_atomic_write_file(cpath, raw_data(k.body), i32(len(k.body)))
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

@(test)
test_a_kept_note_never_replaces_a_newer_one :: proc(t: ^testing.T) {
	defer save_kept_forget()
	defer free_all(context.temp_allocator)
	root := fmt.tprintf("/tmp/diri-save-note-%d", diri_getpid())
	_ = os.make_directory(root)
	defer os.remove_all(root)
	path := fmt.tprintf("%s/n1.json", root)
	body :: proc(version: int, lines: ..string) -> string {
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"id":"n1","title":"N","version":%d,"blocks":[`, version)
		for l, i in lines do fmt.sbprintf(&sb, `%s{{"id":"b-%d","kind":"paragraph","text":"%s"}}`, i > 0 ? "," : "", i + 1, l)
		strings.write_string(&sb, "]}")
		return strings.to_string(sb)
	}
	read :: proc(path: string) -> string {
		data, _ := os.read_entire_file_from_path(path, context.temp_allocator)
		return string(data)
	}
	keep :: proc(path, body, base: string, stamp: u64) { // as with a full disk
		dir := path[:strings.last_index_byte(path, '/')]
		away := fmt.tprintf("%s-away", dir)
		_ = os.rename(dir, away)
		_ = save_note_or_keep(path, body, base, stamp)
		_ = os.rename(away, dir)
	}
	one, two, three := body(1, "one", "old"), body(2, "one mine", "old"), body(3, "one mine, more", "old")
	testing.expect(t, save_note(path, one) == .Saved)

	// Reopened and saved before the kept one had its turn.
	keep(path, two, one, note_path_stamp(path))
	testing.expect(t, save_kept_any())
	testing.expect(t, save_note(path, three) == .Saved && !save_kept_any(), "the older one goes")
	testing.expect(t, save_kept_retry())
	testing.expect_value(t, read(path), three)

	// An agent wrote to it in the meantime.
	testing.expect(t, save_note(path, one) == .Saved)
	stamp := note_path_stamp(path)
	keep(path, two, one, stamp)
	testing.expect(t, diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(body(7, "one", "old", "from the agent")), i32(len(body(7, "one", "old", "from the agent")))) == 0)
	testing.expect(t, save_kept_retry())
	both := read(path)
	testing.expectf(t, strings.contains(both, "one mine") && strings.contains(both, "from the agent"), "both stay: %s", both)

	// Deleted.
	keep(path, two, one, note_path_stamp(path))
	save_note_drop(path)
	testing.expect(t, !save_kept_any())
}

@(test)
test_a_big_file_is_kept_whole :: proc(t: ^testing.T) {
	defer save_kept_forget()
	defer free_all(context.temp_allocator)
	root := fmt.tprintf("/tmp/diri-save-big-%d", diri_getpid())
	path := fmt.tprintf("%s/state.json", root) // no such folder yet
	defer os.remove_all(root)
	big := make([]u8, KEPT_RECORDS_MAX + 1, context.temp_allocator)
	for &b in big do b = 'x'
	testing.expect(t, !save_or_keep(path, string(big)))
	_ = os.make_directory(root)
	testing.expect(t, save_kept_retry())
	info, _ := os.stat(path, context.temp_allocator)
	testing.expect_value(t, int(info.size), len(big))
}
