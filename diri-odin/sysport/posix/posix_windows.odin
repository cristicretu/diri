#+build windows
// The POSIX calls src/ makes, for Windows: src/plat/posix_win32.c does them. An FD is the value of a
// HANDLE or a SOCKET (both fit in 32 bits); everything src/ polls is a socket.
package sysport_posix

import "core:c"
import sys "core:sys/posix"

foreign import lib "../../src/platform_windows.lib"

Errno  :: sys.Errno
FD     :: distinct c.int
pid_t  :: distinct c.int
uid_t  :: distinct u32
off_t  :: distinct i64
time_t :: distinct i64
nfds_t :: c.uint
rlim_t :: distinct u64
socklen_t :: distinct c.int

result :: enum c.int {
	FAIL = -1,
	OK   = 0,
}

// ── Files ────────────────────────────────────────────────────────────────────

O_Flag_Bits :: enum c.int { WRONLY, RDWR, CREAT, EXCL, TRUNC, APPEND, NONBLOCK, CLOEXEC, NOFOLLOW, NOCTTY, DIRECTORY, SYNC }
O_Flags     :: bit_set[O_Flag_Bits; c.int]
O_NONBLOCK  :: 1 << uint(O_Flag_Bits.NONBLOCK)
FD_CLOEXEC  :: 1

FCNTL_Cmd :: enum c.int { DUPFD, GETFD, SETFD, GETFL, SETFL }

Mode_Bits :: enum c.int { IXOTH, IWOTH, IROTH, IXGRP, IWGRP, IRGRP, IXUSR, IWUSR, IRUSR, SVTX, SGID, SUID, FIFO, CHR, DIR, REG, LNK }
mode_t    :: bit_set[Mode_Bits; u32]
S_IRWXU   :: mode_t{.IRUSR, .IWUSR, .IXUSR}
S_IRWXG   :: mode_t{.IRGRP, .IWGRP, .IXGRP}
S_IRWXO   :: mode_t{.IROTH, .IWOTH, .IXOTH}
S_ISDIR :: proc "contextless" (m: mode_t) -> bool { return .DIR in m }
S_ISLNK :: proc "contextless" (m: mode_t) -> bool { return .LNK in m }
mode_number :: proc "contextless" (m: mode_t) -> u32 { return transmute(u32)m }

Mode_Access :: enum c.int { X_OK, W_OK, R_OK }
Whence      :: enum c.int { SET, CUR, END }

timespec :: struct {
	tv_sec:  time_t,
	tv_nsec: c.longlong,
}

stat_t :: struct {
	st_mode: mode_t,
	st_uid:  uid_t,
	st_ino:  u64,
	st_size: off_t,
	st_atim: timespec,
	st_mtim: timespec,
	st_ctim: timespec,
}

DIR    :: distinct rawptr
dirent :: struct {
	d_type: enum u8 { UNKNOWN = 0, DIR = 4, REG = 8, LNK = 10 },
	d_name: [1023]u8,
}
FILE :: rawptr

dirent_name :: proc "contextless" (e: ^dirent) -> string { return string(cstring(&e.d_name[0])) }

// ── Waiting, sockets ─────────────────────────────────────────────────────────

Poll_Event_Bits :: enum c.short { IN, PRI, OUT, ERR, HUP, NVAL }
Poll_Event      :: bit_set[Poll_Event_Bits; c.short]
pollfd :: struct {
	fd:      FD,
	events:  Poll_Event,
	revents: Poll_Event,
}

AF          :: enum c.int { UNSPEC = 0, UNIX = 1, INET = 2 }
Sock        :: enum c.int { STREAM = 1, DGRAM = 2 }
Protocol    :: enum c.int { IP = 0, TCP = 6 }
Sock_Option :: enum c.int { REUSEADDR = 4, SNDTIMEO = 0x1005, RCVTIMEO = 0x1006, ERROR = 0x1007 }
Msg_Flags   :: distinct bit_set[enum c.int { PEEK = 1 }; c.int]
SOL_SOCKET  :: 0xffff

sockaddr :: struct {
	sa_family: u16,
	sa_data:   [14]u8,
}
sockaddr_un :: struct {
	sun_family: enum u16 { UNIX = 1 },
	sun_path:   [108]c.char,
}
sockaddr_un_set_len :: proc "contextless" (addr: ^sockaddr_un) {}

// ── Processes, time ──────────────────────────────────────────────────────────

Signal         :: enum c.int { SIGHUP = 1, SIGINT = 2, SIGQUIT = 3, SIGKILL = 9, SIGPIPE = 13, SIGTERM = 15, SIGCONT = 19, SIGSTOP = 17 }
Wait_Flags     :: bit_set[enum c.int { NOHANG }; c.int]
Clock          :: enum c.int { REALTIME, MONOTONIC, THREAD_CPUTIME_ID, PROCESS_CPUTIME_ID }
Resource       :: enum c.int { NOFILE }
rlimit :: struct {
	rlim_cur: rlim_t,
	rlim_max: rlim_t,
}
passwd :: struct {
	pw_name: cstring,
	pw_dir:  cstring,
	pw_shell: cstring,
}
tm :: struct {
	tm_sec, tm_min, tm_hour, tm_mday, tm_mon, tm_year, tm_wday, tm_yday, tm_isdst: c.int,
	tm_gmtoff: c.longlong,
}

WEXITSTATUS :: proc "contextless" (s: c.int) -> c.int { return (s >> 8) & 0xff }

@(default_calling_convention = "c", link_prefix = "dpx_")
foreign lib {
	open     :: proc(path: cstring, flags: O_Flags, mode: mode_t = {}) -> FD ---
	close    :: proc(fd: FD) -> result ---
	dup      :: proc(fd: FD) -> FD ---
	read     :: proc(fd: FD, buf: rawptr, n: c.size_t) -> c.ssize_t ---
	write    :: proc(fd: FD, buf: rawptr, n: c.size_t) -> c.ssize_t ---
	pread    :: proc(fd: FD, buf: rawptr, n: c.size_t, off: off_t) -> c.ssize_t ---
	lseek    :: proc(fd: FD, off: off_t, whence: Whence) -> off_t ---
	fsync    :: proc(fd: FD) -> result ---
	fcntl    :: proc(fd: FD, cmd: FCNTL_Cmd, arg: c.int = 0) -> c.int ---
	pipe     :: proc(fds: ^[2]FD) -> result ---
	poll     :: proc(fds: [^]pollfd, n: nfds_t, timeout_ms: c.int) -> c.int ---

	access   :: proc(path: cstring, how: bit_set[Mode_Access; c.int]) -> result ---
	chmod    :: proc(path: cstring, mode: mode_t) -> result ---
	mkdir    :: proc(path: cstring, mode: mode_t) -> result ---
	rmdir    :: proc(path: cstring) -> result ---
	unlink   :: proc(path: cstring) -> result ---
	rename   :: proc(from, to: cstring) -> result ---
	stat     :: proc(path: cstring, st: ^stat_t) -> result ---
	lstat    :: proc(path: cstring, st: ^stat_t) -> result ---
	realpath :: proc(path: cstring, out: [^]u8 = nil) -> cstring ---
	opendir  :: proc(path: cstring) -> DIR ---
	readdir  :: proc(d: DIR) -> ^dirent ---
	closedir :: proc(d: DIR) -> result ---
	popen    :: proc(command, mode: cstring) -> FILE ---
	pclose   :: proc(f: FILE) -> c.int ---
	fread    :: proc(buf: rawptr, size, n: c.size_t, f: FILE) -> c.size_t ---

	socket     :: proc(family: AF, type: Sock, protocol: Protocol = .IP) -> FD ---
	socketpair :: proc(family: AF, type: Sock, protocol: Protocol, out: ^[2]FD) -> result ---
	connect    :: proc(fd: FD, addr: ^sockaddr, n: socklen_t) -> result ---
	accept     :: proc(fd: FD, addr: ^sockaddr, n: ^socklen_t) -> FD ---
	listen     :: proc(fd: FD, backlog: c.int) -> result ---
	recv       :: proc(fd: FD, buf: rawptr, n: c.size_t, flags: Msg_Flags) -> c.ssize_t ---
	send       :: proc(fd: FD, buf: rawptr, n: c.size_t, flags: Msg_Flags) -> c.ssize_t ---
	setsockopt :: proc(fd: FD, level: c.int, name: Sock_Option, val: rawptr, n: socklen_t) -> result ---
	getsockopt :: proc(fd: FD, level: c.int, name: Sock_Option, val: rawptr, n: ^socklen_t) -> result ---

	getpid      :: proc() -> pid_t ---
	getppid     :: proc() -> pid_t ---
	getuid      :: proc() -> uid_t ---
	getpwuid    :: proc(uid: uid_t) -> ^passwd ---
	kill        :: proc(pid: pid_t, sig: Signal) -> result ---
	waitpid     :: proc(pid: pid_t, status: ^c.int, flags: Wait_Flags) -> pid_t ---
	signal      :: proc(sig: Signal, handler: proc "c" (Signal)) -> rawptr ---
	posix_spawn :: proc(pid: ^pid_t, path: cstring, fa, attr: rawptr, argv, env: [^]cstring) -> Errno ---
	getrlimit   :: proc(r: Resource, out: ^rlimit) -> result ---
	setrlimit   :: proc(r: Resource, lim: ^rlimit) -> result ---
	clock_gettime :: proc(clock: Clock, out: ^timespec) -> result ---
	localtime_r   :: proc(t: ^time_t, out: ^tm) -> ^tm ---

	@(private) last_error :: proc() -> Errno ---
	@(private) environ_utf8 :: proc() -> [^]cstring ---
}

errno :: proc "contextless" () -> Errno { return last_error() }
process_environ :: proc "contextless" () -> [^]cstring { return environ_utf8() }
