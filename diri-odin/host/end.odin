#+build !windows
package main

// Closing a terminal ends what runs in it. A shell at its prompt is hung up. With a program in the
// foreground, or jobs in the background, everything in the terminal is asked to end, and killed when it
// is still there after END_KILL_MS.

import "core:c"
import "core:strings"
import "core:sys/posix"

END_KILL_MS  :: 6_000
END_STEP_MS  :: 50
END_TREE_MAX :: 4096

End_Proc :: struct {
	pid: i32,
	exe: string, // a pid that came round again runs something else
}

// A program, and not just the shell's prompt, has the terminal, or the shell has jobs.
end_program_runs :: proc(h: ^Holder) -> bool {
	if h.child <= 0 || h.stdin_w >= 0 do return false // a chat's agent: stopped as before
	fg := i32(fg_tcgetpgrp(h.master))
	if fg <= 0 do return false
	return fg != i32(h.child) || !fg_is_shell(fg_pid_exe(fg)) || fg_child_in_group(fg) > 0 || fg_jobs(i32(h.child), fg) > 0
}

end_tree :: proc(out: ^[dynamic]End_Proc, session: posix.pid_t) {
	for i := 0; i < len(out) && len(out) < END_TREE_MAX; i += 1 {
		next: for k in fg_children(out[i].pid) {
			if session > 0 && posix.getsid(posix.pid_t(k)) != session do continue
			for p in out do if p.pid == k do continue next
			if exe := fg_pid_exe(k); len(exe) > 0 do append(out, End_Proc{k, strings.clone(exe)}) // else it is over, or not ours
		}
	}
}

@(private = "file")
end_prune :: proc(procs: ^[dynamic]End_Proc) {
	for i := len(procs) - 1; i >= 0; i -= 1 {
		exe := fg_pid_exe(procs[i].pid)
		if len(exe) == 0 || exe != procs[i].exe do unordered_remove(procs, i)
	}
}

// `procs` was asked to end and the terminal is closed: waits, then kills the rest.
end_wait_and_kill :: proc(child, session: posix.pid_t, procs: ^[dynamic]End_Proc) {
	for waited := 0; waited < END_KILL_MS; waited += END_STEP_MS {
		st: c.int
		posix.waitpid(child, &st, {.NOHANG})
		end_prune(procs)
		if len(procs) == 0 do return
		ts := posix.timespec{tv_nsec = END_STEP_MS * 1_000_000}
		posix.nanosleep(&ts, nil)
		free_all(context.temp_allocator)
	}
	end_prune(procs)
	end_tree(procs, session) // what they started since
	for p in procs {
		exe := fg_pid_exe(p.pid)
		if len(exe) > 0 && exe == p.exe do posix.kill(posix.pid_t(p.pid), .SIGKILL)
	}
}
