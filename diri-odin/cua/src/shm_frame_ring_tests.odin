package cua

import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(test)
test_shm_ring_desc_compact_wire_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Strictly <= 80 bytes on the wire.
	testing.expect(t, SHM_DESC_BYTES <= 80, "frame descriptor must be <= 80 bytes")
	testing.expect_value(t, SHM_DESC_BYTES, 64)

	orig := Shm_Frame_Desc{
		magic       = SHM_DESC_MAGIC,
		version     = SHM_DESC_VERSION,
		format      = .Jpeg,
		slot_idx    = 5,
		flags       = {.Keyframe},
		frame_seq   = 123456789,
		seqlock     = 42,
		ts_ns       = 1734567890123456789,
		payload_len = 98765,
		width       = 1440,
		height      = 900,
		stride      = 5760,
		checksum    = 0xDEADBEEFCAFEBABE,
		ring_id     = 0x1122334455667788,
		step        = 17,
	}

	wire: [SHM_DESC_BYTES]u8
	shm_frame_desc_encode(&orig, &wire)
	got, ok := shm_frame_desc_decode(wire[:])
	testing.expect(t, ok, "encoded descriptor must decode cleanly")
	testing.expect_value(t, got.magic, orig.magic)
	testing.expect_value(t, got.version, orig.version)
	testing.expect_value(t, got.format, orig.format)
	testing.expect_value(t, got.slot_idx, orig.slot_idx)
	testing.expect_value(t, got.flags, orig.flags)
	testing.expect_value(t, got.frame_seq, orig.frame_seq)
	testing.expect_value(t, got.seqlock, orig.seqlock)
	testing.expect_value(t, got.ts_ns, orig.ts_ns)
	testing.expect_value(t, got.payload_len, orig.payload_len)
	testing.expect_value(t, got.width, orig.width)
	testing.expect_value(t, got.height, orig.height)
	testing.expect_value(t, got.stride, orig.stride)
	testing.expect_value(t, got.checksum, orig.checksum)
	testing.expect_value(t, got.ring_id, orig.ring_id)
	testing.expect_value(t, got.step, orig.step)

	// Reject malformed magic and out-of-range slot_idx.
	bad_magic := wire
	bad_magic[0] ~= 0xFF
	_, ok_bm := shm_frame_desc_decode(bad_magic[:])
	testing.expect(t, !ok_bm, "bad magic must be rejected")

	bad_slot := wire
	bad_slot[6] = SHM_RING_SLOTS
	_, ok_bs := shm_frame_desc_decode(bad_slot[:])
	testing.expect(t, !ok_bs, "slot_idx >= 8 must be rejected")

	// Additive JSON wire line remains 100% backwards-compatible.
	line := cua_live_wire_line("thr-shm", "tab:1", "", "http://127.0.0.1:3000", "Demo", "Clicked Save", "", 17, 1700000000000, false, context.temp_allocator, &orig)
	v, err := json.parse(transmute([]u8)strings.trim_space(line), allocator = context.temp_allocator)
	testing.expect(t, err == .None, "wire JSON with additive shm metadata must parse")
	obj := v.(json.Object)
	testing.expect_value(t, jstr(obj, "op"), "cua_live")
	shm_obj, has_shm := obj["shm"].(json.Object)
	testing.expect(t, has_shm, "shm object must be present when descriptor passed")
	testing.expect_value(t, jint(shm_obj, "slot"), 5)
	testing.expect_value(t, jint(shm_obj, "seq"), 123456789)
}

@(test)
test_shm_ring_drop_oldest_wrap_and_zero_leaks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	ring, ok := shm_ring_create(16 * 1024)
	testing.expect(t, ok, "shm_ring_create must succeed")
	defer shm_ring_destroy(&ring)

	// Empty ring returns .Empty cleanly.
	read_buf := make([]u8, 16 * 1024)
	defer delete(read_buf)
	_, st_empty := shm_ring_read_latest(&ring, read_buf)
	testing.expect_value(t, st_empty, Shm_Read_Status.Empty)

	// Publish 25 frames without reading -> wraps 8-slot ring 3+ times, drop-oldest non-blocking.
	first_desc: Shm_Frame_Desc
	last_desc: Shm_Frame_Desc
	payload := make([]u8, 1024)
	defer delete(payload)

	for i := 1; i <= 25; i += 1 {
		for j := 0; j < len(payload); j += 1 {
			payload[j] = u8((i * 31 + j) & 0xFF)
		}
		d, pok := shm_ring_publish(&ring, payload, .Jpeg, 1280, 720, 0, u32(i))
		testing.expect(t, pok, "publish must never block or fail")
		if i == 1 do first_desc = d
		if i == 25 do last_desc = d
	}

	w_idx, r_idx, dropped := shm_ring_stats(&ring)
	testing.expect_value(t, w_idx, u64(25))
	testing.expect_value(t, r_idx, u64(0))
	testing.expect_value(t, dropped, u64(25 - SHM_RING_SLOTS))

	// Frame 1 was overwritten by drop-oldest wrap: reading its descriptor must report .Overwritten.
	_, st_old := shm_ring_read_desc(&ring, &first_desc, read_buf)
	testing.expect_value(t, st_old, Shm_Read_Status.Overwritten)

	// Frames 18..25 must all be intact across the 8 slots with verified FNV-1a checksums.
	for seq := u64(18); seq <= 25; seq += 1 {
		slot_idx := int((seq - 1) & SHM_RING_SLOT_MASK)
		meta, st := shm_ring_read_slot(&ring, slot_idx, read_buf, expected_seq = seq, verify_checksum = true)
		testing.expect_value(t, st, Shm_Read_Status.Ok)
		testing.expect_value(t, meta.frame_seq, seq)
		testing.expect_value(t, meta.payload_len, u32(len(payload)))
		testing.expect_value(t, read_buf[0], u8((int(seq) * 31) & 0xFF))
		testing.expect_value(t, read_buf[len(payload) - 1], u8((int(seq) * 31 + len(payload) - 1) & 0xFF))
	}

	// Reading latest returns frame 25 cleanly.
	meta_last, st_last := shm_ring_read_desc(&ring, &last_desc, read_buf)
	testing.expect_value(t, st_last, Shm_Read_Status.Ok)
	testing.expect_value(t, meta_last.frame_seq, u64(25))
}

@(test)
test_shm_ring_torn_read_retry_recovery :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	ring, ok := shm_ring_create(8 * 1024)
	testing.expect(t, ok)
	defer shm_ring_destroy(&ring)

	initial := [16]u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	_, pok := shm_ring_publish(&ring, initial[:], .Jpeg, 64, 64)
	testing.expect(t, pok)

	slot := shm_ring_slot_header(&ring, 0)
	testing.expect(t, slot != nil)

	// Force slot 0 into mid-write (odd seqlock) and verify bounded retry returns .Torn_Exceeded.
	orig_seq := sync.atomic_load_explicit(&slot.seqlock, .Acquire)
	sync.atomic_store_explicit(&slot.seqlock, orig_seq + 1, .Seq_Cst)

	read_buf := make([]u8, 8 * 1024)
	defer delete(read_buf)
	meta_stuck, st_stuck := shm_ring_read_slot(&ring, 0, read_buf, max_retries = 8)
	testing.expect_value(t, st_stuck, Shm_Read_Status.Torn_Exceeded)
	testing.expect(t, meta_stuck.torn_retries >= 8, "reader must retry on odd seqlock")

	// Now spawn a writer thread that releases the odd seqlock after 15 ms with fresh data;
	// reader must spin/retry and recover cleanly with .Ok and the fresh payload.
	Torn_Ctx :: struct {
		ring: ^Shm_Frame_Ring,
		done: bool,
	}
	tctx := Torn_Ctx{ring = &ring}
	writer := thread.create_and_start_with_poly_data(&tctx, proc(c: ^Torn_Ctx) {
		time.sleep(15 * time.Millisecond)
		updated := [16]u8{99, 98, 97, 96, 95, 94, 93, 92, 91, 90, 89, 88, 87, 86, 85, 84}
		slot_hdr := shm_ring_slot_header(c.ring, 0)
		dst := shm_ring_slot_payload(c.ring, 0)
		copy(dst[:len(updated)], updated[:])
		slot_hdr.payload_len = u32(len(updated))
		slot_hdr.checksum = shm_fnv1a64(updated[:])
		slot_hdr.frame_seq = 2
		cur := sync.atomic_load_explicit(&slot_hdr.seqlock, .Relaxed)
		sync.atomic_store_explicit(&slot_hdr.seqlock, cur + 1, .Release) // odd -> even
		sync.atomic_store(&c.done, true)
	})
	defer {
		thread.join(writer)
		thread.destroy(writer)
	}

	meta_rec, st_rec := shm_ring_read_slot(&ring, 0, read_buf, max_retries = 10_000_000)
	testing.expect_value(t, st_rec, Shm_Read_Status.Ok)
	testing.expect(t, meta_rec.torn_retries > 0, "reader should have retried while writer held odd seqlock")
	testing.expect_value(t, meta_rec.frame_seq, u64(2))
	testing.expect_value(t, read_buf[0], u8(99))
	testing.expect_value(t, read_buf[15], u8(84))
}

@(test)
test_shm_ring_concurrent_producer_consumer_stress :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	ring, ok := shm_ring_create(64 * 1024)
	testing.expect(t, ok)
	defer shm_ring_destroy(&ring)

	TOTAL_FRAMES :: 1500
	Stress_State :: struct {
		ring:            ^Shm_Frame_Ring,
		stop_readers:    bool,
		reads_ok:        u64,
		torn_retries:    u64,
		checksum_errors: u64,
		pattern_errors:  u64,
	}
	st := Stress_State{ring = &ring}

	reader_proc :: proc(s: ^Stress_State) {
		buf := make([]u8, 64 * 1024)
		defer delete(buf)
		last_seq: u64 = 0
		for !sync.atomic_load(&s.stop_readers) {
			meta, status := shm_ring_read_latest(s.ring, buf, verify_checksum = true, max_retries = 128)
			if meta.torn_retries > 0 {
				sync.atomic_add(&s.torn_retries, u64(meta.torn_retries))
			}
			#partial switch status {
			case .Ok:
				if meta.frame_seq >= last_seq {
					last_seq = meta.frame_seq
				}
				// Verify deterministic frame pattern across first, middle, and last bytes.
				if meta.payload_len >= 8 {
					tag := u8(meta.frame_seq & 0xFF)
					mid := int(meta.payload_len / 2)
					end := int(meta.payload_len - 1)
					if buf[0] != tag || buf[mid] != (tag ~ 0x5A) || buf[end] != (tag ~ 0xA5) {
						sync.atomic_add(&s.pattern_errors, 1)
					}
				}
				sync.atomic_add(&s.reads_ok, 1)
			case .Checksum_Mismatch:
				sync.atomic_add(&s.checksum_errors, 1)
			}
		}
	}

	r1 := thread.create_and_start_with_poly_data(&st, reader_proc)
	r2 := thread.create_and_start_with_poly_data(&st, reader_proc)

	frame := make([]u8, 32 * 1024)
	defer delete(frame)

	for i := 1; i <= TOTAL_FRAMES; i += 1 {
		sz := 2048 + ((i * 7919) % (28 * 1024))
		tag := u8(i & 0xFF)
		frame[0] = tag
		frame[sz / 2] = tag ~ 0x5A
		frame[sz - 1] = tag ~ 0xA5
		_, pok := shm_ring_publish(&ring, frame[:sz], .Jpeg, 1280, 720, 0, u32(i))
		testing.expect(t, pok, "producer publish must succeed under contention")
		if i % 50 == 0 do time.sleep(100 * time.Microsecond)
	}

	time.sleep(5 * time.Millisecond)
	sync.atomic_store(&st.stop_readers, true)
	thread.join(r1); thread.destroy(r1)
	thread.join(r2); thread.destroy(r2)

	testing.expect_value(t, sync.atomic_load(&st.checksum_errors), u64(0))
	testing.expect_value(t, sync.atomic_load(&st.pattern_errors), u64(0))
	testing.expect(t, sync.atomic_load(&st.reads_ok) > 0, "concurrent consumers must complete valid tear-free reads")
	w_idx, _, _ := shm_ring_stats(&ring)
	testing.expect_value(t, w_idx, u64(TOTAL_FRAMES))
}
