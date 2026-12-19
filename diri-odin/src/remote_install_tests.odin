package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "../sysport/posix"

@(test)
test_install_offer_follows_the_host :: proc(t: ^testing.T) {
	s: Remote_Stats
	testing.expect(t, !remote_agent_missing(s, .Claude)) // nothing known yet
	s.have = true
	testing.expect(t, !remote_agent_missing(s, .Claude)) // still looking
	s.h.agents_ready = true
	testing.expect(t, remote_agent_missing(s, .Claude) && remote_agent_missing(s, .Codex))
	s.h.agents = "claude 2.1.332\nagy 1.0.4\n"
	testing.expect(t, !remote_agent_missing(s, .Claude) && remote_agent_missing(s, .Codex))
}

@(test)
test_install_result_keeps_the_real_reason :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, remote_install_result("==> Downloading\r\nDIRI-DONE\r\n", "a warning", true), "")
	testing.expect_value(t, remote_install_result("DIRI-ERR Failed to get latest version: no such host\r\n", "", true), "Failed to get latest version: no such host")
	testing.expect_value(t, remote_install_result("", "** WARNING: connection is not using a post-quantum key exchange algorithm.\r\nstep one\n\x1b[31mcurl: (6) Could not resolve host\x1b[0m\n", true), "curl: (6) Could not resolve host")
	testing.expect_value(t, remote_install_result("", "", true), "the connection closed")
	testing.expect_value(t, remote_install_result("", "half way", false), "it took too long")
}

// The line a Linux or macOS host gets, with a curl that hands it an installer of ours.
@(test)
test_install_command_runs_the_installer :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		defer free_all(context.temp_allocator)
		dir := fmt.tprintf("/tmp/diri-install-%d", posix.getpid())
		_ = os.make_directory_all(dir)
		defer os.remove_all(dir)
		curl := fmt.tprintf("%s/curl", dir)
		run :: proc(dir: string, a: Remote_Agent) -> string {
			errs: string
			out, _, ran := phone_run({"/bin/sh", "-c", fmt.tprintf(`PATH="%s:$PATH"; %s`, dir, remote_install_command(a, false))}, "", 1 << 16, 20_000, nil, &errs)
			return remote_install_result(out, errs, ran)
		}
		put :: proc(path, body: string) {
			_ = os.write_entire_file(path, transmute([]u8)body)
			posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), posix.S_IRWXU)
		}
		put(curl, "#!/bin/sh\necho \"$2\" > \"$(dirname \"$0\")/url\"\necho 'echo installing; exit 0' > \"$4\"\n")
		testing.expect_value(t, run(dir, .Claude), "")
		url, _ := os.read_entire_file_from_path(fmt.tprintf("%s/url", dir), context.temp_allocator)
		testing.expect_value(t, string(url), "https://claude.ai/install.sh\n")
		testing.expect_value(t, run(dir, .Codex), "")
		put(curl, "#!/bin/sh\necho 'echo first; echo disk is full >&2; exit 3' > \"$4\"\n")
		testing.expect_value(t, run(dir, .Claude), "disk is full")
		put(curl, "#!/bin/sh\necho 'curl: (6) Could not resolve host: claude.ai' >&2; exit 6\n")
		testing.expect_value(t, run(dir, .Claude), "curl: (6) Could not resolve host: claude.ai")
	}
}
