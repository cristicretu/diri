package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "../sysport/posix"
import "core:testing"
import "core:thread"
import "core:time"

// Parser, admission, files. The whole service against a real daemon is scripts/phone_e2e.py.
// Nothing here reads 1.0's folder or Tailscale: a scratch folder, and a fake LocalAPI socket.

g_phone_test_mu: sync.Mutex // the folder and socket overrides are global

@(private = "file")
scratch :: proc(name: string) -> string {
	dir := fmt.aprintf("%s/diri-ph-%s-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid())
	os.remove_all(dir)
	_ = os.make_directory(dir)
	g_phone_dir_override = dir
	return dir
}

@(private = "file")
scratch_end :: proc(dir: string) {
	g_phone_dir_override = ""
	g_phone_tailscale_sock = ""
	phone_peers_forget()
	os.remove_all(dir)
	delete(dir)
}

@(private = "file")
parse :: proc(s: string) -> (r: Phone_Request, status: int, ok: bool) {
	status, ok = phone_parse_head(s, &r)
	return
}

@(test)
test_phone_http_accepts_what_the_app_sends :: proc(t: ^testing.T) {
	r, _, ok := parse("POST /api/session/dt%2F1/input?x=a%20b&y HTTP/1.1\r\nHost: 100.64.0.1:7380\r\nX-Diri-Token: abc\r\nContent-Length: 12\r\n\r\n")
	testing.expect(t, ok)
	testing.expect_value(t, r.method, Phone_Method.Post)
	testing.expect_value(t, r.seg_count, 4)
	testing.expect_value(t, r.segs[2], "dt/1")
	testing.expect_value(t, r.body_len, 12)
	testing.expect(t, r.keep_alive)
	x, has := phone_query(&r, "x")
	testing.expect(t, has && x == "a b")
	testing.expect_value(t, phone_header(&r, "x-diri-token"), "abc")
}

@(test)
test_phone_http_refuses_hostile_heads :: proc(t: ^testing.T) {
	bad := [?]string{
		"", "\r\n\r\n", "GET\r\n\r\n", "GET  / HTTP/1.1\r\n\r\n", "GET / HTTP/2.0\r\n\r\n", "GET http://x/ HTTP/1.1\r\n\r\n",
		"GET / HTTP/1.1\r\nA: b\nC: d\r\n\r\n", "GET / HTTP/1.1\r\nA: b\rC: d\r\n\r\n", "GET / HTTP/1.1\r\nA b\r\n\r\n", "GET / HTTP/1.1\r\n folded\r\n\r\n",
		"GET / HTTP/1.1\r\nA\x00: b\r\n\r\n", "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", "POST / HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n",
		"POST / HTTP/1.1\r\nContent-Length: -1\r\n\r\n", "POST / HTTP/1.1\r\nContent-Length: 1e9\r\n\r\n", "POST / HTTP/1.1\r\nContent-Length: 99999999999999999999\r\n\r\n",
		"GET /%zz HTTP/1.1\r\n\r\n", "GET /%0 HTTP/1.1\r\n\r\n", "GET /a%00b HTTP/1.1\r\n\r\n",
	}
	for b in bad {
		_, st, ok := parse(b)
		testing.expectf(t, !ok && st >= 400, "accepted %q", b)
	}
	// Any bytes at all: never a crash, never a read outside the head.
	seed := u64(0x9E3779B97F4A7C15)
	base := "POST /api/session/a%2Fb/input?x=1&y=%20 HTTP/1.1\r\nHost: x\r\nX-Diri-Token: abc\r\nContent-Length: 20\r\n\r\n"
	for _ in 0 ..< 20000 {
		b := transmute([]u8)strings.clone(base, context.temp_allocator)
		seed ~= seed << 13
		seed ~= seed >> 7
		seed ~= seed << 17
		n := int(seed % 6) + 1
		for k in 0 ..< n do b[(seed >> uint(k * 7)) % u64(len(b))] = u8(seed >> uint(k * 9 + 3))
		r: Phone_Request
		_, _ = phone_parse_head(string(b[:int(seed >> 20) % (len(b) + 1)]), &r)
		_, _ = phone_query(&r, "x")
	}
	free_all(context.temp_allocator)
	testing.expect(t, phone_json_shallow(transmute([]u8)string(`{"a":"[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[","b":[1]}`)))
	testing.expect(t, !phone_json_shallow(transmute([]u8)strings.repeat("[", 5000, context.temp_allocator)))
}

@(private = "file")
Fake_Api :: struct {
	path:   cstring,
	lfd:    posix.FD,
	status: string,
	whois:  string, // "" = 404
	stop:   bool,
	calls:  int,
	th:     ^thread.Thread,
}

@(private = "file")
fake_api_start :: proc(f: ^Fake_Api, dir: string) {
	f.path = strings.clone_to_cstring(fmt.tprintf("%s/ts.sock", dir))
	f.lfd = posix.FD(diri_uds_listen(f.path))
	g_phone_tailscale_sock = string(f.path)
	f.th = thread.create_and_start_with_poly_data(f, proc(f: ^Fake_Api) {
		for !sync.atomic_load(&f.stop) {
			pfd := posix.pollfd{fd = f.lfd, events = {.IN}}
			if posix.poll(&pfd, 1, 20) <= 0 do continue
			c := posix.accept(f.lfd, nil, nil)
			if c < 0 do continue
			b: [2048]u8
			cfd := posix.pollfd{fd = c, events = {.IN}} // accepted sockets inherit O_NONBLOCK here
			_ = posix.poll(&cfd, 1, 5000)
			n := posix.recv(c, &b[0], len(b), {})
			req := string(b[:max(n, 0)])
			sync.atomic_add(&f.calls, 1)
			body := strings.contains(req, "whois") ? f.whois : f.status
			s := len(body) == 0 ? "HTTP/1.0 404 Not Found\r\n\r\nno match" : fmt.tprintf("HTTP/1.0 200 OK\r\n\r\n%s", body)
			_ = posix.send(c, raw_data(s), len(s), {})
			posix.close(c)
		}
	})
}

@(private = "file")
fake_api_end :: proc(f: ^Fake_Api) {
	sync.atomic_store(&f.stop, true)
	thread.join(f.th)
	thread.destroy(f.th)
	posix.close(f.lfd)
	delete(f.path)
}

@(private = "file")
SELF :: `{"BackendState":"Running","TailscaleIPs":["100.64.0.9","fd7a::1"],"Self":{"UserID":4815162342108,"HostName":"mac"}}`
@(private = "file")
MINE :: `{"Node":{"StableID":"nPhone","ComputedName":"iphone","Hostinfo":{"OS":"iOS"}},"UserProfile":{"ID":4815162342108,"LoginName":"me@example.com"}}`

@(private = "file")
ask :: proc(token: string, extra := "") -> Phone_Request {
	r: Phone_Request
	_, _ = phone_parse_head(fmt.tprintf("GET /api/sessions HTTP/1.1\r\nHost: 100.64.0.9:7380\r\n%s%s\r\n", len(token) > 0 ? fmt.tprintf("X-Diri-Token: %s\r\n", token) : "", extra), &r)
	return r
}

@(test)
test_phone_token_admission :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	dir := scratch("tok")
	defer scratch_end(dir)
	r := ask("anything")
	testing.expect(t, !phone_admit(&r, 1, false, nil).ok) // no token file: nobody gets in
	testing.expect(t, phone_token_ensure())
	tok, _ := phone_token_load()
	testing.expect_value(t, len(tok), 64)
	st, err := os.stat(fmt.tprintf("%s/phone-access.token", dir), context.temp_allocator)
	testing.expect(t, err == nil && st.mode == {.Read_User, .Write_User})
	r = ask(tok)
	testing.expect(t, phone_admit(&r, 1, false, nil).ok)
	for bad in ([?]string{"", tok[:63], fmt.tprintf("%s0", tok), strings.to_upper(tok, context.temp_allocator)}) {
		r = ask(bad)
		a := phone_admit(&r, 1, false, nil)
		testing.expect(t, !a.ok && a.status == 401)
	}
	testing.expect(t, phone_token_ensure()) // keeps the one 1.0 made
	again, _ := phone_token_load()
	testing.expect_value(t, again, tok)
	testing.expect(t, phone_token_rotate())
	r = ask(tok)
	testing.expect(t, !phone_admit(&r, 1, false, nil).ok)
	testing.expect(t, phone_secret_equal("abc", "abc") && !phone_secret_equal("", "") && !phone_secret_equal("abc", "abcabc"))
}

@(test)
test_phone_tailnet_admission :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	dir := scratch("ts")
	defer scratch_end(dir)
	// The device file as 1.0 writes it.
	doc := "{\n  \"version\": 1,\n  \"devices\": [\n    {\n      \"id\": \"nPhone\",\n      \"name\": \"iphone\",\n      \"os\": \"iOS\",\n      \"login\": \"me@example.com\",\n      \"pairedAt\": 1790000000\n    }\n  ]\n}"
	_ = os.write_entire_file(fmt.tprintf("%s/phone-devices.json", dir), transmute([]u8)doc)
	f := Fake_Api{status = SELF, whois = MINE}
	fake_api_start(&f, dir)
	defer fake_api_end(&f)
	ip := u32(0x64400005)
	r := ask("")
	a := phone_admit(&r, ip, true, nil)
	testing.expectf(t, a.ok && a.device == "nPhone", "a phone paired with 1.0 was refused: %s", a.msg)
	n := sync.atomic_load(&f.calls)
	_ = phone_admit(&r, ip, true, nil)
	testing.expect_value(t, sync.atomic_load(&f.calls), n) // remembered for 30 s
	testing.expect(t, phone_devices_save(phone_devices_load()))
	back, _ := os.read_entire_file_from_path(fmt.tprintf("%s/phone-devices.json", dir), context.temp_allocator)
	testing.expect_value(t, string(back), doc) // byte for byte what 1.0 reads

	case_ :: proc(t: ^testing.T, f: ^Fake_Api, status, whois: string, want: string, loc := #caller_location) {
		f.status, f.whois = status, whois
		phone_peers_forget()
		r := ask("")
		a := phone_admit(&r, 0x64400005, true, nil)
		testing.expect(t, !a.ok && a.code == want, a.code, loc = loc)
	}
	case_(t, &f, SELF, "", "not_a_tailnet_peer")
	case_(t, &f, SELF, `{"Node":{"StableID":"nX","Tags":["tag:ci"]},"UserProfile":{"ID":4815162342108}}`, "tagged_node_refused")
	case_(t, &f, SELF, `{"Node":{"StableID":"nX"},"UserProfile":{"ID":4815162342109}}`, "not_the_owner") // off by one: no float rounding
	case_(t, &f, SELF, `{"Node":{"StableID":"nX"},"UserProfile":{}}`, "tailnet_owner_unknown")
	case_(t, &f, `{"BackendState":"Stopped"}`, MINE, "tailnet_identity_unavailable")
	other := `{"Node":{"StableID":"nOther","ComputedName":"ipad"},"UserProfile":{"ID":4815162342108}}`
	case_(t, &f, SELF, other, "device_not_paired")

	// One code, one device.
	code, ok := phone_pairing_start()
	testing.expect(t, ok)
	same, _ := phone_pairing_current()
	testing.expect_value(t, same, code)
	r = ask("wrong")
	testing.expect(t, !phone_admit(&r, ip, true, nil).ok)
	r = ask(code)
	a = phone_admit(&r, ip, true, nil)
	testing.expect(t, a.ok && a.device == "nOther")
	testing.expect_value(t, len(phone_devices_load()), 2)
	f.whois = `{"Node":{"StableID":"nThird"},"UserProfile":{"ID":4815162342108}}`
	phone_peers_forget()
	r = ask(code)
	testing.expect(t, !phone_admit(&r, ip, true, nil).ok)
	testing.expect(t, phone_device_remove("nOther") && !phone_device_paired("nOther") && phone_device_paired("nPhone"))
	_ = os.write_entire_file(fmt.tprintf("%s/phone-devices.json.pairing", dir), transmute([]u8)fmt.tprintf("%s 100\n", code)) // run out
	testing.expect(t, !phone_pairing_redeem(code, {id = "nThird"}))
	r = ask("", "Sec-Fetch-Site: cross-site\r\n")
	testing.expect_value(t, phone_admit(&r, ip, true, nil).code, "foreign_origin")
}

@(test)
test_phone_listens_on_the_tailnet_or_loopback_only :: proc(t: ^testing.T) {
	for ip in ([?]u32{0, 0xC0A80105, 0x0A000001, 0xFFFFFFFF, 0x08080808, 0x64800001}) {
		fd := diri_phone_listen(ip, 0)
		testing.expectf(t, fd < 0, "bound %s", phone_ip_string(ip))
		if fd >= 0 do diri_fd_close(fd)
	}
	testing.expect(t, phone_ip_tailnet(0x64400001) && phone_ip_tailnet(0x647FFFFF) && !phone_ip_tailnet(0x64800000) && !phone_ip_tailnet(0x0A000001))
}

@(test)
test_phone_first_run_follows_1_0 :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	dir := scratch("cfg")
	defer scratch_end(dir)
	saved := g_phone_cfg
	defer g_phone_cfg = saved
	load :: proc(dir: string) -> Phone_Config {
		g_phone_cfg = {}
		phone_config_load(fmt.tprintf("%s/state.json", dir))
		return g_phone_cfg
	}
	c := load(dir)
	testing.expect(t, !c.enabled && !c.tailnet) // never used in 1.0: off
	delete(c.path)
	_ = phone_token_ensure()
	_ = os.write_entire_file(fmt.tprintf("%s/prefs.json", dir), transmute([]u8)string(`{"phoneTailnetIdentity":true}`))
	c = load(dir)
	testing.expect(t, c.enabled && c.tailnet)
	g_phone_cfg.enabled = false
	phone_config_save()
	delete(c.path)
	c = load(dir)
	testing.expect(t, !c.enabled && c.tailnet) // the user's own choice wins from then on
	delete(c.path)
}

@(test)
test_phone_address_takes_only_an_address :: proc(t: ^testing.T) {
	good := [?][2]string{
		{"100.64.0.1", "100.64.0.1:7380"},
		{" 100.64.0.1:9000\n", "100.64.0.1:9000"},
		{"Mac.tail1234.ts.net:7380", "mac.tail1234.ts.net:7380"},
		{"http://mac:7380/", "mac:7380"},
		{"https://diri.example.com", "https://diri.example.com"},
		{"https://diri.example.com:443/", "https://diri.example.com"},
		{"https://diri.example.com:8443", "https://diri.example.com:8443"},
	}
	for g in good {
		a, ok := phone_address_parse(g[0])
		testing.expectf(t, ok && a == g[1], "%q gave %q", g[0], a)
		again, ok2 := phone_address_parse(a)
		testing.expect(t, ok2 && again == a) // what is stored reads back as itself
	}
	bad := [?]string{
		"", " ", "localhost", "foo.localhost:7380", "127.0.0.1:7380", "127.1.2.3", "0.0.0.0", "100.64.0", "100.64.0.1.5", "100.64.0.256",
		"mac:0", "mac:65536", "mac:", "mac:73a", "a:1:2", "[::1]:7380", "ftp://mac", "http://", "me@mac", "mac/path", "mac?token=x", "mac#x",
		"my mac", "mac\"", "mac\r\nx", "-mac", "mac..net", "mac.", "m\u00e4c",
	}
	for b in bad {
		a, ok := phone_address_parse(b)
		testing.expectf(t, !ok, "%q was taken as %q", b, a)
	}
}

@(test)
test_phone_custom_address :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	dir := scratch("addr")
	defer scratch_end(dir)
	saved := g_phone_cfg
	defer g_phone_cfg = saved
	saved_state := g_phone.state
	defer g_phone.state = saved_state
	load :: proc(dir: string) {
		delete(g_phone_cfg.path)
		delete(g_phone_cfg.address)
		g_phone_cfg = {}
		phone_config_load(fmt.tprintf("%s/state.json", dir))
	}
	g_phone_cfg = {}
	load(dir)
	defer {
		delete(g_phone_cfg.path)
		delete(g_phone_cfg.address)
	}
	_ = phone_token_ensure()
	before, _ := phone_token_load()
	d: Daemon

	// Off by default, and a file from before this setting reads as off.
	_ = os.write_entire_file(fmt.tprintf("%s/phone.json", dir), transmute([]u8)string(`{"version":1,"enabled":true,"tailnet_identity":false,"read_aloud":true}`))
	load(dir)
	testing.expect(t, g_phone_cfg.enabled && g_phone_cfg.read_aloud && g_phone_cfg.address == "")

	phone_address_set(&d, "127.0.0.1:7380") // not an address an iPhone can use
	testing.expect_value(t, g_phone_cfg.address, "")
	phone_address_set(&d, "100.64.0.1")
	testing.expect_value(t, g_phone_cfg.address, "100.64.0.1:7380")
	tok, _ := phone_token_load()
	testing.expect_value(t, tok, before) // phones that used the shared code keep it
	g_phone.state = .On
	testing.expect_value(t, phone_pairing_link(), fmt.tprintf("http://100.64.0.1:7380/?token=%s", tok))
	phone_address_set(&d, "https://diri.example.com")
	testing.expect_value(t, phone_pairing_link(), fmt.tprintf("https://diri.example.com/?token=%s", tok))
	load(dir)
	testing.expect_value(t, g_phone_cfg.address, "https://diri.example.com") // kept across restarts
	testing.expect(t, g_phone_cfg.enabled && g_phone_cfg.read_aloud)

	// Tailscale can't tell loopback callers apart: the token is asked for, and it is a new one, so
	// an iPhone that was removed doesn't come back with the old one.
	phone_address_set(&d, "")
	g_phone_cfg.tailnet = true
	testing.expect(t, phone_cfg_tailnet())
	phone_address_set(&d, "mac.example")
	testing.expect(t, !phone_cfg_tailnet() && g_phone_cfg.tailnet)
	r := ask(tok)
	testing.expect(t, !phone_admit(&r, 0x7F000001, phone_cfg_tailnet(), nil).ok)
	fresh, _ := phone_token_load()
	r = ask(fresh)
	testing.expect(t, phone_admit(&r, 0x7F000001, phone_cfg_tailnet(), nil).ok)
	r = ask("")
	testing.expect(t, !phone_admit(&r, 0x7F000001, phone_cfg_tailnet(), nil).ok)
	phone_address_set(&d, "")
	testing.expect(t, phone_cfg_tailnet()) // the switch is as it was

	// No new code, no change: an iPhone that was removed would be let in with the old one.
	kept, _ := phone_token_load()
	tok_path := fmt.tprintf("%s/phone-access.token", dir)
	_ = os.rename(tok_path, fmt.tprintf("%s.aside", tok_path))
	_ = os.make_directory(tok_path) // nothing can be written over a folder
	testing.expect(t, !phone_address_set(&d, "mac.example"), "said it went wrong")
	testing.expect(t, g_phone_cfg.address == "" && phone_cfg_tailnet(), "still one by one")
	_ = os.remove(tok_path)
	_ = os.rename(fmt.tprintf("%s.aside", tok_path), tok_path)
	r = ask(kept)
	testing.expect(t, !phone_admit(&r, 0x7F000001, phone_cfg_tailnet(), nil).ok, "the old code opens nothing")
	testing.expect(t, phone_address_set(&d, "mac.example"))
	_ = phone_address_set(&d, "")

	// A file changed by hand can't put anything else in the link.
	_ = os.write_entire_file(fmt.tprintf("%s/phone.json", dir), transmute([]u8)string(`{"version":1,"enabled":true,"address":"evil/?x="}`))
	load(dir)
	testing.expect_value(t, g_phone_cfg.address, "")
}

// In a window as small as it gets, everything under the code can be scrolled to and clicked.
// DIRI_PHONE_SET_PNG=<dir> writes the frames.
@(test)
test_phone_settings_scroll_in_a_small_window :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/phone-set-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PHONE_SET_PNG", context.allocator)
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	say :: proc(s: string) {
		v, _ := json.parse(transmute([]u8)s, allocator = context.temp_allocator)
		phone_settings_event("phone_state", v.(json.Object))
	}
	defer {
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		g_app.settings_tab = .General
		g_app.settings_scroll = {}
		g_app.dark_mode = true
		say(`{"enabled":false,"state":"off","link":""}`)
		g_phone_set.known, g_phone_set.confirm = false, false
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	F :: struct {
		quads: [^]Quad,
		cap:   i32,
		qc:    i32,
		bg:    [4]f32,
		w, h:  f32,
	}
	frame :: proc(f: ^F, events: ..Event) {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(events), i32(len(events)), f.w, f.h, 1.0 / 60, f.quads, f.cap, &f.qc, &f.bg, &dark, &ime)
	}
	settle :: proc(f: ^F) {for _ in 0 ..< 40 do frame(f)}
	shot :: proc(f: ^F, dir, name: string) {
		f.bg[3] = 1
		_ = diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", dir, name), f.qc, f.w, f.h, &f.bg[0])
	}
	click :: proc(f: ^F, r: Rect) {
		x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
		frame(f, Event{kind = .Mouse_Move, x = x, y = y})
		frame(f, Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		frame(f, Event{kind = .Mouse_Up, x = x, y = y})
	}
	inside :: proc(vp, r: Rect) -> bool {return r.w > 0 && r.y >= vp.y && r.y + r.h <= vp.y + vp.h}

	f := F{w = 900, h = 540}
	f.quads = diri_os_headless_quad_buf(&f.cap)
	app_init()
	g_app.onboarding.active = false
	g_app.dark_mode = true
	g_app.settings_tab = .Phone
	g_app.settings_scroll = {}
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
	say(`{"enabled":true,"state":"on","address":"100.64.0.1:7380","link":"http://100.64.0.1:7380/?token=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}`)
	settle(&f)
	v := &g_phone_set
	vp := settings_general_vp(compute_settings_geom(&g_app, f.w, f.h).pane_r)
	testing.expect(t, inside(vp, v.on_r), "the page starts at its top")
	testing.expect(t, !inside(vp, v.reset_r), "too tall for this window")
	if has_png do shot(&f, png, "small-top")
	frame(&f, Event{kind = .Scroll, x = vp.x + vp.w * 0.5, y = vp.y + vp.h * 0.5, dy = -2000})
	settle(&f)
	if has_png do shot(&f, png, "small-end")
	testing.expect(t, inside(vp, v.custom_r) && inside(vp, v.addr_r) && inside(vp, v.reset_r), "all of them in view at the end")
	click(&f, v.reset_r)
	testing.expect(t, v.confirm, "Disconnect all iPhones takes the click")
	click(&f, v.custom_r)
	testing.expect(t, !v.addr_on && v.address == "", "and the switch")
	// Scrolled under the title, a control doesn't take a click meant for the title.
	say(`{"enabled":true,"state":"on","address":"100.64.0.1:7380","link":"http://100.64.0.1:7380/?token=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}`)
	settle(&f)
	frame(&f, Event{kind = .Scroll, x = vp.x + vp.w * 0.5, y = vp.y + vp.h * 0.5, dy = -2000})
	settle(&f)
	pane := compute_settings_geom(&g_app, f.w, f.h).pane_r
	testing.expect(t, v.app_r.y > pane.y && v.app_r.y + v.app_r.h * 0.5 < vp.y, "Get is under the title")
	click(&f, v.app_r)
	testing.expect(t, !v.show_app, "not through the title")
	// The code goes away: the page is short again and back at its top.
	say(`{"enabled":true,"state":"no_tailscale","link":""}`)
	settle(&f)
	testing.expect_value(t, g_app.settings_scroll.offset, 0)
	testing.expect(t, inside(vp, v.on_r) && inside(vp, v.custom_r))

	// A change that couldn't be made says so, with the typed address still there.
	click(&f, v.custom_r)
	field_clear(&g_phone_addr_field)
	_ = field_append_text(&g_phone_addr_field, "mac.example")
	v.addr_focus = false
	say(`{"enabled":true,"state":"no_tailscale","link":"","address":"","address_failed":true}`)
	settle(&f)
	if has_png do shot(&f, png, "small-failed")
	testing.expect(t, v.addr_on && v.addr_failed && field_str(&g_phone_addr_field) == "mac.example")
}

@(test)
test_phone_note_markdown_round_trip :: proc(t: ^testing.T) {
	title, body := phone_note_split("# Plan\n\nOne\n\n- [ ] two\n")
	testing.expect(t, title == "Plan" && body == "One\n\n- [ ] two\n")
	title, body = phone_note_split("no title\n# later")
	testing.expect(t, title == "" && body == "no title\n# later")
	title, body = phone_note_split("# Only")
	testing.expect(t, title == "Only" && body == "")
}

@(test)
test_phone_qr_scans_square :: proc(t: ^testing.T) {
	link := "http://100.64.0.9:7380/?token=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	px := make([]u8, PHONE_QR_MAX * PHONE_QR_MAX, context.temp_allocator)
	n := int(diri_os_qr_modules(raw_data(link), i32(len(link)), &px[0], i32(len(px))))
	testing.expect(t, n >= 33 && (n - 17) % 4 == 0)
	// The three finder corners are there and the fourth isn't: not flipped, not mirrored.
	finder :: proc(px: []u8, n, x, y: int) -> bool {
		for i in 0 ..< 7 do if px[y * n + x + i] == 0 || px[(y + 6) * n + x + i] == 0 do return false
		return px[(y + 1) * n + x + 1] == 0 && px[(y + 3) * n + x + 3] == 1
	}
	testing.expect(t, finder(px, n, 0, 0) && finder(px, n, n - 7, 0) && finder(px, n, 0, n - 7) && !finder(px, n, n - 7, n - 7))
}

// What the app does when the phone acts on a row that only the app owns.
@(test)
test_phone_row_actions_in_the_app :: proc(t: ^testing.T) {
	app := new(App_State)
	defer {
		for k in app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(app.ui_view.entries)
		free(app)
	}
	app.group_count = 1
	app.groups[0].name_len = copy(app.groups[0].name_buf[:], "harbor")
	for id, i in ([2]string{"t-1", "t-2"}) {
		app.agents[i] = Agent_Thread{sort_ts = diri_now_unix()}
		app.agents[i].id_len = copy(app.agents[i].id_buf[:], id)
		app.agents[i].title_len = copy(app.agents[i].title_buf[:], id)
	}
	app.agent_count = 2
	app.prev_active_agent = -1
	app.active_agent = 1
	act :: proc(app: ^App_State, action, id: string) {
		c := &app.client
		append(&c.phone_rows, fmt.aprintf(`{{"ev":"phone_row","action":"%s","id":"%s"}}`, action, id))
		phone_app_tick(app)
	}
	act(app, "settle", "t-1")
	testing.expect(t, sbg_settled_now(app, 0) && !sbg_settled_now(app, 1))
	act(app, "settle", "t-1") // again: no toggle
	testing.expect(t, sbg_settled_now(app, 0))
	act(app, "unsettle", "t-1")
	testing.expect(t, !sbg_settled_now(app, 0))
	act(app, "settle", "gone")
	act(app, "nonsense", "t-1")
	append(&app.client.phone_rows, strings.clone("{not json"))
	phone_app_tick(app)
	testing.expect(t, len(app.client.phone_rows) == 0 && app.agent_count == 2)
	act(app, "close", "t-1")
	testing.expect(t, app.agent_count == 2 && sbg_settled_now(app, 0), "a chat is kept, in Closed")
	act(app, "close", "t-1") // once more: to History
	testing.expect(t, app.agent_count == 1 && agent_id(&app.agents[0]) == "t-2")
}

// A note written on the phone gets its row in the running app, and its new title, without being opened.
@(test)
test_phone_notes_in_the_app :: proc(t: ^testing.T) {
	dir := fmt.tprintf("%s/diri-ph-notes-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid())
	os.remove_all(dir)
	defer os.remove_all(dir)
	was := g_notes_closed
	g_notes_closed = {dir = dir, loaded = true}
	defer g_notes_closed = was
	app := new(App_State)
	defer {
		delete(app.client.phone_rows)
		free(app)
	}
	app.group_count = 1
	app.groups[0].path_len = copy(app.groups[0].path_buf[:], "/w/harbor")
	doc: Note_Doc
	defer note_doc_destroy(&doc)
	note_doc_init(&doc, "note-p1", "Buy", "/w/harbor")
	note_doc_from_markdown(&doc, "milk")
	testing.expect(t, note_doc_save(&doc, dir))
	act :: proc(app: ^App_State, action, id: string) {
		append(&app.client.phone_rows, fmt.aprintf(`{{"ev":"phone_row","action":"%s","id":"%s"}}`, action, id))
		phone_app_tick(app)
	}
	act(app, "note", "note-p1") // a save alone never brings back a row
	testing.expect_value(t, app.agent_count, 0)
	act(app, "new_note", "note-p1")
	act(app, "new_note", "note-p1")
	act(app, "new_note", "note-gone")
	testing.expect_value(t, app.agent_count, 1)
	a := &app.agents[0]
	testing.expect(t, row_kind(a) == .Note && a.group == 0 && a.sort_ts == doc.updated_at)
	testing.expect_value(t, string(a.title_buf[:a.title_len]), "Buy")
	delete(doc.title)
	doc.title = strings.clone("Buy milk")
	testing.expect(t, note_doc_save(&doc, dir))
	act(app, "note", "note-p1")
	testing.expect_value(t, string(a.title_buf[:a.title_len]), "Buy milk")
}

// A session from Diri 1.0 the app hasn't opened: the phone acts on it by its terminal's id, also when
// the sidebar is full and it has no row, and what was done while the app was quit holds.
@(test)
test_phone_acts_on_sessions_from_diri1 :: proc(t: ^testing.T) {
	new_app :: proc(file: string) -> ^App_State {
		app := new(App_State)
		app.active_agent, app.prev_active_agent = -1, -1
		app.prefs_synced_once, app.notes_hydrated = true, true
		app.d1_rows.loaded = true
		_ = d1_rows_parse(&app.d1_rows, transmute([]u8)file)
		return app
	}
	done :: proc(app: ^App_State) {
		d1_rows_destroy(&app.d1_rows)
		for k in app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(app.ui_view.entries)
		free(app)
	}
	act :: proc(app: ^App_State, action, dt: string) {
		append(&app.client.phone_rows, fmt.aprintf(`{{"ev":"phone_row","action":"%s","dt":"%s"}}`, action, dt))
		phone_app_tick(app)
	}
	file := `{"version":1,"tabs":[],"rows":[{"sid":"s-a","agent":"Codex","cwd":"/w","project":"/w","title":"A","ts":5,"launch":{}},{"sid":"s-b","agent":"Codex","cwd":"/w","project":"/w","title":"B","ts":4,"archived":100,"launch":{}}]}`
	ida, idb := strings.clone(d1_term_id(d1_sid_hash("s-a"))), strings.clone(d1_term_id(d1_sid_hash("s-b")))
	defer {
		delete(ida)
		delete(idb)
	}

	app := new_app(file)
	testing.expect_value(t, d1_rows_show(app), 2)
	act(app, "settle", ida)
	testing.expect(t, sbg_settled_now(app, find_agent_idx_by_id(app, ida)))
	act(app, "close", ida)
	testing.expect_value(t, find_agent_idx_by_id(app, ida), -1)
	d1_rows_sync(app)
	testing.expect(t, d1_row_find(&app.d1_rows, d1_sid_hash("s-a")).closed)
	done(app)

	app = new_app(file) // no room for rows
	act(app, "settle", ida)
	v, _ := ui_view_get(&app.ui_view, ida)
	testing.expect(t, v.settled_at > 0)
	act(app, "close", ida)
	testing.expect(t, d1_row_find(&app.d1_rows, d1_sid_hash("s-a")).closed)
	// Taken out of Settled on the phone before the app ever made the row.
	_ = ui_view_put(&app.ui_view, idb, Ui_Thread_View{last_viewed_at = 1, unsettled_at = 200})
	testing.expect_value(t, d1_rows_show(app), 1)
	testing.expect(t, !sbg_settled_now(app, find_agent_idx_by_id(app, idb)))
	// A pane the last layout showed, closed on the phone since: not brought back.
	app.onboarding.active = true // panes are resolved, none is put on screen: nothing starts
	layout_restore_from_bytes(app, transmute([]u8)fmt.tprintf(`{{"version":1,"splits":[{{"panes":[{{"k":"term","agent":"Codex","dt":"%s"}},{{"k":"term","agent":"Codex","row":"%s"}},{{"k":"term","agent":"Codex","dt":"dt0123456789abcdef"}}]}}]}}`, ida, ida))
	testing.expect_value(t, find_agent_idx_by_id(app, ida), -1)
	testing.expect(t, find_agent_idx_by_id(app, "dt0123456789abcdef") >= 0)
	done(app)
}

@(test)
test_phone_says_why_on_the_screen :: proc(t: ^testing.T) {
	g: Phone_Grid
	defer phone_grid_destroy(&g)
	phone_grid_say(&g, PHONE_NO_HELPER)
	text := phone_grid_text(&g)
	joined, _ := strings.replace_all(text, "\n ", " ", context.temp_allocator)
	testing.expect(t, strings.contains(joined, "Reinstall Diri on your Mac."))
	for line in strings.split_lines(text, context.temp_allocator) do testing.expect(t, len(line) < g.cols)
}

Test_Daemon_Pump :: struct {
	d:    ^Daemon,
	ctx:  runtime.Context,
	stop: bool,
	th:   ^thread.Thread,
}

test_pump_start :: proc(d: ^Daemon) -> ^Test_Daemon_Pump {
	g_phone.closed_q = false
	g_phone.main_w = -1
	p := new(Test_Daemon_Pump)
	p.d = d
	p.ctx = context
	p.th = thread.create_and_start_with_poly_data(p, proc(p: ^Test_Daemon_Pump) {
		context = p.ctx
		for !sync.atomic_load(&p.stop) {
			phone_run_calls(&g_phone.main_q, p.d)
			diri_sleep_ms(2)
		}
		phone_run_calls(&g_phone.main_q, p.d)
	})
	return p
}

test_pump_stop :: proc(p: ^Test_Daemon_Pump) {
	sync.atomic_store(&p.stop, true)
	thread.join(p.th)
	thread.destroy(p.th)
	delete(g_phone.main_q)
	g_phone.main_q = nil
	free(p)
}

phone_test_dispatch :: proc(method, target: string, body := "", extra_headers := "") -> Phone_Response {
	r: Phone_Request
	raw := fmt.tprintf("%s %s HTTP/1.1\r\nHost: 127.0.0.1:7380\r\nContent-Length: %d\r\n%s\r\n", method, target, len(body), extra_headers)
	_, _ = phone_parse_head(raw, &r)
	if len(body) > 0 do r.body = transmute([]u8)body
	c: Phone_Conn
	res: Phone_Response
	phone_route(&c, &r, &res)
	return res
}

// GET /api/usage loads cached LiteLLM prices (not leaving g_usage_price_active nil), computes
// real dollar spend and cache savings, and reports unpriced tokens for unlisted models.
@(test)
test_phone_usage_endpoint_loads_prices_and_reports_unpriced :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	dir := scratch("usage-prices")
	defer scratch_end(dir)

	old_home := test_home_save()
	os.set_env("HOME", dir)
	defer {
		test_home_restore(old_home)
		usage_price_table_destroy(&g_usage_prices)
		usage_inc_reset(&g_usage_inc)
	}

	// Seed the LiteLLM price cache so the endpoint loads it without hitting the network.
	diri_dir := fmt.tprintf("%s/.diri-odin", dir)
	_ = os.make_directory_all(diri_dir)
	_ = os.write_entire_file(usage_prices_cache_path(dir), transmute([]u8)string(USAGE_PRICES_FIXTURE))

	// Write a today Claude transcript with one priced turn (1M input + 100k cache read on claude-sonnet-4-6)
	// and one unpriced turn (50k input on an unlisted model).
	now := time.now()
	y, mo, day := time.date(now)
	hr, mn, sc := time.clock_from_time(now)
	ts := fmt.tprintf("%04d-%02d-%02dT%02d:%02d:%02dZ", y, int(mo), day, hr, mn, sc)
	proj_dir := fmt.tprintf("%s/.claude/projects/-w-app", dir)
	_ = os.make_directory_all(proj_dir)
	jsonl := strings.concatenate({
		fmt.tprintf(`{{"type":"assistant","timestamp":"%s","requestId":"r-1","message":{{"id":"m-1","model":"claude-sonnet-4-6","usage":{{"input_tokens":1000000,"cache_read_input_tokens":100000,"output_tokens":0}}}}}}` + "\n", ts),
		fmt.tprintf(`{{"type":"assistant","timestamp":"%s","requestId":"r-2","message":{{"id":"m-2","model":"claude-unlisted-future","usage":{{"input_tokens":50000,"output_tokens":0}}}}}}` + "\n", ts),
	}, context.temp_allocator)
	_ = os.write_entire_file(fmt.tprintf("%s/sess.jsonl", proj_dir), transmute([]u8)jsonl)

	res := phone_test_dispatch("GET", "/api/usage")
	defer delete(res.body)
	testing.expect_value(t, res.status, 200)

	v, err := json.parse(res.body[:], allocator = context.temp_allocator)
	if !testing.expect(t, err == .None, string(res.body[:])) do return
	obj_f64 :: proc(o: json.Object, k: string, def: f64) -> f64 {
		val, ok := o[k]
		if !ok do return def
		#partial switch x in val {
		case json.Float:   return f64(x)
		case json.Integer: return f64(x)
		}
		return def
	}
	root := v.(json.Object)
	today := root["today"].(json.Object)
	// 1M * $3/M + 100k * $0.30/M = $3.03; cache savings = 100k * ($3 - $0.30)/M = $0.27.
	cost := obj_f64(today, "costUsd", 0)
	savings := obj_f64(today, "cacheSavingsUsd", 0)
	testing.expectf(t, abs(cost - 3.03) < 0.001, "expected today cost ~3.03, got %.4f (%s)", cost, string(res.body[:]))
	testing.expectf(t, abs(savings - 0.27) < 0.001, "expected cache savings ~0.27, got %.4f", savings)
	testing.expect_value(t, json_obj_i64(today, "unpricedTokens", 0), i64(50000))
	testing.expect_value(t, json_obj_int(today, "turns", 0), 2)

	// Models sorted descending by cost: priced model first, unpriced model second with unpricedTokens.
	models := root["models"].(json.Array)
	if testing.expect_value(t, len(models), 2) {
		m0 := models[0].(json.Object)
		m1 := models[1].(json.Object)
		testing.expect_value(t, json_obj_str(m0, "name", ""), "claude-sonnet-4-6")
		testing.expectf(t, abs(obj_f64(m0, "costUsd", 0) - 3.03) < 0.001, "m0 cost")
		testing.expect_value(t, json_obj_i64(m0, "unpricedTokens", 0), i64(0))
		testing.expect_value(t, json_obj_str(m1, "name", ""), "claude-unlisted-future")
		testing.expect_value(t, obj_f64(m1, "costUsd", -1), f64(0.0))
		testing.expect_value(t, json_obj_i64(m1, "unpricedTokens", 0), i64(50000))
	}

	// Last day in the 7-day strip reflects today's priced spend.
	days := root["days"].(json.Array)
	if testing.expect_value(t, len(days), 7) {
		last := days[6].(json.Object)
		testing.expectf(t, abs(obj_f64(last, "costUsd", 0) - 3.03) < 0.001, "day cost")
		testing.expect_value(t, json_obj_i64(last, "unpricedTokens", 0), i64(50000))
	}
}

// The answer never waits for a slow price download, and a first list that arrives soon is used.
@(test)
test_phone_usage_answers_during_price_download :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	dir := scratch("usage-slow")
	defer scratch_end(dir)
	old_home := test_home_save()
	os.set_env("HOME", dir)
	@(static) release: bool
	@(static) calls: int
	release, calls = false, 0
	wait_done :: proc() -> bool {
		for _ in 0 ..< 400 {
			if !sync.atomic_load(&g_phone_usage_downloading) do return true
			diri_sleep_ms(25)
		}
		return false
	}
	defer {
		sync.atomic_store(&release, true)
		testing.expect(t, wait_done())
		g_phone_usage_fetch = usage_prices_fetch
		g_usage_prices_last_attempt = 0
		usage_price_table_destroy(&g_usage_prices)
		usage_inc_reset(&g_usage_inc)
		test_home_restore(old_home)
	}
	prices := usage_prices_cache_path(dir)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", dir))

	testing.expect(t, wait_done()) // an earlier test's

	// No list yet: the first one is waited for, so the first answer has prices.
	g_usage_prices_last_attempt = 0
	g_phone_usage_fetch = proc(home: string) -> bool {
		sync.atomic_add(&calls, 1)
		return os.write_entire_file(usage_prices_cache_path(home), transmute([]u8)string(USAGE_PRICES_FIXTURE)) == nil
	}
	res := phone_test_dispatch("GET", "/api/usage")
	testing.expect_value(t, res.status, 200)
	delete(res.body)
	testing.expect(t, wait_done())
	testing.expect_value(t, sync.atomic_load(&calls), 1)
	testing.expect(t, g_usage_prices.count > 0)

	// A list two days old and a download that hangs: both answers come before it ends.
	old := time.time_add(time.now(), -48 * time.Hour)
	testing.expect(t, os.change_times(prices, old, old) == nil)
	g_usage_prices_last_attempt = 0
	g_phone_usage_fetch = proc(home: string) -> bool {
		sync.atomic_add(&calls, 1)
		for _ in 0 ..< 400 {
			if sync.atomic_load(&release) do break
			diri_sleep_ms(25)
		}
		return false
	}
	for _ in 0 ..< 2 {
		res = phone_test_dispatch("GET", "/api/usage")
		testing.expect_value(t, res.status, 200)
		delete(res.body)
		testing.expect(t, sync.atomic_load(&g_phone_usage_downloading), "the answer waited for the download")
	}
	testing.expect(t, g_usage_prices.count > 0)
	sync.atomic_store(&release, true)
	testing.expect(t, wait_done())
	testing.expect_value(t, sync.atomic_load(&calls), 2) // one download for both
}

@(test)
test_phone_history_list_search_and_open :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	dir := scratch("hist")
	defer scratch_end(dir)
	g_phone_data_dir = dir
	defer {
		g_phone_data_dir = ""
		phone_files_reset()
	}

	proj := fmt.tprintf("%s/repo", dir)
	_ = os.make_directory(proj)

	// Seed a search.sqlite with one Claude transcript and FTS body.
	tr_path := fmt.tprintf("%s/claude-t1.jsonl", dir)
	tr_body := fmt.tprintf(
		`{{"type":"user","entrypoint":"sdk-cli","cwd":"%s","message":{{"role":"user","content":"Fix the lantern parser"}}}}` + "\n" +
		`{{"type":"assistant","message":{{"role":"assistant","content":[{{"type":"text","text":"Patched the lantern parser."}}]}}}}` + "\n",
		proj,
	)
	_ = os.write_entire_file(tr_path, transmute([]u8)tr_body)
	db_path := fmt.tprintf("%s/search.sqlite", dir)
	db, ok := search_db_open(db_path)
	testing.expect(t, ok)
	if !ok do return
	now := diri_now_unix()
	_ = sq_run(db, "INSERT INTO sessions(sid, source, cwd, title, title_rank, path, ts, n_prompts) VALUES(?,?,?,?,?,?,?,?)",
		"sid-lantern", SRC_CLAUDE, proj, "Lantern parser", 1, tr_path, now - 120, 1)
	_ = sq_run(db, "INSERT INTO docs(id, kind, key, idx, ts, from_user) VALUES(1, 2, 'sid-lantern', 0, ?, 1)", now - 120)
	_ = sq_run(db, "INSERT INTO fts(rowid, body) VALUES(1, 'Fix the lantern parser')")
	_ = sq_run(db, "INSERT INTO docs(id, kind, key, idx, ts, from_user) VALUES(2, 2, 'sid-lantern', 1, ?, 0)", now - 115)
	_ = sq_run(db, "INSERT INTO fts(rowid, body) VALUES(2, 'Found quicksilver token deep in the logs')")
	search_db_close(db)

	// Seed a daemon with one live archived chat + one closed journal chat.
	d: Daemon
	d.state_path = fmt.tprintf("%s/state.json", dir)
	_ = journal_daemon_boot(&d, fmt.tprintf("%s/journal", dir))
	defer {
		journal_daemon_close(&d)
		store_state_destroy(&d.state)
		for &u in d.closed_undo do store_thread_destroy(&u.thread)
		delete(d.closed_undo)
	}
	append(&d.state.groups, Store_Group{name = strings.clone("repo"), path = strings.clone(proj)})
	live_th := Store_Thread{
		id = strings.clone("t-arch"), kind = .Chat, group_idx = 0,
		title = strings.clone("Archived chat"), cwd = strings.clone(proj),
		model_id = strings.clone(DEFAULT_MODEL_ID), updated_at = now - 60, archived = true,
	}
	append(&live_th.messages, Store_Message{from_user = true, text = strings.clone("check build")})
	append(&d.state.threads, live_th)

	// Record a closed conversation in the journal.
	closed_th := Store_Thread{
		id = strings.clone("t-closed"), kind = .Chat, group_idx = 0,
		title = strings.clone("Closed journal chat"), cwd = strings.clone(proj),
		model_id = strings.clone(DEFAULT_MODEL_ID), updated_at = now - 90,
	}
	append(&closed_th.messages, Store_Message{from_user = true, text = strings.clone("ship the pelican release")})
	journal_daemon_close_record(&d, &closed_th, false)
	store_thread_destroy(&closed_th)

	pump := test_pump_start(&d)
	defer test_pump_stop(pump)

	// 1. Empty query lists all three (live archived, closed journal, on-disk transcript).
	res := phone_test_dispatch("GET", "/api/history")
	defer delete(res.body)
	testing.expect_value(t, res.status, 200)
	v, perr := json.parse(res.body[:], allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	items := v.(json.Object)["items"].(json.Array)
	testing.expect_value(t, len(items), 3)
	found_arch, found_closed, found_tr := false, false, false
	for item in items {
		o := item.(json.Object)
		switch json_obj_str(o, "key", "") {
		case "t-arch":
			found_arch = json_obj_str(o, "action", "") == "unarchive" && json_obj_bool(o, "archived", false)
		case "t-closed":
			found_closed = json_obj_str(o, "action", "") == "reopen" && json_obj_bool(o, "closed", false)
		case "sid-lantern":
			found_tr = json_obj_str(o, "action", "") == "resumeChat" && json_obj_str(o, "altAction", "") == "resumeTerminal"
		}
	}
	testing.expect(t, found_arch && found_closed && found_tr)

	// 2. FTS query finds transcript by message body ("quicksilver").
	qres := phone_test_dispatch("GET", "/api/history?q=quicksilver")
	defer delete(qres.body)
	testing.expect_value(t, qres.status, 200)
	qv, qerr := json.parse(qres.body[:], allocator = context.temp_allocator)
	testing.expect(t, qerr == .None)
	qitems := qv.(json.Object)["items"].(json.Array)
	testing.expect(t, len(qitems) == 1 && json_obj_str(qitems[0].(json.Object), "key", "") == "sid-lantern" && json_obj_str(qitems[0].(json.Object), "section", "") == "inMessages")

	// 3. Opening archived live chat unarchives it and returns SessionRecord.
	ores := phone_test_dispatch("POST", "/api/history/open", `{"key":"t-arch","kind":"chat"}`)
	defer delete(ores.body)
	testing.expect_value(t, ores.status, 200)
	ov, oerr := json.parse(ores.body[:], allocator = context.temp_allocator)
	testing.expect(t, oerr == .None && json_obj_str(ov.(json.Object), "id", "") == "t-arch")
	testing.expect(t, !d.state.threads[store_find_thread(&d.state, "t-arch")].archived)

	// 4. Opening closed journal chat reopens it into daemon state.
	jres := phone_test_dispatch("POST", "/api/history/open", `{"key":"t-closed","kind":"chat"}`)
	defer delete(jres.body)
	testing.expect_value(t, jres.status, 200)
	testing.expect(t, store_find_thread(&d.state, "t-closed") >= 0)

	// 5. Opening on-disk transcript resumes it as a Diri chat thread (and is idempotent).
	tres := phone_test_dispatch("POST", "/api/history/open", `{"key":"sid-lantern","kind":"transcript","mode":"chat"}`)
	defer delete(tres.body)
	testing.expect_value(t, tres.status, 200)
	tv, terr := json.parse(tres.body[:], allocator = context.temp_allocator)
	testing.expect(t, terr == .None)
	resumed_id := json_obj_str(tv.(json.Object), "id", "")
	testing.expect(t, strings.has_prefix(resumed_id, "rs-"))
	ti := store_find_thread(&d.state, resumed_id)
	testing.expect(t, ti >= 0 && d.state.threads[ti].claude_sid == "sid-lantern" && len(d.state.threads[ti].messages) == 2)
	count_before := len(d.state.threads)
	tres2 := phone_test_dispatch("POST", "/api/history/open", `{"key":"sid-lantern","kind":"transcript","mode":"chat"}`)
	defer delete(tres2.body)
	testing.expect_value(t, tres2.status, 200)
	testing.expect_value(t, len(d.state.threads), count_before)
}

@(test)
test_phone_folders_search_and_open :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	dir := scratch("folders")
	defer scratch_end(dir)
	g_phone_data_dir = dir
	defer {
		g_phone_data_dir = ""
		phone_folders_reset()
		phone_files_reset()
	}

	home := strings.trim_right(os.get_env("HOME", context.temp_allocator), "/")
	p1 := fmt.tprintf("%s/alpha-proj", dir)
	p2 := fmt.tprintf("%s/recent-dir", dir)
	p3 := fmt.tprintf("%s/fresh-folder", dir)
	for p in ([?]string{p1, p2, p3}) do _ = os.make_directory(p)

	// Write a folder-index.tsv matching HOME + folder-recents.txt.
	now := diri_now_unix()
	idx_body := fmt.tprintf("diri-folders\t1\t%d\t%s\n1\t1\t0\t%s/fun/dirijor\n0\t1\t255\t%s/notes/sandbox\n", now, home, home, home)
	_ = os.write_entire_file(fmt.tprintf("%s/folder-index.tsv", dir), transmute([]u8)idx_body)
	_ = os.write_entire_file(fmt.tprintf("%s/folder-recents.txt", dir), transmute([]u8)fmt.tprintf("%s\n", p2))

	d: Daemon
	d.state_path = fmt.tprintf("%s/state.json", dir)
	defer store_state_destroy(&d.state)
	append(&d.state.groups, Store_Group{name = strings.clone("alpha-proj"), path = strings.clone(p1)})

	pump := test_pump_start(&d)
	defer test_pump_stop(pump)

	// 1. Empty query returns Projects then Recent.
	res := phone_test_dispatch("GET", "/api/folders")
	defer delete(res.body)
	testing.expect_value(t, res.status, 200)
	v, perr := json.parse(res.body[:], allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	items := v.(json.Object)["items"].(json.Array)
	testing.expect_value(t, len(items), 2)
	testing.expect_value(t, json_obj_str(items[0].(json.Object), "section", ""), "projects")
	testing.expect_value(t, json_obj_str(items[0].(json.Object), "path", ""), p1)
	testing.expect_value(t, json_obj_str(items[1].(json.Object), "section", ""), "recent")
	testing.expect_value(t, json_obj_str(items[1].(json.Object), "path", ""), p2)

	// 2. Fuzzy query matches indexed git repo with highlights and displayPath.
	qres := phone_test_dispatch("GET", "/api/folders?q=drj")
	defer delete(qres.body)
	testing.expect_value(t, qres.status, 200)
	qv, qerr := json.parse(qres.body[:], allocator = context.temp_allocator)
	testing.expect(t, qerr == .None)
	qitems := qv.(json.Object)["items"].(json.Array)
	testing.expect_value(t, len(qitems), 1)
	qo := qitems[0].(json.Object)
	testing.expect_value(t, json_obj_str(qo, "name", ""), "dirijor")
	testing.expect_value(t, json_obj_str(qo, "displayPath", ""), "~/fun/dirijor")
	testing.expect(t, json_obj_bool(qo, "git", false))
	hls, has_hl := qo["highlights"].(json.Array)
	testing.expect(t, has_hl && len(hls) > 0)

	// 3. Opening a fresh folder adds it as a project group and pushes it to recents.
	ores := phone_test_dispatch("POST", "/api/folders/open", fmt.tprintf(`{{"path":"%s"}}`, p3))
	defer delete(ores.body)
	testing.expect_value(t, ores.status, 200)
	ov, oerr := json.parse(ores.body[:], allocator = context.temp_allocator)
	testing.expect(t, oerr == .None)
	testing.expect_value(t, json_obj_str(ov.(json.Object), "path", ""), p3)
	testing.expect_value(t, json_obj_str(ov.(json.Object), "projectID", ""), p3)
	testing.expect_value(t, len(d.state.groups), 2)
	rec_bytes, rerr := os.read_entire_file_from_path(fmt.tprintf("%s/folder-recents.txt", dir), context.temp_allocator)
	testing.expect(t, rerr == nil && strings.has_prefix(string(rec_bytes), p3))

	// 4. Non-existent folder returns 404.
	bad := phone_test_dispatch("POST", "/api/folders/open", fmt.tprintf(`{{"path":"%s/does-not-exist"}}`, dir))
	defer delete(bad.body)
	testing.expect_value(t, bad.status, 404)
}

@(test)
test_phone_messages_meta_stream :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	dir := scratch("meta-stream")
	defer scratch_end(dir)
	tid := "t-meta-stream"
	g_agent_events_dir_override = dir
	defer {
		g_agent_events_dir_override = ""
		agent_events_clear_thread(tid)
		phone_logs_reset()
	}
	agent_events_clear_thread(tid)

	d: Daemon
	defer store_state_destroy(&d.state)
	th := Store_Thread{id = strings.clone(tid), title = strings.clone("Meta test")}
	append(&th.messages, Store_Message{jid = strings.clone("m1"), from_user = false, text = strings.clone("Working on it")})
	append(&d.state.threads, th)

	// 1. Initial tail emits meta even when empty so client reconciles.
	meta: u64 = 0
	frames1, top1, ok1 := phone_messages_tail_for_test(&d, tid, 0, &meta)
	testing.expect(t, ok1)
	testing.expect(t, strings.contains(frames1, "event: meta\n"))
	testing.expect(t, strings.contains(frames1, `"todos":[]`))
	testing.expect(t, strings.contains(frames1, `"plan":null`))

	// 2. Unchanged meta emits nothing on next tick.
	frames2, _, ok2 := phone_messages_tail_for_test(&d, tid, top1, &meta)
	testing.expect(t, ok2)
	testing.expect_value(t, frames2, "")

	// 3. Adding todos + plan emits a fresh event: meta frame.
	todos := make([dynamic]Agent_Todo, 0, 2, context.temp_allocator)
	append(&todos, Agent_Todo{text = "Inspect API", status = .Completed})
	append(&todos, Agent_Todo{text = "Build sheet", active_form = "Building sheet", status = .In_Progress})
	evs := [2]Agent_Event{
		{kind = .Todos, todos = todos},
		{kind = .Plan, tool_use_id = "tu-1", plan = "# Ship plan\n\n- Step one"},
	}
	agent_events_apply(tid, evs[:])

	frames3, _, ok3 := phone_messages_tail_for_test(&d, tid, top1, &meta)
	testing.expect(t, ok3)
	testing.expect(t, strings.contains(frames3, "event: meta\n"))
	testing.expect(t, strings.contains(frames3, `"activeForm":"Building sheet"`))
	testing.expect(t, strings.contains(frames3, `"plan":"# Ship plan\n\n- Step one"`))

	// 4. Clearing the plan emits event: meta with plan:null while preserving todos.
	agent_events_clear_plan(tid)
	frames4, _, ok4 := phone_messages_tail_for_test(&d, tid, top1, &meta)
	testing.expect(t, ok4)
	testing.expect(t, strings.contains(frames4, "event: meta\n"))
	testing.expect(t, strings.contains(frames4, `"plan":null`))
	testing.expect(t, strings.contains(frames4, `"Inspect API"`))
}

// The daemon can start before the app has written its first model list.
@(test)
test_phone_models_follow_app_cache :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	dir := scratch("models")
	defer scratch_end(dir)
	prev_dir := g_phone_data_dir
	g_phone_data_dir = dir
	defer {
		g_phone_data_dir = prev_dir
		phone_files_reset()
	}
	d: Daemon
	d.state_path = fmt.tprintf("%s/state.json", dir)
	defer store_state_destroy(&d.state)
	append(&d.state.groups, Store_Group{name = strings.clone("repo"), path = strings.clone(dir)})
	append(&d.state.threads, Store_Thread{id = strings.clone("t-models"), model_id = strings.clone("gpt-old")})
	pump := test_pump_start(&d)
	defer test_pump_stop(pump)
	empty: Model_Bank
	testing.expect(t, phone_on_main(&empty, proc(_: ^Daemon, b: ^Model_Bank) {models_bank_publish(b)}))
	get :: proc(t: ^testing.T, want: string) -> ^Model_Bank {
		res := phone_test_dispatch("GET", "/api/models")
		defer delete(res.body)
		testing.expect_value(t, res.status, 200)
		testing.expect(t, strings.contains(string(res.body[:]), want), want)
		bank: ^Model_Bank
		testing.expect(t, phone_on_main(&bank, proc(_: ^Daemon, out: ^^Model_Bank) {out^ = models_bank_published()}))
		return bank
	}
	path := fmt.tprintf("%s/model-cache.json", dir)
	_ = get(t, `"models":[]`)
	text := `{"version":2,"providers":{"codex":{"status":"ok","models":[{"id":"gpt-new","label":"New","listed":true}]}}}`
	testing.expect(t, os.write_entire_file(path, transmute([]u8)text) == nil)
	bank := get(t, `"id":"gpt-new"`)
	testing.expect(t, get(t, `"available":true`) == bank, "an unchanged cache keeps the same bank")
	res := phone_test_dispatch("POST", "/api/session/t-models/model", `{"model":"gpt-new"}`)
	defer delete(res.body)
	testing.expect_value(t, res.status, 200)
	testing.expect_value(t, d.state.threads[0].model_id, "gpt-new")

	testing.expect(t, os.write_entire_file(path, transmute([]u8)string("{")) == nil)
	testing.expect(t, get(t, `"id":"gpt-new"`) == bank, "invalid cache keeps the last good list")
	text = `{"version":2,"providers":{"codex":{"status":"unavailable","models":[]}}}`
	testing.expect(t, os.write_entire_file(path, transmute([]u8)text) == nil)
	_ = get(t, `"models":[]`)
}

@(test)
test_phone_chat_model_effort :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	dir := scratch("model-effort")
	defer scratch_end(dir)
	g_phone_data_dir = dir
	prev_bank := models_bank_published()
	per: [Agent_Provider][dynamic]Model_Entry
	for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 4, context.temp_allocator)
	append(&per[.Claude], Model_Entry{
		id      = "claude-opus-5-5",
		label   = "Opus 5.5",
		short   = "Opus",
		provider = .Claude,
		listed  = true,
		efforts = {.Low, .Medium, .High, .Max},
		default_effort = .Medium,
	})
	status: [Agent_Provider]Model_Provider_Status
	test_bank := model_bank_build(&per, status, 1, context.temp_allocator)
	models_bank_publish(test_bank)
	sync.atomic_store(&g_model_bank_threads, test_bank) // the phone server's thread reads it too
	effort_select(.Claude, .Default)
	defer {
		models_bank_publish(prev_bank)
		sync.atomic_store(&g_model_bank_threads, nil)
		effort_select(.Claude, .Default)
		g_phone_data_dir = ""
		phone_files_reset()
	}

	mid := "claude-opus-5-5"
	d: Daemon
	d.state_path = fmt.tprintf("%s/state.json", dir)
	defer store_state_destroy(&d.state)
	append(&d.state.groups, Store_Group{name = strings.clone("repo"), path = strings.clone(dir)})
	append(&d.state.threads, Store_Thread{
		id        = strings.clone("t-eff"),
		title     = strings.clone("Effort test"),
		model_id  = strings.clone(mid),
		cwd       = strings.clone(dir),
		group_idx = 0,
	})
	append(&d.state.threads, Store_Thread{id = strings.clone("t-eff-2"), model_id = strings.clone(mid), group_idx = 0})

	pump := test_pump_start(&d)
	defer test_pump_stop(pump)

	res := phone_test_dispatch("POST", "/api/session/t-eff/model", fmt.tprintf(`{{"model":"%s","effort":"high"}}`, mid))
	defer delete(res.body)
	testing.expect_value(t, res.status, 200)

	// It is this chat's: another one, and what a new chat starts with, stay as they were.
	opus := model_spec_by_id(mid)
	testing.expect_value(t, chat_effort(&d.state.threads[0], opus), Effort_Level.High)
	testing.expect_value(t, chat_effort(&d.state.threads[1], opus), Effort_Level.Default)
	testing.expect_value(t, effort_for_spec(opus), Effort_Level.Default)

	// Invalid effort is rejected with 400.
	bad := phone_test_dispatch("POST", "/api/session/t-eff/model", fmt.tprintf(`{{"model":"%s","effort":"bogus"}}`, mid))
	defer delete(bad.body)
	testing.expect_value(t, bad.status, 400)

	// Resetting to default clears the override.
	res2 := phone_test_dispatch("POST", "/api/session/t-eff/model", fmt.tprintf(`{{"model":"%s","effort":"default"}}`, mid))
	defer delete(res2.body)
	testing.expect_value(t, res2.status, 200)

	testing.expect_value(t, chat_effort(&d.state.threads[0], opus), Effort_Level.Default)
}

@(test)
test_phone_triage_subagents_and_usage :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	dir := scratch("triage-sub-usage")
	defer scratch_end(dir)
	g_phone_data_dir = dir
	defer {
		g_phone_data_dir = ""
		phone_files_reset()
		phone_logs_reset()
	}

	d: Daemon
	d.state_path = fmt.tprintf("%s/state.json", dir)
	defer store_state_destroy(&d.state)
	append(&d.state.groups, Store_Group{name = strings.clone("repo"), path = strings.clone(dir)})
	th := Store_Thread{
		id        = strings.clone("t-tri"),
		title     = strings.clone("Old title"),
		model_id  = strings.clone(DEFAULT_MODEL_ID),
		cwd       = strings.clone(dir),
		group_idx = 0,
	}
	msg := Store_Message{jid = strings.clone("m1"), from_user = false, text = strings.clone("Delegated.")}
	append(&msg.steps, strings.clone(subagent_make_record('S', {"sub-1", "100", "0", "Explore", "Inspect auth"}, context.temp_allocator)))
	append(&msg.steps, strings.clone(subagent_make_record('C', {"sub-1", "", "Read auth.odin"}, context.temp_allocator)))
	append(&msg.steps, strings.clone(subagent_make_record('R', {"sub-1", "done", "1420", "Auth looks solid."}, context.temp_allocator)))
	append(&th.messages, msg)
	append(&th.tool_approvals, Tool_Approval{
		id           = strings.clone("ap-rich"),
		tool         = strings.clone("Edit"),
		title        = strings.clone("Edit auth.odin"),
		detail       = strings.clone("+2 −1"),
		preview      = strings.clone("-old\n+new"),
		preview_path = strings.clone("src/auth.odin"),
		created_at   = diri_now_unix(),
	})
	append(&d.state.threads, th)

	// 1. Subagent steps & report serialize onto the parent 'S' step.
	page_json, ok_page := phone_messages_page_json(&d, "t-tri")
	testing.expect(t, ok_page)
	testing.expect(t, strings.contains(page_json, `"kind":"subagent"`))
	testing.expect(t, strings.contains(page_json, `"Read auth.odin"`))
	testing.expect(t, strings.contains(page_json, `"Auth looks solid."`))

	pump := test_pump_start(&d)
	defer test_pump_stop(pump)

	// 2. Sessions include rich approval preview + permMode (unset resolves to the Full access default).
	sres := phone_test_dispatch("GET", "/api/sessions")
	defer delete(sres.body)
	testing.expect_value(t, sres.status, 200)
	testing.expect(t, strings.contains(string(sres.body[:]), `"previewPath":"src/auth.odin"`))
	testing.expect(t, strings.contains(string(sres.body[:]), fmt.tprintf(`"permMode":"%s"`, perm_mode_wire(PERM_MODE_DEFAULT))))

	// 3. Pin, rename, permission mode, snooze, wake, unread endpoints.
	for tc in ([?]struct{path, body: string}{
		{"/api/session/t-tri/pin", `{"pinned":true}`},
		{"/api/session/t-tri/rename", `{"title":"Renamed chat"}`},
		{"/api/session/t-tri/permission", `{"mode":"ask"}`},
		{"/api/session/t-tri/unread", `{}`},
		{"/api/session/t-tri/snooze", fmt.tprintf(`{{"until":%d}}`, diri_now_unix() + 3600)},
		{"/api/session/t-tri/snooze", `{"until":0}`},
	}) {
		r := phone_test_dispatch("POST", tc.path, tc.body)
		defer delete(r.body)
		testing.expect_value(t, r.status, 200)
	}
	testing.expect(t, d.state.threads[0].pinned)
	testing.expect_value(t, d.state.threads[0].title, "Renamed chat")
	testing.expect_value(t, d.state.threads[0].perm_mode, Perm_Mode.Ask)

	// 4. Usage JSON serialization.
	var_u: Usage_Today_Summary
	today_idx := USAGE_HISTORY_DAYS - 1
	var_u.days[today_idx].day_unix = diri_now_unix()
	var_u.days[today_idx].by_provider[.Claude] = Usage_Bucket{input_tokens = 12000, output_tokens = 3000, cost_usd = 1.25, turns = 4}
	uj := phone_usage_json(&var_u)
	testing.expect(t, strings.contains(uj, `"costUsd":1.2500`))
	testing.expect(t, strings.contains(uj, `"Claude Code"`))
}

// A prompt sent beside other panes ends in a <side-panes> block for the agent: the phone gets the
// person's own words, and from them can tell a message that is only pictures.
@(test)
test_phone_messages_leave_out_side_panes :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	dir := scratch("side-panes")
	defer scratch_end(dir)
	g_phone_data_dir = dir
	defer {
		g_phone_data_dir = ""
		phone_files_reset()
		phone_logs_reset()
	}
	side :: "\n\n<side-panes>\nOpen beside this chat (diri_whoami reads more):\n- Chat (right): \"Release notes\", session io-b\n</side-panes>"
	d: Daemon
	d.state_path = fmt.tprintf("%s/state.json", dir)
	defer store_state_destroy(&d.state)
	th := Store_Thread{id = strings.clone("t-side"), title = strings.clone("Side"), model_id = strings.clone(DEFAULT_MODEL_ID), cwd = strings.clone(dir)}
	sent := Store_Message{jid = strings.clone("m1"), from_user = true, text = strings.clone("[Image 1]" + side)}
	append(&sent.attachments, strings.clone("/x/a.png"))
	append(&th.messages, sent)
	append(&th.messages, Store_Message{jid = strings.clone("m2"), text = strings.clone("The tag is" + side)}) // a reply is shown as written
	append(&th.queued, Queued_Message{id = strings.clone("q1"), prompt = strings.clone("And this" + side)})
	append(&d.state.threads, th)

	page, ok := phone_messages_page_json(&d, "t-side")
	testing.expect(t, ok)
	testing.expect(t, strings.contains(page, `"role":"user","text":"[Image 1]"`), page)
	testing.expect(t, strings.contains(page, `"role":"user","text":"And this"`), page)
	testing.expect_value(t, strings.count(page, "Open beside this chat"), 1)

	pump := test_pump_start(&d)
	defer test_pump_stop(pump)
	res := phone_test_dispatch("GET", "/api/session/t-side/transcript")
	defer delete(res.body)
	testing.expect_value(t, res.status, 200)
	testing.expect(t, strings.contains(string(res.body[:]), `{"role":"user","text":"[Image 1]"`), string(res.body[:]))
}

@(test)
test_phone_steer_queued_edit_and_speed :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	dir := scratch("steer-queue")
	defer scratch_end(dir)
	g_phone_data_dir = dir
	defer {
		g_phone_data_dir = ""
		phone_files_reset()
		phone_logs_reset()
	}

	d: Daemon
	d.state_path = fmt.tprintf("%s/state.json", dir)
	defer store_state_destroy(&d.state)
	append(&d.state.groups, Store_Group{name = strings.clone("repo"), path = strings.clone(dir)})
	th := Store_Thread{
		id        = strings.clone("t-st"),
		title     = strings.clone("Steer test"),
		model_id  = strings.clone(DEFAULT_MODEL_ID),
		cwd       = strings.clone(dir),
		group_idx = 0,
		running   = true,
		steer_ok  = true,
		live_from = -1,
	}
	append(&th.queued, Queued_Message{id = strings.clone("q-1"), jid = strings.clone("j-q1"), prompt = strings.clone("First queued")})
	append(&th.queued, Queued_Message{id = strings.clone("q-2"), jid = strings.clone("j-q2"), prompt = strings.clone("Second queued")})
	append(&d.state.threads, th)

	pump := test_pump_start(&d)
	defer test_pump_stop(pump)

	// 1. Sessions expose steerOk; messages expose queued steer state.
	sres := phone_test_dispatch("GET", "/api/sessions")
	defer delete(sres.body)
	testing.expect_value(t, sres.status, 200)
	testing.expect(t, strings.contains(string(sres.body[:]), `"steerOk":true`), string(sres.body[:]))

	// 2. Edit a queued message preserves place and updates text.
	eres := phone_test_dispatch("POST", "/api/session/t-st/edit-queued", `{"messageId":"j-q1","text":"Updated first"}`)
	defer delete(eres.body)
	testing.expect_value(t, eres.status, 200)
	testing.expect_value(t, d.state.threads[0].queued[0].prompt, "Updated first")

	// 3. Steer a queued message marks it steer=true (since fake daemon has no live stdin job).
	// Make it running with background work so daemon_pop_and_launch_queued keeps it as Next (steer=true).
	d.state.threads[0].background = true
	d.state.threads[0].steer_ok = false
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-st"), drain_only = true})
	defer {
		for &j in d.jobs do delete(j.thread_id)
		delete(d.jobs)
	}
	stres := phone_test_dispatch("POST", "/api/session/t-st/steer", `{"messageId":"j-q2"}`)
	defer delete(stres.body)
	testing.expect_value(t, stres.status, 200)
	testing.expect(t, d.state.threads[0].queued[0].id == "q-2" && d.state.threads[0].queued[0].steer, "q-2 promoted to Next steer slot")

	page, ok := phone_messages_page_json(&d, "t-st")
	testing.expect(t, ok)
	testing.expect(t, strings.contains(page, `"steer":true`), page)

	// 4. Rejects unknown mode on /send.
	bad_mode := phone_test_dispatch("POST", "/api/session/t-st/send", `{"text":"hi","mode":"bogus"}`)
	defer delete(bad_mode.body)
	testing.expect_value(t, bad_mode.status, 400)

	// 5. Speed setting via /model updates thread speed.
	spres := phone_test_dispatch("POST", "/api/session/t-st/model", fmt.tprintf(`{{"model":"%s","speed":"priority"}}`, DEFAULT_MODEL_ID))
	defer delete(spres.body)
	testing.expect_value(t, spres.status, 200)
	testing.expect_value(t, d.state.threads[0].speed, "priority")
}

@(test)
test_phone_files_media_and_range :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	dir := scratch("files-media")
	defer scratch_end(dir)
	g_phone_data_dir = dir
	defer {
		g_phone_data_dir = ""
		phone_files_reset()
		phone_logs_reset()
	}

	_ = os.make_directory_all(fmt.tprintf("%s/out", dir))
	html_path := fmt.tprintf("%s/out/report.html", dir)
	mp4_path := fmt.tprintf("%s/out/demo.mp4", dir)
	code_path := fmt.tprintf("%s/main.swift", dir)
	_ = os.write_entire_file(html_path, transmute([]u8)string("<!doctype html><h1>Hello</h1>"))
	mp4_bytes := [32]u8{0, 0, 0, 24, 'f', 't', 'y', 'p', 'i', 's', 'o', 'm', 0, 0, 2, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	_ = os.write_entire_file(mp4_path, mp4_bytes[:])
	_ = os.write_entire_file(code_path, transmute([]u8)string("print(\"hi\")\n"))

	d: Daemon
	d.state_path = fmt.tprintf("%s/state.json", dir)
	defer store_state_destroy(&d.state)
	append(&d.state.groups, Store_Group{name = strings.clone("repo"), path = strings.clone(dir)})
	append(&d.state.threads, Store_Thread{
		id        = strings.clone("t-fl"),
		title     = strings.clone("Files test"),
		model_id  = strings.clone(DEFAULT_MODEL_ID),
		cwd       = strings.clone(dir),
		group_idx = 0,
	})

	pump := test_pump_start(&d)
	defer test_pump_stop(pump)

	// 1. List workspace files & filter.
	lres := phone_test_dispatch("GET", "/api/session/t-fl/files")
	defer delete(lres.body)
	testing.expect_value(t, lres.status, 200)
	testing.expect(t, strings.contains(string(lres.body[:]), `"out/report.html"`), string(lres.body[:]))
	testing.expect(t, strings.contains(string(lres.body[:]), `"kind":"video"`), string(lres.body[:]))

	fres := phone_test_dispatch("GET", "/api/session/t-fl/files?q=report")
	defer delete(fres.body)
	testing.expect_value(t, fres.status, 200)
	testing.expect(t, strings.contains(string(fres.body[:]), `"out/report.html"`))
	testing.expect(t, !strings.contains(string(fres.body[:]), `"main.swift"`))

	// 2. Serve HTML file with text/html MIME.
	hres := phone_test_dispatch("GET", "/api/session/t-fl/file?path=out/report.html")
	defer delete(hres.body)
	testing.expect_value(t, hres.status, 200)
	testing.expect(t, strings.has_prefix(hres.ctype, "text/html"), hres.ctype)
	testing.expect_value(t, string(hres.body[:]), "<!doctype html><h1>Hello</h1>")

	// 3. Serve MP4 with Range header -> 206 Partial Content.
	rres := phone_test_dispatch("GET", "/api/session/t-fl/file?path=out/demo.mp4", "", "Range: bytes=4-11\r\n")
	defer delete(rres.body)
	testing.expect_value(t, rres.status, 206)
	testing.expect_value(t, rres.ctype, "video/mp4")
	testing.expect(t, strings.contains(rres.extra, "Content-Range: bytes 4-11/32"), rres.extra)
	testing.expect_value(t, string(rres.body[:]), "ftypisom")

	// 4. Out-of-bounds range -> 416.
	bad_r := phone_test_dispatch("GET", "/api/session/t-fl/file?path=out/demo.mp4", "", "Range: bytes=999-1000\r\n")
	defer delete(bad_r.body)
	testing.expect_value(t, bad_r.status, 416)

	// 5. File info probe.
	ires := phone_test_dispatch("GET", "/api/session/t-fl/file/info?path=out/demo.mp4")
	defer delete(ires.body)
	testing.expect_value(t, ires.status, 200)
	testing.expect(t, strings.contains(string(ires.body[:]), `"kind":"video"`))
	testing.expect(t, strings.contains(string(ires.body[:]), `"size":32`))

	// 6. A video written over the old one, as long as it, has another ETag; the same file keeps its own.
	etag :: proc(extra: string) -> string {
		at := strings.index(extra, "ETag: ")
		return at < 0 ? "" : extra[at:][:strings.index(extra[at:], "\r\n")]
	}
	demo := fmt.tprintf("%s/out/demo.mp4", dir)
	probe :: proc() -> Phone_Response {return phone_test_dispatch("GET", "/api/session/t-fl/file?path=out/demo.mp4", "", "Range: bytes=0-0\r\n")}
	one := probe()
	defer delete(one.body)
	testing.expect_value(t, one.status, 206)
	testing.expect(t, len(etag(one.extra)) > 0, one.extra)
	same := probe()
	defer delete(same.body)
	testing.expect_value(t, etag(same.extra), etag(one.extra))
	bytes, rerr := os.read_entire_file(demo, context.temp_allocator)
	testing.expect(t, rerr == nil)
	time.sleep(5 * time.Millisecond)
	testing.expect(t, os.write_entire_file(demo, bytes) == nil)
	two := probe()
	defer delete(two.body)
	testing.expect(t, etag(two.extra) != etag(one.extra), two.extra)

	// Asking works for a file too large to answer in one piece.
	testing.expect(t, os.write_entire_file(demo, make([]u8, int(PHONE_FILE_INLINE_MAX) + 1, context.temp_allocator)) == nil)
	big := probe()
	defer delete(big.body)
	testing.expect_value(t, big.status, 206)
	testing.expect_value(t, len(big.body), 1)
}

// A bare name in a reply is looked for in the folders the chat names with it, not only in the chat's own.
@(test)
test_phone_file_in_a_folder_named_beside_it :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	dir := scratch("files-beside")
	defer scratch_end(dir)
	g_phone_data_dir = dir
	defer {
		g_phone_data_dir = ""
		phone_files_reset()
		phone_logs_reset()
	}
	put :: proc(dir, rel: string) {
		full := fmt.tprintf("%s/%s", dir, rel)
		_ = os.make_directory_all(full[:strings.last_index_byte(full, '/')])
		_ = os.write_entire_file(full, transmute([]u8)rel)
	}
	for f in ([]string{"work/here.png", "lab/final/one.png", "lab/v1/same.png", "lab/v2/same.png", "lab/My Shots/s.png", "lab/whole/a.png", "lab/whole/b.png", "lab/asked/z.png", "lab/unnamed/lost.png", "lab/line/m.odin", "lab/line/n.odin"}) do put(dir, f)

	d: Daemon
	d.state_path = fmt.tprintf("%s/state.json", dir)
	defer store_state_destroy(&d.state)
	append(&d.state.groups, Store_Group{name = strings.clone("repo"), path = strings.clone(dir)})
	append(&d.state.threads, Store_Thread{
		id        = strings.clone("t-fb"),
		title     = strings.clone("Files beside"),
		model_id  = strings.clone(DEFAULT_MODEL_ID),
		cwd       = fmt.aprintf("%s/work", dir),
		group_idx = 0,
	})
	say :: proc(d: ^Daemon, user: bool, id, text: string) {
		append(&d.state.threads[0].messages, Store_Message{from_user = user, jid = strings.clone(id), model_id = strings.clone(DEFAULT_MODEL_ID), text = strings.clone(text)})
	}
	say(&d, false, "a1", fmt.tprintf("Files are in `%s/lab/final/`:\n\n- `one.png`\n- `here.png`\n- `gone.png`", dir))
	say(&d, false, "a2", fmt.tprintf("First try, in **%s/lab/v1**: `same.png`", dir))
	say(&d, false, "a3", fmt.tprintf("Second try, in [v2](%s/lab/v2/): `same.png`", dir))
	say(&d, false, "a4", fmt.tprintf("In `%s/lab/My Shots`: s.png", dir))
	say(&d, false, "a5", fmt.tprintf("%s/lab/whole/a.png and b.png, then %s/lab/line/m.odin:3 and `n.odin`", dir, dir))
	say(&d, true, "u6", "Save it to ../lab/asked please")
	say(&d, false, "a6", "Saved `z.png`. Nothing in `lost.png`.")

	pump := test_pump_start(&d)
	defer test_pump_stop(pump)

	Case :: struct {
		query, want: string, // want "" = not found
	}
	for c in ([]Case{
		{"one.png", "lab/final/one.png"},
		{"here.png", "work/here.png"}, // the chat's own folder first
		{"same.png", "lab/v2/same.png"}, // an app that doesn't say which message: the newest
		{"same.png&message=a2", "lab/v1/same.png"},
		{"same.png&message=a3", "lab/v2/same.png"},
		{"same.png&message=nope", "lab/v2/same.png"},
		{"s.png", "lab/My Shots/s.png"},
		{"b.png", "lab/whole/b.png"}, // beside a file named whole
		{"n.odin", "lab/line/n.odin"},
		{"z.png", "lab/asked/z.png"}, // the prompt named the folder
		{"gone.png", ""},
		{"lost.png", ""}, // on disk, but in no folder the chat names
	}) {
		res := phone_test_dispatch("GET", fmt.tprintf("/api/session/t-fb/file?path=%s", c.query))
		defer delete(res.body)
		if len(c.want) > 0 {
			testing.expectf(t, res.status == 200 && string(res.body[:]) == c.want, "%s -> %d %s", c.query, res.status, string(res.body[:]))
		} else {
			testing.expectf(t, res.status == 404 && strings.contains(string(res.body[:]), "/work and the folders named with it in the chat."), "%s -> %d %s", c.query, res.status, string(res.body[:]))
		}
	}
	abs := phone_test_dispatch("GET", fmt.tprintf("/api/session/t-fb/file/info?path=%s/lab/none.png", dir))
	defer delete(abs.body)
	testing.expect(t, abs.status == 404 && strings.contains(string(abs.body[:]), "There is no file at that path."), string(abs.body[:]))
	info := phone_test_dispatch("GET", "/api/session/t-fb/file/info?path=same.png&message=a2")
	defer delete(info.body)
	testing.expect(t, strings.contains(string(info.body[:]), "lab/v1/same.png"), string(info.body[:]))
}

// Closing a terminal through POST /api/session/<id>/kill removes it before replying, both when the
// desktop app closes it via term_meta and when the desktop app is connected yet fails to drop it.
@(test)
test_phone_kill_terminal_does_not_reappear :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		sync.mutex_guard(&g_phone_test_mu)
		sync.mutex_lock(&g_dterm_test_mu)
		defer sync.mutex_unlock(&g_dterm_test_mu)
		dir := scratch("term-kill")
		defer scratch_end(dir)
		g_phone_data_dir = dir
		defer {
			g_phone_data_dir = ""
			phone_files_reset()
			phone_logs_reset()
		}

		sock := fmt.tprintf("%s/d.sock", dir)
		if !testing.expect(t, dterm_service_start(sock, ""), "dterm service") do return
		defer dterm_service_stop(true)
		tsock := dterm_sock_path(sock)
		defer delete(tsock)

		was_started := sync.atomic_exchange(&g_phone.started, true)
		defer {
			sync.atomic_store(&g_phone.started, was_started)
			delete(g_phone.term_q)
			g_phone.term_q = nil
			prev_al := context.allocator
			context.allocator = runtime.default_allocator()
			phone_dterm_settle()
			context.allocator = prev_al
		}

		d: Daemon
		d.state_path = fmt.tprintf("%s/state.json", dir)
		defer store_state_destroy(&d.state)
		sv: [2]posix.FD
		testing.expect_value(t, posix.socketpair(.UNIX, .STREAM, .IP, &sv), posix.result.OK)
		defer {
			posix.close(sv[0])
			posix.close(sv[1])
		}
		diri_fd_set_blocking(i32(sv[0]), 0)
		diri_fd_set_blocking(i32(sv[1]), 0)
		append(&d.clients, Daemon_Client_Conn{fd = i32(sv[0]), is_app = true})
		defer delete(d.clients)

		pump := test_pump_start(&d)
		defer test_pump_stop(pump)

		spawn_one :: proc(id, dir: string) -> bool {
			Arg :: struct {id, dir: string, ok: bool}
			a := Arg{id = id, dir = dir}
			reached := phone_on_term(&a, proc(_: ^Daemon, a: ^Arg) {
				tr, _ := dterm_int_create(a.id, .Shell, a.dir, `{"title":"Shell"}`, 80, 24)
				a.ok = tr != nil
				if a.ok do phone_term_changed(tr)
			})
			if !reached || !a.ok do return false
			for _ in 0 ..< 40 {
				for row in phone_term_rows() do if row.id == id do return true
				diri_sleep_ms(10)
			}
			return false
		}

		// Case 1: Desktop app is connected and marks the unattached terminal closed via term_meta.
		id1 := "dt1111111111111111"
		if !testing.expect(t, spawn_one(id1, dir), "term 1 listed") do return
		Responder :: struct {
			fd:    i32,
			tsock: string,
			id:    string,
		}
		resp := new(Responder)
		resp^ = {fd = i32(sv[1]), tsock = tsock, id = id1}
		th := thread.create_and_start_with_data(resp, proc(raw: rawptr) {
			r := (^Responder)(raw)
			buf: [1024]u8
			for _ in 0 ..< 50 {
				n := diri_fd_read_nonblock(r.fd, &buf[0], i32(len(buf)))
				if n > 0 {
					_ = dterm_request(r.tsock, fmt.tprintf(`{{"op":"term_meta","id":"%s","closed":true}}`, r.id), context.temp_allocator)
					return
				}
				diri_sleep_ms(5)
			}
		})
		defer {
			thread.join(th)
			thread.destroy(th)
			free(resp)
		}

		k1 := phone_test_dispatch("POST", fmt.tprintf("/api/session/%s/kill", id1))
		defer delete(k1.body)
		testing.expect_value(t, k1.status, 200)
		s1 := phone_test_dispatch("GET", "/api/sessions")
		defer delete(s1.body)
		testing.expect_value(t, s1.status, 200)
		testing.expect(t, !strings.contains(string(s1.body[:]), id1), "closed terminal must not reappear on immediate refresh")

		// Case 2: Desktop app is connected but never closes the terminal -> daemon fallback closes it.
		id2 := "dt2222222222222222"
		if !testing.expect(t, spawn_one(id2, dir), "term 2 listed") do return
		k2 := phone_test_dispatch("POST", fmt.tprintf("/api/session/%s/kill", id2))
		defer delete(k2.body)
		testing.expect_value(t, k2.status, 200)
		s2 := phone_test_dispatch("GET", "/api/sessions")
		defer delete(s2.body)
		testing.expect_value(t, s2.status, 200)
		testing.expect(t, !strings.contains(string(s2.body[:]), id2), "fallback closes terminal when app ignores close")
	}
}

@(private = "file")
phone_skills_cmd_reset :: proc() {
	context.allocator = runtime.heap_allocator()
	sync.mutex_guard(&g_cmd_daemon.mu)
	for &e in g_cmd_daemon.entries {
		delete(e.agent)
		delete(e.cwd)
		cmd_items_destroy(&e.items)
	}
	clear(&g_cmd_daemon.entries)
	for s in g_cmd_daemon.terminal do delete(s)
	clear(&g_cmd_daemon.terminal)
}

@(private = "file")
phone_skills_cmd_seed_claude :: proc(cwd: string) {
	context.allocator = runtime.heap_allocator()
	sync.mutex_guard(&g_cmd_daemon.mu)
	cached := make([dynamic]Agent_Command, 0, 3)
	append(&cached, Agent_Command{
		name    = strings.clone("compact"),
		desc    = strings.clone("Compact context"),
		builtin = true,
	})
	append(&cached, Agent_Command{
		name    = strings.clone("model"),
		desc    = strings.clone("Hidden builtin"),
		builtin = true,
	})
	append(&cached, Agent_Command{
		name  = strings.clone("deploy"),
		desc  = strings.clone("Ship a release"),
		skill = true,
	})
	_ = cmd_cache_put(&g_cmd_daemon, "claude", cwd, cached, true)
}

@(private = "file")
phone_skills_test_write :: proc(path, body: string) {
	if sl := strings.last_index_byte(path, '/'); sl > 0 do _ = os.make_directory_all(path[:sl])
	_ = os.write_entire_file(path, transmute([]u8)body)
}

@(private = "file")
phone_skills_test_script :: proc(path, dir, body: string) {
	text, _ := strings.replace_all(body, "@D@", dir, context.temp_allocator)
	_ = os.write_entire_file(path, transmute([]u8)text)
	_ = os.chmod(path, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
}

@(private = "file")
phone_skills_test_read :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return ""
	return string(data)
}

@(private = "file")
phone_skills_test_pump :: proc(d: ^Daemon, timeout_ms: int = 30_000) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < f64(timeout_ms) {
		ji := 0
		for ji < len(d.jobs) {
			daemon_drain_job_pipes(d, &d.jobs[ji])
			if !d.jobs[ji].exited {
				ec: i32 = 0
				if diri_proc_wait_nonblock(d.jobs[ji].pid, &ec) != 0 {
					d.jobs[ji].exited = true
					d.jobs[ji].exit_code = ec
					daemon_drain_job_pipes(d, &d.jobs[ji])
				}
			}
			if d.jobs[ji].exited && d.jobs[ji].stdout_fd < 0 {
				_ = daemon_finish_job(d, &d.jobs[ji])
				daemon_job_destroy(&d.jobs[ji])
				ordered_remove(&d.jobs, ji)
			} else {
				ji += 1
			}
		}
		if len(d.jobs) == 0 do return true
		time.sleep(5 * time.Millisecond)
	}
	return false
}

@(private = "file")
phone_skills_test_cleanup :: proc(d: ^Daemon) {
	for &j in d.jobs {
		if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
		daemon_job_destroy(&j)
	}
	delete(d.jobs)
	delete(d.reap_pids)
	store_state_destroy(&d.state)
}

@(test)
test_phone_skills_discovery_and_expand :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	dir := scratch("skills")
	defer scratch_end(dir)
	g_phone_data_dir = dir

	prev_home := strings.clone(os.get_env("HOME", context.temp_allocator), context.temp_allocator)
	prev_claude := strings.clone(os.get_env("CLAUDE_CONFIG_DIR", context.temp_allocator), context.temp_allocator)
	prev_codex := strings.clone(os.get_env("CODEX_HOME", context.temp_allocator), context.temp_allocator)
	fake_home := fmt.tprintf("%s/home", dir)
	proj := fmt.tprintf("%s/repo", fake_home)
	_ = os.make_directory_all(fmt.tprintf("%s/.git", proj))
	_ = os.set_env("HOME", fake_home)
	_ = os.unset_env("CLAUDE_CONFIG_DIR")
	_ = os.unset_env("CODEX_HOME")

	phone_skills_cmd_reset()
	plugin_agents_forget()
	defer {
		if len(prev_home) > 0 do _ = os.set_env("HOME", prev_home)
		else do _ = os.unset_env("HOME")
		if len(prev_claude) > 0 do _ = os.set_env("CLAUDE_CONFIG_DIR", prev_claude)
		else do _ = os.unset_env("CLAUDE_CONFIG_DIR")
		if len(prev_codex) > 0 do _ = os.set_env("CODEX_HOME", prev_codex)
		else do _ = os.unset_env("CODEX_HOME")
		phone_skills_cmd_reset()
		plugin_agents_forget()
		g_phone_data_dir = ""
		phone_files_reset()
		phone_logs_reset()
	}

	// Seed project + user skills and slash commands (never touches real HOME).
	phone_skills_test_write(
		fmt.tprintf("%s/.claude/skills/deploy/SKILL.md", proj),
		"---\nname: deploy\ndescription: Ship a release\ndisable-model-invocation: true\n---\n\nRun the release checklist:\n1. Build\n2. Verify\n",
	)
	phone_skills_test_write(
		fmt.tprintf("%s/.claude/commands/greet.md", proj),
		"---\ndescription: Greet someone\nargument-hint: <name>\n---\nHello $ARGUMENTS\n",
	)
	phone_skills_test_write(
		fmt.tprintf("%s/.claude/commands/git/sync.md", proj),
		"Sync branch with main\n",
	)
	phone_skills_test_write(
		fmt.tprintf("%s/.claude/skills/deploy/SKILL.md", fake_home),
		"---\nname: deploy\ndescription: User copy overridden by project\n---\nUser body\n",
	)
	phone_skills_test_write(
		fmt.tprintf("%s/.agents/skills/polish/SKILL.md", fake_home),
		"---\nname: polish\ndescription: Polish UI details\n---\nCheck alignment and spacing.\n",
	)
	phone_skills_test_write(
		fmt.tprintf("%s/.codex/skills/lint/SKILL.md", proj),
		"---\nname: lint\ndescription: Lint changed files\n---\nRun linter on changed files.\n",
	)
	phone_skills_test_write(
		fmt.tprintf("%s/not-a-dir.txt", proj),
		"plain file\n",
	)

	// Oversized skill to verify 64 KiB truncation parity with desktop.
	big_body := strings.repeat("a", SKILL_BODY_MAX_BYTES + 2048, context.temp_allocator)
	phone_skills_test_write(
		fmt.tprintf("%s/.claude/skills/huge/SKILL.md", proj),
		fmt.tprintf("---\nname: huge\ndescription: Large skill\n---\n%s\n", big_body),
	)

	d: Daemon
	d.state_path = fmt.tprintf("%s/state.json", dir)
	defer store_state_destroy(&d.state)
	append(&d.state.groups, Store_Group{name = strings.clone("repo"), path = strings.clone(proj)})
	append(&d.state.threads, Store_Thread{
		id        = strings.clone("t-sk-cl"),
		title     = strings.clone("Claude chat"),
		model_id  = strings.clone("claude-opus-5-5"),
		cwd       = strings.clone(proj),
		group_idx = 0,
	})
	append(&d.state.threads, Store_Thread{
		id        = strings.clone("t-sk-cx"),
		title     = strings.clone("Codex chat"),
		model_id  = strings.clone("gpt-6.2-sol"),
		cwd       = strings.clone(proj),
		group_idx = 0,
	})
	append(&d.state.threads, Store_Thread{
		id         = strings.clone("t-sk-rem"),
		title      = strings.clone("Remote chat"),
		model_id   = strings.clone("claude-opus-5-5"),
		host       = strings.clone("forge"),
		remote_cwd = strings.clone("~/work"),
		group_idx  = -1,
	})

	pump := test_pump_start(&d)
	defer test_pump_stop(pump)

	// 1. /api/health advertises "skills" feature flag.
	hres := phone_test_dispatch("GET", "/api/health")
	defer delete(hres.body)
	testing.expect_value(t, hres.status, 200)
	testing.expect(t, strings.contains(string(hres.body[:]), `"skills"`), string(hres.body[:]))

	// 2. GET /api/session/<id>/skills for Claude session returns commands + local :skills.
	cl_res := phone_test_dispatch("GET", "/api/session/t-sk-cl/skills")
	defer delete(cl_res.body)
	testing.expect_value(t, cl_res.status, 200)
	testing.expect(t, !strings.contains(string(cl_res.body[:]), "SKILL.md"), "must not leak filesystem paths")
	cl_v, cl_err := json.parse(cl_res.body[:], allocator = context.temp_allocator)
	testing.expect(t, cl_err == .None)
	cl_obj := cl_v.(json.Object)
	testing.expect_value(t, json_obj_str(cl_obj, "agent", ""), "claude")
	testing.expect_value(t, json_obj_str(cl_obj, "cwd", ""), proj)
	testing.expect(t, !json_obj_bool(cl_obj, "remote", true))

	cl_cmds := cl_obj["commands"].(json.Array)
	found_deploy, found_greet, found_sync := false, false, false
	for item in cl_cmds {
		o := item.(json.Object)
		switch json_obj_str(o, "name", "") {
		case "deploy":
			found_deploy = json_obj_str(o, "description", "") == "Ship a release" && json_obj_bool(o, "userInvocationOnly", false)
		case "greet":
			found_greet = json_obj_str(o, "argumentHint", "") == "<name>" && json_obj_str(o, "description", "") == "Greet someone"
		case "git:sync":
			found_sync = true
		}
	}
	testing.expect(t, found_deploy && found_greet && found_sync, string(cl_res.body[:]))

	cl_skills := cl_obj["skills"].(json.Array)
	found_sk_deploy, found_sk_polish, found_sk_lint := false, false, false
	for item in cl_skills {
		o := item.(json.Object)
		switch json_obj_str(o, "name", "") {
		case "deploy":
			found_sk_deploy = json_obj_str(o, "description", "") == "Ship a release" // project overrides user
		case "polish":
			found_sk_polish = json_obj_str(o, "description", "") == "Polish UI details"
		case "lint":
			found_sk_lint = json_obj_str(o, "description", "") == "Lint changed files"
		}
	}
	testing.expect(t, found_sk_deploy && found_sk_polish && found_sk_lint, string(cl_res.body[:]))

	// 3. Cached Claude agent commands filter hidden builtins (/model) and preserve builtin/skill flags.
	phone_skills_cmd_seed_claude(proj)
	cl_res2 := phone_test_dispatch("GET", "/api/session/t-sk-cl/skills")
	defer delete(cl_res2.body)
	testing.expect_value(t, cl_res2.status, 200)
	cl_s2 := string(cl_res2.body[:])
	testing.expect(t, strings.contains(cl_s2, `"name":"compact"`) && strings.contains(cl_s2, `"builtin":true`), cl_s2)
	testing.expect(t, strings.contains(cl_s2, `"name":"deploy"`) && strings.contains(cl_s2, `"skill":true`), cl_s2)
	testing.expect(t, !strings.contains(cl_s2, `"name":"model"`), cl_s2)

	// 4. GET /api/session/<id>/skills for Codex session & ?agent= override.
	cx_res := phone_test_dispatch("GET", "/api/session/t-sk-cx/skills")
	defer delete(cx_res.body)
	testing.expect_value(t, cx_res.status, 200)
	cx_s := string(cx_res.body[:])
	testing.expect(t, strings.contains(cx_s, `"agent":"codex"`) && strings.contains(cx_s, `"name":"lint"`) && strings.contains(cx_s, `"name":"compact"`), cx_s)

	ovr_res := phone_test_dispatch("GET", "/api/session/t-sk-cl/skills?agent=codex")
	defer delete(ovr_res.body)
	testing.expect_value(t, ovr_res.status, 200)
	testing.expect(t, strings.contains(string(ovr_res.body[:]), `"agent":"codex"`) && strings.contains(string(ovr_res.body[:]), `"name":"lint"`))

	// 5. Remote session returns remote:true with empty commands & skills.
	rem_res := phone_test_dispatch("GET", "/api/session/t-sk-rem/skills")
	defer delete(rem_res.body)
	testing.expect_value(t, rem_res.status, 200)
	testing.expect(t, strings.contains(string(rem_res.body[:]), `"remote":true`) && strings.contains(string(rem_res.body[:]), `"commands":[],"skills":[]`))

	// 6. GET /api/skills for New Chat (cwd + agent/model, empty cwd, shell, remote host, invalid cwd).
	nc_res := phone_test_dispatch("GET", fmt.tprintf("/api/skills?cwd=%s&agent=claude-code", proj))
	defer delete(nc_res.body)
	testing.expect_value(t, nc_res.status, 200)
	testing.expect(t, strings.contains(string(nc_res.body[:]), `"agent":"claude"`) && strings.contains(string(nc_res.body[:]), `"name":"polish"`))

	nc_mod := phone_test_dispatch("GET", fmt.tprintf("/api/skills?cwd=%s&model=gpt-6.2-sol", proj))
	defer delete(nc_mod.body)
	testing.expect_value(t, nc_mod.status, 200)
	testing.expect(t, strings.contains(string(nc_mod.body[:]), `"agent":"codex"`) && strings.contains(string(nc_mod.body[:]), `"name":"lint"`))

	nc_sh := phone_test_dispatch("GET", fmt.tprintf("/api/skills?cwd=%s&agent=shell", proj))
	defer delete(nc_sh.body)
	testing.expect_value(t, nc_sh.status, 200)
	testing.expect(t, strings.contains(string(nc_sh.body[:]), `"agent":""`) && strings.contains(string(nc_sh.body[:]), `"commands":[]`) && strings.contains(string(nc_sh.body[:]), `"name":"polish"`))

	nc_user := phone_test_dispatch("GET", "/api/skills?agent=claude")
	defer delete(nc_user.body)
	testing.expect_value(t, nc_user.status, 200)
	testing.expect(t, strings.contains(string(nc_user.body[:]), `"name":"polish"`) && !strings.contains(string(nc_user.body[:]), `"name":"lint"`))

	nc_rem := phone_test_dispatch("GET", "/api/skills?host=forge&agent=claude")
	defer delete(nc_rem.body)
	testing.expect_value(t, nc_rem.status, 200)
	testing.expect(t, strings.contains(string(nc_rem.body[:]), `"remote":true`) && strings.contains(string(nc_rem.body[:]), `"commands":[],"skills":[]`))

	for bad_cwd in ([?]string{
		fmt.tprintf("%s/../repo", proj),
		"relative/path",
		fmt.tprintf("%s/does-not-exist", proj),
		fmt.tprintf("%s/not-a-dir.txt", proj),
	}) {
		bres := phone_test_dispatch("GET", fmt.tprintf("/api/skills?cwd=%s", bad_cwd))
		defer delete(bres.body)
		testing.expectf(t, bres.status == 400, "expected 400 for cwd=%q, got %d", bad_cwd, bres.status)
	}

	// 7. POST /api/session/<id>/skills/expand & POST /api/skills/expand strip frontmatter and enforce safety.
	exp1 := phone_test_dispatch("POST", "/api/session/t-sk-cl/skills/expand", `{"name":"deploy"}`)
	defer delete(exp1.body)
	testing.expect_value(t, exp1.status, 200)
	ev1, eerr1 := json.parse(exp1.body[:], allocator = context.temp_allocator)
	testing.expect(t, eerr1 == .None)
	eo1 := ev1.(json.Object)
	testing.expect_value(t, json_obj_str(eo1, "name", ""), "deploy")
	testing.expect_value(t, json_obj_str(eo1, "description", ""), "Ship a release")
	testing.expect_value(t, json_obj_str(eo1, "body", ""), "Run the release checklist:\n1. Build\n2. Verify")
	testing.expect(t, !json_obj_bool(eo1, "truncated", true))

	// Leading ':' tolerated, and standalone /api/skills/expand works with cwd.
	exp2 := phone_test_dispatch("POST", "/api/skills/expand", fmt.tprintf(`{{"name":":polish","cwd":"%s"}}`, proj))
	defer delete(exp2.body)
	testing.expect_value(t, exp2.status, 200)
	ev2, eerr2 := json.parse(exp2.body[:], allocator = context.temp_allocator)
	testing.expect(t, eerr2 == .None)
	testing.expect_value(t, json_obj_str(ev2.(json.Object), "body", ""), "Check alignment and spacing.")

	// Oversized skill truncates cleanly with truncated:true.
	exp_big := phone_test_dispatch("POST", "/api/session/t-sk-cl/skills/expand", `{"name":"huge"}`)
	defer delete(exp_big.body)
	testing.expect_value(t, exp_big.status, 200)
	ev_big, eerr_big := json.parse(exp_big.body[:], allocator = context.temp_allocator)
	testing.expect(t, eerr_big == .None)
	testing.expect(t, json_obj_bool(ev_big.(json.Object), "truncated", false))
	testing.expect(t, len(json_obj_str(ev_big.(json.Object), "body", "")) <= SKILL_BODY_MAX_BYTES)

	// Invalid names, unknown skill, traversal cwd, and remote session rejected.
	for bad_name in ([?]string{"", "../etc/passwd", "a/b", "foo bar"}) {
		r := phone_test_dispatch("POST", "/api/session/t-sk-cl/skills/expand", fmt.tprintf(`{{"name":"%s"}}`, bad_name))
		defer delete(r.body)
		testing.expectf(t, r.status == 400, "expected 400 for name=%q, got %d", bad_name, r.status)
	}
	miss_sk := phone_test_dispatch("POST", "/api/session/t-sk-cl/skills/expand", `{"name":"does-not-exist"}`)
	defer delete(miss_sk.body)
	testing.expect_value(t, miss_sk.status, 404)

	rem_exp := phone_test_dispatch("POST", "/api/session/t-sk-rem/skills/expand", `{"name":"deploy"}`)
	defer delete(rem_exp.body)
	testing.expect_value(t, rem_exp.status, 404)

	trav_exp := phone_test_dispatch("POST", "/api/skills/expand", fmt.tprintf(`{{"name":"deploy","cwd":"%s/../repo"}}`, proj))
	defer delete(trav_exp.body)
	testing.expect_value(t, trav_exp.status, 400)
}

// Verifies /skill messages sent via POST /api/session/<id>/send flow through the exact same
// daemon_handle_send -> ask_claude_user_message -> plan_claude_skill_dispatch path as desktop.
@(test)
test_phone_send_slash_skill_dispatch :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	dir := scratch("send-skill")
	defer scratch_end(dir)
	g_phone_data_dir = dir

	prev_home := strings.clone(os.get_env("HOME", context.temp_allocator), context.temp_allocator)
	prev_claude := strings.clone(os.get_env("CLAUDE_CONFIG_DIR", context.temp_allocator), context.temp_allocator)
	prev_codex := strings.clone(os.get_env("CODEX_HOME", context.temp_allocator), context.temp_allocator)
	fake_home := fmt.tprintf("%s/home", dir)
	proj := fmt.tprintf("%s/repo", fake_home)
	_ = os.make_directory_all(fmt.tprintf("%s/.git", proj))
	_ = os.set_env("HOME", fake_home)
	_ = os.unset_env("CLAUDE_CONFIG_DIR")
	_ = os.unset_env("CODEX_HOME")
	phone_skills_cmd_reset()
	plugin_agents_forget()

	defer {
		g_ask_agent_bin_override[.Claude] = ""
		if len(prev_home) > 0 do _ = os.set_env("HOME", prev_home)
		else do _ = os.unset_env("HOME")
		if len(prev_claude) > 0 do _ = os.set_env("CLAUDE_CONFIG_DIR", prev_claude)
		else do _ = os.unset_env("CLAUDE_CONFIG_DIR")
		if len(prev_codex) > 0 do _ = os.set_env("CODEX_HOME", prev_codex)
		else do _ = os.unset_env("CODEX_HOME")
		phone_skills_cmd_reset()
		plugin_agents_forget()
		g_phone_data_dir = ""
		phone_files_reset()
		phone_logs_reset()
	}

	phone_skills_test_write(
		fmt.tprintf("%s/.claude/skills/deploy/SKILL.md", proj),
		"---\nname: deploy\ndescription: Ship a release\ndisable-model-invocation: true\n---\nDeploy body\n",
	)
	phone_skills_test_write(
		fmt.tprintf("%s/.codex/skills/lint/SKILL.md", proj),
		"---\nname: lint\ndescription: Lint changed files\n---\nLint body\n",
	)

	// Codex skill discovery resolves /lint to its SKILL.md path.
	cx_sks := cmd_codex_skills_in("please run /lint now", proj)
	testing.expect_value(t, len(cx_sks), 1)
	if len(cx_sks) == 1 {
		testing.expect_value(t, cx_sks[0].name, "lint")
	}

	when ODIN_OS == .Windows {
		skills := cmd_claude_skills_for(proj)
		wire := ask_claude_user_message("inspect auth.odin and /deploy staging", "", "", nil, skills)
		testing.expect(t, strings.contains(wire, `"/deploy staging"`), wire)
	} else {
		script := fmt.tprintf("%s/fake-claude", dir)
		phone_skills_test_script(script, dir, `#!/bin/sh
IFS= read -r line
printf '%s\n' "$line" > "@D@/wire.jsonl"
printf '{"type":"system","subtype":"init","session_id":"sess-ph-sk"}\n'
printf '{"type":"result","subtype":"success","session_id":"sess-ph-sk","result":"ok"}\n'
`)

		d: Daemon
		d.listen_fd = -1
		d.state_path = fmt.tprintf("%s/state.json", dir)
		store_state_init(&d.state)
		defer phone_skills_test_cleanup(&d)
		append(&d.state.groups, Store_Group{name = strings.clone("repo"), path = strings.clone(proj)})
		append(&d.state.threads, Store_Thread{
			id        = strings.clone("t-ph-sk"),
			title     = strings.clone("Skill send"),
			named     = true,
			model_id  = strings.clone("claude-opus-5-5"),
			cwd       = strings.clone(proj),
			group_idx = 0,
		})

		// `g_ask_agent_bin_override` is @(thread_local); set it on the daemon pump thread where
		// `phone_chat_do(.Send)` -> `daemon_launch_thread_turn` executes.
		pump := test_pump_start(&d)
		bin := script
		_ = phone_on_main(&bin, proc(_: ^Daemon, s: ^string) {
			g_ask_agent_bin_override[.Claude] = s^
		})
		sres := phone_test_dispatch("POST", "/api/session/t-ph-sk/send", `{"text":"inspect auth.odin and /deploy staging"}`)
		_ = phone_on_main(&bin, proc(_: ^Daemon, _: ^string) {
			g_ask_agent_bin_override[.Claude] = ""
		})
		test_pump_stop(pump)
		defer delete(sres.body)
		testing.expect_value(t, sres.status, 200)
		testing.expect_value(t, len(d.jobs), 1)
		testing.expect(t, phone_skills_test_pump(&d), "fake claude turn finishes")

		wire := strings.trim_space(phone_skills_test_read(fmt.tprintf("%s/wire.jsonl", dir)))
		testing.expectf(t, len(wire) > 0, "wire payload captured (last_error=%q)", d.state.threads[0].last_error)
		v, perr := json.parse(transmute([]u8)wire, allocator = context.temp_allocator)
		testing.expect(t, perr == .None, wire)
		if perr == .None {
			msg := v.(json.Object)["message"].(json.Object)
			content := msg["content"].(json.Array)
			testing.expect_value(t, len(content), 2)
			if len(content) == 2 {
				testing.expect_value(t, json_obj_str(content[0].(json.Object), "text", ""), "inspect auth.odin and /deploy staging")
				testing.expect_value(t, json_obj_str(content[1].(json.Object), "text", ""), "/deploy staging")
			}
		}
	}
}

// A real subprocess behind the normal daemon launch path. The stand-in edits
// only its own working directory and reports no prompt or credentials.
@(test)
test_space_chat_local_turn :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	sync.mutex_guard(&g_phone_test_mu)
	dir := scratch("space-chat")
	defer scratch_end(dir)
	before := g_test_data_dir
	g_test_data_dir = dir
	defer g_test_data_dir = before
	testing.expect(t, space_chat_prepare("aaaaaaaa") && space_chat_prepare("bbbbbbbb"))
	a, b := space_chat_path("aaaaaaaa"), space_chat_path("bbbbbbbb")
	phone_skills_test_write(fmt.tprintf("%s/INSTRUCTIONS.md", a), "answer in French")
	phone_skills_test_write(fmt.tprintf("%s/MEMORY.md", b), "B only")
	phone_skills_test_write(fmt.tprintf("%s/.agents/skills/report/SKILL.md", a), "---\nname: report\ndescription: Report\n---\nReport body")
	skills := skill_discover_in(a, "", "", "", context.temp_allocator)
	testing.expect(t, len(skills) == 1 && skills[0].name == "report")
	testing.expect_value(t, len(skill_discover_in(b, "", "", "", context.temp_allocator)), 0)
	script := fmt.tprintf("%s/fake-claude", dir)
	phone_skills_test_script(script, dir, `#!/bin/sh
IFS= read -r line
case "$line" in
  *"remember concise replies"*"answer in French"*) test -f .agents/skills/report/SKILL.md && printf 'concise replies' > MEMORY.md ;;
esac
printf '{"type":"system","subtype":"init","session_id":"sess-space"}\n'
printf '{"type":"result","subtype":"success","session_id":"sess-space","result":"ok"}\n'
`)
	d: Daemon
	d.listen_fd = -1
	d.state_path = fmt.tprintf("%s/state.json", dir)
	store_state_init(&d.state)
	defer turn_resume_daemon_destroy(&d.turn_resume)
	defer phone_skills_test_cleanup(&d)
	append(&d.state.threads, Store_Thread{
		id = strings.clone("t-1-c12345-saaaaaaaa"), model_id = strings.clone("claude-opus-5-5"),
		title = strings.clone("Space"), named = true, cwd = strings.clone(a), group_idx = -1,
	})
	old := g_ask_agent_bin_override[.Claude]
	g_ask_agent_bin_override[.Claude] = script
	defer g_ask_agent_bin_override[.Claude] = old
	spec := model_spec_by_id("claude-opus-5-5")
	daemon_launch_thread_turn(&d, 0, spec, "remember concise replies", a, nil, true)
	if !testing.expect(t, len(d.jobs) == 1 && phone_skills_test_pump(&d), "space turn finished") do return
	testing.expect_value(t, phone_skills_test_read(fmt.tprintf("%s/MEMORY.md", a)), "concise replies")
	testing.expect_value(t, phone_skills_test_read(fmt.tprintf("%s/MEMORY.md", b)), "B only")
	testing.expect_value(t, d.state.threads[0].messages[0].text, "remember concise replies")
	testing.expect(t, store_state_save_atomic(d.state_path, &d.state))
	back: Store_State
	if !testing.expect(t, store_state_load(d.state_path, &back)) do return
	defer store_state_destroy(&back)
	th := &back.threads[0]
	testing.expect_value(t, space_thread_id(th), "aaaaaaaa")
	testing.expect(t, !chat_project_idle(th))
	snap, key := space_chat_prompt(th, spec, "next", true)
	testing.expect(t, strings.count(snap, "concise replies") == 1 && !strings.contains(snap, "B only"))
	th.space_context = key
	same, _ := space_chat_prompt(th, spec, "again", true)
	testing.expect_value(t, same, "again")
	switched, _ := space_chat_prompt(th, Model_Spec{id = "codex:default", provider = .Codex}, "next", true)
	testing.expect(t, strings.contains(switched, "concise replies"))
	fresh := Store_Thread{id = "t-2-c23456-saaaaaaaa", cwd = a, group_idx = -1}
	first, _ := space_chat_prompt(&fresh, spec, "hello", false)
	testing.expect(t, strings.contains(first, "concise replies"))
	phone_skills_test_write(fmt.tprintf("%s/MEMORY.md", a), "")
	cleared, _ := space_chat_prompt(th, spec, "next", true)
	testing.expect(t, strings.contains(cleared, "answer in French") && !strings.contains(cleared, "concise replies"))
	for other in ([]Store_Thread{
		{id = "t-2-c23456", cwd = a, group_idx = -1},
		{id = th.id, cwd = a, group_idx = 0},
		{id = th.id, cwd = b, group_idx = -1},
		{id = th.id, cwd = a, group_idx = -1, host = "remote"},
		{id = th.id, cwd = a, group_idx = -1, parent_id = "t-parent"},
	}) {
		candidate := other
		plain, _ := space_chat_prompt(&candidate, spec, "safe", false)
		testing.expect_value(t, plain, "safe")
	}
}
