package diri

// ── Rate-limit rows in the usage popover + context meter beside the model pill ─

LIMITS_PROVIDER_ROW_H :: f32(24.0)
LIMITS_WINDOW_ROW_H   :: f32(30.0)

LIMITS_PROVIDER_COUNT :: 3

@(private = "file")
limits_section_provider :: proc(i: int) -> (^Provider_Limits, Usage_Provider) {
	switch i {
	case 0: return &g_limits.claude, .Claude
	case 1: return &g_limits.codex, .Codex
	case:   return &g_limits.grok, .Grok
	}
}

// Extra popover height for the limits section; 0 when no real readings exist.
limits_popover_height :: proc() -> f32 {
	now := diri_now_unix()
	h: f32 = 0
	for i in 0 ..< LIMITS_PROVIDER_COUNT {
		pl, _ := limits_section_provider(i)
		n := limits_live_count(pl, now)
		if n > 0 do h += LIMITS_PROVIDER_ROW_H + f32(n) * LIMITS_WINDOW_ROW_H
	}
	return h > 0 ? h + 10.0 : 0
}

// Draws the section starting at `y`; returns the y after it.
draw_usage_limits_section :: proc(dl: ^Draw_List, popup: Rect, y: f32, th: ^Theme) -> f32 {
	if limits_popover_height() <= 0 do return y
	now := diri_now_unix()
	draw_rect(dl, Rect{popup.x + 10.0, y + 2.0, popup.w - 20.0, 1.0}, th.border)
	ry := y + 8.0
	for i in 0 ..< LIMITS_PROVIDER_COUNT {
		pl, prov := limits_section_provider(i)
		if limits_live_count(pl, now) == 0 do continue
		hr := Rect{popup.x + 10.0, ry, popup.w - 20.0, LIMITS_PROVIDER_ROW_H}
		if lid := usage_provider_logo_id(prov); lid != .None {
			draw_agent_logo(dl, lid, hr.x + 10.0, hr.y + 12.0, 12.0, usage_provider_chart_color(prov, th))
		}
		draw_text_ellipsized(dl, usage_provider_name(prov), hr.x + 24.0, hr, 140.0, 12.0, th.text, .Regular)
		ry += LIMITS_PROVIDER_ROW_H
		for wi in 0 ..< pl.count {
			w := &pl.windows[wi]
			if !limit_window_live(w, now) do continue
			rr := Rect{popup.x + 10.0, ry, popup.w - 20.0, 20.0}
			warn := w.limited || w.used_pct >= 90
			draw_text_ellipsized(dl, limit_window_label(w), rr.x + 24.0, rr, 96.0, 11.5, th.text_secondary, .Regular)
			dbuf: [64]u8
			draw_text_right(dl, limits_window_detail(dbuf[:], w, now), rr, 4.0, 11.0, warn ? th.status_waiting : th.text_muted, .Regular)
			track := Rect{rr.x + 24.0, ry + 22.0, rr.w - 28.0, 3.0}
			draw_rect(dl, track, th.border, 1.5)
			frac := w.limited ? 1.0 : f32(max(0, w.used_pct) / 100.0)
			if frac > 0.001 {
				draw_rect(dl, Rect{track.x, track.y, max(3.0, track.w * frac), track.h}, warn ? th.status_waiting : th.text_muted, 1.5)
			}
			ry += LIMITS_WINDOW_ROW_H
		}
	}
	return ry + 2.0
}

// ── Context meter ────────────────────────────────────────────────────────────

Ctx_Meter_State :: struct {
	r:        Rect,
	text_buf: [64]u8,
	text_len: int,
}

g_ctx_meter: Ctx_Meter_State

// Width of the quiet meter beside the composer model pill: a short track plus "42%" (or "84k"
// with no known window). 0 when there is nothing real to show. Only real token counts from the
// agent's own stream are shown.
ctx_meter_w :: proc(t: ^Store_Thread) -> f32 {
	if t == nil || t.ctx_used_tokens <= 0 do return 0
	sbuf: [24]u8
	short := limits_ctx_short(sbuf[:], t.ctx_used_tokens, t.ctx_window_tokens)
	if len(short) == 0 do return 0
	tw := measure_text(short, 11.0, .Mono)
	return (t.ctx_window_tokens > 0 ? 18.0 + 6.0 : 0.0) + tw
}

// Draws the meter in the slot the composer footer gave it (composer_footer.odin).
draw_context_meter :: proc(dl: ^Draw_List, r: Rect, t: ^Store_Thread, th: ^Theme) {
	if r.w <= 0 || t == nil || t.ctx_used_tokens <= 0 do return
	sbuf: [24]u8
	short := limits_ctx_short(sbuf[:], t.ctx_used_tokens, t.ctx_window_tokens)
	if len(short) == 0 do return
	has_window := t.ctx_window_tokens > 0
	track_w: f32 = has_window ? 18.0 : 0.0
	tw := measure_text(short, 11.0, .Mono)
	x := r.x
	frac: f32 = has_window ? min(1.0, f32(t.ctx_used_tokens) / f32(t.ctx_window_tokens)) : 0
	col := frac >= 0.85 ? th.status_waiting : th.text_muted
	if has_window {
		track := Rect{x, r.y + r.h * 0.5 - 1.5, track_w, 3.0}
		draw_rect(dl, track, th.border, 1.5)
		if frac > 0.001 do draw_rect(dl, Rect{track.x, track.y, max(3.0, track_w * frac), 3.0}, col, 1.5)
		x += track_w + 6.0
	}
	draw_text_ellipsized(dl, short, x, r, tw + 2.0, 11.0, col, .Mono)
	g_ctx_meter.r = r
	g_ctx_meter.text_len = len(limits_ctx_long(g_ctx_meter.text_buf[:], t.ctx_used_tokens, t.ctx_window_tokens))
}

// Shows the meter's tooltip when hovered. Uses last frame's meter rect, then clears it so a meter
// that is no longer drawn cannot keep a stale hover target.
limits_ctx_meter_tooltip :: proc(mx, my: f32, blocked: bool) {
	r := g_ctx_meter.r
	g_ctx_meter.r = {}
	if blocked || r.w <= 0 || g_ctx_meter.text_len == 0 do return
	if !rect_contains(r, mx, my) do return
	tip_hov(true, r, string(g_ctx_meter.text_buf[:g_ctx_meter.text_len]))
}
