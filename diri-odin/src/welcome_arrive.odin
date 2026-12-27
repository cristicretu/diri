package diri

import "core:fmt"
import "core:math"
import "core:slice"

// ═════════════════════════════════════════════════════════════════════════════
// THE ARRIVAL: the welcome's ribbon becomes the app.
//
// The intro writes the ribbon d (welcome_intro.odin, welcome_ribbon.odin). Then, instead of a
// page of questions, the app shows underneath and the ribbon travels, its stem first, to seven
// rings around the composer box. The rings tighten onto the box's edge and unwind into it, and
// the rows brought over show down the sidebar meanwhile. A newcomer is in the real app, cursor
// in the box, under five seconds after launch.
//
// One line then sits at the foot of the new-chat page (first_line_*): where the rows came from,
// each source a word that takes its rows back or brings them again; a backup to restore; the
// theme. It goes once the person leaves the page.
//
// Cost: a few thousand quads for about a second and a half, once. Nothing at rest; the line is
// a few words of text while the new-chat page is open.
// ═════════════════════════════════════════════════════════════════════════════

ARRIVE_AT :: f32(3.3) // intro time the ribbon leaves: its tail has landed and the chord rung
ARRIVE_GO :: f32(0.8) // the ribbon's trip to the box
ARRIVE_TIGHTEN :: f32(0.55) // the rings start closing on the box's edge
ARRIVE_UNWIND :: f32(0.78) // and start unwinding into it
ARRIVE_UNWIND_LEN :: f32(0.42)
ARRIVE_VEIL_AT :: f32(0.34)
ARRIVE_VEIL :: f32(0.3)
ARRIVE_ROWS_AT :: f32(0.42) // the first row shows
ARRIVE_ROW_STAGGER :: f32(0.03)
ARRIVE_HOLD_MAX :: f32(1.2) // waits this long for the import, then goes anyway
ARRIVE_ROW_IN :: f32(0.18)
ARRIVE_SEEN_MAX :: 64

Arrive_Seen :: struct {
	agent:  int,
	group:  int,
	y:      f32,
	landed: f32, // arrival time it shows; < 0 not yet known
}

Arrive_State :: struct {
	on:       bool,
	flying:   bool,
	t:        f32, // time since the ribbon left
	hold:     f32,
	intro_t:  f32, // the intro's clock, carried on so the ribbon keeps breathing
	reduce:   bool,
	skipped:  bool,
	seen:     [ARRIVE_SEEN_MAX]Arrive_Seen,
	seen_n:   int,
	box:      Rect,
	box_ok:   bool,
	end:      f32, // arrival time everything has landed
	group_at: [MAX_GROUPS]f32, // arrival time each project's first row shows; < 0 not yet
}

g_arrive: Arrive_State

arrive_active :: proc() -> bool {return g_arrive.on}

// Called by the welcome when the intro reaches ARRIVE_AT (or is skipped): the welcome closes, the
// app draws underneath, and the ribbon is taken over from here.
arrive_begin :: proc(app: ^App_State, th: ^Theme, w, h, intro_t: f32, skipped: bool) {
	a := &g_arrive
	a^ = {}
	a.on = true
	a.intro_t = intro_t
	a.reduce = wl.reduce
	a.skipped = skipped
	for &g in a.group_at do g = -1
	diri_os_request_render()
}

// ── Hooks the app calls while drawing ────────────────────────────────────────

// The new-chat page's composer box, every frame it is laid out.
arrive_note_box :: proc(r: Rect) {
	if !g_arrive.on do return
	g_arrive.box = r
	g_arrive.box_ok = r.w > 0 && r.h > 0
}

// A sidebar row about to be drawn: how visible it is (0 = not yet). Rows are noted while the
// ribbon holds, so they can show top to bottom.
arrive_row_alpha :: proc(agent, group: int, icon_x, icon_y: f32, in_view: bool) -> f32 {
	a := &g_arrive
	if !a.on do return 1
	if !a.flying {
		if in_view && a.seen_n < ARRIVE_SEEN_MAX && !arrive_seen_has(agent) {
			a.seen[a.seen_n] = {agent = agent, group = group, y = icon_y, landed = -1}
			a.seen_n += 1
		}
		return a.skipped || a.reduce ? 1 : 0
	}
	for s in a.seen[:a.seen_n] {
		if s.agent != agent do continue
		return wl_ease_out((a.t - s.landed) / ARRIVE_ROW_IN)
	}
	// Out of view, or past the first 64: shows with the last of them.
	return wl_ease_out((a.t - a.end + ARRIVE_ROW_IN) / ARRIVE_ROW_IN)
}

// A project's name in the sidebar shows with its first row.
arrive_group_alpha :: proc(group: int) -> f32 {
	a := &g_arrive
	if !a.on do return 1
	if !a.flying do return a.skipped || a.reduce ? 1 : 0
	if group < 0 || group >= MAX_GROUPS do return 1
	at := a.group_at[group]
	if at < 0 do at = a.end - ARRIVE_ROW_IN
	return wl_ease_out((a.t - at) / ARRIVE_ROW_IN)
}

@(private = "file")
arrive_seen_has :: proc(agent: int) -> bool {
	for s in g_arrive.seen[:g_arrive.seen_n] do if s.agent == agent do return true
	return false
}

// Fades what was drawn since `from` (a row, a header) by `k`.
arrive_fade_since :: proc(dl: ^Draw_List, from: i32, k: f32) {
	if k >= 1 do return
	for i in from ..< dl.count {
		q := &dl.quads[i]
		q.a *= k
		q.border_a *= k
	}
}

// ── The frame ────────────────────────────────────────────────────────────────

// Drawn over the whole app, last. Returns whether another frame is needed.
arrive_frame :: proc(app: ^App_State, dl: ^Draw_List, th: ^Theme, w, h, dt: f32) -> bool {
	a := &g_arrive
	if !a.on do return false
	a.intro_t += dt
	if wl.audio_on && wl.audio_fade {
		wl.audio_vol = max(0, wl.audio_vol - dt / 0.6)
		diri_os_audio_set_volume(wl.audio_vol)
		if wl.audio_vol <= 0 {
			diri_os_audio_stop()
			wl.audio_on = false
		}
	}

	if !a.flying {
		a.hold += dt
		// Rows are drawn once the import has run; give it a moment, never long.
		ready := (!wl_import.running && !wl_import.waiting_for_scan) || a.hold > ARRIVE_HOLD_MAX
		if ready && a.box_ok && a.hold > 0.05 {
			arrive_plan()
			a.flying = true
		}
	} else {
		a.t += dt
	}

	bg := th.surfaces[0]
	bg[3] = 1
	quick := a.skipped || a.reduce
	if quick {
		// Reduce Motion fades the ribbon into the cover, then the cover; a skip has neither.
		gone := a.skipped ? f32(1) : wl_smooth(a.t / 0.2)
		veil := a.skipped ? 1 - wl_ease_out(a.t / 0.2) : 1 - wl_smooth((a.t - 0.2) / 0.2)
		if !a.flying do veil, gone = 1, 0
		if veil > 0 {
			c := bg
			c[3] = veil
			draw_rect(dl, Rect{-2, -2, w + 4, h + 4}, c, 0)
		}
		if gone < 1 {
			rib_draw_intro(dl, w, h, 0, from = -1, dur = 0.5)
			c := bg
			c[3] = gone
			draw_rect(dl, Rect{-2, -2, w + 4, h + 4}, c, 0)
		}
		if a.flying && veil <= 0 && gone >= 1 && a.t >= a.end do arrive_finish()
		return true
	}

	// The cover the intro drew, going as the ribbon leaves for the box.
	veil := a.flying ? 1 - wl_ease_out((a.t - ARRIVE_VEIL_AT) / ARRIVE_VEIL) : 1
	if veil > 0 {
		c := bg
		c[3] = veil
		draw_rect(dl, Rect{-2, -2, w + 4, h + 4}, c, 0)
	}

	if !a.flying {
		rib_draw_intro(dl, w, h, a.intro_t)
		return true
	}

	pts: [RIB_M + 1][2]f32
	wd := rib_width(w, h)
	b := a.box
	rad := min(b.h * 0.5, 18)
	go := a.t / ARRIVE_GO
	tight := wl_smooth((a.t - ARRIVE_TIGHTEN) / 0.35)
	edge := mix_rgb(th.surfaces[0], th.border_strong, th.border_strong[3], 1)
	for n in 0 ..< RIB_N {
		// Each strand's ring sits a little further out than the one before, until they close in.
		q := (5 + f32(n) * 4.5 + math.sin(a.intro_t * 1.4 - f32(n) * 0.55) * 1.5) * (1 - tight)
		for i in 0 ..= RIB_M {
			f := f32(i) / RIB_M
			k := wl_smooth(go * 1.55 - f * 0.42 - f32(n) * 0.022)
			from := rib_pose_d(n, i, w, h, a.intro_t)
			to := rib_round(b.x - q, b.y - q, b.w + 2 * q, b.h + 2 * q, rad + q, f)
			pts[i] = from + (to - from) * k
		}
		// Unwinding: the strand's start runs round after its end, into the box.
		cut := wl_smooth((a.t - ARRIVE_UNWIND - f32(n) * 0.025) / ARRIVE_UNWIND_LEN)
		// Closing in, the strands take the box's own edge, so what unwinds leaves the box as it is.
		sw := wd * (1 - 0.35 * tight)
		col := mix_rgb(RIB_EMBER[n], edge, wl_smooth((a.t - ARRIVE_TIGHTEN - 0.1) / 0.3), 1)
		rib_stroke(dl, pts[:], cut * RIB_M, RIB_M, sw, col, w, h)
	}
	if a.t >= a.end do arrive_finish()
	return true
}

arrive_finish :: proc() {
	g_arrive.on = false
	diri_os_request_render()
}

// When each row shows: top to bottom, as the ribbon passes over on its way to the box.
@(private = "file")
arrive_plan :: proc() {
	a := &g_arrive
	unwound := ARRIVE_UNWIND + f32(RIB_N - 1) * 0.025 + ARRIVE_UNWIND_LEN
	if a.skipped || a.reduce {
		for &s in a.seen[:a.seen_n] do s.landed = 0
		for &g in a.group_at do g = 0
		a.end = a.skipped ? 0.2 : 0.4
		return
	}
	slice.sort_by(a.seen[:a.seen_n], proc(x, y: Arrive_Seen) -> bool {return x.y < y.y})
	last: f32 = ARRIVE_ROWS_AT
	for &s, k in a.seen[:a.seen_n] {
		s.landed = ARRIVE_ROWS_AT + ARRIVE_ROW_STAGGER * f32(k)
		last = s.landed
		if s.group >= 0 && s.group < MAX_GROUPS && a.group_at[s.group] < 0 do a.group_at[s.group] = s.landed
	}
	a.end = max(unwound, last + ARRIVE_ROW_IN)
}

// ═════════════════════════════════════════════════════════════════════════════
// THE FIRST LINE, at the foot of the new-chat page after a first run.
//
//   Brought over your work from Diri 1.0, your agent history, herdr and Rex   Restore from backup…   ● ● ● ● ● ●
//   Coming from another Mac? Restore from backup…   ● ● ● ● ● ●            (nothing to bring over)
//
// A source's name takes what it brought back out of the sidebar (struck through) or brings it
// again. Pointing at one says Diri only reads them. The dots are the theme: pointing previews it
// on the whole window, clicking keeps it. A backup is chosen, confirmed and restored in the line.
// ═════════════════════════════════════════════════════════════════════════════

First_Line_Hit :: enum u8 {
	None,
	Source,
	Restore,
	Backup_Go,
	Backup_Cancel,
	Theme,
}

First_Line :: struct {
	on:         bool,
	off:        [Wl_Source]bool,
	hit_r:      [16]Rect,
	hit_k:      [16]First_Line_Hit,
	hit_v:      [16]int,
	hit_n:      int,
	hover:      int, // index into hits, -1 none
	preview:    int, // theme preset being previewed, -1 none
	kept:       Theme_Preset,
	shown:      bool, // drawn on the page this frame
	counted:    bool, // its first showing was marked (analytics.odin)
}

g_first: First_Line

FL_PT :: f32(12.5)
FL_GAP :: f32(26)

FL_COPY := [Locale][7]string{
	.EN = {"Brought over your work from ", "", ", ", " and ", "your agent history", "Restore", "Coming from another Mac?"},
	.ES = {"Se trajo tu trabajo de ", "", ", ", " y ", "tu historial de agentes", "Restaurar", "¿Vienes de otro Mac?"},
	.ZH = {"已从 ", " 导入你的工作", "、", "和", "智能体历史", "恢复", "从另一台 Mac 过来？"},
	.JA = {"", " から作業を引き継ぎました", "、", "、", "エージェント履歴", "復元", "別の Mac から移行しますか？"},
	.KO = {"", "에서 작업을 가져왔습니다", ", ", " 및 ", "에이전트 기록", "복원", "다른 Mac에서 옮기시나요?"},
}

first_line_begin :: proc() {
	g_first = {}
	g_first.on = true
	g_first.hover = -1
	g_first.preview = -1
	g_first.kept = g_app.theme_preset
}

@(private = "file")
fl_source_name :: proc(s: Wl_Source, loc: Locale) -> string {
	switch s {
	case .Diri1:   return WL_COPY[loc][.Src_Diri1]
	case .History: return FL_COPY[loc][4]
	case .T3:      return "T3 Code"
	case .Herdr:   return WL_COPY[loc][.Src_Herdr]
	case .Rex:     return WL_COPY[loc][.Src_Rex]
	}
	return ""
}

@(private = "file")
fl_hit :: proc(r: Rect, k: First_Line_Hit, v: int) {
	f := &g_first
	if f.hit_n >= len(f.hit_r) do return
	f.hit_r[f.hit_n], f.hit_k[f.hit_n], f.hit_v[f.hit_n] = r, k, v
	f.hit_n += 1
}

// Every frame the app draws its page. `sheet` is the main pane. Leaves the line for good once the
// person is somewhere other than the new-chat page.
first_line_draw :: proc(app: ^App_State, dl: ^Draw_List, th: ^Theme, sheet: Rect, mx, my: f32, blocked: bool) -> bool {
	f := &g_first
	f.hit_n = 0
	f.shown = false
	if !f.on do return false
	if !hd_on_home(app) && !arrive_active() {
		first_line_end(app)
		return false
	}
	wl_backup_poll()
	loc := app.locale
	y := sheet.y + sheet.h - 36
	box := Rect{sheet.x, y, sheet.w, 22}
	f.hover = -1
	f.shown = true

	// The line is built twice: measured, then drawn centred.
	Part :: struct {text: string, kind: First_Line_Hit, v: int, gap_before: f32, strike: bool}
	parts := make([dynamic]Part, 0, 16, context.temp_allocator)
	bk := &g_wl_bk
	hint := ""
	switch bk.phase {
	case .Idle:
		srcs := make([dynamic]Wl_Source, 0, 4, context.temp_allocator)
		if wl.plan_ready do for s in Wl_Source do if wl_plan_found(&wl.plan, s) do append(&srcs, s)
		if len(srcs) > 0 {
			append(&parts, Part{text = FL_COPY[loc][0]})
			for s, i in srcs {
				if i > 0 do append(&parts, Part{text = i == len(srcs) - 1 ? FL_COPY[loc][3] : FL_COPY[loc][2]})
				append(&parts, Part{text = fl_source_name(s, loc), kind = .Source, v = int(s), strike = f.off[s]})
			}
			if len(FL_COPY[loc][1]) > 0 do append(&parts, Part{text = FL_COPY[loc][1]})
		} else {
			// A new Mac with nothing to bring over: what's left is a move from another one.
			append(&parts, Part{text = FL_COPY[loc][6]})
		}
		append(&parts, Part{text = WL_COPY[loc][.Backup_Choose], kind = .Restore, gap_before = len(srcs) > 0 ? FL_GAP : 7})
		if !f.counted && wl.plan_ready {
			f.counted = true
			analytics_mark(len(srcs) > 0 ? "welcome.line_sources" : "welcome.line_empty")
		}
		if len(bk.err) > 0 do hint = bk.err
	case .Preview:
		append(&parts, Part{text = wl_backup_summary()})
		append(&parts, Part{text = FL_COPY[loc][5], kind = .Backup_Go, gap_before = 14})
		append(&parts, Part{text = WL_COPY[loc][.Backup_Cancel], kind = .Backup_Cancel, gap_before = 12})
		if bk.reloc do hint = fmt.tprintf(WL_COPY[loc][.Backup_Reloc], bk.manifest.source_home, bk.to_home)
		if len(bk.err) > 0 do hint = bk.err
	case .Restoring:
		append(&parts, Part{text = WL_COPY[loc][.Backup_Restoring]})
	case .Restored:
		append(&parts, Part{text = WL_COPY[loc][.Backup_Restored]})
		if bk.pending_wt > 0 do hint = wl_singular_ones(fmt.tprintf(WL_COPY[loc][.Backup_Pending_Wt], bk.pending_wt))
	}

	sw := f32(14)
	sgap := f32(9)
	themes_w := f32(len(Theme_Preset)) * sw + f32(len(Theme_Preset) - 1) * sgap
	total: f32 = 0
	for p in parts do total += p.gap_before + measure_text(p.text, FL_PT)
	show_themes := bk.phase == .Idle && g_themes.selected < 0
	if show_themes do total += FL_GAP + themes_w
	// A narrow window: the theme goes first, then the backup, never the sources.
	if total > sheet.w - 48 && show_themes {
		show_themes = false
		total -= FL_GAP + themes_w
	}
	x := sheet.x + (sheet.w - total) * 0.5
	start := x
	p_th := blades_panel_theme(th) // skin_blades.odin
	th := &p_th
	for p in parts {
		x += p.gap_before
		tw := measure_text(p.text, FL_PT)
		r := Rect{x - 3, box.y, tw + 6, box.h}
		col := th.text_muted
		if p.kind != .None {
			fl_hit(r, p.kind, p.v)
			hot := !blocked && rect_contains(r, mx, my)
			if hot do f.hover = f.hit_n - 1
			col = hot ? th.text : th.text_secondary
			if p.kind == .Source {
				if hot do hint = WL_COPY[loc][.Import_Body]
				if p.strike do col = th.text_muted
				line := th.border_strong
				if hot do line = th.text_muted
				uy := box.y + box.h * 0.5 + FL_PT * 0.35 + 3
				if p.strike {
					draw_rect(dl, Rect{x, box.y + box.h * 0.5 - 0.5, tw, 1}, th.text_muted, 0)
				} else {
					draw_rect(dl, Rect{x, uy, tw, 1}, line, 0)
				}
			}
		}
		draw_text_centered_y(dl, p.text, x, box, FL_PT, col)
		x += tw
	}
	if show_themes {
		x += FL_GAP
		dark := th.dark
		for i in 0 ..< len(Theme_Preset) {
			r := Rect{x + f32(i) * (sw + sgap), box.y + (box.h - sw) * 0.5, sw, sw}
			hr := rect_inset(r, -4)
			fl_hit(hr, .Theme, i)
			hot := !blocked && rect_contains(hr, mx, my)
			if hot do f.hover = f.hit_n - 1
			bt := theme_build(Theme_Preset(i), dark, true)
			theme_swatch_paint(dl, r, opaque_color(bt.surfaces[1]), bt.primary_bg, Theme_Preset(i) == f.kept, hot, th)
		}
	}
	if len(hint) > 0 {
		hw := measure_text(hint, 12)
		draw_text_centered_y(dl, hint, sheet.x + (sheet.w - hw) * 0.5, Rect{sheet.x, box.y - 22, sheet.w, 18}, 12, th.text_muted)
	}
	_ = start

	// Pointing at a theme dot shows it on the whole window; leaving puts back the one kept.
	want := -1
	if f.hover >= 0 && f.hit_k[f.hover] == .Theme do want = f.hit_v[f.hover]
	if want != f.preview {
		f.preview = want
		p := want >= 0 ? Theme_Preset(want) : f.kept
		if app.theme_preset != p {
			app.theme_preset = p
			themes_bump()
		}
	}
	return bk.phase == .Restoring
}

first_line_hover_pointer :: proc(x, y: f32) -> bool {
	f := &g_first
	if !f.on || !f.shown do return false
	for r in f.hit_r[:f.hit_n] do if rect_contains(r, x, y) do return true
	return false
}

first_line_mouse_down :: proc(app: ^App_State, x, y: f32) -> bool {
	f := &g_first
	if !f.on || !f.shown do return false
	for r, i in f.hit_r[:f.hit_n] {
		if !rect_contains(r, x, y) do continue
		switch f.hit_k[i] {
		case .None:
		case .Source:
			s := Wl_Source(f.hit_v[i])
			f.off[s] = !f.off[s]
			if f.off[s] do analytics_mark("welcome.took_back")
			wl_sfx(.Toggle)
			wl_import_source_set(app, s, !f.off[s])
		case .Restore:
			analytics_mark("welcome.restore_chosen")
			wl_backup_choose()
		case .Backup_Go:
			analytics_mark("welcome.restore_started")
			wl_backup_confirm()
		case .Backup_Cancel:
			wl_backup_reset()
		case .Theme:
			wl_sfx(.Swatch, f.hit_v[i])
			analytics_mark("welcome.theme_picked")
			f.kept = Theme_Preset(f.hit_v[i])
			f.preview = f.hit_v[i]
			app.theme_preset = f.kept
			themes_bump()
			persist_prefs_to_daemon(app)
		}
		diri_os_request_render()
		return true
	}
	return false
}

first_line_end :: proc(app: ^App_State) {
	f := &g_first
	if !f.on do return
	if app.theme_preset != f.kept {
		app.theme_preset = f.kept
		themes_bump()
	}
	f.on = false
	f.shown = false
}

