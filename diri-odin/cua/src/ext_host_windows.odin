#+build windows
package cua

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// WINDOWS BROWSER EXTENSION NATIVE HOST (Loopback TCP Bridge + Binary Stdio)
//
// Chrome / Edge / Brave on Windows start `diri-cua.exe chrome-extension://<id>/`
// via HKCU\Software\...\NativeMessagingHosts\dev.diri.odin and speak standard
// 4-byte little-endian length-prefixed JSON on stdin/stdout (set to _O_BINARY).
//
// The host listens on `127.0.0.1:0` (ephemeral loopback TCP) and publishes its
// port in `%LOCALAPPDATA%\Diri Odin\browser\<tag>-<pid>.port`. `diri-cua mcp`
// discovers all live `.port` files and talks the exact same 4-byte framed JSON
// protocol as macOS/Linux, keeping `chrome-ext/` 100% unchanged!
// ═════════════════════════════════════════════════════════════════════════════

EXT_HOST_NAME        :: "dev.diri.odin"
EXT_ID               :: "fndhaeiakdmekljjlcpiphapgffeieha"
EXT_ORIGIN           :: "chrome-extension://" + EXT_ID + "/"
EXT_EXPECTED_VERSION :: "1.4.0"
EXT_MAX_FRAME        :: 64 * 1024 * 1024
EXT_MAX_TO_EXT       :: 1024 * 1024

foreign import crt_ext "system:libucrt.lib"
@(default_calling_convention = "c")
foreign crt_ext {
	_setmode :: proc(fd: c.int, mode: c.int) -> c.int ---
}

O_BINARY :: c.int(0x8000)

Ext_Fd :: struct {
	sock:  net.TCP_Socket,
	valid: bool,
}

ext_fd_valid :: proc(fd: Ext_Fd) -> bool {
	return fd.valid
}

ext_fd_close :: proc(fd: Ext_Fd) {
	if fd.valid do net.close(fd.sock)
}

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

ext_write_all :: proc(fd: Ext_Fd, data: []u8) -> bool {
	if !fd.valid do return false
	off := 0
	for off < len(data) {
		n, err := net.send_tcp(fd.sock, data[off:])
		if err != nil || n <= 0 do return false
		off += n
	}
	return true
}

ext_send_frame :: proc(fd: Ext_Fd, payload: string) -> bool {
	return ext_write_all(fd, ext_frame_encode(payload))
}

ext_fd_read_timeout :: proc(fd: Ext_Fd, buf: []u8, timeout_ms: int) -> (n: int, closed: bool) {
	if !fd.valid do return 0, true
	_ = net.set_option(fd.sock, .Receive_Timeout, time.Duration(max(timeout_ms, 10)) * time.Millisecond)
	r, err := net.recv_tcp(fd.sock, buf)
	if err != nil {
		if err == .Timeout || err == .Would_Block do return 0, false
		return 0, true
	}
	if r <= 0 do return 0, true
	return r, false
}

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

ext_with_id :: proc(payload: string, id: i64, allocator := context.temp_allocator) -> (string, bool) {
	s := strings.trim_space(payload)
	if len(s) < 2 || s[0] != '{' || s[len(s) - 1] != '}' do return "", false
	body := strings.trim_space(s[1:len(s) - 1])
	if len(body) == 0 do return fmt.aprintf(`{{"id":%d}}`, id, allocator = allocator), true
	return fmt.aprintf(`{{%s,"id":%d}}`, body, id, allocator = allocator), true
}

ext_bridge_dir :: proc(allocator := context.temp_allocator) -> string {
	if p := os.get_env("DIRI_CUA_BRIDGE_DIR", context.temp_allocator); len(p) > 0 do return strings.clone(p, allocator)
	return fmt.aprintf("%s/Diri Odin/browser", cua_local_appdata_dir(), allocator = allocator)
}

ext_ensure_dir :: proc(dir: string) -> bool {
	if !os.exists(dir) {
		if os.make_directory_all(dir) != nil && !os.exists(dir) do return false
	}
	return true
}

ext_app_name_from_path :: proc(path: string) -> string {
	if i := strings.index(path, ".app/"); i >= 0 {
		head := path[:i]
		if s := strings.last_index_byte(head, '/'); s >= 0 do head = head[s + 1:]
		return head
	}
	low := strings.to_lower(path, context.temp_allocator)
	switch {
	case strings.contains(low, "brave"):    return "Brave"
	case strings.contains(low, "msedge") || strings.contains(low, "microsoft\\edge"): return "Microsoft Edge"
	case strings.contains(low, "vivaldi"):  return "Vivaldi"
	case strings.contains(low, "helium"):   return "Helium"
	case strings.contains(low, "chromium"): return "Chromium"
	case strings.contains(low, "chrome"):   return "Google Chrome"
	}
	return ""
}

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

ext_parent_app :: proc() -> string {
	return strings.clone("Google Chrome")
}

ext_socket_candidates :: proc(dir: string, allocator := context.temp_allocator) -> []string {
	Cand :: struct {
		path:  string,
		mtime: i64,
	}
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return nil
	cands := make([dynamic]Cand, 0, len(entries), context.temp_allocator)
	for fi in entries {
		if !strings.has_suffix(fi.name, ".port") do continue
		append(&cands, Cand{path = fi.fullpath, mtime = time.time_to_unix_nano(fi.modification_time)})
	}
	slice.sort_by(cands[:], proc(a, b: Cand) -> bool { return a.mtime > b.mtime })
	out := make([]string, len(cands), allocator)
	for c, i in cands do out[i] = strings.clone(c.path, allocator)
	return out
}

ext_dial :: proc(path: string) -> (fd: Ext_Fd, refused: bool) {
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	if rerr != nil || len(data) == 0 do return {}, true
	port_s := strings.trim_space(string(data))
	if nl := strings.index_byte(port_s, '\n'); nl >= 0 do port_s = strings.trim_space(port_s[:nl])
	port, ok := strconv.parse_int(port_s)
	if !ok || port <= 0 || port > 65535 do return {}, true
	sock, derr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = port})
	if derr != nil do return {}, true
	return Ext_Fd{sock = sock, valid = true}, false
}

// ── Host ─────────────────────────────────────────────────────────────────────

Host_Client :: struct {
	fd:   Ext_Fd,
	rx:   [dynamic]u8,
	gone: bool,
}

@(private = "file")
Host_Pending :: struct {
	id:   i64,
	sock: net.TCP_Socket,
}

Ext_Host :: struct {
	mu:          sync.Mutex,
	in_file:     ^os.File,
	out_file:    ^os.File,
	listen_sock: net.TCP_Socket,
	listen_ok:   bool,
	listen_port: int,
	sock_path:   string,
	app:         string,
	hello:       string,
	profile:     string,
	profile_dir: string,
	exe_path:    string,
	exe_mtime:   i64,
	should_exit: bool,
	next_id:     i64,
	clients:     [dynamic]Host_Client,
	pending:     [dynamic]Host_Pending,
}

ext_host_record_binary :: proc(h: ^Ext_Host, path := "") {
	p := path
	if len(p) == 0 {
		if ep, err := os.get_executable_path(context.temp_allocator); err == nil do p = ep
	}
	if len(p) == 0 do return
	delete(h.exe_path)
	h.exe_path = strings.clone(p)
	if fi, err := os.stat(p, context.temp_allocator); err == nil {
		h.exe_mtime = time.time_to_unix_nano(fi.modification_time)
	}
}

ext_host_is_stale :: proc(h: ^Ext_Host) -> bool {
	if len(h.exe_path) == 0 do return false
	if strings.contains(h.exe_path, ".replaced.app") do return true
	fi, err := os.stat(h.exe_path, context.temp_allocator)
	if err != nil do return true
	if h.exe_mtime != 0 && time.time_to_unix_nano(fi.modification_time) != h.exe_mtime do return true
	return false
}

ext_host_listen :: proc(h: ^Ext_Host, dir: string) -> bool {
	if !ext_ensure_dir(dir) do return false
	sock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if lerr != nil do return false
	ep, eerr := net.bound_endpoint(sock)
	if eerr != nil || ep.port <= 0 {
		net.close(sock)
		return false
	}
	h.listen_sock = sock
	h.listen_ok = true
	h.listen_port = ep.port
	h.sock_path = fmt.aprintf("%s/%s-%d.port", dir, ext_tag(len(h.app) > 0 ? h.app : "browser"), os.get_pid())
	_ = os.write_entire_file(h.sock_path, transmute([]u8)fmt.tprintf("%d\n", ep.port))
	return true
}

ext_host_close :: proc(h: ^Ext_Host) {
	for &c in h.clients {
		ext_fd_close(c.fd)
		delete(c.rx)
	}
	delete(h.clients)
	delete(h.pending)
	if h.listen_ok do net.close(h.listen_sock)
	if len(h.sock_path) > 0 do _ = os.remove(h.sock_path)
	delete(h.sock_path)
	delete(h.hello)
	delete(h.profile)
	delete(h.profile_dir)
	delete(h.exe_path)
	h^ = {}
}

ext_browser_user_data_dir :: proc(app: string, allocator := context.temp_allocator) -> string {
	if len(app) == 0 do return ""
	low := strings.to_lower(app, context.temp_allocator)
	for b in EXT_BROWSERS {
		if strings.equal_fold(b.name, app) || strings.contains(low, strings.to_lower(b.name, context.temp_allocator)) {
			return fmt.aprintf("%s/%s", ext_win_local_appdata(), b.support, allocator = allocator)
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
		if !strings.has_suffix(fi.name, ".log") && !strings.has_suffix(fi.name, ".ldb") && !strings.has_suffix(fi.name, ".sst") {
			continue
		}
		if bytes, rerr := os.read_entire_file(fi.fullpath, context.temp_allocator); rerr == nil {
			if strings.contains(string(bytes), token) do return true
		}
	}
	return false
}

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
										if n := ext_obj_str(io, "name"); len(n) > 0 do pname = n
										else if n2 := ext_obj_str(io, "gaia_name"); len(n2) > 0 do pname = n2
										else if n3 := ext_obj_str(io, "user_name"); len(n3) > 0 do pname = n3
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

	if len(token) > 0 {
		for p in profs {
			settings_dir := fmt.tprintf("%s/%s/Local Extension Settings/%s", user_dir, p.dir, EXT_ID)
			if ext_dir_contains_token(settings_dir, token) {
				if len(h.profile_dir) == 0 do h.profile_dir = strings.clone(p.dir)
				if len(h.profile) == 0 do h.profile = strings.clone(p.name)
				return
			}
		}
	}
	if len(profs) == 1 {
		if len(h.profile_dir) == 0 do h.profile_dir = strings.clone(profs[0].dir)
		if len(h.profile) == 0 do h.profile = strings.clone(profs[0].name)
	}
}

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

@(private = "file")
ext_write_file_frame :: proc(f: ^os.File, payload: string) -> bool {
	if f == nil do return false
	frame := ext_frame_encode(payload, context.temp_allocator)
	off := 0
	for off < len(frame) {
		n, err := os.write(f, frame[off:])
		if err != nil || n <= 0 do return false
		off += n
	}
	return true
}

ext_host_from_ext :: proc(h: ^Ext_Host, payload: string) {
	sync.mutex_lock(&h.mu)
	defer sync.mutex_unlock(&h.mu)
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
			if c.fd.valid && c.fd.sock == p.sock && !c.gone {
				if !ext_send_frame(c.fd, payload) do c.gone = true
			}
		}
		return
	}
}

ext_host_from_client :: proc(h: ^Ext_Host, c: ^Host_Client, payload: string) -> bool {
	sync.mutex_lock(&h.mu)
	defer sync.mutex_unlock(&h.mu)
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
	append(&h.pending, Host_Pending{id = h.next_id, sock = c.fd.sock})
	return ext_write_file_frame(h.out_file, fwd)
}

@(private = "file")
ext_host_client_worker :: proc(h: ^Ext_Host, csock: net.TCP_Socket) {
	c := Host_Client{fd = Ext_Fd{sock = csock, valid = true}, rx = make([dynamic]u8)}
	sync.mutex_lock(&h.mu)
	append(&h.clients, Host_Client{fd = c.fd})
	sync.mutex_unlock(&h.mu)

	tmp: [16384]u8
	for !h.should_exit {
		n, closed := ext_fd_read_timeout(c.fd, tmp[:], 250)
		if closed do break
		if n == 0 do continue
		append(&c.rx, ..tmp[:n])
		for {
			payload, ok, bad := ext_frame_take(&c.rx)
			if bad do break
			if !ok do break
			if !ext_host_from_client(h, &c, payload) {
				h.should_exit = true
				break
			}
			free_all(context.temp_allocator)
		}
	}

	sync.mutex_lock(&h.mu)
	for i := 0; i < len(h.clients); i += 1 {
		if h.clients[i].fd.sock == csock {
			ordered_remove(&h.clients, i)
			break
		}
	}
	j := 0
	for j < len(h.pending) {
		if h.pending[j].sock == csock do unordered_remove(&h.pending, j)
		else do j += 1
	}
	sync.mutex_unlock(&h.mu)
	net.close(csock)
	delete(c.rx)
}

ext_host_run :: proc(h: ^Ext_Host) -> int {
	// Spawn TCP accept thread while main thread blocks on Chrome's Native Messaging stdin.
	accept_th := thread.create_and_start_with_poly_data(h, proc(host: ^Ext_Host) {
		for !host.should_exit {
			csock, _, aerr := net.accept_tcp(host.listen_sock)
			if aerr != nil {
				if host.should_exit do break
				time.sleep(10 * time.Millisecond)
				continue
			}
			t := thread.create_and_start_with_poly_data2(host, csock, ext_host_client_worker)
			if t != nil do t.init_context = context
		}
	})

	rx := make([dynamic]u8)
	defer delete(rx)
	tmp: [16384]u8
	exit_code := 0
	for !h.should_exit {
		n, rerr := os.read(h.in_file, tmp[:])
		if rerr != nil || n <= 0 do break
		append(&rx, ..tmp[:n])
		for {
			payload, ok, bad := ext_frame_take(&rx)
			if bad {
				exit_code = 1
				h.should_exit = true
				break
			}
			if !ok do break
			ext_host_from_ext(h, payload)
		}
		free_all(context.temp_allocator)
	}
	h.should_exit = true
	if h.listen_ok {
		net.close(h.listen_sock)
		h.listen_ok = false
	}
	if accept_th != nil {
		thread.join(accept_th)
		thread.destroy(accept_th)
	}
	return exit_code
}

ext_host_main :: proc(origin: string) -> int {
	if !ext_is_allowed_origin(origin) {
		fmt.eprintln("diri-cua: refusing native messaging from", origin)
		return 1
	}
	_ = _setmode(0, O_BINARY)
	_ = _setmode(1, O_BINARY)
	h := Ext_Host{in_file = os.stdin, out_file = os.stdout, app = ext_parent_app()}
	ext_host_record_binary(&h)
	if !ext_host_listen(&h, ext_bridge_dir()) {
		fmt.eprintln("diri-cua: could not open the bridge port")
		return 1
	}
	defer ext_host_close(&h)
	return ext_host_run(&h)
}
