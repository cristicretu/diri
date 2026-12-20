package diri

// Where `diri-cua` is on each SSH host. `diri-cua bootstrap <host>` finds it there, and the first
// time copies it over, which can take minutes on a slow link or stall on a host that is away. It
// runs on a thread of its own: the daemon's loop serves every chat. Until the answer is in, a turn
// on that host starts without the computer tools. Answers are kept in <data dir>/remote-cua.json,
// so that is only the first time ever; each daemon asks once more, as an update may move it.

import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"

REMOTE_CUA_FILE     :: "remote-cua.json"
REMOTE_CUA_RETRY_MS :: i64(10 * 60 * 1000) // after a host that didn't answer

@(private = "file")
Remote_Cua :: struct {
	path:   string, // "" = not known
	asking: bool,
	next:   i64, // when to ask again (diri_awake_ms); 0 = not asked yet, -1 = answered
}

@(private = "file")
g_rcua: struct {
	mu:     sync.Mutex,
	disk:   sync.Mutex, // around a save, taken before `mu`: the loop never waits for the disk
	hosts:  map[string]Remote_Cua,
	loaded: bool,
}

@(private = "file")
remote_cua_file :: proc() -> string {
	return strings.concatenate({diri_data_dir(context.temp_allocator), "/", REMOTE_CUA_FILE}, context.temp_allocator)
}

@(private = "file")
remote_cua_load :: proc() {
	g_rcua.loaded = true
	data, err := os.read_entire_file_from_path(remote_cua_file(), context.temp_allocator)
	if err != nil || len(data) > 1 << 20 do return
	v, jerr := json.parse(data, allocator = context.temp_allocator)
	if jerr != .None do return
	root, _ := v.(json.Object)
	hosts, _ := root["hosts"].(json.Object)
	for host, pv in hosts {
		path := pv.(json.String) or_continue
		if remote_valid_target(host) && strings.has_prefix(path, "/") do g_rcua.hosts[strings.clone(host)] = {path = strings.clone(path)}
	}
}

@(private = "file")
remote_cua_save :: proc(file: string) {
	sync.mutex_guard(&g_rcua.disk)
	sync.mutex_lock(&g_rcua.mu)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"version":1,"hosts":{`)
	n := 0
	for host, e in g_rcua.hosts {
		if len(e.path) == 0 do continue
		if n > 0 do strings.write_byte(&sb, ',')
		json_write_str(&sb, host)
		strings.write_byte(&sb, ':')
		json_write_str(&sb, e.path)
		n += 1
	}
	strings.write_string(&sb, "}}\n")
	sync.mutex_unlock(&g_rcua.mu)
	body := strings.to_string(sb)
	diri_atomic_write_file(strings.clone_to_cstring(file, context.temp_allocator), raw_data(body), i32(len(body)))
}

@(private = "file")
Remote_Cua_Ask :: struct {
	host, bin, file: string,
}

@(private = "file")
remote_cua_ask :: proc(a: Remote_Cua_Ask) {
	st, out, _, err := proc_exec(os.Process_Desc{command = {a.bin, "bootstrap", a.host}}, context.temp_allocator)
	path, moved := "", false
	if err == nil && st.exited && st.exit_code == 0 do path = strings.trim_space(string(out))
	sync.mutex_lock(&g_rcua.mu)
	if e, ok := &g_rcua.hosts[a.host]; ok {
		e.asking = false
		e.next = diri_awake_ms() + REMOTE_CUA_RETRY_MS
		if strings.has_prefix(path, "/") {
			e.next = -1
			if path != e.path {
				delete(e.path)
				e.path = strings.clone(path)
				moved = true
			}
		}
	}
	sync.mutex_unlock(&g_rcua.mu)
	if moved do remote_cua_save(a.file)
	delete(a.host)
	delete(a.bin)
	delete(a.file)
	free_all(context.temp_allocator)
}

// Never waits. "" while it isn't known (temp allocator).
remote_cua_path :: proc(host: string) -> string {
	sync.mutex_guard(&g_rcua.mu)
	if !g_rcua.loaded do remote_cua_load()
	if host not_in g_rcua.hosts do g_rcua.hosts[strings.clone(host)] = {}
	e := &g_rcua.hosts[host]
	if !e.asking && e.next >= 0 && diri_awake_ms() >= e.next {
		if bin, found := computer_use_discover_binary("", context.temp_allocator); found && computer_use_is_native_binary(bin) {
			ask := Remote_Cua_Ask{host = strings.clone(host), bin = strings.clone(bin), file = strings.clone(remote_cua_file())}
			e.asking = thread.create_and_start_with_poly_data(ask, remote_cua_ask, self_cleanup = true) != nil
		}
	}
	return strings.clone(e.path, context.temp_allocator)
}

// Tests: as a new daemon would start.
remote_cua_forget :: proc() {
	sync.mutex_guard(&g_rcua.mu)
	for host, e in g_rcua.hosts {
		delete(host)
		delete(e.path)
	}
	delete(g_rcua.hosts)
	g_rcua.hosts = nil
	g_rcua.loaded = false
}
