package diri

// Waking a host (remote_wake.odin): the packet, hosts.json, and the sender against a listener on
// this computer. Nothing here reaches the network. The link's side is in remote_storm_tests.odin.

import "core:net"
import "core:strings"
import "core:testing"
import "core:time"

@(test)
test_wake_packet_bytes :: proc(t: ^testing.T) {
	mac, ok := wake_parse_mac("02:1b:2C:3d:4E:5f")
	testing.expect(t, ok)
	p := wake_packet(mac)
	testing.expect_value(t, len(p), 102)
	for i in 0 ..< 6 do testing.expect_value(t, p[i], u8(0xff))
	want := [6]u8{0x02, 0x1b, 0x2c, 0x3d, 0x4e, 0x5f}
	for rep in 0 ..< 16 {
		for b, i in want do testing.expect_value(t, p[6 + rep * 6 + i], b)
	}
}

@(test)
test_wake_mac_parse :: proc(t: ^testing.T) {
	for s in ([]string{"00:1b:2c:3d:4e:5f", "00-1B-2C-3D-4E-5F", "0:1b:2c:3d:4e:5f", "001b2c3d4e5f", "001b.2c3d.4e5f", "  00:1b:2c:3d:4e:5f "}) {
		mac, ok := wake_parse_mac(s)
		testing.expectf(t, ok, "%q", s)
		testing.expect_value(t, wake_mac_string(mac, context.temp_allocator), "00:1b:2c:3d:4e:5f")
	}
	for s in ([]string{"", "00:1b:2c:3d:4e", "00:1b:2c:3d:4e:5f:60", "00:1b:2c:3d:4e:5g", "001b2c3d4e5", "001b2c3d4e5f6", "00::2c:3d:4e:5f", "ff:ff:ff:ff:ff:ff", "00:00:00:00:00:00", "01:00:5e:00:00:01", "001:b:2c:3d:4e:5f", "(incomplete)"}) {
		_, ok := wake_parse_mac(s)
		testing.expectf(t, !ok, "%q", s)
	}
	testing.expect(t, wake_valid_addr("home.example.net") && wake_valid_addr("203.0.113.7") && wake_valid_addr("2001:db8::1"))
	testing.expect(t, !wake_valid_addr("") && !wake_valid_addr("-x") && !wake_valid_addr("a b") && !wake_valid_addr("a/b"))
}

@(test)
test_wake_hosts_json :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	// A file from before waking existed reads as before, and is written back without the new fields.
	old := `{"version":1,"hosts":[{"name":"forge","added":7,"last_seen":9,"dest":"me@forge:22","aliases":["me@forge"]}]}`
	h := remote_parse_hosts(transmute([]u8)string(old))
	testing.expect_value(t, len(h), 1)
	testing.expect_value(t, h[0].mac, "")
	testing.expect_value(t, h[0].wake_port, 0)
	testing.expect_value(t, strings.trim_space(remote_hosts_json(h[:])), old)

	both := []Remote_Host_Entry{{name = "pc", added = 1, mac = "00:1b:2c:3d:4e:5f", wake_addr = "home.example.net", wake_port = 40009}, {name = "nas", added = 2, mac = "00:1b:2c:3d:4e:60"}}
	js := remote_hosts_json(both)
	testing.expect(t, strings.has_prefix(js, `{"version":1,`)) // additive: older copies still read it
	back := remote_parse_hosts(transmute([]u8)js)
	testing.expect_value(t, len(back), 2)
	testing.expect_value(t, back[0].mac, "00:1b:2c:3d:4e:5f")
	testing.expect_value(t, back[0].wake_addr, "home.example.net")
	testing.expect_value(t, back[0].wake_port, 40009)
	testing.expect_value(t, back[1].mac, "00:1b:2c:3d:4e:60")
	testing.expect_value(t, back[1].wake_addr, "")

	// Junk in a hand-edited file drops the field, never the host.
	junk := `{"version":1,"hosts":[{"name":"pc","mac":"nope","wake_addr":"-oX y","wake_port":70000},{"name":"b","mac":5,"wake_port":"9"}]}`
	j := remote_parse_hosts(transmute([]u8)string(junk))
	testing.expect_value(t, len(j), 2)
	for e in j do testing.expect(t, len(e.mac) == 0 && len(e.wake_addr) == 0 && e.wake_port == 0)
}

@(test)
test_wake_merge_keeps_fields :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	a := Remote_Host_Entry{name = "pc"}
	b := Remote_Host_Entry{name = "me@pc", mac = "00:1b:2c:3d:4e:5f", wake_addr = "home.example.net", wake_port = 99}
	wake_merge(&a, &b)
	testing.expect(t, a.mac == b.mac && a.wake_addr == b.wake_addr && a.wake_port == 99)
	// What the kept entry already says wins.
	c := Remote_Host_Entry{name = "pc", mac = "00:1b:2c:3d:4e:60"}
	wake_merge(&c, &b)
	testing.expect(t, c.mac == "00:1b:2c:3d:4e:60" && c.wake_addr == "" && c.wake_port == 0)
}

@(test)
test_wake_sender_reaches_a_listener :: proc(t: ^testing.T) {
	sock, err := net.make_bound_udp_socket(net.IP4_Loopback, 0)
	if !testing.expect(t, err == nil) do return
	defer net.close(sock)
	_ = net.set_option(sock, .Receive_Timeout, 3 * time.Second)
	ep, eerr := net.bound_endpoint(sock)
	if !testing.expect(t, eerr == nil) do return
	mac, _ := wake_parse_mac("00:1b:2c:3d:4e:5f")
	p := wake_packet(mac)
	testing.expect_value(t, diri_udp_send("127.0.0.1", i32(ep.port), raw_data(p[:]), WAKE_PACKET_LEN), 0)
	buf: [256]u8
	n, _, rerr := net.recv_udp(sock, buf[:])
	testing.expect(t, rerr == nil)
	testing.expect_value(t, n, WAKE_PACKET_LEN)
	testing.expect(t, string(buf[:n]) == string(p[:]))

	testing.expect(t, diri_udp_send("127.0.0.1", 0, raw_data(p[:]), WAKE_PACKET_LEN) != 0)
	testing.expect(t, diri_udp_send("", 9, raw_data(p[:]), WAKE_PACKET_LEN) != 0)
}
