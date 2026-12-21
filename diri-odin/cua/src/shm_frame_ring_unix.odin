#+build !windows
package cua

import "core:c"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// UNIX SHARED-MEMORY RING BACKING & SCM_RIGHTS CONTROL LANE
//
// - macOS: `shm_open(O_CREAT|O_EXCL|O_RDWR, 0600)` immediately followed by
//          `shm_unlink` so no stale object ever persists after crash/SIGKILL.
// - Linux: `memfd_create("diri_cua_ring", MFD_CLOEXEC)` with unlinked
//          `shm_open` fallback on older kernels.
// - Peer handoff: passes the unlinked shm fd over a Unix domain socket via
//   `SCM_RIGHTS` (`sendmsg`/`recvmsg`), followed by compact 64-byte binary
//   `Shm_Frame_Desc` frames (non-blocking producer writes).
// ═════════════════════════════════════════════════════════════════════════════

@(private = "file")
g_shm_ring_seq: u64

@(private = "file")
shm_cmsg_align :: #force_inline proc(n: uintptr) -> uintptr {
	when ODIN_OS == .Linux {
		a :: uintptr(size_of(c.size_t) - 1)
	} else {
		a :: uintptr(size_of(u32) - 1)
	}
	return (n + a) & ~a
}

@(private = "file")
shm_cmsg_space :: #force_inline proc(data_len: uintptr) -> uintptr {
	return shm_cmsg_align(size_of(posix.cmsghdr)) + shm_cmsg_align(data_len)
}

@(private = "file")
shm_cmsg_len :: #force_inline proc(data_len: uintptr) -> uintptr {
	return shm_cmsg_align(size_of(posix.cmsghdr)) + data_len
}

@(private = "file")
shm_create_unlinked_fd :: proc(total_bytes: int) -> (fd: posix.FD, ring_id: u64, ok: bool) {
	pid := i32(posix.getpid())
	seq := sync.atomic_add_explicit(&g_shm_ring_seq, 1, .Relaxed) + 1
	now_ns := u64(time.time_to_unix_nano(time.now()))
	ring_id = (u64(u32(pid)) << 32) ~ (seq * 0x9E3779B97F4A7C15) ~ (now_ns & 0xFFFFFFFF)
	if ring_id == 0 do ring_id = 1

	fd = shm_platform_try_memfd()

	if fd < 0 {
		// macOS POSIX shm names must be <= 31 bytes (PSHMNAMLEN) including leading '/'.
		for attempt := 0; attempt < 8; attempt += 1 {
			name := fmt.tprintf("/dcua_%x_%x", u32(pid) & 0xFFFFF, u32((seq + u64(attempt)) & 0xFFFFF))
			cname := strings.clone_to_cstring(name, context.temp_allocator)
			when ODIN_OS == .Darwin {
				cand := posix.shm_open(cname, {.RDWR, .CREAT, .EXCL}, c.uint(0o600))
			} else {
				cand := posix.shm_open(cname, {.RDWR, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
			}
			if cand >= 0 {
				// Unlink immediately: kernel keeps the backing pages alive while any fd or mmap exists.
				_ = posix.shm_unlink(cname)
				_ = posix.fcntl(cand, .SETFD, c.int(posix.FD_CLOEXEC))
				fd = cand
				break
			}
		}
	}

	if fd < 0 do return -1, 0, false
	if posix.ftruncate(fd, posix.off_t(total_bytes)) != .OK {
		_ = posix.close(fd)
		return -1, 0, false
	}
	return fd, ring_id, true
}

shm_ring_create :: proc(slot_bytes := SHM_RING_DEFAULT_SLOT_BYTES) -> (ring: Shm_Frame_Ring, ok: bool) {
	slot_cap, slot_stride, total_bytes := shm_ring_calc_layout(slot_bytes)
	fd, ring_id, fd_ok := shm_create_unlinked_fd(total_bytes)
	if !fd_ok do return {}, false

	ptr := posix.mmap(nil, c.size_t(total_bytes), {.READ, .WRITE}, {.SHARED}, fd, 0)
	if ptr == nil || ptr == posix.MAP_FAILED {
		_ = posix.close(fd)
		return {}, false
	}

	ring = Shm_Frame_Ring{
		base  = ptr,
		os_fd = i32(fd),
	}
	shm_ring_init_header(&ring, slot_cap, slot_stride, total_bytes, i32(posix.getpid()), ring_id)
	return ring, true
}

// Attaches to an existing ring from a file descriptor received via `SCM_RIGHTS` (or `dup`).
shm_ring_attach_fd :: proc(fd: i32, take_ownership := true) -> (ring: Shm_Frame_Ring, ok: bool) {
	if fd < 0 do return {}, false
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK || st.st_size < posix.off_t(SHM_RING_HEADER_SIZE) {
		if take_ownership do _ = posix.close(posix.FD(fd))
		return {}, false
	}
	total_bytes := int(st.st_size)
	ptr := posix.mmap(nil, c.size_t(total_bytes), {.READ, .WRITE}, {.SHARED}, posix.FD(fd), 0)
	if ptr == nil || ptr == posix.MAP_FAILED {
		if take_ownership do _ = posix.close(posix.FD(fd))
		return {}, false
	}

	ring = Shm_Frame_Ring{
		base  = ptr,
		os_fd = take_ownership ? fd : -1,
	}
	if !shm_ring_validate_mapping(&ring, total_bytes, i32(posix.getpid())) {
		_ = posix.munmap(ptr, c.size_t(total_bytes))
		if take_ownership do _ = posix.close(posix.FD(fd))
		return {}, false
	}
	return ring, true
}

shm_ring_destroy :: proc(r: ^Shm_Frame_Ring) {
	if r == nil do return
	if r.base != nil && r.total_bytes > 0 {
		if !r.is_producer && r.valid {
			hdr := (^Shm_Ring_Header)(r.base)
			sync.atomic_sub_explicit(&hdr.consumer_attached, 1, .Release)
		}
		_ = posix.munmap(r.base, c.size_t(r.total_bytes))
	}
	if r.os_fd >= 0 {
		_ = posix.close(posix.FD(r.os_fd))
	}
	if len(r.mapping_name) > 0 {
		delete(r.mapping_name)
	}
	r^ = {}
	r.os_fd = -1
}

// ── Unix Socket SCM_RIGHTS FD Handoff & Compact Control Lane ─────────────────

// Sends `hello` bytes together with `shm_fd` as an `SCM_RIGHTS` ancillary message.
shm_ctrl_send_fd :: proc(sock_fd: i32, shm_fd: i32, hello := SHM_CTRL_HELLO_MAGIC) -> bool {
	if sock_fd < 0 || shm_fd < 0 || len(hello) == 0 do return false

	iov := posix.iovec{
		iov_base = raw_data(transmute([]u8)hello),
		iov_len  = c.size_t(len(hello)),
	}

	ctrl_buf: [8]u64 // 64 bytes, 8-byte aligned
	cmsg_space := shm_cmsg_space(size_of(c.int))
	if int(cmsg_space) > size_of(ctrl_buf) do return false

	hdr := posix.msghdr{
		msg_iov        = &iov,
		msg_iovlen     = 1,
		msg_control    = &ctrl_buf[0],
		msg_controllen = auto_cast cmsg_space,
	}

	cmsg := (^posix.cmsghdr)(&ctrl_buf[0])
	cmsg.cmsg_level = posix.SOL_SOCKET
	cmsg.cmsg_type = posix.SCM_RIGHTS
	cmsg.cmsg_len = auto_cast shm_cmsg_len(size_of(c.int))

	data_ptr := (^c.int)(uintptr(cmsg) + shm_cmsg_align(size_of(posix.cmsghdr)))
	data_ptr^ = c.int(shm_fd)

	n := posix.sendmsg(posix.FD(sock_fd), &hdr, {})
	return n == c.ssize_t(len(hello))
}

// Receives `hello` + an `SCM_RIGHTS` shm file descriptor from `sock_fd` (with bounded poll timeout).
shm_ctrl_recv_fd :: proc(sock_fd: i32, timeout_ms := 1000) -> (shm_fd: i32, ok: bool) {
	if sock_fd < 0 do return -1, false

	pfd := posix.pollfd{fd = posix.FD(sock_fd), events = {.IN}}
	if posix.poll(&pfd, 1, i32(timeout_ms)) <= 0 do return -1, false

	hello_buf: [16]u8
	iov := posix.iovec{
		iov_base = &hello_buf[0],
		iov_len  = len(SHM_CTRL_HELLO_MAGIC),
	}

	ctrl_buf: [8]u64 // 64 bytes, 8-byte aligned
	hdr := posix.msghdr{
		msg_iov        = &iov,
		msg_iovlen     = 1,
		msg_control    = &ctrl_buf[0],
		msg_controllen = auto_cast size_of(ctrl_buf),
	}

	n := posix.recvmsg(posix.FD(sock_fd), &hdr, {})
	if n != c.ssize_t(len(SHM_CTRL_HELLO_MAGIC)) do return -1, false
	if string(hello_buf[:n]) != SHM_CTRL_HELLO_MAGIC do return -1, false

	if hdr.msg_controllen < auto_cast size_of(posix.cmsghdr) do return -1, false
	cmsg := (^posix.cmsghdr)(&ctrl_buf[0])
	if cmsg.cmsg_level != posix.SOL_SOCKET || cmsg.cmsg_type != posix.SCM_RIGHTS do return -1, false
	if uintptr(cmsg.cmsg_len) < shm_cmsg_len(size_of(c.int)) do return -1, false

	data_ptr := (^c.int)(uintptr(cmsg) + shm_cmsg_align(size_of(posix.cmsghdr)))
	rfd := i32(data_ptr^)
	if rfd < 0 do return -1, false
	_ = posix.fcntl(posix.FD(rfd), .SETFD, c.int(posix.FD_CLOEXEC))
	return rfd, true
}

// Non-blocking send of a compact 64-byte frame descriptor over the control lane.
// Caller never stalls on a full peer buffer (drop-oldest semantics).
shm_ctrl_try_send_desc :: proc(sock_fd: i32, desc: ^Shm_Frame_Desc) -> (sent: bool, broken: bool) {
	if sock_fd < 0 || desc == nil do return false, true

	// Non-blocking readiness check so producer never stalls on slow consumers.
	pfd := posix.pollfd{fd = posix.FD(sock_fd), events = {.OUT}}
	pr := posix.poll(&pfd, 1, 0)
	if pr == 0 do return false, false
	if pr < 0 do return false, true
	if .ERR in pfd.revents || .HUP in pfd.revents || .NVAL in pfd.revents {
		return false, true
	}

	wire: [SHM_DESC_BYTES]u8
	shm_frame_desc_encode(desc, &wire)

	n := posix.send(posix.FD(sock_fd), &wire[0], SHM_DESC_BYTES, {})
	if n == SHM_DESC_BYTES do return true, false
	if n < 0 {
		err := posix.errno()
		if err == .EAGAIN || err == .EWOULDBLOCK || err == .EINTR {
			return false, false
		}
		return false, true
	}
	// Partial write on stream socket: drain remaining bytes briefly or mark broken to preserve framing.
	rem := SHM_DESC_BYTES - int(n)
	off := int(n)
	for rem > 0 {
		pfd2 := posix.pollfd{fd = posix.FD(sock_fd), events = {.OUT}}
		if posix.poll(&pfd2, 1, 5) <= 0 do return false, true
		w := posix.send(posix.FD(sock_fd), &wire[off], c.size_t(rem), {})
		if w <= 0 do return false, true
		off += int(w)
		rem -= int(w)
	}
	return true, false
}

// Reads one compact 64-byte frame descriptor from the Unix control lane.
shm_ctrl_recv_desc :: proc(sock_fd: i32, timeout_ms := 1000) -> (desc: Shm_Frame_Desc, ok: bool) {
	if sock_fd < 0 do return {}, false
	wire: [SHM_DESC_BYTES]u8
	got := 0
	deadline := time.tick_now()
	for got < SHM_DESC_BYTES {
		elapsed := int(time.duration_milliseconds(time.tick_since(deadline)))
		left := timeout_ms - elapsed
		if left <= 0 do return {}, false
		pfd := posix.pollfd{fd = posix.FD(sock_fd), events = {.IN}}
		if posix.poll(&pfd, 1, i32(left)) <= 0 do return {}, false
		n := posix.recv(posix.FD(sock_fd), &wire[got], c.size_t(SHM_DESC_BYTES - got), {})
		if n <= 0 do return {}, false
		got += int(n)
	}
	return shm_frame_desc_decode(wire[:])
}

// Binds a local non-blocking Unix domain socket listener for shm peer negotiation.
shm_ctrl_listen :: proc(sock_path: string) -> (listen_fd: i32, ok: bool) {
	if len(sock_path) == 0 do return -1, false
	addr, aok := ext_sockaddr(sock_path)
	if !aok do return -1, false
	cpath := strings.clone_to_cstring(sock_path, context.temp_allocator)
	_ = posix.unlink(cpath)

	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return -1, false
	_ = posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC))

	if posix.bind(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK {
		_ = posix.close(fd)
		return -1, false
	}
	_ = posix.chmod(cpath, {.IRUSR, .IWUSR})
	if posix.listen(fd, 8) != .OK {
		_ = posix.close(fd)
		_ = posix.unlink(cpath)
		return -1, false
	}
	flags := posix.fcntl(fd, .GETFL)
	_ = posix.fcntl(fd, .SETFL, flags | c.int(posix.O_NONBLOCK))
	return i32(fd), true
}

// Accepts one pending shm consumer (non-blocking) and immediately transfers the ring fd via SCM_RIGHTS.
shm_ctrl_accept_peer :: proc(listen_fd: i32, ring: ^Shm_Frame_Ring) -> (peer_fd: i32, ok: bool) {
	if listen_fd < 0 || ring == nil || !ring.valid || ring.os_fd < 0 do return -1, false
	cfd := posix.accept(posix.FD(listen_fd), nil, nil)
	if cfd < 0 do return -1, false
	_ = posix.fcntl(cfd, .SETFD, c.int(posix.FD_CLOEXEC))
	if !shm_ctrl_send_fd(i32(cfd), ring.os_fd) {
		_ = posix.close(cfd)
		return -1, false
	}
	flags := posix.fcntl(cfd, .GETFL)
	_ = posix.fcntl(cfd, .SETFL, flags | c.int(posix.O_NONBLOCK))
	return i32(cfd), true
}

// Connects a local shm consumer to `sock_path`, receives the ring fd via `SCM_RIGHTS`,
// and mmaps the 8-slot lock-free ring.
shm_ctrl_connect_peer :: proc(sock_path: string, timeout_ms := 1000) -> (sock_fd: i32, ring: Shm_Frame_Ring, ok: bool) {
	if len(sock_path) == 0 do return -1, {}, false
	addr, aok := ext_sockaddr(sock_path)
	if !aok do return -1, {}, false
	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return -1, {}, false
	_ = posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC))
	if posix.connect(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK {
		_ = posix.close(fd)
		return -1, {}, false
	}
	rfd, rok := shm_ctrl_recv_fd(i32(fd), timeout_ms)
	if !rok {
		_ = posix.close(fd)
		return -1, {}, false
	}
	mapped, mok := shm_ring_attach_fd(rfd, take_ownership = true)
	if !mok {
		_ = posix.close(fd)
		return -1, {}, false
	}
	return i32(fd), mapped, true
}

shm_ctrl_close_fd :: proc(fd: i32) {
	if fd >= 0 do _ = posix.close(posix.FD(fd))
}

shm_ctrl_set_nonblock :: proc(fd: i32) {
	if fd < 0 do return
	flags := posix.fcntl(posix.FD(fd), .GETFL)
	_ = posix.fcntl(posix.FD(fd), .SETFL, flags | c.int(posix.O_NONBLOCK))
}
