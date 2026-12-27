package diri

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"

// The Scheduled page's question about a schedule Diri 1.0 still runs.
//
// A schedule imported from 1.0 is paused here ("Waiting for Diri 1.0 to close") and the daemon turns
// it on once 1.0 has closed (diri1_takeover.odin). Turning it on sooner asks first: pause it in 1.0
// (one schedule, through 1.0's socket: d1_pause_one) or run it in both.

Sched_D1_Stage :: enum u8 {
	Closed,
	Ask,
	Working,
}

Sched_D1_State :: struct {
	stage:     Sched_D1_Stage,
	id:        [64]u8,
	id_len:    int,
	err:       [256]u8,
	err_len:   int,
	sheet_r:   Rect,
	pause_r:   Rect,
	both_r:    Rect,
	cancel_r:  Rect,
	work_err:  string, // set off the main thread, read in the done callback
	arena:     virtual.Arena,
	arena_ok:  bool,
}

g_sched_d1: Sched_D1_State

sched_d1_ask :: proc(id: string) {
	l := &g_sched_d1
	l.stage = .Ask
	l.id_len = set_buf(l.id[:], id)
	l.err_len = 0
}

sched_d1_asking :: proc() -> bool { return g_sched_d1.stage != .Closed }

// ── Diri 1.0: pause just this one ───────────────────────────────────────────

// Pauses the Diri 1.0 schedule that Odin's `odin_id` was imported from, through 1.0's socket.
// "" on success.
d1_pause_one :: proc(sock, odin_id: string) -> string {
	list, err := d1_rpc_list(sock, context.temp_allocator)
	if len(err) > 0 do return err
	for &s in list {
		if d1_odin_id(s.id) != odin_id do continue
		if s.enabled {
			if e := d1_rpc_set_enabled(sock, &s, false); len(e) > 0 do return e
		}
		return ""
	}
	return "Diri 1.0 doesn't have it anymore"
}

@(private = "file")
d1_pause_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	l := &g_sched_d1
	if !l.arena_ok {
		_ = virtual.arena_init_growing(&l.arena)
		l.arena_ok = true
	}
	al := virtual.arena_allocator(&l.arena)
	free_all(al)
	e := d1_pause_one(d1m_sock(), string(l.id[:l.id_len]))
	l.work_err = strings.clone(e, al)
}

@(private = "file")
d1_pause_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	sched_d1_pause_finish(&g_app, g_sched_d1.work_err)
}

// After 1.0 answered: on success Odin's copy turns on; otherwise the prompt says why and stays.
sched_d1_pause_finish :: proc(app: ^App_State, err: string) {
	l := &g_sched_d1
	id := string(l.id[:l.id_len])
	if len(err) == 0 {
		_ = sched_client_send(app, d1_set_line(id, false, "", context.temp_allocator))
		if si := sched_ui_find(id); si >= 0 do g_sched_ui.list[si].paused = false
		l.stage = .Closed
	} else {
		l.stage = .Ask
		l.err_len = set_buf(l.err[:], fmt.tprintf(D1_ASK[app.locale][.Error], err))
	}
	diri_os_request_render()
}

sched_d1_choose :: proc(app: ^App_State, pause_in_d1: bool) {
	l := &g_sched_d1
	if l.stage != .Ask do return
	id := string(l.id[:l.id_len])
	if !pause_in_d1 {
		// Both: Odin's copy turns on, 1.0 keeps its own.
		_ = sched_client_send(app, d1_set_line(id, false, "", context.temp_allocator))
		if si := sched_ui_find(id); si >= 0 do g_sched_ui.list[si].paused = false
		l.stage = .Closed
		diri_os_request_render()
		return
	}
	l.stage = .Working
	l.err_len = 0
	when ODIN_TEST do return
	if g_d1m.fixture do return
	diri_os_dispatch_async_bg(d1_pause_work, d1_pause_done, nil)
	diri_os_request_render()
}

// ── The Diri 1.0 question ───────────────────────────────────────────────────

D1_Ask_Str :: enum u8 {
	Title, // %s
	Body,
	Working,
	Pause,
	Both,
	Error, // %s
}

D1_ASK := [Locale][D1_Ask_Str]string {
	.EN = {
		.Title = "“%s” is still on in Diri 1.0",
		.Body = "Turning it on here too runs each task twice. Pause it in Diri 1.0 to run it only here.",
		.Working = "Pausing it in Diri 1.0…", .Pause = "Pause in Diri 1.0", .Both = "Turn on in both",
		.Error = "Diri 1.0 didn't pause it: %s.",
	},
	.ES = {
		.Title = "“%s” sigue activa en Diri 1.0",
		.Body = "Si también la activas aquí, cada tarea se ejecuta dos veces. Ponla en pausa en Diri 1.0 para ejecutarla solo aquí.",
		.Working = "Poniéndola en pausa en Diri 1.0…", .Pause = "Pausar en Diri 1.0", .Both = "Activar en ambas",
		.Error = "Diri 1.0 no la puso en pausa: %s.",
	},
	.ZH = {
		.Title = "“%s”在 Diri 1.0 中仍处于启用状态",
		.Body = "在这里也启用会让每个任务运行两次。在 Diri 1.0 中暂停它，即可只在这里运行。",
		.Working = "正在 Diri 1.0 中暂停…", .Pause = "在 Diri 1.0 中暂停", .Both = "两边都启用",
		.Error = "Diri 1.0 未能暂停：%s。",
	},
	.JA = {
		.Title = "「%s」は Diri 1.0 でまだオンです",
		.Body = "ここでもオンにすると各タスクが 2 回実行されます。ここだけで実行するには Diri 1.0 側で一時停止してください。",
		.Working = "Diri 1.0 で一時停止中…", .Pause = "Diri 1.0 で一時停止", .Both = "両方でオンにする",
		.Error = "Diri 1.0 で一時停止できませんでした：%s。",
	},
	.KO = {
		.Title = "“%s” 일정이 Diri 1.0에서 아직 켜져 있습니다",
		.Body = "여기서도 켜면 각 작업이 두 번 실행됩니다. 여기서만 실행하려면 Diri 1.0에서 일시 중지하세요.",
		.Working = "Diri 1.0에서 일시 중지 중…", .Pause = "Diri 1.0에서 일시 중지", .Both = "둘 다 켜기",
		.Error = "Diri 1.0에서 일시 중지하지 못했습니다: %s.",
	},
}

// The "still on in Diri 1.0" prompt, centred over the page.
sched_d1_prompt_draw :: proc(dl: ^Draw_List, sheet: Rect, loc: Locale, th: ^Theme, mx, my: f32) {
	l := &g_sched_d1
	w := &D1_ASK[loc]
	l.pause_r = {}
	l.both_r = {}
	l.cancel_r = {}
	if l.stage == .Closed do return
	si := sched_ui_find(string(l.id[:l.id_len]))
	if si < 0 {
		l.stage = .Closed
		return
	}
	s := &g_sched_ui.list[si]
	pad: f32 = 24
	sw := min(f32(440), sheet.w - 40)
	cw := sw - pad * 2
	body := w[.Body]
	if l.stage == .Working do body = w[.Working]
	err := string(l.err[:l.err_len])
	lines: [16]Wrapped_Line
	bh := f32(max(1, wrap_text_lines(body, cw, 13.5, .Regular, lines[:]))) * 19
	eh: f32 = 0
	if len(err) > 0 do eh = f32(max(1, wrap_text_lines(err, cw, 12.5, .Regular, lines[:]))) * 18 + 8
	h := pad + 24 + 10 + bh + eh + 22 + 32 + pad
	sr := Rect{sheet.x + (sheet.w - sw) * 0.5, sheet.y + max(40, (sheet.h - h) * 0.4), sw, h}
	l.sheet_r = sr
	draw_rect(dl, sheet, th.backdrop, chrome_mac() ? skin_sheet_radius(th) : 0)
	draw_surface(dl, sr, 5, 16.0, th, 3)
	old := clip_push(dl, sr)
	defer dl.clip = old
	x := sr.x + pad
	y := sr.y + pad
	draw_text_ellipsized(dl, fmt.tprintf(w[.Title], s.name), x, Rect{x, y, cw, 24}, cw, 15, skin_task_title_color(th), .Medium)
	y += 34
	y += draw_text_wrapped(dl, body, x, y, cw, 13.5, 19, th.text_secondary, .Regular)
	if len(err) > 0 {
		y += 8
		y += draw_text_wrapped(dl, err, x, y, cw, 12.5, 18, sbg_failed_color(th), .Regular)
	}
	if l.stage != .Ask do return
	by := sr.y + sr.h - 14 - 28
	skin_draw_dialog_footer(dl, sr, by - 11, th)
	bx := sr.x + sr.w - pad
	{
		lbl := w[.Pause]
		bw := measure_text(lbl, 13, .Medium) + 32
		r := Rect{bx - bw, by, bw, 28}
		l.pause_r = r
		draw_ff_button(dl, r, lbl, .Primary, th, .Compact, rect_contains(r, mx, my), false, false)
		bx -= bw + 8
	}
	{
		lbl := w[.Both]
		bw := measure_text(lbl, 13, .Regular) + 28
		r := Rect{bx - bw, by, bw, 28}
		l.both_r = r
		draw_ff_button(dl, r, lbl, .Outline, th, .Compact, rect_contains(r, mx, my), false, false)
		bx -= bw + 8
	}
	{
		lbl := sched_tr(loc, .Cancel)
		bw := measure_text(lbl, 13, .Regular) + 28
		r := Rect{bx - bw, by, bw, 28}
		l.cancel_r = r
		draw_ff_button(dl, r, lbl, .Ghost, th, .Compact, rect_contains(r, mx, my), false, false)
	}
}

sched_d1_event :: proc(app: ^App_State, ev: Event) -> bool {
	l := &g_sched_d1
	if l.stage == .Closed do return false
	#partial switch ev.kind {
	case .Key_Down:
		if ev.mods & MOD_CMD != 0 do return false
		if ev.key == .Escape && l.stage == .Ask do l.stage = .Closed
		if ev.key == .Enter && l.stage == .Ask do sched_d1_choose(app, true)
		return true
	case .Mouse_Down:
		if !rect_contains(g_sched_ui.sheet_r, ev.x, ev.y) do return false
		switch {
		case rect_contains(l.pause_r, ev.x, ev.y):  sched_d1_choose(app, true)
		case rect_contains(l.both_r, ev.x, ev.y):   sched_d1_choose(app, false)
		case rect_contains(l.cancel_r, ev.x, ev.y): l.stage = .Closed
		case !rect_contains(l.sheet_r, ev.x, ev.y): if l.stage == .Ask do l.stage = .Closed
		}
		return true
	case .Text, .IME_Marked, .Scroll:
		return true
	}
	return false
}
