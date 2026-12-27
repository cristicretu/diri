package diri

// More than one Diri on a Mac around the cut-over (docs/cutover.md):
//
//   Diri 1.0   com.dirijor.diri, executable `diri`
//   beta       com.diri.odin ("Diri Odin"), executable `diri-odin`
//   cut-over   com.dirijor.diri (named diri), executable `diri-odin`, with 1.0's bin/ inside
//
// The beta and the cut-over build share ~/.diri-odin and its one daemon. The newer build's daemon
// serves both: when the running daemon belongs to another copy that is older or gone, it moves to
// this build by the same handoff an update uses, so agents and terminals keep running and the old
// copy can be deleted. Only one of the two windows is open at a time, because both save the same
// layout: the cut-over build quits a running beta; a beta opened while the cut-over build runs
// brings that forward instead.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "../sysport/posix"
import "core:testing"

CUTOVER_BUNDLE_ID :: "com.dirijor.diri"
BETA_BUNDLE_ID :: "com.diri.odin"
ODIN_EXE_NAME :: "diri-odin"

// How long 1.0's bundle stays next to ours after the update, so going back is one rename.
D1_PREVIOUS_KEEP_S :: i64(7 * 86400)

// "/A/diri.app" for a path inside it; "" when the path is not in an app.
bundle_of_path :: proc(path: string) -> string {
	i := strings.index(path, ".app/")
	return i < 0 ? "" : path[:i + 4]
}

// Whether `path`, inside an app called diri, belongs to Diri 1.0. The cut-over build keeps 1.0's
// name and carries its bin/, so the name alone no longer says which one it is.
path_is_diri1 :: proc(path: string) -> bool {
	// 1.0's bundle after the update, still running from where it was moved to.
	if strings.contains(path, ".app.diri-previous/") do return true
	b := bundle_of_path(path)
	if len(b) == 0 do return false
	name := strings.to_lower(b[strings.last_index_byte(b, '/') + 1:len(b) - 4], context.temp_allocator)
	if name != "diri" && name != "dirijor" do return false
	rest := path[len(b):]
	for ours in ([]string{"/Contents/MacOS/" + ODIN_EXE_NAME, "/Contents/Resources/host/", "/Contents/Resources/cua/", "/Contents/Frameworks/"}) {
		if strings.has_prefix(rest, ours) do return false
	}
	return true
}

bundle_string :: proc(app, key: string) -> string {
	buf: [256]u8
	n := diri_bundle_string(strings.clone_to_cstring(app, context.temp_allocator), strings.clone_to_cstring(key, context.temp_allocator), raw_data(buf[:]), i32(len(buf)))
	return n > 0 ? strings.clone(string(buf[:n]), context.temp_allocator) : ""
}

// Leading integer of CFBundleVersion: "2026121001", or 1.0's "20261119.210318".
build_number_of :: proc(v: string) -> i64 {
	s := v
	if i := strings.index_byte(s, '.'); i >= 0 do s = s[:i]
	n, ok := strconv.parse_i64(s, 10)
	return ok ? n : 0
}

// Should this build's daemon take over from the one running `their_exe`?
daemon_take_over :: proc(my_exe, their_exe: string, their_exists: bool, my_build, their_build: i64) -> bool {
	if len(bundle_of_path(my_exe)) == 0 || len(their_exe) == 0 || my_exe == their_exe do return false
	if !their_exists do return true
	if len(bundle_of_path(their_exe)) == 0 do return false // a build run from a folder: someone is testing it
	return my_build > their_build
}

// Background: asks the daemon whose binary it runs, and moves it here when that copy is older.
daemon_take_over_run :: proc(sock: string) -> bool {
	mine := daemon_self_exe()
	my_app := bundle_of_path(mine)
	if len(my_app) == 0 do return false
	c, ok := cli_connect(sock)
	if !ok do return false
	defer cli_close(&c)
	cli_send(&c, `{"op":"daemon_status"}`)
	o, got, _ := cli_wait(&c, {"daemon_status"}, 5000)
	if !got do return false
	theirs := json_obj_str(o, "exe", "")
	their_app := bundle_of_path(theirs)
	if !daemon_take_over(mine, theirs, os.exists(theirs), build_number_of(bundle_string(my_app, "CFBundleVersion")), len(their_app) > 0 ? build_number_of(bundle_string(their_app, "CFBundleVersion")) : 0) do return false
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"daemon_upgrade","exe":`)
	json_write_str(&sb, mine)
	strings.write_byte(&sb, '}')
	cli_send(&c, strings.to_string(sb))
	_, done, _ := cli_wait(&c, {"daemon_upgraded", "daemon_upgrade"}, 20000)
	return done
}

// ── 1.0's bundle after the update ────────────────────────────────────────────

// 1.0's updater (0.12) leaves the bundle it replaced at "diri.app.diri-previous" and the new app
// removes it. Returns the path to remove, or "".
diri1_previous_due :: proc(my_app: string, now: i64) -> string {
	if len(my_app) == 0 do return ""
	prev := fmt.tprintf("%s.diri-previous", my_app)
	st: posix.stat_t
	if posix.lstat(strings.clone_to_cstring(prev, context.temp_allocator), &st) != .OK do return ""
	if !posix.S_ISDIR(st.st_mode) do return ""
	// Renaming the bundle set its change time, so that is when the update happened.
	if now - i64(st.st_ctim.tv_sec) < D1_PREVIOUS_KEEP_S do return ""
	if bundle_string(prev, "CFBundleIdentifier") != CUTOVER_BUNDLE_ID do return ""
	return prev
}

// Other leftovers of the beta: its path in the browsers' native messaging files. Setup wrote
// them, so a browser that was never set up stays untouched (cua/src/ext_setup.odin).
@(private = "file")
copies_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	_ = daemon_take_over_run(g_copies_sock)
	buf: [4096]u8
	if n := diri_os_main_bundle(raw_data(buf[:]), i32(len(buf))); n > 0 {
		if prev := diri1_previous_due(string(buf[:n]), diri_now_unix()); len(prev) > 0 do _ = os.remove_all(prev)
	}
	if bin, found := computer_use_discover_binary("", context.temp_allocator); found && computer_use_is_native_binary(bin) {
		_, _, _, _ = proc_exec(os.Process_Desc{command = []string{bin, "browser-repair"}}, context.temp_allocator)
	}
}

@(private = "file")
copies_done :: proc "c" (_: rawptr) {}

@(private = "file")
g_copies_sock: string

// Whether the running program is an installed Diri and not a build someone runs from its folder.
linux_exe_is_installed :: proc(exe, appimage: string) -> bool {
	return len(appimage) > 0 || strings.has_prefix(exe, "/usr/") || strings.has_prefix(exe, "/opt/") || strings.has_prefix(exe, "/nix/store/") || strings.contains(exe, "/diri-odin/appimage/")
}

windows_exe_is_installed :: proc(exe: string) -> bool {
	low := strings.to_lower(exe, context.temp_allocator)
	return strings.contains(low, "\\programs\\diri\\") || strings.contains(low, "/programs/diri/") ||
		strings.contains(low, "\\diri\\versions\\") || strings.contains(low, "/diri/versions/")
}

// After the first frame, once. Only an installed app on the real socket: a bare binary, a test or
// a scratch --sock never touches another copy.
odin_copies_start :: proc(sock: string) {
	when UPDATE_NOTE_DEV do return // update_note_dev.odin: it has nothing to do with the other copies
	buf: [4096]u8
	if diri_os_main_bundle(raw_data(buf[:]), i32(len(buf))) <= 0 {
		// Linux and Windows have no bundles, and an update leaves the browsers' extension behind the same way.
		when ODIN_OS == .Linux {
			if !linux_exe_is_installed(daemon_self_exe(), os.get_env("APPIMAGE", context.temp_allocator)) do return
		} else when ODIN_OS == .Windows {
			if !windows_exe_is_installed(daemon_self_exe()) do return
		} else {
			return
		}
	}
	if sock != diri_default_sock_path(context.temp_allocator) || os.get_env("DIRI_OFFSCREEN", context.temp_allocator) == "1" do return
	g_copies_sock = strings.clone(sock)
	diri_os_dispatch_async_bg(copies_work, copies_done, nil)
}

// Before the window opens. True when the other copy is already up and this one should leave.
odin_copies_yield :: proc(custom_sock: bool) -> bool {
	if custom_sock || os.get_env("DIRI_OFFSCREEN", context.temp_allocator) == "1" do return false
	buf: [4096]u8
	n := diri_os_main_bundle(raw_data(buf[:]), i32(len(buf)))
	if n <= 0 do return false
	switch bundle_string(string(buf[:n]), "CFBundleIdentifier") {
	case CUTOVER_BUNDLE_ID:
		_ = diri_os_other_copy(BETA_BUNDLE_ID, ODIN_EXE_NAME, 1)
	case BETA_BUNDLE_ID: // Diri 1.0 itself (executable `diri`) is welcome next to a beta
		return diri_os_other_copy(CUTOVER_BUNDLE_ID, ODIN_EXE_NAME, 2)
	}
	return false
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_path_is_diri1_tells_the_two_diri_apps_apart :: proc(t: ^testing.T) {
	for p in ([]string{
		"/Users/x/Applications/diri.app/Contents/MacOS/diri",
		"/Applications/diri.app/Contents/Resources/bin/diri-holder",
		"/Applications/Dirijor.app/Contents/MacOS/Dirijor",
		"/Applications/diri.app.diri-previous/Contents/Resources/bin/dirijord-rs",
	}) {
		testing.expect(t, path_is_diri1(p), p)
	}
	for p in ([]string{
		"/Applications/diri.app/Contents/MacOS/diri-odin",
		"/Applications/diri.app/Contents/Resources/cua/diri-cua",
		"/Applications/diri.app/Contents/Resources/host/diri-odin-host-darwin-arm64",
		"/Applications/Diri Odin.app/Contents/MacOS/diri-odin",
		"/opt/homebrew/bin/fish",
	}) {
		testing.expect(t, !path_is_diri1(p), p)
	}
}

@(test)
test_linux_installed_app_is_told_from_a_build :: proc(t: ^testing.T) {
	testing.expect(t, linux_exe_is_installed("/nix/store/abc-diri-2.0.0/lib/diri/diri-odin", ""))
	testing.expect(t, linux_exe_is_installed("/usr/lib/diri/diri-odin", ""))
	testing.expect(t, linux_exe_is_installed("/tmp/.mount_diriAb/usr/lib/diri/diri-odin", "/home/me/diri.AppImage"))
	testing.expect(t, linux_exe_is_installed("/home/me/.local/share/diri-odin/appimage/2.0.0-g123/diri-odin", ""))
	testing.expect(t, !linux_exe_is_installed("/home/me/src/diri/diri-odin/build/diri-odin", ""))

	testing.expect(t, windows_exe_is_installed(`C:\Users\sam\AppData\Local\Programs\Diri\versions\2.0.0\diri-odin.exe`))
	testing.expect(t, !windows_exe_is_installed(`C:\src\diri\diri-odin\build\windows\diri-odin.exe`))
}

@(test)
test_the_newer_copy_owns_the_daemon :: proc(t: ^testing.T) {
	cut :: "/Applications/diri.app/Contents/MacOS/diri-odin"
	beta :: "/Applications/Diri Odin.app/Contents/MacOS/diri-odin"
	testing.expect(t, daemon_take_over(cut, beta, true, 2026121001, 230))
	testing.expect(t, !daemon_take_over(beta, cut, true, 230, 2026121001))
	testing.expect(t, daemon_take_over(beta, cut, false, 230, 0), "the other copy was deleted")
	testing.expect(t, !daemon_take_over(cut, cut, true, 2, 1), "same path: an ordinary update (hello)")
	testing.expect(t, !daemon_take_over("/src/build/diri-odin", beta, true, 9, 1), "a bare build takes nothing")
	testing.expect(t, !daemon_take_over(cut, "/src/build/diri-odin", true, 9, 0), "nor is one replaced")
	testing.expect_value(t, build_number_of("20261119.210318"), 20261119)
	testing.expect(t, build_number_of("2026121001") > build_number_of("20261119.210318"))
}

@(test)
test_diri1_previous_bundle_is_kept_a_week :: proc(t: ^testing.T) {
	dir := fmt.tprintf("/tmp/diri-prev-%d", posix.getpid())
	_ = os.make_directory(dir)
	defer os.remove_all(dir)
	app := fmt.tprintf("%s/diri.app", dir)
	now := diri_now_unix()
	testing.expect_value(t, diri1_previous_due(app, now + 30 * 86400), "")
	prev := fmt.tprintf("%s.diri-previous", app)
	_ = os.make_directory(prev)
	_ = os.make_directory(fmt.tprintf("%s/Contents", prev))
	plist :: `<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>%s</string></dict></plist>`
	_ = os.write_entire_file(fmt.tprintf("%s/Contents/Info.plist", prev), transmute([]u8)fmt.tprintf(plist, "com.other.app"))
	testing.expect_value(t, diri1_previous_due(app, now + 30 * 86400), "")
	_ = os.write_entire_file(fmt.tprintf("%s/Contents/Info.plist", prev), transmute([]u8)fmt.tprintf(plist, CUTOVER_BUNDLE_ID))
	testing.expect_value(t, diri1_previous_due(app, now + 6 * 86400), "")
	testing.expect_value(t, diri1_previous_due(app, now + 8 * 86400), prev)
}
