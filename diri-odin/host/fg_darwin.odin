#+build darwin
package main

import "core:sys/darwin"
import "core:sys/posix"

foreign import fg_system "system:System"
@(default_calling_convention = "c")
foreign fg_system {
	@(link_name = "proc_listchildpids") fg_proc_listchildpids :: proc(ppid: i32, buffer: rawptr, buffersize: i32) -> i32 ---
	@(link_name = "sysctl") fg_sysctl :: proc(name: [^]i32, namelen: u32, oldp: rawptr, oldlenp: ^uint, newp: rawptr, newlen: uint) -> i32 ---
}

fg_pid_exe :: proc(pid: i32) -> string {
	buf := make([]u8, 1024, context.temp_allocator)
	n := darwin.proc_pidpath(posix.pid_t(pid), raw_data(buf), u32(len(buf)))
	return n > 0 ? string(buf[:n]) : ""
}

fg_pid_cwd :: proc(pid: i32) -> string {
	vi: darwin.proc_vnodepathinfo
	if darwin.proc_pidinfo(posix.pid_t(pid), .VNODEPATHINFO, 0, &vi, size_of(vi)) != size_of(vi) do return ""
	n := 0
	for n < len(vi.pvi_cdir.vip_path) && vi.pvi_cdir.vip_path[n] != 0 do n += 1
	buf := make([]u8, n, context.temp_allocator)
	copy(buf, vi.pvi_cdir.vip_path[:n])
	return string(buf)
}

// KERN_PROCARGS2: int argc, exec path, NUL padding, argv strings, env.
fg_pid_argv :: proc(pid: i32) -> (exe: string, argv: []string) {
	mib := [3]i32{1, 49, pid}
	need: uint
	if fg_sysctl(&mib[0], 3, nil, &need, nil, 0) != 0 || need == 0 || need > 256 * 1024 do return
	buf := make([]u8, need, context.temp_allocator)
	got := need
	if fg_sysctl(&mib[0], 3, raw_data(buf), &got, nil, 0) != 0 || got < 8 do return
	b := buf[:got]
	n := min(int((^i32)(raw_data(b))^), 32)
	i := 4
	s := i
	for i < len(b) && b[i] != 0 do i += 1
	exe = string(b[s:i])
	for i < len(b) && b[i] == 0 do i += 1
	out := make([dynamic]string, 0, n, context.temp_allocator)
	for len(out) < n && i < len(b) {
		s = i
		for i < len(b) && b[i] != 0 do i += 1
		append(&out, string(b[s:i]))
		i += 1
	}
	return exe, out[:]
}

fg_child_in_group :: proc(pgid: i32) -> i32 {
	found: i32 = 0
	for k in fg_children(pgid) {
		bi: darwin.proc_bsdinfo
		if darwin.proc_pidinfo(posix.pid_t(k), .BSDINFO, 0, &bi, size_of(bi)) == size_of(bi) && i32(bi.pbi_pgid) == pgid do found = k
	}
	return found
}

fg_children :: proc(pid: i32) -> []i32 {
	kids := make([]i32, 512, context.temp_allocator)
	n := clamp(int(fg_proc_listchildpids(pid, raw_data(kids), i32(len(kids) * size_of(i32)))), 0, len(kids))
	for n > 0 && kids[n - 1] <= 0 do n -= 1
	return kids[:n]
}
