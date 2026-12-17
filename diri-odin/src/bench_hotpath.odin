package diri

import "base:runtime"
import "core:fmt"
import "core:hash/xxhash"
import "core:mem"
import "core:slice"
import "core:strings"

// `diri-odin --bench hotpath [--png prefix]`: what one frame, one daemon refresh and one streamed
// token cost as a person's sessions pile up, on made-up sessions built here (no state file). Each
// line is one measurement: CPU time of this thread (a busy Mac moves it far less than the clock
// does), scratch bytes, quads handed to the draw list (with -define:DIRI_DRAW_STATS=true) and, where
// the result is data, a hash of it, so two builds can be shown to agree. hotpath_tests.odin holds
// the same scenes to their counts.

HOT_H :: f32(820)

Hot_Frame :: struct {
	cpu_ms: f64,
	temp:   int, // scratch bytes asked for
	pushed: int, // quads handed to the draw list, before it drops the ones outside the clip
	quads:  i32, // quads sent to the GPU
	more:   bool,
}

@(thread_local, private = "file")
g_hot_temp: struct {
	inner: mem.Allocator,
	bytes: int,
}

@(private = "file")
hot_temp_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, align: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed: g_hot_temp.bytes += size
	case .Resize, .Resize_Non_Zeroed: g_hot_temp.bytes += max(0, size - old_size)
	}
	return g_hot_temp.inner.procedure(g_hot_temp.inner.data, mode, size, align, old, old_size, loc)
}

// `context.temp_allocator`, counted. Read g_hot_temp through hot_temp_take.
hot_temp_counted :: proc() -> mem.Allocator {
	if context.temp_allocator.procedure != hot_temp_proc do g_hot_temp.inner = context.temp_allocator
	g_hot_temp.bytes = 0
	return {procedure = hot_temp_proc}
}

hot_temp_take :: proc() -> int {return g_hot_temp.bytes}

hot_frame :: proc(w: f32, ev: []Event = nil) -> (f: Hot_Frame) {
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	bg, ime: [4]f32
	dark: bool
	diri_os_headless_frame_tick()
	when DRAW_STATS do g_draw_pushed = 0
	t0 := idle_thread_cpu_ms()
	f.more = app_frame(raw_data(ev), i32(len(ev)), w, HOT_H, 1.0 / 120, quads, qcap, &f.quads, &bg, &dark, &ime)
	f.cpu_ms = idle_thread_cpu_ms() - t0
	when DRAW_STATS do f.pushed, f.temp = g_draw_pushed, g_frame_temp
	free_all(context.temp_allocator)
	return
}

hot_settle :: proc(w: f32, cap := 400) {
	for _ in 0 ..< cap do if !hot_frame(w).more do break
}

// `threads` sessions over `projects` projects. "t-long" holds `long` messages with lists, code and
// tables; "t-stream", the last one, is running with an empty reply.
hot_state_line :: proc(threads, projects, long: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"ev":"state","state":{"version":1,"prefs":{"onboarding_completed":true,"dark_mode":true,"alerts_on":false,"sounds_on":false,"screensaver_off":true,"sidebar_width":244,"default_model":"claude-opus-5-5"},"groups":[`)
	for g in 0 ..< projects do fmt.sbprintf(&b, `%s{{"name":"project-%d","path":"/tmp/hot/project-%d"}}`, g > 0 ? "," : "", g, g)
	strings.write_string(&b, `],"threads":[`)
	for i in 0 ..< threads {
		id := i == 0 ? "t-long" : i == threads - 1 ? "t-stream" : fmt.tprintf("t-hot-%d", i)
		fmt.sbprintf(&b, `%s{{"id":"%s","group_idx":%d,"title":"Check the ledger totals, part %d","cwd":"/tmp/hot/project-%d","model_id":"claude-opus-5-5","last_provider":"claude","running":%v,"updated_at":%d,"messages":[`,
			i > 0 ? "," : "", id, i % projects, i, i % projects, id == "t-stream", 1796700000 - i)
		n := i == 0 ? long : 2
		for k in 0 ..< n {
			if k > 0 do strings.write_byte(&b, ',')
			strings.write_string(&b, k % 2 == 0 ? `{"from_user":true,"model_id":"claude-opus-5-5","steps":[],"text":"` : `{"from_user":false,"model_id":"claude-opus-5-5","steps":[],"text":"`)
			if id == "t-stream" && k == 1 {
			} else if k % 2 == 0 {
				fmt.sbprintf(&b, "Step %d: read the next invoice, compare it with the ledger and say which lines do not add up before you change anything.", k)
			} else {
				fmt.sbprintf(&b, `Step %d matches. The **subtotal** and the tax in ~src/invoices.ts~ agree with the ledger, so nothing in this file has to change.`, k)
				if k % 6 == 1 do strings.write_string(&b, `\n\n- the subtotal is the sum of every line\n- tax is rounded once, at the end\n- the currency comes from the account`)
				if k % 10 == 3 do strings.write_string(&b, `\n\n~~~ts\nexport function total(lines: Line[]): number {\n  return lines.reduce((sum, l) => sum + l.amount, 0);\n}\n~~~`)
				if k % 14 == 5 do strings.write_string(&b, `\n\n| Row | Amount | State |\n|---|---|---|\n| 1 | 420.00 | ok |\n| 2 | 1,100.50 | ok |`)
			}
			strings.write_string(&b, `"}`)
		}
		strings.write_string(&b, `]}`)
	}
	strings.write_string(&b, `]}}`)
	out, _ := strings.replace_all(strings.to_string(b), "~", "`", context.temp_allocator)
	return out
}

// The app on those sessions, with "t-long" on screen.
hot_open :: proc(threads, projects, long: int, w: f32) {
	app_init()
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	_ = daemon_client_apply_line(&g_app.client, hot_state_line(threads, projects, long))
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-long"))
	free_all(context.temp_allocator)
	hot_settle(w)
}

// Opens the palette, types `q`, and closes it.
hot_search :: proc(w: f32, q: string) {
	k := [1]Event{{kind = .Key_Down, key = .K, mods = MOD_CMD}}
	_ = hot_frame(w, k[:])
	hot_settle(w)
	t := [1]Event{{kind = .Text, text_len = i32(len(q))}}
	copy(t[0].text[:], q)
	_ = hot_frame(w, t[:])
	hot_settle(w)
	esc := [1]Event{{kind = .Key_Down, key = .Escape}}
	_ = hot_frame(w, esc[:])
	hot_settle(w)
}

// `text` streamed into "t-stream" a few letters at a time. Returns the CPU time and token count.
hot_stream :: proc(bytes: int) -> (ms: f64, tokens: int) {
	words := [?]string{"the ", "ledger ", "total ", "`sum` ", "adds ", "up. "}
	sent := 0
	for sent < bytes {
		lines: [256]string
		n := 0
		for ; n < len(lines) && sent < bytes; n += 1 {
			w := words[tokens % len(words)]
			lines[n] = fmt.tprintf(`{{"ev":"delta","thread_id":"t-stream","msg_idx":1,"text":"%s"}}`, w)
			sent += len(w)
			tokens += 1
		}
		t0 := idle_thread_cpu_ms()
		for l in lines[:n] do _ = daemon_client_apply_line(&g_app.client, l)
		ms += idle_thread_cpu_ms() - t0
		free_all(context.temp_allocator)
	}
	return
}

hot_note_make :: proc(ed: ^Note_Editor_State, blocks: int) {
	ed^ = {active_block_idx = -1, hovered_block_idx = -1, loaded = true}
	ed.doc.title = strings.clone("Invoice audit")
	for i in 0 ..< blocks {
		switch i % 6 {
		case 0: _ = note_insert_block(&ed.doc, i, .Heading_2, fmt.tprintf("Section %d", i / 6))
		case 1, 4: _ = note_insert_block(&ed.doc, i, .Paragraph, "Every line of the invoice was compared with the **ledger**, and the rounding happens once at the end, so the totals agree to the cent in every currency we bill in.")
		case 2: _ = note_insert_block(&ed.doc, i, .Todo_Item, "Compare the tax on mixed-rate invoices with the statement the accountant sent")
		case 3: _ = note_insert_block(&ed.doc, i, .Code_Block, "total := 0\nfor l in lines {\n\ttotal += l.amount\n}")
		case 5: _ = note_insert_block(&ed.doc, i, .Quote, "The currency comes from the account, never from the invoice, because an account bills in one.")
		}
	}
}

hot_note_draw :: proc(ed: ^Note_Editor_State, w: f32) -> (f: Hot_Frame) {
	qcap: i32
	dl := Draw_List{quads = diri_os_headless_quad_buf(&qcap)}
	dl.cap = qcap
	th := theme_build(.Neutral, true, false)
	diri_os_headless_frame_tick()
	when DRAW_STATS do g_draw_pushed = 0
	{
		context.temp_allocator = hot_temp_counted()
		t0 := idle_thread_cpu_ms()
		_, _ = draw_note_editor(&dl, ed, Rect{0, 0, w, HOT_H}, &th, size_metrics(.Default), -1, -1, false, true, 1.0 / 120, nil)
		f.cpu_ms = idle_thread_cpu_ms() - t0
		f.temp = hot_temp_take()
	}
	when DRAW_STATS do f.pushed = g_draw_pushed
	f.quads = dl.count
	free_all(context.temp_allocator)
	return
}

@(private = "file")
hot_p50 :: proc(fs: []Hot_Frame) -> (m: Hot_Frame) {
	ms := make([]f64, len(fs), context.temp_allocator)
	for f, i in fs {
		ms[i] = f.cpu_ms
		m.temp += f.temp
		m.pushed += f.pushed
		m.quads += f.quads
	}
	slice.sort(ms)
	m.cpu_ms = ms[len(ms) / 2]
	m.temp /= len(fs)
	m.pushed /= len(fs)
	m.quads /= i32(len(fs))
	return
}

@(private = "file")
hot_print :: proc(name: string, n: int, f: Hot_Frame, hash: u64 = 0) {
	fmt.printfln(`{{"case":"hotpath","name":"%s","n":%d,"cpu_ms":%.5f,"temp_bytes":%d,"pushed":%d,"quads":%d,"hash":"%x"}}`, name, n, f.cpu_ms, f.temp, f.pushed, f.quads, hash)
	free_all(context.temp_allocator)
}

@(private = "file")
hot_mix :: proc(h: ^u64, p: rawptr, n: int) {h^ = xxhash.XXH3_64_with_seed((cast([^]u8)p)[:n], h^)}

bench_hotpath :: proc(png: string) -> int {
	if !diri_os_headless_init(2.0, 1.0) do return 1
	defer free_all(context.temp_allocator)
	g_marks_still, g_marks_still_fixed = true, true // as with Reduce Motion: no mark moves by the clock
	defer g_marks_still, g_marks_still_fixed = false, false
	shot :: proc(png, name: string, f: Hot_Frame, w: f32) {
		if len(png) == 0 do return
		bg := [4]f32{0.09, 0.09, 0.09, 1}
		_ = diri_os_headless_render_png(fmt.ctprintf("%s-%s.png", png, name), f.quads, w, HOT_H, &bg[0])
	}
	fs := make([dynamic]Hot_Frame, 0, 240, runtime.heap_allocator())
	defer delete(fs)

	// A chat on screen, nothing open, nothing happening.
	for n in ([?]int{40, 200, 800}) {
		hot_open(n, 12, 2, 1280)
		clear(&fs)
		for _ in 0 ..< 240 do append(&fs, hot_frame(1280))
		hot_print("still", n, hot_p50(fs[:]))
		if n == 200 do shot(png, "still", fs[len(fs) - 1], 1280)

		// The same after a search: the palette is closed, what was typed in it is still there.
		hot_search(1280, "zebra")
		clear(&fs)
		for _ in 0 ..< 240 do append(&fs, hot_frame(1280))
		hot_print("still_after_search", n, hot_p50(fs[:]))

		// The daemon says something changed: the sidebar is built again from its list.
		clear(&fs)
		for _ in 0 ..< 120 {
			f: Hot_Frame
			{
				context.temp_allocator = hot_temp_counted()
				t0 := idle_thread_cpu_ms()
				sync_app_from_daemon(&g_app)
				f.cpu_ms = idle_thread_cpu_ms() - t0
				f.temp = hot_temp_take()
			}
			free_all(context.temp_allocator)
			append(&fs, f)
		}
		h: u64
		for &a in g_app.agents[:g_app.agent_count] {
			hot_mix(&h, &a.id_buf, a.id_len)
			hot_mix(&h, &a.group, size_of(a.group))
		}
		hot_print("sync", n, hot_p50(fs[:]), h)

		ms, tokens := hot_stream(50 * 1024)
		th := &g_app.client.state.threads[store_find_thread(&g_app.client.state, "t-stream")]
		h = 0
		hot_mix(&h, raw_data(th.messages[1].text), len(th.messages[1].text))
		hot_print("stream_50kb", n, {cpu_ms = ms, quads = i32(tokens)}, h)
	}

	// The chat is made narrower, a point a frame, from its last message.
	for n in ([?]int{100, 200, 400, 800}) {
		hot_open(12, 3, n, 820)
		hot_settle(820)
		clear(&fs)
		for i in 0 ..< 60 do append(&fs, hot_frame(820 - f32(i + 1)))
		hot_print("chat_resize", n, hot_p50(fs[:]))
		last: Hot_Frame
		for _ in 0 ..< 200 do last = hot_frame(760)
		h: u64
		for e in g_app.chat_h_cache.entries do if e.key != 0 {
			v := i32(e.total_h * 8)
			hot_mix(&h, &v, size_of(v))
		}
		hot_print("chat_still", n, last, h)
		if n == 400 do shot(png, "chat", last, 760)
		// Back up to the middle: what was only measured is drawn now.
		g_app.chat_follow.mode = Chat_Read{}
		g_app.chat_scroll.offset = g_app.chat_scroll.content_h * 0.5
		for _ in 0 ..< 60 do last = hot_frame(760)
		if n == 400 do shot(png, "chat-middle", last, 760)
	}

	// The same for a note, from its end.
	for n in ([?]int{100, 600}) {
		ed := new(Note_Editor_State)
		hot_note_make(ed, n)
		_ = hot_note_draw(ed, 900)
		ed.scroll.offset = max(0, ed.scroll.content_h - HOT_H - 60)
		_ = hot_note_draw(ed, 900)
		clear(&fs)
		for i in 0 ..< 60 do append(&fs, hot_note_draw(ed, 640 - f32(i + 1)))
		hot_print("note_resize", n, hot_p50(fs[:]))
		h: u64
		for &g in ed.geom[:len(ed.doc.blocks)] do hot_mix(&h, &g.block, size_of(Rect))
		last := hot_note_draw(ed, 580)
		hot_print("note_still", n, last, h)
		if n == 600 do shot(png, "note", last, 580)
	}

	// Every session on the canvas, all of them selected.
	for n in ([?]int{100, 400, 1000}) {
		canvas_spots_clear()
		hot_open(n, 12, 2, 1280)
		canvas_request(.All)
		hot_settle(1280)
		canvas_select_all(&g_app)
		hot_settle(1280)
		clear(&fs)
		for _ in 0 ..< 120 do append(&fs, hot_frame(1280))
		hot_print("canvas_selected", n, hot_p50(fs[:]))
		if n == 100 do shot(png, "canvas", fs[len(fs) - 1], 1280)
		clear(&fs)
		for _ in 0 ..< 60 {
			g_canvas.layout_fp = 0
			t0 := idle_thread_cpu_ms()
			canvas_layout_ensure(&g_app, g_canvas.fr.vp)
			append(&fs, Hot_Frame{cpu_ms = idle_thread_cpu_ms() - t0})
			free_all(context.temp_allocator)
		}
		h: u64
		for &c in g_canvas.tiles[:g_canvas.n] do hot_mix(&h, &c, size_of(c))
		for &c in g_canvas.islands[:g_canvas.ni] {
			hot_mix(&h, &c.r, size_of(c.r))
			hot_mix(&h, &c.count, size_of(c.count))
		}
		hot_mix(&h, &g_canvas.bounds, size_of(Rect))
		hot_print("canvas_layout", n, hot_p50(fs[:]), h)
		sbsel_clear(&g_app)
		canvas_close()
	}

	// Settings: rules allowed in many projects.
	for n in ([?]int{200, 2000}) {
		rules := make([]Approval_Rule, n)
		for &r, i in rules do r = {project = fmt.aprintf("/tmp/hot/project-%d", (i * 7) % (n / 4)), tool = "Bash"}
		clear(&fs)
		order: []int
		for _ in 0 ..< 40 {
			t0 := idle_thread_cpu_ms()
			order = perm_rules_by_project(rules)
			append(&fs, Hot_Frame{cpu_ms = idle_thread_cpu_ms() - t0})
		}
		h: u64
		for &o in order do hot_mix(&h, &o, size_of(o))
		hot_print("rules", n, hot_p50(fs[:]), h)
	}

	when ODIN_OS == .Darwin {
		// Looping marks while the list they are in scrolls: each moves, none looks different.
		diri_os_marks_test_attach(400, 800)
		defer diri_os_marks_test_attach(0, 0)
		STEPS :: 24
		op, dx, dy: [STEPS + 1]f32
		for i in 0 ..= STEPS do op[i] = f32(i) / STEPS
		for n in ([?]int{8, 48}) {
			out := make([]Ca_Sprite_Out, n)
			clear(&fs)
			for k in 0 ..< 240 {
				for &s, i in out {
					y := f32(i) * 16 + f32(k % 40)
					s = {x = 10, y = y, w = 12, h = 12, tx = 10, ty = y, tw = 12, th = 12, r = 1, g = 1, b = 1, a = 1, radius = 6, key = u64(i + 1), opacity = &op[0], dx = &dx[0], dy = &dy[0], steps = STEPS, period = 1.2}
				}
				t0 := idle_thread_cpu_ms()
				diri_os_sprites_set(raw_data(out), i32(n))
				append(&fs, Hot_Frame{cpu_ms = idle_thread_cpu_ms() - t0})
			}
			builds: i32
			frames: [1]f32
			keys: [1]u64
			_ = diri_os_marks_frames(&frames[0], &keys[0], 0, &builds)
			hot_print("marks_scrolled", n, hot_p50(fs[:]), u64(builds))
		}
	}
	return 0
}
