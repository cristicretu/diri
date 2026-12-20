package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "../sysport/posix"

// A key made for these tests, and what ssh-keygen -l says of it.
WIN_SETUP_KEY :: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f"

@(test)
test_win_setup_takes_only_a_key :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, remote_public_key_of(WIN_SETUP_KEY + " me@example.com\n"), WIN_SETUP_KEY)
	for bad in ([]string{"", "ssh-ed25519", "ssh-ed25519 short", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAB';calc;'AAAAAAAAAAAAAAAAAAAAAAAAA", "command=\"x\" " + WIN_SETUP_KEY, "-----BEGIN OPENSSH PRIVATE KEY-----"}) {
		testing.expectf(t, remote_public_key_of(bad) == "" && remote_windows_open_line(bad) == "", "%q", bad)
	}
}

// One line each: pasted into PowerShell, a second line would be a second command.
@(test)
test_win_setup_lines_are_one_line :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	line := remote_windows_open_line(WIN_SETUP_KEY + " me@example.com")
	f := Remote_Wake_Facts{have = true, settings = {.Magic = .Wrong, .Device = .Right, .Fast = .Wrong, .Sleep = .Unknown}}
	fix := remote_windows_wake_line(f)
	for l in ([]string{line, fix}) {
		testing.expect(t, strings.has_prefix(l, "& {") && strings.has_suffix(l, "}") && strings.index_any(l, "\r\n") < 0)
		testing.expect_value(t, strings.count(l, "{"), strings.count(l, "}"))
		testing.expect(t, !strings.contains(l, "%!"))
	}
	testing.expect(t, strings.contains(line, WIN_SETUP_KEY) && !strings.contains(line, "example.com"))
	// Both admin and non-admin authorized_keys get explicit protected ACLs so OpenSSH StrictModes accepts them.
	testing.expect(t, strings.contains(line, "O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)"))
	testing.expect(t, strings.contains(line, "D:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;$s)"))
	testing.expect(t, strings.contains(line, `icacls $f /setowner "*$s"`))
	testing.expect(t, strings.contains(line, "ssh_host_ed25519_key.pub") && strings.contains(line, "'ecdsa','rsa'"))
	testing.expect(t, strings.contains(fix, "HiberbootEnabled 0") && strings.contains(fix, "-RegistryValue 1"))
	testing.expect(t, !strings.contains(fix, "deviceenablewake") && !strings.contains(fix, "standby")) // right, or unknown
	testing.expect(t, len(remote_windows_command(line)) < 8000)
	testing.expect(t, len(remote_windows_command(remote_windows_wake_script(nil))) < 8000)
	for s in Remote_Wake_Setting do testing.expect(t, len(remote_windows_command(remote_windows_wake_script(s))) < 8000)
}

@(test)
test_win_setup_reads_the_settings :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	f, err := remote_windows_parse_wake("DIRI-WAKE 00-1B-2C-3D-4E-5F 1 1 1 0 0 1800\r\n")
	testing.expect(t, f.have && f.cable && f.admin && len(err) == 0)
	testing.expect(t, f.mac == Wake_Mac{0, 0x1b, 0x2c, 0x3d, 0x4e, 0x5f})
	testing.expect(t, f.settings == {.Magic = .Right, .Device = .Wrong, .Fast = .Right, .Sleep = .Wrong})
	testing.expect_value(t, f.raw[.Sleep], 1800)
	f, err = remote_windows_parse_wake("DIRI-ERR Access is denied.\nDIRI-WAKE - 0 0 -1 -1 1 -1\n")
	testing.expect(t, f.have && !f.cable && !f.admin && f.mac == {} && err == "Access is denied.")
	testing.expect(t, f.settings == {.Magic = .Unknown, .Device = .Unknown, .Fast = .Wrong, .Sleep = .Unknown})
	for bad in ([]string{"", "DIRI-WAKE", "DIRI-WAKE - 1 1 x 1 1 1"}) {
		f, _ = remote_windows_parse_wake(bad)
		testing.expect(t, !f.have)
	}
}

// This computer's key and the hosts it knows, with ssh's own tools in a folder of the test's.
@(test)
test_win_setup_key_and_known_hosts :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		sync.mutex_lock(&g_dterm_test_mu) // HOME is the whole process's
		defer sync.mutex_unlock(&g_dterm_test_mu)
		sync.mutex_lock(&g_fixture_mu) // g_remote_cfg
		defer sync.mutex_unlock(&g_fixture_mu)
		home := test_home_save()
		defer test_home_restore(home)
		defer free_all(context.temp_allocator)
		dir := fmt.tprintf("/tmp/diri-win-setup-%d", posix.getpid())
		_ = os.make_directory_all(dir)
		defer os.remove_all(dir)
		saved := g_remote_cfg
		defer g_remote_cfg = saved
		os.set_env("HOME", dir)
		ssh := fmt.tprintf("%s/ssh", dir)
		put :: proc(path, body: string) {
			_ = os.write_entire_file(path, transmute([]u8)body)
			posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), posix.S_IRWXU)
		}
		SAYS :: "#!/bin/sh\necho 'hostname 127.0.0.1'\necho 'port 1'\necho 'identityfile ~/.ssh/id_rsa'\necho 'identityfile ~/.ssh/id_ed25519'\necho 'userknownhostsfile ~/.ssh/known_hosts ~/.ssh/known_hosts2'\n"
		put(ssh, SAYS)
		g_remote_cfg.ssh_path = ssh

		testing.expect_value(t, remote_public_key("tower"), "")
		made := remote_make_key()
		testing.expect(t, strings.has_prefix(made, "ssh-ed25519 "))
		testing.expect_value(t, remote_public_key("tower"), made)
		st: posix.stat_t
		testing.expect(t, posix.stat(fmt.ctprintf("%s/.ssh/id_ed25519", dir), &st) == .OK && st.st_mode & (posix.S_IRWXG + posix.S_IRWXO) == {})
		testing.expect_value(t, remote_make_key(), "") // never over one that is there
		testing.expect_value(t, remote_public_key("tower"), made)

		// Trusted: the line as it was shown, after a last line that doesn't end.
		known := fmt.tprintf("%s/.ssh/known_hosts", dir)
		line := fmt.tprintf("[127.0.0.1]:1 %s", made)
		out, _, _ := phone_run({"/usr/bin/ssh-keygen", "-lf", fmt.tprintf("%s/.ssh/id_ed25519.pub", dir)}, "", 1 << 12, 5_000)
		testing.expect(t, len(remote_fingerprint(line)) > 40 && strings.contains(out, remote_fingerprint(line)))
		testing.expect_value(t, remote_fingerprint("[127.0.0.1]:1 ssh-ed25519"), "")
		_ = os.write_entire_file(known, transmute([]u8)string("other " + WIN_SETUP_KEY))
		testing.expect_value(t, remote_host_key_line("tower"), "") // nothing answers on port 1
		testing.expect(t, remote_trust_line("tower", line))
		data, _ := os.read_entire_file_from_path(known, context.temp_allocator)
		testing.expect_value(t, string(data), strings.concatenate({"other ", WIN_SETUP_KEY, "\n", line, "\n"}, context.temp_allocator))
		_, code, _ := phone_run({"/usr/bin/ssh-keygen", "-F", "[127.0.0.1]:1", "-f", known}, "", 1 << 12, 5_000)
		testing.expect_value(t, code, 0) // and ssh finds it

		// Invalid, wildcard, marker, or multiline known_hosts entries are rejected; a missing .ssh folder is created safely.
		testing.expect(t, !remote_trust_line("tower", ""))
		testing.expect(t, !remote_trust_line("tower", fmt.tprintf("%s\nevil %s", line, WIN_SETUP_KEY)))
		testing.expect(t, !remote_trust_line("tower", "not-a-key"))
		testing.expect(t, !remote_trust_line("tower", "@cert-authority * " + WIN_SETUP_KEY))
		testing.expect(t, !remote_trust_line("tower", "* " + WIN_SETUP_KEY))
		testing.expect(t, !remote_trust_line("tower", "192.0.2.1 bad-alg AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f"))
		// known_hosts path containing spaces (quoted or unquoted) is preserved, not split at the space.
		space_dir := fmt.tprintf("%s/Ana Pop/.ssh", dir)
		space_kh := fmt.tprintf("%s/known_hosts", space_dir)
		put(ssh, fmt.tprintf("#!/bin/sh\necho 'hostname 127.0.0.1'\necho 'port 1'\necho 'userknownhostsfile \"%s\" ~/.ssh/known_hosts2'\n", space_kh))
		testing.expect(t, remote_trust_line("tower", line))
		sdata, serr := os.read_entire_file_from_path(space_kh, context.temp_allocator)
		testing.expect(t, serr == nil && strings.contains(string(sdata), line))
		put(ssh, SAYS)
		fresh_home := fmt.tprintf("%s/fresh", dir)
		_ = os.make_directory_all(fresh_home)
		os.set_env("HOME", fresh_home)
		testing.expect(t, remote_trust_line("tower", line))
		fresh_ssh := fmt.tprintf("%s/.ssh", fresh_home)
		testing.expect(t, posix.stat(strings.clone_to_cstring(fresh_ssh, context.temp_allocator), &st) == .OK && st.st_mode & (posix.S_IRWXG + posix.S_IRWXO) == {})

		// Host key picker prefers ed25519 > ecdsa > rsa, ignoring comments.
		rsa := "192.0.2.1 ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDMockKeyDataForTestingOnly1234567890"
		ecdsa := "192.0.2.1 ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABB"
		ed := "192.0.2.1 " + WIN_SETUP_KEY
		testing.expect_value(t, remote_pick_host_key_line(fmt.tprintf("# comment\n%s\n%s\n%s\n", rsa, ecdsa, ed)), ed)
		testing.expect_value(t, remote_pick_host_key_line(fmt.tprintf("# comment\n%s\n%s\n", rsa, ecdsa)), ecdsa)
		testing.expect_value(t, remote_pick_host_key_line(fmt.tprintf("# comment\n%s\n", rsa)), rsa)
		testing.expect_value(t, remote_pick_host_key_line("# only a comment\n"), "")
	}
}
