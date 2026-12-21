package diri

import "core:fmt"
import "core:math"
import "core:slice"

// ═════════════════════════════════════════════════════════════════════════════
// THE ARRIVAL: the welcome's mark becomes the app.
//
// The intro writes the d (welcome_intro.odin). Then, instead of a page of questions, its dots
// leave in stroke order: the right-hand stem streams into the sidebar, one dot per row that was
// brought over, and each row shows as its dot lands; the rest trace the composer box. A newcomer
// is in the real app, cursor in the box, a little over three seconds after launch.
//
// One line then sits at the foot of the new-chat page (first_line_*): where the rows came from,
// each source a word that takes its rows back or brings them again; a backup to restore; the
// theme. It goes once the person leaves the page.
//
// Cost: about 200 rects for under a second, once. Nothing at rest; the line is a few words of
// text while the new-chat page is open.
// ═════════════════════════════════════════════════════════════════════════════

ARRIVE_AT :: f32(3.3) // intro time the dots leave: the mark has locked and warmed
ARRIVE_FLY :: f32(0.46)
ARRIVE_SWEEP :: f32(0.16) // the bowl unrolls around the box over this long
ARRIVE_ROW_STAGGER :: f32(0.018)
ARRIVE_HOLD_MAX :: f32(1.2) // waits this long for the import, then flies anyway
ARRIVE_VEIL :: f32(0.34)
ARRIVE_ROW_IN :: f32(0.18)
ARRIVE_SEEN_MAX :: 64

Arrive_Dot :: struct {
	x0, y0, r0: f32,
	col:        Color,
	ord:        f32, // along the stroke, 0..1
	tx, ty, tr: f32,
	delay:      f32,
	slot:       int, // the row it lands on (index into seen), or -1: the box
}

Arrive_Seen :: struct {
	agent:  int,
	group:  int,
	x, y:   f32, // the row's icon
	landed: f32, // flight time it landed; < 0 not yet
}

Arrive_State :: struct {
	on:       bool,
	flying:   bool,
	t:        f32, // flight time
	hold:     f32,
	intro_t:  f32, // the intro's clock, carried on for its field's dissolve
	reduce:   bool,
	skipped:  bool,
	dots:     [dynamic]Arrive_Dot,
	seen:     [ARRIVE_SEEN_MAX]Arrive_Seen,
	seen_n:   int,
	box:      Rect,
	box_ok:   bool,
	end:      f32, // flight time everything has landed
	group_at: [MAX_GROUPS]f32, // flight time each project's first row landed; < 0 not yet
}

g_arrive: Arrive_State

arrive_active :: proc() -> bool {return g_arrive.on}

// Called by the welcome when the intro reaches ARRIVE_AT (or is skipped): the welcome closes, the
// app draws underneath, and the mark's dots are taken over from here.
arrive_begin :: proc(app: ^App_State, th: ^Theme, w, h, intro_t: f32, skipped: bool) {
	a := &g_arrive
	delete(a.dots)
	a^ = {}
	a.on = true
	a.intro_t = intro_t
	a.reduce = wl.reduce
	a.skipped = skipped
	for &g in a.group_at do g = -1
	if !skipped && !wl.reduce do arrive_capture_mark(th, w, h, intro_t)
	diri_os_request_render()
}

// The mark's dots exactly as the intro drew them at `t` (same grid, same coverage, same warmth).
@(private = "file")
arrive_capture_mark :: proc(th: ^Theme, w, h, t: f32) {
	s := max(f32(20), math.round(math.sqrt(w * h / 2300)))
	s = max(f32(8), min(s, math.floor(h * 0.62 / f32(WL_MARK_H)), math.floor(w * 0.62 / f32(WL_MARK_W))))
	cols := int(w / s) + 2
	rows := int(h / s) + 2
	ox := (w - f32(cols - 1) * s) * 0.5
	oy := (h - f32(rows - 1) * s) * 0.5
	mx0 := cols / 2 - WL_MARK_W / 2
	my0 := rows / 2 - WL_MARK_H / 2
	for j in 0 ..< WL_MARK_H {
		for i in 0 ..< WL_MARK_W {
			cov := wl_mark_cov(i, j)
			if cov <= 0 do continue
			n := wl_hash01(i + mx0, j + my0)
			col := th.text
			warm := 0.55 * wl_smooth((t - WL_INTRO_LOCK - 0.1 - 0.25 * n) / 0.7)
			e := wl_ember(f32(j) / f32(WL_MARK_H - 1))
			for k in 0 ..< 3 do col[k] += (e[k] - col[k]) * warm
			append(&g_arrive.dots, Arrive_Dot{
				x0 = ox + f32(i + mx0) * s,
				y0 = oy + f32(j + my0) * s,
				r0 = s * (0.16 + 0.2 * cov),
				col = col,
				ord = wl_mark_order(i, j),
				slot = -1,
			})
		}
	}
}

// ── Hooks the app calls while drawing ────────────────────────────────────────

// The new-chat page's composer box, every frame it is laid out.
arrive_note_box :: proc(r: Rect) {
	if !g_arrive.on do return
	g_arrive.box = r
	g_arrive.box_ok = r.w > 0 && r.h > 0
}

// A sidebar row about to be drawn: how visible it is (0 = not yet). Rows are noted while the
// mark holds, so the dots fly to where rows really are.
arrive_row_alpha :: proc(agent, group: int, icon_x, icon_y: f32, in_view: bool) -> f32 {
	a := &g_arrive
	if !a.on do return 1
	if !a.flying {
		if in_view && a.seen_n < ARRIVE_SEEN_MAX && !arrive_seen_has(agent) {
			a.seen[a.seen_n] = {agent = agent, group = group, x = icon_x, y = icon_y, landed = -1}
			a.seen_n += 1
		}
		return a.skipped || a.reduce ? 1 : 0
	}
	for &s in a.seen[:a.seen_n] {
		if s.agent != agent do continue
		if s.landed < 0 do return 0
		return wl_ease_out((a.t - s.landed) / ARRIVE_ROW_IN)
	}
	// Not one of the dots' rows (out of view, or past the first 64): shows as the last ones land.
	return wl_ease_out((a.t - a.end + 0.1) / ARRIVE_ROW_IN)
}

// A project's name in the sidebar shows with its first row.
arrive_group_alpha :: proc(group: int) -> f32 {
	a := &g_arrive
	if !a.on do return 1
	if !a.flying do return a.skipped || a.reduce ? 1 : 0
	if group < 0 || group >= MAX_GROUPS do return 1
	at := a.group_at[group]
	if at < 0 do at = a.end - 0.1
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
			arrive_targets()
			a.flying = true
		}
	} else {
		a.t += dt
	}

	// The cover the intro drew, going as the dots leave. Its field keeps dissolving under it.
	// The app shows as the bowl reaches the box, so no dot crosses its words on the way.
	veil := a.flying ? 1 - wl_ease_out((a.t - ARRIVE_FLY * 0.45) / ARRIVE_VEIL) : 1
	if a.skipped || a.reduce do veil = a.flying ? 1 - wl_ease_out(a.t / 0.2) : 1
	if veil > 0 {
		c := th.surfaces[0]
		c[3] = veil
		draw_rect(dl, Rect{-2, -2, w + 4, h + 4}, c, 0)
		if !a.skipped && !a.reduce do wl_intro_draw(dl, th, w, h, a.intro_t, draw_mark = false, draw_veil = false)
	}

	done := true
	if !a.flying {
		for d in a.dots do arrive_dot(dl, d.x0, d.y0, d.r0, d.col, 1)
		done = false
	} else {
		for &d in a.dots {
			k := wl_ease_out((a.t - d.delay) / ARRIVE_FLY)
			if k < 1 do done = false
			if d.slot >= 0 {
				s := &a.seen[d.slot]
				if k >= 1 {
					if s.landed < 0 {
						s.landed = a.t
						if s.group >= 0 && s.group < MAX_GROUPS && a.group_at[s.group] < 0 do a.group_at[s.group] = a.t
					}
					continue
				}
				// Leaves with a lift, then drops onto the row.
				mx := (d.x0 + d.tx) * 0.5
				my := min(d.y0, d.ty) - 50
				x, y := arrive_quad(d.x0, mx, d.tx, k), arrive_quad(d.y0, my, d.ty, k)
				arrive_dot(dl, x, y, d.r0 + (d.tr - d.r0) * k, d.col, 1)
			} else {
				x := d.x0 + (d.tx - d.x0) * k
				y := arrive_quad(d.y0, (d.y0 + d.ty) * 0.5, d.ty, k)
				col := mix_rgb(d.col, th.text_muted, k, d.col[3])
				// On the outline the dots are the box's border for a beat, then the border is.
				fade := 1 - 0.55 * k
				if k >= 1 do fade *= 1 - wl_smooth((a.t - d.delay - ARRIVE_FLY) / 0.16)
				if fade > 0.01 do arrive_dot(dl, x, y, d.r0 + (d.tr - d.r0) * k, col, fade)
				if k >= 1 && a.t - d.delay - ARRIVE_FLY < 0.16 do done = false
			}
		}
		if a.t < a.end + ARRIVE_ROW_IN || veil > 0 do done = false
	}
	if done && a.flying do arrive_finish()
	return true
}

@(private = "file")
arrive_quad :: proc(p0, p1, p2, k: f32) -> f32 {
	u := 1 - k
	return u * u * p0 + 2 * u * k * p1 + k * k * p2
}

@(private = "file")
arrive_dot :: proc(dl: ^Draw_List, x, y, r: f32, col: Color, a: f32) {
	if r < 0.3 || a < 0.01 do return
	c := col
	c[3] *= a
	draw_rect(dl, Rect{x - r, y - r, r * 2, r * 2}, c, r)
}

arrive_finish :: proc() {
	g_arrive.on = false
	delete(g_arrive.dots)
	g_arrive.dots = nil
	diri_os_request_render()
}

// Where each dot goes. The right-hand stem (the dots furthest right) goes to the rows, top to
// bottom; the rest keep their angle around the mark and land on the box's outline in that order,
// so no two paths cross.
@(private = "file")
arrive_targets :: proc() {
	a := &g_arrive
	if a.skipped || a.reduce || len(a.dots) == 0 {
		for &s in a.seen[:a.seen_n] do s.landed = 0
		for &g in a.group_at do g = 0
		a.end = 0
		return
	}
	n := min(a.seen_n, len(a.dots) / 3)
	// The rows, top to bottom.
	slice.sort_by(a.seen[:a.seen_n], proc(x, y: Arrive_Seen) -> bool {return x.y < y.y})
	idx := make([]int, len(a.dots), context.temp_allocator)
	for i in 0 ..< len(idx) do idx[i] = i
	context.user_ptr = a
	slice.sort_by(idx, proc(i, j: int) -> bool {
		d := (^Arrive_State)(context.user_ptr).dots[:]
		if d[i].x0 != d[j].x0 do return d[i].x0 > d[j].x0
		return d[i].y0 < d[j].y0
	})
	stem := idx[:n]
	slice.sort_by(stem, proc(i, j: int) -> bool {
		d := (^Arrive_State)(context.user_ptr).dots[:]
		return d[i].y0 < d[j].y0
	})
	for k in 0 ..< n {
		d := &a.dots[stem[k]]
		s := a.seen[k]
		d.slot = k
		d.tx, d.ty, d.tr = s.x, s.y, 2.2
		d.delay = ARRIVE_ROW_STAGGER * f32(k)
	}
	// Rows past the dots' count land with the last of them.
	for k in n ..< a.seen_n do a.seen[k].landed = -1
	rest := idx[n:]
	cx, cy: f32
	for i in rest do cx, cy = cx + a.dots[i].x0, cy + a.dots[i].y0
	if len(rest) > 0 do cx, cy = cx / f32(len(rest)), cy / f32(len(rest))
	ang :: proc(d: Arrive_Dot, cx, cy: f32) -> f32 {return math.atan2(d.x0 - cx, -(d.y0 - cy))}
	Ctx :: struct {a: ^Arrive_State, cx, cy: f32}
	c := Ctx{a, cx, cy}
	context.user_ptr = &c
	slice.sort_by(rest, proc(i, j: int) -> bool {
		c := (^Ctx)(context.user_ptr)
		return ang(c.a.dots[i], c.cx, c.cy) < ang(c.a.dots[j], c.cx, c.cy)
	})
	for i, k in rest {
		d := &a.dots[i]
		u := f32(k) / f32(len(rest))
		d.tx, d.ty = arrive_on_box(a.box, u, min(a.box.h * 0.5, 16))
		d.tr = 1.1
		d.delay = 0.02 + ARRIVE_SWEEP * u
	}
	last := ARRIVE_ROW_STAGGER * f32(max(n - 1, 0))
	a.end = max(last, 0.02 + ARRIVE_SWEEP) + ARRIVE_FLY
	for &s in a.seen[n:a.seen_n] do s.landed = a.end
}

// A point on the rounded rect's outline, u in 0..1 clockwise from the top middle.
arrive_on_box :: proc(b: Rect, u, rad: f32) -> (f32, f32) {
	r := min(rad, b.h * 0.5, b.w * 0.5)
	sw, sh := b.w - 2 * r, b.h - 2 * r
	arc := f32(math.PI) * r * 0.5
	total := 2 * sw + 2 * sh + 4 * arc
	d := (u - math.floor(u)) * total
	// top (from the middle), corner, right, corner, bottom, corner, left, corner, top (to the middle)
	if d <= sw * 0.5 do return b.x + b.w * 0.5 + d, b.y
	d -= sw * 0.5
	if d <= arc do return arrive_corner(b.x + b.w - r, b.y + r, r, -math.PI * 0.5, d / r)
	d -= arc
	if d <= sh do return b.x + b.w, b.y + r + d
	d -= sh
	if d <= arc do return arrive_corner(b.x + b.w - r, b.y + b.h - r, r, 0, d / r)
	d -= arc
	if d <= sw do return b.x + b.w - r - d, b.y + b.h
	d -= sw
	if d <= arc do return arrive_corner(b.x + r, b.y + b.h - r, r, math.PI * 0.5, d / r)
	d -= arc
	if d <= sh do return b.x, b.y + b.h - r - d
	d -= sh
	if d <= arc do return arrive_corner(b.x + r, b.y + r, r, math.PI, d / r)
	d -= arc
	return b.x + r + d, b.y
}

@(private = "file")
arrive_corner :: proc(cx, cy, r, a0, da: f32) -> (f32, f32) {
	a := a0 + da
	return cx + r * math.cos(a), cy + r * math.sin(a)
}

// ═════════════════════════════════════════════════════════════════════════════
// THE FIRST LINE, at the foot of the new-chat page after a first run.
//
//   Brought over your work from Diri 1.0, your agent history, herdr and Rex   Restore from backup…   ● ● ● ● ● ●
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
}

g_first: First_Line

FL_PT :: f32(12.5)
FL_GAP :: f32(26)

FL_COPY := [Locale][6]string{
	.EN = {"Brought over your work from ", "", ", ", " and ", "your agent history", "Restore"},
	.ES = {"Se trajo tu trabajo de ", "", ", ", " y ", "tu historial de agentes", "Restaurar"},
	.ZH = {"已从 ", " 导入你的工作", "、", "和", "智能体历史", "恢复"},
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
		}
		append(&parts, Part{text = WL_COPY[loc][.Backup_Choose], kind = .Restore, gap_before = len(srcs) > 0 ? FL_GAP : 0})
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
			wl_sfx(.Toggle)
			wl_import_source_set(app, s, !f.off[s])
		case .Restore:
			wl_backup_choose()
		case .Backup_Go:
			wl_backup_confirm()
		case .Backup_Cancel:
			wl_backup_reset()
		case .Theme:
			wl_sfx(.Swatch, f.hit_v[i])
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

