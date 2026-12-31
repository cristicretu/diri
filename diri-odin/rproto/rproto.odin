package rproto

// Diri Odin remote protocol: shared by the app (package diri, src/remote_*.odin) and the
// bootstrapped host binary (host/). One `ssh -T` per host carries these frames between the app
// and `diri-odin-host serve`; the same frames go between `serve` and each per-terminal holder
// over its Unix socket.
//
// Frame: u32 LE length (type byte + payload), u8 type, payload. Integers are little endian,
// strings and byte blobs are u32 length + bytes. A frame larger than MAX_FRAME is a protocol
// error on both sides (the reader never allocates for it).
//
// Versioning: MAJOR changes are incompatible and fail the handshake with Err.Version; MINOR
// additions are additive (new message types are ignored by older peers, new trailing fields are
// read only when present).

import "core:os"
import "core:strings"

MAGIC :: u32(0x49524944) // "DIRI"
MAJOR :: u16(1)
MINOR :: u16(6) // 1: Fg frames, branch in Repo_Found; 2: Stats; 3: FLAG_PIPE_STDIN; 4: Sync_Auth; 5: FLAG_PLAIN, Stats_Req's byte; 6: Folder_List, Repo_List
MAX_FRAME :: 1 << 20
HEADER :: 5

Msg :: enum u8 {
	None      = 0,
	Hello     = 1,  // magic u32, major u16, minor u16, build str
	Hello_Ok  = 2,  // major u16, minor u16, build str, os str, arch str, home str
	Ping      = 3,  // nonce u64
	Pong      = 4,  // nonce u64
	List      = 5,  // (empty)
	Sessions  = 6,  // count u32, Session_Info...
	Spawn     = 7,  // Spawn_Req
	Spawned   = 8,  // req u32, sid str, ok u8, err str
	Attach    = 9,  // sid str, from_seq u64, cols u16, rows u16
	Attached  = 10, // sid str, ok u8, start_seq u64, err str
	Data      = 11, // sid str, seq u64, bytes (input: seq ignored)
	Resize    = 12, // sid str, cols u16, rows u16
	Detach    = 13, // sid str
	Kill      = 14, // sid str
	Exited    = 15, // sid str, code i32
	Error     = 16, // code u16, msg str
	Repo_Find = 17, // req u32, origin key str
	Repo_Found = 18, // req u32, path str ("" = none), branch str (minor >= 1; "" = detached / unknown)
	Fg        = 19, // sid str, pid i32, exe str, argc u16, argv str..., cwd str (holder -> client, on change)
	Stats_Req   = 20, // [u8 1 = look for the agents again, minor >= 5] (minor >= 2; older helpers ignore it)
	Stats       = 21, // Host_Stats
	Sync_Auth   = 22, // Sync_Auth_Req (minor >= 4; provisions an agent credential file on the host)
	Auth_Synced = 23, // req u32, ok u8, err str (minor >= 4)
	Folder_List   = 24, // path str: absolute, or "~" and "~/..." (minor >= 6)
	Folder_Listed = 25, // asked str, Folder, count u32, name str... (minor >= 6)
	Repo_List     = 26, // (empty) (minor >= 6)
	Repo_Listed   = 27, // count u32, Folder... (minor >= 6)
}

Err :: enum u16 {
	None        = 0,
	Version     = 1, // protocol major mismatch
	Magic       = 2,
	No_Session  = 3,
	Spawn       = 4,
	Too_Big     = 5,
	Bad_Request = 6,
}

FLAG_RETURN_SHELL :: u8(1) // when the agent exits, the holder starts a login shell in the same PTY
// The agent's stdin is a pipe fed with the session's input, not the PTY: a chat CLI reads
// stream-json from it (Claude refuses stream-json input from a terminal). Output stays on the PTY.
FLAG_PIPE_STDIN :: u8(2)
// Nobody watches this program: its output is read by Diri (a chat's JSON) and has to arrive as it was
// written. A PTY does that, so only a Windows host acts on it: the program gets pipes there, because a
// console there redraws what goes through it. Helpers from before minor 5 ignore it.
FLAG_PLAIN :: u8(4)

// ── Writer ───────────────────────────────────────────────────────────────────

Writer :: struct {
	buf: ^[dynamic]u8,
}

begin :: proc(buf: ^[dynamic]u8, t: Msg) -> (w: Writer, start: int) {
	start = len(buf)
	append(buf, 0, 0, 0, 0, u8(t))
	return Writer{buf}, start
}

end :: proc(w: Writer, start: int) {
	n := u32(len(w.buf) - start - 4)
	w.buf[start + 0] = u8(n)
	w.buf[start + 1] = u8(n >> 8)
	w.buf[start + 2] = u8(n >> 16)
	w.buf[start + 3] = u8(n >> 24)
}

put_u8 :: proc(w: Writer, v: u8) {append(w.buf, v)}
put_u16 :: proc(w: Writer, v: u16) {append(w.buf, u8(v), u8(v >> 8))}
put_u32 :: proc(w: Writer, v: u32) {append(w.buf, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))}
put_u64 :: proc(w: Writer, v: u64) {
	put_u32(w, u32(v))
	put_u32(w, u32(v >> 32))
}
put_i32 :: proc(w: Writer, v: i32) {put_u32(w, u32(v))}
put_i64 :: proc(w: Writer, v: i64) {put_u64(w, u64(v))}
put_bytes :: proc(w: Writer, b: []u8) {
	put_u32(w, u32(len(b)))
	append(w.buf, ..b)
}
put_str :: proc(w: Writer, s: string) {put_bytes(w, transmute([]u8)s)}

// ── Reader ───────────────────────────────────────────────────────────────────

Reader :: struct {
	data: []u8,
	off:  int,
	ok:   bool,
}

reader :: proc(payload: []u8) -> Reader {return Reader{payload, 0, true}}

@(private)
take :: proc(r: ^Reader, n: int) -> []u8 {
	if !r.ok || n < 0 || r.off + n > len(r.data) {
		r.ok = false
		return nil
	}
	s := r.data[r.off:r.off + n]
	r.off += n
	return s
}

get_u8 :: proc(r: ^Reader) -> u8 {
	b := take(r, 1)
	return r.ok ? b[0] : 0
}
get_u16 :: proc(r: ^Reader) -> u16 {
	b := take(r, 2)
	return r.ok ? u16(b[0]) | u16(b[1]) << 8 : 0
}
get_u32 :: proc(r: ^Reader) -> u32 {
	b := take(r, 4)
	return r.ok ? u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24 : 0
}
get_u64 :: proc(r: ^Reader) -> u64 {
	lo := get_u32(r)
	hi := get_u32(r)
	return u64(lo) | u64(hi) << 32
}
get_i32 :: proc(r: ^Reader) -> i32 {return i32(get_u32(r))}
get_i64 :: proc(r: ^Reader) -> i64 {return i64(get_u64(r))}
get_bytes :: proc(r: ^Reader) -> []u8 {
	n := get_u32(r)
	if !r.ok || int(n) > MAX_FRAME {
		r.ok = false
		return nil
	}
	return take(r, int(n))
}
// The string aliases the frame buffer: clone it to keep it.
get_str :: proc(r: ^Reader) -> string {return string(get_bytes(r))}
more :: proc(r: ^Reader) -> bool {return r.ok && r.off < len(r.data)}

// ── Frame splitting ──────────────────────────────────────────────────────────

Parse :: enum u8 {
	Need_More,
	Ok,
	Too_Big,
}

// Next complete frame at the start of buf. `consumed` covers header + payload.
next_frame :: proc(buf: []u8) -> (t: Msg, payload: []u8, consumed: int, st: Parse) {
	if len(buf) < HEADER do return .None, nil, 0, .Need_More
	n := int(u32(buf[0]) | u32(buf[1]) << 8 | u32(buf[2]) << 16 | u32(buf[3]) << 24)
	if n < 1 || n > MAX_FRAME do return .None, nil, 0, .Too_Big
	if len(buf) < 4 + n do return .None, nil, 0, .Need_More
	return Msg(buf[4]), buf[5:4 + n], 4 + n, .Ok
}

// Accumulating byte queue with O(1) amortized consume (compacts when half is dead).
Queue :: struct {
	buf:  [dynamic]u8,
	head: int,
}

queue_bytes :: proc(q: ^Queue) -> []u8 {return q.buf[q.head:]}
queue_len :: proc(q: ^Queue) -> int {return len(q.buf) - q.head}
queue_consume :: proc(q: ^Queue, n: int) {
	q.head += n
	if q.head >= len(q.buf) {
		clear(&q.buf)
		q.head = 0
	} else if q.head > 64 * 1024 && q.head * 2 > len(q.buf) {
		rest := len(q.buf) - q.head
		copy(q.buf[:rest], q.buf[q.head:])
		resize(&q.buf, rest)
		q.head = 0
	}
}
queue_destroy :: proc(q: ^Queue) {
	delete(q.buf)
	q^ = {}
}

// ── Typed helpers ────────────────────────────────────────────────────────────

Hello :: struct {
	magic: u32,
	major: u16,
	minor: u16,
	build: string,
}

write_hello :: proc(buf: ^[dynamic]u8, build: string) {
	w, s := begin(buf, .Hello)
	put_u32(w, MAGIC)
	put_u16(w, MAJOR)
	put_u16(w, MINOR)
	put_str(w, build)
	end(w, s)
}

read_hello :: proc(p: []u8) -> (h: Hello, ok: bool) {
	r := reader(p)
	h.magic = get_u32(&r)
	h.major = get_u16(&r)
	h.minor = get_u16(&r)
	h.build = get_str(&r)
	return h, r.ok
}

// Handshake check, either side.
hello_compatible :: proc(h: Hello) -> Err {
	if h.magic != MAGIC do return .Magic
	if h.major != MAJOR do return .Version
	return .None
}

write_error :: proc(buf: ^[dynamic]u8, code: Err, msg: string) {
	w, s := begin(buf, .Error)
	put_u16(w, u16(code))
	put_str(w, msg)
	end(w, s)
}

write_sid :: proc(buf: ^[dynamic]u8, t: Msg, sid: string) {
	w, s := begin(buf, t)
	put_str(w, sid)
	end(w, s)
}

write_data :: proc(buf: ^[dynamic]u8, sid: string, seq: u64, data: []u8) {
	reserve(buf, len(buf) + HEADER + 4 + len(sid) + 8 + 4 + len(data))
	w, s := begin(buf, .Data)
	put_str(w, sid)
	put_u64(w, seq)
	put_bytes(w, data)
	end(w, s)
}

write_attach :: proc(buf: ^[dynamic]u8, sid: string, from_seq: u64, cols, rows: u16) {
	w, s := begin(buf, .Attach)
	put_str(w, sid)
	put_u64(w, from_seq)
	put_u16(w, cols)
	put_u16(w, rows)
	end(w, s)
}

write_resize :: proc(buf: ^[dynamic]u8, sid: string, cols, rows: u16) {
	w, s := begin(buf, .Resize)
	put_str(w, sid)
	put_u16(w, cols)
	put_u16(w, rows)
	end(w, s)
}

write_u64_msg :: proc(buf: ^[dynamic]u8, t: Msg, v: u64) {
	w, s := begin(buf, t)
	put_u64(w, v)
	end(w, s)
}

Spawn_Req :: struct {
	req:   u32,
	sid:   string,
	agent: string, // display kind ("Claude", "Shell"): stored in the holder's meta for LIST
	title: string,
	argv:  []string, // empty = the user's login shell
	cwd:   string,   // "" = $HOME
	env:   []string, // "K=V" overrides on top of the remote login environment
	cols:  u16,
	rows:  u16,
	flags: u8,
	origin: string, // repo identity: with cwd "", the host looks for a clone of it under $HOME
}

write_spawn :: proc(buf: ^[dynamic]u8, sp: Spawn_Req) {
	w, s := begin(buf, .Spawn)
	put_u32(w, sp.req)
	put_str(w, sp.sid)
	put_str(w, sp.agent)
	put_str(w, sp.title)
	put_u16(w, u16(len(sp.argv)))
	for a in sp.argv do put_str(w, a)
	put_str(w, sp.cwd)
	put_u16(w, u16(len(sp.env)))
	for e in sp.env do put_str(w, e)
	put_u16(w, sp.cols)
	put_u16(w, sp.rows)
	put_u8(w, sp.flags)
	put_str(w, sp.origin)
	end(w, s)
}

// argv / env slices are allocated with `allocator`; strings alias the payload.
read_spawn :: proc(p: []u8, allocator := context.allocator) -> (sp: Spawn_Req, ok: bool) {
	r := reader(p)
	sp.req = get_u32(&r)
	sp.sid = get_str(&r)
	sp.agent = get_str(&r)
	sp.title = get_str(&r)
	na := int(get_u16(&r))
	if !r.ok || na > 256 do return sp, false
	sp.argv = make([]string, na, allocator)
	for i in 0 ..< na do sp.argv[i] = get_str(&r)
	sp.cwd = get_str(&r)
	ne := int(get_u16(&r))
	if !r.ok || ne > 256 do return sp, false
	sp.env = make([]string, ne, allocator)
	for i in 0 ..< ne do sp.env[i] = get_str(&r)
	sp.cols = get_u16(&r)
	sp.rows = get_u16(&r)
	sp.flags = get_u8(&r)
	if more(&r) do sp.origin = get_str(&r)
	return sp, r.ok
}

Session_Info :: struct {
	sid:       string,
	agent:     string,
	title:     string,
	cwd:       string,
	origin:    string, // normalized repo identity of cwd ("" = not a repo / no origin)
	created:   i64,
	alive:     bool,   // the agent (or its return shell) is still running
	exit_code: i32,
	build:     string, // host build that owns the holder
}

put_session :: proc(w: Writer, si: Session_Info) {
	put_str(w, si.sid)
	put_str(w, si.agent)
	put_str(w, si.title)
	put_str(w, si.cwd)
	put_str(w, si.origin)
	put_i64(w, si.created)
	put_u8(w, si.alive ? 1 : 0)
	put_i32(w, si.exit_code)
	put_str(w, si.build)
}

get_session :: proc(r: ^Reader) -> (si: Session_Info) {
	si.sid = get_str(r)
	si.agent = get_str(r)
	si.title = get_str(r)
	si.cwd = get_str(r)
	si.origin = get_str(r)
	si.created = get_i64(r)
	si.alive = get_u8(r) != 0
	si.exit_code = get_i32(r)
	si.build = get_str(r)
	return
}

// ── Validation ───────────────────────────────────────────────────────────────

// Session ids name socket files on the host: lowercase hex/alnum only, bounded.
valid_sid :: proc(s: string) -> bool {
	if len(s) < 4 || len(s) > 32 do return false
	for c in transmute([]u8)s {
		if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) do return false
	}
	return true
}

// "/home/me", and on a Windows machine "C:/Users/me".
is_abs :: proc(p: string) -> bool {
	if strings.has_prefix(p, "/") do return true
	return len(p) >= 3 && ((p[0] >= 'A' && p[0] <= 'Z') || (p[0] >= 'a' && p[0] <= 'z')) && p[1] == ':' && (p[2] == '/' || p[2] == '\\')
}

// Build ids are interpolated into the bootstrap script and file names: lowercase hex only.
valid_build :: proc(s: string) -> bool {
	if len(s) < 8 || len(s) > 64 do return false
	for c in transmute([]u8)s {
		if !((c >= 'a' && c <= 'f') || (c >= '0' && c <= '9')) do return false
	}
	return true
}

// Auth slot names name subdirectories under ~/.diri-odin-host/auth/<provider>/: safe path segments only.
valid_slot :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 64 do return false
	for c in transmute([]u8)s {
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_') do return false
	}
	return true
}

// ── Repository identity (same repo across machines = one project folder) ────
//
// The key is the normalized origin URL: scheme, user,
// port and ".git" dropped, host lowercased, "host:owner/repo" scp syntax folded into a path.
//   git@github.com:Cristi/Diri.git  ->  github.com/Cristi/Diri
//   https://user@GitHub.com/Cristi/Diri  ->  github.com/Cristi/Diri

origin_key :: proc(url: string, allocator := context.allocator) -> string {
	u := strings.trim_space(url)
	if len(u) == 0 do return ""
	if i := strings.index(u, "://"); i >= 0 {
		u = u[i + 3:]
	} else if c := strings.index_byte(u, ':'); c > 0 && strings.index_byte(u[:c], '/') < 0 {
		// scp syntax host:path
		u = strings.concatenate({u[:c], "/", u[c + 1:]}, context.temp_allocator)
	} else if len(u) > 0 && u[0] == '/' {
		return "" // a local path remote names no shared identity
	}
	if at := strings.index_byte(u, '@'); at >= 0 && at < strings.index_byte(u, '/') {
		u = u[at + 1:]
	}
	slash := strings.index_byte(u, '/')
	if slash <= 0 do return ""
	host := u[:slash]
	path := strings.trim(u[slash:], "/")
	if c := strings.index_byte(host, ':'); c >= 0 do host = host[:c]
	path = strings.trim_suffix(path, ".git")
	path = strings.trim_right(path, "/")
	if len(host) == 0 || len(path) == 0 do return ""
	has_upper := false
	for ch in transmute([]u8)host {
		if ch >= 'A' && ch <= 'Z' {
			has_upper = true
			break
		}
	}
	lhost := has_upper ? strings.to_lower(host, context.temp_allocator) : host
	return strings.concatenate({lhost, "/", path}, allocator)
}

// The [remote "origin"] url in a git config file's text.
config_origin_url :: proc(text: string) -> string {
	in_origin := false
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		l := strings.trim_space(line)
		if len(l) == 0 || l[0] == '#' || l[0] == ';' do continue
		if l[0] == '[' {
			in_origin = strings.has_prefix(l, `[remote "origin"]`)
			continue
		}
		if !in_origin do continue
		eq := strings.index_byte(l, '=')
		if eq < 0 do continue
		if strings.trim_space(l[:eq]) == "url" do return strings.trim_space(l[eq + 1:])
	}
	return ""
}

// Origin key of the repository containing `dir` (walks up to 32 levels; follows a worktree's
// `.git` file to its common dir). Reads two small files, no git subprocess.
repo_origin_for_dir :: proc(dir: string, allocator := context.allocator) -> string {
	d := strings.trim_right(dir, "/")
	for _ in 0 ..< 32 {
		if len(d) == 0 do break
		gp := strings.concatenate({d, "/.git"}, context.temp_allocator)
		if os.is_dir(gp) {
			return origin_from_git_dir(gp, allocator)
		}
		if data, err := os.read_entire_file_from_path(gp, context.temp_allocator); err == nil {
			s := strings.trim_space(string(data))
			if strings.has_prefix(s, "gitdir:") {
				gd := strings.trim_space(s[7:])
				if len(gd) > 0 && !is_abs(gd) do gd = strings.concatenate({d, "/", gd}, context.temp_allocator)
				// .../.git/worktrees/<name> -> commondir
				if cd, e2 := os.read_entire_file_from_path(strings.concatenate({gd, "/commondir"}, context.temp_allocator), context.temp_allocator); e2 == nil {
					c := strings.trim_space(string(cd))
					if len(c) > 0 && !is_abs(c) do c = strings.concatenate({gd, "/", c}, context.temp_allocator)
					return origin_from_git_dir(c, allocator)
				}
				return origin_from_git_dir(gd, allocator)
			}
		}
		i := strings.last_index_byte(d, '/')
		if i <= 0 do break
		d = d[:i]
	}
	return ""
}

origin_from_git_dir :: proc(git_dir: string, allocator := context.allocator) -> string {
	data, err := os.read_entire_file_from_path(strings.concatenate({git_dir, "/config"}, context.temp_allocator), context.temp_allocator)
	if err != nil do return ""
	return origin_key(config_origin_url(string(data)), allocator)
}

// Foreground program of a holder's PTY (minor 1). The client names the row from it.
Fg_Info :: struct {
	sid:  string,
	pid:  i32,
	exe:  string,
	argv: []string,
	cwd:  string,
	jobs: u16, // background and paused jobs of its shells; last and optional, helpers from before it leave it out
}

FG_ARGV_MAX :: 32

write_fg :: proc(buf: ^[dynamic]u8, f: Fg_Info) {
	w, s := begin(buf, .Fg)
	put_str(w, f.sid)
	put_i32(w, f.pid)
	put_str(w, f.exe)
	n := min(len(f.argv), FG_ARGV_MAX)
	put_u16(w, u16(n))
	for a in f.argv[:n] do put_str(w, a)
	put_str(w, f.cwd)
	put_u16(w, f.jobs)
	end(w, s)
}

// Strings point into `p`; argv is allocated with `allocator`.
read_fg :: proc(p: []u8, allocator := context.temp_allocator) -> (f: Fg_Info, ok: bool) {
	r := reader(p)
	f.sid = get_str(&r)
	f.pid = get_i32(&r)
	f.exe = get_str(&r)
	n := int(get_u16(&r))
	if !r.ok || n > FG_ARGV_MAX do return
	argv := make([]string, n, allocator)
	for i in 0 ..< n do argv[i] = get_str(&r)
	f.argv = argv
	f.cwd = get_str(&r)
	if r.ok && len(r.data) - r.off >= 2 do f.jobs = get_u16(&r)
	ok = r.ok && valid_sid(f.sid)
	return
}

// Cheap facts about the host for Settings › Hosts (minor 2). 0 = unknown. `agents` is one
// "name version" per line for the agent CLIs found on the host's login PATH ("" while still
// being looked up the first time).
Host_Stats :: struct {
	cores:        u16,
	load_milli:   u32, // 1-minute load average × 1000
	mem_total:    u64, // bytes
	mem_avail:    u64,
	disk_free:    u64, // bytes free to this user on the home directory's file system
	disk_total:   u64,
	uptime_s:     u64,
	sessions:     u32, // running Holders
	agents:       string,
	agents_ready: bool,
}

write_stats :: proc(buf: ^[dynamic]u8, h: Host_Stats) {
	w, st := begin(buf, .Stats)
	put_u16(w, h.cores)
	put_u32(w, h.load_milli)
	put_u64(w, h.mem_total)
	put_u64(w, h.mem_avail)
	put_u64(w, h.disk_free)
	put_u64(w, h.disk_total)
	put_u64(w, h.uptime_s)
	put_u32(w, h.sessions)
	put_str(w, h.agents)
	put_u8(w, h.agents_ready ? 1 : 0)
	end(w, st)
}

read_stats :: proc(payload: []u8) -> (h: Host_Stats, ok: bool) {
	r := reader(payload)
	h.cores = get_u16(&r)
	h.load_milli = get_u32(&r)
	h.mem_total = get_u64(&r)
	h.mem_avail = get_u64(&r)
	h.disk_free = get_u64(&r)
	h.disk_total = get_u64(&r)
	h.uptime_s = get_u64(&r)
	h.sessions = get_u32(&r)
	h.agents = get_str(&r) // borrows payload
	h.agents_ready = get_u8(&r) != 0
	return h, r.ok
}

// A folder on the host, for picking where a session runs (minor 6).
Folder :: struct {
	path:   string, // absolute, "/" between names on Windows too; "" = there is no such folder
	origin: string, // origin_key of the repository it is in ("" = none)
	branch: string, // "" = not the top of a repository, or no branch checked out
}

// A listing stops here: far more than anyone scrolls through, and well inside MAX_FRAME.
FOLDER_NAMES_MAX  :: 4000
FOLDER_REPOS_MAX  :: 500
FOLDER_BYTES_MAX  :: MAX_FRAME / 2

put_folder :: proc(w: Writer, f: Folder) {
	put_str(w, f.path)
	put_str(w, f.origin)
	put_str(w, f.branch)
}

// Strings point into the payload.
get_folder :: proc(r: ^Reader) -> (f: Folder) {
	f.path = get_str(r)
	f.origin = get_str(r)
	f.branch = get_str(r)
	return
}

write_folder_list :: proc(buf: ^[dynamic]u8, path: string) {
	w, st := begin(buf, .Folder_List)
	put_str(w, path)
	end(w, st)
}

write_repo_list :: proc(buf: ^[dynamic]u8) {
	w, st := begin(buf, .Repo_List)
	end(w, st)
}

write_folder_listed :: proc(buf: ^[dynamic]u8, asked: string, f: Folder, names: []string) {
	w, st := begin(buf, .Folder_Listed)
	put_str(w, asked)
	put_folder(w, f)
	n, bytes := 0, 0
	for name in names {
		if n >= FOLDER_NAMES_MAX || bytes + len(name) + 4 > FOLDER_BYTES_MAX do break
		bytes += len(name) + 4
		n += 1
	}
	put_u32(w, u32(n))
	for name in names[:n] do put_str(w, name)
	end(w, st)
}

read_folder_listed :: proc(p: []u8, allocator := context.temp_allocator) -> (asked: string, f: Folder, names: []string, ok: bool) {
	r := reader(p)
	asked = get_str(&r)
	f = get_folder(&r)
	n := int(get_u32(&r))
	if !r.ok || n > FOLDER_NAMES_MAX do return
	names = make([]string, n, allocator)
	for &name in names do name = get_str(&r)
	return asked, f, names, r.ok
}

write_repo_listed :: proc(buf: ^[dynamic]u8, repos: []Folder) {
	w, st := begin(buf, .Repo_Listed)
	n, bytes := 0, 0
	for f in repos {
		size := len(f.path) + len(f.origin) + len(f.branch) + 12
		if n >= FOLDER_REPOS_MAX || bytes + size > FOLDER_BYTES_MAX do break
		bytes += size
		n += 1
	}
	put_u32(w, u32(n))
	for f in repos[:n] do put_folder(w, f)
	end(w, st)
}

read_repo_listed :: proc(p: []u8, allocator := context.temp_allocator) -> (repos: []Folder, ok: bool) {
	r := reader(p)
	n := int(get_u32(&r))
	if !r.ok || n > FOLDER_REPOS_MAX do return
	repos = make([]Folder, n, allocator)
	for &f in repos do f = get_folder(&r)
	return repos, r.ok
}

// Provision an agent's credential payload on the host over the authenticated SSH channel (minor 4).
// `provider` is "claude", "codex", or "gemini"; `slot` is a safe identifier (valid_slot).
// Credentials are never echoed back or logged.
SYNC_AUTH_MAX_BYTES :: 256 * 1024

Sync_Auth_Req :: struct {
	req:      u32,
	provider: string,
	slot:     string,
	data:     []u8,
}

write_sync_auth :: proc(buf: ^[dynamic]u8, sa: Sync_Auth_Req) {
	w, st := begin(buf, .Sync_Auth)
	put_u32(w, sa.req)
	put_str(w, sa.provider)
	put_str(w, sa.slot)
	put_bytes(w, sa.data)
	end(w, st)
}

// Slices borrow `payload`.
read_sync_auth :: proc(payload: []u8) -> (sa: Sync_Auth_Req, ok: bool) {
	r := reader(payload)
	sa.req = get_u32(&r)
	sa.provider = get_str(&r)
	sa.slot = get_str(&r)
	sa.data = get_bytes(&r)
	if !r.ok || !valid_slot(sa.slot) || len(sa.data) == 0 || len(sa.data) > SYNC_AUTH_MAX_BYTES do return sa, false
	switch sa.provider {
	case "claude", "codex", "gemini", "grok":
		return sa, true
	}
	return sa, false
}

write_auth_synced :: proc(buf: ^[dynamic]u8, req: u32, ok: bool, err: string) {
	w, st := begin(buf, .Auth_Synced)
	put_u32(w, req)
	put_u8(w, ok ? 1 : 0)
	put_str(w, err)
	end(w, st)
}

read_auth_synced :: proc(payload: []u8) -> (req: u32, ok_flag: bool, err: string, parsed: bool) {
	r := reader(payload)
	req = get_u32(&r)
	ok_flag = get_u8(&r) != 0
	err = get_str(&r)
	return req, ok_flag, err, r.ok
}

// Where agents' own installers put their commands on Windows, under the user folder. A session that
// was open before doesn't have them on its PATH, so the helper and the app's scripts add them.
WIN_AGENT_DIRS :: [?]string{
	".local/bin", // Claude Code, Goose, uv's
	"AppData/Local/Programs/OpenAI/Codex/bin",
	"AppData/Roaming/npm",
	"AppData/Local/agy/bin",
	"AppData/Local/cursor-agent",
	"AppData/Local/devin/cli/bin",
	"AppData/Local/hermes/bin",
	".grok/bin",
	".kimi-code/bin",
	".amp/bin",
	"bin", // Factory Droid
}
