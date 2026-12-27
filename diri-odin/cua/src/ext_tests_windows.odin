#+build windows
package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_ext_frame_and_ids_windows :: proc(t: ^testing.T) {
	buf := make([dynamic]u8, context.temp_allocator)
	append(&buf, ..ext_frame_encode(`{"a":1}`))
	append(&buf, ..ext_frame_encode(`{"b":"ok"}`)[:5])
	p, ok, bad := ext_frame_take(&buf)
	testing.expect(t, ok && !bad)
	testing.expect_value(t, p, `{"a":1}`)
	_, ok, bad = ext_frame_take(&buf)
	testing.expect(t, !ok && !bad)

	testing.expect_value(t, ext_reply_id(`{"id":42,"ok":true}`), i64(42))
	testing.expect_value(t, ext_app_name_from_path(`C:\Program Files\Google\Chrome\Application\chrome.exe`), "Google Chrome")
	testing.expect_value(t, ext_app_name_from_path(`C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe`), "Microsoft Edge")
	testing.expect_value(t, ext_tag("Google Chrome"), "google-chrome")
}

@(test)
test_ext_setup_windows_manifests :: proc(t: ^testing.T) {
	root := fmt.tprintf("%s/dcs-win-%d", cua_tmp_dir(), os.get_pid())
	defer os.remove_all(root)
	home := fmt.tprintf("%s/home", root)
	apps := fmt.tprintf("%s/apps", root)
	ext := fmt.tprintf("%s/ext", root)
	_ = os.make_directory_all(fmt.tprintf("%s/Google/Chrome/Application", apps))
	_ = os.write_entire_file(fmt.tprintf("%s/Google/Chrome/Application/chrome.exe", apps), transmute([]u8)string("MZ"))
	_ = os.make_directory_all(fmt.tprintf("%s/icons", ext))
	_ = os.write_entire_file(fmt.tprintf("%s/manifest.json", ext), transmute([]u8)string(`{"name":"Diri"}`))
	_ = os.write_entire_file(fmt.tprintf("%s/icons/16.png", ext), transmute([]u8)string("png"))

	os.set_env("DIRI_CUA_SETUP_HOME", home)
	os.set_env("DIRI_CUA_APPS_DIRS", apps)
	defer os.unset_env("DIRI_CUA_SETUP_HOME")
	defer os.unset_env("DIRI_CUA_APPS_DIRS")

	r := ext_setup(`C:\Diri\diri-cua.exe`, ext, "")
	testing.expect_value(t, r.error, "")
	testing.expect_value(t, len(r.browsers), 1)
	testing.expect_value(t, r.preferred, "Google Chrome")
	mpath := fmt.tprintf("%s/AppData/Local/Diri Odin/NativeMessagingHosts/google-chrome/dev.diri.odin.json", home)
	m, err := os.read_entire_file_from_path(mpath, context.temp_allocator)
	testing.expect(t, err == nil)
	v, perr := json.parse(m, allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	o := v.(json.Object)
	testing.expect_value(t, ext_obj_str(o, "path"), `C:\Diri\diri-cua.exe`)
	testing.expect(t, os.exists(fmt.tprintf("%s/AppData/Local/Diri Odin/browser-extension/icons/16.png", home)))
	testing.expect(t, ext_setup_done())

	// Per-version Windows installs under Diri\versions\<ver>\ move native hosts forward on repair
	// and mark the old running host stale once the new binary exists.
	old := fmt.tprintf("%s\\Programs\\Diri\\versions\\2.0.0\\cua\\diri-cua.exe", root)
	new := fmt.tprintf("%s\\Programs\\Diri\\versions\\2.0.1\\cua\\diri-cua.exe", root)
	_ = os.make_directory_all(fmt.tprintf("%s\\Programs\\Diri\\versions\\2.0.0\\cua", root))
	_ = os.write_entire_file(old, transmute([]u8)string("MZ1"))
	_ = ext_setup(old, ext, "")
	testing.expect_value(t, ext_repair_to(new), 1)
	h := Ext_Host{app = "Google Chrome"}
	defer delete(h.exe_path)
	ext_host_record_binary(&h, old)
	testing.expect(t, !ext_host_is_stale(&h)) // new binary doesn't exist yet
	_ = os.make_directory_all(fmt.tprintf("%s\\Programs\\Diri\\versions\\2.0.1\\cua", root))
	_ = os.write_entire_file(new, transmute([]u8)string("MZ2"))
	testing.expect(t, ext_host_is_stale(&h))
	ext_host_record_binary(&h, new)
	testing.expect(t, !ext_host_is_stale(&h))
}

@(test)
test_ext_host_windows_tcp_listen_and_dial :: proc(t: ^testing.T) {
	dir := fmt.tprintf("%s/dcx-win-%d", cua_tmp_dir(), os.get_pid())
	defer os.remove_all(dir)
	h := Ext_Host{app = "Google Chrome"}
	testing.expect(t, ext_host_listen(&h, dir))
	defer ext_host_close(&h)
	testing.expect(t, h.listen_port > 0 && os.exists(h.sock_path))
	cands := ext_socket_candidates(dir, context.temp_allocator)
	testing.expect_value(t, len(cands), 1)
	fd, refused := ext_dial(h.sock_path)
	testing.expect(t, !refused && ext_fd_valid(fd))
	ext_fd_close(fd)
}
