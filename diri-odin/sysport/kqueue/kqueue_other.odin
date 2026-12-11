#+build !darwin
package sysport_kqueue

import "core:c"
import posix "../posix"

KQ :: posix.FD

Flag   :: enum u16 { Add, Delete, Enable, Disable, One_Shot, Clear }
Filter :: enum i16 { Read, Write, VNode, Proc, Timer }
VNode_Flag :: enum u32 { Delete, Write, Extend, Attrib, Link, Rename, Revoke }

Proc_Flag  :: enum u32 { Exit, Fork, Exec }
Timer_Flag :: enum u32 { Seconds, USeconds, Absolute }

KEvent :: struct {
	ident:  uintptr,
	filter: Filter,
	flags:  bit_set[Flag; u16],
	fflags: struct {
		vnode: bit_set[VNode_Flag; u32],
		fproc: bit_set[Proc_Flag; u32],
		timer: bit_set[Timer_Flag; u32],
	},
	data:   c.long,
	udata:  rawptr,
}

kqueue :: proc() -> (kq: KQ, err: posix.Errno) {
	return -1, .ENOSYS
}

kevent :: proc(kq: KQ, change_list: []KEvent, event_list: []KEvent, timeout: ^posix.timespec) -> (n_events: c.int, err: posix.Errno) {
	return 0, .ENOSYS
}
