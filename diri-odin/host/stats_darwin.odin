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

@(private = "file")
g_darwin_static_ok: bool
@(private = "file")
g_darwin_mem_total: u64
@(private = "file")
g_darwin_boottime: posix.timeval

// macOS: memory in use needs Mach calls, so only the total is reported.
host_stats :: proc() -> (h: rp.Host_Stats) {
	stats_disk(&h)
	la: [1]f64
	if st_getloadavg(&la[0], 1) == 1 do h.load_milli = u32(la[0] * 1000)
	if !g_darwin_static_ok {
		mem: u64
		n := uint(size_of(mem))
		if st_sysctlbyname("hw.memsize", &mem, &n, nil, 0) == 0 do g_darwin_mem_total = mem
		n = uint(size_of(g_darwin_boottime))
		if st_sysctlbyname("kern.boottime", &g_darwin_boottime, &n, nil, 0) != 0 do g_darwin_boottime = {}
		g_darwin_static_ok = true
	}
	h.mem_total = g_darwin_mem_total
	if g_darwin_boottime.tv_sec > 0 {
		now: posix.timeval
		posix.gettimeofday(&now, nil)
		if now.tv_sec > g_darwin_boottime.tv_sec do h.uptime_s = u64(now.tv_sec - g_darwin_boottime.tv_sec)
	}
	return
}
