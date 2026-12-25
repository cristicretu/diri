package diri

// When links are told to look (remote_look.odin), on every system. What a link does then is tested with
// a stand-in ssh in remote_storm_tests.odin.

import "../sysport/posix"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
look_pair :: proc(out: ^[2]i32) -> bool {
	sv: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, .IP, &sv) != .OK do return false
	for fd, i in sv {
		remote_fd_flags(fd, true)
		out[i] = i32(fd)
	}
	return true
}

@(test)
test_look_waits_for_a_person_at_night :: proc(t: ^testing.T) {
	l: Remote_Look
	testing.expect(t, !remote_look_due(&l, 1000, true), "nothing happened")
	l.woke, l.woke_at = true, 5000
	testing.expect(t, remote_look_due(&l, 5000, true), "at once with a person there")
	testing.expect(t, !remote_look_due(&l, 5250, true), "said once")

	l.woke, l.woke_at = true, 10_000
	l.net = true
	testing.expect(t, !remote_look_due(&l, 40_000, false), "a moment in the night")
	testing.expect(t, remote_look_due(&l, 41_000, true), "somebody opened the lid")
	testing.expect(t, !l.net, "the network with it")

	l.woke, l.woke_at = true, 50_000
	testing.expect(t, remote_look_due(&l, 50_000 + LOOK_ALONE_MS, false), "awake for good, with no screen")
}

@(test)
test_look_only_for_a_new_address :: proc(t: ^testing.T) {
	l: Remote_Look
	remote_look_addrs(&l, {1, 2})
	testing.expect(t, l.net)
	testing.expect(t, remote_look_due(&l, 1000, true))
	remote_look_addrs(&l, {2, 1})
	testing.expect(t, !l.net, "the same ones")
	remote_look_addrs(&l, {2})
	testing.expect(t, !l.net, "one went")
	remote_look_addrs(&l, {2, 1})
	testing.expect(t, l.net, "and came back")
	testing.expect(t, !remote_look_due(&l, 1000 + LOOK_NET_GAP_MS - 1, true), "too soon after the last")
	testing.expect(t, remote_look_due(&l, 1000 + LOOK_NET_GAP_MS, true), "kept until then")
}

@(test)
test_look_probe_time :: proc(t: ^testing.T) {
	s :: proc(sec: i64) -> time.Tick {return {_nsec = 1 + sec * 1_000_000_000}}
	testing.expect_value(t, remote_probe_left(s(100), {}, s(100), 6000), 6 * time.Second)
	testing.expect_value(t, remote_probe_left(s(100), s(100), s(106), 6000), 0)
	// The network came back ten seconds after the wake: the lost ping goes out again within ten more.
	testing.expect_value(t, remote_probe_left(s(110), s(100), s(112), 6000), 8 * time.Second)
}

@(test)
test_look_network_descriptor :: proc(t: ^testing.T) {
	d: Daemon
	remote_look_start(&d)
	defer remote_look_stop(&d)
	testing.expect(t, d.look.net_fd >= 0, "there is one on this system")
	b: [64]u8
	_ = diri_fd_read_nonblock(d.look.net_fd, &b[0], len(b)) // returns
	remote_look_net(&d)
	a, c: [LOOK_ADDRS]u64
	n := diri_net_addrs(&a[0], LOOK_ADDRS)
	testing.expect_value(t, diri_net_addrs(&c[0], LOOK_ADDRS), n)
	testing.expect(t, a == c, "the same address gives the same number")
	testing.expect(t, diri_person_awake() == 0 || diri_person_awake() == 1)
}

// From the clocks to the links: the daemon's own, and the app's by way of its socket.
@(test)
test_look_after_a_night_reaches_every_link :: proc(t: ^testing.T) {
	d: Daemon
	d.look.net_fd = -1
	app, other: [2]i32
	testing.expect(t, look_pair(&app) && look_pair(&other))
	defer for fd in ([]i32{app[0], app[1], other[0], other[1]}) do diri_fd_close(fd)
	append(&d.clients, Daemon_Client_Conn{fd = app[0], is_app = true}, Daemon_Client_Conn{fd = other[0]})
	defer delete(d.clients)

	daemon_sleep_tick(&d, 1_000_000, 1000)
	remote_look_tick(&d, 1000)
	daemon_sleep_tick(&d, 1_000_000 + 8 * 3600, 1250)
	testing.expect(t, d.look.woke)
	remote_look_tick(&d, 1250 + LOOK_ALONE_MS) // whoever is or isn't at this computer
	testing.expect(t, !d.look.woke)
	b: [256]u8
	n := diri_fd_read_nonblock(app[1], &b[0], len(b))
	testing.expect(t, n > 0)
	line := strings.trim_space(string(b[:max(n, 0)]))
	testing.expect_value(t, line, `{"ev":"links_look"}`)
	testing.expect(t, diri_fd_read_nonblock(other[1], &b[0], len(b)) <= 0, "a command-line client has no links")

	cn: Remote_Conn
	p: [2]i32
	testing.expect(t, look_pair(&p))
	defer {diri_fd_close(p[0]); diri_fd_close(p[1])}
	cn.wake_r, cn.wake_w = type_of(cn.wake_r)(p[0]), type_of(cn.wake_w)(p[1])
	saved := g_remote.conns
	g_remote.conns = {}
	defer {delete(g_remote.conns); g_remote.conns = saved}
	append(&g_remote.conns, &cn)
	c: Daemon_Client
	testing.expect(t, !daemon_client_apply_line(&c, line), "nothing on screen changed")
	testing.expect(t, cn.look)
}
