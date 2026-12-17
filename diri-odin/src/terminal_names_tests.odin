package diri

import "../sysport/posix"
import "core:testing"
import "core:time"

@(private = "file")
classify :: proc(exe: string, argv: ..string) -> Term_Prog {
	return term_prog_classify(exe, argv)
}

@(test)
test_term_prog_classify_wrappers_and_tools :: proc(t: ^testing.T) {
	p := classify("/opt/homebrew/bin/node", "node", "/opt/homebrew/lib/node_modules/@openai/codex/bin/codex.js", "--yolo")
	testing.expect_value(t, p.agent, Tui_Agent_Kind.Codex)
	testing.expect_value(t, term_prog_name(&p), "codex")

	p = classify("/usr/local/bin/node", "node", "--no-warnings", "/x/node_modules/@anthropic-ai/claude-code/cli.js")
	testing.expect_value(t, p.agent, Tui_Agent_Kind.Claude)

	p = classify("/Users/x/.local/share/claude/versions/2.1.339", "claude", "--resume")
	testing.expect_value(t, p.agent, Tui_Agent_Kind.Claude)

	p = classify("/opt/homebrew/bin/node", "node", "/opt/homebrew/bin/gemini")
	testing.expect_value(t, p.agent, Tui_Agent_Kind.Gemini)

	p = classify("/opt/homebrew/Cellar/python@3.12/3.12.4/Frameworks/Python.framework/Versions/3.12/Resources/Python.app/Contents/MacOS/Python", "/usr/local/bin/python3.12", "/Users/x/.local/bin/aider")
	testing.expect_value(t, p.agent, Tui_Agent_Kind.Aider)

	// Homebrew's `agy` links to a program named antigravity (agy 1.5.25).
	p = classify("/opt/homebrew/Caskroom/antigravity-cli/1.5.25/antigravity", "agy")
	testing.expect_value(t, p.agent, Tui_Agent_Kind.Antigravity)
	p = classify("/opt/homebrew/Caskroom/antigravity-cli/1.5.25/antigravity", "antigravity")
	testing.expect_value(t, p.agent, Tui_Agent_Kind.Antigravity)

	p = classify("/opt/homebrew/bin/python3.12", "python3", "-m", "http.server", "8000")
	testing.expect_value(t, term_prog_label(&p), "python http.server")
	testing.expect_value(t, p.icon, Term_Prog_Icon.Code)

	p = classify("/opt/homebrew/bin/python3", "python3")
	testing.expect(t, p.interactive, "bare python is a REPL")

	p = classify("/opt/homebrew/bin/node", "node", "/opt/homebrew/lib/node_modules/npm/bin/npm-cli.js", "run", "dev")
	testing.expect_value(t, term_prog_label(&p), "npm run dev")
	testing.expect_value(t, p.icon, Term_Prog_Icon.Node)
	testing.expect(t, !p.interactive, "npm scripts are work")

	p = classify("/opt/homebrew/bin/node", "node", "/Users/x/Library/pnpm/pnpm.cjs", "dev")
	testing.expect_value(t, term_prog_label(&p), "pnpm dev")

	p = classify("/opt/homebrew/bin/node", "node", "server.js")
	testing.expect_value(t, term_prog_label(&p), "node server.js")

	p = classify("/usr/bin/env", "env", "FOO=1", "bun", "run", "build")
	testing.expect_value(t, term_prog_label(&p), "bun run build")

	p = classify("/usr/bin/ssh", "ssh", "-p", "2222", "-i", "~/.ssh/k", "cristi@forge", "uptime")
	testing.expect_value(t, term_prog_label(&p), "ssh forge")
	testing.expect_value(t, p.icon, Term_Prog_Icon.Remote)

	p = classify("/usr/bin/git", "git", "-C", "/tmp/r", "rebase", "-i", "HEAD~3")
	testing.expect_value(t, term_prog_label(&p), "git rebase")
	testing.expect(t, p.interactive, "an interactive rebase waits on the user")
	p = classify("/usr/bin/git", "git", "push", "origin")
	testing.expect(t, !p.interactive, "push is work")

	p = classify("/opt/homebrew/bin/nvim", "nvim", "+12", "docs/README.md")
	testing.expect_value(t, term_prog_label(&p), "nvim README.md")
	testing.expect_value(t, p.icon, Term_Prog_Icon.Editor)

	p = classify("/opt/homebrew/bin/htop", "htop")
	testing.expect_value(t, term_prog_label(&p), "htop")
	testing.expect_value(t, p.icon, Term_Prog_Icon.Monitor)

	p = classify("/bin/sleep", "sleep", "10")
	testing.expect_value(t, term_prog_label(&p), "sleep")
	testing.expect_value(t, p.icon, Term_Prog_Icon.Terminal)
	testing.expect(t, !p.interactive && !p.at_shell, "sleep is a running program")

	p = classify("/opt/homebrew/bin/cargo", "cargo", "+nightly", "build", "--release")
	testing.expect_value(t, term_prog_label(&p), "cargo +nightly")

	p = classify("/Applications/Foo Bar.app/Contents/MacOS/foo", "foo", "--x")
	testing.expect_value(t, p.icon, Term_Prog_Icon.App)
	testing.expect_value(t, term_prog_label(&p), "Foo Bar")
	testing.expect_value(t, string(p.bundle_buf[:p.bundle_len]), "/Applications/Foo Bar.app")

	// "vim claude.md" is vim, never Claude.
	p = classify("/usr/bin/vim", "vim", "claude.md")
	testing.expect_value(t, p.agent, Tui_Agent_Kind.Shell)
}

@(test)
test_term_prog_classify_shells :: proc(t: ^testing.T) {
	for sh in ([]string{"/opt/homebrew/bin/fish", "/bin/zsh", "/bin/bash", "/bin/sh"}) {
		p := classify(sh, "-fish")
		testing.expectf(t, p.at_shell, "%s is a shell", sh)
	}
	p := classify("", "-zsh")
	testing.expect(t, p.at_shell, "login argv[0] -zsh")
}

@(test)
test_term_title_clean_strips_status_glyphs :: proc(t: ^testing.T) {
	testing.expect_value(t, term_title_clean("✳ Ios-minimum-build rollout"), "Ios-minimum-build rollout")
	testing.expect_value(t, term_title_clean("⠋ Fixing tests"), "Fixing tests")
	testing.expect_value(t, term_title_clean("✻✶  Plan"), "Plan")
	testing.expect_value(t, term_title_clean("🚀 Ship it"), "Ship it")
	testing.expect_value(t, term_title_clean("● · build"), "build")
	testing.expect_value(t, term_title_clean("~/fun/dirijor"), "~/fun/dirijor")
	testing.expect_value(t, term_title_clean(".dotfiles"), ".dotfiles")
	testing.expect_value(t, term_title_clean("日本語のタイトル"), "日本語のタイトル")
	testing.expect_value(t, term_title_clean("✳"), "")
}

@(test)
test_term_label_compose :: proc(t: ^testing.T) {
	home := "/Users/x"
	sh := classify("/bin/zsh", "-zsh")
	testing.expect_value(t, term_label_compose(&sh, "x@host: ~", home, home), "~")
	testing.expect_value(t, term_label_compose(&sh, "", "/Users/x/fun/dirijor/", home), "dirijor")

	cl := classify("/opt/homebrew/bin/claude", "claude")
	testing.expect_value(t, term_label_compose(&cl, "✳ Refactor auth flow", "/Users/x/fun/dirijor", home), "Refactor auth flow")
	testing.expect_value(t, term_label_compose(&cl, "✳ Claude Code", "/Users/x/fun/dirijor", home), "dirijor")
	testing.expect_value(t, term_label_compose(&cl, "", "/Users/x/fun/dirijor", home), "dirijor")

	dr := classify("/usr/local/bin/droid", "droid")
	testing.expect_value(t, term_label_compose(&dr, "", "/Users/x/fun/dirijor", home), "droid · dirijor")

	vi := classify("/usr/bin/vim", "vim", "README.md")
	testing.expect_value(t, term_label_compose(&vi, "README.md (~/x) - VIM", "/Users/x", home), "vim README.md")
}

@(private = "file")
spawn_sh :: proc(t: ^testing.T, argv: []cstring) -> ^Term_Session {
	pid, mfd: i32 = -1, -1
	if diri_pty_spawn(raw_data(argv), "/tmp", 100, 30, &pid, &mfd) != 0 {
		testing.fail_now(t, "pty spawn failed")
	}
	ts := term_session_create(100, 30, true)
	ts.pid = pid
	ts.master_fd = mfd
	return ts
}

@(private = "file")
drain :: proc(ts: ^Term_Session) {
	buf: [8192]u8
	for _ in 0 ..< 64 {
		n := term_pty_read(ts.master_fd, buf[:])
		if n <= 0 do break
	}
}

@(private = "file")
wait_fg :: proc(ts: ^Term_Session, want: string, ms: int) -> (Term_Prog, bool) {
	for _ in 0 ..< ms / 20 {
		drain(ts)
		cwd: [256]u8
		p, _, _, ok := term_fg_inspect(ts.master_fd, cwd[:])
		if ok && (term_prog_name(&p) == want || (want == "sh" && p.at_shell)) do return p, true
		time.sleep(20 * time.Millisecond)
	}
	return {}, false
}

@(private = "file")
close_sh :: proc(ts: ^Term_Session) {
	posix.kill(posix.pid_t(-ts.pid), .SIGKILL)
	posix.kill(posix.pid_t(ts.pid), .SIGKILL)
	diri_fd_close(ts.master_fd)
	ts.master_fd = -1
	term_session_destroy(ts)
}

@(test)
test_term_fg_inspect_real_pty :: proc(t: ^testing.T) {
	argv := []cstring{"/bin/sh", "-i", nil}
	ts := spawn_sh(t, argv)
	defer close_sh(ts)

	p, ok := wait_fg(ts, "sh", 3000)
	testing.expect(t, ok && p.at_shell, "interactive sh at rest")

	term_write_str(ts, "sleep 5\n")
	p, ok = wait_fg(ts, "sleep", 3000)
	testing.expect(t, ok, "sleep detected in the foreground")
	testing.expect(t, !p.at_shell && !p.interactive, "sleep is running work")

	term_write_str(ts, "\x03") // ^C back to the prompt
	p, ok = wait_fg(ts, "sh", 3000)
	testing.expect(t, ok && p.at_shell, "back at the prompt after ^C")

	term_write_str(ts, "vi -n README.md\n")
	p, ok = wait_fg(ts, "vim", 3000)
	if !ok do p, ok = wait_fg(ts, "vi", 500)
	testing.expect(t, ok, "vi detected")
	testing.expect(t, p.interactive && p.icon == .Editor, "vi is an editor")
	testing.expect_value(t, term_prog_label(&p)[len(term_prog_label(&p)) - 9:], "README.md")
	term_write_str(ts, "\x1b:q!\r")
	p, ok = wait_fg(ts, "sh", 3000)
	testing.expect(t, ok && p.at_shell, "back at the prompt after :q!")
}

// fish -c / sh -c run the command inside the shell's own process group: the foreground group's
// leader is the shell while the program still runs (fish-c-shares-pgid).
@(test)
test_term_fg_inspect_shared_pgid_child :: proc(t: ^testing.T) {
	argv := []cstring{"/bin/sh", "-c", "sleep 5; true", nil}
	ts := spawn_sh(t, argv)
	defer close_sh(ts)
	p, ok := wait_fg(ts, "sleep", 3000)
	testing.expect(t, ok, "the child in the shell's group is the program")
	testing.expect(t, !p.at_shell, "not at a prompt")
}

@(test)
test_term_fg_tick_debounce :: proc(t: ^testing.T) {
	argv := []cstring{"/bin/sh", "-i", nil}
	ts := spawn_sh(t, argv)
	defer close_sh(ts)
	_, _ = wait_fg(ts, "sh", 3000) // let the shell take the terminal

	testing.expect(t, term_fg_tick(ts, 1.0), "first tick inspects at once")
	testing.expect_value(t, ts.tn.checks, u32(1))

	// Idle: no output, no input -> no syscalls, however many frames run.
	for i in 0 ..< 50 do _ = term_fg_tick(ts, 1.0 + f64(i) * 0.1)
	testing.expect_value(t, ts.tn.checks, u32(1))

	// Output burst: at most one inspection per debounce window, plus the trailing one.
	ts.last_output_sec = 7.00
	_ = term_fg_tick(ts, 7.00)
	testing.expect_value(t, ts.tn.checks, u32(2))
	ts.last_output_sec = 7.05
	_ = term_fg_tick(ts, 7.05)
	ts.last_output_sec = 7.10
	_ = term_fg_tick(ts, 7.10)
	testing.expect_value(t, ts.tn.checks, u32(2))
	_ = term_fg_tick(ts, 7.31)
	testing.expect_value(t, ts.tn.checks, u32(3))
	_ = term_fg_tick(ts, 8.0)
	testing.expect_value(t, ts.tn.checks, u32(3))

	// Input: inspected a debounce window later, after the shell had time to exec.
	term_fg_note_input(ts)
	_ = term_fg_tick(ts, 10.0)
	testing.expect_value(t, ts.tn.checks, u32(3))
	_ = term_fg_tick(ts, 10.31)
	testing.expect_value(t, ts.tn.checks, u32(4))
}

@(test)
test_term_fg_shell_status :: proc(t: ^testing.T) {
	ts := term_session_create(80, 24, true)
	defer term_session_destroy(ts)
	ts.master_fd = -1
	ts.agent_kind = .Shell
	ts.tn.valid = true
	ts.tn.prog = classify("/bin/sleep", "sleep", "9")
	ts.tn.since_sec = 1.0
	testing.expect(t, term_fg_shell_status(ts, 1.4), "running program decides")
	testing.expect_value(t, ts.status, Term_Status.Working)

	// Long run back at the prompt: done.
	ts.tn.prog = classify("/bin/zsh", "-zsh")
	ts.tn.since_sec = 5.9 // the transition's own check time
	_ = term_fg_shell_status(ts, 6.0)
	testing.expect_value(t, ts.status, Term_Status.Done)

	// Short run: no dot at all.
	ts.status = .Idle
	ts.was_working = false
	ts.tn.prog = classify("/usr/bin/git", "git", "push")
	ts.tn.since_sec = 10.0
	_ = term_fg_shell_status(ts, 10.3)
	ts.tn.prog = classify("/bin/zsh", "-zsh")
	_ = term_fg_shell_status(ts, 10.8)
	testing.expect_value(t, ts.status, Term_Status.Idle)

	// Interactive programs (editors, pagers) never show working.
	ts.tn.prog = classify("/usr/bin/less", "less", "x.log")
	testing.expect(t, term_fg_shell_status(ts, 12.0), "less decides")
	testing.expect_value(t, ts.status, Term_Status.Idle)

	// A failing command (OSC 133;D;1) leaves a failed mark.
	ts.tn.prog = classify("/opt/homebrew/bin/cargo", "cargo", "test")
	_ = term_fg_shell_status(ts, 20.0)
	ts.osc133_state = .Done
	ts.osc133_exit_code = 101
	ts.tn.prog = classify("/bin/zsh", "-zsh")
	_ = term_fg_shell_status(ts, 21.0)
	testing.expect(t, ts.tn.failed, "non-zero exit marks failure")
}
