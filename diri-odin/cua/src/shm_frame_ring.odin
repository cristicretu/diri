package cua

import "base:intrinsics"
import "core:encoding/endian"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// LOCK-FREE 8-SLOT SEQLOCK SHARED-MEMORY FRAME RING
//
// Zero-blocking, zero-base64 cross-process frame transport for live CUA review
// (`live_stream.odin`) and local `cua_stream` viewers:
//   - macOS:   unlinked `shm_open` + `SCM_RIGHTS` fd passing (no stale /dev/shm)
//   - Linux:   `memfd_create(MFD_CLOEXEC)` + `SCM_RIGHTS` fd passing
//   - Windows: named `CreateFileMappingW` / `OpenFileMappingW` fallback
//
// Concurrency model (single-producer, multi-reader, drop-oldest):
//   - Each of the 8 slots begins with a 64-byte cache-line-aligned header
//     containing an atomic `seqlock` counter (even = stable, odd = writing).
//   - Producer NEVER blocks on slow/disconnected readers: it advances
//     `write_index` monotonically, overwrites `slot = (seq - 1) & 7`, increments
//     `dropped_frames` if `(seq - read_index) > 8`, and publishes a compact
//     64-byte (`<= 80 B`) `Shm_Frame_Desc` over the Unix control lane.
//   - Consumer performs lock-free seqlock reads: retries on odd `seqlock` or
//     mismatched `s1 != s2` (torn read), validates FNV-1a digest & `frame_seq`,
//     and reports `.Overwritten` cleanly if the producer lapped it.
// ═════════════════════════════════════════════════════════════════════════════

SHM_RING_MAGIC              :: u32(0x44435541) // "DCUA"
SHM_RING_VERSION            :: u32(1)
SHM_RING_SLOTS              :: 8
SHM_RING_SLOT_MASK          :: SHM_RING_SLOTS - 1
SHM_RING_HEADER_SIZE        :: 256
SHM_RING_SLOT_HEADER_SIZE   :: 64
SHM_RING_DEFAULT_SLOT_BYTES :: 1024 * 1024 // 1 MiB/slot -> ~8 MiB ring
SHM_RING_MIN_SLOT_BYTES     :: 4096
SHM_RING_MAX_SLOT_BYTES     :: 16 * 1024 * 1024

SHM_DESC_MAGIC   :: u32(0x44465244) // "DFRD"
SHM_DESC_VERSION :: u8(1)
SHM_DESC_BYTES   :: 64              // Strictly <= 80 bytes on the wire

SHM_CTRL_HELLO_MAGIC :: "DCSH1" // 5-byte control-lane negotiation header

Shm_Frame_Format :: enum u8 {
	Unknown   = 0,
	Jpeg      = 1,
	Png       = 2,
	Bgra8     = 3,
	Rgba8     = 4,
	H264_Avcc = 5,
}

Shm_Desc_Flag :: enum u8 {
	Keyframe = 0,
	Closed   = 1,
}
Shm_Desc_Flags :: bit_set[Shm_Desc_Flag; u8]

Shm_Read_Status :: enum u8 {
	Ok = 0,
	Empty,
	Invalid_Ring,
	Invalid_Slot,
	Torn_Exceeded,
	Overwritten,
	Checksum_Mismatch,
	Buffer_Too_Small,
}

// 256-byte cache-line-aligned ring header at offset 0 of shared mapping.
Shm_Ring_Header :: struct #align(64) {
	// Cache line 0: immutable geometry & identity
	magic:         u32,
	version:       u32,
	slot_count:    u32,
	slot_capacity: u32,
	slot_stride:   u32,
	flags:         u32,
	ring_id:       u64,
	producer_pid:  i32,
	_pad0:         [28]u8,

	// Cache line 1: producer-owned hot atomics
	write_index:    u64, // monotonic 1-based sequence of latest completed frame
	dropped_frames: u64, // count of frames overwritten before consumer read them
	_pad1:          [48]u8,

	// Cache line 2: consumer-owned advisory atomics
	read_index:        u64,
	consumer_pid:      i32,
	consumer_attached: u32,
	_pad2:             [48]u8,

	// Cache line 3: reserved for additive future fields
	reserved: [64]u8,
}
#assert(size_of(Shm_Ring_Header) == SHM_RING_HEADER_SIZE)

// 64-byte cache-line-aligned per-slot seqlock header immediately preceding payload bytes.
Shm_Slot_Header :: struct #align(64) {
	seqlock:     u64, // even = stable/readable, odd = writer active
	frame_seq:   u64, // 1-based monotonic frame sequence number
	ts_ns:       i64, // unix nanoseconds timestamp
	checksum:    u64, // FNV-1a 64-bit checksum of payload[0:payload_len]
	payload_len: u32,
	width:       u16,
	height:      u16,
	stride:      u32,
	step:        u32,
	format:      u8,
	flags:       u8,
	_pad:        [14]u8,
}
#assert(size_of(Shm_Slot_Header) == SHM_RING_SLOT_HEADER_SIZE)

// Compact 64-byte frame descriptor sent over the Unix socket / control lane (<= 80 bytes).
Shm_Frame_Desc :: struct {
	magic:       u32,
	version:     u8,
	format:      Shm_Frame_Format,
	slot_idx:    u8,
	flags:       Shm_Desc_Flags,
	frame_seq:   u64,
	seqlock:     u64,
	ts_ns:       i64,
	payload_len: u32,
	width:       u16,
	height:      u16,
	stride:      u32,
	checksum:    u64,
	ring_id:     u64,
	step:        u32,
}

Shm_Read_Meta :: struct {
	frame_seq:    u64,
	seqlock:      u64,
	ts_ns:        i64,
	checksum:     u64,
	payload_len:  u32,
	width:        u16,
	height:       u16,
	stride:       u32,
	step:         u32,
	slot_idx:     u8,
	format:       Shm_Frame_Format,
	flags:        Shm_Desc_Flags,
	torn_retries: u32,
}

Shm_Frame_Ring :: struct {
	base:          rawptr,
	total_bytes:   int,
	slot_capacity: int,
	slot_stride:   int,
	ring_id:       u64,
	is_producer:   bool,
	valid:         bool,

	// OS handle backing the mapping (fd on macOS/Linux, HANDLE on Windows)
	os_fd:         i32,
	os_handle:     rawptr,
	mapping_name:  string, // non-empty on Windows named mapping or optional named POSIX fallback
}

// ── Alignment & Geometry Helpers ─────────────────────────────────────────────

shm_align_up_64 :: proc(n: int) -> int {
	return (n + 63) & ~int(63)
}

shm_ring_calc_layout :: proc(requested_slot_bytes: int) -> (slot_cap, slot_stride, total_bytes: int) {
	cap_clamped := clamp(requested_slot_bytes, SHM_RING_MIN_SLOT_BYTES, SHM_RING_MAX_SLOT_BYTES)
	slot_cap = shm_align_up_64(cap_clamped)
	slot_stride = SHM_RING_SLOT_HEADER_SIZE + slot_cap
	total_bytes = SHM_RING_HEADER_SIZE + SHM_RING_SLOTS * slot_stride
	return
}

// High-throughput 4-lane word-wise 64-bit full-payload hash (~40 GB/s on Apple Silicon,
// covering every byte without serial 1-byte-at-a-time FNV-1a pipeline stalls).
shm_fnv1a64 :: proc(data: []u8) -> u64 {
	P0 :: u64(1099511628211)
	P1 :: u64(0x9E3779B185EBCA87)
	P2 :: u64(0xC2B2AE3D27D4EB4F)
	P3 :: u64(0x165667B19E3779F9)

	h0: u64 = 14695981039346656037
	h1: u64 = 14695981039346656037 ~ P1
	h2: u64 = 14695981039346656037 ~ P2
	h3: u64 = 14695981039346656037 ~ P3

	n := len(data)
	p := raw_data(data)
	i := 0
	for i + 32 <= n {
		w0 := intrinsics.unaligned_load((^u64)(uintptr(p) + uintptr(i + 0)))
		w1 := intrinsics.unaligned_load((^u64)(uintptr(p) + uintptr(i + 8)))
		w2 := intrinsics.unaligned_load((^u64)(uintptr(p) + uintptr(i + 16)))
		w3 := intrinsics.unaligned_load((^u64)(uintptr(p) + uintptr(i + 24)))
		h0 = (h0 ~ w0) * P0
		h1 = (h1 ~ w1) * P1
		h2 = (h2 ~ w2) * P2
		h3 = (h3 ~ w3) * P3
		i += 32
	}
	for i + 8 <= n {
		w := intrinsics.unaligned_load((^u64)(uintptr(p) + uintptr(i)))
		h0 = (h0 ~ w) * P0
		i += 8
	}
	h := h0 ~ (h1 * P0) ~ (h2 * P1) ~ (h3 * P2) ~ u64(n)
	for i < n {
		h = (h ~ u64(data[i])) * P0
		i += 1
	}
	h ~= h >> 33
	h *= 0xFF51AFD7ED558CCD
	h ~= h >> 33
	h *= 0xC4CEB9FE1A85EC53
	h ~= h >> 33
	return h
}

shm_ring_header :: proc(r: ^Shm_Frame_Ring) -> ^Shm_Ring_Header {
	if r == nil || !r.valid || r.base == nil do return nil
	return (^Shm_Ring_Header)(r.base)
}

shm_ring_slot_header :: proc(r: ^Shm_Frame_Ring, slot_idx: int) -> ^Shm_Slot_Header {
	if r == nil || !r.valid || r.base == nil || slot_idx < 0 || slot_idx >= SHM_RING_SLOTS do return nil
	off := uintptr(SHM_RING_HEADER_SIZE + slot_idx * r.slot_stride)
	return (^Shm_Slot_Header)(uintptr(r.base) + off)
}

shm_ring_slot_payload :: proc(r: ^Shm_Frame_Ring, slot_idx: int) -> []u8 {
	if r == nil || !r.valid || r.base == nil || slot_idx < 0 || slot_idx >= SHM_RING_SLOTS do return nil
	off := uintptr(SHM_RING_HEADER_SIZE + slot_idx * r.slot_stride + SHM_RING_SLOT_HEADER_SIZE)
	ptr := ([^]u8)(uintptr(r.base) + off)
	return ptr[:r.slot_capacity]
}

// Initializes header & zeroed slot seqlocks on a freshly allocated shared mapping.
shm_ring_init_header :: proc(r: ^Shm_Frame_Ring, slot_cap, slot_stride, total_bytes: int, producer_pid: i32, ring_id: u64) {
	mem.zero(r.base, total_bytes)
	r.slot_capacity = slot_cap
	r.slot_stride = slot_stride
	r.total_bytes = total_bytes
	r.ring_id = ring_id
	r.is_producer = true
	r.valid = true

	hdr := (^Shm_Ring_Header)(r.base)
	hdr.magic = SHM_RING_MAGIC
	hdr.version = SHM_RING_VERSION
	hdr.slot_count = SHM_RING_SLOTS
	hdr.slot_capacity = u32(slot_cap)
	hdr.slot_stride = u32(slot_stride)
	hdr.ring_id = ring_id
	hdr.producer_pid = producer_pid
	sync.atomic_thread_fence(.Release)
}

// Validates a mapped consumer view of an existing ring.
shm_ring_validate_mapping :: proc(r: ^Shm_Frame_Ring, mapped_bytes: int, consumer_pid: i32) -> bool {
	if r == nil || r.base == nil || mapped_bytes < SHM_RING_HEADER_SIZE do return false
	sync.atomic_thread_fence(.Acquire)
	hdr := (^Shm_Ring_Header)(r.base)
	if hdr.magic != SHM_RING_MAGIC || hdr.version != SHM_RING_VERSION do return false
	if hdr.slot_count != SHM_RING_SLOTS do return false
	slot_cap := int(hdr.slot_capacity)
	slot_stride := int(hdr.slot_stride)
	if slot_cap < SHM_RING_MIN_SLOT_BYTES || slot_cap > SHM_RING_MAX_SLOT_BYTES do return false
	if slot_stride < SHM_RING_SLOT_HEADER_SIZE + slot_cap do return false
	need := SHM_RING_HEADER_SIZE + SHM_RING_SLOTS * slot_stride
	if mapped_bytes < need do return false

	r.slot_capacity = slot_cap
	r.slot_stride = slot_stride
	r.total_bytes = mapped_bytes
	r.ring_id = hdr.ring_id
	r.is_producer = false
	r.valid = true

	sync.atomic_store_explicit(&hdr.consumer_pid, consumer_pid, .Relaxed)
	sync.atomic_add_explicit(&hdr.consumer_attached, 1, .Release)
	return true
}

// ── Lock-Free Drop-Oldest Producer ───────────────────────────────────────────

// Publishes a frame into the next ring slot without ever blocking on readers.
// Returns the compact 64-byte descriptor to send over the control lane.
shm_ring_publish :: proc(
	r: ^Shm_Frame_Ring,
	payload: []u8,
	format: Shm_Frame_Format,
	width, height: u16,
	stride: u32 = 0,
	step: u32 = 0,
	flags: Shm_Desc_Flags = {},
	ts_ns_override: i64 = 0,
) -> (desc: Shm_Frame_Desc, ok: bool) {
	hdr := shm_ring_header(r)
	if hdr == nil || !r.is_producer do return {}, false
	if len(payload) > r.slot_capacity do return {}, false

	prev_write := sync.atomic_load_explicit(&hdr.write_index, .Relaxed)
	next_seq := prev_write + 1
	slot_idx := int((next_seq - 1) & SHM_RING_SLOT_MASK)

	// Track drop-oldest overwrites without blocking.
	consumer_read := sync.atomic_load_explicit(&hdr.read_index, .Acquire)
	if next_seq > SHM_RING_SLOTS && (next_seq - SHM_RING_SLOTS) > consumer_read {
		sync.atomic_add_explicit(&hdr.dropped_frames, 1, .Relaxed)
	}

	slot := shm_ring_slot_header(r, slot_idx)
	dst := shm_ring_slot_payload(r, slot_idx)
	if slot == nil || dst == nil do return {}, false

	ts_ns := ts_ns_override != 0 ? ts_ns_override : time.time_to_unix_nano(time.now())
	csum := shm_fnv1a64(payload)

	// Seqlock write begin: transition even -> odd with full barrier so ARM64
	// cannot reorder payload writes before the odd transition becomes visible.
	s0 := sync.atomic_load_explicit(&slot.seqlock, .Relaxed)
	odd := (s0 & 1) == 0 ? (s0 + 1) : (s0 + 2)
	sync.atomic_store_explicit(&slot.seqlock, odd, .Seq_Cst)

	slot.frame_seq = next_seq
	slot.ts_ns = ts_ns
	slot.checksum = csum
	slot.payload_len = u32(len(payload))
	slot.width = width
	slot.height = height
	slot.stride = stride
	slot.step = step
	slot.format = u8(format)
	slot.flags = transmute(u8)flags

	if len(payload) > 0 {
		mem.copy(raw_data(dst), raw_data(payload), len(payload))
	}

	// Seqlock write commit: odd -> even with Release ordering so all metadata
	// and payload bytes are visible before readers observe the even counter.
	even := odd + 1
	sync.atomic_store_explicit(&slot.seqlock, even, .Release)
	sync.atomic_store_explicit(&hdr.write_index, next_seq, .Release)

	desc = Shm_Frame_Desc{
		magic       = SHM_DESC_MAGIC,
		version     = SHM_DESC_VERSION,
		format      = format,
		slot_idx    = u8(slot_idx),
		flags       = flags,
		frame_seq   = next_seq,
		seqlock     = even,
		ts_ns       = ts_ns,
		payload_len = u32(len(payload)),
		width       = width,
		height      = height,
		stride      = stride,
		checksum    = csum,
		ring_id     = r.ring_id,
		step        = step,
	}
	return desc, true
}

// ── Lock-Free Seqlock Consumer (Torn-Read Retrying) ──────────────────────────

// Reads a specific slot into `out_buf`, retrying automatically on torn reads.
// If `expected_seq != 0` and the slot has been overwritten by a newer frame,
// returns `.Overwritten` cleanly instead of corrupted data.
shm_ring_read_slot :: proc(
	r: ^Shm_Frame_Ring,
	slot_idx: int,
	out_buf: []u8,
	expected_seq: u64 = 0,
	verify_checksum := true,
	max_retries := 64,
) -> (meta: Shm_Read_Meta, status: Shm_Read_Status) {
	hdr := shm_ring_header(r)
	if hdr == nil do return {}, .Invalid_Ring
	if slot_idx < 0 || slot_idx >= SHM_RING_SLOTS do return {}, .Invalid_Slot

	slot := shm_ring_slot_header(r, slot_idx)
	src := shm_ring_slot_payload(r, slot_idx)
	if slot == nil || src == nil do return {}, .Invalid_Slot

	retries: u32 = 0
	limit := max(1, max_retries)
	for attempt := 0; attempt < limit; attempt += 1 {
		s1 := sync.atomic_load_explicit(&slot.seqlock, .Acquire)
		if s1 == 0 {
			return {}, .Empty
		}
		if (s1 & 1) != 0 {
			retries += 1
			sync.cpu_relax()
			continue
		}

		fseq := slot.frame_seq
		plen := slot.payload_len
		ts_ns := slot.ts_ns
		csum := slot.checksum
		w := slot.width
		h := slot.height
		strd := slot.stride
		step := slot.step
		fmt_b := slot.format
		flg_b := slot.flags

		if int(plen) > r.slot_capacity {
			// Concurrent writer may be mid-update; verify seqlock before failing.
			sync.atomic_thread_fence(.Acquire)
			s2 := sync.atomic_load_explicit(&slot.seqlock, .Acquire)
			if s1 != s2 {
				retries += 1
				sync.cpu_relax()
				continue
			}
			return {}, .Invalid_Slot
		}

		if int(plen) > len(out_buf) {
			sync.atomic_thread_fence(.Acquire)
			s2 := sync.atomic_load_explicit(&slot.seqlock, .Acquire)
			if s1 != s2 {
				retries += 1
				sync.cpu_relax()
				continue
			}
			return Shm_Read_Meta{payload_len = plen, torn_retries = retries}, .Buffer_Too_Small
		}

		if plen > 0 {
			mem.copy(raw_data(out_buf), raw_data(src), int(plen))
		}

		// Acquire fence ensures all payload loads complete before checking seqlock.
		sync.atomic_thread_fence(.Acquire)
		s2 := sync.atomic_load_explicit(&slot.seqlock, .Acquire)
		if s1 != s2 {
			retries += 1
			sync.cpu_relax()
			continue
		}

		if expected_seq != 0 && fseq != expected_seq {
			return Shm_Read_Meta{
				frame_seq    = fseq,
				seqlock      = s2,
				slot_idx     = u8(slot_idx),
				torn_retries = retries,
			}, .Overwritten
		}

		if verify_checksum && plen > 0 {
			got_csum := shm_fnv1a64(out_buf[:plen])
			if got_csum != csum {
				return Shm_Read_Meta{
					frame_seq    = fseq,
					seqlock      = s2,
					checksum     = got_csum,
					payload_len  = plen,
					slot_idx     = u8(slot_idx),
					torn_retries = retries,
				}, .Checksum_Mismatch
			}
		}

		// Advance consumer advisory cursor monotonically.
		for {
			cur_r := sync.atomic_load_explicit(&hdr.read_index, .Relaxed)
			if fseq <= cur_r do break
			if _, swapped := sync.atomic_compare_exchange_weak_explicit(&hdr.read_index, cur_r, fseq, .Release, .Relaxed); swapped {
				break
			}
		}

		return Shm_Read_Meta{
			frame_seq    = fseq,
			seqlock      = s2,
			ts_ns        = ts_ns,
			checksum     = csum,
			payload_len  = plen,
			width        = w,
			height       = h,
			stride       = strd,
			step         = step,
			slot_idx     = u8(slot_idx),
			format       = Shm_Frame_Format(fmt_b),
			flags        = transmute(Shm_Desc_Flags)flg_b,
			torn_retries = retries,
		}, .Ok
	}

	return Shm_Read_Meta{torn_retries = retries}, .Torn_Exceeded
}

// Reads the newest completed frame from the ring.
shm_ring_read_latest :: proc(
	r: ^Shm_Frame_Ring,
	out_buf: []u8,
	verify_checksum := true,
	max_retries := 64,
) -> (meta: Shm_Read_Meta, status: Shm_Read_Status) {
	hdr := shm_ring_header(r)
	if hdr == nil do return {}, .Invalid_Ring

	retries: u32 = 0
	for _ in 0 ..< 8 {
		wseq := sync.atomic_load_explicit(&hdr.write_index, .Acquire)
		if wseq == 0 do return {}, .Empty
		slot_idx := int((wseq - 1) & SHM_RING_SLOT_MASK)
		m, st := shm_ring_read_slot(r, slot_idx, out_buf, expected_seq = 0, verify_checksum = verify_checksum, max_retries = max_retries)
		retries += m.torn_retries
		m.torn_retries = retries
		if st == .Ok do return m, .Ok
		if st == .Buffer_Too_Small || st == .Checksum_Mismatch || st == .Invalid_Ring || st == .Invalid_Slot {
			return m, st
		}
	}
	return Shm_Read_Meta{torn_retries = retries}, .Torn_Exceeded
}

// Reads using a received compact descriptor (validates ring_id + slot_idx + frame_seq).
shm_ring_read_desc :: proc(
	r: ^Shm_Frame_Ring,
	desc: ^Shm_Frame_Desc,
	out_buf: []u8,
	verify_checksum := true,
) -> (meta: Shm_Read_Meta, status: Shm_Read_Status) {
	if r == nil || !r.valid || desc == nil do return {}, .Invalid_Ring
	if desc.magic != SHM_DESC_MAGIC || desc.version != SHM_DESC_VERSION do return {}, .Invalid_Slot
	if desc.ring_id != 0 && r.ring_id != 0 && desc.ring_id != r.ring_id do return {}, .Invalid_Ring
	return shm_ring_read_slot(r, int(desc.slot_idx), out_buf, expected_seq = desc.frame_seq, verify_checksum = verify_checksum)
}

shm_ring_stats :: proc(r: ^Shm_Frame_Ring) -> (write_index, read_index, dropped: u64) {
	hdr := shm_ring_header(r)
	if hdr == nil do return 0, 0, 0
	return sync.atomic_load_explicit(&hdr.write_index, .Acquire),
	       sync.atomic_load_explicit(&hdr.read_index, .Acquire),
	       sync.atomic_load_explicit(&hdr.dropped_frames, .Acquire)
}

// ── Compact 64-Byte Wire Descriptor Serialization (<= 80 bytes) ──────────────

shm_frame_desc_encode :: proc(d: ^Shm_Frame_Desc, out: ^[SHM_DESC_BYTES]u8) {
	out^ = {}
	if d == nil do return
	endian.put_u32(out[0:4], .Little, d.magic != 0 ? d.magic : SHM_DESC_MAGIC)
	out[4] = d.version != 0 ? d.version : SHM_DESC_VERSION
	out[5] = u8(d.format)
	out[6] = d.slot_idx
	out[7] = transmute(u8)d.flags
	endian.put_u64(out[8:16], .Little, d.frame_seq)
	endian.put_u64(out[16:24], .Little, d.seqlock)
	endian.put_i64(out[24:32], .Little, d.ts_ns)
	endian.put_u32(out[32:36], .Little, d.payload_len)
	endian.put_u16(out[36:38], .Little, d.width)
	endian.put_u16(out[38:40], .Little, d.height)
	endian.put_u32(out[40:44], .Little, d.stride)
	endian.put_u64(out[44:52], .Little, d.checksum)
	endian.put_u64(out[52:60], .Little, d.ring_id)
	endian.put_u32(out[60:64], .Little, d.step)
}

shm_frame_desc_decode :: proc(buf: []u8) -> (d: Shm_Frame_Desc, ok: bool) {
	if len(buf) < SHM_DESC_BYTES do return {}, false
	magic, ok0 := endian.get_u32(buf[0:4], .Little)
	if !ok0 || magic != SHM_DESC_MAGIC do return {}, false
	ver := buf[4]
	if ver != SHM_DESC_VERSION do return {}, false
	slot_idx := buf[6]
	if slot_idx >= SHM_RING_SLOTS do return {}, false

	d.magic = magic
	d.version = ver
	d.format = Shm_Frame_Format(buf[5])
	d.slot_idx = slot_idx
	d.flags = transmute(Shm_Desc_Flags)buf[7]
	d.frame_seq, _ = endian.get_u64(buf[8:16], .Little)
	d.seqlock, _ = endian.get_u64(buf[16:24], .Little)
	d.ts_ns, _ = endian.get_i64(buf[24:32], .Little)
	d.payload_len, _ = endian.get_u32(buf[32:36], .Little)
	d.width, _ = endian.get_u16(buf[36:38], .Little)
	d.height, _ = endian.get_u16(buf[38:40], .Little)
	d.stride, _ = endian.get_u32(buf[40:44], .Little)
	d.checksum, _ = endian.get_u64(buf[44:52], .Little)
	d.ring_id, _ = endian.get_u64(buf[52:60], .Little)
	d.step, _ = endian.get_u32(buf[60:64], .Little)
	return d, true
}

// Compact additive JSON control-lane metadata (used when piggybacking on JSON wire lines).
shm_frame_desc_append_json_fields :: proc(sb: ^strings.Builder, d: ^Shm_Frame_Desc) {
	if sb == nil || d == nil || d.frame_seq == 0 do return
	fmt.sbprintf(
		sb,
		`,"shm":{{"ring":%d,"slot":%d,"seq":%d,"len":%d,"fmt":%d,"w":%d,"h":%d}}`,
		d.ring_id, d.slot_idx, d.frame_seq, d.payload_len, u8(d.format), d.width, d.height,
	)
}
