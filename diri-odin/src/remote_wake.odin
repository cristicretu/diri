package diri

// Waking a host that is off. A network card left listening starts its machine when it receives
// the magic packet: six FF bytes, then its own address sixteen times. Only the user's Wake action
// sends one; opening a tab or a page never does.
//
// The packet always goes both ways it could arrive: broadcast on every network this computer is
// on, and to the host's own wake address, if it has one (the router at home, reached from outside).
// Either can be useless at the moment, and nothing here needs to know which.
//
// Then the link (remote_conn.odin) is wanted and keeps trying for REMOTE_WAKE_WINDOW_MS, sending
// the packet again now and then. Addresses are never logged.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"

WAKE_PORT :: 9
WAKE_PACKET_LEN :: 6 + 16 * 6

REMOTE_WAKE_WINDOW_MS :: 5 * 60_000 // a slow start: firmware, disk checks, updates
REMOTE_WAKE_RETRY_MS  :: 5_000
REMOTE_WAKE_RESEND_MS :: 20_000

Wake_Mac :: [6]u8

Wake_Target :: struct {
	mac:  Wake_Mac,
	addr: string, // owned; "" = this network only
	port: int,
}

foreign import wake_platform { PLATFORM_LIB }
@(default_calling_convention = "c")
foreign wake_platform { // daemon_posix.c, daemon_win32.c
	// Sends to the broadcast address of every network this computer is on. Returns how many.
	diri_udp_broadcast :: proc(data: [^]u8, n: i32, port: i32) -> i32 ---
	// Looks `host` up and sends to it (may wait for the lookup). 0 = sent, -1 = no such name, -2 = not sent.
	diri_udp_send :: proc(host: cstring, port: i32, data: [^]u8, n: i32) -> i32 ---
}

// "AA-BB-CC-DD-EE-FF", "aa:bb:cc:dd:ee:ff", "aabb.ccdd.eeff" or twelve digits. Short groups count
// ("0:1b:..."), as `arp` prints them. Broadcast, multicast and all-zero addresses are no machine's.
wake_parse_mac :: proc(s: string) -> (mac: Wake_Mac, ok: bool) {
	t := strings.trim_space(s)
	hex :: proc(c: u8) -> (u8, bool) {
		switch c {
		case '0' ..= '9': return c - '0', true
		case 'a' ..= 'f': return c - 'a' + 10, true
		case 'A' ..= 'F': return c - 'A' + 10, true
		}
		return 0, false
	}
	if strings.index_any(t, ":-") >= 0 {
		i := 0
		for group in strings.split_multi_iterate(&t, {":", "-"}) {
			if i >= 6 || len(group) < 1 || len(group) > 2 do return {}, false
			v: u8
			for c in transmute([]u8)group {
				d := hex(c) or_return
				v = v << 4 | d
			}
			mac[i] = v
			i += 1
		}
		if i != 6 do return {}, false
	} else {
		n := 0
		for c in transmute([]u8)t {
			if c == '.' && n % 4 == 0 && n > 0 && n < 12 do continue
			d := hex(c) or_return
			if n >= 12 do return {}, false
			mac[n / 2] = mac[n / 2] << 4 | d
			n += 1
		}
		if n != 12 do return {}, false
	}
	if mac == {} || mac[0] & 1 != 0 do return {}, false
	return mac, true
}

wake_mac_string :: proc(m: Wake_Mac, allocator := context.allocator) -> string {
	HEX := "0123456789abcdef"
	out := make([]u8, 17, allocator)
	for b, i in m {
		j := i * 3
		out[j] = HEX[b >> 4]
		out[j + 1] = HEX[b & 15]
		if i < 5 do out[j + 2] = ':'
	}
	return string(out)
}

wake_packet :: proc(mac: Wake_Mac) -> (p: [WAKE_PACKET_LEN]u8) {
	for i in 0 ..< 6 do p[i] = 0xff
	for i in 6 ..< WAKE_PACKET_LEN do p[i] = mac[i % 6]
	return
}

// A host name or an address, never anything a lookup could misread.
wake_valid_addr :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 253 || s[0] == '-' do return false
	for c in transmute([]u8)s {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '-', ':', '_':
		case: return false
		}
	}
	return true
}

// ── hosts.json (additive: "mac", "wake_addr", "wake_port") ───────────────────

wake_json_write :: proc(sb: ^strings.Builder, h: Remote_Host_Entry) {
	if len(h.mac) > 0 {
		strings.write_string(sb, `,"mac":`)
		json_write_str(sb, h.mac)
	}
	if len(h.wake_addr) > 0 {
		strings.write_string(sb, `,"wake_addr":`)
		json_write_str(sb, h.wake_addr)
	}
	if h.wake_port > 0 do fmt.sbprintf(sb, `,"wake_port":%d`, h.wake_port)
}

wake_json_read :: proc(o: json.Object, e: ^Remote_Host_Entry, allocator := context.allocator) {
	if mac, ok := wake_parse_mac(json_obj_str(o, "mac", "")); ok do e.mac = wake_mac_string(mac, allocator)
	if a := json_obj_str(o, "wake_addr", ""); wake_valid_addr(a) do e.wake_addr = strings.clone(a, allocator)
	if p := json_obj_i64(o, "wake_port", 0); p > 0 && p <= 65535 do e.wake_port = int(p)
}

// `from` is a duplicate about to be dropped: what it knows about waking the machine is kept.
wake_merge :: proc(into, from: ^Remote_Host_Entry) {
	if len(from.mac) == 0 && len(from.wake_addr) == 0 do return
	if len(into.mac) > 0 && len(from.mac) > 0 && into.mac != from.mac do return // another card: one or the other, whole
	if len(into.mac) == 0 do into.mac = strings.clone(from.mac)
	if len(into.wake_addr) == 0 && len(from.wake_addr) > 0 {
		into.wake_addr = strings.clone(from.wake_addr)
		into.wake_port = from.wake_port
	}
}

// Main thread: sets how host `hi` is woken. An empty mac turns it off. False = something typed is wrong.
remote_host_set_wake :: proc(hi: int, mac, addr: string, port: int) -> bool {
	if hi < 0 || hi >= len(g_remote.hosts) do return false
	m, ok := wake_parse_mac(mac)
	a := strings.trim_space(addr)
	if !ok && len(strings.trim_space(mac)) > 0 do return false
	if len(a) > 0 && !wake_valid_addr(a) do return false
	if port < 0 || port > 65535 do return false
	e := &g_remote.hosts[hi]
	delete(e.mac)
	delete(e.wake_addr)
	e.mac = ok ? wake_mac_string(m) : ""
	e.wake_addr = strings.clone(a)
	e.wake_port = port
	remote_save_hosts()
	return true
}

remote_host_can_wake :: proc(hi: int) -> bool {
	return hi >= 0 && hi < len(g_remote.hosts) && len(g_remote.hosts[hi].mac) > 0
}

// ── Sending (never on the main thread: looking a name up can take seconds) ───

wake_send :: proc(t: Wake_Target) -> (sent: int) {
	p := wake_packet(t.mac)
	if !g_remote_cfg.wake_no_broadcast do sent += int(diri_udp_broadcast(raw_data(p[:]), WAKE_PACKET_LEN, WAKE_PORT))
	if len(t.addr) > 0 {
		c := strings.clone_to_cstring(t.addr, context.temp_allocator)
		if diri_udp_send(c, i32(t.port > 0 ? t.port : WAKE_PORT), raw_data(p[:]), WAKE_PACKET_LEN) == 0 do sent += 1
	}
	return
}

@(private = "file")
wake_job_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	t := (^Wake_Target)(p)
	_ = wake_send(t^)
	free_all(context.temp_allocator)
}

@(private = "file")
wake_job_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	t := (^Wake_Target)(p)
	delete(t.addr)
	free(t)
}

// Main thread, the Wake button. False when the host has no address to wake, or is connected.
remote_host_wake :: proc(hi: int) -> bool {
	if !remote_host_can_wake(hi) || hi >= len(g_remote.conns) do return false
	h := g_remote.hosts[hi]
	cn := g_remote.conns[hi]
	mac, ok := wake_parse_mac(h.mac)
	if !ok || cn == nil || remote_conn_state(cn) == .Online do return false
	// At once and beside the link's thread, which can be inside an attempt that takes 10 s to fail.
	job := new(Wake_Target, runtime.heap_allocator())
	job^ = {mac, strings.clone(h.wake_addr, runtime.heap_allocator()), h.wake_port}
	diri_os_dispatch_async_bg(wake_job_work, wake_job_done, job)
	remote_conn_begin_wake(cn, {mac, h.wake_addr, h.wake_port})
	return true
}

// ── The link's side ──────────────────────────────────────────────────────────

// Any thread: `t` has just been sent; keep trying to connect, and to wake it, for the window.
remote_conn_begin_wake :: proc(cn: ^Remote_Conn, t: Wake_Target) {
	sync.mutex_lock(&cn.mu)
	delete(cn.wake_target.addr)
	cn.wake_target = {t.mac, strings.clone(t.addr), t.port}
	cn.wake_sent = time.tick_now()
	sync.mutex_unlock(&cn.mu)
	window := g_remote_cfg.wake_window_ms > 0 ? g_remote_cfg.wake_window_ms : REMOTE_WAKE_WINDOW_MS
	sync.atomic_store(&cn.wake_missed, false)
	sync.atomic_store(&cn.wake_until, time.tick_add(time.tick_now(), time.Duration(window) * time.Millisecond)._nsec)
	remote_conn_kick(cn)
	remote_request_render()
}

remote_conn_waking :: proc(cn: ^Remote_Conn) -> bool {
	return cn != nil && sync.atomic_load(&cn.wake_until) > time.tick_now()._nsec
}

// The last wake ran out and the host never answered.
remote_conn_wake_missed :: proc(cn: ^Remote_Conn) -> bool {
	return cn != nil && sync.atomic_load(&cn.wake_missed)
}

// Thread, once per attempt: whether the host is being woken. Sends the packet again when it is due
// and ends the wake when its time is up.
remote_wake_turn :: proc(cn: ^Remote_Conn) -> bool {
	until := sync.atomic_load(&cn.wake_until)
	if until == 0 do return false
	if until <= time.tick_now()._nsec {
		remote_wake_end(cn, true)
		return false
	}
	every := g_remote_cfg.wake_resend_ms > 0 ? g_remote_cfg.wake_resend_ms : REMOTE_WAKE_RESEND_MS
	sync.mutex_lock(&cn.mu)
	due := time.duration_milliseconds(time.tick_since(cn.wake_sent)) >= f64(every)
	t := cn.wake_target
	if due {
		t.addr = strings.clone(t.addr, context.temp_allocator)
		cn.wake_sent = time.tick_now()
	}
	sync.mutex_unlock(&cn.mu)
	if due {
		_ = wake_send(t)
		cn.stat_wake_sends += 1
	}
	return true
}

// Thread: the wake is over (connected, refused, or `missed`: out of time).
remote_wake_end :: proc(cn: ^Remote_Conn, missed: bool) {
	if sync.atomic_exchange(&cn.wake_until, 0) == 0 do return
	if missed && cn.fails < 3 do cn.fails = 3
	sync.atomic_store(&cn.wake_missed, missed)
	remote_request_render()
}

remote_wake_retry_ms :: proc() -> int {
	ms := g_remote_cfg.wake_retry_ms > 0 ? g_remote_cfg.wake_retry_ms : REMOTE_WAKE_RETRY_MS
	return ms - ms / 10 + remote_jitter_ms(ms / 5 + 1)
}

// Whether ssh's error says the machine is up and answered: waiting longer won't help then.
remote_err_answered :: proc(err: string) -> bool {
	for s in ([]string{"Permission denied", "Host key verification failed", "host key is known for", "REMOTE HOST IDENTIFICATION", "@@@@", "Too many authentication failures", "no matching"}) {
		if strings.contains(err, s) do return true
	}
	return false
}
