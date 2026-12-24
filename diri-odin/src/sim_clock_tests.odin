package diri

// Zero-sleep virtual-time simulations of Diri's timer-driven policies (remote reconnect storms,
// suspend/ping liveness boundaries, lazy holds, and multi-hour worktree sweep cadences).

import "core:testing"
import "core:time"

// ── Sim_Loop core semantics ──────────────────────────────────────────────────

@(test)
test_sim_loop_ordering_cancellation_and_tie_break :: proc(t: ^testing.T) {
	l: Sim_Loop
	sim_loop_init(&l, seed = 42, start_ms = 1000)
	defer sim_loop_destroy(&l)

	Log :: struct {
		tags:  [dynamic]string,
		times: [dynamic]i64,
	}
	log: Log
	defer delete(log.tags)
	defer delete(log.times)

	record :: proc(loop: ^Sim_Loop, ev: ^Sim_Event) {
		lg := (^Log)(ev.ctx)
		append(&lg.tags, ev.tag)
		append(&lg.times, sim_clock_ms(&loop.clock))
	}

	_ = sim_loop_after_ms(&l, 500, "late", record, &log)
	_ = sim_loop_after_ms(&l, 100, "first-tie", record, &log)
	cancel_id := sim_loop_after_ms(&l, 200, "cancelled", record, &log)
	_ = sim_loop_after_ms(&l, 100, "second-tie", record, &log)

	testing.expect(t, sim_loop_cancel(&l, cancel_id), "cancel returns true once")
	testing.expect(t, !sim_loop_cancel(&l, cancel_id), "second cancel is false")

	ran := sim_loop_run_until_ms(&l, 1300)
	testing.expect_value(t, ran, 2)
	testing.expect_value(t, sim_clock_ms(&l.clock), i64(1300))

	ran2 := sim_loop_run_all(&l)
	testing.expect_value(t, ran2, 1)
	testing.expect_value(t, sim_clock_ms(&l.clock), i64(1500))

	testing.expect_value(t, len(log.tags), 3)
	testing.expect_value(t, log.tags[0], "first-tie")
	testing.expect_value(t, log.tags[1], "second-tie")
	testing.expect_value(t, log.tags[2], "late")
	testing.expect_value(t, log.times[0], i64(1100))
	testing.expect_value(t, log.times[1], i64(1100))
	testing.expect_value(t, log.times[2], i64(1500))
}

// ── Remote connection storm simulation (hours in <1 ms) ──────────────────────

@(test)
test_sim_remote_flapping_storm_backoff_and_reproducibility :: proc(t: ^testing.T) {
	run_storm :: proc(seed: u64) -> (delays: [dynamic]i64, final_state: Remote_Host_State, final_fails: int) {
		l: Sim_Loop
		sim_loop_init(&l, seed = seed, start_ms = 10_000)
		defer sim_loop_destroy(&l)

		State :: struct {
			cn:     Remote_Conn,
			delays: ^[dynamic]i64,
			step:   int,
		}
		st := State{delays = &delays}
		st.cn.state = .Connecting
		defer delete(st.cn.err)

		attempt :: proc(loop: ^Sim_Loop, ev: ^Sim_Event) {
			s := (^State)(ev.ctx)
			now := sim_clock_tick(&loop.clock)
			s.step += 1
			if s.step <= 12 {
				// 12 consecutive connect failures -> exponential backoff capped at 300 s.
				remote_on_connect_fail(&s.cn, "connection refused", now, &loop.rng.state)
			} else if s.step <= 15 {
				// Flapping links: come up and drop after 5 s (< REMOTE_STABLE_MS).
				up := now
				sim_clock_advance_ms(&loop.clock, 5_000)
				remote_after_link_end(&s.cn, .Dropped, up, sim_clock_tick(&loop.clock), &loop.rng.state)
			} else if s.step == 16 {
				// One stable link lasting 45 s (>= REMOTE_STABLE_MS) resets backoff.
				up := now
				sim_clock_advance_ms(&loop.clock, REMOTE_STABLE_MS + 15_000)
				remote_after_link_end(&s.cn, .Dropped, up, sim_clock_tick(&loop.clock), &loop.rng.state)
			} else {
				return
			}
			delay_ms := i64(time.duration_milliseconds(time.tick_diff(sim_clock_tick(&loop.clock), s.cn.next_try)))
			append(s.delays, delay_ms)
			sim_loop_after_ms(loop, delay_ms, "retry", attempt, s)
		}

		sim_loop_after_ms(&l, 0, "start", attempt, &st)
		_ = sim_loop_run_all(&l, 100)
		return delays, remote_conn_state(&st.cn), st.cn.fails
	}

	d1, st1, f1 := run_storm(0xC0FFEE)
	defer delete(d1)
	d2, st2, f2 := run_storm(0xC0FFEE)
	defer delete(d2)

	// Bit-for-bit identical across runs with the same seed.
	testing.expect_value(t, len(d1), 16)
	testing.expect_value(t, len(d2), 16)
	for i in 0 ..< len(d1) do testing.expect_value(t, d1[i], d2[i])

	// Failure #1 is around 2 s ±20 %; failure #12 hits the 300 s cap ±20 %.
	testing.expect(t, d1[0] >= 1600 && d1[0] <= 2400, "first backoff in [1.6s, 2.4s]")
	testing.expect(t, d1[11] >= 240_000 && d1[11] <= 360_000, "capped backoff in [240s, 360s]")
	// After the stable link on step #16, fails reset to 0 and next retry is quick (< 500 ms).
	testing.expect_value(t, f1, 0)
	testing.expect_value(t, f2, 0)
	testing.expect(t, d1[15] >= 0 && d1[15] < 500, "stable link resets to sub-500ms quick retry")
	testing.expect_value(t, st1, Remote_Host_State.Offline)
	testing.expect_value(t, st2, Remote_Host_State.Offline)
}

// ── Suspend recovery and ping/dead boundary to the millisecond ───────────────

@(test)
test_sim_remote_suspend_recovery_and_ping_dead_boundary :: proc(t: ^testing.T) {
	clk := sim_clock_init(start_ms = 1_000)
	cn: Remote_Conn
	start := sim_clock_tick(&clk)
	cn.last_rx = start
	cn.next_ping = time.tick_add(start, REMOTE_PING_MS * time.Millisecond)
	last_turn := start

	// 1. Before ping interval: no action.
	sim_clock_advance_ms(&clk, REMOTE_PING_MS - 1)
	act := remote_liveness_step(&cn, last_turn, sim_clock_tick(&clk), REMOTE_PING_MS, REMOTE_DEAD_MS)
	testing.expect_value(t, act, Remote_Liveness_Action.None)
	last_turn = sim_clock_tick(&clk)

	// 2. At exact ping boundary (5000 ms): sends ping and records ping_out.
	sim_clock_advance_ms(&clk, 1)
	act = remote_liveness_step(&cn, last_turn, sim_clock_tick(&clk), REMOTE_PING_MS, REMOTE_DEAD_MS)
	testing.expect_value(t, act, Remote_Liveness_Action.Send_Ping)
	testing.expect(t, cn.ping_out == sim_clock_tick(&clk), "ping_out armed")
	last_turn = sim_clock_tick(&clk)

	// 3. Mac sleeps for 45 s (> 2*ping + 1s): recovers by probing instead of declaring dead.
	sim_clock_advance_sec(&clk, 45)
	act = remote_liveness_step(&cn, last_turn, sim_clock_tick(&clk), REMOTE_PING_MS, REMOTE_DEAD_MS)
	testing.expect_value(t, act, Remote_Liveness_Action.Probe_After_Suspend)
	testing.expect(t, cn.last_rx == sim_clock_tick(&clk), "last_rx refreshed on resume")
	last_turn = sim_clock_tick(&clk)

	// 4. Subsequent normal turns with zero frames arriving: ping at +5s, still alive at +10s,
	//    dead once silent >= 12s and unanswered >= 7s (next ping at +15s).
	sim_clock_advance_ms(&clk, 5_000)
	act = remote_liveness_step(&cn, last_turn, sim_clock_tick(&clk), REMOTE_PING_MS, REMOTE_DEAD_MS)
	testing.expect_value(t, act, Remote_Liveness_Action.Send_Ping)
	last_turn = sim_clock_tick(&clk)

	sim_clock_advance_ms(&clk, 5_000)
	act = remote_liveness_step(&cn, last_turn, sim_clock_tick(&clk), REMOTE_PING_MS, REMOTE_DEAD_MS)
	testing.expect_value(t, act, Remote_Liveness_Action.Send_Ping) // 10s silent < 12s dead_ms
	last_turn = sim_clock_tick(&clk)

	sim_clock_advance_ms(&clk, 5_000)
	act = remote_liveness_step(&cn, last_turn, sim_clock_tick(&clk), REMOTE_PING_MS, REMOTE_DEAD_MS)
	testing.expect_value(t, act, Remote_Liveness_Action.Dead) // 15s silent >= 12s dead_ms
}

// ── Lazy-link hold coalescing, expiry, and idle drop ─────────────────────────

@(test)
test_sim_remote_lazy_hold_and_idle_drop :: proc(t: ^testing.T) {
	clk := sim_clock_init(start_ms = 10_000)
	rng := sim_rng_init(7)
	cn := Remote_Conn{lazy = true, state = .Idle, fails = 2}

	testing.expect(t, !remote_conn_wanted_at(&cn, sim_clock_tick(&clk)), "idle lazy link not wanted")
	testing.expect_value(t, remote_hold_wait_ms_at(&cn, sim_clock_tick(&clk)), -1)

	// Hold for 5 s wakes the idle link.
	testing.expect(t, remote_conn_hold_at(&cn, 5_000, sim_clock_tick(&clk)), "initial hold wakes idle link")
	testing.expect(t, remote_conn_wanted_at(&cn, sim_clock_tick(&clk)), "wanted while held")
	testing.expect_value(t, remote_hold_wait_ms_at(&cn, sim_clock_tick(&clk)), 5_001)

	// Calling hold again 400 ms later with same 5 s duration (< 1 s growth) is coalesced (no wake).
	sim_clock_advance_ms(&clk, 400)
	testing.expect(t, !remote_conn_hold_at(&cn, 5_000, sim_clock_tick(&clk)), "sub-second hold growth coalesced")

	// Past 5 s hold: no longer wanted.
	sim_clock_advance_ms(&clk, 4_600)
	testing.expect(t, !remote_conn_wanted_at(&cn, sim_clock_tick(&clk)), "hold expired")
	testing.expect_value(t, remote_hold_wait_ms_at(&cn, sim_clock_tick(&clk)), -1)

	// Idle drop clears failure counter and increments stat_idle_drops.
	up := sim_clock_tick(&clk)
	sim_clock_advance_ms(&clk, REMOTE_IDLE_MS)
	remote_after_link_end(&cn, .Idle, up, sim_clock_tick(&clk), &rng.state)
	testing.expect_value(t, cn.fails, 0)
	testing.expect_value(t, cn.stat_idle_drops, 1)
	testing.expect(t, cn.next_try == {}, "no retry scheduled on idle drop")
}

// ── Multi-hour worktree sweep cadence in virtual time ────────────────────────

@(test)
test_sim_wtc_multi_hour_sweep_cadence :: proc(t: ^testing.T) {
	clk := sim_clock_init(start_ms = 1_000, epoch_unix_sec = 1_700_000_000)
	t0 := sim_clock_unix(&clk)
	w := Wtc_Daemon{on = true, next_at = t0 + WTC_FIRST_SWEEP_SECS}

	// Before initial 5 m boot delay: not due.
	sim_clock_advance_sec(&clk, WTC_FIRST_SWEEP_SECS - 1)
	testing.expect(t, !wtc_daemon_due_at(&w, sim_clock_unix(&clk)), "not due 1s before boot delay")

	// At 5 m: first sweep fires and schedules next for +60 m.
	sim_clock_advance_sec(&clk, 1)
	testing.expect(t, wtc_daemon_due_at(&w, sim_clock_unix(&clk)), "first sweep due at 5m")
	testing.expect_value(t, w.next_at, sim_clock_unix(&clk) + WTC_SWEEP_SECS)

	// Simulate 3 hours in 1-minute virtual ticks: exactly 3 periodic sweeps fire.
	sweeps := 0
	for _ in 0 ..< 180 {
		sim_clock_advance_sec(&clk, 60)
		if wtc_daemon_due_at(&w, sim_clock_unix(&clk)) do sweeps += 1
	}
	testing.expect_value(t, sweeps, 3)

	// Rule edit pulls the next sweep forward to 10 s (WTC_SOON_SECS).
	wtc_daemon_schedule_soon_at(&w, sim_clock_unix(&clk))
	sim_clock_advance_sec(&clk, WTC_SOON_SECS - 1)
	testing.expect(t, !wtc_daemon_due_at(&w, sim_clock_unix(&clk)), "not due 1s before soon deadline")
	sim_clock_advance_sec(&clk, 1)
	testing.expect(t, wtc_daemon_due_at(&w, sim_clock_unix(&clk)), "soon sweep fires at 10s")
}
