#+build darwin
package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// `diri-odin --render-copy-sheen OUT [light] [reduce] [off]`: the light on a copy (copy_sheen.odin),
// headless, through the real app_frame, with real clicks and ⌘C on a clipboard of its own. HOME is
// OUT/home. One frame before each copy, then one per 1/120 s: code-NN.png, math-NN.png, text-NN.png
// (Copy in the selection bar), keys-NN.png (⌘C) and term-NN.png. `off` leaves the light out.

@(private = "file")
SHEEN_REPLY :: "The retry now waits longer after each failure, with a little randomness so clients don't all come back at once.\n\n```ts\nexport async function retry<T>(job: () => Promise<T>, tries = 5) {\n  for (let n = 0; ; n++) {\n    try {\n      return await job()\n    } catch (err) {\n      if (n + 1 >= tries) throw err\n      await sleep(Math.min(30_000, 250 * 2 ** n) * Math.random())\n    }\n  }\n}\n```\n\nThe wait before attempt n is drawn evenly from this range:\n\n$$\nt_n \\in \\left[0, \\min(T, b \\cdot 2^n)\\right]\n$$\n\nFive attempts take about eight seconds at worst. A request that was refused for a bad key is not retried, because it would fail the same way again."

@(private = "file")
SHEEN_TERM :: "\x1b[32m~/code/website\x1b[0m $ pnpm test\r\n\r\n \x1b[32m✓\x1b[0m src/retry.test.ts \x1b[2m(6 tests)\x1b[0m 41ms\r\n \x1b[32m✓\x1b[0m src/session.test.ts \x1b[2m(14 tests)\x1b[0m 120ms\r\n \x1b[31m✗\x1b[0m src/login.test.ts \x1b[2m(9 tests | 1 failed)\x1b[0m 88ms\r\n\r\n   \x1b[31mAssertionError\x1b[0m: expected '/' to be '/billing'\r\n     at src/login.test.ts:42:25\r\n     at runTest (node_modules/vitest/dist/runner.js:781:11)\r\n\r\n Test Files  \x1b[31m1 failed\x1b[0m | \x1b[32m2 passed\x1b[0m (3)\r\n      Tests  \x1b[31m1 failed\x1b[0m | \x1b[32m28 passed\x1b[0m (29)\r\n\r\n\x1b[32m~/code/website\x1b[0m $ "

@(private = "file")
SR_W :: f32(1000)
@(private = "file")
SR_H :: f32(760)

@(private = "file")
sr: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	out:   string,
	off:   bool,
}

@(private = "file")
sr_frame :: proc(events: ..Event) -> bool {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	g_app.clock_start_s = diri_os_frame_time() - g_app.elapsed_sec - 1.0 / 120 // each frame that long, however long it took to write
	anim := app_frame(raw_data(events), i32(len(events)), SR_W, SR_H, 1.0 / 120, sr.quads, sr.cap, &sr.qc, &sr.bg, &dark, &ime)
	if sr.off do for &q in sr.quads[:sr.qc] do if q.kind == COPY_SHEEN_KIND do q.a = 0
	return anim
}

@(private = "file")
sr_png :: proc(name: string, n: int) {
	path := fmt.tprintf("%s/%s-%02d.png", sr.out, name, n)
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), sr.qc, SR_W, SR_H, &sr.bg[0]) do fmt.eprintln("render failed:", path)
}

@(private = "file")
sr_settle :: proc(n := 60) {for _ in 0 ..< n do _ = sr_frame()}

@(private = "file")
sr_drag :: proc(x0, y0, x1, y1: f32) {
	_ = sr_frame(Event{kind = .Mouse_Move, x = x0, y = y0})
	_ = sr_frame(Event{kind = .Mouse_Down, x = x0, y = y0, key = Key_Code(1)})
	for i in 1 ..= 6 do _ = sr_frame(Event{kind = .Mouse_Move, x = x0 + (x1 - x0) * f32(i) / 6, y = y0 + (y1 - y0) * f32(i) / 6})
	_ = sr_frame(Event{kind = .Mouse_Up, x = x1, y = y1})
	sr_settle(40)
}

// The frame before, then the copy and what follows until nothing moves.
@(private = "file")
sr_copy :: proc(name: string, copy_ev: ..Event) {
	sr_settle(2)
	was := sr_frame()
	sr_png(name, 0)
	lit := 0
	for n in 1 ..= 24 {
		anim := n == 1 ? sr_frame(..copy_ev) : sr_frame()
		quads := 0
		for q in sr.quads[:sr.qc] do if q.kind == COPY_SHEEN_KIND do quads += 1
		if quads > 0 do lit = n
		sr_png(name, n)
		if n == 24 do fmt.printf("%s: last lit frame %d, moving before %v, 0.2 s after %v\n", name, lit, was, anim)
	}
	sr_settle()
}

@(private = "file")
sr_click :: proc(r: Rect) -> [3]Event {
	x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
	_ = sr_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sr_settle(30)
	return {{kind = .Mouse_Move, x = x, y = y}, {kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)}, {kind = .Mouse_Up, x = x, y = y}}
}

@(private = "file")
sr_run :: proc(word: string) -> Rect {
	wi := &g_app.words_wi
	for r in wi.runs[:wi.run_count] do if strings.contains(r.text, word) do return r.r
	fmt.eprintln("render-copy-sheen: not on screen:", word)
	return {}
}

copy_sheen_render_main :: proc(args: []string) -> int {
	sr.out = strings.trim_right(args[0], "/")
	if !strings.has_prefix(sr.out, "/") {
		fmt.eprintln("render-copy-sheen: give an absolute OUT")
		return 2
	}
	home := fmt.aprintf("%s/home", sr.out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	wave_fixture(home)
	if !diri_os_headless_init(2, 1) {
		fmt.eprintln("render-copy-sheen: Metal unavailable")
		return 1
	}
	diri_os_clipboard_use_private(true)
	defer diri_os_clipboard_use_private(false)
	sr.quads = diri_os_headless_quad_buf(&sr.cap)
	sr.off = slice.contains(args, "off")
	g_welcome_headless = true
	app_init()
	themes_store_init(themes_default_path())
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		for &t in g_app.client.state.threads do if t.id == "t-wave-3" {
			t.title = strings.clone("Retry with backoff")
			t.messages[0].text = strings.clone("Make the job retry back off.")
			t.messages[1].text = strings.clone(SHEEN_REPLY)
		}
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	g_app.dark_mode = !slice.contains(args, "light")
	g_themes.builtin_auto = false
	g_app.sidebar_open = false
	if slice.contains(args, "reduce") do g_marks_still, g_marks_still_fixed = true, true
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-wave-3"))
	sr_settle(120)

	wi := &g_app.words_wi
	if wi.copy_count < 2 {
		fmt.eprintln("render-copy-sheen: expected a code block and a formula, got", wi.copy_count)
		return 1
	}
	ev := sr_click(wi.copies[0].r)
	sr_copy("code", ..ev[:])
	ev = sr_click(wi.copies[1].r)
	sr_copy("math", ..ev[:])

	a, b := sr_run("Five"), sr_run("again")
	sr_drag(a.x + 1, a.y + 8, b.x + b.w + 1, b.y + 8)
	_ = sr_frame(Event{kind = .Mouse_Move, x = 4, y = 400})
	sr_copy("keys", Event{kind = .Key_Down, key = .C, mods = MOD_CMD})
	sr_drag(a.x + 1, a.y + 8, b.x + b.w + 1, b.y + 8)
	for h in g_msg_act.hits[:g_msg_act.hit_count] do if h.act == .Sel_Copy {
		ev = sr_click(h.r)
		sr_copy("text", ..ev[:])
		break
	}

	ts := term_session_create(100, 30, g_app.dark_mode)
	g_app.terms[0] = ts
	ai := g_app.agent_count
	g_app.agents[ai] = Agent_Thread{data = Terminal_Data{slot = 0}, group = 1}
	g_app.agents[ai].id_len = copy(g_app.agents[ai].id_buf[:], "term-sheen")
	g_app.agent_count += 1
	select_agent(&g_app, ai)
	sr_settle(4)
	term_feed(ts, transmute([]u8)string(SHEEN_TERM))
	sr_settle(20)
	sr_drag(40, 170, 520, 206)
	_ = sr_frame(Event{kind = .Mouse_Move, x = 4, y = 600})
	sr_copy("term", Event{kind = .Key_Down, key = .C, mods = MOD_CMD})
	return 0
}
