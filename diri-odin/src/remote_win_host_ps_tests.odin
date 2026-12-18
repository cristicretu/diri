#+build windows
package diri

// remote_win_host.odin's scripts in a real PowerShell, behind cmd.exe as an SSH server starts it, with
// a user folder of the test's own.

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "../sysport/posix"

@(private = "file")
run_there :: proc(t: ^testing.T, home, script: string, input: []u8 = nil) -> string {
	pid, fd, efd, ok := remote_spawn_proc({"cmd.exe", "/c", fmt.tprintf("set USERPROFILE=%s&& %s", home, remote_windows_command(script))})
	if !testing.expect(t, ok, "cmd.exe starts") do return ""
	defer posix.close(efd)
	defer posix.close(fd)
	buf: [4096]u8
	for at := 0; at < len(input); {
		n := posix.write(fd, raw_data(input[at:]), c.size_t(len(input)) - c.size_t(at))
		if n > 0 do at += int(n)
		else do time.sleep(5 * time.Millisecond)
	}
	// The input stays open, as over ssh: the script must know where its bytes end.
	out := make([dynamic]u8, context.temp_allocator)
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 90 {
		pfd := posix.pollfd{fd = fd, events = {.IN}}
		if posix.poll(&pfd, 1, 500) <= 0 do continue
		n := posix.read(fd, &buf[0], len(buf))
		if n < 0 && posix.errno() == .EAGAIN do continue
		if n <= 0 do break
		append(&out, ..buf[:n])
	}
	if len(out) == 0 {
		n := posix.read(efd, &buf[0], len(buf))
		if n > 0 do testing.expectf(t, false, "PowerShell said: %s", string(buf[:n]))
	}
	posix.kill(pid, .SIGKILL)
	st: c.int
	posix.waitpid(pid, &st, {})
	return strings.trim_space(string(out[:]))
}

@(test)
test_win_host_scripts_install_and_find_the_helper :: proc(t: ^testing.T) {
	tmp, _ := strings.replace_all(os.get_env("TEMP", context.temp_allocator), "/", "\\", context.temp_allocator)
	home := fmt.tprintf("%s\\diri win é %d", tmp, posix.getpid())
	_ = os.make_directory_all(home)
	defer os.remove_all(home)

	data := make([]u8, 300_000, context.temp_allocator) // every byte value: nothing may be taken for text
	for &b, i in data do b = u8(i * 7 + i / 256)
	a := Remote_Artifact{platform = "windows-amd64", build = "00112233aabbccdd", sha = remote_sha256_hex(data)}

	p, ok := remote_windows_parse_probe(run_there(t, home, remote_windows_probe_script(a.build, a.sha)))
	testing.expect(t, ok && !p.ready)
	testing.expect_value(t, p.exe, fmt.tprintf("%s\\.diri-odin-host\\bin\\diri-odin-host-00112233aabbccdd.exe", home))
	testing.expect(t, p.arch == "AMD64" || p.arch == "ARM64")

	wrong := a
	wrong.sha = remote_sha256_hex(data[1:])
	testing.expect_value(t, run_there(t, home, remote_windows_install_script(wrong, len(data), "aa"), data), "DIRI-BADSUM")
	testing.expect(t, !os.exists(p.exe))

	testing.expect_value(t, run_there(t, home, remote_windows_install_script(a, len(data), "bb"), data), "DIRI-INSTALLED")
	got, _ := os.read_entire_file_from_path(p.exe, context.temp_allocator)
	testing.expect(t, string(got) == string(data))

	p, ok = remote_windows_parse_probe(run_there(t, home, remote_windows_probe_script(a.build, a.sha)))
	testing.expect(t, ok && p.ready)
}

@(test)
test_win_host_scripts_answer_the_phone :: proc(t: ^testing.T) {
	tmp, _ := strings.replace_all(os.get_env("TEMP", context.temp_allocator), "/", "\\", context.temp_allocator)
	home := fmt.tprintf("%s\\diri phone é %d", tmp, posix.getpid())
	_ = os.make_directory_all(fmt.tprintf("%s\\work\\näme's", home))
	_ = os.make_directory_all(fmt.tprintf("%s\\work\\.hidden", home))
	defer os.remove_all(home)
	fwd, _ := strings.replace_all(home, "\\", "/", context.temp_allocator)
	testing.expect_value(t, run_there(t, home, remote_windows_folders_script("~/work")), fmt.tprintf("%s/work\nnäme's", fwd))
	testing.expect_value(t, run_there(t, home, remote_windows_folders_script(fmt.tprintf("%s/work/näme's", fwd))), fmt.tprintf("%s/work/näme's", fwd))
	out := run_there(t, home, remote_windows_agents_script({"cmd", "no-such-agent"}))
	testing.expect(t, strings.has_suffix(strings.to_lower(out, context.temp_allocator), "/system32/cmd\nok"), out)

	// The setup page's question: an address or, on a machine without a card of its own, none.
	out = run_there(t, home, remote_windows_mac_script())
	lines := strings.split_lines(out, context.temp_allocator)
	testing.expect_value(t, lines[len(lines) - 1], "ok")
	if len(lines) > 1 {
		_, ok := wake_parse_mac(lines[0])
		testing.expect(t, ok && len(lines) == 2)
	}
}
