package diri

import "core:fmt"
import "core:hash"
import "core:math"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// VISUAL_RENDER — Native GPU Fluid Functionalism Inline Visual Renderer
//
// Renders Visual_Doc directly on GPU using Diri's cross-platform Quad primitives
// (kind 0 SDF rects, kind 1 glyphs + tabular figures, kind 2 shadows, kind 22
// anti-aliased line segments) — zero WebView, works identically on Metal (macOS),
// OpenGL ES 3 (Linux), and Direct3D 11 (Windows).
//
// Design rules (Fluid Functionalism + anti-slop):
//   - One flat elevated surface (level 2, 12pt radius, 1px hairline); never
//     cards inside cards.
//   - Sections separated by whitespace and 1px hairlines.
//   - Motivated semantic colors only, calibrated for WCAG contrast in both
//     Light and Dark themes.
//   - Tabular figures for all KPI values, deltas, bar readouts, and axes.
//   - Top-right Source / Copy controls appear quietly on hover (or in Source mode).
//   - Interactive hover readouts on <bars>, <line>, and <spark>.
//   - Smooth 120 Hz streaming reveal while fence is open; 0 Hz once settled.
// ═════════════════════════════════════════════════════════════════════════════

VISUAL_STATE_SLOTS :: 32
VISUAL_HIT_MAX     :: 32
VISUAL_ANIM_SLOTS  :: 16

@(private = "file")
Visual_Toggle_Slot :: struct {
	key:         u64,
	show_source: bool,
}

@(private = "file")
Visual_Toggle_Hit :: struct {
	r:   Rect,
	key: u64,
}

@(private = "file")
Visual_Anim_Slot :: struct {
	used:          bool,
	key:           u64,
	last_seen_gen: u64,
	elem_cnt:      int,
	reveal:        Spring,
}

@(private = "file")
Visual_Tooltip_Pending :: struct {
	active: bool,
	anchor: [2]f32,
	bounds: Rect,
	lines:  [8]string,
	colors: [8]Color,
	has_dot:[8]bool,
	count:  int,
}

@(private = "file")
g_visual_states: [VISUAL_STATE_SLOTS]Visual_Toggle_Slot
@(private = "file")
g_visual_state_rev: u64 = 1
@(private = "file")
g_visual_hits: [VISUAL_HIT_MAX]Visual_Toggle_Hit
@(private = "file")
g_visual_hit_count: int
@(private = "file")
g_visual_anims: [VISUAL_ANIM_SLOTS]Visual_Anim_Slot
@(private = "file")
g_visual_gen: u64
@(private = "file")
g_visual_dt: f32
@(private = "file")
g_visual_any_anim: bool

visual_state_rev :: proc() -> u64 {
	return g_visual_state_rev
}

visual_frame_begin :: proc(dt: f32) {
	g_visual_hit_count = 0
	g_visual_gen += 1
	g_visual_dt = clamp(dt, 0.0005, 0.05)
	g_visual_any_anim = false
}

visual_frame_end :: proc() -> bool {
	for &s in g_visual_anims {
		if s.used && g_visual_gen > s.last_seen_gen + 2 {
			s = {}
		}
	}
	return g_visual_any_anim
}

visual_block_key :: proc(lines: []string) -> u64 {
	h := hash.fnv64a(transmute([]u8)string("vis"), 0x9E3779B97F4A7C15)
	// Key on the first up to 3 non-empty lines so a streaming block keeps the same key as it grows!
	taken := 0
	for ln in lines {
		t := strings.trim_space(ln)
		if len(t) == 0 do continue
		h = hash.fnv64a(transmute([]u8)t, h ~ u64(taken + 1))
		taken += 1
		if taken >= 3 do break
	}
	return h | 1
}

visual_show_source_get :: proc(key: u64) -> bool {
	s := &g_visual_states[key % VISUAL_STATE_SLOTS]
	return s.key == key && s.show_source
}

visual_show_source_toggle :: proc(key: u64) {
	s := &g_visual_states[key % VISUAL_STATE_SLOTS]
	if s.key == key {
		s.show_source = !s.show_source
	} else {
		s^ = Visual_Toggle_Slot{key = key, show_source = true}
	}
	g_visual_state_rev += 1
}

visual_record_toggle_hit :: proc(dl: ^Draw_List, r: Rect, key: u64) {
	if g_visual_hit_count >= len(g_visual_hits) do return
	vis := r
	if dl != nil && dl.clip.w > 0 && dl.clip.h > 0 do vis = rect_intersect(r, dl.clip)
	if vis.w <= 0 || vis.h <= 0 do return
	g_visual_hits[g_visual_hit_count] = Visual_Toggle_Hit{r = vis, key = key}
	g_visual_hit_count += 1
}

visual_handle_click :: proc(mx, my: f32) -> bool {
	for h in g_visual_hits[:g_visual_hit_count] {
		if rect_contains(h.r, mx, my) {
			visual_show_source_toggle(h.key)
			return true
		}
	}
	return false
}

visual_is_hovered :: proc(mx, my: f32) -> bool {
	for h in g_visual_hits[:g_visual_hit_count] {
		if rect_contains(h.r, mx, my) do return true
	}
	return false
}

@(private = "file")
visual_anim_reveal_factor :: proc(key: u64, elem_cnt: int, streaming: bool) -> f32 {
	when ODIN_TEST {
		return 1.0
	}
	if !streaming {
		// Still settle any slot that was previously streaming
		for &s in g_visual_anims {
			if s.used && s.key == key {
				s.last_seen_gen = g_visual_gen
				s.reveal.target = 1.0
				if spring_step(&s.reveal, g_visual_dt, 0.14) {
					g_visual_any_anim = true
				}
				return clamp(s.reveal.value, 0.0, 1.0)
			}
		}
		return 1.0
	}
	if stream_mask_reduce_motion() do return 1.0

	slot: ^Visual_Anim_Slot = nil
	for &s in g_visual_anims {
		if s.used && s.key == key {
			slot = &s
			break
		}
	}
	if slot == nil {
		// Allocate a slot (or evict oldest)
		best := 0
		for i in 0 ..< len(g_visual_anims) {
			if !g_visual_anims[i].used {
				best = i
				break
			}
			if g_visual_anims[i].last_seen_gen < g_visual_anims[best].last_seen_gen {
				best = i
			}
		}
		g_visual_anims[best] = Visual_Anim_Slot{
			used          = true,
			key           = key,
			last_seen_gen = g_visual_gen,
			elem_cnt      = elem_cnt,
			reveal        = Spring{value = 0.0, target = 1.0},
		}
		slot = &g_visual_anims[best]
	} else {
		slot.last_seen_gen = g_visual_gen
		if elem_cnt > slot.elem_cnt {
			slot.elem_cnt = elem_cnt
			slot.reveal.value = min(slot.reveal.value, 0.25)
			slot.reveal.target = 1.0
		}
	}
	if spring_step(&slot.reveal, g_visual_dt, 0.15) {
		g_visual_any_anim = true
	}
	return clamp(slot.reveal.value, 0.0, 1.0)
}

// ── Semantic Colors (WCAG-calibrated for Light & Dark themes, zero purple slop) ──

visual_tone_color :: proc(tone: Visual_Tone, th: ^Theme) -> Color {
	switch tone {
	case .Good:
		return th.dark ? rgba_hex(0x4ADE80) : rgba_hex(0x15803D)
	case .Warn:
		return th.dark ? rgba_hex(0xFBBF24) : rgba_hex(0xB45309)
	case .Bad:
		return th.dark ? rgba_hex(0xF87171) : rgba_hex(0xDC2626)
	case .Info:
		return th.dark ? rgba_hex(0x60A5FA) : rgba_hex(0x2563EB)
	case .Neutral:
		return th.text_secondary
	}
	return th.text_secondary
}

visual_bar_fill_color :: proc(tone: Visual_Tone, th: ^Theme) -> Color {
	if tone == .Neutral {
		return th.dark ? rgba_hex(0x60A5FA, 0.86) : rgba_hex(0x2563EB, 0.85)
	}
	c := visual_tone_color(tone, th)
	c[3] = th.dark ? 0.88 : 0.86
	return c
}

visual_series_color :: proc(idx: int, s: Visual_Series, th: ^Theme) -> Color {
	if s.has_tone do return visual_tone_color(s.tone, th)
	dark_pal := [6]Color{
		rgba_hex(0x60A5FA), // blue
		rgba_hex(0x4ADE80), // emerald
		rgba_hex(0xFBBF24), // amber
		rgba_hex(0xFB7185), // coral
		rgba_hex(0x2DD4BF), // teal
		th.text_secondary,
	}
	light_pal := [6]Color{
		rgba_hex(0x2563EB), // blue
		rgba_hex(0x15803D), // emerald
		rgba_hex(0xB45309), // amber
		rgba_hex(0xE11D48), // rose
		rgba_hex(0x0F766E), // teal
		th.text_secondary,
	}
	i := idx % 6
	return th.dark ? dark_pal[i] : light_pal[i]
}

visual_format_num :: proc(v: f32, unit: string, buf: []u8) -> string {
	av := abs(v)
	num: string
	nb: [32]u8
	if abs(v - math.round(v)) < 0.005 && av < 1e7 {
		num = fmt.bprintf(nb[:], "%d", i64(math.round(v)))
	} else if av >= 100.0 {
		num = fmt.bprintf(nb[:], "%.1f", v)
	} else {
		num = fmt.bprintf(nb[:], "%.2f", v)
		// Trim trailing zero like "4.10" -> "4.1"
		for len(num) > 2 && num[len(num) - 1] == '0' && strings.index_byte(num, '.') >= 0 {
			num = num[:len(num) - 1]
		}
		if len(num) > 1 && num[len(num) - 1] == '.' {
			num = num[:len(num) - 1]
		}
	}
	if len(unit) == 0 do return fmt.bprintf(buf, "%s", num)
	if unit == "%" || unit == "ms" || unit == "s" || unit == "x" || unit == "×" || unit == "px" || unit == "pt" {
		return fmt.bprintf(buf, "%s%s", num, unit)
	}
	return fmt.bprintf(buf, "%s %s", num, unit)
}

// ── Vector Micro-Helpers (cross-platform kind 0 & kind 22) ───────────────────

@(private = "file")
visual_draw_arrow :: proc(dl: ^Draw_List, tip: [2]f32, dir: [2]f32, size: f32, col: Color) {
	l := math.sqrt(dir.x * dir.x + dir.y * dir.y)
	if l < 1e-4 do return
	ux, uy := dir.x / l, dir.y / l
	px, py := -uy, ux
	back := [2]f32{tip.x - ux * size, tip.y - uy * size}
	w1 := [2]f32{back.x + px * size * 0.55, back.y + py * size * 0.55}
	w2 := [2]f32{back.x - px * size * 0.55, back.y - py * size * 0.55}
	draw_line_piece(dl, w1, tip, 1.5, 1.0, 0, 0, 0, col)
	draw_line_piece(dl, w2, tip, 1.5, 1.0, 0, 0, 0, col)
}

@(private = "file")
visual_draw_callout_wrap :: proc(
	dl: ^Draw_List, // nil = measure only
	text: string,
	x, y, max_w, pt, lh: f32,
	col: Color,
) -> f32 {
	if len(text) == 0 || max_w <= 20 do return 0
	lines := make([dynamic]Composer_Wrapped_Line, 0, 4, context.temp_allocator)
	composer_wrap_fresh(text, max_w, pt, &lines, nil)
	if dl != nil {
		cy := y
		for ln in lines {
			seg := strings.trim_space(text[ln.start:ln.end])
			if len(seg) > 0 {
				draw_text_ellipsized(dl, seg, x, Rect{x, cy, max_w, lh}, max_w, pt, col, .Regular)
			}
			cy += lh
		}
	}
	return f32(max(1, len(lines))) * lh
}

// ── Section Height Measurement ───────────────────────────────────────────────

VISUAL_CARD_PAD_X :: f32(16.0)
VISUAL_CARD_PAD_Y :: f32(14.0)
VISUAL_SEC_GAP    :: f32(14.0)

visual_measure_section :: proc(doc: ^Visual_Doc, sec: ^Visual_Section, inner_w: f32) -> f32 {
	switch sec.kind {
	case .Metrics:
		n := sec.count
		if n <= 0 do return 0
		cols := clamp(int(inner_w / 118.0), 1, min(4, n))
		rows := (n + cols - 1) / cols
		has_delta := false
		for st in doc.stats[sec.start : sec.start + n] {
			if len(st.delta) > 0 { has_delta = true; break }
		}
		row_h: f32 = has_delta ? 58.0 : 46.0
		hdr_h: f32 = len(sec.title) > 0 ? 22.0 : 0.0
		return hdr_h + f32(rows) * row_h + f32(max(0, rows - 1)) * 10.0

	case .Bars:
		n := sec.count
		if n <= 0 do return 0
		hdr_h: f32 = len(sec.title) > 0 ? 24.0 : 0.0
		return hdr_h + f32(n) * 28.0

	case .Line:
		if sec.count <= 0 do return 0
		has_hdr := len(sec.title) > 0 || sec.count > 1 || (sec.count == 1 && len(doc.series[sec.start].label) > 0)
		hdr_h: f32 = has_hdr ? 24.0 : 0.0
		x_h: f32 = sec.label_count > 0 ? 18.0 : 8.0
		return hdr_h + 132.0 + x_h

	case .Spark:
		return 30.0

	case .Progress:
		return 36.0

	case .Kv:
		n := sec.count
		if n <= 0 do return 0
		hdr_h: f32 = len(sec.title) > 0 ? 22.0 : 0.0
		return hdr_h + f32(n) * 27.0

	case .Steps:
		n := sec.count
		if n <= 0 do return 0
		hdr_h: f32 = len(sec.title) > 0 ? 24.0 : 0.0
		total: f32 = hdr_h
		steps := doc.steps[sec.start : sec.start + n]
		for st, i in steps {
			h: f32 = len(st.detail) > 0 ? 38.0 : 24.0
			total += h
			if i < n - 1 do total += 6.0
		}
		return total

	case .Flow:
		if sec.count <= 0 do return 0
		nodes := doc.flow_nodes[sec.start : sec.start + sec.count]
		edges := doc.flow_edges[sec.edge_start : sec.edge_start + sec.edge_count]
		lay := visual_flow_compute_layout(nodes, edges, inner_w)
		hdr_h: f32 = len(sec.title) > 0 ? 24.0 : 0.0
		return hdr_h + max(44.0, lay.total_h) + 8.0

	case .Compare:
		n := sec.count
		if n <= 0 do return 0
		hdr_h: f32 = len(sec.title) > 0 ? 22.0 : 0.0
		return hdr_h + 26.0 + f32(n) * 28.0

	case .Callout:
		pad_y: f32 = 10.0
		body_w := max(40.0, inner_w - 28.0)
		th_h: f32 = len(sec.title) > 0 ? 20.0 : 0.0
		bh := visual_draw_callout_wrap(nil, sec.text, 0, 0, body_w, 13.0, 19.0, Color{})
		return max(34.0, pad_y * 2.0 + th_h + bh)
	}
	return 0
}

visual_measure_doc :: proc(doc: ^Visual_Doc, card_w: f32) -> f32 {
	inner_w := max(120.0, card_w - VISUAL_CARD_PAD_X * 2.0)
	h: f32 = VISUAL_CARD_PAD_Y * 2.0
	has_hdr := len(doc.title) > 0 || len(doc.subtitle) > 0
	if has_hdr {
		if len(doc.title) > 0 do h += 21.0
		if len(doc.subtitle) > 0 do h += 17.0
		if len(doc.sections) > 0 do h += 12.0
	}
	if len(doc.sections) == 0 {
		if !has_hdr do h += 20.0
		return h
	}
	for &sec, i in doc.sections {
		if i > 0 do h += VISUAL_SEC_GAP
		h += visual_measure_section(doc, &sec, inner_w)
	}
	return h
}

// ── Tooltip Overlay Drawer ───────────────────────────────────────────────────

@(private = "file")
visual_draw_tooltip :: proc(dl: ^Draw_List, tt: ^Visual_Tooltip_Pending, th: ^Theme) {
	if !tt.active || tt.count <= 0 do return
	pad_x: f32 = 10.0
	pad_y: f32 = 6.0
	line_h: f32 = 17.0
	max_tw: f32 = 0
	for i in 0 ..< tt.count {
		dw: f32 = tt.has_dot[i] ? 12.0 : 0.0
		w := measure_text(tt.lines[i], 11.5, .Tabular) + dw
		if w > max_tw do max_tw = w
	}
	bw := max_tw + pad_x * 2.0
	bh := f32(tt.count) * line_h + pad_y * 2.0

	// Keep tooltip cleanly inside the card bounds
	tx := tt.anchor.x + 10.0
	if tx + bw > tt.bounds.x + tt.bounds.w - 6.0 {
		tx = tt.anchor.x - bw - 10.0
	}
	tx = clamp(tx, tt.bounds.x + 6.0, max(tt.bounds.x + 6.0, tt.bounds.x + tt.bounds.w - bw - 6.0))
	ty := tt.anchor.y - bh - 8.0
	if ty < tt.bounds.y + 4.0 {
		ty = tt.anchor.y + 12.0
	}
	ty = clamp(ty, tt.bounds.y + 4.0, max(tt.bounds.y + 4.0, tt.bounds.y + tt.bounds.h - bh - 4.0))

	r := Rect{tx, ty, bw, bh}
	draw_shadow(dl, r, 8.0, 10.0, 3.0, Color{0, 0, 0, th.dark ? 0.36 : 0.14})
	draw_rect(dl, r, th.tooltip_bg, 8.0, th.border_strong, 0.75)
	ly := ty + pad_y
	for i in 0 ..< tt.count {
		lx := tx + pad_x
		if tt.has_dot[i] {
			draw_rect(dl, Rect{lx, ly + (line_h - 6.0) * 0.5, 6.0, 6.0}, tt.colors[i], 3.0)
			lx += 11.0
		}
		draw_text_centered_y(dl, tt.lines[i], lx, Rect{lx, ly, bw - (lx - tx) - pad_x + 4.0, line_h}, 11.5, th.tooltip_fg, .Tabular)
		ly += line_h
	}
}

// ── Section Drawers ──────────────────────────────────────────────────────────

@(private = "file")
visual_draw_section :: proc(
	dl: ^Draw_List,
	doc: ^Visual_Doc,
	sec: ^Visual_Section,
	x, y, w: f32,
	card_r: Rect,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
	alpha: f32,
	tt: ^Visual_Tooltip_Pending,
) -> f32 {
	fade :: #force_inline proc(c: Color, a: f32) -> Color {
		return Color{c[0], c[1], c[2], c[3] * a}
	}

	switch sec.kind {
	case .Metrics:
		n := sec.count
		if n <= 0 do return 0
		cy := y
		if len(sec.title) > 0 {
			draw_text_ellipsized(dl, sec.title, x, Rect{x, cy, w, 18.0}, w, 12.5, fade(th.text_secondary, alpha), .Medium)
			cy += 22.0
		}
		cols := clamp(int(w / 118.0), 1, min(4, n))
		rows := (n + cols - 1) / cols
		has_delta := false
		stats := doc.stats[sec.start : sec.start + n]
		for st in stats do if len(st.delta) > 0 { has_delta = true; break }
		row_h: f32 = has_delta ? 58.0 : 46.0
		col_w := w / f32(cols)

		for r_i in 0 ..< rows {
			ry := cy + f32(r_i) * (row_h + 10.0)
			if r_i > 0 {
				draw_rect(dl, Rect{x, ry - 5.0, w, 1.0}, fade(th.border, alpha))
			}
			for c_i in 0 ..< cols {
				idx := r_i * cols + c_i
				if idx >= n do break
				st := stats[idx]
				cx := x + f32(c_i) * col_w
				pad_l: f32 = c_i > 0 ? 12.0 : 0.0
				if c_i > 0 {
					draw_rect(dl, Rect{cx, ry + 4.0, 1.0, row_h - 8.0}, fade(th.border, alpha))
				}
				cw := max(20.0, col_w - pad_l - 8.0)
				draw_text_ellipsized(dl, st.label, cx + pad_l, Rect{cx + pad_l, ry, cw, 16.0}, cw, 11.5, fade(th.text_muted, alpha), .Regular)
				val_col := st.tone == .Neutral ? th.text : visual_tone_color(st.tone, th)
				draw_text_ellipsized(dl, st.value, cx + pad_l, Rect{cx + pad_l, ry + 18.0, cw, 24.0}, cw, 19.0, fade(val_col, alpha), .Tabular)
				if len(st.delta) > 0 {
					d_col := st.tone == .Neutral ? th.text_muted : visual_tone_color(st.tone, th)
					draw_text_ellipsized(dl, st.delta, cx + pad_l, Rect{cx + pad_l, ry + 43.0, cw, 15.0}, cw, 11.5, fade(d_col, alpha), .Tabular)
				}
			}
		}
		return (cy - y) + f32(rows) * row_h + f32(max(0, rows - 1)) * 10.0

	case .Bars:
		n := sec.count
		if n <= 0 do return 0
		cy := y
		if len(sec.title) > 0 {
			draw_text_ellipsized(dl, sec.title, x, Rect{x, cy, w, 18.0}, w, 12.5, fade(th.text_secondary, alpha), .Medium)
			cy += 24.0
		}
		bars := doc.bars[sec.start : sec.start + n]
		eff_max := visual_bars_effective_max(doc, sec)

		// Compute aligned label and value column widths
		lbl_w: f32 = 0
		val_w: f32 = 0
		val_strs := make([]string, n, context.temp_allocator)
		for b, bi in bars {
			lw := measure_text(b.label, 12.5, .Regular)
			if lw > lbl_w do lbl_w = lw
			nb: [48]u8
			vs := visual_format_num(b.value, sec.unit, nb[:])
			val_strs[bi] = strings.clone(vs, context.temp_allocator)
			vw := measure_text(vs, 12.0, .Tabular)
			if vw > val_w do val_w = vw
		}
		lbl_col_w := clamp(math.ceil(lbl_w) + 6.0, 56.0, w * 0.36)
		val_col_w := clamp(math.ceil(val_w) + 6.0, 42.0, w * 0.24)
		track_x := x + lbl_col_w + 8.0
		track_w := max(48.0, w - lbl_col_w - val_col_w - 16.0)

		for b, bi in bars {
			row_r := Rect{x - 4.0, cy, w + 8.0, 26.0}
			hov := !blocked && rect_contains(row_r, mx, my)
			if hov {
				draw_rect(dl, row_r, fade(th.hover_fill, alpha), 6.0)
			}
			draw_text_ellipsized(dl, b.label, x, Rect{x, cy, lbl_col_w, 26.0}, lbl_col_w, 12.5, fade(hov ? th.text : th.text_secondary, alpha), .Regular)

			// Track & bar fill
			bar_max := b.max_val > 0 ? b.max_val : eff_max
			frac := clamp(b.value / max(bar_max, 0.0001), 0.0, 1.0)
			ty := cy + (26.0 - 8.0) * 0.5
			draw_rect(dl, Rect{track_x, ty, track_w, 8.0}, fade(th.hover_fill, alpha), 4.0)
			fw := frac > 0 ? max(4.0, track_w * frac) : 0.0
			if fw > 0 {
				draw_rect(dl, Rect{track_x, ty, fw, 8.0}, fade(visual_bar_fill_color(b.tone, th), alpha), 4.0)
			}

			// Right-aligned tabular readout
			vs := val_strs[bi]
			vw := measure_text(vs, 12.0, .Tabular)
			vx := x + w - min(vw, val_col_w)
			draw_text_ellipsized(dl, vs, vx, Rect{vx, cy, val_col_w, 26.0}, val_col_w, 12.0, fade(th.text, alpha), .Tabular)

			if hov && tt != nil {
				pct := int(math.round(frac * 100.0))
				tt.active = true
				tt.anchor = {mx, cy}
				tt.bounds = card_r
				tt.lines[0] = fmt.tprintf("%s: %s (%d%%)", b.label, vs, pct)
				tt.colors[0] = visual_bar_fill_color(b.tone, th)
				tt.has_dot[0] = true
				tt.count = 1
			}
			cy += 28.0
		}
		return cy - y

	case .Line:
		if sec.count <= 0 do return 0
		sers := doc.series[sec.start : sec.start + sec.count]
		cy := y
		has_hdr := len(sec.title) > 0 || sec.count > 1 || (sec.count == 1 && len(sers[0].label) > 0)
		if has_hdr {
			// Draw legend right-aligned on the header line
			lx := x + w
			#reverse for s, si in sers {
				if len(s.label) == 0 do continue
				col := visual_series_color(si, s, th)
				lw := measure_text(s.label, 11.5, .Regular)
				item_w := lw + 12.0
				if lx - item_w < x + (len(sec.title) > 0 ? 110.0 : 0.0) do break
				lx -= item_w
				draw_rect(dl, Rect{lx, cy + 6.0, 6.0, 6.0}, fade(col, alpha), 3.0)
				draw_text_centered_y(dl, s.label, lx + 10.0, Rect{lx + 10.0, cy, lw + 2.0, 18.0}, 11.5, fade(th.text_muted, alpha), .Regular)
				lx -= 10.0
			}
			if len(sec.title) > 0 {
				tw := max(40.0, lx - x - 8.0)
				draw_text_ellipsized(dl, sec.title, x, Rect{x, cy, tw, 18.0}, tw, 12.5, fade(th.text_secondary, alpha), .Medium)
			}
			cy += 24.0
		}

		// Compute global min / max & max point count across all series
		min_v := f32(1e30)
		max_v := f32(-1e30)
		max_pts := 0
		for s in sers {
			pts := doc.points[s.pt_start : s.pt_start + s.pt_count]
			if len(pts) > max_pts do max_pts = len(pts)
			for p in pts {
				if p < min_v do min_v = p
				if p > max_v do max_v = p
			}
		}
		if max_pts <= 0 do return cy - y
		if abs(max_v - min_v) < 1e-4 {
			min_v -= 1.0
			max_v += 1.0
		} else {
			pad := (max_v - min_v) * 0.08
			min_v -= pad
			max_v += pad
		}

		// Y-axis tick formatting
		t_max_b, t_mid_b, t_min_b: [32]u8
		s_max := visual_format_num(max_v, sec.unit, t_max_b[:])
		s_mid := visual_format_num((min_v + max_v) * 0.5, sec.unit, t_mid_b[:])
		s_min := visual_format_num(min_v, sec.unit, t_min_b[:])
		axis_w := clamp(max(measure_text(s_max, 10.5, .Tabular), max(measure_text(s_mid, 10.5, .Tabular), measure_text(s_min, 10.5, .Tabular))) + 8.0, 34.0, 72.0)

		plot_x := x + axis_w + 4.0
		plot_w := max(60.0, w - axis_w - 8.0)
		plot_h: f32 = 122.0
		plot_y := cy + 6.0

		// Horizontal gridlines + Y ticks (3 crisp hairlines)
		ticks := [3]struct { frac: f32, lbl: string }{
			{0.0, s_max},
			{0.5, s_mid},
			{1.0, s_min},
		}
		for tk in ticks {
			gy := plot_y + tk.frac * plot_h
			draw_rect(dl, Rect{plot_x, gy, plot_w, 1.0}, fade(th.border, alpha))
			tw := measure_text(tk.lbl, 10.5, .Tabular)
			draw_text_centered_y(dl, tk.lbl, x + axis_w - tw, Rect{x, gy - 7.0, axis_w, 14.0}, 10.5, fade(th.text_muted, alpha), .Tabular)
		}

		// Subtle flat area fill under primary series (series 0)
		if len(sers) >= 1 && sers[0].pt_count >= 2 {
			s0 := sers[0]
			pts := doc.points[s0.pt_start : s0.pt_start + s0.pt_count]
			col := visual_series_color(0, s0, th)
			fill_col := Color{col[0], col[1], col[2], (th.dark ? 0.08 : 0.07) * alpha}
			strips := clamp(int(plot_w / 3.0), 16, 120)
			sw := plot_w / f32(strips)
			for k in 0 ..< strips {
				u := (f32(k) + 0.5) / f32(strips)
				fp := u * f32(len(pts) - 1)
				i0 := clamp(int(math.floor(fp)), 0, len(pts) - 1)
				i1 := min(i0 + 1, len(pts) - 1)
				t := fp - f32(i0)
				v := pts[i0] + (pts[i1] - pts[i0]) * t
				py := plot_y + (1.0 - (v - min_v) / (max_v - min_v)) * plot_h
				sh := max(0, (plot_y + plot_h) - py)
				if sh > 0.5 {
					draw_rect(dl, Rect{plot_x + f32(k) * sw, py, sw + 0.5, sh}, fill_col)
				}
			}
		}

		// Draw each series polyline using kind-22 anti-aliased line segments
		for s, si in sers {
			pts := doc.points[s.pt_start : s.pt_start + s.pt_count]
			if len(pts) == 0 do continue
			col := fade(visual_series_color(si, s, th), alpha)
			if len(pts) == 1 {
				px := plot_x + plot_w * 0.5
				py := plot_y + (1.0 - (pts[0] - min_v) / (max_v - min_v)) * plot_h
				draw_rect(dl, Rect{px - 3.0, py - 3.0, 6.0, 6.0}, col, 3.0)
				continue
			}
			step_x := plot_w / f32(max(1, max_pts - 1))
			prev: [2]f32
			for p, pi in pts {
				px := plot_x + f32(pi) * step_x
				py := plot_y + (1.0 - (p - min_v) / (max_v - min_v)) * plot_h
				cur := [2]f32{px, py}
				if pi > 0 {
					draw_line_piece(dl, prev, cur, 2.0, 2.0, 0, 0, 0, col)
				}
				prev = cur
			}
			// Draw subtle crisp point markers when point count is small
			if len(pts) <= 16 {
				for p, pi in pts {
					px := plot_x + f32(pi) * step_x
					py := plot_y + (1.0 - (p - min_v) / (max_v - min_v)) * plot_h
					draw_rect(dl, Rect{px - 2.25, py - 2.25, 4.5, 4.5}, col, 2.25)
				}
			}
		}

		// Optional X-axis labels (evenly sampled so they never collide)
		if sec.label_count > 0 {
			xl := doc.x_labels[sec.label_start : sec.label_start + sec.label_count]
			max_ticks := clamp(int(plot_w / 58.0), 2, len(xl))
			step := max(1, (len(xl) - 1) / max(1, max_ticks - 1))
			for i := 0; i < len(xl); i += step {
				frac := len(xl) > 1 ? f32(i) / f32(len(xl) - 1) : 0.0
				lw := measure_text(xl[i], 10.5, .Tabular)
				lx := clamp(plot_x + frac * plot_w - lw * 0.5, plot_x, max(plot_x, plot_x + plot_w - lw))
				draw_text_centered_y(dl, xl[i], lx, Rect{lx, plot_y + plot_h + 4.0, lw + 2.0, 14.0}, 10.5, fade(th.text_muted, alpha), .Tabular)
			}
		}

		// Interactive hover crosshair & exact readout!
		plot_hit := Rect{plot_x - 4.0, plot_y - 4.0, plot_w + 8.0, plot_h + 8.0}
		if !blocked && max_pts >= 1 && rect_contains(plot_hit, mx, my) {
			idx := 0
			if max_pts > 1 {
				u := clamp((mx - plot_x) / plot_w, 0.0, 1.0)
				idx = clamp(int(math.round(u * f32(max_pts - 1))), 0, max_pts - 1)
			}
			hx := max_pts > 1 ? (plot_x + f32(idx) * (plot_w / f32(max_pts - 1))) : (plot_x + plot_w * 0.5)
			draw_rect(dl, Rect{hx, plot_y, 1.0, plot_h}, fade(th.border_strong, alpha))

			if tt != nil {
				tt.active = true
				tt.anchor = {hx, my}
				tt.bounds = card_r
				tt.count = 0
				if sec.label_count > 0 && idx < sec.label_count {
					tt.lines[tt.count] = doc.x_labels[sec.label_start + idx]
					tt.has_dot[tt.count] = false
					tt.count += 1
				}
				for s, si in sers {
					if idx >= s.pt_count || tt.count >= len(tt.lines) do continue
					v := doc.points[s.pt_start + idx]
					py := plot_y + (1.0 - (v - min_v) / (max_v - min_v)) * plot_h
					col := visual_series_color(si, s, th)
					draw_rect(dl, Rect{hx - 4.0, py - 4.0, 8.0, 8.0}, surface_color(th, 2), 4.0, col, 2.0)
					vb: [32]u8
					vs := visual_format_num(v, sec.unit, vb[:])
					tt.lines[tt.count] = len(s.label) > 0 ? fmt.tprintf("%s: %s", s.label, vs) : strings.clone(vs, context.temp_allocator)
					tt.colors[tt.count] = col
					tt.has_dot[tt.count] = true
					tt.count += 1
				}
			}
		}

		x_h: f32 = sec.label_count > 0 ? 18.0 : 8.0
		return (cy - y) + 132.0 + x_h

	case .Spark:
		pts := doc.points[sec.start : sec.start + sec.count]
		if len(pts) == 0 do return 0
		row_h: f32 = 30.0
		last_v := pts[len(pts) - 1]
		vb: [40]u8
		vs := visual_format_num(last_v, sec.unit, vb[:])
		val_w := clamp(measure_text(vs, 12.5, .Tabular) + 8.0, 44.0, w * 0.28)
		spark_w := clamp(w * 0.36, 72.0, 170.0)
		lbl_w := max(40.0, w - spark_w - val_w - 16.0)
		spark_x := x + lbl_w + 8.0
		spark_y := y + 5.0
		spark_h: f32 = 20.0

		draw_text_ellipsized(dl, sec.title, x, Rect{x, y, lbl_w, row_h}, lbl_w, 12.5, fade(th.text_secondary, alpha), .Regular)

		min_v, max_v := pts[0], pts[0]
		for p in pts {
			if p < min_v do min_v = p
			if p > max_v do max_v = p
		}
		if abs(max_v - min_v) < 1e-4 {
			min_v -= 1.0
			max_v += 1.0
		}
		col := fade(sec.tone == .Neutral ? visual_tone_color(.Info, th) : visual_tone_color(sec.tone, th), alpha)
		prev: [2]f32
		for p, pi in pts {
			px := len(pts) > 1 ? (spark_x + f32(pi) / f32(len(pts) - 1) * spark_w) : (spark_x + spark_w * 0.5)
			py := spark_y + (1.0 - (p - min_v) / (max_v - min_v)) * spark_h
			cur := [2]f32{px, py}
			if pi > 0 {
				draw_line_piece(dl, prev, cur, 1.75, 1.75, 0, 0, 0, col)
			}
			prev = cur
		}
		draw_rect(dl, Rect{prev.x - 2.5, prev.y - 2.5, 5.0, 5.0}, col, 2.5)

		// Hover readout along the sparkline
		spark_hit := Rect{spark_x - 4.0, y, spark_w + 8.0, row_h}
		if !blocked && rect_contains(spark_hit, mx, my) && tt != nil {
			idx := len(pts) > 1 ? clamp(int(math.round(((mx - spark_x) / spark_w) * f32(len(pts) - 1))), 0, len(pts) - 1) : 0
			px := len(pts) > 1 ? (spark_x + f32(idx) / f32(len(pts) - 1) * spark_w) : (spark_x + spark_w * 0.5)
			py := spark_y + (1.0 - (pts[idx] - min_v) / (max_v - min_v)) * spark_h
			draw_rect(dl, Rect{px - 3.5, py - 3.5, 7.0, 7.0}, surface_color(th, 2), 3.5, col, 1.8)
			hb: [40]u8
			hvs := visual_format_num(pts[idx], sec.unit, hb[:])
			tt.active = true
			tt.anchor = {px, y}
			tt.bounds = card_r
			tt.lines[0] = fmt.tprintf("%s #%d: %s", sec.title, idx + 1, hvs)
			tt.colors[0] = col
			tt.has_dot[0] = true
			tt.count = 1
		}

		vw := measure_text(vs, 12.5, .Tabular)
		vx := x + w - min(vw, val_w)
		draw_text_ellipsized(dl, vs, vx, Rect{vx, y, val_w, row_h}, val_w, 12.5, fade(th.text, alpha), .Tabular)
		return row_h

	case .Progress:
		frac := clamp(sec.value / max(sec.max_val, 0.0001), 0.0, 1.0)
		rb: [48]u8
		val_lbl: string
		if len(sec.unit) > 0 {
			val_lbl = visual_format_num(sec.value, sec.unit, rb[:])
		} else if abs(sec.max_val - 100.0) < 0.01 {
			val_lbl = fmt.bprintf(rb[:], "%d%%", int(math.round(frac * 100.0)))
		} else {
			b1, b2: [20]u8
			val_lbl = fmt.bprintf(rb[:], "%s / %s", visual_format_num(sec.value, "", b1[:]), visual_format_num(sec.max_val, "", b2[:]))
		}
		vw := measure_text(val_lbl, 12.0, .Tabular)
		lbl_max := max(40.0, w - vw - 12.0)
		draw_text_ellipsized(dl, sec.title, x, Rect{x, y, lbl_max, 18.0}, lbl_max, 12.5, fade(th.text_secondary, alpha), .Regular)
		draw_text_centered_y(dl, val_lbl, x + w - vw, Rect{x + w - vw, y, vw + 2.0, 18.0}, 12.0, fade(th.text, alpha), .Tabular)

		ty := y + 24.0
		draw_rect(dl, Rect{x, ty, w, 7.0}, fade(th.hover_fill, alpha), 3.5)
		fw := frac > 0 ? max(4.0, w * frac) : 0.0
		if fw > 0 {
			draw_rect(dl, Rect{x, ty, fw, 7.0}, fade(visual_bar_fill_color(sec.tone, th), alpha), 3.5)
		}
		return 36.0

	case .Kv:
		n := sec.count
		if n <= 0 do return 0
		cy := y
		if len(sec.title) > 0 {
			draw_text_ellipsized(dl, sec.title, x, Rect{x, cy, w, 18.0}, w, 12.5, fade(th.text_secondary, alpha), .Medium)
			cy += 22.0
		}
		items := doc.kv_items[sec.start : sec.start + n]
		key_w := clamp(w * 0.36, 84.0, 210.0)
		val_x := x + key_w + 12.0
		val_w := max(40.0, w - key_w - 12.0)
		for it, i in items {
			if i > 0 {
				draw_rect(dl, Rect{x, cy, w, 1.0}, fade(th.border, alpha))
			}
			draw_text_ellipsized(dl, it.key, x, Rect{x, cy, key_w, 27.0}, key_w, 12.5, fade(th.text_muted, alpha), .Regular)
			draw_text_ellipsized(dl, it.value, val_x, Rect{val_x, cy, val_w, 27.0}, val_w, 12.5, fade(th.text, alpha), .Regular)
			cy += 27.0
		}
		return cy - y

	case .Steps:
		n := sec.count
		if n <= 0 do return 0
		cy := y
		if len(sec.title) > 0 {
			draw_text_ellipsized(dl, sec.title, x, Rect{x, cy, w, 18.0}, w, 12.5, fade(th.text_secondary, alpha), .Medium)
			cy += 24.0
		}
		steps := doc.steps[sec.start : sec.start + n]
		rail_x := x + 7.0
		tx := x + 22.0
		tw := max(40.0, w - 22.0)

		for st, i in steps {
			sh: f32 = len(st.detail) > 0 ? 38.0 : 24.0
			dot_cy := cy + 10.0
			if i < n - 1 {
				next_dot := cy + sh + 6.0 + 10.0
				draw_rect(dl, Rect{rail_x - 0.5, dot_cy + 6.0, 1.0, max(0, next_dot - dot_cy - 12.0)}, fade(th.border_strong, alpha))
			}
			switch st.state {
			case .Done:
				c := fade(visual_tone_color(.Good, th), alpha)
				draw_rect(dl, Rect{rail_x - 5.5, dot_cy - 5.5, 11.0, 11.0}, c, 5.5)
				fg := th.dark ? rgba_hex(0x0F0F10, alpha) : rgba_hex(0xFFFFFF, alpha)
				draw_line_piece(dl, {rail_x - 2.6, dot_cy + 0.1}, {rail_x - 0.5, dot_cy + 2.3}, 1.4, 1.4, 0, 0, 0, fg)
				draw_line_piece(dl, {rail_x - 0.5, dot_cy + 2.3}, {rail_x + 3.0, dot_cy - 2.1}, 1.4, 1.4, 0, 0, 0, fg)
			case .Active:
				c := fade(visual_tone_color(.Info, th), alpha)
				draw_rect(dl, Rect{rail_x - 5.5, dot_cy - 5.5, 11.0, 11.0}, Color{c[0], c[1], c[2], 0.18 * alpha}, 5.5, c, 1.5)
				draw_rect(dl, Rect{rail_x - 2.25, dot_cy - 2.25, 4.5, 4.5}, c, 2.25)
			case .Failed:
				c := fade(visual_tone_color(.Bad, th), alpha)
				draw_rect(dl, Rect{rail_x - 5.5, dot_cy - 5.5, 11.0, 11.0}, c, 5.5)
				fg := th.dark ? rgba_hex(0x0F0F10, alpha) : rgba_hex(0xFFFFFF, alpha)
				draw_line_piece(dl, {rail_x - 2.2, dot_cy - 2.2}, {rail_x + 2.2, dot_cy + 2.2}, 1.4, 1.4, 0, 0, 0, fg)
				draw_line_piece(dl, {rail_x + 2.2, dot_cy - 2.2}, {rail_x - 2.2, dot_cy + 2.2}, 1.4, 1.4, 0, 0, 0, fg)
			case .Pending:
				draw_rect(dl, Rect{rail_x - 5.0, dot_cy - 5.0, 10.0, 10.0}, Color{0, 0, 0, 0}, 5.0, fade(th.border_strong, alpha), 1.4)
			}

			lbl_col := st.state == .Pending ? th.text_muted : th.text
			draw_text_ellipsized(dl, st.label, tx, Rect{tx, cy, tw, 20.0}, tw, 13.0, fade(lbl_col, alpha), st.state == .Active ? .Medium : .Regular)
			if len(st.detail) > 0 {
				draw_text_ellipsized(dl, st.detail, tx, Rect{tx, cy + 20.0, tw, 17.0}, tw, 12.0, fade(th.text_muted, alpha), .Regular)
			}
			cy += sh + (i < n - 1 ? 6.0 : 0.0)
		}
		return cy - y

	case .Flow:
		if sec.count <= 0 do return 0
		cy := y
		if len(sec.title) > 0 {
			draw_text_ellipsized(dl, sec.title, x, Rect{x, cy, w, 18.0}, w, 12.5, fade(th.text_secondary, alpha), .Medium)
			cy += 24.0
		}
		nodes := doc.flow_nodes[sec.start : sec.start + sec.count]
		edges := doc.flow_edges[sec.edge_start : sec.edge_start + sec.edge_count]
		lay := visual_flow_compute_layout(nodes, edges, w)

		ox := x + max(0, (w - lay.total_w) * 0.5)
		oy := cy + 4.0

		// 1. Draw connectors first so nodes sit crisply above them
		edge_col := fade(th.border_strong, alpha)
		for e, ei in edges {
			u := lay.edge_from[ei]
			v := lay.edge_to[ei]
			if u < 0 || v < 0 do continue
			nu := lay.nodes[u]
			nv := lay.nodes[v]
			if lay.edge_back[ei] {
				// Route back-edge smoothly below the graph so cycles stay legible
				p0 := [2]f32{ox + nu.x + nu.w * 0.5, oy + nu.y + nu.h}
				p3 := [2]f32{ox + nv.x + nv.w * 0.5, oy + nv.y + nv.h}
				by := oy + lay.total_h - 6.0
				p1 := [2]f32{p0.x, by}
				p2 := [2]f32{p3.x, by}
				draw_line_piece(dl, p0, p1, 1.25, 1.25, 0, 6.0, 0.55, edge_col)
				draw_line_piece(dl, p1, p2, 1.25, 1.25, 0, 6.0, 0.55, edge_col)
				draw_line_piece(dl, p2, p3, 1.25, 1.25, 0, 6.0, 0.55, edge_col)
				visual_draw_arrow(dl, p3, {0, -1}, 5.5, edge_col)
				if len(e.label) > 0 {
					lw := measure_text(e.label, 10.5, .Regular)
					mx_e := (p1.x + p2.x) * 0.5
					bg_r := Rect{mx_e - lw * 0.5 - 4.0, by - 8.0, lw + 8.0, 15.0}
					draw_rect(dl, bg_r, surface_color(th, 2), 4.0)
					draw_text_center(dl, e.label, bg_r, 10.5, fade(th.text_muted, alpha), .Regular)
				}
			} else {
				p0 := [2]f32{ox + nu.x + nu.w, oy + nu.y + nu.h * 0.5}
				p3 := [2]f32{ox + nv.x, oy + nv.y + nv.h * 0.5}
				if abs(p0.y - p3.y) < 1.5 {
					draw_line_piece(dl, p0, p3, 1.5, 1.5, 0, 0, 0, edge_col)
				} else {
					// Smooth cubic Bezier curve via 10 kind-22 line segments
					dx := max(18.0, (p3.x - p0.x) * 0.5)
					c1 := [2]f32{p0.x + dx, p0.y}
					c2 := [2]f32{p3.x - dx, p3.y}
					prev := p0
					SEGS :: 10
					for k in 1 ..= SEGS {
						t := f32(k) / f32(SEGS)
						u1 := 1.0 - t
						pt := p0 * (u1 * u1 * u1) + c1 * (3.0 * u1 * u1 * t) + c2 * (3.0 * u1 * t * t) + p3 * (t * t * t)
						draw_line_piece(dl, prev, pt, 1.5, 1.5, 0, 0, 0, edge_col)
						prev = pt
					}
				}
				visual_draw_arrow(dl, p3, {1, 0}, 6.0, edge_col)
				if len(e.label) > 0 {
					lw := measure_text(e.label, 10.5, .Regular)
					mx_e := (p0.x + p3.x - 6.0) * 0.5
					my_e := (p0.y + p3.y) * 0.5
					bg_r := Rect{mx_e - lw * 0.5 - 4.0, my_e - 16.0, lw + 8.0, 14.0}
					draw_rect(dl, bg_r, surface_color(th, 2), 4.0)
					draw_text_center(dl, e.label, bg_r, 10.5, fade(th.text_muted, alpha), .Regular)
				}
			}
		}

		// 2. Draw Fluid nodes
		for nd, ni in nodes {
			nl := lay.nodes[ni]
			nr := Rect{ox + nl.x, oy + nl.y, nl.w, nl.h}
			fill := th.dark ? surface_color(th, 3) : surface_color(th, 1)
			bcol := nd.tone == .Neutral ? th.border_strong : visual_tone_color(nd.tone, th)
			if nd.tone != .Neutral {
				bcol[3] = th.dark ? 0.58 : 0.50
			}
			draw_rect(dl, nr, fade(fill, alpha), 8.0, fade(bcol, alpha), 1.0)
			if len(nd.sub) > 0 {
				draw_text_ellipsized(dl, nd.label, nr.x + 10.0, Rect{nr.x + 10.0, nr.y + 6.0, max(10, nr.w - 20.0), 18.0}, max(10, nr.w - 20.0), 12.5, fade(th.text, alpha), .Medium)
				draw_text_ellipsized(dl, nd.sub, nr.x + 10.0, Rect{nr.x + 10.0, nr.y + 24.0, max(10, nr.w - 20.0), 16.0}, max(10, nr.w - 20.0), 11.0, fade(th.text_muted, alpha), .Regular)
			} else {
				draw_text_ellipsized(dl, nd.label, nr.x + 10.0, nr, max(10, nr.w - 20.0), 12.5, fade(th.text, alpha), .Medium)
			}
		}

		return (cy - y) + max(44.0, lay.total_h) + 8.0

	case .Compare:
		n := sec.count
		if n <= 0 do return 0
		cy := y
		if len(sec.title) > 0 {
			draw_text_ellipsized(dl, sec.title, x, Rect{x, cy, w, 18.0}, w, 12.5, fade(th.text_secondary, alpha), .Medium)
			cy += 22.0
		}
		diffs := doc.diffs[sec.start : sec.start + n]
		lbl_w := w * 0.42
		col_w := (w - lbl_w - 20.0) * 0.5
		left_x := x + lbl_w
		arrow_x := left_x + col_w
		right_x := arrow_x + 20.0

		// Header row
		hdr_r := Rect{x, cy, w, 24.0}
		draw_rect(dl, hdr_r, fade(th.hover_fill, alpha), 6.0)
		draw_text_ellipsized(dl, sec.left_lbl, left_x + 6.0, hdr_r, max(10, col_w - 8.0), 11.5, fade(th.text_muted, alpha), .Medium)
		draw_text_ellipsized(dl, sec.right_lbl, right_x + 6.0, hdr_r, max(10, col_w - 8.0), 11.5, fade(th.text_secondary, alpha), .Medium)
		cy += 26.0

		for d, i in diffs {
			if i > 0 {
				draw_rect(dl, Rect{x, cy, w, 1.0}, fade(th.border, alpha))
			}
			rr := Rect{x, cy, w, 28.0}
			draw_text_ellipsized(dl, d.label, x + 2.0, rr, max(20, lbl_w - 8.0), 12.5, fade(th.text_secondary, alpha), .Regular)
			draw_text_ellipsized(dl, d.before, left_x + 6.0, rr, max(10, col_w - 8.0), 12.5, fade(th.text_muted, alpha), .Tabular)
			draw_text_center(dl, "→", Rect{arrow_x, cy, 20.0, 28.0}, 11.5, fade(th.text_muted, alpha), .Regular)
			a_col := d.tone == .Neutral ? th.text : visual_tone_color(d.tone, th)
			draw_text_ellipsized(dl, d.after, right_x + 6.0, rr, max(10, col_w - 8.0), 12.5, fade(a_col, alpha), .Tabular)
			cy += 28.0
		}
		return cy - y

	case .Callout:
		accent := visual_tone_color(sec.tone, th)
		pad_y: f32 = 10.0
		body_w := max(40.0, w - 28.0)
		th_h: f32 = len(sec.title) > 0 ? 20.0 : 0.0
		bh := visual_draw_callout_wrap(nil, sec.text, 0, 0, body_w, 13.0, 19.0, Color{})
		total_h := max(34.0, pad_y * 2.0 + th_h + bh)

		tint := Color{accent[0], accent[1], accent[2], (th.dark ? 0.08 : 0.065) * alpha}
		draw_rect(dl, Rect{x, y, w, total_h}, tint, 8.0)
		draw_rect(dl, Rect{x, y + 4.0, 2.5, max(8.0, total_h - 8.0)}, fade(accent, alpha), 1.25)

		ty := y + pad_y
		if len(sec.title) > 0 {
			draw_text_ellipsized(dl, sec.title, x + 14.0, Rect{x + 14.0, ty, body_w, 18.0}, body_w, 12.5, fade(th.text, alpha), .Medium)
			ty += 20.0
		}
		if len(sec.text) > 0 {
			_ = visual_draw_callout_wrap(dl, sec.text, x + 14.0, ty, body_w, 13.0, 19.0, fade(th.text_secondary, alpha))
		}
		return total_h
	}
	return 0
}

// ── Main Entry Point (called from words_md.odin `case .Visual:`) ─────────────

visual_layout_or_draw :: proc(
	dl: ^Draw_List, // nil = measure only!
	lines: []string,
	fence_open: bool,
	x, y, w: f32,
	sm: Size_Metrics,
	th: ^Theme,
	copied: bool,
	copy_lbl, copied_lbl: string,
	mx, my: f32,
	blocked: bool,
	wi: ^Words_Interact = nil,
	sel: ^Words_Selection = nil,
	wide: Words_Wide = {},
	opens_reply: bool = false,
) -> f32 {
	key := visual_block_key(lines)
	show_source := visual_show_source_get(key)

	// Source mode: reuse Diri's crisp code block layout with a "Visual" flip button!
	if show_source {
		cpt: f32 = sm.code_pt > 0 ? sm.code_pt : 12.0
		clh := cpt + 6.0
		cb_h := 34.0 + 18.0 + f32(max(1, len(lines))) * clh
		if dl != nil {
			r := Rect{x, y, w, cb_h}
			cbtn := draw_words_code_block(dl, r, "visual", lines, fence_open, copied, copy_lbl, copied_lbl, th, mx, my, blocked, cpt)
			// Add "Visual" toggle button directly left of Copy
			v_lbl := "Visual"
			vw := max(52.0, measure_text(v_lbl, 11.5, .Regular) + 18.0)
			vx := (cbtn.w > 0 ? cbtn.x : (r.x + r.w - 8.0)) - vw - 4.0
			vbtn := Rect{vx, r.y + 5.0, vw, 24.0}
			vhov := !blocked && rect_contains(vbtn, mx, my)
			draw_ff_button(dl, vbtn, v_lbl, .Ghost, th, .Compact, vhov, false, false)
			visual_record_toggle_hit(dl, vbtn, key)

			// Copy payload & selectable source lines
			csb: strings.Builder
			strings.builder_init(&csb, context.temp_allocator)
			cy_line := y + 34.0 + 10.0
			for cl, cli in lines {
				if cli > 0 do strings.write_byte(&csb, '\n')
				strings.write_string(&csb, cl)
				lr := Rect{x + 14.0, cy_line, max(0, w - 28.0), clh}
				words_record_run(wi, lr, cl, cpt, .Mono)
				cy_line += clh
			}
			words_record_copy(wi, cbtn, strings.to_string(csb))
		}
		return cb_h + 12.0
	}

	doc := visual_parse_lines(lines, fence_open, context.temp_allocator)

	// Measure height strictly at column width `w` so height caches stay invariant regardless of `wide`!
	card_h := visual_measure_doc(&doc, w)

	if dl == nil {
		return card_h + 12.0
	}

	// If a <flow> diagram benefits from wider lane room, let the card expand cleanly like wide tables
	card_x := x
	card_w := w
	if wide.right > x + w {
		desired_w := w
		for &sec in doc.sections {
			if sec.kind == .Flow && sec.count > 0 {
				nodes := doc.flow_nodes[sec.start : sec.start + sec.count]
				edges := doc.flow_edges[sec.edge_start : sec.edge_start + sec.edge_count]
				// Check unconstrained natural width
				nat := visual_flow_compute_layout(nodes, edges, 0)
				need := nat.total_w + VISUAL_CARD_PAD_X * 2.0
				if need > desired_w do desired_w = need
			}
		}
		if desired_w > w {
			card_x, card_w = words_table_place(x, w, min(desired_w, w + 320.0), wide, opens_reply)
		}
	}

	card_r := Rect{card_x, y, card_w, card_h}
	draw_surface(dl, card_r, 2, 12.0, th, 0)

	old_clip := clip_push(dl, card_r)
	defer dl.clip = old_clip

	reveal := visual_anim_reveal_factor(key, doc.element_cnt, fence_open)
	inner_x := card_x + VISUAL_CARD_PAD_X
	inner_w := max(120.0, card_w - VISUAL_CARD_PAD_X * 2.0)
	cy := y + VISUAL_CARD_PAD_Y

	card_hov := !blocked && rect_contains(card_r, mx, my)
	show_actions := card_hov && len(copy_lbl) > 0
	actions_reserve: f32 = show_actions ? 124.0 : 0.0

	has_hdr := len(doc.title) > 0 || len(doc.subtitle) > 0
	if has_hdr {
		if len(doc.title) > 0 {
			tw := max(60.0, inner_w - actions_reserve)
			draw_text_ellipsized(dl, doc.title, inner_x, Rect{inner_x, cy, tw, 20.0}, tw, 14.5, th.text, .Medium)
			words_record_run(wi, Rect{inner_x, cy, tw, 20.0}, doc.title, 14.5, .Medium)
			cy += 21.0
		}
		if len(doc.subtitle) > 0 {
			sw := max(60.0, inner_w - (len(doc.title) == 0 ? actions_reserve : 0.0))
			draw_text_ellipsized(dl, doc.subtitle, inner_x, Rect{inner_x, cy, sw, 17.0}, sw, 12.0, th.text_muted, .Regular)
			cy += 17.0
		}
		if len(doc.sections) > 0 {
			cy += 6.0
			draw_rect(dl, Rect{inner_x, cy, inner_w, 1.0}, th.border)
			cy += 6.0
		}
	}

	// Render sections (last section receives the smooth streaming reveal while fence is open!)
	tt: Visual_Tooltip_Pending
	if len(doc.sections) == 0 {
		if !has_hdr {
			// Quiet placeholder while first tag streams in — never flashes raw markup!
			if fence_open {
				draw_rect(dl, Rect{inner_x, cy + 5.0, min(inner_w * 0.45, 160.0), 8.0}, th.hover_fill, 4.0)
			}
		}
	} else {
		for &sec, si in doc.sections {
			if si > 0 {
				cy += VISUAL_SEC_GAP * 0.5
				draw_rect(dl, Rect{inner_x, cy, inner_w, 1.0}, th.border)
				cy += VISUAL_SEC_GAP * 0.5
			}
			is_tail := fence_open && si == len(doc.sections) - 1
			sec_alpha := is_tail ? max(0.15, reveal) : 1.0
			sec_dy := is_tail ? (1.0 - reveal) * 4.0 : 0.0
			sh := visual_draw_section(dl, &doc, &sec, inner_x, cy + sec_dy, inner_w, card_r, th, mx, my, blocked, sec_alpha, &tt)
			cy += sh
		}
	}

	// Draw interactive hover tooltip on top of all section primitives
	if tt.active {
		visual_draw_tooltip(dl, &tt, th)
	}

	// Quiet top-right Source + Copy controls on card hover
	if show_actions {
		clbl := copied ? copied_lbl : copy_lbl
		cw := max(48.0, measure_text(clbl, 11.0, .Regular) + 16.0)
		slbl := "Source"
		sw := max(52.0, measure_text(slbl, 11.0, .Regular) + 16.0)

		ax := card_x + card_w - VISUAL_CARD_PAD_X - cw - sw - 4.0
		ay := y + 8.0
		// Subtle solid backing behind floating hover buttons when there is no header row
		if !has_hdr {
			bg_r := Rect{ax - 3.0, ay - 2.0, sw + cw + 10.0, 26.0}
			bg_col := surface_color(th, 2)
			bg_col[3] = 0.96
			draw_rect(dl, bg_r, bg_col, 13.0, th.border, 1.0)
		}

		sbtn := Rect{ax, ay, sw, 22.0}
		cbtn := Rect{ax + sw + 4.0, ay, cw, 22.0}
		shov := rect_contains(sbtn, mx, my)
		chov := rect_contains(cbtn, mx, my)
		draw_ff_button(dl, sbtn, slbl, .Ghost, th, .Compact, shov, false, false)
		draw_ff_button(dl, cbtn, clbl, .Ghost, th, .Compact, chov, false, false)

		visual_record_toggle_hit(dl, sbtn, key)
		raw_sb: strings.Builder
		strings.builder_init(&raw_sb, context.temp_allocator)
		for ln, li in lines {
			if li > 0 do strings.write_byte(&raw_sb, '\n')
			strings.write_string(&raw_sb, ln)
		}
		words_record_copy(wi, cbtn, strings.to_string(raw_sb))
	}

	return card_h + 12.0
}

// ── Graceful TUI / Plain-Text Rendering ──────────────────────────────────────

visual_append_ansi_lines :: proc(lines: []string, streaming: bool, max_cols: int, out_lines: ^[dynamic]string, allocator := context.temp_allocator) {
	doc := visual_parse_lines(lines, streaming, allocator)
	hdr := len(doc.title) > 0 ? doc.title : "Visual"
	append(out_lines, fmt.tprintf("  \x1b[1m┌─ %s\x1b[0m", hdr))
	if len(doc.subtitle) > 0 {
		append(out_lines, fmt.tprintf("  \x1b[2m│ %s\x1b[0m", doc.subtitle))
	}
	for &sec in doc.sections {
		switch sec.kind {
		case .Metrics:
			sb: strings.Builder
			strings.builder_init(&sb, allocator)
			strings.write_string(&sb, "  │ ")
			for st, i in doc.stats[sec.start : sec.start + sec.count] {
				if i > 0 do strings.write_string(&sb, " · ")
				fmt.sbprintf(&sb, "%s: \x1b[1m%s\x1b[0m", st.label, st.value)
				if len(st.delta) > 0 do fmt.sbprintf(&sb, " (%s)", st.delta)
			}
			append(out_lines, strings.to_string(sb))
		case .Bars:
			if len(sec.title) > 0 do append(out_lines, fmt.tprintf("  │ %s", sec.title))
			eff_max := visual_bars_effective_max(&doc, &sec)
			for b in doc.bars[sec.start : sec.start + sec.count] {
				n := clamp(int(math.round((b.value / eff_max) * 16.0)), 0, 16)
				nb: [32]u8
				vs := visual_format_num(b.value, sec.unit, nb[:])
				sb: strings.Builder
				strings.builder_init(&sb, allocator)
				fmt.sbprintf(&sb, "  │ %-14s ", b.label)
				for _ in 0 ..< n do strings.write_string(&sb, "█")
				for _ in n ..< 16 do strings.write_string(&sb, "░")
				fmt.sbprintf(&sb, " %s", vs)
				append(out_lines, strings.to_string(sb))
			}
		case .Line:
			if len(sec.title) > 0 do append(out_lines, fmt.tprintf("  │ %s", sec.title))
			for s in doc.series[sec.start : sec.start + sec.count] {
				pts := doc.points[s.pt_start : s.pt_start + s.pt_count]
				if len(pts) > 0 {
					b0, b1: [24]u8
					append(out_lines, fmt.tprintf("  │ %s: %s → %s (%d pts)", len(s.label) > 0 ? s.label : "Series", visual_format_num(pts[0], sec.unit, b0[:]), visual_format_num(pts[len(pts) - 1], sec.unit, b1[:]), len(pts)))
				}
			}
		case .Spark:
			pts := doc.points[sec.start : sec.start + sec.count]
			if len(pts) > 0 {
				nb: [24]u8
				append(out_lines, fmt.tprintf("  │ %s: %s (%d pts)", sec.title, visual_format_num(pts[len(pts) - 1], sec.unit, nb[:]), len(pts)))
			}
		case .Progress:
			pct := int(math.round(clamp(sec.value / max(sec.max_val, 0.0001), 0.0, 1.0) * 100.0))
			append(out_lines, fmt.tprintf("  │ %s: %d%%", sec.title, pct))
		case .Kv:
			for it in doc.kv_items[sec.start : sec.start + sec.count] {
				append(out_lines, fmt.tprintf("  │ %s: %s", it.key, it.value))
			}
		case .Steps:
			for st in doc.steps[sec.start : sec.start + sec.count] {
				mark := "○"
				switch st.state {
				case .Done:    mark = "●"
				case .Active:  mark = "◐"
				case .Failed:  mark = "✕"
				case .Pending: mark = "○"
				}
				if len(st.detail) > 0 {
					append(out_lines, fmt.tprintf("  │ %s %s — %s", mark, st.label, st.detail))
				} else {
					append(out_lines, fmt.tprintf("  │ %s %s", mark, st.label))
				}
			}
		case .Flow:
			for e in doc.flow_edges[sec.edge_start : sec.edge_start + sec.edge_count] {
				if len(e.label) > 0 {
					append(out_lines, fmt.tprintf("  │ %s —(%s)→ %s", e.from, e.label, e.to))
				} else {
					append(out_lines, fmt.tprintf("  │ %s → %s", e.from, e.to))
				}
			}
		case .Compare:
			for d in doc.diffs[sec.start : sec.start + sec.count] {
				append(out_lines, fmt.tprintf("  │ %s: %s → %s", d.label, d.before, d.after))
			}
		case .Callout:
			txt := len(sec.title) > 0 ? fmt.tprintf("%s: %s", sec.title, sec.text) : sec.text
			if len(txt) > max(12, max_cols - 6) do txt = txt[:max(12, max_cols - 6)]
			append(out_lines, fmt.tprintf("  │ %s", txt))
		}
	}
	append(out_lines, "  \x1b[2m└────────────────────────\x1b[0m")
}
