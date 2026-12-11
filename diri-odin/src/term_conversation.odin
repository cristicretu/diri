package diri

// Which conversation an agent in a terminal is in right now. Codex names its own, and Claude starts
// another on /clear, so the id a terminal was started with isn't enough to resume it later. Read
// when a turn ends and when the daemon stops: one small file for Claude, the open files of the
// terminal's own processes for Codex. Other agents keep the id they were started with.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/darwin"
import "core:sys/posix"

foreign import tc_libproc "system:proc"
@(private = "file", default_calling_convention = "c")
foreign tc_libproc {
	@(link_name = "proc_listpgrppids") tc_listpgrppids :: proc(pgid: i32, buf: rawptr, size: i32) -> i32 ---
	@(link_name = "proc_pidfdinfo") tc_pidfdinfo :: proc(pid, fd, flavor: i32, buffer: rawptr, size: i32) -> i32 ---
	@(link_name = "proc_pidinfo") tc_pidinfo :: proc(pid, flavor: i32, arg: u64, buffer: rawptr, size: i32) -> i32 ---
}

// "019a…-…" from "…/rollout-2026-12-11T09-00-00-019a….jsonl".
codex_rollout_id :: proc(path: string) -> string {
	name := path[strings.last_index_byte(path, '/') + 1:]
	if !strings.has_prefix(name, "rollout-") || !strings.has_suffix(name, ".jsonl") do return ""
	name = strings.trim_suffix(name, ".jsonl")
	if len(name) < 36 + len("rollout-") do return ""
	id := name[len(name) - 36:]
	for c, i in transmute([]u8)id {
		dash := i == 8 || i == 13 || i == 18 || i == 23
		hex := (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')
		if dash != (c == '-') || (!dash && !hex) do return ""
	}
	return id
}

@(private = "file")
tc_codex_of_pid :: proc(pid: i32) -> string {
	PROC_PIDLISTFDS :: 1
	PROC_PIDFDVNODEPATHINFO :: 2
	PROX_FDTYPE_VNODE :: 1
	PATH_AT :: 176 // struct vnode_fdinfowithpath: proc_fileinfo, vnode_info, then the path
	Fd_Info :: struct {fd: i32, type: u32}
	fds := make([]Fd_Info, 1024, context.temp_allocator)
	got := tc_pidinfo(pid, PROC_PIDLISTFDS, 0, raw_data(fds), i32(len(fds) * size_of(Fd_Info)))
	buf: [PATH_AT + 1024]u8
	#reverse for f in fds[:clamp(int(got) / size_of(Fd_Info), 0, len(fds))] { // the newest file: /new leaves the old one open
		if f.type != PROX_FDTYPE_VNODE do continue
		if tc_pidfdinfo(pid, f.fd, PROC_PIDFDVNODEPATHINFO, &buf[0], size_of(buf)) != size_of(buf) do continue
		if id := codex_rollout_id(string(cstring(&buf[PATH_AT]))); len(id) > 0 do return strings.clone(id, context.temp_allocator)
	}
	return ""
}

// claude_home: the folder with Claude's sessions/ in it. "" = not known.
tc_conversation :: proc(agent: Tui_Agent_Kind, pgid: i32, claude_home: string) -> string {
	if pgid <= 1 || (agent != .Claude && agent != .Codex) do return ""
	pids: [64]i32
	n := clamp(int(tc_listpgrppids(pgid, &pids[0], size_of(pids))), 0, len(pids))
	for pid in pids[:n] {
		if pid <= 1 do continue
		if agent == .Codex {
			if id := tc_codex_of_pid(pid); len(id) > 0 do return id
			continue
		}
		data, err := os.read_entire_file_from_path(fmt.tprintf("%s/sessions/%d.json", claude_home, pid), context.temp_allocator)
		if err != nil || len(data) > 64 * 1024 do continue
		v, perr := json.parse(data, allocator = context.temp_allocator)
		if perr != .None do continue
		o := v.(json.Object) or_continue
		id := json_obj_str(o, "sessionId", "")
		if json_obj_i64(o, "pid", 0) != i64(pid) || !dup_id_ok(id) do continue
		bi: darwin.proc_bsdinfo // a reused pid is another program: its start must match the file's
		if darwin.proc_pidinfo(posix.pid_t(pid), .BSDINFO, 0, &bi, size_of(bi)) != size_of(bi) do continue
		if s := json_obj_i64(o, "startedAt", 0); s > 0 && abs(i64(bi.pbi_start_tvsec) - s / 1000) > 30 do continue
		return strings.clone(id, context.temp_allocator)
	}
	return ""
}

// Terminal thread (or after it ended): takes over the id the running agent is at.
dterm_conversation_update :: proc(t: ^Dterm) {
	if !t.running || t.d1 != nil || t.ts == nil || t.ts.master_fd < 0 || (t.agent != .Claude && t.agent != .Codex) do return
	home := len(g_dup_claude_home) > 0 ? g_dup_claude_home : fmt.tprintf("%s/.claude", os.get_env("HOME", context.temp_allocator))
	if l, _, has := d1_launch_from_meta(t.meta); has && len(l.cfg) > 0 do home = l.cfg
	id := tc_conversation(t.agent, tn_tcgetpgrp(t.ts.master_fd), home)
	if len(id) == 0 || id == t.resume do return
	// Claude writes a conversation down at its first message: until then the old one is worth more.
	if t.agent == .Claude && len(t.resume) > 0 && !dterm_claude_transcript_exists(id, home) do return
	delete(t.resume)
	t.resume = strings.clone(id)
	g_dterm.index_dirty = true
	fam_touch()
}
