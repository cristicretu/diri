package diri

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"

// Diri 1.0 comes over by itself. A Mac with 1.0's state never sees the welcome: its answers are
// 1.0's settings. Sessions are diri1_rows.odin's; this is the hosts, the notes and, on a first run,
// the settings the welcome would have asked about.
//
// Hosts and notes are looked at on every launch while 1.0 is still around. What came over is in
// diri1_import.json ("seen"), so a host removed in Odin stays removed, and a note 1.0 changed later
// is taken again only while Odin's copy is as it was imported.

D1_Auto_Host :: struct {
	key: string, // "h:<ssh destination>"
	ssh: string,
}

D1_Auto :: struct {
	hosts: [dynamic]D1_Auto_Host, // not seen before (heap)
	notes: int,
}

g_d1_first_run: bool // the welcome was skipped: also take 1.0's alerts, sounds and language

// A first run on a Mac that has Diri 1.0's sessions: no welcome. Called where it would open.
d1_auto_first_run :: proc(app: ^App_State) -> bool {
	when ODIN_TEST do return false
	if g_welcome_headless || wl_diri1_import_off() do return false
	dir := diri1_support_dir_default()
	if len(dir) == 0 || !d1_auto_has_state(dir) do return false
	d1_auto_skip_welcome(app)
	return true
}

// Frame 0, before the daemon answered: the same answer, saved once the first sync is in.
diri1_auto_waits :: proc(app: ^App_State) -> bool {
	return d1_auto_first_run(app)
}

d1_auto_has_state :: proc(dir: string) -> bool {
	return os.exists(fmt.tprintf("%s/state.json", dir)) || os.exists(fmt.tprintf("%s/state.json.corrupt", dir))
}

d1_auto_skip_welcome :: proc(app: ^App_State) {
	g_d1_first_run = true
	app.onboarding_completed = true
	if app.prefs_synced_once && app.client.connected do persist_prefs_to_daemon(app)
}

// Background thread: which hosts are new, and the notes themselves (files to files).
d1_auto_read :: proc(out: ^D1_Auto, m: ^D1_Marker, dir: string, notes_dir := "") {
	known := remote_saved_host_names()
	first := !m.has_seen
	m.has_seen = true
	if data, err := os.read_entire_file_from_path(fmt.tprintf("%s/hosts.json", dir), context.temp_allocator); err == nil && len(data) < 1 << 20 {
		if v, jerr := json.parse(data, allocator = context.temp_allocator); jerr == .None {
			root, _ := v.(json.Object)
			arr, _ := root["hosts"].(json.Array)
			fresh := make([dynamic]string, context.temp_allocator)
			for e in arr {
				o := e.(json.Object) or_continue
				ssh := json_obj_str(o, "ssh", "")
				if !remote_valid_target(ssh) do continue
				key := fmt.tprintf("h:%s", ssh)
				if key in m.seen do continue
				m.seen[strings.clone(key)] = strings.clone("")
				// Odin had hosts before this was recorded: the welcome already brought 1.0's, and one
				// that isn't there any more was removed.
				if first && len(known) > 0 do continue
				append(&fresh, strings.clone(ssh))
			}
			remote_import_drop_known(&fresh, known)
			for h in fresh {
				append(&out.hosts, D1_Auto_Host{key = strings.clone(fmt.tprintf("h:%s", h)), ssh = strings.clone(h)})
				delete(h)
			}
		}
	}
	out.notes = d1_auto_notes(m, dir, notes_dir)
}

d1_auto_note_hash :: proc(path: string) -> (string, bool) {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return "", false
	return fmt.tprintf("%016x", hash.fnv64a(data)), true
}

// Returns how many notes were written.
d1_auto_notes :: proc(m: ^D1_Marker, dir: string, notes_dir := "") -> (n: int) {
	ents, err := os.read_all_directory_by_path(fmt.tprintf("%s/notes", dir), context.temp_allocator)
	if err != nil do return
	slice.sort_by(ents, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	for e in ents {
		if e.type != .Regular || !strings.has_suffix(e.name, ".md") || e.name[0] == '.' do continue
		id := wl_note_id(e.name)
		fp := note_file_path(id, notes_dir) or_continue
		src := d1_auto_note_hash(e.fullpath) or_continue
		key := fmt.tprintf("n:%s", e.name)
		rec, seen := m.seen[key]
		have, exists := d1_auto_note_hash(fp)
		if seen {
			k := strings.index_byte(rec, ':')
			if k < 0 || rec[:k] == src || !exists || rec[k + 1:] != have do continue // unchanged there, or removed or edited here
		} else if exists {
			m.seen[strings.clone(key)] = fmt.aprintf("%s:", src) // from before this was recorded: leave it alone
			continue
		}
		if !wl_note_convert(e.fullpath, notes_dir) do continue
		n += 1
		now, _ := d1_auto_note_hash(fp)
		val := fmt.aprintf("%s:%s", src, now)
		if seen {
			delete(rec)
			m.seen[key] = val
		} else {
			m.seen[strings.clone(key)] = val
		}
	}
	return
}

// Main thread.
d1_auto_apply :: proc(app: ^App_State, m: ^D1_Marker, a: ^D1_Auto, p: ^Diri1_Prefs) {
	for h in a.hosts {
		_ = d1_remote_host(h.ssh) // listed, not connected
		delete(h.key)
		delete(h.ssh)
	}
	delete(a.hosts)
	if a.notes > 0 {
		app.notes_hydrated = false
		hydrate_saved_notes_once(app)
		sbg_mark_dirty(app, false)
	}
	a^ = {}
	if !g_d1_first_run do return
	g_d1_first_run = false
	n := diri1_prefs_apply(app, p^)
	if p.has_locale && app.locale != p.locale {
		app.locale = p.locale
		n += 1
	}
	if n > 0 && app.client.connected do persist_prefs_to_daemon(app)
}

// launchd gives apps 256 open files. Hundreds of imported terminals need more, in the app and in
// the daemon that runs them.
d1_raise_file_limit :: proc() {
	lim: posix.rlimit
	if posix.getrlimit(.NOFILE, &lim) != .OK do return
	want := min(posix.rlim_t(10240), lim.rlim_max)
	if lim.rlim_cur >= want do return
	lim.rlim_cur = want
	_ = posix.setrlimit(.NOFILE, &lim)
}
