#+build darwin
package main

import "core:sys/posix"
import rp "../rproto"

foreign import st_system "system:System"
@(default_calling_convention = "c")
foreign st_system {
	@(link_name = "sysctlbyname") st_sysctlbyname :: proc(name: cstring, oldp: rawptr, oldlenp: ^uint, newp: rawptr, newlen: uint) -> i32 ---
	@(link_name = "getloadavg") st_getloadavg :: proc(loadavg: [^]f64, nelem: i32) -> i32 ---
}

// macOS: memory in use needs Mach calls, so only the total is reported.
host_stats :: proc() -> (h: rp.Host_Stats) {
	stats_disk(&h)
	la: [1]f64
	if st_getloadavg(&la[0], 1) == 1 do h.load_milli = u32(la[0] * 1000)
	mem: u64
	n := uint(size_of(mem))
	if st_sysctlbyname("hw.memsize", &mem, &n, nil, 0) == 0 do h.mem_total = mem
	bt: posix.timeval
	n = uint(size_of(bt))
	if st_sysctlbyname("kern.boottime", &bt, &n, nil, 0) == 0 {
		now: posix.timeval
		posix.gettimeofday(&now, nil)
		if now.tv_sec > bt.tv_sec do h.uptime_s = u64(now.tv_sec - bt.tv_sec)
	}
	return
}
