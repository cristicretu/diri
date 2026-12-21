package cua

import "core:testing"
import "core:thread"
import "core:time"

@(test)
test_damage_fnv1a_bgra_quantization_and_change_sensitivity :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	w :: 32
	h :: 16
	stride :: w * 4
	frame_a := make([]u8, h * stride)
	frame_b := make([]u8, h * stride)
	defer delete(frame_a)
	defer delete(frame_b)

	for i := 0; i < len(frame_a); i += 4 {
		frame_a[i + 0] = 0x40
		frame_a[i + 1] = 0x80
		frame_a[i + 2] = 0xC0
		frame_a[i + 3] = 0xFF
	}
	copy(frame_b, frame_a)

	// 1-bit dithering perturbation (< 8 per channel) must keep digest stable.
	frame_b[0] = 0x43
	frame_b[1] = 0x82
	frame_b[2] = 0xC1
	d_a := damage_fnv1a_bgra(frame_a, w, h, stride)
	d_b := damage_fnv1a_bgra(frame_b, w, h, stride)
	testing.expect(t, d_a != 0, "digest must be non-zero")
	testing.expect_value(t, d_a, d_b)

	// Real tooltip / hover repaint (>= 8 intensity change) must change digest immediately.
	frame_b[5 * stride + 10 * 4 + 2] = 0xF8
	d_c := damage_fnv1a_bgra(frame_b, w, h, stride)
	testing.expect(t, d_c != d_a, "repainted pixel must produce a new FNV-1a digest")
}

@(test)
test_damage_signal_armed_wakes_immediately_on_first_digest_change :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	m: Damage_Signal_Machine
	damage_machine_init(&m, window_id = 4242, permission_granted = true)
	testing.expect(t, damage_machine_warm(&m, 1000))

	// Deliver initial baseline frame so watcher becomes ready.
	_ = damage_machine_on_frame(&m, 0x1111, nil, false, 1010)

	tok := damage_machine_arm(&m, 1020)
	testing.expect(t, tok != 0, "arm must return non-zero token once baseline exists")

	Feeder_Ctx :: struct {
		m: ^Damage_Signal_Machine,
	}
	fctx := Feeder_Ctx{m = &m}
	feeder := thread.create_and_start_with_poly_data(&fctx, proc(c: ^Feeder_Ctx) {
		// Unchanged digest at +15ms must NOT wake the waiter.
		time.sleep(15 * time.Millisecond)
		_ = damage_machine_on_frame(c.m, 0x1111, nil, false, 1035)
		// Empty dirty rect with changed digest at +25ms is skipped cleanly.
		time.sleep(10 * time.Millisecond)
		_ = damage_machine_on_frame(c.m, 0x2222, nil, true, 1045)
		// Real repainted frame with dirty rect + changed digest at +40ms wakes immediately!
		time.sleep(15 * time.Millisecond)
		dirty := [1]Damage_Dirty_Rect{{x = 10, y = 20, w = 120, h = 40}}
		_ = damage_machine_on_frame(c.m, 0x3333, dirty[:], true, 1060)
	})
	defer {
		thread.join(feeder)
		thread.destroy(feeder)
	}

	t0 := time.tick_now()
	res := damage_machine_wait(&m, tok, 500)
	elapsed_ms := time.duration_milliseconds(time.tick_since(t0))

	testing.expect_value(t, res, Damage_Wait_Result.Changed)
	testing.expect(t, elapsed_ms >= 30.0, "waiter must ignore unchanged frame & empty dirty rect")
	testing.expect(t, elapsed_ms < 250.0, "waiter must wake immediately on first changed frame, well below 500ms ceiling")
}

@(test)
test_damage_signal_idle_timeout_and_ceiling :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	m: Damage_Signal_Machine
	damage_machine_init(&m, window_id = 77, permission_granted = true)
	testing.expect_value(t, m.idle_timeout_ms, DAMAGE_DEFAULT_IDLE_MS)
	testing.expect(t, damage_machine_warm(&m, 10_000))
	_ = damage_machine_on_frame(&m, 0xAAAA, nil, false, 10_010)

	// Arm and verify ceiling timeout expires cleanly when no repaint occurs.
	tok := damage_machine_arm(&m, 10_020)
	testing.expect(t, tok != 0)
	t0 := time.tick_now()
	res := damage_machine_wait(&m, tok, 40)
	elapsed_ms := time.duration_milliseconds(time.tick_since(t0))
	testing.expect_value(t, res, Damage_Wait_Result.Timeout)
	testing.expect(t, elapsed_ms >= 35.0, "ceiling timeout must wait until deadline when screen is static")

	// Idle auto-stop: stays active at +29,999ms, stops cleanly at +30,000ms.
	testing.expect(t, !damage_machine_tick_idle(&m, 10_020 + 29_999), "must remain active before 30s idle")
	testing.expect(t, m.active)
	testing.expect(t, damage_machine_tick_idle(&m, 10_020 + 30_000), "must auto-stop at 30s idle")
	testing.expect(t, !m.active)
	testing.expect(t, !m.stream_ready)
	testing.expect_value(t, m.auto_stopped_count, u64(1))

	// Subsequent arm re-activates lazily (returns 0 while warming up, then succeeds once baseline lands).
	tok_cold := damage_machine_arm(&m, 50_000)
	testing.expect_value(t, tok_cold, u64(0))
	testing.expect(t, m.active)
	_ = damage_machine_on_frame(&m, 0xBBBB, nil, false, 50_020)
	tok_warm := damage_machine_arm(&m, 50_030)
	testing.expect(t, tok_warm != 0)
}

@(test)
test_damage_signal_ungranted_permission_clean_fallback :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	m: Damage_Signal_Machine
	damage_machine_init(&m, window_id = 99, permission_granted = false)

	// Must never activate or prompt when Screen Recording is ungranted.
	testing.expect(t, !damage_machine_warm(&m, 1000))
	testing.expect(t, !m.active)
	testing.expect_value(t, damage_machine_arm(&m, 1000), u64(0))
	testing.expect(t, !m.active)
	testing.expect_value(t, damage_machine_wait(&m, 1, 100), Damage_Wait_Result.Unavailable)

	// Runtime settle helper falls back cleanly to fallback_ms when token == 0.
	t0 := time.tick_now()
	woke, res := damage_settle_wait(99, 0, 200, 20)
	elapsed_ms := time.duration_milliseconds(time.tick_since(t0))
	testing.expect(t, !woke)
	testing.expect_value(t, res, Damage_Wait_Result.Unavailable)
	testing.expect(t, elapsed_ms >= 15.0 && elapsed_ms < 150.0, "fallback sleep must run cleanly")
}
