package diri

// The website's pictures and clips of the app, drawn by the app itself: whole frames of app_frame on the
// made-up day of day.py, at exactly 60 a second, without a window. record.sh compiles this beside a copy
// of diri-odin/src and runs one scene at a time. A scene is what a hand does, written down.

import "base:runtime"

import "core:fmt"

import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"

import "core:testing"
import "core:time"

@(private = "file")
foreign _ {
	diri_os_headless_quad_acquire :: proc "c" (out_quads: ^[^]Quad, out_cap: ^i32) -> i32 ---
	diri_os_headless_quad_release :: proc "c" (slot: i32) ---
	diri_os_headless_submit_async :: proc "c" (slot, quad_count: i32, logical_w, logical_h: f32, bg: ^f32) -> rawptr ---
	diri_os_headless_async_finish :: proc "c" (handle: rawptr, out_bgra: [^]u8, out_cap_bytes: i32, out_w, out_h: ^i32, png_path: cstring) -> bool ---
}

@(private = "file")
Sprite :: struct {w, h, hx, hy: int, px: []u8}

@(private = "file")
m: struct {
	w, h:     f32, // points
	s:        f32, // pixels in a point
	out:      ^os.File,
	stills:   string, // folder
	name:     string,
	px:       []u8, // this frame, BGRA
	first:    []u8, // the first one, for the way back to it
	pw, ph:   int,
	frames:   int,
	on:       bool, // recording
	x, y:     f32, // the pointer
	shown:    f32, // how much of it
	narrow:   bool,
	pointers: [3]Sprite,
	clock_id: string, // the chat whose "Working for" counts the clip's seconds
	clock_0:  int,
	clock_s:  int,
	wall:     time.Tick,
}

@(private = "file")
draw_pointer :: proc() {
	if m.shown <= 0 do return
	s := &m.pointers[g_cursor_now == .Pointer ? 1 : g_cursor_now == .IBeam ? 2 : 0]
	// The pointers are drawn at two pixels a point; a sharper take stretches them.
	k := 2 / m.s
	x0, y0 := int(m.x * m.s - f32(s.hx) / k), int(m.y * m.s - f32(s.hy) / k)
	for y in 0 ..< int(f32(s.h) / k) do for x in 0 ..< int(f32(s.w) / k) {
		px, py := x0 + x, y0 + y
		if px < 0 || py < 0 || px >= m.pw || py >= m.ph do continue
		u, v := max((f32(x) + 0.5) * k - 0.5, 0), max((f32(y) + 0.5) * k - 0.5, 0)
		i, j := int(u), int(v)
		i1, j1 := min(i + 1, s.w - 1), min(j + 1, s.h - 1)
		fu, fv := u - f32(i), v - f32(j)
		sp: [4]f32
		for &c, n in sp do c = (f32(s.px[(j * s.w + i) * 4 + n]) * (1 - fu) + f32(s.px[(j * s.w + i1) * 4 + n]) * fu) * (1 - fv) + (f32(s.px[(j1 * s.w + i) * 4 + n]) * (1 - fu) + f32(s.px[(j1 * s.w + i1) * 4 + n]) * fu) * fv
		dp := m.px[(py * m.pw + px) * 4:]
		a := sp[3] / 255 * m.shown
		for ch in 0 ..< 3 do dp[ch] = u8(clamp(sp[2 - ch] * m.shown + f32(dp[ch]) * (1 - a), 0, 255))
	}
}

// The window's three buttons are the system's, not the app's: drawn where the app leaves room for them.
@(private = "file")
draw_lights :: proc() {
	for col, i in ([3][3]f32{{87, 95, 255}, {46, 188, 254}, {64, 200, 40}}) {
		cx, cy, r := f32(26 + i * 20) * m.s, 26 * m.s, 6 * m.s
		for y in int(cy - r - 2) ..= int(cy + r + 2) do for x in int(cx - r - 2) ..= int(cx + r + 2) {
			a := clamp(r - math.hypot(f32(x) + 0.5 - cx, f32(y) + 0.5 - cy) + 0.5, 0, 1)
			d := m.px[(y * m.pw + x) * 4:]
			for c in 0 ..< 3 do d[c] = u8(f32(d[c]) * (1 - a) + col[c] * a)
		}
	}
}

@(private = "file")
fr :: proc(events: ..Event) {
	if len(m.clock_id) > 0 {
		if ti := store_find_thread(&g_app.client.state, m.clock_id); ti >= 0 {
			th := &g_app.client.state.threads[ti]
			if n := len(th.messages); th.running && n > 0 && !th.messages[n - 1].from_user do th.messages[n - 1].started_at = diri_now_unix() - i64(m.clock_s + (m.frames - m.clock_0) / 60)
		}
	}
	dark: bool
	ime: [4]f32
	qc: i32
	bg: [4]f32
	quads: [^]Quad
	qcap: i32
	slot := diri_os_headless_quad_acquire(&quads, &qcap)
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), m.w, m.h, 1.0 / 60, quads, qcap, &qc, &bg, &dark, &ime)
	if !m.on {
		diri_os_headless_quad_release(slot)
		return
	}
	bg[3] = 1
	w, h: i32
	hnd := diri_os_headless_submit_async(slot, qc, m.w, m.h, &bg[0])
	_ = diri_os_headless_async_finish(hnd, raw_data(m.px), i32(len(m.px)), &w, &h, nil)
	draw_lights()
	draw_pointer()
	if m.frames == 0 do copy(m.first, m.px)
	m.frames += 1
	if m.out != nil do _, _ = os.write(m.out, m.px)
	// Some of the app's clocks are the wall's: never faster than a second a second.
	for time.duration_seconds(time.tick_since(m.wall)) < 1.0 / 60 do time.sleep(200 * time.Microsecond)
	m.wall = time.tick_now()
}

@(private = "file")
hold :: proc(s: f32) {for _ in 0 ..< int(s * 60) do fr()}

// The frame on screen, as a picture.
@(private = "file")
still :: proc(tail := "still") {
	f, err := os.create(fmt.tprintf("%s/%s-%s.bgra", m.stills, m.name, tail))
	if err != nil do return
	_, _ = os.write(f, m.px)
	os.close(f)
}

@(private = "file")
ease :: proc(t: f32) -> f32 {return t * t * t * (10 + t * (6 * t - 15))}

// The hand goes there, a little to one side of the straight line, as hands do.
@(private = "file")
to :: proc(x, y: f32, s: f32 = 0.55, bow: f32 = 0.05) {
	x0, y0 := m.x, m.y
	n := max(2, int(s * 60))
	for i in 1 ..= n {
		k := ease(f32(i) / f32(n))
		b := bow * 4 * k * (1 - k)
		m.x = x0 + (x - x0) * k - (y - y0) * b
		m.y = y0 + (y - y0) * k + (x - x0) * b
		fr(Event{kind = .Mouse_Move, x = m.x, y = m.y})
	}
}

@(private = "file")
down :: proc() {fr(Event{kind = .Mouse_Down, x = m.x, y = m.y, key = Key_Code(1)})}
@(private = "file")
up :: proc() {fr(Event{kind = .Mouse_Up, x = m.x, y = m.y})}
@(private = "file")
click :: proc() {down(); hold(0.05); up()}

@(private = "file")
enter :: proc(x, y: f32) { // from where the last clip ended: nowhere
	m.x, m.y = x, y
	fr(Event{kind = .Mouse_Move, x = x, y = y})
	for i in 1 ..= 12 {m.shown = f32(i) / 12; fr()}
}
@(private = "file")
leave :: proc() {
	for i in 1 ..= 12 {m.shown = 1 - f32(i) / 12; fr()}
	fr(Event{kind = .Mouse_Move, x = m.w * 0.5, y = -40})
}

@(private = "file")
typ :: proc(s: string) {
	k := 0
	for r in s {
		ev := Event{kind = .Text}
		n := 0
		buf, bn := runtime.encode_rune(r)
		n = bn
		copy(ev.text[:], buf[:n])
		ev.text_len = i32(n)
		fr(ev)
		k += 1
		hold(r == ' ' ? 0.05 : (k * 7) % 5 == 0 ? 0.067 : 0.034)
	}
}

@(private = "file")
key :: proc(k: Key_Code, mods: u32 = 0) {fr(Event{kind = .Key_Down, key = k, mods = mods})}

// The last picture turns back into the first, so the clip has no seam.
@(private = "file")
home_again :: proc() {
	last := make([]u8, len(m.px))
	defer delete(last)
	copy(last, m.px)
	for i in 1 ..= 22 {
		k := ease(f32(i) / 23)
		for &p, j in m.px do p = u8(f32(last[j]) * (1 - k) + f32(m.first[j]) * k + 0.5)
		if m.out != nil do _, _ = os.write(m.out, m.px)
		m.frames += 1
	}
}

@(private = "file")
idx :: proc(tail: string) -> int {
	for i in 0 ..< g_app.agent_count do if strings.has_suffix(agent_id(&g_app.agents[i]), tail) do return i
	return -1
}
@(private = "file")
open_chat :: proc(tail: string) {select_agent(&g_app, idx(tail))}

@(private = "file")
side :: proc() -> Sidebar_Geom {
	lay := compute_shell_layout(m.w, m.h, g_app.sidebar_side, g_app.sidebar_width, 1.0, 0.0)
	return compute_sidebar_geom_in_box(&g_app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, m.h, lay.sidebar_clip_r)
}
@(private = "file")
row :: proc(tail: string) -> Rect {
	sg := side()
	r, _ := sidebar_find_agent_rect(&sg, idx(tail))
	return r
}

// ── the open chat ──
@(private = "file")
thread :: proc() -> ^Store_Thread {return app_active_store_thread(&g_app)}
@(private = "file")
changed :: proc() {g_app.client.dirty_version += 1; sync_app_from_daemon(&g_app)}
@(private = "file")
ask :: proc(text: string) {
	th := thread()
	append(&th.messages, Store_Message{from_user = true, text = strings.clone(text), model_id = strings.clone("claude-opus-5-5"), started_at = diri_now_unix()})
	th.running = true
	changed()
}
@(private = "file")
reply :: proc(secs := 1) {
	th := thread()
	append(&th.messages, Store_Message{model_id = strings.clone("claude-opus-5-5"), started_at = diri_now_unix()})
	m.clock_id, m.clock_0, m.clock_s = strings.clone(th.id), m.frames, secs
	changed()
}
@(private = "file")
step :: proc(label: string, kind: Step_Kind, d: Tool_Detail, ago_ms: i64 = 0) -> int {
	th := thread()
	mi := len(th.messages) - 1
	msg := &th.messages[mi]
	si := len(msg.steps)
	_ = msg_step_append(msg, label, Step_Meta{kind = kind, status = .Running, add = d.add, del = d.del})
	dd := d
	dd.msg_idx, dd.step_idx, dd.kind, dd.status = mi, si, kind, .Running
	dd.started_ms = live_now_ms() - ago_ms
	tool_detail_upsert(th.id, dd)
	changed()
	return si
}
@(private = "file")
step_end :: proc(si: int, out: string, ms: i64) {
	th := thread()
	mi := len(th.messages) - 1
	msg := &th.messages[mi]
	meta := msg.step_meta[si]
	meta.status = .Done
	msg_step_meta_set(msg, si, meta)
	tool_detail_upsert(th.id, {msg_idx = mi, step_idx = si, status = .Done, output = out, duration_ms = ms, has_exit = true})
	changed()
}
@(private = "file")
say :: proc(s: string, pace: f32 = 0.028) {
	rest := s
	for len(rest) > 0 {
		n := strings.index_byte(rest[min(1, len(rest)):], ' ')
		n = n < 0 ? len(rest) : n + 1
		th := thread()
		store_message_append_text(&th.messages[len(th.messages) - 1], rest[:n])
		changed()
		rest = rest[n:]
		hold(pace)
	}
}
@(private = "file")
finish :: proc(secs: int) {
	th := thread()
	th.messages[len(th.messages) - 1].worked_secs = secs
	th.running = false
	m.clock_id = ""
	changed()
}

// Where a line of the chat with these words is drawn.
@(private = "file")
line_at :: proc(words: string) -> (x, y: f32) {
	for &u in cgo_all_units(&g_app) {
		p := cgo_unit_place(&g_app, &u)
		if strings.contains(cgo_src(&p), words) do return g_app.words_wi.runs[u.run0].r.x + 64, (u.y0 + min(u.y1, u.y0 + 20)) * 0.5 + 2
	}
	fmt.eprintfln("no line %q", words)
	return m.w * 0.5, m.h * 0.5
}
@(private = "file")
mid :: proc(r: Rect) -> (f32, f32) {return r.x + r.w * 0.5, r.y + r.h * 0.5}

// ── The scenes ──

@(private = "file")
BATCH_OLD :: "export async function batchOf(rows: Row[], at: number, opts: Options) {\n  const sorted = sortRows(rows, opts.by)\n  return sorted.slice(at, at + SIZE)\n}"
@(private = "file")
BATCH_NEW :: "export async function exportRows(rows: Row[], opts: Options) {\n  const sorted = sortRows(rows, opts.by)\n  for (const at of batches(sorted)) {\n    await file.write(csv(sorted.slice(at, at + SIZE)))\n  }\n}"
@(private = "file")
FILE_A :: "     1\u2192import { batchOf } from './batch'\n     2\u2192import { csv } from './csv'\n     3\u2192\n     4\u2192export async function exportRows(rows: Row[], opts: Options) {\n     5\u2192  for (const at of batches(rows)) {\n     6\u2192    await file.write(csv(await batchOf(rows, at, opts)))\n     7\u2192  }\n     8\u2192}\n"
@(private = "file")
FILE_B :: "     1\u2192import { sortRows } from './sort'\n     2\u2192\n     3\u2192export const SIZE = 500\n     4\u2192\n     5\u2192export async function batchOf(rows: Row[], at: number, opts: Options) {\n     6\u2192  const sorted = sortRows(rows, opts.by)\n     7\u2192  return sorted.slice(at, at + SIZE)\n     8\u2192}\n"

// A turn shows one page at a time in one place; the answer is the last of them.
@(private = "file")
pages :: proc() {
	open_chat("export")
	hold(1.5)
	m.on = true
	hold(0.5)
	typ("It times out over 10,000 rows. Find out why and fix it")
	hold(0.25)
	field_clear(&g_app.composer_field)
	ask("It times out over 10,000 rows. Find out why and fix it")
	hold(0.5)
	reply()
	hold(0.4)
	a := step("Read src/export.ts", .Read, {tool_name = "Read", file_path = "src/export.ts"})
	step_end(a, FILE_A, 40)
	hold(0.9)
	b := step("Read src/batch.ts", .Read, {tool_name = "Read", file_path = "src/batch.ts"})
	step_end(b, FILE_B, 40)
	hold(0.9)
	code := string(BATCH_NEW)
	e := step("Edited src/export.ts", .Edit, {tool_name = "Edit", file_path = "src/export.ts", old_text = BATCH_OLD, new_text = code[:40]})
	for n := 40; n < len(code); n += 5 {
		tool_detail_upsert(thread().id, {msg_idx = len(thread().messages) - 1, step_idx = e, new_text = code[:n], status = .Running})
		g_app.client.dirty_version += 1
		fr()
		fr()
	}
	tool_detail_upsert(thread().id, {msg_idx = len(thread().messages) - 1, step_idx = e, new_text = BATCH_NEW, add = 5, del = 3, status = .Done})
	step_end(e, "ok", 900)
	hold(0.9)
	still()
	r := step("Run the export tests", .Command, {tool_name = "Bash", command = "pnpm vitest run test/export.test.ts"})
	hold(1.2)
	step_end(r, " RUN  v3.1.2\n\n \u2713 exports 50,000 rows in time\n \u2713 keeps the order people chose\n\n Test Files  6 passed (6)\n      Tests  42 passed (42)\n   Duration  6.1s", 6100)
	hold(0.9)
	say("The export no longer times out: 50,000 rows take 6.1 seconds.\n\nEvery batch sorted all the rows again. Now `exportRows` sorts them once and each batch takes its slice.\n\nAll 42 tests pass.")
	hold(0.5)
	finish(102)
	hold(2.2)
	still("end")
}

// The model's name in the composer is the picker, and its levels are on the same line.
@(private = "file")
model :: proc() {
	open_chat("receipts")
	cat := model_catalog_slice()
	g_mln = {at = -1, look = -1}
	hold(1.5)
	m.on = true
	hold(0.4)
	btn := g_mln.trigger
	enter(btn.x + 190, btn.y - 120)
	to(btn.x + 46, btn.y + btn.h * 0.5, 0.6)
	hold(0.15)
	click()
	hold(0.6)
	tx, ty := mid(model_line_tab_rect("codex"))
	to(tx, ty, 0.6, 0)
	hold(0.45)
	rows := mln_rows(cat)
	pick := picker_pick(cat, rows[1])
	g, _ := model_line_row(pick)
	to(g.hit.x + 46, g.cy, 0.6)
	hold(0.35)
	g, _ = model_line_row(pick)
	stop :: proc(g: Mln_Row_Geo, e: Effort_Level) -> f32 {
		for x := g.line.x + 1; x < g.line.x + g.line.w; x += 1 do if g.opts[mln_level_at(g.line, g.n, x)] == e do return x + 6
		return g.line.x + 6
	}
	to(stop(g, .Medium), g.cy, 0.45, 0)
	hold(0.1)
	to(stop(g, .Max), g.cy, 0.6, 0)
	hold(0.4)
	still()
	click()
	hold(0.9)
	to(m.x + 60, m.y - 90, 0.5)
	hold(0.5)
	still("end")
	leave()
	hold(0.5)
}

// Click a line of the reply and the box goes there.
@(private = "file")
line :: proc() {
	open_chat("receipts")
	hold(1.5)
	m.on = true
	hold(0.4)
	x, y := line_at("Give each receipt a key")
	enter(x + 180, y + 130)
	to(x, y, 0.6)
	hold(0.15)
	click()
	hold(0.2)
	to(min(x + 560, m.w - 22), y + 96, 0.45)
	typ("What is the key made of?")
	hold(0.35)
	x, y = line_at("idempotencyKey")
	to(x + 60, y, 0.55)
	hold(0.1)
	click()
	hold(0.2)
	to(min(x + 620, m.w - 22), y - 60, 0.45)
	typ("Does this work on the old plan?")
	hold(0.5)
	still()
	key(.Enter)
	th := thread()
	if len(th.messages) < 3 do ask("> Give each receipt a key, so a second try is the same message\n\nWhat is the key made of?\n\n> ```ts\n> idempotencyKey: `receipt-${order.id}`,\n> ```\n\nDoes this work on the old plan?")
	hold(0.7)
	reply()
	say("The key is the order number, so it stays the same on every try.\n\nYes. The old plan keeps keys for a day, and we only retry for ten minutes.", 0.034)
	finish(6)
	hold(0.5)
	leave()
	hold(1.4)
	still("end")
}

// A pane is picked up by its name, and the others make room.
@(private = "file")
title_of :: proc(id: string) -> (x, y: f32) {
	_, pi := find_split_for_agent(&g_app, idx(id))
	r := g_app.split_vis.pane_rects[max(pi, 0)]
	if s := &g_bc.slots[max(pi, 0)]; s.lay.n > 0 && r.y <= g_app.split_vis.sheet.y + 0.5 {
		n := s.lay.crumbs[s.lay.n - 1].r
		return n.x + min(40, n.w * 0.5), r.y + 18
	}
	return r.x + 110, r.y + 18
}
@(private = "file")
panes :: proc() {
	open_chat("address")
	hold(0.5)
	_ = split_put(&g_app, idx("dark"), idx("address"), m.narrow ? .Below : .Right)
	if !m.narrow do _ = split_put(&g_app, idx("sleep"), idx("dark"), .Below)
	hold(2)
	m.on = true
	hold(0.5)
	x, y := title_of("dark")
	enter(x + 60, y + 150)
	to(x, y, 0.55)
	hold(0.2)
	down()
	s := g_app.split_vis.sheet
	if m.narrow do to(s.x + s.w * 0.5, s.y + s.h * 0.12, 0.95)
	else do to(s.x + s.w * 0.14, s.y + s.h * 0.45, 0.95)
	hold(0.45)
	still()
	up()
	hold(0.9)
	if !m.narrow {
		r := row("cent")
		to(r.x + 70, r.y + r.h * 0.5, 0.7)
		hold(0.15)
		down()
		to(s.x + s.w * 0.55, s.y + s.h * 0.9, 1.0)
		hold(0.5)
		still("in")
		up()
		hold(1.1)
	}
	leave()
	hold(0.7)
	still("end")
}

// A question from a child chat comes to the one you are in; its name opens it in place.
@(private = "file")
family :: proc() {
	for &th in g_app.client.state.threads do if strings.has_suffix(th.id, "-sync") {
		tool_detail_upsert(th.id, {msg_idx = 1, step_idx = 0, kind = .Command, status = .Running, tool_name = "Bash", command = "pnpm vitest run test/sync.test.ts", started_ms = live_now_ms() - 4000, output = " RUN  v3.1.2\n\n \u2713 waits when the API says slow down\n \u2713 sends the oldest change first\n \u2713 starts again after sleep"})
	}
	open_chat("api")
	hold(2)
	m.on = true
	hold(0.7)
	o := g_fam_ask.hit.opt_r[0]
	enter(o.x + 260, o.y - 150)
	to(o.x + 90, o.y + o.h * 0.5, 0.65)
	hold(0.35)
	still()
	click()
	for _ in 0 ..< 18 do fr()
	if ti := idx("-settings"); ti >= 0 {
		for &th in g_app.client.state.threads do if strings.has_suffix(th.id, "-settings") do th.pending_ask = {}
		changed()
	}
	hold(0.8)
	d: Rect
	for q in g_fam_doors[:g_fam_door_n] do if q.agent >= 0 && strings.has_suffix(agent_id(&g_app.agents[q.agent]), "-sync") do d = q.r
	dx, dy := mid(d)
	to(dx, dy, 0.6)
	hold(0.25)
	click()
	hold(1.5)
	still("child")
	c := g_bc.slots[BC_MAIN_SLOT].lay
	if c.n > 1 {
		cx, cy := mid(c.crumbs[c.n - 2].r)
		to(cx, cy, 0.65)
		hold(0.2)
		click()
	}
	hold(0.9)
	leave()
	hold(0.8)
	still("end")
}

// Done with a chat: close it. It stays under Closed until it is wanted.
@(private = "file")
closing :: proc() {
	open_chat("export")
	hold(1.5)
	m.on = true
	hold(0.5)
	enter(m.w * 0.55, m.h * 0.55)
	for id in ([]string{"cent", "photos"}) {
		r := row(id)
		to(r.x + r.w - 22, r.y + r.h * 0.5, 0.65)
		hold(0.3)
		click()
		hold(0.55)
	}
	sg := side()
	x, y := mid(sg.sbg.closed_r)
	to(x - 40, y, 0.6)
	hold(0.1)
	click()
	hold(1.0)
	still()
	r := row("feed")
	to(r.x + 90, r.y + r.h * 0.5, 0.55)
	hold(0.2)
	click()
	hold(1.2)
	sg = side()
	x, y = mid(sg.sbg.closed_r)
	to(x - 40, y, 0.5)
	click()
	hold(0.8)
	leave()
	hold(0.6)
	still("end")
}

// What an agent changed, beside the chat where it did.
@(private = "file")
window :: proc() {
	open_chat("export")
	hold(0.5)
	repo := fmt.aprintf("%s/storefront", os.get_env("HOME", context.allocator))
	diff_view_open(&g_app, repo, false)
	p, label, err := diff_load(repo, "export", .Uncommitted, context.allocator)
	r := new(Diff_Result)
	r^ = {cwd = repo, tid = strings.clone(""), scope = .Uncommitted, patch = p, label = label, err = err}
	diff_cache_install(r)
	diff_git_status_load_now(repo)
	hold(2)
	for id in ([]string{"cent", "photos"}) do g_app.agents[idx(id)].turn = .Working
	m.on = true
	hold(0.2)
	still()
}

// A task with a time in it becomes a schedule.
@(private = "file")
schedule :: proc() {
	start_new_chat_home(&g_app, 0)
	hold(1.5)
	m.on = true
	hold(0.6)
	typ("every weekday at 9, check CI and fix flaky tests")
	hold(0.45)
	c := g_sched_ui.chip_r
	enter(c.x + c.w + 120, c.y + 110)
	to(c.x + c.w * 0.5, c.y + c.h * 0.5, 0.6)
	hold(0.2)
	click()
	hold(0.3)
	to(m.x + 90, m.y + 90, 0.5)
	leave()
	hold(0.6)
	still()
	hold(1.6)
}

// An agent goes through a page in the background; each step can be watched beside the chat.
@(private = "file")
computer :: proc() {
	open_chat("address")
	hold(0.5)
	see :: proc(n: int, action: string) {
		th := thread()
		path := fmt.tprintf("%s/%d.png", os.get_env("MEDIA_CHECKOUT", context.temp_allocator), n)
		cua_live_store_push(&g_cua_live, {
			thread_id = strings.clone(th.id), surface = strings.clone("tab:1"), host = strings.clone(""),
			url = strings.clone("http://localhost:3000/checkout"), title = strings.clone("Checkout"), action = strings.clone(action),
			image_path = strings.clone(path), step = n, ts_ms = live_now_ms(),
		})
	}
	ask("Go through checkout on localhost:3000 and send an order to a second address")
	see(1, "Opened localhost:3000")
	cua_computer_toggle(thread().id)
	reply(3)
	hold(1.5)
	m.on = true
	hold(0.9)
	outs := [6]string{"Checkout\nWhere should it go?\n\nHome, 3 Orchard Lane", "New address\n\nName, Street, Town, Postcode", "Ada Lind\n14 Harbour Street\nMillbrook\nMB2 4QT", "Where should it go?\n\nHome\nWork (selected)", "Check your order\n\nWork, 14 Harbour Street\nTotal $76.00", "Thank you\n\nOrder 1042"}
	for a, i in ([]string{"Clicked Check out", "Clicked Add another address", "Filled in the address", "Clicked Save address", "Clicked Continue", "Clicked Place order"}) {
		n := step(a, .Other, {tool_name = "cua_act"})
		hold(0.25)
		see(i + 2, a)
		step_end(n, outs[i], 250)
		hold(0.85)
		if i == 4 do still()
	}
	say("It works. I added a second address, picked it, and order 1042 went there.", 0.034)
	finish(11)
	hold(1.6)
	still("end")
}

@(test)
test_website_media :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	env :: proc(k: string) -> string {return os.get_env(k, runtime.default_allocator())}
	num :: proc(k: string) -> f32 {v, _ := strconv.parse_f32(env(k)); return v}
	m.name, m.stills = env("MEDIA_SCENE"), env("MEDIA_STILLS")
	m.w, m.h, m.narrow = num("MEDIA_W"), num("MEDIA_H"), len(env("MEDIA_NARROW")) > 0
	if len(m.name) == 0 do return
	m.s = max(2, num("MEDIA_SCALE"))
	m.pw, m.ph = int(m.w * m.s), int(m.h * m.s)
	m.px, m.first = make([]u8, m.pw * m.ph * 4), make([]u8, m.pw * m.ph * 4)
	if p := env("MEDIA_OUT"); len(p) > 0 {
		f, err := os.open(p, {.Write})
		testing.expect(t, err == nil, "the encoder's pipe")
		m.out = f
	}
	raw, _ := os.read_entire_file(env("MEDIA_POINTERS"), context.allocator)
	at := 0
	for &s in m.pointers {
		n := (cast(^[4]i32)&raw[at])^
		s = {int(n[0]), int(n[1]), int(n[2]), int(n[3]), raw[at + 16:][:n[0] * n[1] * 4]}
		at += 16 + len(s.px)
	}
	home := env("HOME")
	path := fmt.aprintf("%s/.diri-odin/state.json", home)
	g_test_data_dir = fmt.aprintf("%s/.diri-odin", home)
	models, _ := os.read_entire_file(env("MEDIA_MODELS"), context.allocator)
	if bank, ok := models_cache_decode(string(models), context.allocator); ok do models_bank()^ = bank^
	diri_os_wake_owner_only(true)
	if !testing.expect(t, diri_os_headless_init(m.s, 1.0), "Metal headless") do return
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state), "the day") do return
	g_app.client.has_state = true
	_ = ac_connect(&g_app.client)
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	g_app.dark_mode = env("MEDIA_THEME") != "light"
	g_app.usage_today.scanned = true
	g_app.usage_today.last_scan_sec = 1e9
	g_app.usage_today.label_len = copy(g_app.usage_today.label_buf[:], "$4.18")
	g_frame_now = diri_os_frame_time()
	g_frame_test_dt = 1.0 / 60
	g_marks_still, g_marks_still_fixed = false, true
	m.x, m.y = m.w * 0.5, -40

	open_chat("export")
	hold(0.1)
	for id in ([]string{"bundle", "feed"}) do sbc_close_one(&g_app, idx(id))
	if m.narrow {
		g_app.sidebar_open = false
		g_app.sidebar_open_sp = spring_init(0)
	}
	effort_clear()
	for id in ([]string{"claude-opus-5-5", "gpt-6.2-sol"}) do effort_choose(model_spec_by_id(id), .High)
	hold(12) // the note that says they were closed has gone

	switch m.name {
	case "pages": pages()
	case "model": model()
	case "line": line()
	case "panes": panes()
	case "family": family()
	case "closing": closing()
	case "window": window()
	case "schedule": schedule()
	case "computer": computer()
	}
	if m.name != "window" do home_again()
	if m.out != nil do os.close(m.out)
	fmt.eprintfln("MEDIA %s %d frames %.1f s", m.name, m.frames, f32(m.frames) / 60)
	os.exit(0) // a chat, a window's worth of state: nothing of it is put away
}
