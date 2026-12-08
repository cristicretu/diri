#+build linux
package main

import "core:os"
import "core:strconv"
import "core:strings"
import rp "../rproto"

host_stats :: proc() -> (h: rp.Host_Stats) {
	stats_disk(&h)
	if d, err := os.read_entire_file_from_path("/proc/loadavg", context.temp_allocator); err == nil {
		f := strings.fields(string(d), context.temp_allocator)
		if len(f) > 0 {
			if v, ok := strconv.parse_f64(f[0]); ok do h.load_milli = u32(v * 1000)
		}
	}
	if d, err := os.read_entire_file_from_path("/proc/uptime", context.temp_allocator); err == nil {
		f := strings.fields(string(d), context.temp_allocator)
		if len(f) > 0 {
			if v, ok := strconv.parse_f64(f[0]); ok do h.uptime_s = u64(v)
		}
	}
	if d, err := os.read_entire_file_from_path("/proc/meminfo", context.temp_allocator); err == nil {
		rest := string(d)
		for line in strings.split_lines_iterator(&rest) {
			f := strings.fields(line, context.temp_allocator)
			if len(f) < 2 do continue
			kb, ok := strconv.parse_u64(f[1])
			if !ok do continue
			switch f[0] {
			case "MemTotal:":     h.mem_total = kb * 1024
			case "MemAvailable:": h.mem_avail = kb * 1024
			}
		}
	}
	return
}
