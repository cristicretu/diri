#+build !linux, !windows
package cua

import "core:sys/posix"

shm_platform_try_memfd :: proc() -> posix.FD {
	return -1
}
