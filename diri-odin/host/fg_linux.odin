#+build linux
package main

import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

@(private = "file")
fg_readlink :: proc(path: string) -> string {
	buf := make([]u8, 1024, context.temp_allocator)
	n := posix.readlink(strings.clone_to_cstring(path, context.temp_allocator), raw_data(buf), len(buf))
	return n > 0 ? string(buf[:n]) : ""
}

fg_pid_exe :: proc(pid: i32) -> string {
	return fg_readlink(strings.concatenate({"/proc/", fg_itoa(pid), "/exe"}, context.temp_allocator))
}

fg_pid_cwd :: proc(pid: i32) -> string {
	return fg_readlink(strings.concatenate({"/proc/", fg_itoa(pid), "/cwd"}, context.temp_allocator))
}

fg_pid_argv :: proc(pid: i32) -> (exe: string, argv: []string) {
	data, err := os.read_entire_file_from_path(strings.concatenate({"/proc/", fg_itoa(pid), "/cmdline"}, context.temp_allocator), context.temp_allocator)
	if err != nil || len(data) == 0 do return
	s := strings.trim_right(string(data), "\x00")
	parts := strings.split(s, "\x00", context.temp_allocator)
	if len(parts) > 32 do parts = parts[:32]
	return fg_pid_exe(pid), parts
}

// A child whose pgid is `pgid`.
fg_child_in_group :: proc(pgid: i32) -> i32 {
	found: i32 = 0
	for k in fg_children(pgid) do if posix.getpgid(posix.pid_t(k)) == posix.pid_t(pgid) do found = k
	return found
}

// /proc/<pid>/task/*/children (CONFIG_PROC_CHILDREN): every thread, deduplicated,
// so children spawned from worker threads are not missed.
fg_children :: proc(pid: i32) -> []i32 {
	p := fg_itoa(pid)
	task_dir := strings.concatenate({"/proc/", p, "/task"}, context.temp_allocator)
	d := posix.opendir(strings.clone_to_cstring(task_dir, context.temp_allocator))
	if d == nil do return nil
	defer posix.closedir(d)
	out := make([dynamic]i32, context.temp_allocator)
	for {
		e := posix.readdir(d)
		if e == nil do break
		tid := string(cstring(&e.d_name[0]))
		if len(tid) == 0 || tid[0] < '0' || tid[0] > '9' do continue
		data, err := os.read_entire_file_from_path(strings.concatenate({task_dir, "/", tid, "/children"}, context.temp_allocator), context.temp_allocator)
		if err != nil do continue
		next: for f in strings.fields(string(data), context.temp_allocator) {
			k, ok := strconv.parse_int(f)
			if !ok || k <= 1 do continue
			for prev in out do if prev == i32(k) do continue next
			append(&out, i32(k))
		}
	}
	return out[:]
}

fg_itoa :: proc(v: i32) -> string {
	buf := make([]u8, 16, context.temp_allocator)
	return strconv.write_int(buf, i64(v), 10)
}
