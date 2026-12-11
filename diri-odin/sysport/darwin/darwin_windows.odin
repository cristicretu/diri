package sysport_darwin

import "../posix"

foreign import lib "../../src/platform_windows.lib"

// src/daemon_win32.c
@(default_calling_convention = "c")
foreign lib {
	proc_pidinfo     :: proc(pid: posix.pid_t, flavor: PID_Info_Flavor, arg: i64, buffer: rawptr, buffersize: i32) -> i32 ---
	proc_pidpath     :: proc(pid: posix.pid_t, buffer: [^]byte, buffersize: u32) -> i32 ---
	proc_listallpids :: proc(buffer: [^]i32, buffersize: i32) -> i32 ---
}
