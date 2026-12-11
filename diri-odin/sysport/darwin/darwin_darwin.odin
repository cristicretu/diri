// What src/ reads about other processes. macOS's libproc by another name here; Linux reads /proc
// (darwin_linux.odin) and Windows asks daemon_win32.c (darwin_windows.odin), through the same calls.
package sysport_darwin

import sys "core:sys/darwin"

proc_bsdinfo       :: sys.proc_bsdinfo
proc_vnodepathinfo :: sys.proc_vnodepathinfo
proc_pidinfo       :: sys.proc_pidinfo
proc_pidpath       :: sys.proc_pidpath
proc_listallpids   :: sys.proc_listallpids
