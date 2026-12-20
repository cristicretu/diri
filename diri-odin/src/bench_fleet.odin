package diri

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"

// `diri-odin --bench fleet`: the app with every session working (bench_hotpath.odin has them at
// rest). CPU time of this thread for a frame of each kind, and for what the daemon sends meanwhile.
// scripts/bench/fleet.py is the daemon's half; window.py --cases fleet puts both on a real window.

// hot_open with every session in the middle of a reply.
fleet_open :: proc(n: int, w: f32) -> (line: string) {
	hot_open(n, 12, 2, w)
	line, _ = strings.replace_all(hot_state_line(n, 12, 2), `"running":false`, `"running":true,"background":false,"live_ok":true,"steer_ok":true,"live_from":0,"queue_held":false`, runtime.heap_allocator())
	_ = daemon_client_apply_line(&g_app.client, line)
	sync_app_from_daemon(&g_app)
	free_all(context.temp_allocator)
	_ = hot_frame(w)
	return
}

// One piece of text for each session, as a round of the daemon's loop brings them.
fleet_round :: proc(n: int) -> f64 {
	lines := make([]string, n, context.temp_allocator)
	for i in 0 ..< n {
		id := i == 0 ? "t-long" : i == n - 1 ? "t-stream" : fmt.tprintf("t-hot-%d", i)
		lines[i] = fmt.tprintf(`{{"ev":"delta","thread_id":"%s","msg_idx":1,"text":"the ledger total is right. "}}`, id)
	}
	t0 := idle_thread_cpu_ms()
	for l in lines do _ = daemon_client_apply_line(&g_app.client, l)
	return idle_thread_cpu_ms() - t0
}

@(private = "file")
fleet_print :: proc(name: string, n: int, ms: []f64) {
	slice.sort(ms)
	fmt.printfln(`{{"case":"fleet","name":"%s","n":%d,"p50_ms":%.3f,"p95_ms":%.3f,"max_ms":%.3f}}`, name, n, ms[len(ms) / 2], ms[len(ms) * 95 / 100], ms[len(ms) - 1])
	free_all(context.temp_allocator)
}

bench_fleet :: proc() -> int {
	if !diri_os_headless_init(2.0, 1.0) do return 1
	W :: f32(1280)
	for n in ([?]int{5, 100, 500, 1000}) {
		line := fleet_open(n, W)
		defer delete(line, runtime.heap_allocator())
		ms := make([dynamic]f64, runtime.heap_allocator())
		defer delete(ms)

		for _ in 0 ..< 120 do append(&ms, hot_frame(W).cpu_ms)
		fleet_print("frame", n, ms[:])

		clear(&ms)
		for k in 0 ..< 60 {
			_ = fleet_round(n)
			ev := [1]Event{{kind = .Text, text_len = 1}}
			ev[0].text[0] = u8('a' + k % 26)
			append(&ms, hot_frame(W, ev[:]).cpu_ms)
		}
		fleet_print("key", n, ms[:])

		clear(&ms)
		for _ in 0 ..< 60 do append(&ms, fleet_round(n))
		fleet_print("round_of_text", n, ms[:])

		clear(&ms)
		for _ in 0 ..< 30 {
			t0 := idle_thread_cpu_ms()
			_ = daemon_client_apply_line(&g_app.client, line)
			append(&ms, idle_thread_cpu_ms() - t0)
			free_all(context.temp_allocator)
		}
		fleet_print("state", n, ms[:])

		clear(&ms)
		for _ in 0 ..< 30 {
			_ = daemon_client_apply_line(&g_app.client, line)
			append(&ms, hot_frame(W).cpu_ms)
		}
		fleet_print("frame_after_state", n, ms[:])

		clear(&ms)
		for i in 0 ..< 40 {
			select_agent(&g_app, (i * 7 + 1) % g_app.agent_count)
			append(&ms, hot_frame(W).cpu_ms)
			for _ in 0 ..< 60 do _ = hot_frame(W)
		}
		fleet_print("switch", n, ms[:])

		clear(&ms)
		k := [1]Event{{kind = .Key_Down, key = .K, mods = MOD_CMD}}
		append(&ms, hot_frame(W, k[:]).cpu_ms)
		for _ in 0 ..< 40 do append(&ms, hot_frame(W).cpu_ms)
		for c in "ledger" {
			ev := [1]Event{{kind = .Text, text_len = 1}}
			ev[0].text[0] = u8(c)
			append(&ms, hot_frame(W, ev[:]).cpu_ms)
			append(&ms, hot_frame(W).cpu_ms)
		}
		fleet_print("palette", n, ms[:])
		esc := [1]Event{{kind = .Key_Down, key = .Escape}}
		_ = hot_frame(W, esc[:])
		for _ in 0 ..< 60 do _ = hot_frame(W)

		for g in 0 ..< g_app.group_count do g_app.sbg.show_all[g] = true
		_ = hot_frame(W)
		clear(&ms)
		for i in 0 ..< 120 {
			ev := [1]Event{{kind = .Scroll, x = 100, y = 400, dy = i < 60 ? -40 : 40}}
			append(&ms, hot_frame(W, ev[:]).cpu_ms)
		}
		fleet_print("sidebar_scroll", n, ms[:])
		for g in 0 ..< g_app.group_count do g_app.sbg.show_all[g] = false
	}
	return 0
}
