package sysport_darwin

import "base:runtime"
import "core:c"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

@(private)
read_small :: proc "contextless" (path: cstring, buf: []byte) -> string {
	fd := posix.open(path, {.CLOEXEC})
	if fd < 0 do return ""
	defer posix.close(fd)
	n := posix.read(fd, raw_data(buf), c.size_t(len(buf)))
	return n > 0 ? string(buf[:n]) : ""
}

// "/proc/<pid><tail>" with a NUL, in `buf`.
@(private)
proc_path :: proc "contextless" (buf: []byte, pid: i32, tail: string) -> cstring {
	n := copy(buf, "/proc/")
	digits: [12]byte
	k := len(digits)
	v := pid
	for {
		k -= 1
		digits[k] = '0' + byte(v % 10)
		v /= 10
		if v == 0 do break
	}
	n += copy(buf[n:], digits[k:])
	n += copy(buf[n:len(buf) - 1], tail)
	buf[n] = 0
	return cstring(raw_data(buf))
}

@(private)
boot_time: u64

proc_pidinfo :: proc "c" (pid: posix.pid_t, flavor: PID_Info_Flavor, arg: i64, buffer: rawptr, buffersize: i32) -> i32 {
	context = runtime.default_context()
	path: [64]byte
	if i32(pid) <= 0 do return 0
	switch flavor {
	case .VNODEPATHINFO:
		out := (^proc_vnodepathinfo)(buffer)
		n := posix.readlink(proc_path(path[:], i32(pid), "/cwd"), raw_data(out.pvi_cdir.vip_path[:]), len(out.pvi_cdir.vip_path) - 1)
		if n <= 0 do return 0
		out.pvi_cdir.vip_path[n] = 0
		return buffersize
	case .BSDINFO:
		out := (^proc_bsdinfo)(buffer)
		out^ = {}
		sbuf: [1024]byte
		s := read_small(proc_path(path[:], i32(pid), "/stat"), sbuf[:])
		// pid (comm) state ppid pgrp session tty tpgid ... starttime is field 22. comm may hold ')'.
		a, b := strings.index_byte(s, '('), strings.last_index_byte(s, ')')
		if a < 0 || b < a || b + 2 >= len(s) do return 0
		copy(out.pbi_comm[:len(out.pbi_comm) - 1], s[a + 1:b])
		copy(out.pbi_name[:len(out.pbi_name) - 1], s[a + 1:b])
		rest := s[b + 2:]
		f: int = 3
		for tok in strings.split_iterator(&rest, " ") {
			num := strconv.parse_i64(tok) or_else 0
			switch f {
			case 3: out.pbi_status = tok == "T" || tok == "t" ? 4 : tok == "Z" || tok == "X" ? 5 : 2
			case 4: out.pbi_ppid = u32(num)
			case 5: out.pbi_pgid = u32(num)
			case 7: out.e_tdev = u32(num)
			case 8: out.e_tpgid = u32(num)
			case 22:
				if boot_time == 0 {
					big: [8192]byte
					st := read_small("/proc/uptime", big[:])
					up := strconv.parse_f64(st[:max(0, strings.index_byte(st, ' '))]) or_else 0
					now: posix.timespec
					posix.clock_gettime(.REALTIME, &now)
					boot_time = u64(i64(now.tv_sec) - i64(up))
				}
				out.pbi_start_tvsec = boot_time + u64(num) / 100
				out.pbi_start_tvusec = (u64(num) % 100) * 10000
			}
			f += 1
			if f > 22 do break
		}
		out.pbi_pid = u32(pid)
		st: posix.stat_t
		if posix.stat(proc_path(path[:], i32(pid), ""), &st) == .OK do out.pbi_uid = u32(st.st_uid)
		return buffersize
	}
	return 0
}

proc_pidpath :: proc "c" (pid: posix.pid_t, buffer: [^]byte, buffersize: u32) -> i32 {
	path: [64]byte
	if buffersize < 2 do return 0
	n := posix.readlink(proc_path(path[:], i32(pid), "/exe"), buffer, c.size_t(buffersize - 1))
	if n <= 0 do return 0
	// An executable replaced while it runs (an update) reads "... (deleted)".
	DEL :: " (deleted)"
	if n > len(DEL) && string(buffer[n - len(DEL):n]) == DEL do n -= len(DEL)
	buffer[n] = 0
	return i32(n)
}

// Returns how many pids there are, writing as many as fit (as libproc does).
proc_listallpids :: proc "c" (buffer: [^]i32, buffersize: i32) -> i32 {
	d := posix.opendir("/proc")
	if d == nil do return 0
	defer posix.closedir(d)
	n: i32 = 0
	room := buffersize / size_of(i32)
	for {
		e := posix.readdir(d)
		if e == nil do break
		pid: i32 = 0
		ok := e.d_name[0] != 0
		for ch in e.d_name {
			if ch == 0 do break
			if ch < '0' || ch > '9' { ok = false; break }
			pid = pid * 10 + i32(ch - '0')
		}
		if !ok do continue
		if n < room && buffer != nil do buffer[n] = pid
		n += 1
	}
	return n
}
