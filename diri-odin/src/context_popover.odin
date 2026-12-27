package diri

// The context meter's popover (Claude chats): how full the context is, what fills it, and when it is
// compacted. The numbers are Claude's own (context_usage.odin); before its first answer only what the
// meter shows is there. Other agents tell no breakdown and take no threshold: their meter stays a tooltip.

import "core:fmt"
import "core:math"

CTXP_W       :: f32(296)
CTXP_PAD     :: f32(14)
CTXP_ROW     :: f32(24)
CTXP_BAR     :: f32(6)
CTXP_OPT     :: f32(28)
CTXP_ASK_MS  :: 1000 // while Claude works: how often it is asked again

Ctx_Popover :: struct {
	open:     bool,
	tid:      [64]u8,
	tid_len:  int,
	sp:       Spring,
	r:        Rect, // the card, and the list when it hangs out of it
	card:     Rect,
	sel_r:    Rect, // the threshold
	sel_open: bool,
	list_r:   Rect,
	opts:     [len(AUTO_COMPACT_CHOICES) + 1]i64, // and one set elsewhere
	opt_r:    [len(AUTO_COMPACT_CHOICES) + 1]Rect,
	opt_n:    int,
	hl:       int, // into opts
	at:       [2]f32, // pointer, last frame: an option is highlighted by moving onto it
	part_r:   [CTX_PARTS_MAX]Rect,
	part_n:   int,
	asked_ms: i64,
}

g_ctx_pop: Ctx_Popover

ctx_pop_close :: proc() {
	g_ctx_pop.open, g_ctx_pop.sel_open = false, false
}

ctx_pop_offers :: proc(t: ^Store_Thread) -> bool {
	return t != nil && t.ctx_used_tokens > 0 && model_spec_by_id(t.model_id).provider == .Claude
}

// "93.5K", "400K", "1M".
ctx_tokens_text :: proc(buf: []u8, n: i64) -> string {
	unit, div := "K", 1000.0
	switch {
	case n < 1000:     return fmt.bprintf(buf, "%d", n)
	case n >= 999_950: unit, div = "M", 1_000_000.0
	}
	tenths := int(math.round(f64(n) / div * 10))
	if tenths % 10 == 0 do return fmt.bprintf(buf, "%d%s", tenths / 10, unit)
	return fmt.bprintf(buf, "%d.%d%s", tenths / 10, tenths % 10, unit)
}

auto_compact_text :: proc(buf: []u8, tokens: i64, loc: Locale) -> string {
	return tokens == 0 ? tr(loc, .Ctx_Auto) : ctx_tokens_text(buf, tokens)
}

// ── Parts ────────────────────────────────────────────────────────────────────

// Known parts in the order they are drawn, each with a colour of its own whichever others are there.
// Neighbours in this order stay apart for colour-blind eyes, on both surfaces.
@(private = "file")
Part_Look :: struct {
	id:          string,
	label:       Str_Id,
	light, dark: u32,
}

@(private = "file", rodata)
PART_LOOKS := [7]Part_Look{
	{"messages", .Ctx_Messages, 0x257DE0, 0x338CED},
	{"mcp_tools", .Ctx_Mcp_Tools, 0xF47230, 0xE76624},
	{"system_tools", .Ctx_System_Tools, 0x00B894, 0x00A888},
	{"system_prompt", .Ctx_System_Prompt, 0xF2A600, 0xD28E05},
	{"skills", .Ctx_Skills, 0xEE7FAC, 0xE24D8B},
	{"mcp_instructions", .Ctx_Mcp_Instructions, 0x008A17, 0x0AAC23},
	{"memory_files", .Ctx_Memory, 0x6A4CE2, 0x9887EF},
}

@(private = "file")
part_rank :: proc(p: ^Ctx_Part) -> int {
	switch p.kind {
	case .Used:
		for &l, i in PART_LOOKS do if l.id == p.id do return i
		return len(PART_LOOKS)
	case .Buffer:   return len(PART_LOOKS) + 1
	case .Free:     return len(PART_LOOKS) + 2
	case .Deferred: return len(PART_LOOKS) + 3
	}
	return 0
}

ctx_parts_sort :: proc(b: ^Ctx_Breakdown) {
	for i in 1 ..< b.n do for j := i; j > 0 && part_rank(&b.parts[j]) < part_rank(&b.parts[j - 1]); j -= 1 {
		b.parts[j], b.parts[j - 1] = b.parts[j - 1], b.parts[j]
	}
}

@(private = "file")
part_color :: proc(p: ^Ctx_Part, th: ^Theme) -> Color {
	k := part_rank(p)
	if p.kind == .Used && k < len(PART_LOOKS) do return rgba_hex(th.dark ? PART_LOOKS[k].dark : PART_LOOKS[k].light)
	c := th.text_muted
	switch p.kind {
	case .Used, .Deferred:
	case .Buffer: c[3] *= 0.45
	case .Free:   return th.border
	}
	return c
}

ctx_part_label :: proc(p: ^Ctx_Part, loc: Locale) -> string {
	switch p.kind {
	case .Buffer: return tr(loc, .Ctx_Buffer)
	case .Free:   return tr(loc, .Ctx_Free)
	case .Used:   for &l in PART_LOOKS do if l.id == p.id do return tr(loc, l.label)
	case .Deferred:
		switch p.id {
		case "system_tools_deferred": return tr(loc, .Ctx_System_Waiting)
		case "mcp_tools_deferred":
			if p.count == 1 do return tr(loc, .Ctx_Mcp_Waiting_One)
			if p.count > 1 do return fmt.tprintf(tr(loc, .Ctx_Mcp_Waiting_N), p.count)
			return tr(loc, .Ctx_Mcp_Waiting)
		}
	}
	return p.name
}

// Under the threshold: when a new one starts, or what it is for.
ctx_compact_note :: proc(t: ^Store_Thread, b: ^Ctx_Breakdown, known: bool, want: i64, loc: Locale) -> string {
	if known && b.asked != want {
		if t.running do return tr(loc, .Ctx_After_Reply)
		if t.background do return tr(loc, .Ctx_After_Background)
		return tr(loc, .Ctx_Next_Message)
	}
	return tr(loc, .Ctx_Compact_Note)
}

// ── Drawing ──────────────────────────────────────────────────────────────────

ctx_pop_draw :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, comp_r: Rect, th: ^Theme, mx, my, dt: f32) -> (anim: bool) {
	u := &g_ctx_pop
	if u.open && (!ctx_pop_offers(live) || live.id != string(u.tid[:u.tid_len])) do ctx_pop_close()
	u.sp.target = u.open ? 1 : 0
	anim = spring_step(&u.sp, dt, 0.14)
	alpha := clamp(u.sp.value, 0, 1)
	if alpha < 0.02 || !ctx_pop_offers(live) {
		u.r, u.card, u.sel_r, u.list_r, u.part_n = {}, {}, {}, {}, 0
		if !u.open do u.sp = {}
		return
	}
	loc := app.locale
	b, known := ctx_breakdown_read(live.ctx_parts)
	ctx_parts_sort(&b)
	if u.open && known && b.used != live.ctx_used_tokens && (live.running || live.background) do ctx_pop_ask(app, live)

	first_waiting := b.n
	for &p, i in b.parts[:b.n] do if p.kind == .Deferred {
		first_waiting = i
		break
	}
	used, window := live.ctx_used_tokens, live.ctx_window_tokens
	head_h := CTXP_PAD + 18 + (known ? 8 + CTXP_BAR : 0) + 10
	set_h := f32(28 + 16)
	h := head_h + set_h + CTXP_PAD - 2
	if known do h += 11 + f32(b.n) * CTXP_ROW - 4 + (first_waiting < b.n ? 13 : 0)

	w := min(CTXP_W, comp_r.w)
	m := g_ctx_meter.r
	x := clamp(m.w > 0 ? m.x + m.w + 10 - w : comp_r.x + comp_r.w - w, comp_r.x, comp_r.x + comp_r.w - w)
	card := rect_scale_center(Rect{x, comp_r.y - h - 8, w, h}, 0.97 + 0.03 * alpha)
	u.card = card

	glass := glass_enabled() && !glass_workspace_covered()
	tok: Glass_Token
	if glass {
		tok = glass_surface_begin(dl, GLASS_ID_CONTEXT_POPOVER, card, 12, alpha = alpha)
	} else if !skin_draw_popover_box(dl, card, th, 4, 12, alpha, 2) {
		draw_shadow(dl, card, 12, 22, 8, Color{0, 0, 0, (th.dark ? f32(0.46) : f32(0.12)) * alpha})
		bg, bdr := surface_color(th, 4), th.border_strong
		bg[3] *= alpha
		bdr[3] *= alpha
		draw_rect(dl, card, bg, 12, bdr, 1)
	}
	q0 := dl.count
	in_x, in_w := card.x + CTXP_PAD, card.w - CTXP_PAD * 2
	y := card.y + CTXP_PAD
	b1, b2: [24]u8

	// How full
	hr := Rect{in_x, y, in_w, 18}
	if window > 0 {
		sb: [24]u8
		draw_text_centered_y(dl, fmt.tprintf(tr(loc, .Ctx_Used), limits_ctx_short(sb[:], used, window)), in_x, hr, 13, th.text, .Medium)
		draw_text_right(dl, fmt.tprintf("%s / %s", ctx_tokens_text(b1[:], used), ctx_tokens_text(b2[:], window)), hr, 0, 12, th.text_secondary)
	} else {
		draw_text_centered_y(dl, fmt.tprintf(tr(loc, .Ctx_Used), ctx_tokens_text(b1[:], used)), in_x, hr, 13, th.text, .Medium)
	}
	y += 18

	// The rows come first: pointing at one, or at its piece of the bar, picks both out.
	on_list := u.sel_open && rect_contains(u.list_r, mx, my)
	rows_y := card.y + head_h + set_h + 11
	bar := Rect{in_x, y + 8, in_w, CTXP_BAR}
	hot := -1
	u.part_n = known ? b.n : 0
	seg: [CTX_PARTS_MAX]Rect
	if known {
		// Each part its share of the window; a sliver stays visible, at the cost of the free end.
		sx := bar.x
		for &p, i in b.parts[:first_waiting] {
			sw := max(2, bar.w * f32(f64(p.tokens) / f64(b.window)))
			if p.kind == .Free do sw = bar.x + bar.w - sx
			sw = min(sw, bar.x + bar.w - sx)
			if sw <= 0 do continue
			seg[i] = Rect{sx, bar.y, sw, bar.h}
			sx += sw
			if !on_list && rect_contains(Rect{seg[i].x, bar.y - 5, seg[i].w, bar.h + 10}, mx, my) do hot = i
		}
		for i in 0 ..< b.n {
			u.part_r[i] = Rect{card.x + 6, rows_y + f32(i) * CTXP_ROW + (i >= first_waiting ? 13 : 0), card.w - 12, CTXP_ROW}
			if !on_list && i < first_waiting && rect_contains(u.part_r[i], mx, my) do hot = i
		}
		for &p, i in b.parts[:first_waiting] do if seg[i].w > 0 {
			c := part_color(&p, th)
			if hot >= 0 && hot != i do c[3] *= 0.3
			s := seg[i]
			if s.x + s.w < bar.x + bar.w - 0.5 && s.w > 3 do s.w -= 1
			draw_rect(dl, s, c, 1.5)
		}
	}

	// When it is compacted
	y = card.y + head_h
	want := agent_defaults_auto_compact(.Claude)
	sr := Rect{in_x, y, in_w, 28}
	vt := auto_compact_text(b1[:], want, loc)
	vw := measure_text(vt, 12.5) + 30
	u.sel_r = Rect{in_x + in_w - vw + 8, y + 2, vw, 24}
	sel_hov := !on_list && rect_contains(u.sel_r, mx, my)
	if sel_hov || u.sel_open do draw_rect(dl, u.sel_r, th.hover_fill, 7)
	draw_text_ellipsized(dl, tr(loc, .Ctx_Compact_At), in_x, sr, in_w - vw, 12.5, th.text)
	draw_text_centered_y(dl, vt, u.sel_r.x + 8, u.sel_r, 12.5, th.text)
	draw_ui_icon(dl, .Chevron_Down, u.sel_r.x + u.sel_r.w - 12, u.sel_r.y + 12.5, 10, th.text_muted)
	draw_text_ellipsized(dl, ctx_compact_note(live, &b, known, want, loc), in_x, Rect{in_x, y + 26, in_w, 16}, in_w, 11, th.text_muted)

	// What fills it
	if known {
		draw_rect(dl, Rect{in_x, rows_y - 6, in_w, 1}, th.border)
		for &p, i in b.parts[:b.n] {
			r := u.part_r[i]
			if i == first_waiting do draw_rect(dl, Rect{in_x, r.y - 7, in_w, 1}, th.border)
			if hot == i do draw_rect(dl, r, th.hover_fill, 6)
			row := Rect{in_x, r.y, in_w, r.h}
			tx := in_x
			if p.kind != .Deferred {
				draw_rect(dl, Rect{in_x, r.y + r.h * 0.5 - 4, 8, 8}, part_color(&p, th), 2)
				tx += 17
			}
			vs := ctx_tokens_text(b2[:], p.tokens)
			lit := p.kind == .Used
			draw_text_ellipsized(dl, ctx_part_label(&p, loc), tx, row, in_x + in_w - tx - measure_text(vs, 12) - 10, 12, lit ? th.text : th.text_secondary)
			draw_text_right(dl, vs, row, 0, 12, lit ? th.text_secondary : th.text_muted)
		}
	}
	mln_fade(dl, q0, alpha, 0)
	if glass do glass_surface_end(dl, tok)

	u.r = card
	u.list_r = {}
	if u.sel_open {
		anim |= ctx_pop_draw_list(dl, app, comp_r, want, th, mx, my)
		x0, y0 := min(card.x, u.list_r.x), min(card.y, u.list_r.y)
		u.r = Rect{x0, y0, max(card.x + card.w, u.list_r.x + u.list_r.w) - x0, max(card.y + card.h, u.list_r.y + u.list_r.h) - y0}
	}
	u.at = {mx, my}
	return
}

@(private = "file")
ctx_pop_draw_list :: proc(dl: ^Draw_List, app: ^App_State, comp_r: Rect, want: i64, th: ^Theme, mx, my: f32) -> bool {
	u := &g_ctx_pop
	h := f32(u.opt_n) * CTXP_OPT + 10
	r := Rect{u.sel_r.x + u.sel_r.w - 124, u.sel_r.y + u.sel_r.h + 4, 124, h}
	if r.y + r.h > comp_r.y + comp_r.h do r.y = u.sel_r.y - 4 - h
	u.list_r = r
	if !skin_draw_popover_box(dl, r, th, 4, 10, 1.0, 2) {
		draw_shadow(dl, r, 10, 18, 6, Color{0, 0, 0, th.dark ? 0.46 : 0.14})
		bg := surface_color(th, 4)
		bg[3] = 1
		draw_rect(dl, r, bg, 10, th.border_strong, 1)
	}
	moved := mx != u.at.x || my != u.at.y
	for i in 0 ..< u.opt_n {
		o := Rect{r.x + 5, r.y + 5 + f32(i) * CTXP_OPT, r.w - 10, CTXP_OPT}
		u.opt_r[i] = o
		if moved && rect_contains(o, mx, my) do u.hl = i
	}
	for i in 0 ..< u.opt_n {
		o := u.opt_r[i]
		is_hl := i == u.hl
		if is_hl {
			if !skin_draw_menu_row(dl, o, th, true, 6) do draw_rect(dl, o, th.active_fill, 6)
		}
		tb: [24]u8
		draw_text_centered_y(dl, auto_compact_text(tb[:], u.opts[i], app.locale), o.x + 9, o, 12.5, skin_selection_fg(th, is_hl, th.text))
		if u.opts[i] == want do draw_ui_icon(dl, .Check, o.x + o.w - 13, o.y + o.h * 0.5, 11, skin_selection_fg(th, is_hl, th.text_secondary))
	}
	return false
}

// ── Input ────────────────────────────────────────────────────────────────────

@(private = "file")
ctx_pop_ask :: proc(app: ^App_State, live: ^Store_Thread) {
	now := live_now_ms()
	if now - g_ctx_pop.asked_ms < CTXP_ASK_MS || !daemon_client_connected(&app.client) do return
	g_ctx_pop.asked_ms = now
	_ = daemon_client_ask_context(&app.client, live.id)
}

ctx_pop_open :: proc(app: ^App_State, live: ^Store_Thread) {
	if !ctx_pop_offers(live) do return
	u := &g_ctx_pop
	u.open, u.sel_open, u.asked_ms = true, false, 0
	u.tid_len = copy(u.tid[:], live.id)
	if live.running || live.background do ctx_pop_ask(app, live)
}

// A press on the meter.
ctx_pop_mouse_down :: proc(app: ^App_State, x, y: f32) -> bool {
	if g_ctx_meter.r.w <= 0 || !rect_contains(ctx_meter_hit(), x, y) do return false
	live := app_active_store_thread(app)
	if !ctx_pop_offers(live) || live.id != string(g_ctx_meter.tid[:g_ctx_meter.tid_len]) do return false // another pane's
	ctx_pop_open(app, live)
	return true
}

@(private = "file")
ctx_pop_open_list :: proc() {
	u := &g_ctx_pop
	want := agent_defaults_auto_compact(.Claude)
	u.sel_open, u.opt_n, u.hl = true, 0, 0
	placed := false
	for c in AUTO_COMPACT_CHOICES {
		if !placed && want > 0 && c > want { // one set elsewhere has its place too
			u.opts[u.opt_n], u.hl, placed = want, u.opt_n, true
			u.opt_n += 1
		}
		u.opts[u.opt_n] = c
		if c == want do u.hl, placed = u.opt_n, true
		u.opt_n += 1
	}
	if !placed {
		u.opts[u.opt_n], u.hl = want, u.opt_n
		u.opt_n += 1
	}
}

@(private = "file")
ctx_pop_take :: proc(app: ^App_State, i: int) {
	g_ctx_pop.sel_open = false
	if i >= 0 && i < g_ctx_pop.opt_n do auto_compact_choose(app, g_ctx_pop.opts[i])
}

// A press while it is open (layers.odin). Outside closes it; false lets the press go on.
ctx_pop_press :: proc(app: ^App_State, x, y: f32) -> bool {
	u := &g_ctx_pop
	if u.sel_open {
		if rect_contains(u.list_r, x, y) {
			for i in 0 ..< u.opt_n do if rect_contains(u.opt_r[i], x, y) do ctx_pop_take(app, i)
			return true
		}
		u.sel_open = false
		if rect_contains(u.card, x, y) do return true
	}
	if !rect_contains(u.card, x, y) {
		ctx_pop_close()
		return g_ctx_meter.r.w > 0 && rect_contains(ctx_meter_hit(), x, y)
	}
	if rect_contains(u.sel_r, x, y) do ctx_pop_open_list()
	return true
}

ctx_pop_key :: proc(app: ^App_State, ev: Event) -> bool {
	u := &g_ctx_pop
	#partial switch ev.key {
	case .Escape:
		if u.sel_open do u.sel_open = false
		else do ctx_pop_close()
	case .Up, .Down:
		if !u.sel_open do ctx_pop_open_list()
		else do u.hl = clamp(u.hl + (ev.key == .Up ? -1 : 1), 0, u.opt_n - 1)
	case .Enter:
		if !u.sel_open do return false
		ctx_pop_take(app, u.hl)
	case:
		return false
	}
	return true
}
