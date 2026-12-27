package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

// ── Headless benchmark harness ───────────────────────────────────────────────
// diri-odin --bench <case> [--state file.json] [--dir payloads] [--sock path]
//
// Every case runs without a window: Metal headless (diri_os_headless_init) and the real app_frame,
// on a synthetic state file (scripts/bench/make_states.py), never the user's state. One JSON
// object per case on stdout. Cases mirror ADEMark Track A where a window is not needed, and
// Diri 1.0's terminal core bench (same vt payloads). See docs/bench.md.
//
//   startup     main()-equivalent init to the first composed frame, with phase times
//   idle        120 frames with no input: how many still ask for another frame
//   long        A11: open a 2,000-message thread, scroll 20 wheel events, switch 5 times
//   newthread   A3: Cmd+N to the frame that shows the new composer
//   typing      A8: 60 keystrokes while 5 threads stream at 80 tokens/s
//   memory      A5/A10: footprint with the given state after 60 settled frames
//   vt          terminal parse throughput on Diri 1.0's vt_workloads payloads
//   memattr     footprint after each deferred startup job (reads the real ~/.claude, writes nothing)
//   usage       the usage scan of $HOME: reading everything, launches after it, the next day. Keeps its
//               file in --dir, never in $HOME
//   firstword   A4 against a private daemon: send to first reply token applied and drawn
//   cat         real PTY: `cat` a file (--dir path) in a visible terminal at 120 Hz frame pacing
//   canvas      the plane of sessions (canvas.json): pinch out, pan far and near, stream, idle, land;
//               --png <prefix> writes <prefix>-<name>.png stills and a frame strip
//   hotpath     frames, refreshes and streamed tokens as sessions pile up (bench_hotpath.odin)
//   skins       CPU and GPU time of a frame under every built-in skin (bench_skins.odin)
//   canvas_links the canvas fixture with who-started-whom and messages: lines far and mid, a hover
//               trace, a tile's menu, five selected tiles settled from their menu

BENCH_W :: f32(1280)
BENCH_H :: f32(800)

Bench_Ctx :: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	png:   string,
}

@(private = "file")
g_bench: Bench_Ctx

@(private = "file")
bench_frame :: proc(ev: []Event, dt: f32 = 1.0 / 120.0) -> (ms: f64, wants_more: bool) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	t0 := time.tick_now()
	wants_more = app_frame(raw_data(ev), i32(len(ev)), BENCH_W, BENCH_H, dt, g_bench.quads, g_bench.qcap, &g_bench.qc, &g_bench.bg, &dark, &ime)
	ms = time.duration_milliseconds(time.tick_since(t0))
	return
}

// Runs frames until app_frame stops asking for more (or `cap` frames). Returns total ms and count.
@(private = "file")
bench_settle :: proc(cap := 240) -> (total_ms: f64, frames: int) {
	for frames < cap {
		ms, more := bench_frame(nil)
		total_ms += ms
		frames += 1
		if !more do break
	}
	return
}

@(private = "file")
pct :: proc(vals: []f64, q: f64) -> f64 {
	if len(vals) == 0 do return 0
	tmp := slice.clone(vals)
	defer delete(tmp)
	slice.sort(tmp)
	idx := clamp(int(q * f64(len(tmp) - 1) + 0.5), 0, len(tmp) - 1)
	return tmp[idx]
}

@(private = "file")
bench_load :: proc(state_path: string) -> bool {
	if !diri_os_headless_init(2.0, 1.0) {
		fmt.eprintln("bench: Metal unavailable")
		return false
	}
	g_bench.quads = diri_os_headless_quad_buf(&g_bench.qcap)
	app_init()
	perf_init(replay = true)
	if !store_state_load(state_path, &g_app.client.state) {
		fmt.eprintf("bench: cannot load state %s\n", state_path)
		return false
	}
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	return true
}

@(private = "file")
bench_select_thread :: proc(id: string) -> bool {
	for ai in 0 ..< g_app.agent_count {
		if agent_id(&g_app.agents[ai]) == id {
			select_agent(&g_app, ai)
			return true
		}
	}
	return false
}

@(private = "file")
key_event :: proc(key: Key_Code, mods: u32 = 0) -> Event {
	return Event{kind = .Key_Down, key = key, mods = mods}
}

@(private = "file")
text_event :: proc(s: string) -> Event {
	ev := Event{kind = .Text}
	n := copy(ev.text[:], s)
	ev.text_len = i32(n)
	return ev
}

bench_main :: proc(args: []string) -> int {
	case_name, state_path, dir, sock, hold_s, secs_s := "", "", "", "", "", ""
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--bench":
			if i + 1 < len(args) { i += 1; case_name = args[i] }
		case "--state":
			if i + 1 < len(args) { i += 1; state_path = args[i] }
		case "--dir":
			if i + 1 < len(args) { i += 1; dir = args[i] }
		case "--sock":
			if i + 1 < len(args) { i += 1; sock = args[i] }
		case "--png":
			if i + 1 < len(args) { i += 1; g_bench.png = args[i] }
		case "--secs":
			if i + 1 < len(args) { i += 1; secs_s = args[i] }
		case "--hold":
			// Keeps the process alive after the case so `footprint`/`vmmap` can inspect it.
			if i + 1 < len(args) { i += 1; hold_s = args[i] }
		}
	}
	defer if len(hold_s) > 0 {
		fmt.eprintfln("bench: holding pid %d", os.get_pid())
		time.sleep(time.Duration(bench_atoi(hold_s)) * time.Second)
	}
	defer if len(g_bench.png) > 0 && g_bench.qc > 0 {
		_ = diri_os_headless_render_png(strings.clone_to_cstring(g_bench.png), g_bench.qc, BENCH_W, BENCH_H, raw_data(g_bench.bg[:]))
	}
	switch case_name {
	case "startup":   return bench_startup(state_path)
	case "idle":      return bench_idle(state_path)
	case "long":      return bench_long(state_path)
	case "newthread": return bench_newthread(state_path)
	case "typing":    return bench_typing(state_path)
	case "draft":     return bench_draft(state_path)
	case "reply":     return bench_reply(state_path)
	case "open":      return bench_open(state_path, secs_s)
	case "memory":    return bench_memory(state_path)
	case "vt":        return bench_vt(dir)
	case "dterm":     return bench_dterm(dir) // bench_dterm.odin
	case "firstword": return bench_firstword(state_path, sock)
	case "memattr":   return bench_memattr(state_path)
	case "usage":     return bench_usage(dir)
	case "cat":       return bench_cat(state_path, dir)
	case "catd":      return bench_cat_daemon(state_path, dir)
	case "stream":    return bench_stream(state_path, secs_s)
	case "working":   return bench_working(state_path)
	case "fleet":     return bench_fleet() // bench_fleet.odin
	case "partial":   return bench_partial(state_path)
	case "soak":      return bench_soak(state_path, secs_s)
	case "idlewake":  return bench_idlewake(state_path, sock, secs_s) // idle_probe.odin
	case "canvas":    return bench_canvas(state_path) // canvas.odin
	case "canvas_sweep": return bench_canvas_sweep(state_path)
	case "canvas_tour": return bench_canvas_tour(state_path)
	case "hotpath":   return bench_hotpath(g_bench.png) // bench_hotpath.odin
	case "skins":
		p := g_bench.png; g_bench.png = ""
		return bench_skins(p) // bench_skins.odin
	case "ring":
		p := g_bench.png; g_bench.png = ""
		return bench_ring(dir, p) // bench_ring.odin
	case "canvas_links": return bench_canvas_links(state_path) // canvas_links.odin, canvas_menu.odin
	}
	fmt.eprintln("usage: diri-odin --bench startup|idle|long|newthread|typing|memory|vt|firstword [--state f] [--dir d] [--sock s]")
	return 2
}

// ── startup ──────────────────────────────────────────────────────────────────
// The same init main() runs before diri_os_run, minus the window: the window/NSApp cost is
// replaced by headless Metal device + pipeline setup. `t_main_ms` is time from the platform
// constructor (after dyld) to main; the script adds exec -> constructor from outside.
@(private = "file")
bench_startup :: proc(state_path: string) -> int {
	t_main := diri_os_uptime_ms()
	t := time.tick_now()
	lap :: proc(t: ^time.Tick) -> f64 {
		ms := time.duration_milliseconds(time.tick_since(t^))
		t^ = time.tick_now()
		return ms
	}
	g_model_acp_later = true // as main does
	app_init()
	ui_view_enable(&g_app, "")
	themes_store_init("")
	ms_app_init := lap(&t)
	updater_init(&g_app.updater, DEFAULT_APP_VERSION, DEFAULT_APP_BUILD, DEFAULT_APPCAST_URL, false)
	voice_init(&g_app.voice)
	computer_use_init(&g_app.computer_use, true)
	ms_services := lap(&t)
	ok := store_state_load(state_path, &g_app.client.state)
	ms_state_load := lap(&t)
	if ok {
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	g_app.onboarding.active = false
	ms_sync := lap(&t)
	perf_init(replay = true)
	if !diri_os_headless_init(2.0, 1.0) do return 1
	g_bench.quads = diri_os_headless_quad_buf(&g_bench.qcap)
	ms_metal := lap(&t)
	ms_first, _ := bench_frame(nil)
	ms_second, _ := bench_frame(nil)
	fmt.printf(
		`{{"case":"startup","state_ok":%v,"t_main_ms":%.2f,"app_init_ms":%.2f,"services_ms":%.2f,"state_load_ms":%.2f,"sync_ms":%.2f,"metal_ms":%.2f,"first_frame_ms":%.2f,"second_frame_ms":%.2f,"ready_ms":%.2f,"quads":%d,"footprint_mb":%.1f}}` + "\n",
		ok, t_main, ms_app_init, ms_services, ms_state_load, ms_sync, ms_metal, ms_first, ms_second, diri_os_uptime_ms(), g_bench.qc, diri_os_footprint_mb(),
	)
	return 0
}

// ── idle ─────────────────────────────────────────────────────────────────────
@(private = "file")
bench_idle :: proc(state_path: string) -> int {
	if !bench_load(state_path) do return 1
	_, _ = bench_settle(600)
	views := [2]string{"home", "chat"}
	for v in views {
		// Synthetic states have t-bench-0; a copied real state opens its most recent thread.
		if v == "chat" && !bench_select_thread("t-bench-0") && g_app.agent_count > 0 do select_agent(&g_app, 0)
		_, _ = bench_settle(600)
		want := 0
		costs := make([dynamic]f64, 0, 120)
		for _ in 0 ..< 120 {
			ms, more := bench_frame(nil)
			append(&costs, ms)
			if more do want += 1
		}
		fmt.printf(`{{"case":"idle","view":"%s","frames":120,"frames_wanting_more":%d,"frame_p50_ms":%.3f,"frame_p95_ms":%.3f}}` + "\n",
			v, want, pct(costs[:], 0.5), pct(costs[:], 0.95))
		delete(costs)
	}
	return 0
}

// ── long thread (A11) ────────────────────────────────────────────────────────
@(private = "file")
bench_long :: proc(state_path: string) -> int {
	if !bench_load(state_path) do return 1
	_ = bench_select_thread("t-bench-0")
	_, _ = bench_settle(600)

	opens := make([dynamic]f64, 0, 5)
	open_first := make([dynamic]f64, 0, 5)
	switches := make([dynamic]f64, 0, 10)
	scroll := make([dynamic]f64, 0, 100)
	defer { delete(opens); delete(open_first); delete(switches); delete(scroll) }
	cold_ms: f64 = -1
	hover_ms: f64
	for rep in 0 ..< 5 {
		// Open: select the long thread, first frame + frames until settled.
		_ = bench_select_thread("t-bench-5")
		first, more := bench_frame(nil)
		total := first
		if more {
			rest, _ := bench_settle(600)
			total += rest
		}
		if rep == 0 do cold_ms = total
		append(&opens, total)
		append(&open_first, first)
		// The pointer comes to the chat before the wheel turns. The first message it meets shows its
		// buttons, whose icons and letters are drawn for the first time: a cost of the first hover, told
		// apart from scrolling (main.odin: a wheel hovers what it brings under the pointer).
		for i in 0 ..= 10 {
			ev := [1]Event{Event{kind = .Mouse_Move, x = BENCH_W * 0.62, y = BENCH_H * (0.3 + 0.02 * f32(i))}}
			ms, _ := bench_frame(ev[:])
			hover_ms = max(hover_ms, ms)
		}
		_, _ = bench_settle(600)
		// Scroll: 20 wheel events toward the top, one per frame.
		for _ in 0 ..< 20 {
			ev := [1]Event{Event{kind = .Scroll, x = BENCH_W * 0.62, y = BENCH_H * 0.5, dy = 40}}
			ms, _ := bench_frame(ev[:])
			append(&scroll, ms)
		}
		_, _ = bench_settle(600)
		// Switch back to a short thread and settle.
		_ = bench_select_thread("t-bench-0")
		f2, m2 := bench_frame(nil)
		if m2 {
			r2, _ := bench_settle(600)
			f2 += r2
		}
		append(&switches, f2)
	}
	over := 0
	for v in scroll do if v > 1000.0 / 120.0 do over += 1
	fmt.printf(
		`{{"case":"long","messages":%d,"open_cold_ms":%.2f,"open_warm_p50_ms":%.2f,"open_first_frame_p50_ms":%.2f,"scroll_frames":%d,"scroll_p50_ms":%.3f,"scroll_p95_ms":%.3f,"scroll_max_ms":%.3f,"scroll_over_8ms":%d,"hover_max_ms":%.3f,"switch_back_p50_ms":%.2f,"footprint_mb":%.1f}}` + "\n",
		g_app.client.state.threads[store_find_thread(&g_app.client.state, "t-bench-5")].messages != nil ? len(g_app.client.state.threads[store_find_thread(&g_app.client.state, "t-bench-5")].messages) : 0,
		cold_ms, pct(opens[1:], 0.5), pct(open_first[:], 0.5), len(scroll), pct(scroll[:], 0.5), pct(scroll[:], 0.95), pct(scroll[:], 1.0), over, hover_ms, pct(switches[:], 0.5), diri_os_footprint_mb(),
	)
	return 0
}

// ── new thread (A3) ──────────────────────────────────────────────────────────
@(private = "file")
bench_newthread :: proc(state_path: string) -> int {
	if !bench_load(state_path) do return 1
	firsts := make([dynamic]f64, 0, 10)
	settled := make([dynamic]f64, 0, 10)
	defer { delete(firsts); delete(settled) }
	focused := 0
	for _ in 0 ..< 10 {
		_ = bench_select_thread("t-bench-0")
		_, _ = bench_settle(600)
		ev := [1]Event{key_event(.N, MOD_CMD)}
		first, more := bench_frame(ev[:])
		total := first
		if more {
			r, _ := bench_settle(600)
			total += r
		}
		if g_app.active_agent < 0 && g_app.beh.focused_id == ID_COMPOSER_INPUT do focused += 1
		append(&firsts, first)
		append(&settled, total)
	}
	fmt.printf(`{{"case":"newthread","runs":10,"composer_focused":%d,"first_frame_p50_ms":%.3f,"settled_p50_ms":%.2f,"settled_max_ms":%.2f}}` + "\n",
		focused, pct(firsts[:], 0.5), pct(settled[:], 0.5), pct(settled[:], 1.0))
	return 0
}

// ── typing under 5 streams (A8) ──────────────────────────────────────────────
// Each stream gets ~4 characters per token at 80 tokens/s, applied through the client's own
// `delta` path (daemon_client_apply_line), so caches invalidate exactly as with a live daemon.
// A keystroke lands every 30 frames (250 ms at 120 Hz); its value is the CPU time of the frame
// that consumes it. Display wait (up to one refresh) and GPU/compositor time are not included.
@(private = "file")
bench_typing :: proc(state_path: string) -> int {
	if !bench_load(state_path) do return 1
	_ = bench_select_thread("t-bench-10")
	_, _ = bench_settle(600)
	words := [?]string{"the ", "ledger ", "invoice ", "returns ", "a ", "total ", "`sum()` ", "for ", "each ", "line.\n\n"}
	key_ms := make([dynamic]f64, 0, 60)
	all_ms := make([dynamic]f64, 0, 2000)
	defer { delete(key_ms); delete(all_ms) }
	acc: f64
	wi := 0
	frame := 0
	probes := "abcdefghijklmnopqrstuvwxyz"
	for len(key_ms) < 60 {
		// 80 tok/s per stream at 120 frames/s: 2 tokens every 3 frames.
		acc += 80.0 / 120.0
		for acc >= 1 {
			acc -= 1
			for s in 0 ..< 5 {
				tid := fmt.tprintf("t-bench-%d", 10 + s)
				line := fmt.tprintf(`{{"ev":"delta","thread_id":"%s","msg_idx":3,"text":"%s"}}`, tid, words[wi % len(words)])
				_ = daemon_client_apply_line(&g_app.client, line)
				wi += 1
			}
		}
		frame += 1
		if frame % 30 == 0 {
			p := len(key_ms) % len(probes)
			ev := [1]Event{text_event(probes[p:p + 1])}
			ms, _ := bench_frame(ev[:])
			append(&key_ms, ms)
			append(&all_ms, ms)
			if len(key_ms) % 20 == 0 {
				// Clear the composer like the harness does (Cmd+A, Backspace), untimed.
				clr := [2]Event{key_event(.A, MOD_CMD), key_event(.Backspace)}
				_, _ = bench_frame(clr[:])
			}
		} else {
			ms, _ := bench_frame(nil)
			append(&all_ms, ms)
		}
	}
	th := &g_app.client.state.threads[store_find_thread(&g_app.client.state, "t-bench-10")]
	fmt.printf(
		`{{"case":"typing","keystrokes":%d,"key_frame_p50_ms":%.3f,"key_frame_p95_ms":%.3f,"key_frame_max_ms":%.3f,"stream_frame_p50_ms":%.3f,"stream_frame_p95_ms":%.3f,"stream_frame_p99_ms":%.3f,"streamed_chars_per_thread":%d,"footprint_mb":%.1f}}` + "\n",
		len(key_ms), pct(key_ms[:], 0.5), pct(key_ms[:], 0.95), pct(key_ms[:], 1.0), pct(all_ms[:], 0.5), pct(all_ms[:], 0.95), pct(all_ms[:], 0.99), len(th.messages[3].text), diri_os_footprint_mb(),
	)
	return 0
}

// A message being written, at four lengths: the frame that shows it, and the frame after a key.
// The message box is laid out on every frame, whatever caused the frame.
@(private = "file")
bench_draft :: proc(state_path: string) -> int {
	if !bench_load(state_path) do return 1
	_ = bench_select_thread("t-bench-0")
	_, _ = bench_settle(600)
	SRC :: "please look at the failing invoice tests, find out why the ledger total is off by one cent and fix it without touching the public api; "
	for want in ([]int{100, 300, 1000, 4000, 60_000}) {
		f := &g_app.composer_field
		f.len = 0
		for f.len < want {
			n := copy(f.buf[f.len:want], SRC)
			f.len += n
		}
		f.cursor, f.sel_anchor, f.cursor_active = f.len, f.len, true
		_, _ = bench_settle(600)
		hold: [120]f64
		for i in 0 ..< 120 { hold[i], _ = bench_frame(nil) }
		keys: [60]f64
		for i in 0 ..< 60 {
			f.len = min(f.len, len(f.buf) - 64)
			ev := [1]Event{text_event("x")}
			keys[i], _ = bench_frame(ev[:])
			_, _ = bench_frame(nil)
		}
		fmt.printf(`{{"case":"draft","chars":%d,"still_p50_ms":%.3f,"still_p95_ms":%.3f,"key_p50_ms":%.3f,"key_p95_ms":%.3f,"key_max_ms":%.3f}}` + "\n",
			want, pct(hold[:], 0.5), pct(hold[:], 0.95), pct(keys[:], 0.5), pct(keys[:], 0.95), pct(keys[:], 1.0))
	}
	return 0
}

// ── a long reply still streaming: one frame per delta ───────────────────────
@(private = "file")
bench_reply :: proc(state_path: string) -> int {
	if !bench_load(state_path) do return 1
	_ = bench_select_thread("t-bench-0")
	_, _ = bench_settle(600)
	ti := store_find_thread(&g_app.client.state, "t-bench-0")
	if ti < 0 do return 1
	g_app.client.state.threads[ti].running = true
	mi := len(g_app.client.state.threads[ti].messages) - 1
	PART :: `The ledger rounds **each line** before adding them up, so ` + "`sum_lines()`" + ` is off by a cent on long invoices.\n\n- keep cents as integers\n- round once, at the end\n\n` + "```odin\\ntotal := 0\\nfor l in lines {\\n\\ttotal += l.cents\\n}\\n```" + `\n\n`
	size := 0
	for want in ([]int{2_000, 20_000, 90_000, 400_000}) {
		for size < want {
			line := fmt.tprintf(`{{"ev":"delta","thread_id":"t-bench-0","msg_idx":%d,"text":"%s"}}`, mi, PART)
			if !daemon_client_apply_line(&g_app.client, line) do return 1
			size = len(g_app.client.state.threads[ti].messages[mi].text)
			free_all(context.temp_allocator)
		}
		_, _ = bench_settle(600)
		ms: [120]f64
		for i in 0 ..< len(ms) {
			_ = daemon_client_apply_line(&g_app.client, fmt.tprintf(`{{"ev":"delta","thread_id":"t-bench-0","msg_idx":%d,"text":"word "}}`, mi))
			ms[i], _ = bench_frame(nil)
			free_all(context.temp_allocator)
		}
		fmt.printf(`{{"case":"reply","kb":%d,"frame_p50_ms":%.3f,"frame_p95_ms":%.3f,"max_ms":%.3f}}` + "\n", size / 1000, pct(ms[:], 0.5), pct(ms[:], 0.95), pct(ms[:], 1.0))
	}
	return 0
}

// ── opening each chat: its first frame, never seen and seen before ──────────
@(private = "file")
bench_open :: proc(state_path, rounds_s: string) -> int {
	if !bench_load(state_path) do return 1
	diri_os_headless_images_async()
	_, _ = bench_settle(600)
	if rounds_s == "warm" { // as width_warm.odin leaves things a moment after launch
		t0 := time.tick_now()
		n := 0
		g_ww_glyphs = true
		for &t in g_app.client.state.threads do for &m in t.messages do n += width_warm_text(m.text, m.from_user, size_metrics(g_app.size_tier).body_pt)
		fmt.printf(`{{"case":"open","warmed_words":%d,"ms":%.0f}}` + "\n", n, time.duration_milliseconds(time.tick_since(t0)))
	}
	for round in 0 ..< max(2, bench_atoi(rounds_s)) {
		ms := make([dynamic]f64, 0, 256)
		defer delete(ms)
		worst, worst_ai := 0.0, 0
		for ai in 0 ..< g_app.agent_count {
			if row_kind(&g_app.agents[ai]) != .Chat do continue
			select_agent(&g_app, ai)
			d, _ := bench_frame(nil)
			append(&ms, d)
			if d > worst do worst, worst_ai = d, ai
			_, _ = bench_settle(600)
			free_all(context.temp_allocator)
		}
		if len(ms) == 0 do return 1
		st := g_app.client.state.threads[max(0, store_find_thread(&g_app.client.state, agent_id(&g_app.agents[worst_ai])))]
		bytes := 0
		for m in st.messages do bytes += len(m.text)
		fmt.printf(`{{"case":"open","round":"%s","chats":%d,"p50_ms":%.2f,"p95_ms":%.2f,"max_ms":%.2f,"max_chat_messages":%d,"max_chat_kb":%d}}` + "\n",
			round == 0 ? "first" : "again", len(ms), pct(ms[:], 0.5), pct(ms[:], 0.95), pct(ms[:], 1.0), len(st.messages), bytes / 1000)
	}
	return 0
}

// ── memory (A5 / A10) ────────────────────────────────────────────────────────
@(private = "file")
bench_memory :: proc(state_path: string) -> int {
	if !bench_load(state_path) do return 1
	_ = bench_select_thread("t-bench-0")
	_, _ = bench_settle(600)
	// Visit every thread once, as a user going through the sidebar would.
	for ai in 0 ..< g_app.agent_count {
		select_agent(&g_app, ai)
		_, _ = bench_settle(600)
	}
	_ = bench_select_thread("t-bench-0")
	_, _ = bench_settle(600)
	fmt.printf(`{{"case":"memory","threads":%d,"footprint_mb":%.2f}}` + "\n", len(g_app.client.state.threads), diri_os_footprint_mb())
	return 0
}

// ── terminal throughput ──────────────────────────────────────────────────────
// Same payloads, screen and read size as Diri 1.0's core_v2_bench: 120x80, each payload
// repeated to >= 64 MiB and fed in 64 KiB reads, median of 5 runs.
@(private = "file")
bench_vt :: proc(dir: string) -> int {
	names := [?]string{"ascii", "unicode", "unique_unicode", "csi", "images", "long_escape_codes"}
	READ :: 64 << 10
	MIN_BYTES :: 64 << 20
	for name in names {
		path := fmt.aprintf("%s/%s.bin", dir, name)
		defer delete(path)
		data, err := os.read_entire_file_from_path(path, context.allocator)
		if err != nil {
			fmt.printf(`{{"case":"vt","workload":"%s","error":"missing payload"}}` + "\n", name)
			continue
		}
		defer delete(data)
		reps := max(1, (MIN_BYTES + len(data) - 1) / len(data))
		runs := make([dynamic]f64, 0, 5)
		defer delete(runs)
		for _ in 0 ..< 5 {
			ts := term_session_create(120, 80)
			t0 := time.tick_now()
			fed := 0
			for _ in 0 ..< reps {
				off := 0
				for off < len(data) {
					n := min(READ, len(data) - off)
					term_feed(ts, data[off:off + n])
					off += n
					fed += n
				}
			}
			secs := time.duration_seconds(time.tick_since(t0))
			append(&runs, f64(fed) / (1024 * 1024) / secs)
			term_session_destroy(ts)
		}
		fmt.printf(`{{"case":"vt","workload":"%s","mb_s_p50":%.0f,"mb_s_min":%.0f,"mb_s_max":%.0f}}` + "\n",
			name, pct(runs[:], 0.5), pct(runs[:], 0), pct(runs[:], 1))
	}
	return 0
}

// ── first word (A4) against a private daemon ─────────────────────────────────
// The script starts `diri-odin --daemon --sock <s> --state <copy>` with a PATH whose `claude`
// is either a fake (prints the reply at once) or the real CLI pointed at a local replay server.
// Ten new threads; value = send -> first frame whose thread holds LEDGERMARK.
@(private = "file")
bench_firstword :: proc(state_path, sock: string) -> int {
	if len(sock) == 0 {
		fmt.eprintln("bench firstword: --sock required")
		return 2
	}
	if !diri_os_headless_init(2.0, 1.0) do return 1
	g_bench.quads = diri_os_headless_quad_buf(&g_bench.qcap)
	app_init()
	perf_init(replay = true)
	daemon_client_init(&g_app.client, sock, state_path, "/dev/null")
	if !daemon_client_try_connect_fast(&g_app.client, 200) || !daemon_client_wait_initial_state(&g_app.client, 3000) {
		fmt.eprintln("bench firstword: no daemon")
		return 1
	}
	g_app.onboarding.active = false
	_, _ = bench_settle(600)
	totals := make([dynamic]f64, 0, 10)
	state_ev := make([dynamic]f64, 0, 10)
	defer { delete(totals); delete(state_ev) }
	timeouts := 0
	for rep in 0 ..< 10 {
		roster0 := g_app.client.roster_version
		threads0 := len(g_app.client.state.threads)
		prompt := fmt.aprintf("replay:first-word %d", rep)
		defer delete(prompt)
		t0 := time.tick_now()
		_ = daemon_client_send_prompt(&g_app.client, "", 0, "claude-opus-5-5", prompt, "")
		got_state: f64 = -1
		done := false
		for !done {
			if time.duration_seconds(time.tick_since(t0)) > 30 { timeouts += 1; break }
			fds := [1]i32{g_app.client.fd.? or_else -1}
			ready := [1]u8{0}
			_ = diri_fd_poll(raw_data(fds[:]), 1, 5, raw_data(ready[:]))
			_, _ = bench_frame(nil) // app_frame drains the socket itself
			if got_state < 0 && g_app.client.roster_version != roster0 {
				got_state = time.duration_milliseconds(time.tick_since(t0))
			}
			if len(g_app.client.state.threads) > threads0 { // the new thread is inserted at the front
				th := &g_app.client.state.threads[0]
				for &m in th.messages {
					if !m.from_user && strings.contains(m.text, "LEDGERMARK") { done = true; break }
				}
			}
		}
		if done {
			append(&totals, time.duration_milliseconds(time.tick_since(t0)))
			append(&state_ev, got_state)
		}
		// Let the turn finish before the next one.
		for _ in 0 ..< 200 {
			_, _ = bench_frame(nil)
			if len(g_app.client.state.threads) > 0 && !g_app.client.state.threads[0].running do break
			diri_sleep_ms(5)
		}
	}
	fmt.printf(`{{"case":"firstword","runs":%d,"timeouts":%d,"first_word_p50_ms":%.1f,"first_word_min_ms":%.1f,"first_word_max_ms":%.1f,"state_echo_p50_ms":%.1f}}` + "\n",
		len(totals), timeouts, pct(totals[:], 0.5), pct(totals[:], 0), pct(totals[:], 1), pct(state_ev[:], 0.5))
	return 0
}

// ── memory attribution ───────────────────────────────────────────────────────
// Runs, on this thread, the read-only jobs the app starts after its first frame and every 60 s
// (usage scan of ~/.claude etc. transcripts, price table), printing footprint after each and after
// handing malloc's cached free pages back. Needs the real HOME; it writes nothing.
@(private = "file")
bench_memattr :: proc(state_path: string) -> int {
	if !bench_load(state_path) do return 1
	_ = bench_select_thread("t-bench-0")
	_, _ = bench_settle(600)
	report :: proc(step: string) {
		fmt.printf(`{{"case":"memattr","step":"%s","footprint_mb":%.1f}}` + "\n", step, diri_os_footprint_mb())
	}
	report("first_frame")
	home := os.get_env("HOME", context.allocator)
	defer delete(home)
	t0 := time.tick_now()
	usage_prices_load_cache(&g_usage_prices, fmt.tprintf("%s/.diri-odin/%s", home, USAGE_PRICES_FILE))
	g_usage_price_active = &g_usage_prices
	free_all(context.temp_allocator)
	report("price_table")
	for i in 0 ..< 3 {
		tmp: Usage_Today_Summary
		usage_scan_today(&tmp, 0)
		free_all(context.temp_allocator)
		fmt.printf(`{{"case":"memattr","step":"usage_scan_%d","scan_ms":%.0f,"footprint_mb":%.1f}}` + "\n", i, time.duration_milliseconds(time.tick_since(t0)), diri_os_footprint_mb())
		t0 = time.tick_now()
	}
	{
		// Equivalence on real data: incremental totals vs one full rescan right after.
		a, b: Usage_Today_Summary
		usage_scan_today(&a, 0)
		usage_scan_today_from_home(&b, home, a.day_start_unix)
		free_all(context.temp_allocator)
		fmt.printf(`{{"case":"memattr","step":"equivalence","inc_turns":%d,"full_turns":%d,"inc_cost":%.4f,"full_cost":%.4f}}` + "\n", a.total.turns, b.total.turns, a.total.cost_usd, b.total.cost_usd)
	}
	{
		// A background job whose temp arena grew to 256 MB (64 blocks of 4 MiB), then finished.
		// libc first, for reference: freed large blocks stay in the footprint.
		blocks: [64][]u8
		for &b in blocks {
			b = make([]u8, 4 << 20)
			for i := 0; i < len(b); i += 4096 do b[i] = 1
		}
		for b in blocks do delete(b)
		fmt.printf(`{{"case":"memattr","step":"libc_256mb_freed","footprint_mb":%.1f}}` + "\n", diri_os_footprint_mb())
		g_bench_bg_done = false
		before := diri_os_footprint_mb()
		diri_os_dispatch_async_bg(bench_bg_arena_work, nil, nil)
		for !g_bench_bg_done do diri_sleep_ms(5)
		diri_sleep_ms(50)
		fmt.printf(`{{"case":"memattr","step":"bg_arena_256mb_released","peak_mb":%.1f,"before_mb":%.1f,"after_mb":%.1f}}` + "\n", g_bench_bg_peak, before, diri_os_footprint_mb())
	}
	return 0
}

@(private = "file")
bench_usage :: proc(dir: string) -> int {
	home := os.get_env("HOME", context.allocator)
	if len(home) == 0 || len(dir) == 0 do return 1
	g_usage_cp_path = fmt.aprintf("%s/usage-scan.bin", dir)
	_ = os.remove(g_usage_cp_path)
	usage_prices_load_cache(&g_usage_prices, usage_prices_cache_path(home))
	g_usage_price_active = &g_usage_prices
	now := time.to_unix_seconds(time.now())
	day := diri_os_local_day_start_unix() when ODIN_OS == .Darwin else now - now % 86400
	run :: proc(step, home: string, day: i64) {
		usage_inc_reset(&g_usage_inc) // a new process knows nothing
		s, full: Usage_Today_Summary
		t0 := time.tick_now()
		usage_scan_today_incremental(&s, home, day)
		ms := time.duration_milliseconds(time.tick_since(t0))
		mb := diri_os_footprint_mb()
		same := "null"
		if step != "launch" {
			usage_scan_today_from_home(&full, home, day)
			same = usage_summary_same(&s, &full) ? "true" : "false"
		}
		kept, _ := os.read_entire_file_from_path(g_usage_cp_path, context.temp_allocator)
		turns := 0
		for d in s.days do for b in d.by_provider do turns += b.turns
		fmt.printf(`{{"case":"usage","step":"%s","ms":%.1f,"turns":%d,"models":%d,"same_as_full":%s,"file_mb":%.2f,"footprint_mb":%.1f}}` + "\n",
			step, ms, turns, s.model_count, same, f64(len(kept)) / 1e6, mb)
		free_all(context.temp_allocator)
	}
	run("first", home, day)
	for _ in 0 ..< 5 do run("launch", home, day)
	run("launch_checked", home, day)
	for i in 1 ..= USAGE_HISTORY_DAYS do run("next_day", home, day + i64(i) * 86400)
	return 0
}

@(private = "file")
g_bench_bg_done: bool
@(private = "file")
g_bench_bg_peak: f32

@(private = "file")
bench_bg_arena_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	for _ in 0 ..< 64 {
		b := make([]u8, 4 << 20, context.temp_allocator)
		for i := 0; i < len(b); i += 4096 do b[i] = 1
	}
	g_bench_bg_peak = diri_os_footprint_mb()
	g_bench_bg_done = true // the trampoline releases this thread's arena right after we return
}

// ── cat: real PTY output through the app's frame loop ────────────────────────
// A terminal tab running `/bin/cat <file>` is selected and frames run on a 120 Hz grid: each
// frame is app_frame (poll + parse + draw), then the main run loop is serviced until the next
// deadline, as the window's run loop does between vsyncs (PTY watch sources run there).
// Value: spawn -> cat exited and every byte parsed. Also the worst frame and input-path gaps.
@(private = "file")
bench_cat :: proc(state_path, file: string) -> int {
	if !bench_load(state_path) do return 1
	fi, ferr := os.stat(file, context.temp_allocator)
	if ferr != nil {
		fmt.eprintln("bench cat: --dir must name the file to cat")
		return 2
	}
	slot := -1
	for i in 0 ..< MAX_TERM_SESSIONS {
		if g_app.terms[i] == nil {slot = i; break}
	}
	idx := alloc_agent_at_front(&g_app)
	if slot < 0 || idx < 0 do return 1
	ts := term_session_create(160, 50, g_app.dark_mode) // Diri 1.0's catbench size
	g_app.terms[slot] = ts
	a := &g_app.agents[idx]
	a^ = Agent_Thread{data = Terminal_Data{slot = slot}, group = -1}
	id := fmt.bprintf(a.id_buf[:], "term-bench")
	a.id_len = len(id)
	select_agent(&g_app, idx)
	_, _ = bench_settle(30)

	cpath := strings.clone_to_cstring(file, context.temp_allocator)
	argv := []cstring{"/bin/cat", cpath, nil}
	pid, mfd: i32 = -1, -1
	t0 := time.tick_now()
	if diri_pty_spawn(raw_data(argv), "/", 160, 50, &pid, &mfd) != 0 do return 1
	ts.master_fd = mfd
	ts.pid = pid
	diri_os_watch_extra_fd(mfd)
	FRAME :: 1.0 / 120.0
	frames := 0
	worst := 0.0
	gaps := make([dynamic]f64, 0, 4096)
	defer delete(gaps)
	closed := false
	exit_s := 0.0
	for frames < 120 * 60 {
		ms, _ := bench_frame(nil)
		worst = max(worst, ms)
		append(&gaps, ms)
		frames += 1
		if g_app.terms[slot] == ts && ts.exited && exit_s == 0 do exit_s = time.duration_seconds(time.tick_since(t0))
		if g_app.terms[slot] != ts {closed = true; break} // the tab closed itself once everything was parsed (term_end.odin)
		if ts.master_fd < 0 do break // EOF taken: every byte parsed
		left := FRAME - ms / 1000
		if left > 0 do diri_os_headless_run_loop(left)
	}
	secs := time.duration_seconds(time.tick_since(t0))
	mb := f64(fi.size) / (1024 * 1024)
	fmt.printf(`{{"case":"cat","mb":%.1f,"secs":%.3f,"mb_s":%.0f,"cat_exit_s":%.3f,"frames":%d,"frame_ms_p50":%.2f,"frame_ms_p95":%.2f,"frame_ms_max":%.2f,"done":%v}}` + "\n",
		mb, secs, mb / secs, exit_s, frames, pct(gaps[:], 0.5), pct(gaps[:], 0.95), worst, closed || ts.master_fd < 0)
	return 0
}

// ── soak: wall-clock run of the frame loop with the main run loop serviced ────
// Frames on a 120 Hz grid for --hold seconds (deferred jobs, timers and background work all
// run as in the app). Reports frames that asked for more and the process CPU time. Combine with
// MallocStackLogging=1 and `leaks` to attribute memory.
@(private = "file")
bench_soak :: proc(state_path, secs_s: string) -> int {
	if !bench_load(state_path) do return 1
	secs := max(1, bench_atoi(secs_s))
	// Startup work (deferred jobs, first scans) settles for 10 s; wakes are counted after that.
	SETTLE :: 10.0
	t0 := time.tick_now()
	frames, want := 0, 0
	r0, a0: i32 = -1, -1
	for time.duration_seconds(time.tick_since(t0)) < f64(secs) {
		if r0 < 0 && time.duration_seconds(time.tick_since(t0)) >= SETTLE {
			diri_os_wake_counts(&r0, &a0)
			frames, want = 0, 0
		}
		ms, more := bench_frame(nil)
		frames += 1
		if more do want += 1
		free_all(context.temp_allocator)
		left := 1.0 / 120.0 - ms / 1000
		if left > 0 do diri_os_headless_run_loop(left)
	}
	r1, a1: i32
	diri_os_wake_counts(&r1, &a1)
	win := f64(secs) - SETTLE
	fmt.printf(`{{"case":"soak","secs":%d,"frames":%d,"frames_wanting_more":%d,"render_requests_per_s":%.2f,"timed_wakes_per_s":%.2f,"footprint_mb":%.1f}}` + "\n",
		secs, frames, want, f64(r1 - max(r0, 0)) / win, f64(a1 - max(a0, 0)) / win, diri_os_footprint_mb())
	return 0
}

@(private = "file")
bench_atoi :: proc(s: string) -> int {
	v, _ := strconv.parse_int(s)
	return v
}

// `--bench catd --dir <abs file>`: the app's real terminal path since terminals moved to the
// daemon. The daemon's terminal service (dterm_daemon.odin, here on its thread in this process)
// owns the PTY running `/bin/cat <file>`, parses it and forwards the bytes; the app's pane is
// attached through dterm_client_attach with the platform watch on its socket, selected, and
// drawn by app_frame on a 120 Hz grid with the main run loop serviced in between (as bench_cat).
// Value: spawn -> the pane has parsed the daemon's Exit frame, which follows every output byte.


@(private = "file")
bench_cat_daemon :: proc(state_path, file: string) -> int {
	if !bench_load(state_path) do return 1
	fi, ferr := os.stat(file, context.temp_allocator)
	if ferr != nil {
		fmt.eprintln("bench catd: --dir must name the file to cat")
		return 2
	}
	sock := fmt.aprintf("/tmp/diri-catd-%d.sock", diri_getpid())
	argv := []cstring{"/bin/cat", strings.clone_to_cstring(file), nil}
	g_dterm_test_argv = argv
	if !dterm_service_start(sock, "") do return 1
	defer dterm_service_stop(true)

	slot := -1
	for i in 0 ..< MAX_TERM_SESSIONS {
		if g_app.terms[i] == nil {slot = i; break}
	}
	idx := alloc_agent_at_front(&g_app)
	if slot < 0 || idx < 0 do return 1
	ts := term_session_create(160, 50, g_app.dark_mode)
	a := &g_app.agents[idx]
	a^ = Agent_Thread{data = Terminal_Data{slot = slot}, group = -1}
	id := fmt.bprintf(a.id_buf[:], "term-bench")
	a.id_len = len(id)

	g_term_end_hold = true // keep the pane after cat exits, to check its final screen
	t0 := time.tick_now()
	if !dterm_client_attach(ts, dterm_sock_path(sock), "catd", .Shell, "", "", "") do return 1
	g_app.terms[slot] = ts
	select_agent(&g_app, idx)

	FRAME :: 1.0 / 120.0
	frames := 0
	worst := 0.0
	gaps := make([dynamic]f64, 0, 4096)
	defer delete(gaps)
	done := false
	for frames < 120 * 60 {
		ms, _ := bench_frame(nil)
		worst = max(worst, ms)
		append(&gaps, ms)
		frames += 1
		if g_app.terms[slot] != ts || ts.exited {done = true; break} // Exit follows the last byte
		left := FRAME - ms / 1000
		if left > 0 do diri_os_headless_run_loop(left)
	}
	secs := time.duration_seconds(time.tick_since(t0))
	mb := f64(fi.size) / (1024 * 1024)
	// The file's last line must be on the pane's screen (the daemon may have replaced held-back
	// output with a snapshot; either way the final grid has to be right).
	end_ok := g_app.terms[slot] == ts && strings.contains(dterm_plain_text(ts, context.temp_allocator), "__BIGLOG_END__")
	fmt.printf(`{{"case":"catd","mb":%.1f,"secs":%.3f,"mb_s":%.0f,"frames":%d,"frame_ms_p50":%.2f,"frame_ms_p95":%.2f,"frame_ms_max":%.2f,"done":%v,"last_line_on_screen":%v,"snapshots":%d}}` + "\n",
		mb, secs, mb / secs, frames, pct(gaps[:], 0.5), pct(gaps[:], 0.95), worst, done, end_ok, g_bench_snapshots)
	return 0
}

// `--bench stream [--secs N]`: what the app renders while agents stream. Two threads get 40 tokens
// a second each for N seconds (default 5) while (1) a thread that is not streaming is shown and
// (2) one of the streaming threads is shown. Frames follow the window's rules (platform_macos.m):
// a frame when something on screen changed (coalesced to 60 Hz) or when the last frame asked for
// animation, at the rate it asked for. Reports frames per second and CPU per second of frames.
@(private = "file")
bench_stream :: proc(state_path, secs_s: string) -> int {
	if !bench_load(state_path) do return 1
	secs := f64(max(1, bench_atoi(secs_s if len(secs_s) > 0 else "5")))
	words := [?]string{"the ", "ledger ", "invoice ", "returns ", "a ", "total ", "`sum()` ", "for ", "each ", "line.\n\n"}
	for view in ([?]string{"t-bench-12", "t-bench-10"}) {
		_ = bench_select_thread(view)
		_, _ = bench_settle(600)
		TICK :: 1000.0 / 120.0
		frames, anim_frames, data_frames := 0, 0, 0
		cpu := 0.0
		last_frame := -1000.0
		want_anim := false
		anim_fps: i32 = 0
		pending := false
		acc := 0.0
		wi := 0
		for t := 0.0; t < secs * 1000; t += TICK {
			acc += 40.0 * TICK / 1000.0
			for acc >= 1 {
				acc -= 1
				for s in 0 ..< 2 {
					tid := fmt.tprintf("t-bench-%d", 10 + s)
					line := fmt.tprintf(`{{"ev":"delta","thread_id":"%s","msg_idx":3,"text":"%s"}}`, tid, words[wi % len(words)])
					if daemon_client_apply_line(&g_app.client, line) && (!g_app.client.last_line_delta || app_thread_on_screen(tid)) do pending = true // as app_daemon_pump
					wi += 1
				}
			}
			since := t - last_frame
			data := pending && since >= 1000.0 / 60.0 - 0.5
			anim := want_anim && (anim_fps >= 120 || since >= 1000.0 / f64(max(anim_fps, 1)) - TICK * 0.5)
			if !data && !anim do continue
			if data do data_frames += 1
			else do anim_frames += 1
			pending = false
			ms, more := bench_frame(nil)
			free_all(context.temp_allocator)
			cpu += ms
			frames += 1
			last_frame = t
			want_anim = more
			anim_fps = diri_os_anim_fps()
		}
		fmt.printf(`{{"case":"stream","view":"%s","fps":%.1f,"data_fps":%.1f,"anim_fps":%.1f,"last_anim_rate":%d,"frame_cpu_ms_per_s":%.1f}}` + "\n",
			view == "t-bench-12" ? "other thread" : "streaming thread", f64(frames) / secs, f64(data_frames) / secs, f64(anim_frames) / secs, want_anim ? anim_fps : 0, cpu / secs)
	}
	return 0
}

// `--bench working`: two agents running (working marks in the sidebar), neither on screen, no
// output. Frames the window draws per second over 3 s, with the marks drawn by frames (as without
// a window) and with Core Animation running them (ca_marks.odin, hosting forced headless).
@(private = "file")
bench_working :: proc(state_path: string) -> int {
	if !bench_load(state_path) do return 1
	_ = bench_select_thread("t-bench-0") // idle thread on screen
	set_running :: proc() {
		for ai in 0 ..< g_app.agent_count {
			id := agent_id(&g_app.agents[ai])
			if id == "t-bench-10" || id == "t-bench-11" do g_app.agents[ai].turn = .Working
		}
	}
	for host in ([?]bool{false, true}) {
		g_ca_marks_force = host
		set_running()
		_, _ = bench_settle(600)
		TICK :: 1000.0 / 120.0
		frames := 0
		cpu := 0.0
		last := -1000.0
		want, fps := true, i32(120)
		for t := 0.0; t < 3000; t += TICK {
			if !want do continue
			if fps < 120 && t - last < 1000.0 / f64(fps) - TICK * 0.5 do continue
			set_running()
			ms, more := bench_frame(nil)
			free_all(context.temp_allocator)
			cpu += ms
			frames += 1
			last = t
			want, fps = more, diri_os_anim_fps()
		}
		fmt.printf(`{{"case":"working","marks_by":"%s","marks":%d,"hosted":%d,"unhosted":%d,"fps":%.1f,"frame_cpu_ms_per_s":%.2f}}` + "\n",
			host ? "core animation" : "frames", g_ca_mark_count, g_ca_mark_hosted_last, g_ca_marks_unhosted, f64(frames) / 3, cpu / 3)
	}
	g_ca_marks_force = false
	return 0
}

// `--bench partial`: what a partial redraw would save while text streams into the shown thread.
// CPU: app_frame builds the whole window's draw list either way (it is immediate mode), so the
// CPU cost of a frame is what bench_frame measures. GPU: the same frame's quads drawn into a
// 2x target the size of the bench window, whole vs only a scissor over the streaming reply
// (the bottom 320 pt of the chat column).
@(private = "file")
bench_partial :: proc(state_path: string) -> int {
	if !bench_load(state_path) do return 1
	_ = bench_select_thread("t-bench-10")
	_, _ = bench_settle(600)
	cpu := make([dynamic]f64, 0, 120)
	defer delete(cpu)
	for i in 0 ..< 120 {
		line := fmt.tprintf(`{{"ev":"delta","thread_id":"t-bench-10","msg_idx":3,"text":"word%d "}}`, i)
		_ = daemon_client_apply_line(&g_app.client, line)
		ms, _ := bench_frame(nil)
		append(&cpu, ms)
	}
	full := diri_os_headless_gpu_ms(g_bench.qc, BENCH_W, BENCH_H, 0, 0, 0, 0, 41)
	part := diri_os_headless_gpu_ms(g_bench.qc, BENCH_W, BENCH_H, BENCH_W * 0.3, BENCH_H - 320, BENCH_W * 0.6, 320, 41)
	fmt.printf(`{{"case":"partial","quads":%d,"frame_cpu_ms_p50":%.3f,"gpu_full_ms":%.3f,"gpu_scissor_ms":%.3f}}` + "\n", g_bench.qc, pct(cpu[:], 0.5), full, part)
	return 0
}

// ── canvas (canvas.odin) ─────────────────────────────────────────────────────
// 46 threads in 7 projects (make_states.py canvas.json) plus 4 terminals with output. Times are
// app_frame CPU per frame, as everywhere in this file.

@(private = "file")
bench_canvas_shot :: proc(prefix, name: string) {
	if len(prefix) == 0 do return
	path := fmt.tprintf("%s-%s.png", prefix, name)
	_ = diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), g_bench.qc, BENCH_W, BENCH_H, raw_data(g_bench.bg[:]))
}

@(private = "file")
bench_canvas_term :: proc(group: int, title: string, out: string) {
	slot := -1
	for i in 0 ..< MAX_TERM_SESSIONS {
		if g_app.terms[i] == nil {slot = i; break}
	}
	idx := alloc_agent_at_front(&g_app)
	if slot < 0 || idx < 0 do return
	ts := term_session_create(110, 34, g_app.dark_mode)
	g_app.terms[slot] = ts
	term_feed(ts, transmute([]u8)out)
	a := &g_app.agents[idx]
	a^ = Agent_Thread{data = Terminal_Data{slot = slot}, group = group}
	a.id_len = len(fmt.bprintf(a.id_buf[:], "term-canvas-%d", slot))
	a.title_len = copy(a.title_buf[:], title)
	a.named = true
	a.sort_ts = 1796700500 + i64(slot)
}

@(private = "file")
bench_canvas_agent :: proc(id: string) -> ^Agent_Thread {
	for i in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[i]) == id do return &g_app.agents[i]
	return nil
}

// The canvas fixture: 4 terminals with output, four sessions waiting on you, three unread replies.
@(private = "file")
bench_canvas_setup :: proc() {
	CSI :: "\x1b["
	tests := strings.concatenate({
		"$ go test ./ledger/...\r\n",
		CSI + "32mok  " + CSI + "0m  ledger/total     0.412s\r\n",
		CSI + "32mok  " + CSI + "0m  ledger/tax       0.208s\r\n",
		CSI + "31mFAIL" + CSI + "0m  ledger/rounding  0.031s\r\n",
		"--- FAIL: TestLongInvoice (0.00s)\r\n    total_test.go:88: got 1000.01, want 1000.00\r\n",
		CSI + "31mFAIL" + CSI + "0m\r\n$ ",
	}, context.temp_allocator)
	top := strings.concatenate({
		CSI + "1mPID    COMMAND      %CPU  MEM" + CSI + "0m\r\n",
		"4121   postgres     12.4  412M\r\n4188   api-server    8.1  220M\r\n",
		"5120   worker        3.9  180M\r\n5302   redis-server  1.2   38M\r\n",
	}, context.temp_allocator)
	logs := strings.concatenate({
		CSI + "2m12:04:11" + CSI + "0m GET /v2/search 200 18ms\r\n",
		CSI + "2m12:04:12" + CSI + "0m GET /v2/search " + CSI + "33m429" + CSI + "0m 1ms\r\n",
		CSI + "2m12:04:12" + CSI + "0m POST /orders 201 44ms\r\n",
		CSI + "2m12:04:13" + CSI + "0m GET /orders/88 " + CSI + "31m500" + CSI + "0m 902ms\r\n",
	}, context.temp_allocator)
	bench_canvas_term(0, "go test ./ledger/...", tests)
	bench_canvas_term(3, "top", top)
	bench_canvas_term(0, "api logs", logs)
	bench_canvas_term(4, "zsh", "$ git status\r\nOn branch proration\r\nnothing to commit, working tree clean\r\n$ ")
	// Waiting on you (an approval), and finished replies not yet read.
	for id in ([]string{"t-bench-102", "t-bench-111", "t-bench-125", "t-bench-133"}) {
		if a := bench_canvas_agent(id); a != nil do a.needs_attention = true
	}
	for id in ([]string{"t-bench-104", "t-bench-118", "t-bench-140"}) {
		if a := bench_canvas_agent(id); a != nil do a.unread = .Reply
	}
	g_app.sbg.valid = false
	_ = bench_select_thread("t-bench-100")
	_, _ = bench_settle(600)
}

// A slow zoom out of one session, the camera held on its centre: the frames show whether anything
// on the tile moves other than by the zoom itself.
@(private = "file")
bench_canvas_sweep :: proc(state_path: string) -> int {
	if !bench_load(state_path) do return 1
	prefix := g_bench.png
	g_bench.png = ""
	bench_canvas_setup()
	canvas_request(.Out)
	_, _ = bench_settle(600)
	t := canvas_tile_of(find_agent_idx_by_id(&g_app, "t-bench-100"))
	if t < 0 do return 1
	r := g_canvas.tiles[t].r
	vp := g_canvas.fr.vp
	zs := [?]f32{1.0, 0.7, 0.5, 0.36, 0.28, 0.23, 0.21, 0.19, 0.17, 0.14, 0.11, 0.08}
	for z, i in zs {
		g_canvas.mode = nil
		g_canvas.cam = canvas_cam_centered(r.x + r.w * 0.5, r.y + r.h * 0.5, z, vp)
		_, _ = bench_frame(nil)
		bench_canvas_shot(prefix, fmt.tprintf("sweep-%02d", i))
	}
	// A miniature at zoom 1 next to its session: the closer they match, the less a landing shows.
	if m := canvas_tile_of(find_agent_idx_by_id(&g_app, "t-bench-104")); m >= 0 {
		mr := g_canvas.tiles[m].r
		g_canvas.cam = canvas_cam_on_tile(mr, vp)
		_, _ = bench_frame(nil)
		bench_canvas_shot(prefix, "mini")
		canvas_close()
		_ = bench_select_thread("t-bench-104")
		_, _ = bench_settle(600)
		bench_canvas_shot(prefix, "real")
	}
	fmt.printf(`{{"case":"canvas_sweep","frames":%d}}` + "\n", len(zs))
	return 0
}

// For the GIF: pinch out of a session, throw the plane sideways, click a tile and fly into it.
// Every other frame is shot (60 per second of a 120 Hz display).
@(private = "file")
bench_canvas_tour :: proc(state_path: string) -> int {
	if !bench_load(state_path) do return 1
	prefix := g_bench.png
	g_bench.png = ""
	bench_canvas_setup()
	n := 0
	shoot :: proc(prefix: string, n: ^int) {
		if n^ % 2 == 0 do bench_canvas_shot(prefix, fmt.tprintf("tour-%03d", n^ / 2))
		n^ += 1
	}
	for _ in 0 ..< 16 {_, _ = bench_frame(nil); shoot(prefix, &n)}
	cx, cy := BENCH_W * 0.6, BENCH_H * 0.45
	for i in 0 ..< 44 {
		ev := [1]Event{Event{kind = .Magnify, x = cx, y = cy, dx = -0.035, key = Key_Code(i == 0 ? CANVAS_MAG_BEGAN : 2)}}
		_, _ = bench_frame(ev[:])
		shoot(prefix, &n)
	}
	end := [1]Event{Event{kind = .Magnify, x = cx, y = cy, key = Key_Code(CANVAS_MAG_ENDED)}}
	_, _ = bench_frame(end[:])
	for i := 0; i < 240; i += 1 {
		_, more := bench_frame(nil)
		shoot(prefix, &n)
		if !more do break
	}
	for _ in 0 ..< 20 {_, _ = bench_frame(nil); shoot(prefix, &n)}
	// Grab open water and throw the plane to the left.
	area := g_canvas.fr.area
	gx, gy: f32 = -1, -1
	search: for y := area.y + area.h * 0.55; y < area.y + area.h - 10; y += 9 {
		for x := area.x + area.w * 0.5; x < area.x + area.w - 10; x += 9 {
			if canvas_hit(x, y) < 0 {gx, gy = x, y; break search}
		}
	}
	if gx >= 0 {
		dn := [2]Event{{kind = .Mouse_Move, x = gx, y = gy}, {kind = .Mouse_Down, x = gx, y = gy}}
		_, _ = bench_frame(dn[:])
		shoot(prefix, &n)
		for i in 1 ..= 14 {
			mv := [1]Event{{kind = .Mouse_Move, x = gx - f32(i) * 5, y = gy - f32(i) * 2}}
			_, _ = bench_frame(mv[:])
			shoot(prefix, &n)
		}
		up := [1]Event{{kind = .Mouse_Up, x = gx - 14 * 5, y = gy - 14 * 2}}
		_, _ = bench_frame(up[:])
		for i := 0; i < 240; i += 1 {
			_, more := bench_frame(nil)
			shoot(prefix, &n)
			if !more do break
		}
	}
	for _ in 0 ..< 24 {_, _ = bench_frame(nil); shoot(prefix, &n)}
	// Click the waiting tile nearest the middle and fly into it.
	vp := g_canvas.fr.vp
	best, best_d := -1, f32(1e30)
	for i in 0 ..< g_canvas.n {
		ai := int(g_canvas.tiles[i].agent)
		if !g_app.agents[ai].needs_attention do continue
		sr := canvas_rect_w2s(g_canvas.cam, vp, g_canvas.tiles[i].r)
		dx, dy := sr.x + sr.w * 0.5 - (area.x + area.w * 0.5), sr.y + sr.h * 0.5 - (area.y + area.h * 0.5)
		if !rect_contains(area, sr.x + sr.w * 0.5, sr.y + sr.h * 0.5) do continue
		if d := dx * dx + dy * dy; d < best_d do best, best_d = i, d
	}
	if best >= 0 {
		sr := canvas_rect_w2s(g_canvas.cam, vp, g_canvas.tiles[best].r)
		px, py := sr.x + sr.w * 0.5, sr.y + sr.h * 0.5
		mv := [1]Event{{kind = .Mouse_Move, x = px, y = py}}
		for _ in 0 ..< 16 {_, _ = bench_frame(mv[:]); shoot(prefix, &n)}
		cl := [2]Event{{kind = .Mouse_Down, x = px, y = py}, {kind = .Mouse_Up, x = px, y = py}}
		_, _ = bench_frame(cl[:])
		shoot(prefix, &n)
		for i := 0; i < 120 && canvas_is_open(); i += 1 {_, _ = bench_frame(nil); shoot(prefix, &n)}
	}
	for _ in 0 ..< 40 {_, _ = bench_frame(nil); shoot(prefix, &n)}
	fmt.printf(`{{"case":"canvas_tour","frames":%d}}` + "\n", n)
	return 0
}

bench_canvas :: proc(state_path: string) -> int {
	if !bench_load(state_path) do return 1
	prefix := g_bench.png
	g_bench.png = ""
	bench_canvas_setup()
	sessions := g_app.agent_count
	mb_closed := diri_os_footprint_mb()
	bench_canvas_shot(prefix, "0-session")

	// Pinch out from the session: one magnify event per frame, as a trackpad delivers them.
	vp := g_canvas.fr.vp
	cx, cy := BENCH_W * 0.62, BENCH_H * 0.45
	pinch := make([dynamic]f64, 0, 64)
	strip := 0
	for i in 0 ..< 48 {
		ev := [1]Event{Event{kind = .Magnify, x = cx, y = cy, dx = -0.035, key = Key_Code(i == 0 ? CANVAS_MAG_BEGAN : 2)}}
		ms, _ := bench_frame(ev[:])
		append(&pinch, ms)
		if i % 3 == 0 || i == 47 {
			bench_canvas_shot(prefix, fmt.tprintf("strip-%02d", strip))
			strip += 1
		}
	}
	end := [1]Event{Event{kind = .Magnify, x = cx, y = cy, key = Key_Code(CANVAS_MAG_ENDED)}}
	_, _ = bench_frame(end[:])
	glide := 0 // frames the pinch's momentum carries on for
	for {
		_, more := bench_frame(nil)
		if !more || glide > 240 do break
		glide += 1
	}
	z_after_pinch := g_canvas.cam.z
	vp = g_canvas.fr.vp

	// Far: everything at once.
	canvas_request(.All)
	_, _ = bench_settle(600)
	bench_canvas_shot(prefix, "2-far")
	far_z := g_canvas.cam.z
	far_quads := g_bench.qc
	// Idle: nothing typed. Headless there is no Core Animation, so a running thread's working
	// mark asks for frames by itself; run canvas-still.json (no runs) to see the canvas alone.
	idle_want := 0
	for _ in 0 ..< 120 {
		_, more := bench_frame(nil)
		if more do idle_want += 1
	}
	pan_far := make([dynamic]f64, 0, 120)
	for i in 0 ..< 120 {
		d := f32(i < 60 ? 6 : -6)
		ev := [1]Event{Event{kind = .Scroll, x = cx, y = cy, dx = d, dy = d * 0.5, key = Key_Code(1)}}
		ms, _ := bench_frame(ev[:])
		append(&pan_far, ms)
	}

	// Middle: live miniatures you can read, centred on the session we came from.
	t0 := canvas_tile_of(find_agent_idx_by_id(&g_app, "t-bench-100"))
	mid_cold: f64 = 0
	mid_quads: i32 = 0
	pan_mid := make([dynamic]f64, 0, 120)
	stream_mid := make([dynamic]f64, 0, 120)
	if t0 >= 0 {
		r := g_canvas.tiles[t0].r
		g_canvas.cam = canvas_cam_centered(r.x + r.w * 1.05, r.y + r.h * 0.9, 0.42, vp)
		built0 := g_canvas.stat_built
		mid_cold, _ = bench_frame(nil)
		fmt.eprintfln("canvas: %d miniatures drawn on the first middle frame", g_canvas.stat_built - built0)
		mid_quads = g_bench.qc
		bench_canvas_shot(prefix, "1-middle")
		for i in 0 ..< 120 {
			d := f32(i < 60 ? 5 : -5)
			ev := [1]Event{Event{kind = .Scroll, x = cx, y = cy, dx = d, dy = 0, key = Key_Code(1)}}
			ms, _ := bench_frame(ev[:])
			append(&pan_mid, ms)
		}
		// Streaming: the running threads on screen get 80 tokens/s each.
		running: [8]string
		nr := 0
		for &th in g_app.client.state.threads do if th.running && nr < len(running) {running[nr] = th.id; nr += 1}
		acc: f64
		for _ in 0 ..< 120 {
			acc += 80.0 / 120.0
			for acc >= 1 {
				acc -= 1
				for k in 0 ..< nr {
					ti := store_find_thread(&g_app.client.state, running[k])
					if ti < 0 do continue
					mi := len(g_app.client.state.threads[ti].messages) - 1
					line := fmt.tprintf(`{{"ev":"delta","thread_id":"%s","msg_idx":%d,"text":"%s"}}`, running[k], mi, "the ledger ")
					_ = daemon_client_apply_line(&g_app.client, line)
				}
			}
			ms, _ := bench_frame(nil)
			append(&stream_mid, ms)
		}
	}
	mb_open := diri_os_footprint_mb()
	cache_quads := g_canvas.mini_quads

	// Text halfway between lines and glyphs, for the stills.
	if t0 >= 0 {
		r := g_canvas.tiles[t0].r
		g_canvas.cam = canvas_cam_centered(r.x + r.w * 1.05, r.y + r.h * 0.9, 0.36, vp)
		_, _ = bench_frame(nil)
		bench_canvas_shot(prefix, "1b-band")
		g_canvas.cam = canvas_cam_centered(r.x + r.w * 1.05, r.y + r.h * 0.9, 0.42, vp)
		_, _ = bench_frame(nil)
	}

	// Land: click a tile and fly into it.
	land := make([dynamic]f64, 0, 64)
	landed_id := ""
	target := canvas_tile_of(find_agent_idx_by_id(&g_app, "t-bench-102"))
	if target < 0 do target = t0
	if target >= 0 {
		tr := g_canvas.tiles[target].r
		g_canvas.cam = canvas_cam_centered(tr.x + tr.w * 0.5, tr.y + tr.h * 0.5, 0.42, vp)
		_, _ = bench_frame(nil)
		sr := canvas_rect_w2s(g_canvas.cam, vp, g_canvas.tiles[target].r)
		px, py := sr.x + sr.w * 0.5, sr.y + sr.h * 0.5
		evs := [3]Event{{kind = .Mouse_Move, x = px, y = py}, {kind = .Mouse_Down, x = px, y = py}, {kind = .Mouse_Up, x = px, y = py}}
		ms, more := bench_frame(evs[:])
		append(&land, ms)
		k := 0
		for more && len(land) < 120 {
			ms, more = bench_frame(nil)
			append(&land, ms)
			if k % 3 == 0 {
				bench_canvas_shot(prefix, fmt.tprintf("strip-%02d", strip))
				strip += 1
			}
			k += 1
		}
		_, _ = bench_settle(600)
		bench_canvas_shot(prefix, fmt.tprintf("strip-%02d", strip))
		bench_canvas_shot(prefix, "3-landed")
		if g_app.active_agent >= 0 do landed_id = agent_id(&g_app.agents[g_app.active_agent])
	}
	fmt.printf(
		`{{"case":"canvas","sessions":%d,"pinch_frames":%d,"pinch_p50_ms":%.3f,"pinch_p95_ms":%.3f,"pinch_max_ms":%.3f,"glide_frames":%d,"z_after_pinch":%.3f,` +
		`"far_z":%.3f,"far_quads":%d,"idle_frames_wanting_more":%d,"pan_far_p50_ms":%.3f,"pan_far_p95_ms":%.3f,"pan_far_max_ms":%.3f,` +
		`"middle_first_frame_ms":%.3f,"middle_quads":%d,"pan_middle_p50_ms":%.3f,"pan_middle_p95_ms":%.3f,"pan_middle_max_ms":%.3f,` +
		`"stream_middle_p50_ms":%.3f,"stream_middle_p95_ms":%.3f,"land_frames":%d,"land_p95_ms":%.3f,"landed":"%s","canvas_open":%v,` +
		`"cache_quads":%d,"footprint_closed_mb":%.1f,"footprint_open_mb":%.1f,"footprint_after_mb":%.1f}}` + "\n",
		sessions, len(pinch), pct(pinch[:], 0.5), pct(pinch[:], 0.95), pct(pinch[:], 1), glide, z_after_pinch,
		far_z, far_quads, idle_want, pct(pan_far[:], 0.5), pct(pan_far[:], 0.95), pct(pan_far[:], 1),
		mid_cold, mid_quads, pct(pan_mid[:], 0.5), pct(pan_mid[:], 0.95), pct(pan_mid[:], 1),
		pct(stream_mid[:], 0.5), pct(stream_mid[:], 0.95), len(land), pct(land[:], 0.95), landed_id, canvas_is_open(),
		cache_quads, mb_closed, mb_open, diri_os_footprint_mb(),
	)
	return 0
}

// ── canvas_links (canvas_links.odin, canvas_menu.odin) ────────────────────────

// Who started whom and who wrote to whom, on the canvas fixture: trees inside projects, one parent
// across projects, tags and a report.
@(private = "file")
bench_canvas_links_setup :: proc() {
	spawn := [?][2]string{
		{"t-bench-100", "t-bench-101"}, {"t-bench-100", "t-bench-102"}, {"t-bench-100", "t-bench-103"},
		{"t-bench-102", "t-bench-104"}, {"t-bench-102", "t-bench-105"},
		{"t-bench-109", "t-bench-110"}, {"t-bench-109", "t-bench-111"}, {"t-bench-109", "t-bench-112"}, {"t-bench-111", "t-bench-113"},
		{"t-bench-100", "t-bench-117"}, {"t-bench-117", "t-bench-118"}, {"t-bench-117", "t-bench-119"},
		{"t-bench-124", "t-bench-125"}, {"t-bench-124", "t-bench-126"},
		{"t-bench-131", "t-bench-132"}, {"t-bench-131", "t-bench-133"}, {"t-bench-131", "t-bench-134"},
		{"t-bench-137", "t-bench-138"}, {"t-bench-137", "t-bench-139"}, {"t-bench-142", "t-bench-143"},
	}
	st := &g_app.client.state
	for e in spawn {
		if a := bench_canvas_agent(e[1]); a != nil do a.parent_id_len = copy(a.parent_id_buf[:], e[0])
		if ti := store_find_thread(st, e[1]); ti >= 0 {
			delete(st.threads[ti].parent_id)
			st.threads[ti].parent_id = strings.clone(e[0])
		}
	}
	// Tags and a report: a cross-agent message in the writer's thread naming the other session.
	tags := [?][2]string{{"t-bench-100", "t-bench-106"}, {"t-bench-104", "t-bench-120"}, {"t-bench-109", "t-bench-133"}, {"t-bench-127", "t-bench-140"}}
	for e in tags {
		if ti := store_find_thread(st, e[0]); ti >= 0 {
			append(&st.threads[ti].messages, Store_Message{model_id = strings.clone("claude-opus-5-5"), mention = Message_Mention_Info{child_thread_id = strings.clone(e[1]), is_cross_agent = true}})
		}
	}
	// diri_send_message: 125 started 127's latest turn.
	if ti := store_find_thread(st, "t-bench-127"); ti >= 0 {
		delete(st.threads[ti].turn_by)
		st.threads[ti].turn_by = strings.clone("t-bench-125")
	}
}

@(private = "file")
bench_tile_center :: proc(id: string) -> (x, y: f32, ok: bool) {
	t := canvas_tile_of(find_agent_idx_by_id(&g_app, id))
	if t < 0 do return
	r := canvas_rect_w2s(g_canvas.cam, g_canvas.fr.vp, g_canvas.tiles[t].r)
	return r.x + r.w * 0.5, r.y + r.h * 0.5, true
}

@(private = "file")
bench_canvas_links :: proc(state_path: string) -> int {
	if !bench_load(state_path) do return 1
	prefix := g_bench.png
	g_bench.png = ""
	bench_canvas_setup()
	bench_canvas_links_setup()
	_, _ = bench_settle(600)
	sessions := g_app.agent_count

	// Far: everything, with its lines.
	canvas_request(.All)
	_, _ = bench_settle(600)
	bench_canvas_shot(prefix, "links-far")
	links := g_links.n
	spawned := 0
	for k in 0 ..< g_links.n do if g_links.list[k].kind == .Spawned do spawned += 1
	far_quads, link_quads := g_bench.qc, g_links.stat_quads
	idle_want := 0
	for _ in 0 ..< 120 {
		_, more := bench_frame(nil)
		if more do idle_want += 1
	}
	cx, cy := BENCH_W * 0.62, BENCH_H * 0.45
	pan_far := make([dynamic]f64, 0, 120)
	for i in 0 ..< 120 {
		d := f32(i < 60 ? 6 : -6)
		ev := [1]Event{Event{kind = .Scroll, x = cx, y = cy, dx = d, dy = d * 0.5, key = Key_Code(1)}}
		ms, _ := bench_frame(ev[:])
		append(&pan_far, ms)
	}
	// Pinch through the band where the lines fade, both ways.
	pinch := make([dynamic]f64, 0, 120)
	for i in 0 ..< 100 {
		ev := [1]Event{Event{kind = .Magnify, x = cx, y = cy, dx = i < 50 ? 0.03 : -0.03, key = Key_Code(i == 0 ? CANVAS_MAG_BEGAN : 2)}}
		ms, _ := bench_frame(ev[:])
		append(&pinch, ms)
	}
	end := [1]Event{Event{kind = .Magnify, x = cx, y = cy, key = Key_Code(CANVAS_MAG_ENDED)}}
	_, _ = bench_frame(end[:])
	_, _ = bench_settle(600)

	// Mid: the miniatures readable as shapes, the lines still whole.
	vp := g_canvas.fr.vp
	t0 := canvas_tile_of(find_agent_idx_by_id(&g_app, "t-bench-102"))
	if t0 >= 0 {
		r := g_canvas.tiles[t0].r
		g_canvas.cam = canvas_cam_centered(r.x + r.w * 0.5, r.y + r.h * 0.2, 0.2, vp)
	}
	g_app.mouse_x, g_app.mouse_y = 2, BENCH_H - 2
	_, _ = bench_settle(600)
	bench_canvas_shot(prefix, "links-mid")
	// Hover 102: its lineage stands out.
	trace := make([dynamic]f64, 0, 64)
	if x, y, ok := bench_tile_center("t-bench-102"); ok {
		ev := [1]Event{Event{kind = .Mouse_Move, x = x, y = y}}
		ms, more := bench_frame(ev[:])
		append(&trace, ms)
		for more && len(trace) < 120 {
			ms, more = bench_frame(nil)
			append(&trace, ms)
		}
	}
	bench_canvas_shot(prefix, "links-hover")
	pan_lit := make([dynamic]f64, 0, 60)
	for i in 0 ..< 60 {
		x, y, _ := bench_tile_center("t-bench-102")
		ev := [1]Event{Event{kind = .Mouse_Move, x = x + f32(i % 10), y = y}}
		ms, _ := bench_frame(ev[:])
		append(&pan_lit, ms)
	}

	// A tile's menu: its sidebar row's. The tile left of the one hovered, so the menu opens over the plane.
	if x, y, ok := bench_tile_center("t-bench-101"); ok {
		ev := [2]Event{{kind = .Mouse_Move, x = x, y = y}, {kind = .Right_Mouse_Down, x = x, y = y}}
		_, _ = bench_frame(ev[:])
		_, _ = bench_settle(600)
		bench_canvas_shot(prefix, "menu-single")
		esc := [1]Event{{kind = .Key_Down, key = .Escape}}
		_, _ = bench_frame(esc[:])
		_, _ = bench_settle(600)
	}

	// Five tiles selected, their menu, and settling them from it.
	g_canvas.cam = canvas_cam_fit(g_canvas.bounds, vp, 48, CANVAS_Z_LAND - 0.05)
	// Sessions with no parent: a settled child stays listed under its parent, as in the sidebar.
	picked := [?]string{"t-bench-127", "t-bench-128", "t-bench-129", "t-bench-130"}
	{
		b: Rect
		for id, i in picked {
			t := canvas_tile_of(find_agent_idx_by_id(&g_app, id))
			if t < 0 do continue
			r := g_canvas.tiles[t].r
			b = i == 0 ? r : Rect{min(b.x, r.x), min(b.y, r.y), max(b.x + b.w, r.x + r.w) - min(b.x, r.x), max(b.y + b.h, r.y + r.h) - min(b.y, r.y)}
		}
		g_canvas.cam = canvas_cam_centered(b.x + b.w * 0.5, b.y + b.h * 0.5, 0.16, vp)
	}
	_, _ = bench_settle(600)
	for id in picked {
		if x, y, ok := bench_tile_center(id); ok {
			ev := [3]Event{{kind = .Mouse_Move, x = x, y = y}, {kind = .Mouse_Down, x = x, y = y, mods = MOD_SHIFT}, {kind = .Mouse_Up, x = x, y = y, mods = MOD_SHIFT}}
			_, _ = bench_frame(ev[:])
		}
	}
	_, _ = bench_settle(600)
	selected := canvas_sel_count(&g_app)
	settle := make([dynamic]f64, 0, 120)
	settled := 0
	if x, y, ok := bench_tile_center("t-bench-128"); ok {
		ev := [2]Event{{kind = .Mouse_Move, x = x, y = y}, {kind = .Right_Mouse_Down, x = x, y = y}}
		_, _ = bench_frame(ev[:])
		_, _ = bench_settle(600)
		bench_canvas_shot(prefix, "menu-multi")
		items: [CTX_MENU_MAX]Ctx_Menu_Item
		n := build_ctx_menu_items(&g_app, &items)
		row := -1
		for it, i in items[:n] do if it.action == .Settle_Session do row = i
		if row >= 0 {
			h := f32(n) * 30 + 12
			mx := clamp(g_app.ctx_menu.pos_x, 8, BENCH_W - 192 - 8) + 60
			my := clamp(g_app.ctx_menu.pos_y, 8, BENCH_H - h - 8) + 6 + f32(row) * 30 + 15
			hover := [1]Event{{kind = .Mouse_Move, x = mx, y = my}}
			_, _ = bench_frame(hover[:])
			_, _ = bench_settle(600)
			bench_canvas_shot(prefix, "settle-00")
			click := [2]Event{{kind = .Mouse_Down, x = mx, y = my}, {kind = .Mouse_Up, x = mx, y = my}}
			ms, more := bench_frame(click[:])
			append(&settle, ms)
			k := 1
			bench_canvas_shot(prefix, fmt.tprintf("settle-%02d", k))
			for more && len(settle) < 240 {
				ms, more = bench_frame(nil)
				append(&settle, ms)
				k += 1
				bench_canvas_shot(prefix, fmt.tprintf("settle-%02d", k))
			}
			for id in picked do if ai := find_agent_idx_by_id(&g_app, id); ai >= 0 && sbg_settled_now(&g_app, ai) do settled += 1
		}
	}
	fmt.printf(
		`{{"case":"canvas_links","sessions":%d,"links":%d,"spawned":%d,"far_quads":%d,"link_quads":%d,"idle_frames_wanting_more":%d,` +
		`"pan_far_p50_ms":%.3f,"pan_far_p95_ms":%.3f,"pan_far_max_ms":%.3f,"pinch_p50_ms":%.3f,"pinch_p95_ms":%.3f,"pinch_max_ms":%.3f,` +
		`"trace_frames":%d,"trace_p95_ms":%.3f,"hover_moves_p95_ms":%.3f,"selected":%d,"settled":%d,"settle_frames":%d,"settle_p95_ms":%.3f,"settle_max_ms":%.3f,"canvas_open":%v}}` + "\n",
		sessions, links, spawned, far_quads, link_quads, idle_want,
		pct(pan_far[:], 0.5), pct(pan_far[:], 0.95), pct(pan_far[:], 1), pct(pinch[:], 0.5), pct(pinch[:], 0.95), pct(pinch[:], 1),
		len(trace), pct(trace[:], 0.95), pct(pan_lit[:], 0.95), selected, settled, len(settle), pct(settle[:], 0.95), pct(settle[:], 1), canvas_is_open(),
	)
	return 0
}
