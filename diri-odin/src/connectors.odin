package diri

import "base:runtime"
import "core:compress/deflate"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// WhatsApp, Telegram, iMessage and Obsidian each need a helper program. Few people add one, and
// together they weigh more than the rest of Diri, so the app doesn't carry them: the one that is
// needed is downloaded the first time it is, for this system only.
//
// They are files of a release of their own (`connectors-N`, scripts/package_connectors.sh), not of
// Diri's, so an update of Diri doesn't download them again. connectors_pins.odin names the size and
// SHA-256 of each, and nothing else is ever run.
//
//   <data dir>/connectors/whatsapp-3f2a9c41d07b/diri-whatsapp

CONNECTOR_DOWNLOADS :: "https://github.com/cristicretu/diri/releases/download/" + CONNECTORS_TAG
CONNECTOR_CURL :: "/usr/bin/curl" when ODIN_OS == .Darwin else DESK_CURL

@(private = "file")
CONNECTOR_OS :: "macos" when ODIN_OS == .Darwin else "windows" when ODIN_OS == .Windows else "linux"
@(private = "file")
CONNECTOR_ARCH :: "arm64" when ODIN_ARCH == .arm64 else "x86_64"

Connector_Asset :: struct {
	key, os, arch: string,
	sha256:        string, // of the .gz
	gz_size, size: i64,
}

@(private = "file")
g_connector_fetch_mu: sync.Mutex // one download at a time; a second start waits and finds the file
@(private = "file")
g_connector_now_mu: sync.Mutex
@(private = "file")
g_connector_now: string // the key being downloaded, for Settings

connector_downloading :: proc() -> string {
	sync.mutex_guard(&g_connector_now_mu)
	return g_connector_now
}

@(private = "file")
connector_set_now :: proc(key: string) {
	sync.mutex_lock(&g_connector_now_mu)
	g_connector_now = key
	sync.mutex_unlock(&g_connector_now_mu)
	mcpx_changed()
}

connector_asset :: proc(key: string, os_name := CONNECTOR_OS, arch := CONNECTOR_ARCH) -> (Connector_Asset, bool) {
	for a in CONNECTOR_ASSETS do if a.key == key && a.os == os_name && a.arch == arch do return a, true
	return {}, false
}

@(private = "file")
connector_file :: proc(key: string) -> string {
	return fmt.tprintf("diri-%s%s", key, ODIN_OS == .Windows ? ".exe" : "")
}

@(private = "file")
connector_runs :: proc(path: string) -> bool {
	st, err := os.stat(path, context.temp_allocator)
	if err != nil || st.type != .Regular do return false
	when ODIN_OS == .Windows {
		return true
	} else {
		return (transmute(u32)st.mode & 0o111) != 0
	}
}

@(private = "file")
connector_dir :: proc(a: Connector_Asset) -> string {
	return fmt.tprintf("%s/connectors/%s-%s", diri_data_dir(context.temp_allocator), a.key, a.sha256[:12])
}

// The helper, if it is on this computer: the one named in the environment, one built from source
// beside the app or in the checkout, then the download.
connector_find :: proc(key, env: string, allocator := context.temp_allocator) -> (string, bool) {
	file := connector_file(key)
	cands := make([dynamic]string, 0, 6, context.temp_allocator)
	append(&cands, os.get_env(env, context.temp_allocator))
	exe_buf: [4096]u8
	if n := diri_exe_path(raw_data(exe_buf[:]), i32(len(exe_buf))); n > 0 {
		exe := string(exe_buf[:n])
		if slash := strings.last_index_any(exe, "/\\"); slash > 0 {
			append(&cands, fmt.tprintf("%s/%s/%s", exe[:slash], key, file), fmt.tprintf("%s/../Resources/%s/%s", exe[:slash], key, file))
		}
	}
	append(&cands, fmt.tprintf("build/%s/%s", key, file), fmt.tprintf("diri-odin/build/%s/%s", key, file))
	if a, ok := connector_asset(key); ok do append(&cands, fmt.tprintf("%s/%s", connector_dir(a), file))
	for c in cands do if len(c) > 0 && connector_runs(c) do return strings.clone(c, allocator), true
	return "", false
}

// The helper, downloaded first if it isn't here. Blocks, so never call it on the window's thread.
// `why` is what Settings says when it can't.
connector_ensure :: proc(key, name, env: string, allocator := context.temp_allocator) -> (path, why: string) {
	if p, ok := connector_find(key, env, allocator); ok do return p, ""
	a, has := connector_asset(key)
	if !has do return "", fmt.tprintf("%s isn't available on this computer.", name)
	sync.mutex_guard(&g_connector_fetch_mu)
	if p, ok := connector_find(key, env, allocator); ok do return p, ""
	connector_set_now(a.key)
	defer connector_set_now("")
	root := fmt.tprintf("%s/connectors", diri_data_dir(context.temp_allocator))
	if connector_fetch(a, fmt.tprintf("%s/%s", CONNECTOR_DOWNLOADS, connector_asset_name(a)), root) {
		return strings.clone(fmt.tprintf("%s/%s", connector_dir(a), connector_file(key)), allocator), ""
	}
	// Offline just after an update: the one from before still works.
	if dirs, err := os.read_all_directory_by_path(root, context.temp_allocator); err == nil {
		for d in dirs {
			if !strings.has_prefix(d.name, fmt.tprintf("%s-", key)) do continue
			if p := fmt.tprintf("%s/%s/%s", root, d.name, connector_file(key)); connector_runs(p) do return strings.clone(p, allocator), ""
		}
	}
	return "", fmt.tprintf("Couldn't download %s. Check your connection and try again.", name)
}

connector_asset_name :: proc(a: Connector_Asset) -> string {
	return fmt.tprintf("diri-%s-%s-%s.gz", a.key, a.os, a.arch)
}

// Downloads to a folder of its own, checks it, unpacks it, and only then gives it its name.
@(private = "file")
connector_fetch :: proc(a: Connector_Asset, url, root: string) -> bool {
	if err := os.make_directory_all(root, os.perm_number(0o700)); err != nil && !os.is_dir(root) do return false
	stage := fmt.tprintf("%s/.new-%s-%d", root, a.key, os.get_pid())
	_ = os.remove_all(stage)
	if err := os.make_directory(stage, os.perm_number(0o700)); err != nil do return false
	defer os.remove_all(stage)

	gz := fmt.tprintf("%s/part.gz", stage)
	proto := strings.has_prefix(url, "file://") ? "=file" : "=https" // file: tests only
	st, _, _, err := proc_exec(
		os.Process_Desc{command = {CONNECTOR_CURL, "-fsSL", "--proto", proto, "--connect-timeout", "15", "--max-time", "300", "-o", gz, url}},
		context.temp_allocator,
	)
	if err != nil || !st.exited || st.exit_code != 0 do return false
	if !desk_verify(gz, a.sha256, a.gz_size) do return false

	context.allocator = runtime.heap_allocator()
	packed, rerr := os.read_entire_file_from_path(gz, context.allocator)
	if rerr != nil do return false
	defer delete(packed)
	out: [dynamic]u8
	defer delete(out)
	if derr := deflate.inflate_gzip_from_bytes(&out, packed, int(a.size)); derr != nil do return false
	if i64(len(out)) != a.size do return false
	bin := fmt.tprintf("%s/%s", stage, connector_file(a.key))
	if os.write_entire_file(bin, out[:]) != nil do return false
	when ODIN_OS != .Windows {
		if os.chmod(bin, os.perm_number(0o700)) != nil do return false
	}
	_ = os.remove(gz)

	dst := fmt.tprintf("%s/%s-%s", root, a.key, a.sha256[:12])
	_ = os.remove_all(dst) // left without a program by someone: connector_find didn't take it
	if os.rename(stage, dst) != nil do return false
	if dirs, derr := os.read_all_directory_by_path(root, context.temp_allocator); derr == nil {
		keep := fmt.tprintf("%s-%s", a.key, a.sha256[:12])
		for d in dirs do if strings.has_prefix(d.name, fmt.tprintf("%s-", a.key)) && d.name != keep do _ = os.remove_all(fmt.tprintf("%s/%s", root, d.name))
	}
	return true
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_connector_pins :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for key in ([?]string{"whatsapp", "telegram", "obsidian", "imessage"}) {
		for sys in ([?][2]string{{"macos", "arm64"}, {"macos", "x86_64"}, {"linux", "x86_64"}, {"linux", "arm64"}, {"windows", "x86_64"}}) {
			a, ok := connector_asset(key, sys[0], sys[1])
			testing.expectf(t, ok == (key != "imessage" || sys[0] == "macos"), "%s on %s %s", key, sys[0], sys[1])
			if ok do testing.expect(t, len(a.sha256) == 64 && a.gz_size > 100_000 && a.size > a.gz_size, a.key)
		}
	}
}

@(test)
test_connector_download :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, _ := os.make_directory_temp("", "diri-connector-*", context.temp_allocator)
	defer os.remove_all(dir)
	root := fmt.tprintf("%s/connectors", dir)
	CONNECTOR_TEST_GZ := []u8{0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0xff, 0x53, 0x56, 0xd4, 0x4f, 0xca, 0xcc, 0xd3, 0x2f, 0xce, 0xe0, 0x4a, 0x4d, 0xce, 0xc8, 0x57, 0xc8, 0x48, 0xcd, 0xc9, 0xc9, 0xe7, 0x02, 0x00, 0x79, 0xd4, 0x3f, 0x17, 0x15, 0x00, 0x00, 0x00} // "#!/bin/sh\necho hello\n"
	src := fmt.tprintf("%s/x.gz", dir)
	testing.expect(t, os.write_entire_file(src, CONNECTOR_TEST_GZ) == nil)
	hex: [64]u8
	sha, _ := computer_use_sha256_file(src, &hex)
	a := Connector_Asset{key = "obsidian", sha256 = sha, gz_size = i64(len(CONNECTOR_TEST_GZ)), size = 21}
	url := strings.concatenate({ODIN_OS == .Windows ? "file:///" : "file://", src}, context.temp_allocator)
	bin := fmt.tprintf("%s/obsidian-%s/%s", root, sha[:12], connector_file("obsidian"))
	old := fmt.tprintf("%s/obsidian-000000000000", root)
	other := fmt.tprintf("%s/whatsapp-000000000000", root)
	_ = os.make_directory_all(old)
	_ = os.make_directory_all(other)

	// Another file than the pinned one, a wrong size, a missing one: nothing is left to run.
	bad := a
	bad.sha256 = "0000000000000000000000000000000000000000000000000000000000000000"
	testing.expect(t, !connector_fetch(bad, url, root))
	bad = a
	bad.size = 22
	testing.expect(t, !connector_fetch(bad, url, root))
	testing.expect(t, !connector_fetch(a, fmt.tprintf("%s-missing", url), root))
	left, _ := os.read_all_directory_by_path(root, context.temp_allocator)
	testing.expect_value(t, len(left), 2)

	testing.expect(t, connector_fetch(a, url, root))
	got, _ := os.read_entire_file_from_path(bin, context.temp_allocator)
	testing.expect_value(t, string(got), "#!/bin/sh\necho hello\n")
	testing.expect(t, connector_runs(bin))
	testing.expect(t, !os.exists(old), "the one before is removed")
	testing.expect(t, os.exists(other), "another connector stays")
}
