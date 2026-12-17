package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "../sysport/posix"

// Diri 1.0 comes over by itself. A Mac with 1.0's state never sees the welcome: its answers are
// 1.0's settings. Sessions are diri1_rows.odin's; this is the hosts, the notes (diri1_notes.odin) and, on a first run,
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
	notes: [dynamic]D1_Auto_Note, // diri1_notes.odin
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
	if app.prefs_synced_once && daemon_client_connected(&app.client) do persist_prefs_to_daemon(app)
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
	_ = d1_auto_notes(m, dir, notes_dir, &out.notes) // diri1_notes.odin
}

// Main thread.
d1_auto_apply :: proc(app: ^App_State, m: ^D1_Marker, a: ^D1_Auto, p: ^Diri1_Prefs) {
	for h in a.hosts {
		_ = d1_remote_host(h.ssh) // listed, not connected
		delete(h.key)
		delete(h.ssh)
	}
	delete(a.hosts)
	d1_notes_apply(app, &a.notes) // diri1_notes.odin
	a^ = {}
	if !g_d1_first_run do return
	g_d1_first_run = false
	n := diri1_prefs_apply(app, p^)
	if p.has_locale && app.locale != p.locale {
		app.locale = p.locale
		n += 1
	}
	if n > 0 && daemon_client_connected(&app.client) do persist_prefs_to_daemon(app)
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
