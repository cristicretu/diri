package diri

import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "../sysport/posix"

@(private = "file")
BUILD :: "00112233aabbccdd"
@(private = "file")
SHA :: "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"

@(private = "file")
probe_line :: proc(arch, ready, shell, exe: string) -> string {
	s, _ := base64.encode(transmute([]u8)shell, allocator = context.temp_allocator)
	e, _ := base64.encode(transmute([]u8)exe, allocator = context.temp_allocator)
	return fmt.tprintf("DIRI-WIN %s %s %s %s\r", arch, ready, s, e)
}

// cmd.exe takes 8191 characters; what isn't a letter, a digit or one of "+/=" could mean something to
// one of the shells.
@(test)
test_win_host_commands_fit_and_are_plain :: proc(t: ^testing.T) {
	a := Remote_Artifact{platform = "windows-amd64", build = BUILD, sha = SHA}
	for script in ([]string{remote_windows_probe_script(BUILD, SHA), remote_windows_install_script(a, 123456, "ffffffffffffffff"), remote_windows_agents_script({"claude", "codex", "agy"}), remote_windows_folders_script("~/work"), remote_windows_mac_script(), remote_windows_agent_install_script("irm https://claude.ai/install.ps1 | iex", "claude"), remote_windows_agent_install_script("npm install -g @github/copilot", "copilot")}) {
		cmd := remote_windows_command(script)
		testing.expectf(t, len(cmd) < 8000, "%d characters", len(cmd))
		enc := cmd[strings.last_index_byte(cmd, ' ') + 1:]
		for c in transmute([]u8)enc do testing.expect(t, (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '+' || c == '/' || c == '=')
		back, _ := base64.decode(enc, allocator = context.temp_allocator)
		testing.expect_value(t, len(back), 2 * len(script))
		for i in 0 ..< len(script) do testing.expect(t, back[2 * i] == script[i] && back[2 * i + 1] == 0)
		testing.expect(t, !strings.contains(script, "{{") && !strings.contains(script, "%!"))
	}
	inst := remote_windows_install_script(a, 123456, "ffffffffffffffff")
	testing.expect(t, strings.contains(inst, "try{") && strings.contains(inst, "catch{}") && strings.contains(inst, "[Console]::OpenStandardInput()") && strings.contains(inst, "finally{$o.Close()}"))
}

@(test)
test_win_host_probe_and_serve_command :: proc(t: ^testing.T) {
	EXE :: `C:\Users\Ana Pop\.diri-odin-host\bin\diri-odin-host-00112233aabbccdd.exe`
	p, ok := remote_windows_parse_probe(probe_line("AMD64", "1", "cmd.exe", EXE))
	testing.expect(t, ok && p.ready && p.shell == .Cmd && p.arch == "AMD64")
	testing.expect_value(t, remote_windows_serve_command(p), `"` + EXE + `" serve ready`)

	p, ok = remote_windows_parse_probe(probe_line("ARM64", "0", `C:\Program Files\Git\bin\bash.exe`, EXE))
	testing.expect(t, ok && !p.ready && p.shell == .Posix)
	testing.expect_value(t, remote_windows_serve_command(p), `'C:/Users/Ana Pop/.diri-odin-host/bin/diri-odin-host-00112233aabbccdd.exe' serve ready`)

	for shell in ([]string{`C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe`, `C:\Program Files\PowerShell\7\PWSH.EXE`}) {
		p, ok = remote_windows_parse_probe(probe_line("AMD64", "1", shell, EXE))
		testing.expect(t, ok && p.shell == .PowerShell)
		testing.expect_value(t, remote_windows_serve_command(p), "")
	}
	// A path that could end the quotes around it is never put on a command line.
	for bad in ([]string{"", "C:", "/home/me/x.exe", `1:\x.exe`, "C:\\a\x00b\\x.exe", `C:\a" & calc & "\x.exe`, `C:\it's\x.exe`, `C:\%TEMP%\x.exe`}) {
		_, ok = remote_windows_parse_probe(probe_line("AMD64", "1", "cmd.exe", bad))
		testing.expectf(t, !ok, "%q", bad)
	}
	// Scoped npm packages and URLs must be single-quoted inside the inner PowerShell script so
	// PowerShell never parses `@scope/pkg` as splatting syntax.
	npm_ps := remote_windows_agent_install_script("npm install -g @google/gemini-cli", "gemini")
	testing.expect(t, strings.contains(npm_ps, "npm.cmd install -g ''@google/gemini-cli''"), npm_ps)
	irm_ps := remote_windows_agent_install_script("irm https://cursor.com/install?win32=true | iex", "cursor-agent")
	testing.expect(t, strings.contains(irm_ps, "irm ''https://cursor.com/install?win32=true'' | iex"), irm_ps)
	for bad in ([]string{"DIRI-WIN", "DIRI-WIN AMD64 1 x", "DIRI-READY", ""}) {
		_, ok = remote_windows_parse_probe(bad)
		testing.expect(t, !ok)
	}
}

@(test)
test_win_host_platform_keys :: proc(t: ^testing.T) {
	testing.expect_value(t, remote_platform_key("MINGW64_NT-10.0-26100", "x86_64"), "windows-amd64")
	testing.expect_value(t, remote_platform_key("MSYS_NT-10.0-26100", "x86_64"), "windows-amd64")
	testing.expect_value(t, remote_platform_key("Linux", "x86_64"), "linux-amd64") // WSL too
	// The script other hosts get never mentions the Windows helper.
	arts := []Remote_Artifact{{platform = "linux-amd64", build = BUILD, sha = "aaaaaaaaaaaaaaaa"}, {platform = "windows-amd64", build = BUILD, sha = SHA}}
	s := remote_exec_script(arts)
	testing.expect(t, strings.contains(s, "aaaaaaaaaaaaaaaa") && !strings.contains(s, SHA))
}

// phone_directories's Unix script and argument encoding must never contain cmd.exe command
// separators or quoting breakers (&, |, <, >, ^, quotes, %) before a Windows host is identified.
@(test)
test_phone_dirs_unix_script_safe_for_cmd_and_sh :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect(t, strings.index_any(PHONE_DIRS_UNIX_SCRIPT, "&|<>^'") < 0)
	for bad in ([]string{"~&calc", "~|whoami", "~&&echo hi", `~/a'b"c`, "~/R&D/%20/0123", "~/$(id)/`id`"}) {
		esc := phone_host_sh_escape(bad)
		testing.expectf(t, strings.index_any(esc, "&|<>^%'\"$` ") < 0, "%q -> %q", bad, esc)
	}
	when ODIN_OS != .Windows {
		root := fmt.tprintf("/tmp/diri-phone-dirs-%d", posix.getpid())
		sub := fmt.tprintf(`%s/a & b's %%20 "é" 7`, root)
		_ = os.make_directory_all(fmt.tprintf("%s/child1", sub))
		_ = os.make_directory_all(fmt.tprintf("%s/.hidden", sub))
		defer os.remove_all(root)
		cmd := fmt.tprintf(`exec /bin/sh -c '%s' sh '%s'`, PHONE_DIRS_UNIX_SCRIPT, phone_host_sh_escape(sub))
		out, code, ok := phone_run({"/bin/sh", "-c", cmd}, "", 1 << 16, 10_000)
		testing.expect(t, ok && code == 0)
		lines := strings.split_lines(strings.trim_space(out), context.temp_allocator)
		testing.expect(t, len(lines) == 2 && strings.has_suffix(lines[0], `/a & b's %20 "é" 7`) && lines[1] == "child1")
		// Missing folder returns exit 3 so host_script does not needlessly fall back to Windows.
		miss := fmt.tprintf(`exec /bin/sh -c '%s' sh '%s'`, PHONE_DIRS_UNIX_SCRIPT, phone_host_sh_escape(fmt.tprintf("%s/nope", root)))
		_, code2, ok2 := phone_run({"/bin/sh", "-c", miss}, "", 1 << 16, 10_000)
		testing.expect(t, ok2 && code2 == 3)
	}
}
