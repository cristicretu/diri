package diri

import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "../sysport/posix"

// Who may talk to the phone gateway. Two ways, as in Diri 1.0 and from the same files in the same
// folder, so a phone paired there stays paired:
//
//   token    phone-access.token, sent as X-Diri-Token (or Bearer, ?token=, a cookie)
//   tailnet  the caller's address is looked up with Tailscale: same owner as this Mac, untagged,
//            and the device is in phone-devices.json or presents a live pairing code
//
// The tailnet mode never falls back to the token. The token is never logged and only leaves this
// file inside the pairing link.
//
// With a custom address (phone_net.odin) every caller arrives from this Mac's own loopback, so
// Tailscale can't say who it is: that mode always asks for the token.

PHONE_PAIR_SECS :: 600
PHONE_PEER_TTL_MS :: 30_000
PHONE_DEVICES_MAX :: 256

Phone_Device :: struct {
	id:        string, // Tailscale StableID
	name:      string,
	os:        string,
	login:     string,
	paired_at: i64,
}

g_phone_dir_override: string // tests: the folder instead of 1.0's

phone_auth_dir :: proc() -> string {
	if len(g_phone_dir_override) > 0 do return g_phone_dir_override
	when ODIN_TEST do return "/nonexistent/diri-phone-test" // a test that forgot to set its folder reads nothing
	return d1m_dir()
}

@(private = "file")
pfile :: proc(name: string) -> string {
	return fmt.tprintf("%s/%s", phone_auth_dir(), name)
}

@(private = "file")
pread :: proc(name: string, limit: i64 = 1 << 20) -> (string, bool) {
	path := pfile(name)
	st, serr := os.stat(path, context.temp_allocator)
	if serr != nil || st.size > limit do return "", false
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	return string(data), err == nil
}

@(private = "file")
pwrite :: proc(name: string, data: string) -> bool {
	if !os.exists(phone_auth_dir()) do _ = diri_posix_mkdir_0700(strings.clone_to_cstring(phone_auth_dir(), context.temp_allocator))
	return diri_atomic_write_file(strings.clone_to_cstring(pfile(name), context.temp_allocator), raw_data(data), i32(len(data))) == 0
}

@(private = "file")
random_hex :: proc(n: int) -> (string, bool) {
	b := make([]u8, n, context.temp_allocator)
	crypto.rand_bytes(b) // the system's random source; Windows has no /dev/urandom
	return remote_hex(b, context.temp_allocator), true
}

// ── Token ────────────────────────────────────────────────────────────────────

phone_token_valid :: proc(t: string) -> bool {
	if len(t) == 0 || len(t) > 256 do return false
	for i in 0 ..< len(t) do if t[i] <= ' ' || t[i] > '~' do return false
	return true
}

phone_token_load :: proc() -> (string, bool) {
	s, ok := pread("phone-access.token", 4096)
	if !ok do return "", false
	t := strings.trim_space(s)
	return t, phone_token_valid(t)
}

phone_token_ensure :: proc() -> bool {
	if _, ok := phone_token_load(); ok do return true
	return phone_token_rotate()
}

// A new token: every phone using the old one is out.
phone_token_rotate :: proc() -> bool {
	t, ok := random_hex(32)
	return ok && pwrite("phone-access.token", fmt.tprintf("%s\n", t))
}

// Time depends only on the lengths.
phone_secret_equal :: proc(a, b: string) -> bool {
	d := u32(len(a)) ~ u32(len(b))
	for i in 0 ..< len(a) do d |= u32(a[i]) ~ u32(len(b) > 0 ? b[i % len(b)] : 0xff)
	return d == 0 && len(a) > 0
}

@(private = "file")
cookie_value :: proc(h, name: string) -> string {
	rest := h
	for part in strings.split_iterator(&rest, ";") {
		p := strings.trim_space(part)
		if eq := strings.index_byte(p, '='); eq > 0 && p[:eq] == name do return p[eq + 1:]
	}
	return ""
}

phone_presented_token :: proc(r: ^Phone_Request) -> string {
	if h := phone_header(r, "authorization"); len(h) > 7 && strings.equal_fold(h[:7], "bearer ") do return strings.trim_space(h[7:])
	if h := phone_header(r, "x-diri-token"); len(h) > 0 do return h
	if q, ok := phone_query(r, "token"); ok && len(q) > 0 do return q
	return cookie_value(phone_header(r, "cookie"), "diri_web_token")
}

// A page on another site must not be able to write through the phone's cookie.
phone_origin_ok :: proc(r: ^Phone_Request) -> bool {
	if r.method == .Get || r.method == .Head do return true
	o := phone_header(r, "origin")
	if len(o) == 0 do return true
	i := strings.index(o, "://")
	return i > 0 && strings.equal_fold(o[i + 3:], phone_header(r, "host"))
}

// ── Paired devices ───────────────────────────────────────────────────────────

phone_devices_load :: proc(allocator := context.temp_allocator) -> []Phone_Device {
	out := make([dynamic]Phone_Device, allocator)
	s, ok := pread("phone-devices.json")
	if !ok do return out[:]
	v, err := json.parse(transmute([]u8)s, allocator = context.temp_allocator)
	if err != .None do return out[:]
	root, _ := v.(json.Object)
	arr, _ := root["devices"].(json.Array)
	for e in arr {
		o := e.(json.Object) or_continue
		id := json_obj_str(o, "id", "")
		if len(id) == 0 || len(out) >= PHONE_DEVICES_MAX do continue
		append(&out, Phone_Device{
			id = strings.clone(id, allocator), name = strings.clone(json_obj_str(o, "name", ""), allocator),
			os = strings.clone(json_obj_str(o, "os", ""), allocator), login = strings.clone(json_obj_str(o, "login", ""), allocator),
			paired_at = json_obj_i64(o, "pairedAt", 0),
		})
	}
	return out[:]
}

// 1.0's layout (serde_json pretty), so either app can read what the other wrote.
phone_devices_save :: proc(devs: []Phone_Device) -> bool {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "{\n  \"version\": 1,\n  \"devices\": [")
	for d, i in devs {
		strings.write_string(&sb, i > 0 ? ",\n    {\n      \"id\": " : "\n    {\n      \"id\": ")
		phone_json_str(&sb, d.id)
		strings.write_string(&sb, ",\n      \"name\": ")
		phone_json_str(&sb, d.name)
		strings.write_string(&sb, ",\n      \"os\": ")
		phone_json_str(&sb, d.os)
		strings.write_string(&sb, ",\n      \"login\": ")
		phone_json_str(&sb, d.login)
		fmt.sbprintf(&sb, ",\n      \"pairedAt\": %d\n    }}", d.paired_at)
	}
	strings.write_string(&sb, len(devs) > 0 ? "\n  ]\n}" : "]\n}")
	return pwrite("phone-devices.json", strings.to_string(sb))
}

phone_device_paired :: proc(id: string) -> bool {
	for d in phone_devices_load() do if d.id == id do return true
	return false
}

g_phone_files_mu: sync.Mutex // one writer of the device and pairing files at a time

phone_device_remove :: proc(id: string) -> bool {
	sync.mutex_guard(&g_phone_files_mu)
	devs := phone_devices_load()
	keep := make([dynamic]Phone_Device, context.temp_allocator)
	for d in devs do if d.id != id do append(&keep, d)
	return len(keep) < len(devs) && phone_devices_save(keep[:])
}

// A code good for one phone for ten minutes.
phone_pairing_start :: proc() -> (code: string, ok: bool) {
	sync.mutex_guard(&g_phone_files_mu)
	code, ok = random_hex(16)
	if !ok do return
	ok = pwrite("phone-devices.json.pairing", fmt.tprintf("%s %d\n", code, diri_now_unix() + PHONE_PAIR_SECS))
	return
}

// The code that still has a few minutes left, or a new one: an open Settings page keeps showing the same.
phone_pairing_current :: proc() -> (code: string, ok: bool) {
	if s, has := pread("phone-devices.json.pairing", 4096); has {
		s = strings.trim_space(s)
		if sp := strings.index_byte(s, ' '); sp > 0 {
			if exp, e_ok := phone_parse_uint(s[sp + 1:], max(int)); e_ok && i64(exp) > diri_now_unix() + 120 do return s[:sp], true
		}
	}
	return phone_pairing_start()
}

phone_pairing_redeem :: proc(code: string, dev: Phone_Device) -> bool {
	if len(code) == 0 do return false
	sync.mutex_guard(&g_phone_files_mu)
	s, ok := pread("phone-devices.json.pairing", 4096)
	if !ok do return false
	s = strings.trim_space(s)
	sp := strings.index_byte(s, ' ')
	if sp <= 0 do return false
	path := strings.clone_to_cstring(pfile("phone-devices.json.pairing"), context.temp_allocator)
	exp, e_ok := phone_parse_uint(s[sp + 1:], max(int))
	if !e_ok || i64(exp) < diri_now_unix() {
		diri_unlink_file(path)
		return false
	}
	if !phone_secret_equal(s[:sp], code) do return false
	keep := make([dynamic]Phone_Device, context.temp_allocator)
	for d in phone_devices_load() do if d.id != dev.id do append(&keep, d)
	append(&keep, dev)
	if !phone_devices_save(keep[:]) do return false
	diri_unlink_file(path)
	sync.atomic_store(&g_phone.paired, true)
	phone_wake_fd(g_phone.main_w) // phone_state_tick tells an open Settings page
	return true
}

// ── Tailscale ────────────────────────────────────────────────────────────────

g_phone_tailscale_sock: string // tests: a fake LocalAPI socket; nothing else is tried then

// One GET to Tailscale's LocalAPI. status 0 = Tailscale did not answer.
phone_localapi :: proc(path: string, cancel: ^bool = nil) -> (status: int, body: string) {
	when ODIN_TEST do if len(g_phone_tailscale_sock) == 0 do return 0, ""
	socks := [3]string{"/var/run/tailscale/tailscaled.sock", "/run/tailscale/tailscaled.sock", "/var/run/tailscaled.socket"}
	fd: i32 = -1
	auth := ""
	if len(g_phone_tailscale_sock) > 0 {
		fd = diri_uds_connect(strings.clone_to_cstring(g_phone_tailscale_sock, context.temp_allocator))
	} else {
		for s in socks {
			if !os.exists(s) do continue
			fd = diri_uds_connect(strings.clone_to_cstring(s, context.temp_allocator))
			if fd >= 0 do break
		}
		if fd < 0 { // the Mac app's LocalAPI: a loopback port, with a proof only this Mac's admin can read
			if port, perr := os.read_link("/Library/Tailscale/ipnport", context.temp_allocator); perr == nil {
				if pn, pok := phone_parse_uint(strings.trim_space(port), 65535); pok {
					if pw, werr := os.read_entire_file_from_path(fmt.tprintf("/Library/Tailscale/sameuserproof-%d", pn), context.temp_allocator); werr == nil {
						auth = fmt.tprintf("Authorization: Basic %s\r\n", phone_base64(transmute([]u8)fmt.tprintf(":%s", strings.trim_space(string(pw))), context.temp_allocator))
						fd = diri_phone_connect_local(i32(pn))
					}
				}
			}
		}
	}
	if fd < 0 do return 0, ""
	defer diri_fd_close(fd)
	diri_fd_set_blocking(fd, 0)
	req := fmt.tprintf("GET %s HTTP/1.0\r\nHost: local-tailscaled.sock\r\n%sConnection: close\r\n\r\n", path, auth)
	if diri_fd_write_all(fd, raw_data(req), i32(len(req))) != 0 do return 0, ""
	out := make([dynamic]u8, context.temp_allocator)
	if !phone_read_all(fd, &out, 1 << 20, 3000, cancel) do return 0, ""
	return phone_http_reply(string(out[:]))
}

// Reads to end of file, a byte limit or a deadline. False when the deadline passed or it was cancelled.
phone_read_all :: proc(fd: i32, out: ^[dynamic]u8, limit: int, timeout_ms: i64, cancel: ^bool = nil) -> bool {
	deadline := dterm_now_ms() + timeout_ms
	buf: [8192]u8
	for {
		n := diri_fd_read_nonblock(fd, &buf[0], len(buf))
		if n > 0 {
			append(out, ..buf[:n])
			if len(out) >= limit do return true
			continue
		}
		if n < 0 do return true
		left := deadline - dterm_now_ms()
		if left <= 0 || (cancel != nil && sync.atomic_load(cancel)) do return false
		pfd := posix.pollfd{fd = posix.FD(fd), events = {.IN}}
		_ = posix.poll(&pfd, 1, i32(min(left, 250)))
	}
}

// Status and body of a whole HTTP reply, chunked or not.
phone_http_reply :: proc(s: string) -> (status: int, body: string) {
	he := strings.index(s, "\r\n\r\n")
	if he < 0 || !strings.has_prefix(s, "HTTP/1.") || len(s) < 12 do return 0, ""
	st, ok := phone_parse_uint(s[9:12], 999)
	if !ok do return 0, ""
	body = s[he + 4:]
	head := strings.to_lower(s[:he], context.temp_allocator)
	if !strings.contains(head, "transfer-encoding: chunked") do return st, body
	out := strings.builder_make(context.temp_allocator)
	for {
		nl := strings.index(body, "\r\n")
		if nl <= 0 do break
		n := 0
		for i in 0 ..< nl {
			c := body[i]
			switch c {
			case '0' ..= '9': n = n * 16 + int(c - '0')
			case 'a' ..= 'f': n = n * 16 + int(c - 'a') + 10
			case 'A' ..= 'F': n = n * 16 + int(c - 'A') + 10
			case: return 0, ""
			}
			if n > 1 << 20 do return 0, ""
		}
		body = body[nl + 2:]
		if n == 0 || len(body) < n do break
		strings.write_string(&out, body[:n])
		body = len(body) >= n + 2 ? body[n + 2:] : ""
	}
	return st, strings.to_string(out)
}

Phone_Tailscale :: struct {
	answered: bool,
	running:  bool,
	state:    string, // BackendState
	user_id:  string,
	tagged:   bool,
	ips:      [8]u32,
	ip_count: int,
}

phone_parse_ipv4 :: proc(s: string) -> (ip: u32, ok: bool) {
	rest := s
	n := 0
	for part in strings.split_iterator(&rest, ".") {
		v := phone_parse_uint(part, 255) or_return
		ip = ip << 8 | u32(v)
		n += 1
	}
	return ip, n == 4
}

// UserIDs are 64-bit numbers; compared as text so nothing is rounded.
@(private = "file")
json_id :: proc(o: json.Object, key: string) -> string {
	#partial switch v in o[key] {
	case json.String:  return string(v)
	case json.Integer: return fmt.tprintf("%d", i64(v))
	case json.Float:   return fmt.tprintf("%d", i64(v))
	}
	return ""
}

@(private = "file")
has_tags :: proc(o: json.Object) -> bool {
	t, ok := o["Tags"].(json.Array)
	return ok && len(t) > 0
}

phone_parse_status :: proc(body: string) -> (st: Phone_Tailscale) {
	v, err := json.parse(transmute([]u8)body, parse_integers = true, allocator = context.temp_allocator)
	if err != .None do return
	root, ok := v.(json.Object)
	if !ok do return
	st.state = json_obj_str(root, "BackendState", "")
	st.answered = len(st.state) > 0
	st.running = st.state == "Running"
	self, _ := root["Self"].(json.Object)
	st.user_id = json_id(self, "UserID")
	st.tagged = has_tags(self)
	ips, _ := root["TailscaleIPs"].(json.Array)
	if len(ips) == 0 do ips, _ = self["TailscaleIPs"].(json.Array)
	for e in ips {
		str := e.(json.String) or_continue
		if ip, iok := phone_parse_ipv4(string(str)); iok && phone_ip_tailnet(ip) && st.ip_count < len(st.ips) {
			st.ips[st.ip_count] = ip
			st.ip_count += 1
		}
	}
	return
}

phone_ip_tailnet :: proc(ip: u32) -> bool {
	return ip & 0xFFC00000 == 0x64400000
}

phone_ip_string :: proc(ip: u32, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%d.%d.%d.%d", ip >> 24, (ip >> 16) & 255, (ip >> 8) & 255, ip & 255, allocator = allocator)
}

// What Tailscale says about this Mac: its LocalAPI first, then its command line tool.
phone_tailscale_status :: proc(cancel: ^bool = nil) -> Phone_Tailscale {
	if code, body := phone_localapi("/localapi/v0/status?peers=false", cancel); code == 200 {
		if st := phone_parse_status(body); st.answered do return st
	}
	if out, ok := phone_tailscale_cli({"status", "--json", "--peers=false"}, cancel); ok do return phone_parse_status(out)
	return {}
}

@(private = "file")
phone_tailscale_cli :: proc(args: []string, cancel: ^bool) -> (string, bool) {
	when ODIN_TEST do return "", false
	if len(g_phone_tailscale_sock) > 0 do return "", false
	bins := [4]string{"/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale", "/usr/bin/tailscale"}
	for b in bins {
		if !os.exists(b) do continue
		argv := make([dynamic]string, context.temp_allocator)
		append(&argv, "/usr/bin/env", "TAILSCALE_BE_CLI=1", b)
		append(&argv, ..args)
		out, code, ok := phone_run(argv[:], "", 1 << 20, 5000, cancel)
		return out, ok && code == 0
	}
	return "", false
}

Phone_Refusal :: enum u8 {
	None,
	Unavailable,
	Not_Peer,
	Tagged,
	Owner_Unknown,
	Not_Owner,
	Foreign_Origin,
	Not_Paired,
}

phone_refusal :: proc(r: Phone_Refusal) -> (status: int, code, msg: string) {
	switch r {
	case .None:
	case .Unavailable:    return 503, "tailnet_identity_unavailable", "Tailscale is not answering on this Mac."
	case .Not_Peer:       return 403, "not_a_tailnet_peer", "This device is not on the Mac's tailnet."
	case .Tagged:         return 403, "tagged_node_refused", "Tagged devices have no owner and can't connect."
	case .Owner_Unknown:  return 403, "tailnet_owner_unknown", "Tailscale didn't say who owns this device."
	case .Not_Owner:      return 403, "not_the_owner", "This device belongs to another Tailscale user."
	case .Foreign_Origin: return 403, "foreign_origin", "The request came from another site."
	case .Not_Paired:     return 401, "device_not_paired", "Pair this device from Diri's settings on the Mac."
	}
	return 200, "", ""
}

// 1.0's rule for a looked-up peer: same owner, and neither end is a tagged (ownerless) machine.
phone_judge_peer :: proc(self: Phone_Tailscale, whois: string) -> (dev: Phone_Device, why: Phone_Refusal) {
	v, err := json.parse(transmute([]u8)whois, parse_integers = true, allocator = context.temp_allocator)
	root, ok := v.(json.Object)
	if err != .None || !ok do return {}, .Unavailable
	node, _ := root["Node"].(json.Object)
	prof, _ := root["UserProfile"].(json.Object)
	if self.tagged || has_tags(node) do return {}, .Tagged
	owner := json_id(prof, "ID")
	if len(owner) == 0 || owner == "0" || len(self.user_id) == 0 || self.user_id == "0" do return {}, .Owner_Unknown
	if owner != self.user_id do return {}, .Not_Owner
	dev.id = json_obj_str(node, "StableID", "")
	if len(dev.id) == 0 do return {}, .Not_Peer
	dev.name = json_obj_str(node, "ComputedName", "")
	if len(dev.name) == 0 {
		dev.name = json_obj_str(node, "Name", "")
		if i := strings.index_byte(dev.name, '.'); i > 0 do dev.name = dev.name[:i]
	}
	hi, _ := node["Hostinfo"].(json.Object)
	dev.os = json_obj_str(hi, "OS", "")
	dev.login = json_obj_str(prof, "LoginName", "")
	return dev, .None
}

// Only names this gateway answers to, and never a page on another site (DNS rebinding).
phone_first_party :: proc(r: ^Phone_Request) -> bool {
	if strings.equal_fold(phone_header(r, "sec-fetch-site"), "cross-site") do return false
	h := phone_header(r, "host")
	if i := strings.last_index_byte(h, ':'); i >= 0 do h = h[:i]
	if len(h) == 0 do return false
	if _, ok := phone_parse_ipv4(h); ok do return true
	return strings.index_byte(h, '.') < 0 || strings.has_suffix(strings.to_lower(strings.trim_right(h, "."), context.temp_allocator), ".ts.net")
}

Phone_Peer_Cache :: struct {
	ip:  u32,
	at:  i64, // dterm_now_ms
	why: Phone_Refusal,
	dev: Phone_Device, // heap
}

@(private = "file")
g_peers: [dynamic]Phone_Peer_Cache
@(private = "file")
g_peers_mu: sync.Mutex

phone_peers_forget :: proc() {
	sync.mutex_guard(&g_peers_mu)
	for &p in g_peers do peer_free(&p)
	delete(g_peers)
	g_peers = nil
}

@(private = "file")
peer_free :: proc(p: ^Phone_Peer_Cache) {
	ha := context.allocator
	delete(p.dev.id, ha)
	delete(p.dev.name, ha)
	delete(p.dev.os, ha)
	delete(p.dev.login, ha)
}

// Who is calling from this address, cached for 30 s. An outage is not cached.
phone_identify :: proc(ip: u32, cancel: ^bool) -> (dev: Phone_Device, why: Phone_Refusal) {
	now := dterm_now_ms()
	{
		sync.mutex_guard(&g_peers_mu)
		for p in g_peers do if p.ip == ip && now - p.at < PHONE_PEER_TTL_MS {
			d := p.dev
			return {
				strings.clone(d.id, context.temp_allocator), strings.clone(d.name, context.temp_allocator),
				strings.clone(d.os, context.temp_allocator), strings.clone(d.login, context.temp_allocator), 0,
			}, p.why
		}
	}
	code, body := phone_localapi(fmt.tprintf("/localapi/v0/whois?addr=%s", phone_ip_string(ip)), cancel)
	if code == 0 { // the App Store Tailscale only answers its own command line tool
		out, ok := phone_tailscale_cli({"whois", "--json", phone_ip_string(ip)}, cancel)
		if ok do code, body = 200, out
	}
	switch code {
	case 200:
		self := phone_tailscale_status(cancel)
		if !self.answered || !self.running do return {}, .Unavailable
		dev, why = phone_judge_peer(self, body)
		if why == .Unavailable do return
	case 404: why = .Not_Peer
	case: return {}, .Unavailable
	}
	sync.mutex_guard(&g_peers_mu)
	for i := len(g_peers) - 1; i >= 0; i -= 1 {
		if g_peers[i].ip == ip || now - g_peers[i].at >= PHONE_PEER_TTL_MS || len(g_peers) >= PHONE_DEVICES_MAX {
			peer_free(&g_peers[i])
			unordered_remove(&g_peers, i)
		}
	}
	append(&g_peers, Phone_Peer_Cache{ip = ip, at = now, why = why, dev = {
		strings.clone(dev.id), strings.clone(dev.name), strings.clone(dev.os), strings.clone(dev.login), 0,
	}})
	return
}

Phone_Admission :: struct {
	ok:        bool,
	status:    int,
	code, msg: string,
	device:    string, // tailnet mode: the device let in (temp)
}

phone_admit :: proc(r: ^Phone_Request, ip: u32, tailnet: bool, cancel: ^bool) -> (a: Phone_Admission) {
	if !tailnet {
		tok, ok := phone_token_load()
		got := phone_presented_token(r)
		if !ok || !phone_secret_equal(got, tok) || !phone_origin_ok(r) do return {status = 401, msg = "unauthorized"}
		return {ok = true}
	}
	why := Phone_Refusal.None
	dev: Phone_Device
	if !phone_first_party(r) || !phone_origin_ok(r) {
		why = .Foreign_Origin
	} else {
		dev, why = phone_identify(ip, cancel)
		if why == .None && !phone_device_paired(dev.id) {
			dev.paired_at = diri_now_unix()
			if !phone_pairing_redeem(phone_presented_token(r), dev) do why = .Not_Paired
		}
	}
	if why != .None {
		a.status, a.code, a.msg = phone_refusal(why)
		return
	}
	return {ok = true, device = dev.id}
}
