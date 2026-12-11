// File and process change events. macOS's kqueue by another name; elsewhere kqueue.odin says there is
// none, and callers fall back to what they do when one can't be opened.
package sysport_kqueue

import sys "core:sys/kqueue"

KQ     :: sys.KQ
KEvent :: sys.KEvent
kqueue :: sys.kqueue
kevent :: sys.kevent
