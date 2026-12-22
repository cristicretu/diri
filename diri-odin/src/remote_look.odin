package diri

// Links to other machines after the computer woke or joined a network. A link can't tell by itself: a
// retry it put off for five minutes goes on waiting through the wake (a wait counts time awake only),
// and a live one that died meanwhile takes up to twenty seconds to be called dead. So the daemon,
// which looks at the clocks on every turn anyway (sleep_watch.odin), says so to all of them, its own
// and the app's, and each checks at once (remote_conn_look, remote_conn.odin).
//
// Only a new address counts as a network: losing one helps nobody, and a program that starts and stops
// interfaces doesn't bring one. At rest this is one descriptor in the daemon's poll that stays quiet.
//
// A Mac left asleep wakes for a moment many times a night. Nobody is waiting then, and the attempts
// could wake a host that sleeps too, so links hear of it once a person is there.

import "core:slice"

LOOK_NET_GAP_MS :: i64(5_000)   // at most this often for the network; an interface can flap
LOOK_ALONE_MS   :: i64(60_000)  // up this long, it isn't one of those moments: a Mac with no screen has no person
LOOK_ADDRS      :: 64

Remote_Look :: struct {
	net_fd:  i32,
	addrs:   [LOOK_ADDRS]u64, // this computer's addresses, as last seen (diri_net_addrs)
	addrs_n: int,
	woke_at: i64,  // diri_awake_ms
	told_at: i64,
	woke:    bool, // not said yet
	net:     bool,
}

remote_look_start :: proc(d: ^Daemon) {
	d.look.net_fd = diri_net_watch()
	d.look.addrs_n = int(diri_net_addrs(&d.look.addrs[0], LOOK_ADDRS))
}

remote_look_stop :: proc(d: ^Daemon) {
	if ODIN_OS != .Windows && d.look.net_fd >= 0 do diri_fd_close(d.look.net_fd) // there, one for the process
	d.look.net_fd = -1
}

remote_look_woke :: proc(d: ^Daemon, awake: i64) {
	d.look.woke, d.look.woke_at = true, awake
}

// The descriptor is readable: something about the network changed.
remote_look_net :: proc(d: ^Daemon) {
	phone_drain_fd(d.look.net_fd)
	now: [LOOK_ADDRS]u64
	n := int(diri_net_addrs(&now[0], LOOK_ADDRS))
	remote_look_addrs(&d.look, now[:n])
}

remote_look_addrs :: proc(l: ^Remote_Look, now: []u64) {
	for a in now do if !slice.contains(l.addrs[:l.addrs_n], a) do l.net = true
	l.addrs_n = copy(l.addrs[:], now)
}

// Whether the links should look now.
remote_look_due :: proc(l: ^Remote_Look, awake: i64, person: bool) -> bool {
	if l.woke {
		if !person && awake - l.woke_at < LOOK_ALONE_MS do return false
	} else if !l.net || (l.told_at != 0 && awake - l.told_at < LOOK_NET_GAP_MS) {
		return false
	}
	l.woke, l.net, l.told_at = false, false, awake
	return true
}

// Each loop turn: two compares until there is something to say.
remote_look_tick :: proc(d: ^Daemon, awake: i64) {
	if !d.look.woke && !d.look.net do return
	if !remote_look_due(&d.look, awake, diri_person_awake() != 0) do return
	for &l in g_rchat do remote_conn_look(l.cn)
	phone_remotes_look()
	for &c in d.clients do if c.is_app && !c.out_dead do _ = daemon_send_line(c.fd, `{"ev":"links_look"}`)
}

// The app's side, main thread. An older app doesn't know the line and carries on as it did.
remote_look_app :: proc() {
	for cn in g_remote.conns do remote_conn_look(cn)
	for r in g_remote_retired do remote_conn_look(r.cn)
}
