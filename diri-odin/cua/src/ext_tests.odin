package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

// Native host protocol, the host relay, the approval wait and browser setup. The extension
// itself runs in tests/ext_e2e.py against a scratch Chrome for Testing.

@(test)
test_ext_frame_roundtrip :: proc(t: ^testing.T) {
	buf := make([dynamic]u8, context.temp_allocator)
	append(&buf, ..ext_frame_encode(`{"a":1}`))
	append(&buf, ..ext_frame_encode(`{"b":"é"}`)[:5]) // partial second frame
	p, ok, bad := ext_frame_take(&buf)
	testing.expect(t, ok && !bad)
	testing.expect_value(t, p, `{"a":1}`)
	_, ok, bad = ext_frame_take(&buf)
	testing.expect(t, !ok && !bad) // waits for the rest
	huge := [4]u8{0xff, 0xff, 0xff, 0x7f}
	clear(&buf)
	append(&buf, ..huge[:])
	_, ok, bad = ext_frame_take(&buf)
	testing.expect(t, !ok && bad)
}

@(test)
test_ext_ids :: proc(t: ^testing.T) {
	testing.expect_value(t, ext_reply_id(`{"id":42,"ok":true}`), i64(42))
	testing.expect_value(t, ext_reply_id(`{"ok":true,"id":42}`), i64(-1))
	s, ok := ext_with_id(`{"op":"snapshot","id":999}`, 7)
	testing.expect(t, ok)
	testing.expect_value(t, s, `{"op":"snapshot","id":999,"id":7}`) // ours is last, so it wins in JSON.parse
	_, ok = ext_with_id(`[1]`, 1)
	testing.expect(t, !ok)
	testing.expect_value(t, ext_app_name_from_path("/Applications/Helium.app/Contents/MacOS/Helium"), "Helium")
	testing.expect_value(t, ext_tag("Google Chrome"), "google-chrome")
}

@(private = "file")
Relay_Fixture :: struct {
	h:    Ext_Host,
	code: int,
}

@(private = "file")
read_frame :: proc(fd: posix.FD, rx: ^[dynamic]u8) -> string {
	tmp: [4096]u8
	for _ in 0 ..< 200 {
		if p, ok, _ := ext_frame_take(rx); ok do return p
		pfd := posix.pollfd{fd = fd, events = {.IN}}
		if posix.poll(&pfd, 1, 20) <= 0 do continue
		n := posix.read(fd, &tmp[0], len(tmp))
		if n <= 0 do return ""
		append(rx, ..tmp[:n])
	}
	return ""
}

@(test)
test_ext_host_relay :: proc(t: ^testing.T) {
	dir := fmt.tprintf("/tmp/dcx-%d", posix.getpid())
	defer os.remove_all(dir)
	to_host: [2]posix.FD
	from_host: [2]posix.FD
	testing.expect(t, posix.pipe(&to_host) == .OK && posix.pipe(&from_host) == .OK)
	fx := new(Relay_Fixture, context.temp_allocator)
	fx.h = Ext_Host{in_fd = to_host[0], out_fd = from_host[1], app = "Helium"}
	testing.expect(t, ext_host_listen(&fx.h, dir))
	sock := strings.clone(fx.h.sock_path, context.temp_allocator)
	st: posix.stat_t
	_ = posix.stat(strings.clone_to_cstring(sock, context.temp_allocator), &st)
	testing.expect_value(t, transmute(u16)st.st_mode & 0o777, u16(0o600))
	th := thread.create_and_start_with_poly_data(fx, proc(f: ^Relay_Fixture) { f.code = ext_host_run(&f.h) }, context)

	c1, _ := ext_dial(sock)
	c2, _ := ext_dial(sock)
	testing.expect(t, c1 >= 0 && c2 >= 0)
	rx1 := make([dynamic]u8, context.temp_allocator)
	rx2 := make([dynamic]u8, context.temp_allocator)
	ext_rx := make([dynamic]u8, context.temp_allocator)

	// Before the extension says hello, the host reports it as not connected.
	_ = ext_send_frame(c1, `{"op":"status"}`)
	testing.expect(t, strings.contains(read_frame(c1, &rx1), `"connected":false`))
	_ = ext_send_frame(to_host[1], `{"ev":"hello","version":"1.0.0","brands":["Chromium"]}`)
	time.sleep(30 * time.Millisecond)
	_ = ext_send_frame(c1, `{"op":"status"}`)
	s := read_frame(c1, &rx1)
	testing.expect(t, strings.contains(s, `"connected":true`) && strings.contains(s, `"browser":"Helium"`) && strings.contains(s, `"version":"1.0.0"`), s)

	// Requests reach the extension with the host's id; each reply goes back to its sender.
	_ = ext_send_frame(c1, `{"op":"snapshot","lane":"A","tab":3}`)
	_ = ext_send_frame(c2, `{"op":"tabs","lane":"B"}`)
	r1 := read_frame(from_host[0], &ext_rx)
	r2 := read_frame(from_host[0], &ext_rx)
	testing.expect(t, strings.has_suffix(r1, `,"id":1}`) && strings.contains(r1, `"lane":"A"`), r1)
	testing.expect(t, strings.has_suffix(r2, `,"id":2}`), r2)
	_ = ext_send_frame(to_host[1], `{"id":2,"ok":true,"tabs":[]}`)
	_ = ext_send_frame(to_host[1], `{"id":1,"ok":true,"text":"t"}`)
	testing.expect_value(t, read_frame(c1, &rx1), `{"id":1,"ok":true,"text":"t"}`)
	testing.expect_value(t, read_frame(c2, &rx2), `{"id":2,"ok":true,"tabs":[]}`)

	// The browser closing the port ends the host and removes its socket.
	posix.close(c1)
	posix.close(c2)
	posix.close(to_host[1])
	thread.join(th)
	thread.destroy(th)
	testing.expect_value(t, fx.code, 0)
	ext_host_close(&fx.h)
	testing.expect(t, !os.exists(sock))
	posix.close(to_host[0])
	posix.close(from_host[0])
	posix.close(from_host[1])
}

@(test)
test_ext_ask_wait_skips_broadcasts :: proc(t: ^testing.T) {
	fds: [2]posix.FD
	testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &fds) == .OK)
	defer posix.close(fds[0])
	big := strings.repeat("x", 300_000, context.temp_allocator)
	feed := strings.concatenate({
		`{"ev":"state","state":{"pad":"`, big, `"}}`, "\n",
		`{"ev":"cua_answer","request_id":"other","allow":true}`, "\n",
		`{"ev":"cua_answer","request_id":"cua-1-1","allow":false}`, "\n",
	}, context.temp_allocator)
	w := thread.create_and_start_with_poly_data2(fds[1], feed, proc(fd: posix.FD, s: string) {
		_ = ext_write_all(fd, transmute([]u8)s)
		posix.close(fd)
	})
	answered, allow := cua_ask_wait(fds[0], "cua-1-1", 5000)
	thread.join(w)
	thread.destroy(w)
	testing.expect(t, answered)
	testing.expect(t, !allow)
	line := cua_ask_line("t-1", "cua-1-1", "tab", `Gmail "inbox"`, "https://mail.google.com/")
	v, err := json.parse(transmute([]u8)strings.trim_space(line), allocator = context.temp_allocator)
	testing.expect(t, err == .None)
	o := v.(json.Object)
	testing.expect_value(t, ext_obj_str(o, "op"), "cua_ask")
	testing.expect_value(t, ext_obj_str(o, "tab_title"), `Gmail "inbox"`)
}

@(test)
test_ext_setup_writes_user_manifests_only :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/dcs-%d", posix.getpid())
	defer os.remove_all(root)
	home := fmt.tprintf("%s/home", root)
	apps := fmt.tprintf("%s/apps", root)
	ext := fmt.tprintf("%s/ext", root)
	_ = os.make_directory_all(fmt.tprintf("%s/Helium.app", apps))
	_ = os.make_directory_all(fmt.tprintf("%s/Google Chrome.app", apps))
	_ = os.make_directory_all(fmt.tprintf("%s/icons", ext))
	_ = os.write_entire_file(fmt.tprintf("%s/manifest.json", ext), transmute([]u8)string(`{"name":"Diri"}`))
	_ = os.write_entire_file(fmt.tprintf("%s/icons/16.png", ext), transmute([]u8)string("png"))
	os.set_env("DIRI_CUA_SETUP_HOME", home)
	os.set_env("DIRI_CUA_APPS_DIRS", apps)
	defer os.unset_env("DIRI_CUA_SETUP_HOME")
	defer os.unset_env("DIRI_CUA_APPS_DIRS")

	testing.expect(t, !ext_setup_done())
	r := ext_setup("/X/Diri Odin.app/Contents/Resources/cua/diri-cua", ext, fmt.tprintf("%s/Helium.app", apps))
	testing.expect_value(t, r.error, "")
	testing.expect_value(t, len(r.browsers), 2)
	testing.expect_value(t, r.preferred, "Helium") // the default browser wins over list order
	m, err := os.read_entire_file_from_path(fmt.tprintf("%s/Library/Application Support/net.imput.helium/NativeMessagingHosts/dev.diri.odin.json", home), context.temp_allocator)
	testing.expect(t, err == nil)
	v, _ := json.parse(m, allocator = context.temp_allocator)
	o := v.(json.Object)
	testing.expect_value(t, ext_obj_str(o, "path"), "/X/Diri Odin.app/Contents/Resources/cua/diri-cua")
	testing.expect_value(t, string(o["allowed_origins"].(json.Array)[0].(json.String)), EXT_ORIGIN)
	testing.expect(t, os.exists(fmt.tprintf("%s/Library/Application Support/Google/Chrome/NativeMessagingHosts/dev.diri.odin.json", home)))
	testing.expect(t, !os.exists(fmt.tprintf("%s/Library/Application Support/BraveSoftware", home))) // not installed: untouched
	testing.expect(t, os.exists(fmt.tprintf("%s/Library/Application Support/Diri Odin/browser-extension/icons/16.png", home)))
	testing.expect(t, ext_setup_done())
	// Idempotent
	r2 := ext_setup("/X/Diri Odin.app/Contents/Resources/cua/diri-cua", ext, "")
	testing.expect_value(t, r2.error, "")
	testing.expect_value(t, r2.preferred, "Google Chrome")

	// That copy of Diri is gone (/X never existed): both browsers move to the one that asks.
	mine := fmt.tprintf("%s/diri-cua", root)
	testing.expect_value(t, ext_repair_to(mine), 2)
	m2, _ := os.read_entire_file_from_path(fmt.tprintf("%s/Library/Application Support/net.imput.helium/NativeMessagingHosts/dev.diri.odin.json", home), context.temp_allocator)
	testing.expect(t, strings.contains(string(m2), mine))
	_ = os.write_entire_file(mine, transmute([]u8)string("x"))
	testing.expect_value(t, ext_repair_to("/Y/diri-cua"), 0) // its copy still exists: left alone
	testing.expect(t, !os.exists(fmt.tprintf("%s/Library/Application Support/BraveSoftware", home)))
}

@(test)
test_ext_unreachable_falls_back :: proc(t: ^testing.T) {
	dir := fmt.tprintf("/tmp/dce-%d", posix.getpid())
	defer os.remove_all(dir)
	_ = os.make_directory_all(dir)
	// A socket left by a crashed host: refused, then removed.
	stale := fmt.tprintf("%s/chrome-1.sock", dir)
	addr, _ := ext_sockaddr(stale)
	fd := posix.socket(.UNIX, .STREAM)
	testing.expect(t, posix.bind(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) == .OK)
	posix.close(fd)
	os.set_env("DIRI_CUA_BRIDGE_DIR", dir)
	defer os.unset_env("DIRI_CUA_BRIDGE_DIR")
	testing.expect(t, !ext_connect())
	testing.expect(t, !os.exists(stale))
	r := ext_call("tabs", "")
	testing.expect_value(t, r.code, "unreachable")
	testing.expect(t, strings.contains(EXT_LOGGED_OUT_NOTE, "signed in to nothing"))
}
