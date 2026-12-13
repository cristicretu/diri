#+build !windows
package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// BROWSER EXTENSION NATIVE HOST
//
// The Diri extension (chrome-ext/) calls chrome.runtime.connectNative("dev.diri.odin").
// Chrome starts this binary with the extension's origin as its only argument and speaks
// Native Messaging on stdin/stdout: a 4-byte little-endian length, then UTF-8 JSON.
//
// The host is a pipe, nothing more: it listens on an owner-only Unix socket in
// ext_bridge_dir() and relays each `diri-cua mcp` request to the extension, and the reply
// back. Requests and replies use the same framing on the socket. The host adds its own
// "id" (last key, so it wins over any id the client sent) and routes replies by the "id"
// the extension writes first. It answers "status" itself from the extension's hello.
//
// One poll() loop with no timeout: idle means blocked in the kernel. It exits when Chrome
// closes stdin (the browser quit or the extension went away) and removes its socket.
//
// Why Native Messaging and not a localhost WebSocket: Chrome authenticates the caller
// (only the extension id in allowed_origins can start the host, and only Chrome holds its
// stdio), so there is no port for other local processes or web pages to reach and no
// shared secret to store; and the extension never has to reconnect on a timer, because
// Chrome spawns the host on demand.
// ═════════════════════════════════════════════════════════════════════════════

EXT_HOST_NAME        :: "dev.diri.odin"
EXT_ID               :: "fndhaeiakdmekljjlcpiphapgffeieha"
EXT_ORIGIN           :: "chrome-extension://" + EXT_ID + "/"
EXT_EXPECTED_VERSION :: "1.4.0"
EXT_MAX_FRAME        :: 64 * 1024 * 1024 // Chrome's own limit for messages to a host
EXT_MAX_TO_EXT       :: 1024 * 1024      // and for messages from the host to the extension

// ── Framing ──────────────────────────────────────────────────────────────────

ext_frame_encode :: proc(payload: string, allocator := context.temp_allocator) -> []u8 {
	out := make([]u8, 4 + len(payload), allocator)
	n := u32(len(payload))
	out[0] = u8(n)
	out[1] = u8(n >> 8)
	out[2] = u8(n >> 16)
	out[3] = u8(n >> 24)
	copy(out[4:], payload)
	return out
}

// Takes one complete frame off the front of `buf`. `bad` = the length is over the limit.
ext_frame_take :: proc(buf: ^[dynamic]u8, allocator := context.temp_allocator) -> (payload: string, ok: bool, bad: bool) {
	if len(buf) < 4 do return "", false, false
	n := int(buf[0]) | int(buf[1]) << 8 | int(buf[2]) << 16 | int(buf[3]) << 24
	if n < 0 || n > EXT_MAX_FRAME do return "", false, true
	if len(buf) < 4 + n do return "", false, false
	payload = strings.clone(string(buf[4:4 + n]), allocator)
	rem := len(buf) - (4 + n)
	if rem > 0 do copy(buf[:rem], buf[4 + n:])
	resize(buf, rem)
	return payload, true, false
}

Ext_Fd :: posix.FD

ext_fd_valid :: proc(fd: Ext_Fd) -> bool {
	return fd >= 0
}

ext_fd_close :: proc(fd: Ext_Fd) {
	if fd >= 0 do posix.close(fd)
}

ext_fd_read_timeout :: proc(fd: Ext_Fd, buf: []u8, timeout_ms: int) -> (n: int, closed: bool) {
	pfd := posix.pollfd{fd = fd, events = {.IN}}
	if posix.poll(&pfd, 1, i32(max(timeout_ms, 1))) <= 0 do return 0, false
	r := posix.read(fd, raw_data(buf), len(buf))
	if r <= 0 do return 0, true
	return int(r), false
}

// Socket paths in the bridge dir, newest first.
ext_socket_candidates :: proc(dir: string, allocator := context.temp_allocator) -> []string {
	Cand :: struct {
		path:  string,
		mtime: i64,
	}
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return nil
	cands := make([dynamic]Cand, 0, len(entries), context.temp_allocator)
	for fi in entries {
		if !strings.has_suffix(fi.name, ".sock") do continue
		append(&cands, Cand{path = fi.fullpath, mtime = time.time_to_unix_nano(fi.modification_time)})
	}
	slice.sort_by(cands[:], proc(a, b: Cand) -> bool { return a.mtime > b.mtime })
	out := make([]string, len(cands), allocator)
	for c, i in cands do out[i] = strings.clone(c.path, allocator)
	return out
}

ext_dial :: proc(path: string) -> (fd: Ext_Fd, refused: bool) {
	addr, ok := ext_sockaddr(path)
	if !ok do return -1, false
	fd = posix.socket(.UNIX, .STREAM)
	if fd < 0 do return -1, false
	if posix.connect(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK {
		e := posix.errno()
		posix.close(fd)
		return -1, e == .ECONNREFUSED
	}
	return fd, false
}

ext_write_all :: proc(fd: Ext_Fd, data: []u8) -> bool {
	off := 0
	for off < len(data) {
		n := posix.write(fd, raw_data(data[off:]), uint(len(data)) - uint(off))
		if n < 0 {
			if posix.errno() == .EINTR || posix.errno() == .EAGAIN do continue
			return false
		}
		off += int(n)
	}
	return true
}

ext_send_frame :: proc(fd: posix.FD, payload: string) -> bool {
	return ext_write_all(fd, ext_frame_encode(payload))
}

// The "id" a reply starts with (`{"id":12,...`); -1 when it has none.
ext_reply_id :: proc(payload: string) -> i64 {
	s := strings.trim_left_space(payload)
	if !strings.has_prefix(s, `{"id":`) do return -1
	s = s[len(`{"id":`):]
	end := 0
	for end < len(s) && s[end] >= '0' && s[end] <= '9' do end += 1
	v, ok := strconv.parse_i64(s[:end])
	if !ok do return -1
	return v
}

// The client's request with the host's id as the last key.
ext_with_id :: proc(payload: string, id: i64, allocator := context.temp_allocator) -> (string, bool) {
	s := strings.trim_space(payload)
	if len(s) < 2 || s[0] != '{' || s[len(s) - 1] != '}' do return "", false
	body := strings.trim_space(s[1:len(s) - 1])
	if len(body) == 0 do return fmt.aprintf(`{{"id":%d}}`, id, allocator = allocator), true
	return fmt.aprintf(`{{%s,"id":%d}}`, body, id, allocator = allocator), true
}

// ── Where the sockets live ───────────────────────────────────────────────────

ext_bridge_dir :: proc(allocator := context.temp_allocator) -> string {
	if p := os.get_env("DIRI_CUA_BRIDGE_DIR", context.temp_allocator); len(p) > 0 do return strings.clone(p, allocator)
	when ODIN_OS == .Darwin {
		home := os.get_env("HOME", context.temp_allocator)
		return fmt.aprintf("%s/Library/Application Support/Diri Odin/browser", home, allocator = allocator)
	} else {
		if xdg := os.get_env("XDG_RUNTIME_DIR", context.temp_allocator); len(xdg) > 0 {
			return fmt.aprintf("%s/diri-odin/browser", strings.trim_right(xdg, "/"), allocator = allocator)
		}
		home := os.get_env("HOME", context.temp_allocator)
		if len(home) == 0 do return strings.clone("/tmp/diri-cua-browser", allocator)
		return fmt.aprintf("%s/.local/share/diri-odin/browser", home, allocator = allocator)
	}
}

ext_ensure_dir :: proc(dir: string) -> bool {
	if !os.exists(dir) {
		if os.make_directory_all(dir, {.Read_User, .Write_User, .Execute_User}) != nil && !os.exists(dir) do return false
	}
	_ = posix.chmod(strings.clone_to_cstring(dir, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	return true
}

ext_sockaddr :: proc(path: string) -> (addr: posix.sockaddr_un, ok: bool) {
	if len(path) + 1 > len(addr.sun_path) do return addr, false
	addr.sun_family = .UNIX
	for i in 0 ..< len(path) do addr.sun_path[i] = auto_cast path[i]
	when ODIN_OS == .Darwin {
		addr.sun_len = u8(size_of(addr))
	}
	return addr, true
}

// "Helium" from /Applications/Helium.app/Contents/MacOS/Helium or "Google Chrome" from
// /opt/google/chrome/chrome; "" when unknown.
ext_app_name_from_path :: proc(path: string) -> string {
	if i := strings.index(path, ".app/"); i >= 0 {
		head := path[:i]
		if s := strings.last_index_byte(head, '/'); s >= 0 do head = head[s + 1:]
		return head
	}
	if len(path) == 0 do return ""
	low := strings.to_lower(path, context.temp_allocator)
	base := low
	if s := strings.last_index_byte(base, '/'); s >= 0 do base = base[s + 1:]
	switch {
	case strings.contains(low, "brave"):                              return "Brave"
	case strings.contains(low, "microsoft-edge") || base == "msedge": return "Microsoft Edge"
	case strings.contains(low, "vivaldi"):                            return "Vivaldi"
	case strings.contains(low, "helium"):                             return "Helium"
	case strings.contains(low, "chromium"):                           return "Chromium"
	case strings.contains(low, "google-chrome") || strings.contains(low, "/google/chrome/") || base == "chrome":
		return "Google Chrome"
	}
	return ""
}

// File-name-safe lower-case tag: "Google Chrome" -> "google-chrome".
ext_tag :: proc(name: string, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	for r in name {
		switch {
		case r >= 'a' && r <= 'z', r >= '0' && r <= '9': strings.write_rune(&sb, r)
		case r >= 'A' && r <= 'Z': strings.write_rune(&sb, r + 32)
		case r == ' ' || r == '-' || r == '_' || r == '.': strings.write_byte(&sb, '-')
		}
	}
	s := strings.to_string(sb)
	return len(s) > 0 ? s : "browser"
}

when ODIN_OS == .Darwin {
	foreign import libproc "system:System.framework"
	@(default_calling_convention = "c")
	foreign libproc {
		proc_pidpath :: proc(pid: i32, buffer: rawptr, buffersize: u32) -> i32 ---
	}

	ext_parent_app :: proc() -> string {
		buf: [4096]u8
		n := proc_pidpath(i32(posix.getppid()), &buf[0], u32(len(buf)))
		if n <= 0 do return ""
		return strings.clone(ext_app_name_from_path(string(buf[:n]))) // kept for the host's life; temp is freed every loop
	}
} else {
	ext_parent_app :: proc() -> string {
		link_path := fmt.tprintf("/proc/%d/exe", i32(posix.getppid()))
		buf: [4096]u8
		n := posix.readlink(strings.clone_to_cstring(link_path, context.temp_allocator), raw_data(buf[:]), len(buf))
		if n <= 0 do return ""
		return strings.clone(ext_app_name_from_path(string(buf[:n])))
	}
}

// ── Host ─────────────────────────────────────────────────────────────────────

Host_Client :: struct {
	fd:  posix.FD,
	rx:  [dynamic]u8,
	gone: bool,
}

@(private = "file")
Host_Pending :: struct {
	id: i64,
	fd: posix.FD,
}

Ext_Host :: struct {
	in_fd:        posix.FD, // from the extension (stdin)
	out_fd:       posix.FD, // to the extension (stdout)
	listen_fd:    posix.FD,
	sock_path:    string,
	app:          string, // the browser app that started us
	hello:        string, // the extension's hello, verbatim
	profile:      string, // resolved human profile name (e.g. "Research", "Work", "You")
	profile_dir:  string, // resolved profile folder (e.g. "Profile 1", "Default")
	exe_path:     string, // executable path recorded at launch (for stale-binary detection)
	exe_ino:      u64,
	exe_mtime:    i64,
	should_exit:  bool, // set by reload_host so browser respawns fresh diri-cua binary
	next_id:      i64,
	clients:      [dynamic]Host_Client,
	pending:      [dynamic]Host_Pending,
	in_rx:        [dynamic]u8,
}

ext_host_record_binary :: proc(h: ^Ext_Host, path := "") {
	p := path
	if len(p) == 0 {
		if ep, err := os.get_executable_path(context.temp_allocator); err == nil do p = ep
	}
	if len(p) == 0 do return
	delete(h.exe_path)
	h.exe_path = strings.clone(p)
	st: posix.stat_t
	if posix.stat(strings.clone_to_cstring(p, context.temp_allocator), &st) == .OK {
		h.exe_ino = u64(st.st_ino)
		h.exe_mtime = i64(st.st_mtim.tv_sec)
	}
}

ext_host_is_stale :: proc(h: ^Ext_Host) -> bool {
	if len(h.exe_path) == 0 do return false
	if strings.contains(h.exe_path, ".replaced.app") do return true
	st: posix.stat_t
	if posix.stat(strings.clone_to_cstring(h.exe_path, context.temp_allocator), &st) != .OK do return true
	if h.exe_ino != 0 && u64(st.st_ino) != h.exe_ino do return true
	if h.exe_mtime != 0 && i64(st.st_mtim.tv_sec) != h.exe_mtime do return true
	return false
}

ext_host_listen :: proc(h: ^Ext_Host, dir: string) -> bool {
	if !ext_ensure_dir(dir) do return false
	h.sock_path = fmt.aprintf("%s/%s-%d.sock", dir, ext_tag(len(h.app) > 0 ? h.app : "browser"), posix.getpid())
	addr, ok := ext_sockaddr(h.sock_path)
	if !ok do return false
	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return false
	cpath := strings.clone_to_cstring(h.sock_path, context.temp_allocator)
	_ = posix.unlink(cpath)
	old := posix.umask({.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH})
	rc := posix.bind(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr)))
	posix.umask(old)
	if rc != .OK || posix.listen(fd, 16) != .OK {
		posix.close(fd)
		return false
	}
	_ = posix.chmod(cpath, {.IRUSR, .IWUSR})
	h.listen_fd = fd
	return true
}

ext_host_close :: proc(h: ^Ext_Host) {
	for &c in h.clients {
		posix.close(c.fd)
		delete(c.rx)
	}
	delete(h.clients)
	delete(h.pending)
	delete(h.in_rx)
	if h.listen_fd > 0 do posix.close(h.listen_fd)
	if len(h.sock_path) > 0 do _ = posix.unlink(strings.clone_to_cstring(h.sock_path, context.temp_allocator))
	delete(h.sock_path)
	delete(h.hello)
	delete(h.profile)
	delete(h.profile_dir)
	delete(h.exe_path)
	h^ = {}
}

// ── Profile discovery (Chromium/Helium Local State + per-profile storage token) ─

ext_browser_user_data_dir :: proc(app: string, allocator := context.temp_allocator) -> string {
	if len(app) == 0 do return ""
	low := strings.to_lower(app, context.temp_allocator)
	for b in EXT_BROWSERS {
		if strings.equal_fold(b.name, app) || strings.equal_fold(strings.trim_suffix(b.app, ".app"), app) ||
		   strings.contains(low, strings.to_lower(b.name, context.temp_allocator)) {
			when ODIN_OS == .Darwin {
				return fmt.aprintf("%s/Library/Application Support/%s", ext_setup_home(), b.support, allocator = allocator)
			} else {
				return fmt.aprintf("%s/%s", ext_linux_config_home(), b.support, allocator = allocator)
			}
		}
	}
	return ""
}

@(private = "file")
ext_dir_contains_token :: proc(dir, token: string) -> bool {
	if len(dir) == 0 || len(token) == 0 do return false
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return false
	for fi in entries {
		if fi.type == .Directory do continue
		// LevelDB stores chrome.storage.local values in *.log (WAL) and *.ldb/*.sst files.
		if !strings.has_suffix(fi.name, ".log") && !strings.has_suffix(fi.name, ".ldb") && !strings.has_suffix(fi.name, ".sst") {
			continue
		}
		if bytes, rerr := os.read_entire_file(fi.fullpath, context.temp_allocator); rerr == nil {
			if strings.contains(string(bytes), token) do return true
		}
	}
	return false
}

// Resolves which browser profile folder + display name owns this native host connection.
// Matches `profile_token` from hello against `<UserDataDir>/<ProfileDir>/Local Extension Settings/<EXT_ID>/`,
// reading human names from `<UserDataDir>/Local State` (`profile.info_cache`).
ext_host_resolve_profile :: proc(h: ^Ext_Host) {
	if len(h.hello) == 0 do return
	val, perr := json.parse(transmute([]u8)h.hello, allocator = context.temp_allocator)
	if perr != .None do return
	ho, is_o := val.(json.Object)
	if !is_o do return

	explicit_name := ext_obj_str(ho, "profile")
	if len(explicit_name) == 0 do explicit_name = ext_obj_str(ho, "profile_label")
	explicit_dir := ext_obj_str(ho, "profile_dir")
	token := ext_obj_str(ho, "profile_token")

	if len(explicit_dir) > 0 {
		delete(h.profile_dir)
		h.profile_dir = strings.clone(explicit_dir)
	}
	if len(explicit_name) > 0 {
		delete(h.profile)
		h.profile = strings.clone(explicit_name)
	}
	if len(h.profile) > 0 && len(h.profile_dir) > 0 do return

	user_dir := ext_browser_user_data_dir(h.app, context.temp_allocator)
	if len(user_dir) == 0 do return

	// Parse Local State -> profile.info_cache
	Prof_Info :: struct {
		dir:  string,
		name: string,
	}
	profs := make([dynamic]Prof_Info, 0, 8, context.temp_allocator)
	if ls_bytes, lerr := os.read_entire_file(fmt.tprintf("%s/Local State", user_dir), context.temp_allocator); lerr == nil {
		if lsv, lperr := json.parse(ls_bytes, allocator = context.temp_allocator); lperr == .None {
			if lso, ok_ls := lsv.(json.Object); ok_ls {
				if pv, has_p := lso["profile"]; has_p {
					if po, ok_p := pv.(json.Object); ok_p {
						if icv, has_ic := po["info_cache"]; has_ic {
							if ico, ok_ic := icv.(json.Object); ok_ic {
								for dir_k, info_v in ico {
									pname := dir_k
									if io, ok_i := info_v.(json.Object); ok_i {
										if n := ext_obj_str(io, "name"); len(n) > 0 {
											pname = n
										} else if n2 := ext_obj_str(io, "gaia_name"); len(n2) > 0 {
											pname = n2
										} else if n3 := ext_obj_str(io, "user_name"); len(n3) > 0 {
											pname = n3
										}
									}
									append(&profs, Prof_Info{dir = dir_k, name = pname})
								}
							}
						}
					}
				}
			}
		}
	}

	// 1. Exact token match in <ProfileDir>/Local Extension Settings/<EXT_ID>/.
	if len(token) > 0 {
		for p in profs {
			settings_dir := fmt.tprintf("%s/%s/Local Extension Settings/%s", user_dir, p.dir, EXT_ID)
			if ext_dir_contains_token(settings_dir, token) {
				if len(h.profile_dir) == 0 do h.profile_dir = strings.clone(p.dir)
				if len(h.profile) == 0 do h.profile = strings.clone(p.name)
				return
			}
		}
		// Fallback scan: in case Local State wasn't present, check Default / Profile * directly.
		if entries, eerr := os.read_all_directory_by_path(user_dir, context.temp_allocator); eerr == nil {
			for fi in entries {
				if fi.type != .Directory do continue
				settings_dir := fmt.tprintf("%s/Local Extension Settings/%s", fi.fullpath, EXT_ID)
				if ext_dir_contains_token(settings_dir, token) {
					if len(h.profile_dir) == 0 do h.profile_dir = strings.clone(fi.name)
					if len(h.profile) == 0 do h.profile = strings.clone(fi.name)
					return
				}
			}
		}
	}

	// 2. If only one profile has Local Extension Settings/<EXT_ID>, or only one profile exists in Local State.
	ext_match_idx := -1
	ext_match_cnt := 0
	for p, i in profs {
		if os.exists(fmt.tprintf("%s/%s/Local Extension Settings/%s", user_dir, p.dir, EXT_ID)) {
			ext_match_idx = i
			ext_match_cnt += 1
		}
	}
	if ext_match_cnt == 1 {
		if len(h.profile_dir) == 0 do h.profile_dir = strings.clone(profs[ext_match_idx].dir)
		if len(h.profile) == 0 do h.profile = strings.clone(profs[ext_match_idx].name)
		return
	}
	if len(profs) == 1 {
		if len(h.profile_dir) == 0 do h.profile_dir = strings.clone(profs[0].dir)
		if len(h.profile) == 0 do h.profile = strings.clone(profs[0].name)
	}
}

// Status as the host knows it, for `{"op":"status"}`.
ext_host_status_json :: proc(h: ^Ext_Host, allocator := context.temp_allocator) -> string {
	if len(h.hello) > 0 && (len(h.profile) == 0 || len(h.profile_dir) == 0) {
		ext_host_resolve_profile(h)
	}
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, `{"ok":`)
	strings.write_string(&sb, len(h.hello) > 0 ? "true" : "false")
	strings.write_string(&sb, `,"connected":`)
	strings.write_string(&sb, len(h.hello) > 0 ? "true" : "false")
	strings.write_string(&sb, `,"browser":`)
	write_json_string(&sb, h.app)
	version := ""
	if v, err := json.parse(transmute([]u8)h.hello, allocator = context.temp_allocator); err == .None {
		if o, ok := v.(json.Object); ok {
			if s, sok := o["version"].(json.String); sok do version = s
		}
	}
	strings.write_string(&sb, `,"version":`)
	write_json_string(&sb, version)
	strings.write_string(&sb, `,"profile":`)
	write_json_string(&sb, h.profile)
	strings.write_string(&sb, `,"profile_dir":`)
	write_json_string(&sb, h.profile_dir)
	strings.write_string(&sb, `,"host_version":"` + DIRI_CUA_VERSION + `"`)
	strings.write_string(&sb, `,"expected_ext_version":"` + EXT_EXPECTED_VERSION + `"`)
	strings.write_string(&sb, `,"host_stale":`)
	strings.write_string(&sb, ext_host_is_stale(h) ? "true" : "false")
	if len(h.hello) == 0 do strings.write_string(&sb, `,"error":"the extension has not said hello yet"`)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// A frame from the extension: its hello, or a reply for a client.
ext_host_from_ext :: proc(h: ^Ext_Host, payload: string) {
	if strings.has_prefix(payload, `{"ev":"hello"`) {
		delete(h.hello)
		h.hello = strings.clone(payload)
		delete(h.profile)
		delete(h.profile_dir)
		h.profile = ""
		h.profile_dir = ""
		ext_host_resolve_profile(h)
		return
	}
	id := ext_reply_id(payload)
	for p, i in h.pending {
		if p.id != id do continue
		unordered_remove(&h.pending, i)
		for &c in h.clients {
			if c.fd == p.fd && !c.gone {
				if !ext_send_frame(c.fd, payload) do c.gone = true
			}
		}
		return
	}
}

// A frame from a client: answered here (status) or passed to the extension.
ext_host_from_client :: proc(h: ^Ext_Host, c: ^Host_Client, payload: string) -> bool {
	op := ""
	if v, err := json.parse(transmute([]u8)payload, allocator = context.temp_allocator); err == .None {
		if o, ok := v.(json.Object); ok {
			if s, sok := o["op"].(json.String); sok do op = s
		}
	}
	if op == "status" {
		return ext_send_frame(c.fd, ext_host_status_json(h))
	}
	if op == "reload_host" {
		_ = ext_send_frame(c.fd, `{"ok":true,"reloading":true}`)
		h.should_exit = true
		return true
	}
	if len(payload) > EXT_MAX_TO_EXT {
		return ext_send_frame(c.fd, `{"ok":false,"code":"too_big","error":"request too large"}`)
	}
	h.next_id += 1
	fwd, ok := ext_with_id(payload, h.next_id)
	if !ok do return ext_send_frame(c.fd, `{"ok":false,"code":"bad_request","error":"not a JSON object"}`)
	append(&h.pending, Host_Pending{id = h.next_id, fd = c.fd})
	return ext_send_frame(h.out_fd, fwd)
}

// Runs until the extension closes stdin. Returns the exit code.
ext_host_run :: proc(h: ^Ext_Host) -> int {
	posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN)
	tmp: [16384]u8
	pfds := make([dynamic]posix.pollfd, 0, 8, context.allocator)
	defer delete(pfds)
	for {
		clear(&pfds)
		append(&pfds, posix.pollfd{fd = h.in_fd, events = {.IN}})
		append(&pfds, posix.pollfd{fd = h.listen_fd, events = {.IN}})
		for c in h.clients do append(&pfds, posix.pollfd{fd = c.fd, events = {.IN}})
		if posix.poll(raw_data(pfds), posix.nfds_t(len(pfds)), -1) < 0 {
			if posix.errno() == .EINTR do continue
			return 1
		}
		// The extension
		if pfds[0].revents != {} {
			n := posix.read(h.in_fd, &tmp[0], len(tmp))
			if n <= 0 do return 0 // browser closed the port
			append(&h.in_rx, ..tmp[:n])
			for {
				payload, ok, bad := ext_frame_take(&h.in_rx)
				if bad do return 1
				if !ok do break
				ext_host_from_ext(h, payload)
			}
		}
		// New clients
		if .IN in pfds[1].revents {
			cfd := posix.accept(h.listen_fd, nil, nil)
			if cfd >= 0 do append(&h.clients, Host_Client{fd = cfd})
		}
		// Client requests
		for i in 2 ..< len(pfds) {
			if pfds[i].revents == {} do continue
			ci := i - 2
			if ci >= len(h.clients) do break
			c := &h.clients[ci]
			n := posix.read(c.fd, &tmp[0], len(tmp))
			if n <= 0 {
				c.gone = true
				continue
			}
			append(&c.rx, ..tmp[:n])
			for {
				payload, ok, bad := ext_frame_take(&c.rx)
				if bad {
					c.gone = true
					break
				}
				if !ok do break
				if !ext_host_from_client(h, c, payload) do return 1 // stdout to the browser broke
				if h.should_exit do return 0
			}
		}
		// Drop closed clients and their pending replies
		i := 0
		for i < len(h.clients) {
			if !h.clients[i].gone {
				i += 1
				continue
			}
			fd := h.clients[i].fd
			j := 0
			for j < len(h.pending) {
				if h.pending[j].fd == fd do unordered_remove(&h.pending, j)
				else do j += 1
			}
			posix.close(fd)
			delete(h.clients[i].rx)
			ordered_remove(&h.clients, i)
		}
		free_all(context.temp_allocator)
	}
}

// `diri-cua chrome-extension://<id>/`: started by the browser.
ext_host_main :: proc(origin: string) -> int {
	if !ext_is_allowed_origin(origin) {
		fmt.eprintln("diri-cua: refusing native messaging from", origin)
		return 1
	}
	h := Ext_Host{in_fd = 0, out_fd = 1, app = ext_parent_app()}
	ext_host_record_binary(&h)
	if !ext_host_listen(&h, ext_bridge_dir()) {
		fmt.eprintln("diri-cua: could not open the bridge socket")
		return 1
	}
	defer ext_host_close(&h)
	return ext_host_run(&h)
}
