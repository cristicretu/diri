package main

// Foreground program of the holder's PTY, reported to the client so the row can say "vim
// README.md" or "npm run dev" instead of the shell. Checked only after output or input, at most
// once per FG_DEBOUNCE_MS, and sent only when it changed: an idle holder stays blocked in poll.

import "core:strings"
import "core:sys/posix"
import "core:time"
import rp "../rproto"

FG_DEBOUNCE_MS :: 300
FG_JOBS_MS     :: 2_000 // with jobs in the background, look again: one can end without a word

foreign import fg_libc "system:c"
@(default_calling_convention = "c")
foreign fg_libc {
	@(link_name = "tcgetpgrp") fg_tcgetpgrp :: proc(fd: posix.FD) -> posix.pid_t ---
}

FG_SHELLS :: []string{"sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh", "nu", "elvish", "xonsh"}

fg_is_shell :: proc(exe: string) -> bool {
	b := exe
	if i := strings.last_index_byte(b, '/'); i >= 0 do b = b[i + 1:]
	b = strings.trim_prefix(b, "-")
	for s in FG_SHELLS do if s == b do return true
	return false
}

fg_now_ms :: proc() -> i64 {
	return time.tick_now()._nsec / 1_000_000
}

// After PTY output or client input: schedule one trailing check (no-op while one is pending).
// Trailing, so a program the shell execs right after printing is what gets seen.
holder_fg_note :: proc(h: ^Holder) {
	due := max(fg_now_ms() + FG_DEBOUNCE_MS, h.fg_checked + FG_DEBOUNCE_MS)
	if h.fg_due == 0 || due < h.fg_due do h.fg_due = due
}

// poll() timeout: -1 (block) unless a check is pending.
holder_fg_timeout :: proc(h: ^Holder) -> i32 {
	if h.fg_due == 0 do return -1
	return i32(clamp(h.fg_due - fg_now_ms(), 0, FG_JOBS_MS))
}

holder_fg_send :: proc(h: ^Holder) {
	if h.client < 0 || len(h.fg_sig) == 0 do return
	rp.write_fg(&h.cout.buf, rp.Fg_Info{sid = h.sid, pid = h.fg_pid, exe = h.fg_exe, argv = h.fg_argv[:], cwd = h.fg_cwd, jobs = h.fg_jobs})
}

holder_fg_check :: proc(h: ^Holder) {
	if h.fg_due == 0 || fg_now_ms() < h.fg_due do return
	h.fg_due = 0
	h.fg_checked = fg_now_ms()
	if h.child <= 0 do return
	pid, exe, argv, cwd, ok := fg_inspect(h.master)
	if !ok do return
	jobs := u16(fg_jobs(i32(h.child), i32(fg_tcgetpgrp(h.master))))
	if jobs > 0 do h.fg_due = h.fg_checked + FG_JOBS_MS
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, exe)
	for a in argv {
		strings.write_byte(&sb, 0)
		strings.write_string(&sb, a)
	}
	strings.write_byte(&sb, 1)
	strings.write_string(&sb, cwd)
	if strings.to_string(sb) == h.fg_sig && pid == h.fg_pid && jobs == h.fg_jobs do return
	delete(h.fg_sig)
	delete(h.fg_exe)
	delete(h.fg_cwd)
	for a in h.fg_argv do delete(a)
	clear(&h.fg_argv)
	h.fg_sig = strings.clone(strings.to_string(sb))
	h.fg_exe = strings.clone(exe)
	h.fg_cwd = strings.clone(cwd)
	for a in argv do append(&h.fg_argv, strings.clone(a))
	h.fg_pid = pid
	h.fg_jobs = jobs
	holder_fg_send(h)
}

// Foreground group of the PTY; when its leader is a shell, a live child in the same group is the
// real program (fish -c / sh -c run commands in the shell's own group).
fg_inspect :: proc(master: posix.FD) -> (pid: i32, exe: string, argv: []string, cwd: string, ok: bool) {
	pgid := i32(fg_tcgetpgrp(master))
	if pgid <= 0 do return
	target := pgid
	leader := fg_pid_exe(pgid)
	if fg_is_shell(leader) {
		cwd = fg_pid_cwd(pgid)
		if k := fg_child_in_group(pgid); k > 0 do target = k
	}
	exe, argv = fg_pid_argv(target)
	if len(argv) == 0 {
		exe = fg_pid_exe(target)
		if len(exe) == 0 do return
		a := make([]string, 1, context.temp_allocator)
		a[0] = exe
		argv = a
	}
	if len(cwd) == 0 do cwd = fg_pid_cwd(target)
	return target, exe, argv, cwd, true
}

// Background and paused jobs of the shell `shell`, and of a shell in it that is at its prompt. A job is
// a process group of its own on the same terminal, so a pipeline is one, and neither what the prompt
// runs in the shell's own group nor a helper on another terminal is. The app has the same count for
// local terminals (src/term_running.odin: term_jobs).
fg_jobs :: proc(shell, fg: i32, depth := 0) -> (n: int) {
	if shell <= 0 || depth > 8 || !fg_is_shell(fg_pid_exe(shell)) do return
	own, session := posix.getpgid(posix.pid_t(shell)), posix.getsid(posix.pid_t(shell))
	seen := make([dynamic]posix.pid_t, context.temp_allocator)
	next: for k in fg_children(shell) {
		g := posix.getpgid(posix.pid_t(k))
		if g <= 0 || g == own || posix.getsid(posix.pid_t(k)) != session do continue
		if i32(g) == fg {
			n += fg_jobs(k, fg, depth + 1)
			continue
		}
		for s in seen do if s == g do continue next
		if strings.contains(fg_pid_exe(k), FG_PROMPT_HELPER) do continue
		append(&seen, g)
	}
	return n + len(seen)
}

FG_PROMPT_HELPER :: "gitstatusd" // Powerlevel10k's, one for every shell
