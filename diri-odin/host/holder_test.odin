package main

import "core:testing"
import rp "../rproto"

@(test)
test_holder_ring_push_and_queue_range_parity :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	h := Holder{
		sid  = "ring01",
		ring = make([]u8, HOLDER_RING),
	}
	defer {
		delete(h.ring)
		rp.queue_destroy(&h.cout)
	}

	ref_ring := make([]u8, HOLDER_RING)
	defer delete(ref_ring)
	ref_head: u64 = 0

	ref_push :: proc(ring: []u8, head: ^u64, data: []u8) {
		for b in data {
			ring[head^ % HOLDER_RING] = b
			head^ += 1
		}
	}

	check_range :: proc(t: ^testing.T, h: ^Holder, ref_ring: []u8, ref_head: u64, from: u64) {
		testing.expect_value(t, h.head, ref_head)
		rp.queue_destroy(&h.cout)
		holder_queue_range(h, from)
		buf := rp.queue_bytes(&h.cout)
		off := 0
		want_seq := from
		for off < len(buf) {
			typ, payload, used, st := rp.next_frame(buf[off:])
			if !testing.expect_value(t, st, rp.Parse.Ok) do return
			testing.expect_value(t, typ, rp.Msg.Data)
			r := rp.reader(payload)
			sid := rp.get_str(&r)
			seq := rp.get_u64(&r)
			chunk := rp.get_bytes(&r)
			testing.expect(t, r.ok && !rp.more(&r))
			testing.expect_value(t, sid, h.sid)
			testing.expect_value(t, seq, want_seq)
			for b, i in chunk {
				want := ref_ring[(seq + u64(i)) % HOLDER_RING]
				if b != want {
					testing.expectf(t, false, "byte mismatch at seq %d: got %d want %d", seq + u64(i), b, want)
					return
				}
			}
			want_seq += u64(len(chunk))
			off += used
		}
		testing.expect_value(t, want_seq, ref_head)
	}

	// Deterministic pseudo-random payload generator.
	fill :: proc(dst: []u8, seed: u32) {
		s := seed
		for i in 0 ..< len(dst) {
			s = s * 1664525 + 1013904223
			dst[i] = u8(s >> 24)
		}
	}

	// 1. Empty write.
	holder_ring_push(&h, nil)
	check_range(t, &h, ref_ring, ref_head, 0)

	// 2. Small writes up to near wrap boundary.
	small := make([]u8, 12345)
	defer delete(small)
	for round in u32(0) ..< 42 {
		fill(small, round + 1)
		holder_ring_push(&h, small)
		ref_push(ref_ring, &ref_head, small)
	}
	check_range(t, &h, ref_ring, ref_head, holder_ring_start(&h))

	// 3. Wrap-around write crossing HOLDER_RING boundary.
	cross := make([]u8, 65537)
	defer delete(cross)
	fill(cross, 999)
	holder_ring_push(&h, cross)
	ref_push(ref_ring, &ref_head, cross)
	check_range(t, &h, ref_ring, ref_head, holder_ring_start(&h))
	check_range(t, &h, ref_ring, ref_head, ref_head - 100000)
	check_range(t, &h, ref_ring, ref_head, ref_head)

	// 4. Exact HOLDER_RING-sized write.
	exact := make([]u8, HOLDER_RING)
	defer delete(exact)
	fill(exact, 2026)
	holder_ring_push(&h, exact)
	ref_push(ref_ring, &ref_head, exact)
	check_range(t, &h, ref_ring, ref_head, holder_ring_start(&h))

	// 5. Oversized write (> HOLDER_RING).
	huge := make([]u8, HOLDER_RING + 1337)
	defer delete(huge)
	fill(huge, 7777)
	holder_ring_push(&h, huge)
	ref_push(ref_ring, &ref_head, huge)
	check_range(t, &h, ref_ring, ref_head, holder_ring_start(&h))
}

// A host login with no locale gets a UTF-8 character set; one that names any locale keeps it.
@(test)
test_merge_env_fills_a_missing_locale :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	has :: proc(env: []string, kv: string) -> bool {
		for e in env do if e == kv do return true
		return false
	}
	count :: proc(env: []string, prefix: string) -> int {
		n := 0
		for e in env do if len(e) >= len(prefix) && e[:len(prefix)] == prefix do n += 1
		return n
	}
	bare := merge_env([]string{"HOME=/home/a", "PATH=/usr/bin"}, []string{"TERM=xterm-256color"})
	when ODIN_OS == .Darwin {
		testing.expect(t, has(bare, "LC_CTYPE=en_US.UTF-8"))
	}
	testing.expect(t, count(bare, "LC_CTYPE=") <= 1)
	for kv in ([]string{"LANG=ro_RO.UTF-8", "LC_ALL=C", "LC_CTYPE=de_DE.ISO8859-1"}) {
		got := merge_env([]string{"HOME=/home/a", kv}, []string{"TERM=xterm-256color"})
		testing.expect_value(t, count(got, "LC_CTYPE="), count([]string{kv}, "LC_CTYPE="))
		testing.expect(t, has(got, kv))
	}
	// An empty value names nothing.
	empty := merge_env([]string{"LANG="}, nil)
	when ODIN_OS == .Darwin {
		testing.expect(t, has(empty, "LC_CTYPE=en_US.UTF-8"))
	}
}
