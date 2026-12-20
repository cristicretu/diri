package diri

// Host facts for Settings › Hosts. The page asks each connected host's helper for them when it
// opens and every REMOTE_STATS_EVERY_S while it stays open (Stats_Req); nothing is asked while
// the page is closed. The reply's round trip is the latency shown. "Last seen" is the time of the
// last frame from the host, kept in hosts.json so it survives a restart.

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import rp "../rproto"

REMOTE_STATS_EVERY_S :: 10.0

Remote_Stats :: struct {
	have:   bool,
	h:      rp.Host_Stats, // h.agents owned (heap) in the conn, temp in copies
	rtt_ms: f64,
}

remote_on_stats :: proc(cn: ^Remote_Conn, payload: []u8) {
	h, ok := rp.read_stats(payload)
	if !ok do return
	rtt := time.duration_milliseconds(time.tick_since(cn.stats_sent))
	sync.mutex_lock(&cn.mu)
	delete(cn.stats.h.agents)
	cn.stats = Remote_Stats{have = true, h = h, rtt_ms = rtt}
	cn.stats.h.agents = strings.clone(h.agents)
	sync.mutex_unlock(&cn.mu)
	remote_request_render()
}

remote_conn_stats :: proc(cn: ^Remote_Conn) -> Remote_Stats {
	if cn == nil do return {}
	sync.mutex_lock(&cn.mu)
	defer sync.mutex_unlock(&cn.mu)
	s := cn.stats
	s.h.agents = strings.clone(cn.stats.h.agents, context.temp_allocator)
	return s
}

remote_stats_request_all :: proc() {
	for cn in g_remote.conns {
		if cn == nil || remote_conn_state(cn) != .Online do continue
		remote_conn_push(cn, Remote_Cmd{kind = .Stats})
		remote_conn_wake(cn)
	}
}

// Persists "last seen" when a host drops (and every 30 min while it stays up).
remote_stats_tick :: proc() {
	dirty := false
	for cn, hi in g_remote.conns {
		if cn == nil || hi >= len(g_remote.hosts) do continue
		ls := sync.atomic_load(&cn.last_seen)
		e := &g_remote.hosts[hi]
		if ls <= e.last_seen do continue
		if remote_conn_state(cn) != .Online || ls - e.last_seen >= 1800 {
			e.last_seen = ls
			dirty = true
		}
	}
	if dirty && !g_remote.no_persist do remote_save_hosts()
}

remote_host_last_seen :: proc(hi: int) -> i64 {
	ls := g_remote.hosts[hi].last_seen
	if cn := g_remote.conns[hi]; cn != nil do ls = max(ls, sync.atomic_load(&cn.last_seen))
	return ls
}

// ── Words ────────────────────────────────────────────────────────────────────

remote_fmt_bytes :: proc(b: u64) -> string {
	GB :: f64(1 << 30)
	MB :: f64(1 << 20)
	TB :: f64(1 << 40)
	v := f64(b)
	if v >= TB do return fmt.tprintf("%.1f TB", v / TB)
	if v >= 100 * GB do return fmt.tprintf("%.0f GB", v / GB)
	if v >= GB do return fmt.tprintf("%.1f GB", v / GB)
	return fmt.tprintf("%.0f MB", v / MB)
}

remote_fmt_span :: proc(loc: Locale, secs: i64) -> string {
	switch {
	case secs < 3600:      return fmt.tprintf(rtr(loc, .Dur_Min), max(1, secs / 60))
	case secs < 86400:     return fmt.tprintf(rtr(loc, .Dur_H), secs / 3600)
	case secs < 2 * 86400: return rtr(loc, .Dur_D1)
	}
	return fmt.tprintf(rtr(loc, .Dur_D), secs / 86400)
}

remote_fmt_ago :: proc(loc: Locale, secs: i64) -> string {
	if secs < 60 do return rtr(loc, .Just_Now)
	return fmt.tprintf(rtr(loc, .Ago), remote_fmt_span(loc, secs))
}

remote_fmt_system :: proc(os_name, arch: string) -> string {
	o := os_name == "darwin" ? "macOS" : (os_name == "linux" ? "Linux" : (os_name == "windows" ? "Windows" : os_name))
	a := arch == "amd64" ? "x86_64" : arch
	return strings.concatenate({o, " ", a}, context.temp_allocator)
}

// "claude 2.1.332\ncodex 0.154.0" -> "claude 2.1.332, codex 0.154.0"
remote_fmt_agents :: proc(agents: string) -> string {
	s, _ := strings.replace_all(strings.trim_space(agents), "\n", ", ", context.temp_allocator)
	return s
}
