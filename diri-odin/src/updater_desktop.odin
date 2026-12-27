package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Updates on Linux and Windows. macOS has Sparkle (sparkle_bridge.m); here the app reads one JSON
// file, odin-release.json, which the release workflow (.github/workflows/odin-release.yml) writes
// for each release and the maintainer copies to the odin-latest release when it goes out
// (docs/releasing.md). It lists every Linux and Windows package with its URL, size and SHA-256.
//
//   AppImage           downloads the new AppImage beside the running one; "Restart to update"
//                      renames it over the old file and opens it once this app has quit.
//   Windows installer  downloads the new setup; "Restart to update" runs it silently. It waits for
//                      this app to quit, installs the new version beside the old one (the daemon
//                      may still be running from it) and opens it.
//   .deb, Windows zip  says that a newer version exists; "Download" opens its release page. A
//                      package manager or the person installs it.
//
// A download is kept only if its size and SHA-256 are the ones the feed lists, and the feed may
// only point at this repository's release downloads. Anything else is deleted and the row says the
// install failed; nothing unverified is ever run or renamed into place.
//
// Only release builds check (DIRI_RELEASE): a dev build never replaces itself with a release.

DESK_FEED_URL     :: "https://github.com/cristicretu/diri/releases/download/odin-latest/odin-release.json"
DESK_DOWNLOADS    :: "https://github.com/cristicretu/diri/releases/download/"
DESK_PAGES        :: "https://github.com/cristicretu/diri/releases/"
DESK_FIRST_CHECK  :: 20          // seconds after launch
DESK_EVERY        :: i64(6 * 60 * 60) // then every 6 hours, as Sparkle does on macOS
DESK_MAX_FEED     :: 256 * 1024
DESK_MAX_DOWNLOAD :: i64(1 << 30)
DESK_CURL         :: "curl.exe" when ODIN_OS == .Windows else "curl"

DESK_UPDATES :: (ODIN_OS == .Linux || ODIN_OS == .Windows) && #config(DIRI_RELEASE, false)

Desk_Kind :: enum u8 {
	None, // a build that doesn't update (dev, or an unknown layout)
	AppImage,
	Deb,
	Setup, // Windows, installed by the installer
	Zip, // Windows, unpacked by hand
}

Desk_Build :: struct {
	os, arch, format, url: string,
	sha256:                string,
	size:                  i64,
}

Desk_Feed :: struct {
	version, page: string,
	builds:        [dynamic]Desk_Build,
}

// What a check found, written by the worker thread and read on the main thread once it's done.
Desk_Job :: struct {
	busy:        bool, // a check is running (main thread only)
	downloading: bool, // atomic: the worker is fetching a package
	result:      Updater_Status,
	version:     [64]u8,
	version_len: int,
	page:        [512]u8,
	page_len:    int,
	staged:      [1024]u8, // the verified download, ready for "Restart to update"
	staged_len:  int,
}

Desk_State :: struct {
	kind:         Desk_Kind,
	current:      [64]u8,
	current_len:  int,
	next_check:   i64, // unix seconds; 0 = DESK_FIRST_CHECK after launch
	page:         [512]u8, // release page of the version found
	page_len:     int,
	staged:       [1024]u8,
	staged_len:   int,
	staged_ver:   [64]u8,
	staged_ver_n: int,
	job:          Desk_Job,
}

g_desk: Desk_State

desk_arch :: proc() -> string {
	#partial switch ODIN_ARCH {
	case .amd64: return "x86_64"
	case .arm64: return "aarch64"
	}
	return ""
}

desk_os :: proc() -> string {
	when ODIN_OS == .Windows do return "windows"
	return "linux"
}

desk_format :: proc(k: Desk_Kind) -> string {
	switch k {
	case .AppImage: return "appimage"
	case .Deb:      return "deb"
	case .Setup:    return "setup"
	case .Zip:      return "zip"
	case .None:
	}
	return ""
}

// How this copy was installed, from where it runs. `exe` uses forward slashes (diri_exe_path).
// `packaged`: the files the packages put beside the app are there (host/, licenses/), so a Windows
// build run from where it was built is not taken for an unpacked zip.
desk_kind_of :: proc(os_name, exe, appimage: string, packaged := true) -> Desk_Kind {
	if len(exe) == 0 do return .None
	if os_name == "windows" {
		lower := strings.to_lower(exe, context.temp_allocator)
		if strings.contains(lower, "/programs/diri/versions/") do return .Setup
		return packaged ? .Zip : .None
	}
	if len(appimage) > 0 && strings.has_suffix(strings.to_lower(appimage, context.temp_allocator), ".appimage") do return .AppImage
	if strings.has_prefix(exe, "/usr/lib/diri/") do return .Deb
	return .None
}

// Only lowercase hex, exactly 64 of it.
@(private = "file")
desk_is_sha256 :: proc(s: string) -> bool {
	if len(s) != 64 do return false
	for c in transmute([]u8)s do if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') do return false
	return true
}

// The feed, checked: every URL is one of this repository's release downloads. Strings are
// allocated with `allocator`.
desk_feed_parse :: proc(text: string, allocator := context.temp_allocator) -> (f: Desk_Feed, ok: bool) {
	v, err := json.parse(transmute([]u8)text, allocator = context.temp_allocator)
	if err != nil do return
	root, is_obj := v.(json.Object)
	if !is_obj || json_obj_int(root, "schema", 0) != 1 do return
	f.version = strings.clone(json_obj_str(root, "version"), allocator)
	f.page = strings.clone(json_obj_str(root, "page"), allocator)
	if !semver_parse(f.version).valid || !strings.has_prefix(f.page, DESK_PAGES) do return
	f.builds = make([dynamic]Desk_Build, allocator)
	arr, _ := root["builds"].(json.Array)
	for e in arr {
		o, is := e.(json.Object)
		if !is do continue
		b := Desk_Build {
			os     = strings.clone(json_obj_str(o, "os"), allocator),
			arch   = strings.clone(json_obj_str(o, "arch"), allocator),
			format = strings.clone(json_obj_str(o, "format"), allocator),
			url    = strings.clone(json_obj_str(o, "url"), allocator),
			sha256 = strings.clone(json_obj_str(o, "sha256"), allocator),
			size   = json_obj_i64(o, "size", 0),
		}
		if !strings.has_prefix(b.url, DESK_DOWNLOADS) || strings.contains(b.url, "..") do continue
		if !desk_is_sha256(b.sha256) || b.size <= 0 || b.size > DESK_MAX_DOWNLOAD do continue
		append(&f.builds, b)
	}
	return f, true
}

desk_pick :: proc(f: ^Desk_Feed, os_name, arch, format: string) -> (Desk_Build, bool) {
	for b in f.builds do if b.os == os_name && b.arch == arch && b.format == format do return b, true
	return {}, false
}

// Size first (cheap), then SHA-256. Fails closed: an unreadable file is a mismatch.
desk_verify :: proc(path, sha256: string, size: i64) -> bool {
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil || fi.size != size do return false
	hex: [64]u8
	got, ok := computer_use_sha256_file(path, &hex)
	return ok && got == sha256
}

// Where a verified download waits: beside the AppImage (so the swap is one rename on one file
// system), or in the data folder for the Windows installer. "" = this copy can't stage one.
desk_stage_path :: proc(kind: Desk_Kind, appimage, data_dir, version: string, allocator := context.temp_allocator) -> string {
	#partial switch kind {
	case .AppImage:
		slash := strings.last_index_byte(appimage, '/')
		if slash < 0 do return ""
		return fmt.aprintf("%s/.diri-%s.AppImage", appimage[:slash], version, allocator = allocator)
	case .Setup:
		return fmt.aprintf("%s/updates/diri-%s-setup.exe", data_dir, version, allocator = allocator)
	}
	return ""
}

// ── The check (worker thread) ────────────────────────────────────────────────

@(private = "file")
desk_curl :: proc(url, out_path: string) -> bool {
	st, _, _, err := proc_exec(
		os.Process_Desc{command = {DESK_CURL, "-fsSL", "--proto", "=https", "--max-time", "600", "-o", out_path, url}},
		context.temp_allocator,
	)
	return err == nil && st.exited && st.exit_code == 0
}

@(private = "file")
desk_set :: proc(buf: []u8, n: ^int, s: string) {n^ = copy(buf, s)}

@(private = "file")
desk_check_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_desk.job
	j.result, j.version_len, j.page_len, j.staged_len = .Error, 0, 0, 0

	data_dir := diri_ensure_data_dir()
	feed_tmp := fmt.tprintf("%s/.odin-release.%d.json", data_dir, os.get_pid())
	defer os.remove(feed_tmp)
	if !desk_curl(DESK_FEED_URL, feed_tmp) do return
	fi, serr := os.stat(feed_tmp, context.temp_allocator)
	if serr != nil || fi.size > DESK_MAX_FEED do return
	text, rerr := os.read_entire_file_from_path(feed_tmp, context.temp_allocator)
	if rerr != nil do return
	feed, ok := desk_feed_parse(string(text))
	if !ok do return

	current := string(g_desk.current[:g_desk.current_len])
	if semver_compare(current, feed.version) >= 0 {
		j.result = .Up_To_Date
		return
	}
	desk_set(j.version[:], &j.version_len, feed.version)
	desk_set(j.page[:], &j.page_len, feed.page)
	j.result = .Update_Available // the page, at least

	build, has := desk_pick(&feed, desk_os(), desk_arch(), desk_format(g_desk.kind))
	appimage := os.get_env("APPIMAGE", context.temp_allocator)
	dst := desk_stage_path(g_desk.kind, appimage, data_dir, feed.version)
	if !has || len(dst) == 0 do return
	if desk_verify(dst, build.sha256, build.size) { // already here from an earlier check
		desk_set(j.staged[:], &j.staged_len, dst)
		j.result = .Ready
		return
	}
	if g_desk.kind == .Setup do _ = os.make_directory(fmt.tprintf("%s/updates", data_dir))
	part := fmt.tprintf("%s.part", dst)
	defer os.remove(part)
	sync.atomic_store(&j.downloading, true)
	got := desk_curl(build.url, part)
	sync.atomic_store(&j.downloading, false)
	if !got do return // can't write there, or the network: the page still says where to get it
	if !desk_verify(part, build.sha256, build.size) {
		j.result = .Install_Failed
		return
	}
	when ODIN_OS != .Windows do _ = os.chmod(part, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	_ = os.remove(dst) // a stale or partial one (Windows won't rename over it)
	if os.rename(part, dst) != nil do return
	desk_set(j.staged[:], &j.staged_len, dst)
	j.result = .Ready
}

@(private = "file")
desk_check_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_desk.job
	j.busy = false
	u := &g_app.updater
	u.check_in_flight = false
	u.last_check_unix = diri_now_unix()
	g_desk.next_check = u.last_check_unix + DESK_EVERY
	ver := string(j.version[:j.version_len])
	g_desk.page_len = copy(g_desk.page[:], j.page[:j.page_len])
	if j.result == .Ready {
		g_desk.staged_len = copy(g_desk.staged[:], j.staged[:j.staged_len])
		g_desk.staged_ver_n = copy(g_desk.staged_ver[:], ver)
	}
	u.download_only = j.result == .Update_Available
	updater_set(u, j.result, ver)
	diri_os_request_render()
}

// ── App side (main thread) ───────────────────────────────────────────────────

desk_updater_init :: proc(current_version: string) {
	when !DESK_UPDATES do return
	buf: [4096]u8
	n := diri_exe_path(raw_data(buf[:]), i32(len(buf)))
	exe := string(buf[:max(n, 0)])
	dir := exe[:max(0, strings.last_index_byte(exe, '/'))]
	packaged := os.exists(fmt.tprintf("%s/host/manifest.tsv", dir)) && os.exists(fmt.tprintf("%s/licenses", dir))
	g_desk.kind = desk_kind_of(desk_os(), exe, os.get_env("APPIMAGE", context.temp_allocator), packaged)
	g_desk.current_len = copy(g_desk.current[:], current_version)
}

desk_updater_active :: proc() -> bool {
	when !DESK_UPDATES do return false
	return g_desk.kind != .None
}

// This copy replaces itself (AppImage, Windows installer); the others only point at a download.
desk_updater_installs :: proc() -> bool {return desk_updater_active() && (g_desk.kind == .AppImage || g_desk.kind == .Setup)}

desk_check_now :: proc() {
	if !desk_updater_active() || g_desk.job.busy || g_desk.staged_len > 0 do return
	if update_tx_is_busy(diri_data_dir(context.temp_allocator)) do return
	g_desk.job.busy = true
	updater_begin_check(&g_app.updater)
	diri_os_dispatch_async_bg(desk_check_work, desk_check_done, nil)
}

// Once per frame: the automatic checks, and "Downloading" while the worker fetches.
desk_updater_tick :: proc(u: ^Updater_State, elapsed: f64) {
	if !desk_updater_active() do return
	if g_desk.job.busy {
		if sync.atomic_load(&g_desk.job.downloading) && u.status == .Checking do updater_set(u, .Downloading, string(g_desk.job.version[:g_desk.job.version_len]))
		return
	}
	if g_desk.staged_len > 0 do return
	if g_desk.next_check == 0 {
		if elapsed < DESK_FIRST_CHECK {
			diri_os_request_render_after(f64(DESK_FIRST_CHECK - elapsed) * 1000 + 50)
			return
		}
	} else if diri_now_unix() < g_desk.next_check do return
	desk_check_now()
}

desk_staged_version :: proc(buf: []u8) -> string {
	if g_desk.staged_len == 0 do return ""
	return string(buf[:copy(buf, g_desk.staged_ver[:g_desk.staged_ver_n])])
}

desk_open_page :: proc() {
	page := string(g_desk.page[:g_desk.page_len])
	if !strings.has_prefix(page, DESK_PAGES) do return
	diri_os_open_url(strings.clone_to_cstring(page, context.temp_allocator))
}

// "Restart to update". The new copy opens once this one has quit; this one quits now.
desk_install_now :: proc() {
	staged := string(g_desk.staged[:g_desk.staged_len])
	if len(staged) == 0 do return
	data_dir := diri_ensure_data_dir()
	if update_tx_is_busy(data_dir) do return
	staged_ver := string(g_desk.staged_ver[:g_desk.staged_ver_n])
	cur_ver := string(g_desk.current[:g_desk.current_len])
	pid := os.get_pid()
	ok := false
	rolled_back := false
	#partial switch g_desk.kind {
	case .AppImage:
		app := os.get_env("APPIMAGE", context.temp_allocator)
		if len(app) > 0 {
			committed, tx, _ := update_tx_apply_and_verify(data_dir, app, staged, cur_ver, staged_ver)
			defer update_tx_destroy(&tx)
			if committed {
				// The new AppImage verified in trial mode; wait for this process to exit and launch it.
				wait := `i=0; while kill -0 "$1" 2>/dev/null && [ "$i" -lt 300 ]; do sleep 0.2; i=$((i+1)); done; exec "$2"`
				_, err := proc_start(os.Process_Desc{command = {"/bin/sh", "-c", wait, "sh", fmt.tprint(pid), app}})
				ok = err == nil
			} else if tx.phase == .Rolled_Back {
				rolled_back = true
			}
		}
	case .Setup:
		_, err := proc_start(os.Process_Desc{command = {staged, "/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART", fmt.tprintf("/DiriWaitPID=%d", pid), "/DiriRelaunch=1"}})
		ok = err == nil
	}
	if !ok {
		g_desk.staged_len = 0
		updater_set(&g_app.updater, .Install_Failed, staged_ver)
		if rolled_back {
			update_note_show_rollback(&g_un, staged_ver, cur_ver)
		}
		return
	}
	updater_set(&g_app.updater, .Installing, staged_ver)
	diri_os_quit()
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_desk_kind_of :: proc(t: ^testing.T) {
	testing.expect_value(t, desk_kind_of("linux", "/tmp/.mount_diriAb/usr/lib/diri/diri-odin", "/home/me/Apps/diri_2.0.1_x86_64.AppImage"), Desk_Kind.AppImage)
	testing.expect_value(t, desk_kind_of("linux", "/home/me/.local/share/diri-odin/appimage/2.0.1-abc/diri-odin", "/home/me/diri.AppImage"), Desk_Kind.AppImage)
	testing.expect_value(t, desk_kind_of("linux", "/usr/lib/diri/diri-odin", ""), Desk_Kind.Deb)
	testing.expect_value(t, desk_kind_of("linux", "/home/me/src/diri/diri-odin/build/linux/diri-odin", ""), Desk_Kind.None)
	testing.expect_value(t, desk_kind_of("linux", "/usr/lib/diri/diri-odin", "/home/me/not-an-image"), Desk_Kind.Deb)
	testing.expect_value(t, desk_kind_of("windows", "C:/Users/me/AppData/Local/Programs/Diri/versions/2.0.1/diri-odin.exe", ""), Desk_Kind.Setup)
	testing.expect_value(t, desk_kind_of("windows", "D:/tools/diri-2.0.1-windows-x86_64/diri-odin.exe", ""), Desk_Kind.Zip)
	testing.expect_value(t, desk_kind_of("windows", "D:/a/diri/diri-odin/build/windows/diri-odin.exe", "", false), Desk_Kind.None)
	testing.expect_value(t, desk_kind_of("linux", "", ""), Desk_Kind.None)
}

@(test)
test_desk_feed_parse :: proc(t: ^testing.T) {
	sha := "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	text := fmt.tprintf(`{{"schema":1,"version":"2.0.1","tag":"odin-v2.0.1","page":"https://github.com/cristicretu/diri/releases/tag/odin-v2.0.1","builds":[
		{{"os":"linux","arch":"x86_64","format":"appimage","url":"https://github.com/cristicretu/diri/releases/download/odin-v2.0.1/diri_2.0.1_x86_64.AppImage","sha256":"%s","size":1000}},
		{{"os":"linux","arch":"x86_64","format":"deb","url":"https://evil.example/diri.deb","sha256":"%s","size":1000}},
		{{"os":"linux","arch":"aarch64","format":"appimage","url":"https://github.com/cristicretu/diri/releases/download/odin-v2.0.1/x.AppImage","sha256":"NOTHEX","size":1000}},
		{{"os":"windows","arch":"x86_64","format":"setup","url":"https://github.com/cristicretu/diri/releases/download/odin-v2.0.1/../../x.exe","sha256":"%s","size":1000}},
		{{"os":"windows","arch":"x86_64","format":"zip","url":"https://github.com/cristicretu/diri/releases/download/odin-v2.0.1/diri-2.0.1-windows-x86_64.zip","sha256":"%s","size":0}}
	]}}`, sha, sha, sha, sha)
	f, ok := desk_feed_parse(text)
	testing.expect(t, ok)
	testing.expect_value(t, f.version, "2.0.1")
	testing.expect_value(t, len(f.builds), 1) // the bad host, bad hash, "..", and zero size are dropped
	b, has := desk_pick(&f, "linux", "x86_64", "appimage")
	testing.expect(t, has)
	testing.expect_value(t, b.size, i64(1000))
	_, has = desk_pick(&f, "linux", "x86_64", "deb")
	testing.expect(t, !has)

	_, ok = desk_feed_parse(`{"schema":2,"version":"2.0.1","page":"https://github.com/cristicretu/diri/releases/tag/x","builds":[]}`)
	testing.expect(t, !ok, "unknown schema")
	_, ok = desk_feed_parse(`{"schema":1,"version":"2.0.1","page":"https://evil.example/","builds":[]}`)
	testing.expect(t, !ok, "page elsewhere")
	_, ok = desk_feed_parse(`{"schema":1,"version":"latest","page":"https://github.com/cristicretu/diri/releases/tag/x","builds":[]}`)
	testing.expect(t, !ok, "no version")
	_, ok = desk_feed_parse(`not json`)
	testing.expect(t, !ok)
}

@(test)
test_desk_verify :: proc(t: ^testing.T) {
	dir := fmt.tprintf("%s/desk-verify-%d", diri_data_dir(context.temp_allocator), os.get_pid())
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/pkg", dir)
	_ = os.write_entire_file(path, "diri")
	wrong := "0000000000000000000000000000000000000000000000000000000000000000"
	hex: [64]u8
	real, _ := computer_use_sha256_file(path, &hex)
	testing.expect(t, desk_verify(path, real, 4))
	testing.expect(t, !desk_verify(path, real, 5), "size")
	testing.expect(t, !desk_verify(path, wrong, 4), "hash")
	testing.expect(t, !desk_verify(fmt.tprintf("%s/missing", dir), real, 4), "missing")
}

@(test)
test_desk_stage_path :: proc(t: ^testing.T) {
	testing.expect_value(t, desk_stage_path(.AppImage, "/home/me/Apps/diri_2.0.0_x86_64.AppImage", "/home/me/.diri-odin", "2.0.1"), "/home/me/Apps/.diri-2.0.1.AppImage")
	testing.expect_value(t, desk_stage_path(.Setup, "", "C:/Users/me/.diri-odin", "2.0.1"), "C:/Users/me/.diri-odin/updates/diri-2.0.1-setup.exe")
	testing.expect_value(t, desk_stage_path(.Deb, "", "/home/me/.diri-odin", "2.0.1"), "")
	testing.expect_value(t, desk_stage_path(.AppImage, "noslash", "", "2.0.1"), "")
}

@(test)
test_desk_prerelease_order :: proc(t: ^testing.T) {
	testing.expect_value(t, semver_compare("2.0.0-beta.9", "2.0.0"), -1)
	testing.expect_value(t, semver_compare("2.0.0", "2.0.1"), -1)
	testing.expect_value(t, semver_compare("2.0.1", "2.0.1"), 0)
}
