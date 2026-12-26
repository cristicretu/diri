#+build !windows
// The POSIX calls src/ makes. On macOS and Linux these are core:sys/posix itself, by another name;
// Windows has its own (posix_windows.odin). src/ imports this package so the two agree on names.
package sysport_posix

import sys "core:sys/posix"

FCNTL_Cmd :: sys.FCNTL_Cmd
FD :: sys.FD
FD_CLOEXEC :: sys.FD_CLOEXEC
O_Flags :: sys.O_Flags
O_NONBLOCK :: sys.O_NONBLOCK
Poll_Event :: sys.Poll_Event
SOL_SOCKET :: sys.SOL_SOCKET
S_IRWXG :: sys.S_IRWXG
S_IRWXO :: sys.S_IRWXO
S_IRWXU :: sys.S_IRWXU
S_ISDIR :: sys.S_ISDIR
S_ISLNK :: sys.S_ISLNK
Signal :: sys.Signal
Sock_Option :: sys.Sock_Option
WEXITSTATUS :: sys.WEXITSTATUS
accept :: sys.accept
access :: sys.access
chmod :: sys.chmod
clock_gettime :: sys.clock_gettime
close :: sys.close
closedir :: sys.closedir
connect :: sys.connect
dup :: sys.dup
errno :: sys.errno
fcntl :: sys.fcntl
fread :: sys.fread
fsync :: sys.fsync
getpid :: sys.getpid
getppid :: sys.getppid
getpwuid :: sys.getpwuid
getrlimit :: sys.getrlimit
getsid :: sys.getsid
getpgid :: sys.getpgid
getsockopt :: sys.getsockopt
getuid :: sys.getuid
itimerval :: sys.itimerval
kill :: sys.kill
listen :: sys.listen
localtime_r :: sys.localtime_r
tzset :: sys.tzset
lseek :: sys.lseek
lstat :: sys.lstat
mkdir :: sys.mkdir
mode_t :: sys.mode_t
nfds_t :: sys.nfds_t
off_t :: sys.off_t
open :: sys.open
opendir :: sys.opendir
pclose :: sys.pclose
pid_t :: sys.pid_t
pipe :: sys.pipe
poll :: sys.poll
pollfd :: sys.pollfd
popen :: sys.popen
posix_spawn :: sys.posix_spawn
pread :: sys.pread
read :: sys.read
readdir :: sys.readdir
realpath :: sys.realpath
recv :: sys.recv
rename :: sys.rename
result :: sys.result
rlim_t :: sys.rlim_t
rlimit :: sys.rlimit
rmdir :: sys.rmdir
send :: sys.send
setitimer :: sys.setitimer // tests only, macOS and Linux
setrlimit :: sys.setrlimit
setsockopt :: sys.setsockopt
signal :: sys.signal
sockaddr :: sys.sockaddr
sockaddr_un :: sys.sockaddr_un
socket :: sys.socket
socketpair :: sys.socketpair
socklen_t :: sys.socklen_t
stat :: sys.stat
stat_t :: sys.stat_t
time_t :: sys.time_t
timespec :: sys.timespec
tm :: sys.tm
unlink :: sys.unlink
waitpid :: sys.waitpid
write :: sys.write

process_environ :: proc "contextless" () -> [^]cstring {
	return sys.environ
}
Errno :: sys.Errno

// macOS's sockaddr_un says how long it is; Linux's has no such field.
sockaddr_un_set_len :: proc "contextless" (addr: ^sockaddr_un) {
	when ODIN_OS == .Darwin do addr.sun_len = u8(size_of(addr^))
}

dirent_name :: proc "contextless" (e: ^sys.dirent) -> string {
	when ODIN_OS == .Darwin {
		return string((cast([^]u8)&e.d_name[0])[:e.d_namelen])
	} else {
		return string(cstring(&e.d_name[0]))
	}
}

mode_number :: proc "contextless" (m: sys.mode_t) -> u32 {
	when ODIN_OS == .Darwin {
		return u32(transmute(u16)m)
	} else {
		return transmute(u32)m
	}
}
