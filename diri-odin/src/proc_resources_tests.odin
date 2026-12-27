package diri

import "core:encoding/json"
import "core:strings"
import "core:testing"

@(test)
test_proc_res_cpu_delta_and_runaway_thresholds :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	e := Proc_Res_Entry{thread_id = "t1"}

	// First sample establishes CPU baseline (CPU% = 0, not runaway).
	proc_res_apply_raw(&e, Proc_Res_Raw{
		thread_id  = "t1",
		pid        = 500,
		rss_bytes  = 256 * 1024 * 1024,
		cpu_ns     = 1_000_000_000,
		proc_count = 2,
	}, 10_000)
	testing.expect_value(t, e.cpu_pct, f32(0))
	testing.expect(t, !e.runaway, "first sample must not flag runaway")
	testing.expect_value(t, e.runaway_kind, Proc_Runaway_Reason.None)

	// 3 seconds later: 9 seconds of CPU time across children => 300% CPU (streak 1 — not runaway yet).
	proc_res_apply_raw(&e, Proc_Res_Raw{
		thread_id  = "t1",
		pid        = 500,
		rss_bytes  = 400 * 1024 * 1024,
		cpu_ns     = 10_000_000_000,
		proc_count = 4,
	}, 13_000)
	testing.expect(t, e.cpu_pct > 299.0 && e.cpu_pct < 301.0, "expected ~300% CPU")
	testing.expect_value(t, e.high_cpu_streak, 1)
	testing.expect(t, !e.runaway, "single CPU spike must not flag runaway")

	// Second consecutive high-CPU sample (streak 2 — still below 3).
	proc_res_apply_raw(&e, Proc_Res_Raw{
		thread_id  = "t1",
		pid        = 500,
		rss_bytes  = 420 * 1024 * 1024,
		cpu_ns     = 19_000_000_000,
		proc_count = 4,
	}, 16_000)
	testing.expect_value(t, e.high_cpu_streak, 2)
	testing.expect(t, !e.runaway, "two spikes still below sustained threshold")

	// Third consecutive high-CPU sample => sustained CPU runaway!
	proc_res_apply_raw(&e, Proc_Res_Raw{
		thread_id  = "t1",
		pid        = 500,
		rss_bytes  = 450 * 1024 * 1024,
		cpu_ns     = 28_000_000_000,
		proc_count = 4,
	}, 19_000)
	testing.expect_value(t, e.high_cpu_streak, 3)
	testing.expect(t, e.runaway, "3 consecutive high-CPU samples trigger runaway")
	testing.expect_value(t, e.runaway_kind, Proc_Runaway_Reason.Cpu)

	// Crossing 2 GiB RSS while CPU is also runaway => .Both.
	proc_res_apply_raw(&e, Proc_Res_Raw{
		thread_id  = "t1",
		pid        = 500,
		rss_bytes  = PROC_RES_RSS_RUNAWAY_BYTES + 128 * 1024 * 1024,
		cpu_ns     = 37_000_000_000,
		proc_count = 5,
	}, 22_000)
	testing.expect(t, e.runaway)
	testing.expect_value(t, e.runaway_kind, Proc_Runaway_Reason.Both)

	// Child exits causing cumulative CPU time to dip below previous snapshot -> never underflows; streak resets.
	proc_res_apply_raw(&e, Proc_Res_Raw{
		thread_id  = "t1",
		pid        = 500,
		rss_bytes  = 300 * 1024 * 1024,
		cpu_ns     = 5_000_000_000,
		proc_count = 1,
	}, 25_000)
	testing.expect_value(t, e.cpu_pct, f32(0))
	testing.expect_value(t, e.high_cpu_streak, 0)
	testing.expect(t, !e.runaway, "dropping below thresholds clears runaway")
	testing.expect(t, e.peak_rss > PROC_RES_RSS_RUNAWAY_BYTES, "peak RSS preserved")
}

@(test)
test_proc_res_reconcile_and_zero_leaks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	entries := make([dynamic]Proc_Res_Entry)
	defer {
		for &e in entries do delete(e.thread_id)
		delete(entries)
	}

	batch1 := []Proc_Res_Raw{
		{thread_id = "t-a", pid = 100, rss_bytes = 128 * 1024 * 1024, cpu_ns = 1_000_000_000, proc_count = 2},
		{thread_id = "t-b", pid = 200, rss_bytes = 256 * 1024 * 1024, cpu_ns = 2_000_000_000, proc_count = 3},
	}
	proc_res_reconcile(&entries, batch1, 1000)
	testing.expect_value(t, len(entries), 2)

	// t-a exits, t-b continues, t-c starts.
	batch2 := []Proc_Res_Raw{
		{thread_id = "t-b", pid = 200, rss_bytes = 300 * 1024 * 1024, cpu_ns = 3_500_000_000, proc_count = 3},
		{thread_id = "t-c", pid = 300, rss_bytes = PROC_RES_RSS_RUNAWAY_BYTES, cpu_ns = 500_000_000, proc_count = 1},
	}
	proc_res_reconcile(&entries, batch2, 4000)
	testing.expect_value(t, len(entries), 2)
	testing.expect(t, proc_res_find(entries[:], "t-a") == nil, "exited thread pruned")
	tb := proc_res_find(entries[:], "t-b")
	tc := proc_res_find(entries[:], "t-c")
	testing.expect(t, tb != nil && tb.cpu_pct > 49.0 && tb.cpu_pct < 51.0, "t-b cpu delta ~50%")
	testing.expect(t, tc != nil && tc.runaway && tc.runaway_kind == .Rss, "t-c flagged RSS runaway")
}

@(test)
test_proc_res_ps_tree_parser :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sample := strings.concatenate({
		"  PID  PPID    RSS  %CPU\n",
		"  100     1  10240   5.0\n",
		"  200   100  20480  12.5\n",
		"  201   200  30720  40.0\n",
		"  300     1  99999  99.0\n", // unrelated
	}, context.temp_allocator)
	rss, cpu, cnt := proc_res_parse_ps_tree(sample, 100)
	testing.expect_value(t, cnt, i32(3))
	testing.expect_value(t, rss, u64(10240 + 20480 + 30720) * 1024)
	testing.expect(t, cpu > 57.4 && cpu < 57.6, "sum of subtree CPU%")
}

@(test)
test_proc_res_native_self_sample :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin || ODIN_OS == .Linux {
		pid := [1]i32{diri_getpid()}
		rss := [1]u64{0}
		cpu := [1]u64{0}
		cnt := [1]i32{0}
		alive := diri_proc_tree_sample(&pid[0], 1, &rss[0], &cpu[0], &cnt[0])
		testing.expect_value(t, alive, i32(1))
		testing.expect(t, cnt[0] >= 1, "at least self process sampled")
		testing.expect(t, rss[0] > 0, "self RSS must be > 0")
	}
}

@(test)
test_proc_res_wire_roundtrip_and_ws_popover :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	entries := []Proc_Res_Entry{
		{
			thread_id    = "t0",
			pid          = 4821,
			rss_bytes    = 2_576_980_377,
			cpu_pct      = 312.0,
			proc_count   = 6,
			runaway      = true,
			runaway_kind = .Both,
		},
	}
	wire := proc_res_event_json(entries, context.temp_allocator)
	val, err := json.parse(transmute([]u8)wire, allocator = context.temp_allocator)
	testing.expect_value(t, err, json.Error.None)

	app := new(App_State)
	defer {
		store_state_destroy(&app.client.state)
		free(app)
	}
	append(&app.client.state.threads, Store_Thread{
		id       = strings.clone("t0"),
		title    = strings.clone("Runaway build"),
		model_id = strings.clone(DEFAULT_MODEL_ID),
		running  = true,
		live_pid = 4821,
	})
	changed, rw_changed := proc_res_client_apply(&app.client, val.(json.Object))
	testing.expect(t, changed && rw_changed, "client applied runaway snapshot")
	testing.expect_value(t, app.client.state.threads[0].res_proc_count, i32(6))
	testing.expect(t, app.client.state.threads[0].res_runaway)

	// Workspace popover surfaces Process + Stop process when runaway.
	app.agent_count = 1
	app.agents[0] = Agent_Thread{group = 0, id_len = 2}
	copy(app.agents[0].id_buf[:], "t0")
	app.group_count = 1
	app.groups[0] = Sidebar_Group{path_len = 5}
	copy(app.groups[0].path_buf[:], "/repo")
	app.active_agent = 0
	p := ws_pop_build(app, 0, 0, 0, 0)
	testing.expect(t, p.plan.process, "process section visible while running")
	testing.expect(t, p.proc_r.h > 0 && p.proc_stop_r.h > 0, "runaway shows Stop process action")

	// Empty broadcast clears stale telemetry when job ends.
	empty_wire := proc_res_event_json(nil, context.temp_allocator)
	eval, _ := json.parse(transmute([]u8)empty_wire, allocator = context.temp_allocator)
	changed2, rw_changed2 := proc_res_client_apply(&app.client, eval.(json.Object))
	testing.expect(t, changed2 && rw_changed2)
	testing.expect_value(t, app.client.state.threads[0].res_rss_bytes, u64(0))
	testing.expect(t, !app.client.state.threads[0].res_runaway)
	p2 := ws_pop_build(app, 0, 0, 0, 0)
	testing.expect(t, !p2.plan.process, "process section hidden once idle/cleared")
}
