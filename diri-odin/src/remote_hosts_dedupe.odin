package diri

// One host entry per ssh destination. "forge" and "cristi@forge" are the same machine when
// `ssh -G` resolves both to the same user, host name and port; two entries meant two links, two
// helpers and two reconnect loops to one machine. Each entry remembers its resolved destination
// in hosts.json ("dest"); after boot and after a host is added, the names are resolved off the
// main thread and duplicates are merged into the entry that has sessions (else the oldest). The
// dropped names are kept as aliases, so sessions, chat threads and panes that still say
// "cristi@forge" find the kept entry and its one link.

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:strings"
import "../sysport/posix"
import "core:time"

REMOTE_HOLD_MS :: 30_000 // how long a look at a host (Settings › Hosts, just added) keeps it connected

// Links of merged entries that still carried an open pane: they serve that pane until it closes
// (lazy, so they go quiet by themselves); new work goes to the kept entry.
Remote_Retired :: struct {
	name: string,
	cn:   ^Remote_Conn,
}

g_remote_retired: [dynamic]Remote_Retired

g_dedupe: struct {
	running: bool,
	again:   bool,
}

remote_host_json_extra :: proc(sb: ^strings.Builder, h: Remote_Host_Entry) {
	if len(h.dest) > 0 {
		strings.write_string(sb, `,"dest":`)
		json_write_str(sb, h.dest)
	}
	if len(h.aliases) > 0 {
		strings.write_string(sb, `,"aliases":[`)
		for a, i in h.aliases {
			if i > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, a)
		}
		strings.write_byte(sb, ']')
	}
	wake_json_write(sb, h) // remote_wake.odin
	remote_recents_write(sb, h) // remote_folders.odin
}

remote_parse_host_extra :: proc(o: json.Object, e: ^Remote_Host_Entry, allocator := context.allocator) {
	if d := json_obj_str(o, "dest", ""); len(d) > 0 && len(d) <= 300 do e.dest = strings.clone(d, allocator)
	wake_json_read(o, e, allocator) // remote_wake.odin
	remote_recents_read(o, e, allocator) // remote_folders.odin
	e.aliases = make([dynamic]string, allocator)
	if arr, ok := o["aliases"].(json.Array); ok {
		for v in arr {
			a, sok := v.(json.String)
			if !sok || !remote_valid_target(a) || a == e.name do continue
			append(&e.aliases, strings.clone(a, allocator))
		}
	}
}

remote_host_entry_free_extra :: proc(e: ^Remote_Host_Entry) {
	delete(e.dest)
	for a in e.aliases do delete(a)
	delete(e.aliases)
	delete(e.mac)
	delete(e.wake_addr)
	remote_recents_free(e)
	e.mac, e.wake_addr, e.wake_port = "", "", 0
	e.dest = ""
	e.aliases = nil
}

// Index of the entry that took over `name` when it was merged (-1 = none).
remote_alias_index :: proc(name: string) -> int {
	for h, i in g_remote.hosts {
		for a in h.aliases do if a == name do return i
	}
	return -1
}

remote_retired_conn :: proc(name: string) -> ^Remote_Conn {
	for r in g_remote_retired do if r.name == name do return r.cn
	return nil
}

// `ssh -G` output -> "user@hostname:port" (host name lowercased; "" when it is not there).
remote_parse_ssh_g :: proc(out: string, allocator := context.temp_allocator) -> string {
	user, host, port := "", "", "22"
	rest := out
	for line in strings.split_lines_iterator(&rest) {
		sp := strings.index_byte(line, ' ')
		if sp <= 0 do continue
		k, v := line[:sp], strings.trim_space(line[sp + 1:])
		switch k {
		case "user":     user = v
		case "hostname": host = v
		case "port":     port = v
		}
	}
	if len(host) == 0 do return ""
	return strings.concatenate({user, "@", strings.to_lower(host, context.temp_allocator), ":", port}, allocator)
}

// Runs `ssh -G -- name` (local: reads the ssh config, never connects). Worker threads only.
remote_ssh_dest :: proc(name: string, allocator := context.temp_allocator) -> string {
	if !remote_valid_target(name) do return ""
	ssh := len(g_remote_cfg.ssh_path) > 0 ? g_remote_cfg.ssh_path : SSH_BIN
	pid, fd, efd, ok := remote_spawn_proc({ssh, "-G", "--", name})
	if !ok do return ""
	out := make([dynamic]u8, context.temp_allocator)
	buf: [4096]u8
	deadline := time.tick_add(time.tick_now(), 5 * time.Second)
	for time.tick_diff(time.tick_now(), deadline) > 0 && len(out) < 1 << 20 {
		pfd := posix.pollfd{fd = fd, events = {.IN}}
		if posix.poll(&pfd, 1, 200) <= 0 do continue
		n := posix.read(fd, &buf[0], len(buf))
		if n == 0 do break
		if n < 0 {
			if posix.errno() == .EAGAIN || posix.errno() == .EINTR do continue
			break
		}
		append(&out, ..buf[:n])
	}
	posix.close(fd)
	posix.close(efd)
	st: c.int
	if posix.waitpid(pid, &st, {.NOHANG}) == 0 {
		posix.kill(pid, .SIGKILL)
		posix.waitpid(pid, &st, {})
	}
	return remote_parse_ssh_g(string(out[:]), allocator)
}

// For each entry, the index of the entry it merges into (itself when kept). Entries with the same
// resolved destination merge into the one with the most sessions, then the oldest, then the first.
remote_dedupe_plan :: proc(hosts: []Remote_Host_Entry, records: []Remote_Record, allocator := context.temp_allocator) -> []int {
	keep := make([]int, len(hosts), allocator)
	sessions := make([]int, len(hosts), context.temp_allocator)
	for h, i in hosts {
		keep[i] = i
		for r in records do if r.host == h.name do sessions[i] += 1
	}
	better :: proc(hosts: []Remote_Host_Entry, sessions: []int, a, b: int) -> bool {
		if sessions[a] != sessions[b] do return sessions[a] > sessions[b]
		if hosts[a].added != hosts[b].added && hosts[a].added > 0 && hosts[b].added > 0 do return hosts[a].added < hosts[b].added
		return a < b
	}
	for h, i in hosts {
		if len(h.dest) == 0 || keep[i] != i do continue
		best := i
		for j in i + 1 ..< len(hosts) {
			if hosts[j].dest == h.dest && better(hosts, sessions, j, best) do best = j
		}
		for j in i ..< len(hosts) do if hosts[j].dest == h.dest do keep[j] = best
	}
	return keep
}

// Merges duplicate entries (main thread). Returns how many entries were dropped.
remote_dedupe_apply :: proc() -> int {
	keep := remote_dedupe_plan(g_remote.hosts[:], g_remote.records[:])
	dropped := 0
	for k, i in keep do if k != i do dropped += 1
	if dropped == 0 do return 0
	for k, i in keep {
		if k == i do continue
		from := g_remote.hosts[i].name
		into := &g_remote.hosts[k]
		for &r in g_remote.records do if r.host == from {
			delete(r.host)
			r.host = strings.clone(into.name)
		}
		append(&into.aliases, strings.clone(from))
		for a in g_remote.hosts[i].aliases do if a != into.name do append(&into.aliases, strings.clone(a))
		if into.last_seen < g_remote.hosts[i].last_seen do into.last_seen = g_remote.hosts[i].last_seen
		wake_merge(into, &g_remote.hosts[i]) // remote_wake.odin
	}
	// Drop the merged entries, last first so indices stay valid.
	machine_name := g_remote.machine > 0 && g_remote.machine <= len(g_remote.hosts) ? g_remote.hosts[keep[g_remote.machine - 1]].name : ""
	for i := len(keep) - 1; i >= 0; i -= 1 {
		if keep[i] == i do continue
		name := g_remote.hosts[i].name
		cn := g_remote.conns[i]
		open_pane := false
		for l in g_remote.links do if l.host == name do open_pane = true
		if open_pane && cn != nil {
			append(&g_remote_retired, Remote_Retired{name = strings.clone(name), cn = cn})
		} else {
			remote_conn_stop(cn)
		}
		remote_host_entry_free_extra(&g_remote.hosts[i])
		delete(g_remote.hosts[i].name)
		ordered_remove(&g_remote.hosts, i)
		ordered_remove(&g_remote.conns, i)
		ordered_remove(&g_remote.list_seen, i)
	}
	g_remote.machine = 0
	if len(machine_name) > 0 do for h, i in g_remote.hosts do if h.name == machine_name do g_remote.machine = i + 1
	g_remote.scope_machine = 0
	remote_save_hosts()
	remote_save_sessions()
	return dropped
}

// ── Background resolution ────────────────────────────────────────────────────

@(private = "file")
Dedupe_Job :: struct {
	names: []string,
	dests: []string,
}

@(private = "file")
dedupe_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	j := (^Dedupe_Job)(p)
	for n, i in j.names {
		j.dests[i] = remote_ssh_dest(n, runtime.heap_allocator())
		free_all(context.temp_allocator)
	}
}

@(private = "file")
dedupe_done :: proc "c" (p: rawptr) {
	context = g_remote_ctx
	j := (^Dedupe_Job)(p)
	changed := false
	for n, i in j.names {
		hi := -1
		for h, k in g_remote.hosts do if h.name == n do hi = k
		if hi >= 0 && len(j.dests[i]) > 0 && g_remote.hosts[hi].dest != j.dests[i] {
			delete(g_remote.hosts[hi].dest)
			g_remote.hosts[hi].dest = strings.clone(j.dests[i])
			changed = true
		}
	}
	for n in j.names do delete(n)
	for d in j.dests do delete(d)
	delete(j.names)
	delete(j.dests)
	free(j)
	if remote_dedupe_apply() == 0 && changed do remote_save_hosts()
	g_dedupe.running = false
	if g_dedupe.again {
		g_dedupe.again = false
		remote_dedupe_start()
	}
	remote_request_render()
}

// Resolves every host name off the main thread, then merges duplicates (boot, host added).
remote_dedupe_start :: proc() {
	if len(g_remote.hosts) == 0 do return
	if g_remote.no_persist && len(g_remote_cfg.ssh_path) == 0 do return // headless probes: never run ssh
	if g_dedupe.running {
		g_dedupe.again = true
		return
	}
	g_dedupe.running = true
	j := new(Dedupe_Job)
	j.names = make([]string, len(g_remote.hosts))
	j.dests = make([]string, len(g_remote.hosts))
	for h, i in g_remote.hosts do j.names[i] = strings.clone(h.name)
	g_remote_ctx = context
	diri_os_dispatch_async_bg(dedupe_work, dedupe_done, j)
}
