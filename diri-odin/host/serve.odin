package main

// `diri-odin-host serve`: the far end of the app's single `ssh -T` per host. Frames in on stdin,
// out on stdout. It routes per-session frames to holder sockets, spawns holders, lists sessions,
// answers pings, and garbage-collects helper builds no live holder references. It keeps no
// session state of its own: when ssh drops, serve exits and the holders keep running.

import "core:fmt"
import "core:os"
import "core:strings"
import "../sysport/posix"
import rp "../rproto"

Conn :: struct {
	sid: string,
	fd:  posix.FD,
	inq: rp.Queue,
}

Serve :: struct {
	out:       [dynamic]u8,
	conns:     [dynamic]Conn,
	login_env: [dynamic]string, // remote login environment, captured once on first spawn
	env_done:  bool,
	self:      string,
	agents:    Agents_Lookup, // stats.odin
}

serve_flush :: proc(s: ^Serve) -> bool {
	if len(s.out) == 0 do return true
	ok := write_all(stdout_fd(), s.out[:])
	clear(&s.out)
	return ok
}

serve_conn_index :: proc(s: ^Serve, sid: string) -> int {
	for c, i in s.conns do if c.sid == sid do return i
	return -1
}

serve_drop_conn :: proc(s: ^Serve, i: int) {
	posix.close(s.conns[i].fd)
	delete(s.conns[i].sid)
	rp.queue_destroy(&s.conns[i].inq)
	unordered_remove(&s.conns, i)
}

// Parse a holder's meta file (key=value lines).
Meta :: struct {
	agent, title, cwd, origin, build: string,
	created:                          i64,
	pid:                              i32,
	exited:                           bool,
	code:                             i32,
}

read_meta_in :: proc(sdir, sid: string) -> (m: Meta, ok: bool) {
	data: []u8
	when ODIN_OS != .Windows {
		sbuf: [2048]u8
		n, overflow, rok := read_small_meta_raw(sdir, sid, sbuf[:])
		if !rok do return m, false
		if overflow {
			path := strings.concatenate({sdir, "/", sid, ".meta"}, context.temp_allocator)
			d, err := os.read_entire_file_from_path(path, context.temp_allocator)
			if err != nil do return m, false
			data = d
		} else {
			d := make([]u8, n, context.temp_allocator)
			copy(d, sbuf[:n])
			data = d
		}
	} else {
		path := strings.concatenate({sdir, "/", sid, ".meta"}, context.temp_allocator)
		d, err := os.read_entire_file_from_path(path, context.temp_allocator)
		if err != nil do return m, false
		data = d
	}
	rest := string(data)
	for line in strings.split_lines_iterator(&rest) {
		eq := strings.index_byte(line, '=')
		if eq < 0 do continue
		k, v := line[:eq], line[eq + 1:]
		switch k {
		case "agent": m.agent = v
		case "title": m.title = v
		case "cwd": m.cwd = v
		case "origin": m.origin = v
		case "build": m.build = v
		case "created": m.created = parse_i64(v)
		case "pid": m.pid = i32(parse_i64(v))
		case "exit":
			m.exited = true
			m.code = i32(parse_i64(v))
		}
	}
	return m, true
}

// Fast zero-alloc check for serve_stats: only needs to know whether `.meta` exists and has `exit=`.
meta_exited_in :: proc(sdir, sid: string) -> (exited: bool, ok: bool) {
	when ODIN_OS != .Windows {
		sbuf: [2048]u8
		n, overflow, rok := read_small_meta_raw(sdir, sid, sbuf[:])
		if !rok do return false, false
		if !overflow {
			rest := string(sbuf[:n])
			for line in strings.split_lines_iterator(&rest) {
				if strings.has_prefix(line, "exit=") do return true, true
			}
			return false, true
		}
	}
	m, mok := read_meta_in(sdir, sid)
	return m.exited, mok
}

read_meta :: proc(sid: string) -> (m: Meta, ok: bool) {
	return read_meta_in(sock_dir(), sid)
}

parse_i64 :: proc(s: string) -> i64 {
	neg := len(s) > 0 && s[0] == '-'
	v: i64 = 0
	for ch in transmute([]u8)s[neg ? 1 : 0:] {
		if ch < '0' || ch > '9' do break
		v = v * 10 + i64(ch - '0')
	}
	return neg ? -v : v
}

holder_alive_in :: proc(sdir, sid: string) -> bool {
	return uds_probe_in(sdir, sid)
}

holder_alive :: proc(sid: string) -> bool {
	return uds_probe(sock_path(sid))
}

serve_holder_alive :: proc(s: ^Serve, sdir, sid: string) -> bool {
	if serve_conn_index(s, sid) >= 0 do return true
	return holder_alive_in(sdir, sid)
}

list_sids :: proc() -> [dynamic]string {
	return list_sids_in(sock_dir())
}

serve_list :: proc(s: ^Serve) {
	sdir := sock_dir()
	sids := list_sids_in(sdir)
	w, st := rp.begin(&s.out, .Sessions)
	count_at := len(s.out)
	rp.put_u32(w, 0)
	n: u32 = 0
	for sid in sids {
		m, ok := read_meta_in(sdir, sid)
		if !ok do continue
		alive := !m.exited && serve_holder_alive(s, sdir, sid)
		code := m.code
		if !m.exited && !alive do code = -1 // holder gone (reboot / killed): no exit fact
		rp.put_session(w, rp.Session_Info{
			sid = sid, agent = m.agent, title = m.title, cwd = m.cwd, origin = m.origin,
			created = m.created, alive = alive, exit_code = code, build = m.build,
		})
		n += 1
	}
	s.out[count_at + 0] = u8(n)
	s.out[count_at + 1] = u8(n >> 8)
	s.out[count_at + 2] = u8(n >> 16)
	s.out[count_at + 3] = u8(n >> 24)
	rp.end(w, st)
}

// Login env + the client's overrides (TERM, COLORTERM, ...); later keys win.
merge_env :: proc(base, over: []string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	key :: proc(kv: string) -> string {
		eq := strings.index_byte(kv, '=')
		return eq < 0 ? kv : kv[:eq]
	}
	for b in base {
		overridden := false
		for o in over do if env_same(key(o), key(b)) { overridden = true; break }
		if !overridden do append(&out, b)
	}
	for o in over do append(&out, o)
	if len(base) == 0 {
		// No login env captured: inherit the essentials from serve's own environment.
		for k in ([]string{"HOME", "USER", "LOGNAME", "SHELL", "PATH", "LANG"}) {
			v := getenv(k)
			if len(v) == 0 do continue
			has := false
			for o in over do if key(o) == k { has = true; break }
			if !has do append(&out, strings.concatenate({k, "=", v}, context.temp_allocator))
		}
	}
	if ctype := fallback_ctype(out[:]); len(ctype) > 0 do append(&out, strings.concatenate({"LC_CTYPE=", ctype}, context.temp_allocator))
	return out[:]
}

// A host whose login shell names no locale (a bare container, an sshd that takes no LANG from a Mac
// app opened from the Dock) runs every program in the "C" character set, and non-ASCII text shows as
// escapes. Fill in only the character set, only when LC_ALL, LC_CTYPE and LANG are all unset, and
// only with a locale the host has: one it lacks makes every program warn. "" = leave it alone.
fallback_ctype :: proc(env: []string) -> string {
	for kv in env {
		eq := strings.index_byte(kv, '=')
		if eq < 0 || eq == len(kv) - 1 do continue
		switch kv[:eq] {
		case "LC_ALL", "LC_CTYPE", "LANG": return ""
		}
	}
	when ODIN_OS == .Darwin {
		return "en_US.UTF-8"
	} else when ODIN_OS == .Linux {
		// The helper is static musl, so asking its own libc proves nothing about the host's glibc;
		// the compiled locale's folder does. (musl hosts are UTF-8 with any name, and have no folder.)
		for dir in ([]string{"C.utf8", "C.UTF-8"}) {
			if os.exists(strings.concatenate({"/usr/lib/locale/", dir}, context.temp_allocator)) do return "C.UTF-8"
		}
		return ""
	} else {
		return ""
	}
}

serve_spawned :: proc(s: ^Serve, req: u32, sid: string, err: string) {
	w, st := rp.begin(&s.out, .Spawned)
	rp.put_u32(w, req)
	rp.put_str(w, sid)
	rp.put_u8(w, len(err) == 0 ? 1 : 0)
	rp.put_str(w, err)
	rp.end(w, st)
}

serve_spawn :: proc(s: ^Serve, sp: rp.Spawn_Req) {
	if !rp.valid_sid(sp.sid) {
		serve_spawned(s, sp.req, sp.sid, "invalid session id")
		return
	}
	if serve_conn_index(s, sp.sid) >= 0 || holder_alive(sp.sid) {
		serve_spawned(s, sp.req, sp.sid, "") // idempotent: a retried spawn finds its holder
		return
	}
	if len(sock_path(sp.sid)) >= 100 {
		serve_spawned(s, sp.req, sp.sid, "home path too long for a socket")
		return
	}
	if !s.env_done do capture_login_env(s)
	full := sp
	if len(full.cwd) == 0 && len(full.origin) > 0 do full.cwd = find_repo(full.origin)
	sp_env := translate_auth_env(sp.env)
	full.env = merge_env(s.login_env[:], sp_env)
	frame := make([dynamic]u8, context.temp_allocator)
	rp.write_spawn(&frame, full)

	l := serve_start_holder(s, sp.sid, frame[:])
	if strings.has_prefix(l, "ok") {
		serve_spawned(s, sp.req, sp.sid, "")
	} else {
		serve_spawned(s, sp.req, sp.sid, len(l) > 0 ? l : "holder did not start")
	}
}

serve_attach :: proc(s: ^Serve, payload: []u8) {
	r := rp.reader(payload)
	sid := rp.get_str(&r)
	if !r.ok || !rp.valid_sid(sid) do return
	if i := serve_conn_index(s, sid); i >= 0 do serve_drop_conn(s, i)
	fd := uds_connect(sock_path(sid))
	if fd < 0 {
		w, st := rp.begin(&s.out, .Attached)
		rp.put_str(w, sid)
		rp.put_u8(w, 0)
		rp.put_u64(w, 0)
		rp.put_str(w, "no such session")
		rp.end(w, st)
		return
	}
	set_nonblock(fd)
	hello := make([dynamic]u8, context.temp_allocator)
	rp.write_hello(&hello, BUILD_ID)
	w, st := rp.begin(&hello, .Attach)
	append(w.buf, ..payload)
	rp.end(w, st)
	write_all(fd, hello[:])
	append(&s.conns, Conn{sid = strings.clone(sid), fd = fd})
}

// Forward a client frame (Data / Resize / Detach / Kill) to its holder without copying.
serve_route :: proc(s: ^Serve, t: rp.Msg, payload, raw_frame: []u8) {
	r := rp.reader(payload)
	sid := rp.get_str(&r)
	if !r.ok || !rp.valid_sid(sid) do return
	i := serve_conn_index(s, sid)
	if i >= 0 {
		write_all(s.conns[i].fd, raw_frame)
		if t == .Detach || t == .Kill do serve_drop_conn(s, i)
		return
	}
	if t == .Kill {
		if fd := uds_connect(sock_path(sid)); fd >= 0 {
			write_all(fd, raw_frame)
			posix.close(fd)
		} else {
			// Holder already gone: forget the session.
			posix.unlink(strings.clone_to_cstring(meta_path(sid), context.temp_allocator))
			posix.unlink(strings.clone_to_cstring(sock_path(sid), context.temp_allocator))
		}
	}
}

// A clone of the same repository under $HOME (depth <= 3, dot dirs and heavy dirs skipped).
// Current branch of a clone from .git/HEAD ("" when detached or unreadable). Worktree .git files
// point at their gitdir.
repo_branch :: proc(dir: string) -> string {
	if len(dir) == 0 do return ""
	gd := strings.concatenate({dir, "/.git"}, context.temp_allocator)
	if data, err := os.read_entire_file_from_path(gd, context.temp_allocator); err == nil {
		if t := strings.trim_space(string(data)); strings.has_prefix(t, "gitdir: ") {
			gd = t[8:]
			if !rp.is_abs(gd) do gd = strings.concatenate({dir, "/", gd}, context.temp_allocator)
		}
	}
	head, err := os.read_entire_file_from_path(strings.concatenate({gd, "/HEAD"}, context.temp_allocator), context.temp_allocator)
	if err != nil do return ""
	t := strings.trim_space(string(head))
	if !strings.has_prefix(t, "ref: refs/heads/") do return ""
	return t[len("ref: refs/heads/"):]
}

Repo_Dir :: struct {
	path:  string,
	depth: int,
}

find_repo :: proc(key: string) -> string {
	if len(key) == 0 do return ""
	// Level-by-level BFS (depth 0..=3): check every candidate at depth k for `.git` before
	// expanding non-git directories of depth k into depth k+1, so finding a repo at depth 1 or 2
	// avoids opening and enumerating sibling subtrees at that depth.
	curr := make([dynamic]Repo_Dir, 0, 256, context.temp_allocator)
	next := make([dynamic]Repo_Dir, 0, 256, context.temp_allocator)
	expand := make([dynamic]string, 0, 256, context.temp_allocator)
	append(&curr, Repo_Dir{home_dir(), 0})
	visited := 0
	for depth := 0; depth <= 3 && len(curr) > 0 && visited < 20000; depth += 1 {
		clear(&expand)
		for d in curr {
			if depth > 0 {
				ge := probe_git_entry(d.path)
				if ge != .None {
					orig := ge == .Dir ? probe_git_dir_origin(d.path) : rp.repo_origin_for_dir(d.path, context.temp_allocator)
					if orig == key do return d.path
					continue
				}
			}
			if depth < 3 do append(&expand, d.path)
		}
		if depth >= 3 do break
		clear(&next)
		for dir in expand {
			if visited >= 20000 do break
			find_repo_enqueue_subdirs(dir, depth + 1, &next, &visited)
		}
		curr, next = next, curr
	}
	return ""
}

// Replaces internal DIRI_CLAUDE_AUTH_SLOT=<slot> with the host-local absolute path for
// CLAUDE_SECURESTORAGE_CONFIG_DIR so the client never needs to know the remote $HOME in advance.
translate_auth_env :: proc(env: []string) -> []string {
	PREFIX :: "DIRI_CLAUDE_AUTH_SLOT="
	has_slot := false
	for e in env do if strings.has_prefix(e, PREFIX) { has_slot = true; break }
	if !has_slot do return env
	out := make([dynamic]string, 0, len(env), context.temp_allocator)
	for e in env {
		if strings.has_prefix(e, PREFIX) {
			slot := e[len(PREFIX):]
			if rp.valid_slot(slot) {
				dir := strings.concatenate({auth_dir(), "/claude/", slot}, context.temp_allocator)
				append(&out, strings.concatenate({"CLAUDE_SECURESTORAGE_CONFIG_DIR=", dir}, context.temp_allocator))
			}
			continue
		}
		append(&out, e)
	}
	return out[:]
}

// One-time backup of a pre-existing host login file before Diri first writes a synced login.
backup_orig_once :: proc(src_path, backup_dir, backup_name: string) {
	if is_symlink(src_path) do return
	mkdir_0700(root_dir())
	mkdir_0700(auth_dir())
	mkdir_0700(backup_dir)
	dst := strings.concatenate({backup_dir, "/", backup_name}, context.temp_allocator)
	if os.exists(dst) || is_symlink(dst) do return
	fi, serr := os.lstat(src_path, context.temp_allocator)
	if serr != nil || fi.type != .Regular || fi.size <= 0 || fi.size > rp.SYNC_AUTH_MAX_BYTES do return
	data, rerr := os.read_entire_file_from_path(src_path, context.temp_allocator)
	if rerr != nil do return
	_ = write_file_0600(dst, data)
}

// Installs a synced credential payload for Claude, Codex, or Gemini (0700 dirs, 0600 files, no symlinks).
serve_sync_auth :: proc(s: ^Serve, payload: []u8) {
	sa, ok := rp.read_sync_auth(payload)
	if !ok {
		rp.write_auth_synced(&s.out, sa.req, false, "invalid auth payload")
		return
	}
	if is_symlink(root_dir()) || is_symlink(auth_dir()) {
		rp.write_auth_synced(&s.out, sa.req, false, "refusing symlink")
		return
	}
	mkdir_0700(root_dir())
	mkdir_0700(auth_dir())
	written := false
	switch sa.provider {
	case "claude":
		pdir := strings.concatenate({auth_dir(), "/claude"}, context.temp_allocator)
		sdir := strings.concatenate({pdir, "/", sa.slot}, context.temp_allocator)
		if is_symlink(pdir) || is_symlink(sdir) {
			rp.write_auth_synced(&s.out, sa.req, false, "refusing symlink")
			return
		}
		mkdir_0700(pdir)
		mkdir_0700(sdir)
		written = write_file_0600(strings.concatenate({sdir, "/.credentials.json"}, context.temp_allocator), sa.data)
	case "codex":
		cdir := strings.concatenate({home_dir(), "/.codex"}, context.temp_allocator)
		if is_symlink(cdir) {
			rp.write_auth_synced(&s.out, sa.req, false, "refusing symlink")
			return
		}
		mkdir_0700(cdir)
		target := strings.concatenate({cdir, "/auth.json"}, context.temp_allocator)
		backup_orig_once(target, strings.concatenate({auth_dir(), "/codex"}, context.temp_allocator), "host-orig-auth.json")
		written = write_file_0600(target, sa.data)
	case "gemini":
		groot := strings.concatenate({home_dir(), "/.gemini"}, context.temp_allocator)
		gdir := strings.concatenate({groot, "/antigravity-cli"}, context.temp_allocator)
		if is_symlink(groot) || is_symlink(gdir) {
			rp.write_auth_synced(&s.out, sa.req, false, "refusing symlink")
			return
		}
		mkdir_0700(groot)
		mkdir_0700(gdir)
		target := strings.concatenate({gdir, "/antigravity-oauth-token"}, context.temp_allocator)
		backup_orig_once(target, strings.concatenate({auth_dir(), "/gemini"}, context.temp_allocator), "host-orig-token")
		written = write_file_0600(target, sa.data)
	case "grok":
		gdir := strings.concatenate({home_dir(), "/.grok"}, context.temp_allocator)
		if is_symlink(gdir) {
			rp.write_auth_synced(&s.out, sa.req, false, "refusing symlink")
			return
		}
		mkdir_0700(gdir)
		target := strings.concatenate({gdir, "/auth.json"}, context.temp_allocator)
		backup_orig_once(target, strings.concatenate({auth_dir(), "/grok"}, context.temp_allocator), "host-orig-auth.json")
		written = write_file_0600(target, sa.data)
	}
	rp.write_auth_synced(&s.out, sa.req, written, written ? "" : "could not write auth file")
}

// Remove helper builds that are neither this build nor referenced by a live holder.
gc_builds :: proc() {
	bin := strings.concatenate({root_dir(), "/bin"}, context.temp_allocator)
	fis, err := os.read_directory_by_path(bin, -1, context.temp_allocator)
	if err != nil do return
	live := make(map[string]bool, allocator = context.temp_allocator)
	live[BUILD_ID] = true
	for sid in list_sids() {
		m, ok := read_meta(sid)
		if ok && holder_alive(sid) do live[strings.clone(m.build, context.temp_allocator)] = true
	}
	PREFIX :: "diri-odin-host-"
	for fi in fis {
		if !strings.has_prefix(fi.name, PREFIX) do continue
		b := strings.trim_suffix(fi.name[len(PREFIX):], EXE)
		if !rp.valid_build(b) || b in live do continue
		posix.unlink(strings.clone_to_cstring(strings.concatenate({bin, "/", fi.name}, context.temp_allocator), context.temp_allocator))
	}
}

serve_main :: proc() -> int {
	proc_setup()
	in_fd := stdin_fd()
	s := Serve{self = self_path(os.args[0])}
	inq: rp.Queue
	buf: [64 * 1024]u8
	pfds: [dynamic]posix.pollfd
	defer delete(pfds)
	greeted := false
	for {
		free_all(context.temp_allocator)
		resize(&pfds, 1 + len(s.conns))
		pfds[0] = {fd = in_fd, events = {.IN}}
		for c, i in s.conns do pfds[1 + i] = {fd = c.fd, events = {.IN}}
		if posix.poll(raw_data(pfds), posix.nfds_t(len(pfds)), -1) < 0 {
			if posix.errno() == .EINTR do continue
			return 5
		}
		// Holder -> client: frames are forwarded verbatim (they carry their sid).
		for i := len(s.conns) - 1; i >= 0; i -= 1 {
			if pfds[1 + i].revents == {} do continue
			cn := &s.conns[i]
			budget := 256 * 1024
			for budget > 0 {
				n := posix.read(cn.fd, &buf[0], len(buf))
				if n <= 0 {
					if n < 0 && (posix.errno() == .EAGAIN || posix.errno() == .EINTR) do break
					// Holder closed the attach (revoked by another client, or gone).
					rp.write_sid(&s.out, .Detach, cn.sid)
					serve_drop_conn(&s, i)
					break
				}
				budget -= int(n)
				if rp.queue_len(&cn.inq) == 0 {
					total_used := 0
					for {
						_, _, used, st := rp.next_frame(buf[total_used:n])
						if st != .Ok do break
						total_used += used
					}
					if total_used > 0 do append(&s.out, ..buf[:total_used])
					if total_used < int(n) do append(&cn.inq.buf, ..buf[total_used:n])
				} else {
					append(&cn.inq.buf, ..buf[:n])
					q := rp.queue_bytes(&cn.inq)
					total_used := 0
					for {
						_, _, used, st := rp.next_frame(q[total_used:])
						if st != .Ok do break
						total_used += used
					}
					if total_used > 0 {
						append(&s.out, ..q[:total_used])
						rp.queue_consume(&cn.inq, total_used)
					}
				}
				if int(n) < len(buf) do break
			}
		}
		if pfds[0].revents != {} {
			n := posix.read(in_fd, &buf[0], len(buf))
			if n <= 0 {
				if n < 0 && posix.errno() == .EINTR do continue
				return 0 // ssh closed: holders keep running
			}
			append(&inq.buf, ..buf[:n])
			for {
				t, payload, used, st := rp.next_frame(rp.queue_bytes(&inq))
				if st == .Too_Big {
					rp.write_error(&s.out, .Too_Big, "frame too large")
					serve_flush(&s)
					return 6
				}
				if st != .Ok do break
				if !greeted {
					hello, ok := rp.read_hello(payload)
					e := rp.hello_compatible(hello)
					if t != .Hello || !ok || e != .None {
						rp.write_error(&s.out, e == .None ? .Bad_Request : e, fmt.tprintf("host speaks protocol %d.%d", rp.MAJOR, rp.MINOR))
						serve_flush(&s)
						return 3
					}
					greeted = true
					w, st2 := rp.begin(&s.out, .Hello_Ok)
					rp.put_u16(w, rp.MAJOR)
					rp.put_u16(w, rp.MINOR)
					rp.put_str(w, BUILD_ID)
					rp.put_str(w, HOST_OS)
					rp.put_str(w, ODIN_ARCH == .amd64 ? "amd64" : "arm64")
					rp.put_str(w, home_dir())
					rp.end(w, st2)
					serve_flush(&s)
					gc_builds()
				} else {
					r := rp.reader(payload)
					#partial switch t {
					case .Ping:
						rp.write_u64_msg(&s.out, .Pong, rp.get_u64(&r))
					case .List:
						serve_list(&s)
					case .Spawn:
						if sp, ok := rp.read_spawn(payload, context.temp_allocator); ok {
							serve_spawn(&s, sp)
						}
					case .Attach:
						serve_attach(&s, payload)
					case .Data, .Resize, .Detach, .Kill:
						serve_route(&s, t, payload, rp.queue_bytes(&inq)[:used])
					case .Stats_Req:
						serve_stats(&s, rp.get_u8(&r) != 0)
					case .Sync_Auth:
						serve_sync_auth(&s, payload)
					case .Folder_List:
						if path := rp.get_str(&r); r.ok do serve_folder_list(&s, path) // folders.odin
					case .Repo_List:
						serve_repo_list(&s) // folders.odin
					case .Repo_Find:
						req := rp.get_u32(&r)
						key := rp.get_str(&r)
						w, st2 := rp.begin(&s.out, .Repo_Found)
						rp.put_u32(w, req)
						path := find_repo(key)
						rp.put_str(w, path)
						rp.put_str(w, repo_branch(path))
						rp.end(w, st2)
					}
				}
				rp.queue_consume(&inq, used)
			}
		}
		if !serve_flush(&s) do return 0
	}
}
