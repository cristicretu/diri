package diri

// Terminal text size, a saved preference (Store_Prefs.term_font_pt). Terminal panes measure their
// cells from it (term_compute_viewport_metrics). The family is the system monospace font, the one
// face Odin's glyph atlas draws terminal text with.

TERM_FONT_DEFAULT_PT :: f32(14)

g_term_font_pt: f32 = TERM_FONT_DEFAULT_PT

// 0 stays 0 ("the default"); anything else lands in a readable range.
term_font_clamp :: proc(pt: f32) -> f32 {
	if pt <= 0 || pt != pt do return 0
	return clamp(pt, 9, 32)
}

term_font_set :: proc(pt: f32) {
	c := term_font_clamp(pt)
	g_term_font_pt = c > 0 ? c : TERM_FONT_DEFAULT_PT
}
