#+build windows
package cua

import "core:fmt"
import "core:strings"
import "core:sync"
import win32 "core:sys/windows"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// WINDOWS NAMED FILE MAPPING BACKING FOR SHM FRAME RING
// ═════════════════════════════════════════════════════════════════════════════

@(private = "file")
g_shm_win_seq: u64

shm_ring_create :: proc(slot_bytes := SHM_RING_DEFAULT_SLOT_BYTES) -> (ring: Shm_Frame_Ring, ok: bool) {
	slot_cap, slot_stride, total_bytes := shm_ring_calc_layout(slot_bytes)
	pid := i32(win32.GetCurrentProcessId())
	seq := sync.atomic_add_explicit(&g_shm_win_seq, 1, .Relaxed) + 1
	now_ns := u64(time.time_to_unix_nano(time.now()))
	ring_id := (u64(u32(pid)) << 32) ~ (seq * 0x9E3779B97F4A7C15) ~ (now_ns & 0xFFFFFFFF)
	if ring_id == 0 do ring_id = 1

	name := fmt.aprintf("Local\\diri_cua_ring_%d_%d", pid, seq)
	wname := win32.utf8_to_wstring(name, context.temp_allocator)
	hi := win32.DWORD(u64(total_bytes) >> 32)
	lo := win32.DWORD(u64(total_bytes) & 0xFFFFFFFF)
	hmap := win32.CreateFileMappingW(win32.INVALID_HANDLE_VALUE, nil, win32.PAGE_READWRITE, hi, lo, wname)
	if hmap == nil {
		delete(name)
		return {}, false
	}
	view := win32.MapViewOfFile(hmap, win32.FILE_MAP_ALL_ACCESS, 0, 0, win32.SIZE_T(total_bytes))
	if view == nil {
		win32.CloseHandle(hmap)
		delete(name)
		return {}, false
	}

	ring = Shm_Frame_Ring{
		base         = view,
		os_fd        = -1,
		os_handle    = rawptr(hmap),
		mapping_name = name,
	}
	shm_ring_init_header(&ring, slot_cap, slot_stride, total_bytes, pid, ring_id)
	return ring, true
}

shm_ring_open_named :: proc(name: string, total_bytes: int) -> (ring: Shm_Frame_Ring, ok: bool) {
	if len(name) == 0 || total_bytes < SHM_RING_HEADER_SIZE do return {}, false
	wname := win32.utf8_to_wstring(name, context.temp_allocator)
	hmap := win32.OpenFileMappingW(win32.FILE_MAP_ALL_ACCESS, false, wname)
	if hmap == nil do return {}, false
	view := win32.MapViewOfFile(hmap, win32.FILE_MAP_ALL_ACCESS, 0, 0, win32.SIZE_T(total_bytes))
	if view == nil {
		win32.CloseHandle(hmap)
		return {}, false
	}
	ring = Shm_Frame_Ring{
		base         = view,
		os_fd        = -1,
		os_handle    = rawptr(hmap),
		mapping_name = strings.clone(name),
	}
	if !shm_ring_validate_mapping(&ring, total_bytes, i32(win32.GetCurrentProcessId())) {
		win32.UnmapViewOfFile(view)
		win32.CloseHandle(hmap)
		delete(ring.mapping_name)
		return {}, false
	}
	return ring, true
}

shm_ring_destroy :: proc(r: ^Shm_Frame_Ring) {
	if r == nil do return
	if r.base != nil {
		if !r.is_producer && r.valid {
			hdr := (^Shm_Ring_Header)(r.base)
			sync.atomic_sub_explicit(&hdr.consumer_attached, 1, .Release)
		}
		win32.UnmapViewOfFile(r.base)
	}
	if r.os_handle != nil {
		win32.CloseHandle(win32.HANDLE(r.os_handle))
	}
	if len(r.mapping_name) > 0 {
		delete(r.mapping_name)
	}
	r^ = {}
	r.os_fd = -1
}

// Control-lane stubs on Windows (peers fall back cleanly to wire / named mapping).
shm_ctrl_listen :: proc(sock_path: string) -> (listen_fd: i32, ok: bool) {
	_ = sock_path
	return -1, false
}

shm_ctrl_accept_peer :: proc(listen_fd: i32, ring: ^Shm_Frame_Ring) -> (peer_fd: i32, ok: bool) {
	_ = listen_fd; _ = ring
	return -1, false
}

shm_ctrl_connect_peer :: proc(sock_path: string, timeout_ms := 1000) -> (sock_fd: i32, ring: Shm_Frame_Ring, ok: bool) {
	_ = sock_path; _ = timeout_ms
	return -1, {}, false
}

shm_ctrl_try_send_desc :: proc(sock_fd: i32, desc: ^Shm_Frame_Desc) -> (sent: bool, broken: bool) {
	_ = sock_fd; _ = desc
	return false, true
}

shm_ctrl_recv_desc :: proc(sock_fd: i32, timeout_ms := 1000) -> (desc: Shm_Frame_Desc, ok: bool) {
	_ = sock_fd; _ = timeout_ms
	return {}, false
}

shm_ctrl_close_fd :: proc(fd: i32) {
	_ = fd
}
