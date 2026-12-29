package diri

import "core:hash/xxhash"

// ── What a sidebar row's marks are drawn with under a skin ───────────────────
// A logo or a status colour is chosen for a plain light or dark list. A skin puts it on whatever it likes:
// a green panel, a navy selection, a grey bevel. So each mark is measured against what is under it (WCAG
// contrast, 3 to 1 for graphics) and keeps its colour when that passes. When it does not:
//   on a neutral ground   the same hue, lighter or darker until it passes
//   on a coloured ground  the ink of the row's words, since a second colour there only muddies it. The
//                         marks still differ by shape (row_marks.odin, row_pr.odin).
// Nothing here knows a skin by name, so a plugin's skin gets the same. The default skin is not measured.
//
// Cost: a colour is worked out once per ground and kept; a frame looks it up.

ROW_INK_MIN :: f32(3.0) // WCAG 1.4.11
ROW_INK_MIN_COLOURED :: f32(4.5) // a colour on another colour needs more before it is worth keeping
ROW_INK_FIT :: f32(3.3) // what a colour that has to move moves to: thin strokes lose a little to their soft edges
ROW_INK_COLOURED :: f32(0.06) // OKLCH chroma from which a ground is a colour of its own

Row_Band :: enum u8 { // the light a state puts on the whole row
	None,
	Waiting,
	Failed,
	Done,
	Picked, // not a state: the row is in a selection of several (sidebar_select.odin)
}

Row_Ink :: struct {
	on:     bool, // false: colours stay as they are asked for
	one:    bool, // on a coloured ground
	white:  bool, // a dark highlight, where every logo is white
	ink:    Color, // the row's words
	ground: [6]Color,
	n:      int,
	key:    u64,
}

@(private = "file")
Row_Ink_Sig :: struct {
	skin:                               u32,
	slot:                               u32,
	rev:                                u64,
	card, sel, band:                    u64,
	s0, s3, text, active, hover, pick:  Color,
	panel, hi, lo, sel_t, sel_b, sel_f: Color,
}

@(private = "file")
g_row_ink: struct {
	inks: [32]struct {key: u64, v: Row_Ink},
	fits: [256]struct {key: u64, c: Color},
}

@(private = "file")
ground_add :: proc(k: ^Row_Ink, c: Color) {
	if k.n < len(k.ground) {
		k.ground[k.n] = c
		k.n += 1
	}
}

// An agent's logo on a row: white on a dark highlight, else its own colour where that reads.
row_ink_logo :: proc(k: ^Row_Ink, id: Logo_Kind, th: ^Theme, a: f32) -> Color {
	if k != nil && k.white do return Color{1, 1, 1, 0.94}
	return row_ink(k, dim(agent_logo_tint(id, th), a))
}

// The lightest and the darkest of what a sidebar's list is drawn on.
@(private = "file")
row_list_ground :: proc(th: ^Theme) -> (a, b: Color) {
	sp := theme_skin(th)
	base := surface_color(th, 0)
	#partial switch sp.chrome_material {
	case .Luna: return LUNA_BOX, LUNA_BOX
	case .Blades: // the panel is lit in the middle and dull at its ends
		p := sp.panel_bg
		l := 0.299 * p[0] + 0.587 * p[1] + 0.114 * p[2]
		return Color{min(1, p[0] * 1.1), min(1, p[1] * 1.1), min(1, p[2] * 1.1), 1}, mix_rgb(p, Color{l, l, l, 1}, 0.36, 1)
	case .Aqua_Pinstripe:
		return Color{sp.pinstripe_hi[0], sp.pinstripe_hi[1], sp.pinstripe_hi[2], 1}, Color{sp.pinstripe_lo[0], sp.pinstripe_lo[1], sp.pinstripe_lo[2], 1}
	case .Aero_Glass:
		when ODIN_OS != .Darwin do return Color{sp.pinstripe_hi[0], sp.pinstripe_hi[1], sp.pinstripe_hi[2], 1}, Color{sp.pinstripe_lo[0], sp.pinstripe_lo[1], sp.pinstripe_lo[2], 1}
	}
	if base[3] < 0.99 { // glass: the system's sidebar material, light or dark, whatever the window is over
		if th.dark do return color_over(base, Color{0.24, 0.24, 0.25, 1}), color_over(base, Color{0.12, 0.12, 0.13, 1})
		return color_over(base, Color{0.95, 0.95, 0.96, 1}), color_over(base, Color{0.82, 0.83, 0.85, 1})
	}
	return base, base
}

@(private = "file")
row_coloured :: proc(c: Color) -> bool {
	_, chroma, _ := color_hue_chroma(c)
	return chroma > ROW_INK_COLOURED
}

// A colour for the band of a state: its hue, light under dark words and dark under light ones.
row_band_color :: proc(band: Row_Band, th: ^Theme) -> Color {
	c: Color
	switch band {
	case .None:    return {}
	case .Picked:  return sbsel_tint(th, false)
	case .Waiting: c = th.status_waiting
	case .Failed:  c = sbg_failed_color(th)
	case .Done:    c = state_edge_done_color(th)
	}
	h, ch, _ := color_hue_chroma(c)
	if band == .Waiting { // some skins wait in brick red: beside an error's band that says nothing
		if bad, _, _ := color_hue_chroma(sbg_failed_color(th)); abs(h - bad) < 45 do h = 78
	}
	news := band != .Done // what is finished can wait: its band is the quietest
	if rel_luminance(th.text) > 0.4 do return oklch_color(0.42, clamp(ch, 0.06, 0.13), h, news ? 0.86 : 0.50)
	return oklch_color(0.91, clamp(ch, 0.05, news ? 0.08 : 0.05), h, news ? 0.90 : 0.62)
}

// What a row's marks need. `card`: the row is lifted, on a card of its own.
row_ink_for :: proc(th: ^Theme, sel: bool, band := Row_Band.None, card := false) -> Row_Ink {
	if !skin_measures_marks(th) do return {}
	sp := theme_skin(th)
	sig := Row_Ink_Sig {
		skin = u32(th.skin), slot = u32(th.skin_plugin_slot), rev = u64(g_skin_plugins.rev),
		card = u64(card), sel = u64(sel), band = u64(band),
		s0 = th.surfaces[0], s3 = th.surfaces[3], text = th.text, active = th.active_fill, hover = th.hover_fill, pick = sbsel_tint(th, sel),
		panel = sp.panel_bg, hi = sp.pinstripe_hi, lo = sp.pinstripe_lo, sel_t = sp.selection_top, sel_b = sp.selection_bot, sel_f = sp.selection_fg,
	}
	key := max(1, xxhash.XXH3_64((cast([^]u8)&sig)[:size_of(sig)]))
	slot := &g_row_ink.inks[u64(card) * 16 + u64(sel) * 8 + u64(band)]
	if slot.key == key do return slot.v

	k := Row_Ink{on = true, ink = skin_selection_fg(th, sel, th.text), key = key}
	a, b := row_list_ground(th)
	k.one = row_coloured(a) || row_coloured(b)
	switch {
	case card:
		c := color_over(surface_color(th, 3), a)
		ground_add(&k, c)
		k.one = row_coloured(c)
		k.ink = th.text
	case sel && sp.selection_style == .Pill:
		fill := band == .Picked ? sbsel_tint(th, true) : th.active_fill
		ground_add(&k, color_over(fill, a))
		ground_add(&k, color_over(fill, b))
	case sel:
		ground_add(&k, Color{sp.selection_top[0], sp.selection_top[1], sp.selection_top[2], 1})
		ground_add(&k, Color{sp.selection_bot[0], sp.selection_bot[1], sp.selection_bot[2], 1})
		if sp.selection_style == .Blades_Light { // its light runs out where the state marks stand
			ground_add(&k, a)
			ground_add(&k, b)
		}
		k.one ||= row_coloured(k.ground[0]) || row_coloured(k.ground[1])
	case band != .None:
		fill := row_band_color(band, th)
		ground_add(&k, color_over(fill, a))
		ground_add(&k, color_over(fill, b))
		if band == .Waiting { // it breathes
			ground_add(&k, color_over(dim(fill, 0.5), a))
			ground_add(&k, color_over(dim(fill, 0.5), b))
		}
	case:
		ground_add(&k, a)
		ground_add(&k, b)
		hov := sp.selection_style == .Pill || sp.selection_style == .Blades_Light ? th.hover_fill : sp.hover_bot
		if sp.selection_style != .Blades_Light || rel_luminance(th.text) > 0.4 {
			ground_add(&k, color_over(hov, a))
			ground_add(&k, color_over(hov, b))
		}
	}
	slot.key, slot.v = key, k
	return k
}

@(private = "file")
row_ink_least :: proc(k: ^Row_Ink, c: Color) -> f32 {
	least := f32(21)
	for g in k.ground[:k.n] do least = min(least, contrast_ratio(color_over(c, g), g))
	return least
}

// `c` as it has to be to read on `k`: itself where it does. See the top of this file.
row_ink :: proc(k: ^Row_Ink, c: Color) -> Color {
	if k == nil || !k.on || k.n == 0 do return c
	c := c
	key := max(1, xxhash.XXH3_64_with_seed((cast([^]u8)&c)[:size_of(Color)], k.key))
	slot := &g_row_ink.fits[key % len(g_row_ink.fits)]
	if slot.key == key do return slot.c
	out := c
	least := k.one ? ROW_INK_MIN_COLOURED : ROW_INK_MIN
	if row_ink_least(k, c) < least {
		full := Color{c[0], c[1], c[2], 1}
		if row_ink_least(k, full) >= least {
			for out[3] < 1 && row_ink_least(k, out) < least do out[3] = min(1, out[3] + 0.05) // it was only too faint
		} else {
			out = Color{k.ink[0], k.ink[1], k.ink[2], 1}
			if !k.one {
				h, ch, l := color_hue_chroma(c)
				up := rel_luminance(k.ink) > rel_luminance(k.ground[0])
				if fit, _ := contrast_fit(l, ch, h, k.ground[:k.n], ROW_INK_FIT, up); row_ink_least(k, fit) >= ROW_INK_MIN do out = fit
			}
		}
	}
	slot.key, slot.c = key, out
	return out
}

// What is drawn inside a mark filled with `c`: `want`, or the clearer of black and white.
row_ink_inside :: proc(k: ^Row_Ink, c, want: Color) -> Color {
	if k == nil || !k.on do return want
	in_mark := Row_Ink{on = true, n = 1, key = k.key ~ 0x9E3779B97F4A7C15}
	in_mark.ground[0] = Color{c[0], c[1], c[2], 1}
	in_mark.ink = rel_luminance(c) > 0.18 ? Color{0, 0, 0, 1} : Color{1, 1, 1, 1}
	in_mark.key = xxhash.XXH3_64_with_seed((cast([^]u8)&in_mark.ground[0])[:size_of(Color)], in_mark.key)
	return row_ink(&in_mark, Color{want[0], want[1], want[2], 1})
}
