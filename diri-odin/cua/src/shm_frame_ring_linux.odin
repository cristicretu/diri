#+build linux
package cua

import "core:sys/linux"
import "core:sys/posix"

shm_platform_try_memfd :: proc() -> posix.FD {
	if mfd, merr := linux.memfd_create("diri_cua_ring", {.CLOEXEC}); merr == .NONE && mfd >= 0 {
		return posix.FD(mfd)
	}
	return -1
}
