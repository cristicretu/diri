#+build darwin
package diri

import "core:strings"
import "core:sys/darwin"
import "core:sys/posix"

// Working directories of this user's processes, through libproc (no lsof, no fork). Other users'
// processes can't be read and can't hold a folder in this user's ~/.diri-odin anyway.
wtc_process_cwds_darwin :: proc() -> ([]string, bool) {
	pids := make([]i32, 8192, context.temp_allocator)
	n := int(darwin.proc_listallpids(raw_data(pids), i32(len(pids) * size_of(i32))))
	if n <= 0 do return nil, false
	out := make([dynamic]string, 0, 256, context.temp_allocator)
	info: darwin.proc_vnodepathinfo
	for pid in pids[:min(n, len(pids))] {
		if pid <= 0 do continue
		if darwin.proc_pidinfo(posix.pid_t(pid), .VNODEPATHINFO, 0, &info, size_of(info)) != size_of(info) do continue
		c := string(cstring(&info.pvi_cdir.vip_path[0]))
		if len(c) > 0 do append(&out, strings.clone(c, context.temp_allocator))
	}
	return out[:], true
}
