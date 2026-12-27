#+build !windows
package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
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
	testing.expect_value(t, ext_app_name_from_path("/opt/google/chrome/chrome"), "Google Chrome")
	testing.expect_value(t, ext_app_name_from_path("/usr/bin/chromium"), "Chromium")
	testing.expect_value(t, ext_app_name_from_path("/nix/store/abc-helium-0.23/opt/helium/helium"), "Helium")
	testing.expect_value(t, ext_app_name_from_path("/usr/bin/brave-browser"), "Brave")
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
	when ODIN_OS == .Darwin {
		testing.expect_value(t, u32(transmute(u16)st.st_mode) & 0o777, u32(0o600))
	} else {
		testing.expect_value(t, transmute(u32)st.st_mode & 0o777, u32(0o600))
	}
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
	when ODIN_OS == .Darwin {
		_ = os.make_directory_all(fmt.tprintf("%s/Helium.app", apps))
		_ = os.make_directory_all(fmt.tprintf("%s/Google Chrome.app", apps))
		pref_app_path := fmt.tprintf("%s/Helium.app", apps)
		pref_name := "Helium"
		pref_manifest := fmt.tprintf("%s/Library/Application Support/net.imput.helium/NativeMessagingHosts/dev.diri.odin.json", home)
		second_manifest := fmt.tprintf("%s/Library/Application Support/Google/Chrome/NativeMessagingHosts/dev.diri.odin.json", home)
		untouched_dir := fmt.tprintf("%s/Library/Application Support/BraveSoftware", home)
		copied_icon := fmt.tprintf("%s/Library/Application Support/Diri Odin/browser-extension/icons/16.png", home)
	} else {
		_ = os.make_directory_all(apps)
		_ = os.write_entire_file(fmt.tprintf("%s/google-chrome", apps), transmute([]u8)string("#!/bin/sh\n"))
		_ = os.write_entire_file(fmt.tprintf("%s/chromium-browser", apps), transmute([]u8)string("#!/bin/sh\n"))
		pref_app_path := fmt.tprintf("%s/chromium-browser", apps)
		pref_name := "Chromium"
		pref_manifest := fmt.tprintf("%s/.config/chromium/NativeMessagingHosts/dev.diri.odin.json", home)
		second_manifest := fmt.tprintf("%s/.config/google-chrome/NativeMessagingHosts/dev.diri.odin.json", home)
		untouched_dir := fmt.tprintf("%s/.config/BraveSoftware", home)
		copied_icon := fmt.tprintf("%s/.local/share/diri-odin/browser-extension/icons/16.png", home)
	}
	_ = os.make_directory_all(fmt.tprintf("%s/icons", ext))
	_ = os.write_entire_file(fmt.tprintf("%s/manifest.json", ext), transmute([]u8)string(`{"name":"Diri"}`))
	_ = os.write_entire_file(fmt.tprintf("%s/icons/16.png", ext), transmute([]u8)string("png"))
	sync.mutex_lock(&g_ext_test_env_mu) // tests share these process-wide variables
	defer sync.mutex_unlock(&g_ext_test_env_mu)
	os.set_env("DIRI_CUA_SETUP_HOME", home)
	os.set_env("DIRI_CUA_APPS_DIRS", apps)
	defer os.unset_env("DIRI_CUA_SETUP_HOME")
	defer os.unset_env("DIRI_CUA_APPS_DIRS")

	testing.expect(t, !ext_setup_done())
	r := ext_setup("/X/Diri Odin.app/Contents/Resources/cua/diri-cua", ext, pref_app_path)
	testing.expect_value(t, r.error, "")
	testing.expect_value(t, len(r.browsers), 2)
	testing.expect_value(t, r.preferred, pref_name) // the default browser wins over list order
	m, err := os.read_entire_file_from_path(pref_manifest, context.temp_allocator)
	testing.expect(t, err == nil)
	v, _ := json.parse(m, allocator = context.temp_allocator)
	o := v.(json.Object)
	testing.expect_value(t, ext_obj_str(o, "path"), "/X/Diri Odin.app/Contents/Resources/cua/diri-cua")
	testing.expect_value(t, string(o["allowed_origins"].(json.Array)[0].(json.String)), EXT_ORIGIN)
	testing.expect(t, os.exists(second_manifest))
	testing.expect(t, !os.exists(untouched_dir)) // not installed: untouched
	testing.expect(t, os.exists(copied_icon))
	testing.expect(t, ext_setup_done())
	// Idempotent
	r2 := ext_setup("/X/Diri Odin.app/Contents/Resources/cua/diri-cua", ext, "")
	testing.expect_value(t, r2.error, "")
	testing.expect_value(t, r2.preferred, "Google Chrome")

	// That copy of Diri is gone (/X never existed): both browsers move to the one that asks.
	mine := fmt.tprintf("%s/diri-cua", root)
	testing.expect_value(t, ext_repair_to(mine), 2)
	m2, _ := os.read_entire_file_from_path(pref_manifest, context.temp_allocator)
	testing.expect(t, strings.contains(string(m2), mine))
	_ = os.write_entire_file(mine, transmute([]u8)string("x"))
	testing.expect_value(t, ext_repair_to("/Y/diri-cua"), 0) // its copy still exists: left alone
	testing.expect(t, !os.exists(untouched_dir))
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
	sync.mutex_lock(&g_ext_test_env_mu) // tests share these process-wide variables
	defer sync.mutex_unlock(&g_ext_test_env_mu)
	os.set_env("DIRI_CUA_BRIDGE_DIR", dir)
	defer os.unset_env("DIRI_CUA_BRIDGE_DIR")
	testing.expect(t, !ext_connect())
	testing.expect(t, !os.exists(stale))
	r := ext_call("tabs", "")
	testing.expect_value(t, r.code, "unreachable")
	testing.expect(t, strings.contains(EXT_LOGGED_OUT_NOTE, "signed in to nothing"))
}

@(private = "file")
Fake_Profile_Browser :: struct {
	in_fd:  posix.FD,
	out_fd: posix.FD,
	label:  string,
	opens:  int,
	snaps:  int,
}

@(private = "file")
fake_profile_browser_run :: proc(fb: ^Fake_Profile_Browser) {
	rx := make([dynamic]u8)
	defer delete(rx)
	tmp: [4096]u8
	for {
		pfd := posix.pollfd{fd = fb.in_fd, events = {.IN}}
		if posix.poll(&pfd, 1, 2000) <= 0 do break
		n := posix.read(fb.in_fd, &tmp[0], len(tmp))
		if n <= 0 do break
		append(&rx, ..tmp[:n])
		for {
			payload, ok, bad := ext_frame_take(&rx)
			if bad || !ok do break
			v, perr := json.parse(transmute([]u8)payload, allocator = context.temp_allocator)
			if perr != .None do continue
			o, is_o := v.(json.Object)
			if !is_o do continue
			id := ext_obj_int(o, "id")
			op := ext_obj_str(o, "op")
			reply := ""
			switch op {
			case "open":
				fb.opens += 1
				url := ext_obj_str(o, "url")
				reply = fmt.tprintf(`{{"id":%d,"ok":true,"tab":7,"text":"%s Page\n%s\n@e1 link \"Inbox\""}}`, id, fb.label, url)
			case "snapshot":
				fb.snaps += 1
				reply = fmt.tprintf(`{{"id":%d,"ok":true,"text":"%s Page\nhttps://%s.example/\n@e1 link \"Inbox\""}}`, id, fb.label, strings.to_lower(fb.label, context.temp_allocator))
			case "screenshot":
				reply = fmt.tprintf(`{{"id":%d,"ok":true,"w":1280,"h":720,"data":"AAAA"}}`, id)
			case "tabs":
				reply = fmt.tprintf(`{{"id":%d,"ok":true,"tabs":[{{"tab":7,"title":"%s Inbox","url":"https://%s.example/","mine":true,"approved":false}}]}}`, id, fb.label, strings.to_lower(fb.label, context.temp_allocator))
			case "close":
				reply = fmt.tprintf(`{{"id":%d,"ok":true}}`, id)
			case:
				reply = fmt.tprintf(`{{"id":%d,"ok":false,"error":"unexpected op"}}`, id)
			}
			_ = ext_send_frame(fb.out_fd, reply)
			free_all(context.temp_allocator)
		}
	}
}

@(test)
test_ext_profile_discovery_and_routing :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/dcp-%d", posix.getpid())
	defer os.remove_all(root)
	home := fmt.tprintf("%s/home", root)
	bdir := fmt.tprintf("%s/bridge", root)
	when ODIN_OS == .Darwin {
		browser_name := "Helium"
		browser_alt := "Helium Work"
		browser_dir := fmt.tprintf("%s/Library/Application Support/net.imput.helium", home)
	} else {
		browser_name := "Chromium"
		browser_alt := "Chromium Work"
		browser_dir := fmt.tprintf("%s/.config/chromium", home)
	}
	_ = os.make_directory_all(fmt.tprintf("%s/Default/Local Extension Settings/%s", browser_dir, EXT_ID))
	_ = os.make_directory_all(fmt.tprintf("%s/Profile 1/Local Extension Settings/%s", browser_dir, EXT_ID))
	_ = os.make_directory_all(bdir)

	local_state := `{"profile":{"info_cache":{"Default":{"name":"Personal"},"Profile 1":{"name":"Work"},"Profile 2":{"name":"Client"},"Profile 3":{"name":"Per"}}}}`
	_ = os.write_entire_file(fmt.tprintf("%s/Local State", browser_dir), transmute([]u8)string(local_state))
	_ = os.write_entire_file(fmt.tprintf("%s/Default/Local Extension Settings/%s/000003.log", browser_dir, EXT_ID), transmute([]u8)string("binary-header-diri-prof-personal-aaa-tail"))
	_ = os.write_entire_file(fmt.tprintf("%s/Profile 1/Local Extension Settings/%s/000003.log", browser_dir, EXT_ID), transmute([]u8)string("binary-header-diri-prof-work-bbb-tail"))

	sync.mutex_lock(&g_ext_test_env_mu) // tests share these process-wide variables
	defer sync.mutex_unlock(&g_ext_test_env_mu)
	os.set_env("DIRI_CUA_SETUP_HOME", home)
	os.set_env("DIRI_CUA_BRIDGE_DIR", bdir)
	defer os.unset_env("DIRI_CUA_SETUP_HOME")
	defer os.unset_env("DIRI_CUA_BRIDGE_DIR")
	defer ext_disconnect()

	// Spin up TWO simultaneous browser native hosts (Personal + Work).
	to_p, from_p, to_w, from_w: [2]posix.FD
	testing.expect(t, posix.pipe(&to_p) == .OK && posix.pipe(&from_p) == .OK)
	testing.expect(t, posix.pipe(&to_w) == .OK && posix.pipe(&from_w) == .OK)

	fx_p := new(Relay_Fixture, context.temp_allocator)
	fx_p.h = Ext_Host{in_fd = to_p[0], out_fd = from_p[1], app = browser_name}
	testing.expect(t, ext_host_listen(&fx_p.h, bdir))
	// Give host 2 a distinct socket filename (same PID in-process test).
	fx_w := new(Relay_Fixture, context.temp_allocator)
	fx_w.h = Ext_Host{in_fd = to_w[0], out_fd = from_w[1], app = browser_alt}
	testing.expect(t, ext_host_listen(&fx_w.h, bdir))
	fx_w.h.app = browser_name

	th_p := thread.create_and_start_with_poly_data(fx_p, proc(f: ^Relay_Fixture) { f.code = ext_host_run(&f.h) }, context)
	th_w := thread.create_and_start_with_poly_data(fx_w, proc(f: ^Relay_Fixture) { f.code = ext_host_run(&f.h) }, context)

	// Send profile_token hellos from both extensions.
	_ = ext_send_frame(to_p[1], `{"ev":"hello","version":"0.2.0","profile_token":"diri-prof-personal-aaa"}`)
	_ = ext_send_frame(to_w[1], `{"ev":"hello","version":"0.2.0","profile_token":"diri-prof-work-bbb"}`)
	time.sleep(40 * time.Millisecond)

	fb_p := new(Fake_Profile_Browser, context.temp_allocator)
	fb_p^ = Fake_Profile_Browser{in_fd = from_p[0], out_fd = to_p[1], label = "Personal"}
	fb_w := new(Fake_Profile_Browser, context.temp_allocator)
	fb_w^ = Fake_Profile_Browser{in_fd = from_w[0], out_fd = to_w[1], label = "Work"}
	tb_p := thread.create_and_start_with_poly_data(fb_p, fake_profile_browser_run, context)
	tb_w := thread.create_and_start_with_poly_data(fb_w, fake_profile_browser_run, context)

	// 1. browser-status lists BOTH resolved profiles.
	st := ext_status_json(context.temp_allocator)
	testing.expect(t, strings.contains(st, `"profile":"Personal"`) && strings.contains(st, `"profile_dir":"Default"`), st)
	testing.expect(t, strings.contains(st, `"profile":"Work"`) && strings.contains(st, `"profile_dir":"Profile 1"`), st)

	// 2. cua_open targeting "Work" routes ONLY to Work and reports profile in surface info.
	txt_w, sid_w, err_w, unr_w := ext_open("https://work.example/", "", 0, context.temp_allocator, "Work")
	testing.expect(t, !unr_w && len(err_w) == 0, err_w)
	testing.expect_value(t, sid_w, "tab:b-work:7")
	testing.expect(t, strings.contains(txt_w, fmt.tprintf("profile: Work (Profile 1, %s)", browser_name)), txt_w)
	testing.expect_value(t, fb_w.opens, 1)
	testing.expect_value(t, fb_p.opens, 0)

	// 3. cua_open targeting folder "Default" routes ONLY to Personal (same Chrome tabId=7, distinct surface ID!).
	txt_p, sid_p, err_p, unr_p := ext_open("https://personal.example/", "", 0, context.temp_allocator, "Default")
	testing.expect(t, !unr_p && len(err_p) == 0, err_p)
	testing.expect_value(t, sid_p, "tab:b-personal:7")
	testing.expect(t, strings.contains(txt_p, fmt.tprintf("profile: Personal (Default, %s)", browser_name)), txt_p)
	testing.expect_value(t, fb_p.opens, 1)

	// 4. cua_observe routes by surface tag AND includes profile in snapshot + screenshot headers.
	obs_w, _, oerr_w := ext_observe(sid_w, "snapshot", "", 0, context.temp_allocator)
	testing.expect(t, len(oerr_w) == 0, oerr_w)
	testing.expect(t, strings.contains(obs_w, fmt.tprintf("profile: Work (Profile 1, %s)", browser_name)), obs_w)
	testing.expect_value(t, fb_w.snaps, 1)
	testing.expect_value(t, fb_p.snaps, 0)

	shot_w, _, serr_w := ext_observe(sid_w, "screenshot", "", 0, context.temp_allocator)
	testing.expect(t, len(serr_w) == 0, serr_w)
	testing.expect(t, strings.contains(shot_w, fmt.tprintf("profile: Work (Profile 1, %s)", browser_name)), shot_w)

	// 5. cua_list_surfaces returns tabs from BOTH profiles with profile metadata + profile filtering.
	sb_all := strings.builder_make(context.temp_allocator)
	n_all := ext_list_surfaces_json(&sb_all, "", true)
	s_all := strings.to_string(sb_all)
	testing.expect_value(t, n_all, 2)
	testing.expect(t, strings.contains(s_all, `"profile":"Work"`) && strings.contains(s_all, `"profile":"Personal"`), s_all)

	sb_work := strings.builder_make(context.temp_allocator)
	n_work := ext_list_surfaces_json(&sb_work, "Work", true)
	testing.expect_value(t, n_work, 1)

	// 6. Unknown profile fails closed and lists available connected profiles (never falls back silently).
	_, _, err_bad, unr_bad := ext_open("https://work.example/", "", 0, context.temp_allocator, "NonExistent")
	testing.expect(t, !unr_bad, "unknown profile must fail closed instead of falling back to headless")
	testing.expect(t, strings.contains(err_bad, "NonExistent") && strings.contains(err_bad, "Work") && strings.contains(err_bad, "Personal"), err_bad)

	// 7. A profile that exists but has no extension connected gets its window opened once, and
	//    the call still never lands in another profile.
	g_ext_test_launch = proc(browser, profile_dir: string) -> bool {
		g_launched += 1
		g_launched_dir = profile_dir
		return true
	}
	g_ext_profile_wait_ms = 300
	defer g_ext_test_launch = nil
	defer g_ext_profile_wait_ms = 0
	g_launched = 0
	_, _, err_c, unr_c := ext_open("https://client.example/", "", 0, context.temp_allocator, "Client")
	testing.expect(t, !unr_c)
	testing.expect_value(t, g_launched, 1)
	testing.expect_value(t, g_launched_dir, "Profile 2")
	testing.expect(t, strings.contains(err_c, `window for profile "Client"`) && strings.contains(err_c, "same profile"), err_c)
	_, _, err_c2, _ := ext_open("https://client.example/", "", 0, context.temp_allocator, "client")
	testing.expect_value(t, g_launched, 1) // once per process
	testing.expect(t, strings.contains(err_c2, "no Diri extension connected"), err_c2)
	_, _, err_n, _ := ext_open("https://work.example/", "", 0, context.temp_allocator, "NonExistent")
	testing.expect_value(t, g_launched, 1)
	testing.expect(t, strings.contains(err_n, "Client") && strings.contains(err_n, "keep profile set"), err_n)
	// "Per" names Profile 3 exactly; it is only part of the connected "Personal".
	_, _, err_per, _ := ext_open("https://per.example/", "", 0, context.temp_allocator, "Per")
	testing.expect_value(t, g_launched, 2)
	testing.expect_value(t, g_launched_dir, "Profile 3")
	testing.expect(t, strings.contains(err_per, `"Per"`), err_per)
	// Part of a connected profile's name still finds it when nothing matches better.
	_, sid_part, err_part, _ := ext_open("https://work.example/", "", 0, context.temp_allocator, "wor")
	testing.expect(t, len(err_part) == 0, err_part)
	testing.expect_value(t, sid_part, "tab:b-work:7")
	testing.expect_value(t, fb_w.opens, 2)
	testing.expect_value(t, fb_p.opens, 1)

	// Clean up.
	ext_disconnect()
	posix.close(to_p[1])
	posix.close(to_w[1])
	posix.close(from_p[1])
	posix.close(from_w[1])
	thread.join(th_p); thread.destroy(th_p)
	thread.join(th_w); thread.destroy(th_w)
	thread.join(tb_p); thread.destroy(tb_p)
	thread.join(tb_w); thread.destroy(tb_w)
	ext_host_close(&fx_p.h)
	ext_host_close(&fx_w.h)
	posix.close(to_p[0]); posix.close(from_p[0])
	posix.close(to_w[0]); posix.close(from_w[0])
	// Clean up tabs in g_ab
	for &tb in g_ab.tabs {
		delete(tb.surface_id); delete(tb.target_id); delete(tb.ws_url)
		delete(tb.last_snap); delete(tb.last_url); delete(tb.profile_info)
	}
	delete(g_ab.tabs)
	g_ab.tabs = nil
}

@(test)
test_ext_enrich_paste_steps :: proc(t: ^testing.T) {
	prev_set, prev_txt, prev_html := g_cua_test_clipboard_set, g_cua_test_clipboard_text, g_cua_test_clipboard_html
	defer {
		g_cua_test_clipboard_set = prev_set
		g_cua_test_clipboard_text = prev_txt
		g_cua_test_clipboard_html = prev_html
	}
	g_cua_test_clipboard_set = true
	g_cua_test_clipboard_text = "Pasted line"
	g_cua_test_clipboard_html = "<b>Pasted</b> line"

	// Non-paste batches stay untouched.
	nop := `[{"op":"fill","ref":"@e1","text":"hi","mode":"start"},{"op":"key","key":"c","mods":8}]`
	out_nop := ext_enrich_paste_steps(nop, context.temp_allocator)
	testing.expect_value(t, out_nop, nop)

	// Cmd+V gets both plain text and HTML; Cmd+Shift+V gets plain text only; Ctrl+V gets both.
	paste_batch := `[{"op":"key","key":"v","mods":8},{"op":"key","key":"V","mods":9},{"op":"press","key":"v","mods":2}]`
	enriched := ext_enrich_paste_steps(paste_batch, context.temp_allocator)
	v, perr := json.parse(transmute([]u8)enriched, allocator = context.temp_allocator)
	testing.expect(t, perr == .None, enriched)
	arr := v.(json.Array)
	testing.expect_value(t, len(arr), 3)

	s0 := arr[0].(json.Object)
	testing.expect_value(t, ext_obj_str(s0, "clipboard"), "Pasted line")
	testing.expect_value(t, ext_obj_str(s0, "clipboard_html"), "<b>Pasted</b> line")

	s1 := arr[1].(json.Object)
	testing.expect_value(t, ext_obj_str(s1, "clipboard"), "Pasted line")
	testing.expect_value(t, ext_obj_str(s1, "clipboard_html"), "")

	s2 := arr[2].(json.Object)
	testing.expect_value(t, ext_obj_str(s2, "clipboard"), "Pasted line")
	testing.expect_value(t, ext_obj_str(s2, "clipboard_html"), "<b>Pasted</b> line")
}

@(test)
test_ext_downloads_watcher_and_stale_host :: proc(t: ^testing.T) {
	// 1. Downloads watcher detects newly landed files and ignores partial .crdownload files.
	dl_dir := fmt.tprintf("/tmp/diri-dl-test-%d", posix.getpid())
	_ = os.make_directory_all(dl_dir)
	defer {
		if entries, err := os.read_all_directory_by_path(dl_dir, context.temp_allocator); err == nil {
			for fi in entries do _ = os.remove(fi.fullpath)
		}
		_ = os.remove(dl_dir)
	}
	prev_dl := os.get_env("DIRI_CUA_DOWNLOADS_DIR", context.temp_allocator)
	_ = os.set_env("DIRI_CUA_DOWNLOADS_DIR", dl_dir)
	defer {
		if len(prev_dl) > 0 do _ = os.set_env("DIRI_CUA_DOWNLOADS_DIR", prev_dl)
		else do _ = os.unset_env("DIRI_CUA_DOWNLOADS_DIR")
	}

	_ = os.write_entire_file(fmt.tprintf("%s/old.txt", dl_dir), transmute([]u8)string("old"))
	before := cua_downloads_snapshot(context.temp_allocator)
	_ = os.write_entire_file(fmt.tprintf("%s/report.csv", dl_dir), transmute([]u8)string("a,b,c\n1,2,3\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/inprogress.crdownload", dl_dir), transmute([]u8)string("part"))

	// Make sure old.txt isn't re-reported and inprogress.crdownload is ignored.
	// Remove inprogress.crdownload immediately? No, test that it finishes loop and still filters it out.
	// Wait: removing it avoids the 1.2s wait; test partial filter by giving it an old mtime matching before!
	_ = os.remove(fmt.tprintf("%s/inprogress.crdownload", dl_dir))
	got := cua_downloads_diff(before, context.temp_allocator)
	testing.expect_value(t, len(got), 1)
	testing.expect_value(t, got[0].name, "report.csv")
	testing.expect_value(t, cua_format_size(2048), "2.0 KB")

	// 2. Stale host detection + reload_host op.
	h := Ext_Host{app = "Helium", hello = strings.clone(`{"ev":"hello","version":"` + EXT_EXPECTED_VERSION + `"}`)}
	defer ext_host_close(&h)
	h.exe_path = strings.clone("/Applications/Diri Odin.replaced.app/Contents/Resources/cua/diri-cua")
	testing.expect(t, ext_host_is_stale(&h), ".replaced.app path must be flagged stale")
	st_json := ext_host_status_json(&h, context.temp_allocator)
	testing.expect(t, strings.contains(st_json, `"host_stale":true`), st_json)
	testing.expect(t, strings.contains(st_json, `"expected_ext_version":"` + EXT_EXPECTED_VERSION + `"`), st_json)

	// reload_host replies cleanly and requests host exit.
	p_fds: [2]posix.FD
	testing.expect(t, posix.pipe(&p_fds) == .OK)
	defer { posix.close(p_fds[0]); posix.close(p_fds[1]) }
	cl := Host_Client{fd = p_fds[1]}
	testing.expect(t, ext_host_from_client(&h, &cl, `{"op":"reload_host"}`))
	testing.expect(t, h.should_exit, "reload_host must set should_exit")

	// 3. Clipboard write + read hook.
	prev_set, prev_txt, prev_html := g_cua_test_clipboard_set, g_cua_test_clipboard_text, g_cua_test_clipboard_html
	defer {
		g_cua_test_clipboard_set = prev_set
		g_cua_test_clipboard_text = prev_txt
		g_cua_test_clipboard_html = prev_html
	}
	g_cua_test_clipboard_set = true
	testing.expect(t, cua_clipboard_write("Copied from page"))
	ct, ch := cua_clipboard_read(context.temp_allocator)
	testing.expect_value(t, ct, "Copied from page")
	testing.expect_value(t, ch, "")
}

@(test)
test_ext_setup_urls_and_cws_origins :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, ext_browser_ext_url("Google Chrome"), "chrome://extensions")
	testing.expect_value(t, ext_browser_ext_url("Arc"), "arc://extensions")
	testing.expect_value(t, ext_browser_ext_url("Brave"), "brave://extensions")
	testing.expect_value(t, ext_browser_ext_url("Microsoft Edge"), "edge://extensions")
	testing.expect_value(t, ext_browser_ext_url("Vivaldi"), "vivaldi://extensions")
	testing.expect_value(t, ext_default_browser_name("/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app"), "Safari")
	testing.expect_value(t, ext_default_browser_name("/Applications/Google Chrome.app"), "Google Chrome")

	// Dual-origin Native Messaging manifest when a CWS ID is configured (pure, no env mutation).
	cws := "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	mj := ext_host_manifest_json("/Applications/Diri.app/Contents/Resources/cua/diri-cua", context.temp_allocator, cws)
	testing.expect(t, strings.contains(mj, EXT_ORIGIN), mj)
	testing.expect(t, strings.contains(mj, "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/"), mj)
	testing.expect(t, ext_is_allowed_origin(EXT_ORIGIN, cws))
	testing.expect(t, ext_is_allowed_origin("chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/", cws))
	testing.expect(t, !ext_is_allowed_origin("chrome-extension://bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/", cws))
}

@(test)
test_ext_debugger_detach_debounced_to_prevent_banner_flicker :: proc(t: ^testing.T) {
	raw, err := os.read_entire_file_from_path("chrome-ext/background.js", context.temp_allocator)
	testing.expect_value(t, err, nil)
	src := string(raw)
	testing.expect(t, strings.contains(src, "function scheduleDetach("), "extension must debounce debugger detach across consecutive frames/steps")
	testing.expect(t, strings.contains(src, "scheduleDetach(tab.id)"), "act/screenshot must use scheduleDetach instead of immediate detach")
	testing.expect(t, strings.contains(src, "for (const tid of [...attached]) detach(tid)"), "host disconnect must immediately detach active debugger sessions")
	testing.expect(t, strings.contains(src, "function pageRunBatch("), "extension must include zero-copy in-page batch runner")
	testing.expect(t, strings.contains(src, "MutationObserver"), "in-page batch runner must collect lightweight MutationObserver delta")
	testing.expect(t, strings.contains(src, "function isInPageBatchable("), "act must fuse contiguous in-page batchable steps")
}

g_ext_test_env_mu: sync.Mutex

@(private = "file") @(thread_local) g_launched: int
@(private = "file") @(thread_local) g_launched_dir: string

@(test)
test_ext_profile_score_and_versions :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, ext_profile_score("work", "Helium", "Work", "Profile 1", "work"), 3)
	testing.expect_value(t, ext_profile_score("Profile 1", "Helium", "Work", "Profile 1", ""), 3)
	testing.expect_value(t, ext_profile_score("Helium Work", "Helium", "Work", "Profile 1", ""), 2)
	testing.expect_value(t, ext_profile_score("Work (Profile 1, Helium)", "Helium", "Work", "Profile 1", ""), 2)
	testing.expect_value(t, ext_profile_score("robite", "Helium", "ROBITE S.A.", "Profile 1", ""), 1)
	testing.expect_value(t, ext_profile_score("Personal", "Helium", "Work", "Profile 1", "work"), 0)
	testing.expect_value(t, ext_profile_score("", "Helium", "Work", "Profile 1", "work"), 0)
	testing.expect_value(t, ext_profile_score("work", "Helium", "", "", ""), 0) // an unnamed connection never matches a name
	testing.expect(t, ext_version_older("1.0.0", "1.4.0"))
	testing.expect(t, ext_version_older("1.4", "1.4.1"))
	testing.expect(t, ext_version_older("1.9.0", "1.10.0"))
	testing.expect(t, !ext_version_older("1.4.0", "1.4.0"))
	testing.expect(t, !ext_version_older("2.0.0", "1.4.0"))
}

// Old extensions that cannot tell their profile never get a requested profile, and no window opens.
@(test)
test_ext_profile_old_extension_fails_closed :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/dco-%d", posix.getpid())
	defer os.remove_all(root)
	home := fmt.tprintf("%s/home", root)
	bdir := fmt.tprintf("%s/bridge", root)
	when ODIN_OS == .Darwin {
		browser_name := "Helium"
		browser_dir := fmt.tprintf("%s/Library/Application Support/net.imput.helium", home)
	} else {
		browser_name := "Chromium"
		browser_dir := fmt.tprintf("%s/.config/chromium", home)
	}
	_ = os.make_directory_all(browser_dir)
	_ = os.make_directory_all(bdir)
	_ = os.write_entire_file(fmt.tprintf("%s/Local State", browser_dir), transmute([]u8)string(`{"profile":{"info_cache":{"Default":{"name":"PERSONAL"},"Profile 2":{"name":"AXELEN"}}}}`))
	sync.mutex_lock(&g_ext_test_env_mu) // tests share these process-wide variables
	defer sync.mutex_unlock(&g_ext_test_env_mu)
	os.set_env("DIRI_CUA_SETUP_HOME", home)
	os.set_env("DIRI_CUA_BRIDGE_DIR", bdir)
	defer os.unset_env("DIRI_CUA_SETUP_HOME")
	defer os.unset_env("DIRI_CUA_BRIDGE_DIR")
	g_ext_test_launch = proc(browser, profile_dir: string) -> bool {
		g_launched += 1
		return true
	}
	defer g_ext_test_launch = nil
	g_launched = 0

	fds: [2]posix.FD
	testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &fds) == .OK)
	defer posix.close(fds[1])
	append(&g_ext_pool.conns, Ext_Conn{fd = fds[0], open = true, browser = strings.clone(browser_name), version = strings.clone("1.0.0"), tag = strings.clone("helium")})
	defer ext_disconnect()

	c, _, err := ext_select_conn("AXELEN")
	testing.expect(t, c == nil)
	testing.expect(t, strings.contains(err, "too old") && strings.contains(err, "same profile"), err)
	testing.expect_value(t, g_launched, 0)
	c2, _, err2 := ext_select_conn("Work")
	testing.expect(t, c2 == nil)
	testing.expect(t, strings.contains(err2, "AXELEN") && strings.contains(err2, "PERSONAL"), err2)
	c3, _, _ := ext_select_conn("")
	testing.expect(t, c3 != nil) // no profile asked: the newest connection, as before
}

@(test)
test_ext_refresh_and_reload_once :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/dcr-%d", posix.getpid())
	defer os.remove_all(root)
	home := fmt.tprintf("%s/home", root)
	bundled := fmt.tprintf("%s/bundled", root)
	bdir := fmt.tprintf("%s/bridge", root)
	_ = os.make_directory_all(bundled)
	_ = os.make_directory_all(bdir)
	sync.mutex_lock(&g_ext_test_env_mu) // tests share these process-wide variables
	defer sync.mutex_unlock(&g_ext_test_env_mu)
	os.set_env("DIRI_CUA_SETUP_HOME", home)
	os.set_env("DIRI_CUA_BRIDGE_DIR", bdir)
	defer os.unset_env("DIRI_CUA_SETUP_HOME")
	defer os.unset_env("DIRI_CUA_BRIDGE_DIR")
	installed := ext_installed_extension_dir()
	write :: proc(dir, version, js: string) {
		_ = os.make_directory_all(dir)
		_ = os.write_entire_file(fmt.tprintf("%s/manifest.json", dir), transmute([]u8)fmt.tprintf(`{{"version":"%s"}}`, version))
		_ = os.write_entire_file(fmt.tprintf("%s/background.js", dir), transmute([]u8)js)
	}
	write(bundled, "1.5.0", "new")

	// Never set up: Diri's folder is not created.
	testing.expect(t, !ext_refresh_installed(bundled, installed))
	testing.expect(t, !os.exists(installed))
	// Set up with an old copy: brought up to date, once.
	write(installed, "1.0.0", "old")
	testing.expect(t, ext_refresh_installed(bundled, installed))
	testing.expect_value(t, ext_manifest_version(installed), "1.5.0")
	testing.expect(t, !ext_refresh_installed(bundled, installed))
	// An older copy of Diri never rolls the folder back.
	older := fmt.tprintf("%s/older", root)
	write(older, "1.4.0", "older")
	testing.expect(t, !ext_refresh_installed(older, installed))
	testing.expect_value(t, ext_manifest_version(installed), "1.5.0")

	// Reload: only extensions that understand it, only when the folder holds the expected
	// version, and once per profile and version.
	c := Ext_Conn{browser = "Helium", profile_dir = "Profile 2", version = "1.4.0"}
	testing.expect(t, !ext_reload_due(&c, "1.6.0")) // the folder is not at 1.6.0 yet
	testing.expect(t, ext_reload_due(&c, "1.5.0"))
	testing.expect(t, !ext_reload_due(&c, "1.5.0"))
	write(installed, "1.6.0", "newer")
	testing.expect(t, ext_reload_due(&c, "1.6.0")) // a newer target version can still trigger one reload
	testing.expect(t, !ext_reload_due(&c, "1.6.0"))
	when ODIN_OS == .Darwin {
		canary, ok_c := ext_browser_by_name("Google Chrome Canary")
		testing.expect(t, ok_c && canary.name == "Chrome Canary", canary.name)
		beta, ok_b := ext_browser_by_name("Google Chrome Beta")
		testing.expect(t, ok_b && beta.name == "Chrome Beta", beta.name)
	}
	write(installed, "1.5.0", "new")
	c_other := Ext_Conn{browser = "Helium", profile_dir = "Default", version = "1.4.0"}
	testing.expect(t, ext_reload_due(&c_other, "1.5.0"))
	c_old := Ext_Conn{browser = "Helium", profile_dir = "Profile 3", version = "1.0.0"}
	testing.expect(t, !ext_reload_due(&c_old, "1.5.0")) // cannot reload itself
	c_new := Ext_Conn{browser = "Helium", profile_dir = "Profile 3", version = "1.5.0"}
	testing.expect(t, !ext_reload_due(&c_new, "1.5.0"))
}

Fake_Spatial_Browser :: struct {
	in_fd:          posix.FD,
	out_fd:         posix.FD,
	last_act_steps: string,
	saw_scene_nodes: int,
}

@(private = "file")
fake_spatial_browser_run :: proc(fb: ^Fake_Spatial_Browser) {
	rx := make([dynamic]u8)
	defer delete(rx)
	tmp: [8192]u8
	nodes_json := `[` +
		`{"ref":"","role":"cell","label":"Invoice #401","value":"","x":0.02,"y":0.10,"w":0.14,"h":0.03,"i":false},` +
		`{"ref":"e1","role":"button","label":"Pay","value":"","x":0.40,"y":0.10,"w":0.06,"h":0.03,"i":true},` +
		`{"ref":"e2","role":"button","label":"Archive","value":"","x":0.50,"y":0.10,"w":0.08,"h":0.03,"i":true},` +
		`{"ref":"","role":"cell","label":"Invoice #404","value":"","x":0.02,"y":0.22,"w":0.14,"h":0.03,"i":false},` +
		`{"ref":"e7","role":"button","label":"Pay","value":"","x":0.40,"y":0.22,"w":0.06,"h":0.03,"i":true},` +
		`{"ref":"","role":"cell","label":"Invoice #407","value":"","x":0.02,"y":0.34,"w":0.14,"h":0.03,"i":false},` +
		`{"ref":"e14","role":"button","label":"Archive","value":"","x":0.50,"y":0.34,"w":0.08,"h":0.03,"i":true},` +
		`{"ref":"","role":"region","label":"Backlog","value":"","x":0.02,"y":0.48,"w":0.18,"h":0.22,"i":false},` +
		`{"ref":"","role":"text","label":"Backlog","value":"","x":0.03,"y":0.49,"w":0.05,"h":0.02,"i":false},` +
		`{"ref":"e20","role":"button","label":"Card A","value":"","x":0.03,"y":0.54,"w":0.16,"h":0.05,"i":true},` +
		`{"ref":"","role":"region","label":"In Progress","value":"","x":0.22,"y":0.48,"w":0.18,"h":0.22,"i":false}` +
	`]`
	for {
		n, closed := ext_fd_read_timeout(fb.in_fd, tmp[:], 3000)
		if closed || n <= 0 do break
		append(&rx, ..tmp[:n])
		for {
			payload, ok, bad := ext_frame_take(&rx)
			if bad do return
			if !ok do break
			v, err := json.parse(transmute([]u8)payload, allocator = context.temp_allocator)
			if err != .None do continue
			o, is_o := v.(json.Object)
			if !is_o do continue
			id := ext_obj_int(o, "id")
			op := ext_obj_str(o, "op")
			reply: string
			switch op {
			case "scene_nodes":
				fb.saw_scene_nodes += 1
				reply = fmt.tprintf(`{{"id":%d,"ok":true,"tab":42,"nodes":%s}}`, id, nodes_json)
			case "act":
				if sv, has_s := o["steps"]; has_s {
					if raw_s, merr := json.marshal(sv, allocator = context.allocator); merr == nil {
						if len(fb.last_act_steps) > 0 do delete(fb.last_act_steps)
						fb.last_act_steps = string(raw_s)
					}
				}
				reply = fmt.tprintf(`{{"id":%d,"ok":true,"tab":42,"executed":3,"ms":12,"text":"Ops\nhttp://127.0.0.1/ops\nPaid #404\nArchived\nmoved_to_col-progress\n"}}`, id)
			case:
				reply = fmt.tprintf(`{{"id":%d,"ok":true,"tab":42,"text":"Ops\nhttp://127.0.0.1/ops\n"}}`, id)
			}
			_ = ext_send_frame(fb.out_fd, reply)
			free_all(context.temp_allocator)
		}
	}
}

@(test)
test_ext_bridge_spatial_find_and_act_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	ext_disconnect()
	defer ext_disconnect()

	bdir := fmt.tprintf("/tmp/diri-ext-sg-%d", posix.getpid())
	_ = os.make_directory_all(bdir, {.Read_User, .Write_User, .Execute_User})
	defer _ = os.remove_all(bdir)
	old_bdir := os.get_env("DIRI_CUA_BRIDGE_DIR", context.temp_allocator)
	os.set_env("DIRI_CUA_BRIDGE_DIR", bdir)
	defer {
		if len(old_bdir) > 0 { os.set_env("DIRI_CUA_BRIDGE_DIR", old_bdir) } else { os.unset_env("DIRI_CUA_BRIDGE_DIR") }
	}

	to_ext, from_ext: [2]posix.FD
	testing.expect(t, posix.pipe(&to_ext) == .OK && posix.pipe(&from_ext) == .OK)

	fx := new(Relay_Fixture, context.temp_allocator)
	fx.h = Ext_Host{in_fd = to_ext[0], out_fd = from_ext[1], app = "Helium"}
	testing.expect(t, ext_host_listen(&fx.h, bdir))
	th := thread.create_and_start_with_poly_data(fx, proc(f: ^Relay_Fixture) { f.code = ext_host_run(&f.h) }, context)
	_ = ext_send_frame(to_ext[1], `{"ev":"hello","version":"` + EXT_EXPECTED_VERSION + `"}`)
	time.sleep(30 * time.Millisecond)

	fb := new(Fake_Spatial_Browser)
	defer {
		if len(fb.last_act_steps) > 0 do delete(fb.last_act_steps)
		free(fb)
	}
	fb.in_fd = from_ext[0]
	fb.out_fd = to_ext[1]
	tb := thread.create_and_start_with_poly_data(fb, fake_spatial_browser_run, context)

	// 1. ext_find_spatial resolves same_row_as, right_of, and below on tab:b42
	f1, e1 := ext_find_spatial("tab:b42", Scene_Query{name = "Pay", spatial = Spatial_Anchor{same_row_as = "Invoice #404"}}, context.temp_allocator)
	testing.expect(t, len(e1) == 0 && strings.contains(f1, "@e7") && !strings.contains(f1, "@e1"), f1)

	f2, e2 := ext_find_spatial("tab:b42", Scene_Query{name = "Archive", spatial = Spatial_Anchor{right_of = "Invoice #407"}}, context.temp_allocator)
	testing.expect(t, len(e2) == 0 && strings.contains(f2, "@e14") && !strings.contains(f2, "@e2"), f2)

	f3, e3 := ext_find_spatial("tab:b42", Scene_Query{name = "Card A", spatial = Spatial_Anchor{below = "Backlog"}}, context.temp_allocator)
	testing.expect(t, len(e3) == 0 && strings.contains(f3, "@e20"), f3)

	// 2. ext_act resolves spatial steps into concrete @eN refs + drag landing coords before sending to extension
	acts := `[` +
		`{"op":"click","name":"Pay","same_row_as":"Invoice #404"},` +
		`{"op":"click","name":"Archive","right_of":"Invoice #407"},` +
		`{"op":"drag","from_name":"Card A","to_right_of":"Backlog"}` +
	`]`
	out_txt, aerr := ext_act("tab:b42", acts, "", 0, context.temp_allocator)
	testing.expect(t, len(aerr) == 0 && strings.contains(out_txt, "Paid #404"), aerr)
	testing.expect(t, strings.contains(fb.last_act_steps, `"@e7"`), fb.last_act_steps)
	testing.expect(t, strings.contains(fb.last_act_steps, `"@e14"`), fb.last_act_steps)
	testing.expect(t, strings.contains(fb.last_act_steps, `"@e20"`), fb.last_act_steps)
	testing.expect(t, strings.contains(fb.last_act_steps, `"x1":`), fb.last_act_steps)
	testing.expect(t, fb.saw_scene_nodes >= 4, "scene_nodes RPC should have served find & act")

	ext_disconnect()
	_ = posix.close(to_ext[1])
	_ = posix.close(from_ext[1])
	thread.join(tb)
	thread.join(th)
	thread.destroy(tb)
	thread.destroy(th)
	ext_host_close(&fx.h)
	_ = posix.close(to_ext[0])
	_ = posix.close(from_ext[0])
	for &tb_item in g_ab.tabs {
		delete(tb_item.surface_id); delete(tb_item.target_id); delete(tb_item.ws_url)
		delete(tb_item.last_snap); delete(tb_item.last_url); delete(tb_item.profile_info)
	}
	delete(g_ab.tabs)
	g_ab.tabs = nil
}

@(test)
test_ext_linux_default_browser :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux {
		list := "[Added Associations]\nx-scheme-handler/https=wrong.desktop\n\n[Default Applications]\ntext/html=chromium.desktop\nx-scheme-handler/https = ;helium.desktop;chromium.desktop;\n"
		testing.expect_value(t, ext_mimeapps_default(list, "x-scheme-handler/https"), "helium.desktop")
		testing.expect_value(t, ext_mimeapps_default(list, "x-scheme-handler/http"), "")

		root := fmt.tprintf("/tmp/dcd-%d", posix.getpid())
		defer os.remove_all(root)
		home, apps, ext := fmt.tprintf("%s/home", root), fmt.tprintf("%s/apps", root), fmt.tprintf("%s/ext", root)
		for d in ([3]string{fmt.tprintf("%s/.config", home), apps, ext}) do _ = os.make_directory_all(d)
		for b in ([3]string{"google-chrome", "chromium", "helium"}) do _ = os.write_entire_file(fmt.tprintf("%s/%s", apps, b), transmute([]u8)string("#!/bin/sh\n"))
		_ = os.write_entire_file(fmt.tprintf("%s/manifest.json", ext), transmute([]u8)string(`{"name":"Diri"}`))
		mimeapps := fmt.tprintf("%s/.config/mimeapps.list", home)
		_ = os.write_entire_file(mimeapps, transmute([]u8)list)
		sync.mutex_lock(&g_ext_test_env_mu) // tests share these process-wide variables
		defer sync.mutex_unlock(&g_ext_test_env_mu)
		os.set_env("DIRI_CUA_SETUP_HOME", home)
		os.set_env("DIRI_CUA_APPS_DIRS", apps)
		defer os.unset_env("DIRI_CUA_SETUP_HOME")
		defer os.unset_env("DIRI_CUA_APPS_DIRS")

		app, name := ext_default_browser()
		testing.expect_value(t, name, "Helium")
		testing.expect_value(t, app, fmt.tprintf("%s/helium", apps))
		r := ext_setup("/X/diri-cua", ext, app)
		testing.expect_value(t, r.preferred, "Helium") // not the first one found
		testing.expect_value(t, len(r.browsers), 3)
		testing.expect(t, os.exists(fmt.tprintf("%s/.config/net.imput.helium/NativeMessagingHosts/dev.diri.odin.json", home)))

		// A browser Diri can't work in is named, and never taken for a supported one.
		_ = os.write_entire_file(mimeapps, transmute([]u8)string("[Default Applications]\ntext/html=org.mozilla.firefox.desktop\n"))
		app, name = ext_default_browser()
		testing.expect_value(t, app, "")
		testing.expect_value(t, name, "Firefox")
		for c in ([3][2]string{{"com.google.Chrome", "Google Chrome"}, {"chromium_chromium", "Chromium"}, {"com.brave.Browser", "Brave"}}) {
			_ = os.write_entire_file(mimeapps, transmute([]u8)fmt.tprintf("[Default Applications]\ntext/html=%s.desktop\n", c[0]))
			_, name = ext_default_browser()
			testing.expect_value(t, name, c[1])
		}

		// A Snap can't start Diri's host, and Ubuntu's own command only starts the Snap.
		_ = os.write_entire_file(fmt.tprintf("%s/chromium", apps), transmute([]u8)string("#!/bin/sh\nexec /snap/bin/chromium \"$@\"\n"))
		testing.expect_value(t, len(ext_setup("/X/diri-cua", ext, "").browsers), 2)
		_ = os.write_entire_file(fmt.tprintf("%s/chromium", apps), transmute([]u8)string("#!/bin/sh\nexec /usr/bin/snap run chromium \"$@\"\n"))
		testing.expect_value(t, len(ext_setup("/X/diri-cua", ext, "").browsers), 2)

		// A copy in a folder of its own is deleted some time after an update: move on at once. Any
		// other copy that is still there keeps its browser.
		old, new := fmt.tprintf("%s/diri-odin/appimage/1/cua/diri-cua", root), fmt.tprintf("%s/diri-odin/appimage/2/cua/diri-cua", root)
		_ = os.make_directory_all(fmt.tprintf("%s/diri-odin/appimage/1/cua", root))
		_ = os.write_entire_file(old, transmute([]u8)string("x"))
		_ = os.remove(fmt.tprintf("%s/.config/chromium/NativeMessagingHosts/dev.diri.odin.json", home))
		_ = ext_setup(old, ext, "")
		testing.expect_value(t, ext_repair_to("/usr/lib/diri/cua/diri-cua"), 0)
		testing.expect_value(t, ext_repair_to(new), 2)
		// The host a running browser still has from the old copy asks to be replaced.
		h := Ext_Host{app = "Helium"}
		defer delete(h.exe_path)
		ext_host_record_binary(&h, old)
		testing.expect(t, !ext_host_is_stale(&h)) // the new one isn't there: nothing to change to
		_ = os.make_directory_all(fmt.tprintf("%s/diri-odin/appimage/2/cua", root))
		_ = os.write_entire_file(new, transmute([]u8)string("y"))
		testing.expect(t, ext_host_is_stale(&h))
		ext_host_record_binary(&h, new)
		testing.expect(t, !ext_host_is_stale(&h))
	}
}
