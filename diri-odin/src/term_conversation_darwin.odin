#+build darwin
package diri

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
