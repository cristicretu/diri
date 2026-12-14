package diri

import "core:strings"

// Terminal text size and font family, saved in Store_Prefs (term_font_pt, term_font_family).
// Terminal panes measure their cells and draw glyphs with Font_Style.Terminal so custom terminal
// fonts (including Nerd Fonts and Powerline fonts) work independently of UI monospace text.

TERM_FONT_DEFAULT_PT :: f32(14)
TERM_FONT_MIN_PT     :: f32(9)
TERM_FONT_MAX_PT     :: f32(32)

g_term_font_pt:         f32 = TERM_FONT_DEFAULT_PT
g_term_font_family_buf: [256]u8
g_term_font_family_len: int
g_term_font_gen:        u32 = 1

// 0 stays 0 ("the default"); anything else lands in a readable range.
term_font_clamp :: proc(pt: f32) -> f32 {
	if pt <= 0 || pt != pt do return 0
	return clamp(pt, TERM_FONT_MIN_PT, TERM_FONT_MAX_PT)
}

term_font_set :: proc(pt: f32) {
	c := term_font_clamp(pt)
	next := c > 0 ? c : TERM_FONT_DEFAULT_PT
	if next != g_term_font_pt {
		g_term_font_pt = next
		g_term_font_gen += 1
	}
}

// Trims whitespace and drops control characters; returns a slice into `raw` (or "" for System).
term_font_normalize_family :: proc(raw: string) -> string {
	s := strings.trim_space(raw)
	if len(s) == 0 do return ""
	for i in 0 ..< len(s) {
		if s[i] < 0x20 || s[i] == 0x7F do return ""
	}
	if len(s) > len(g_term_font_family_buf) - 1 {
		s = s[:len(g_term_font_family_buf) - 1]
	}
	if strings.equal_fold(s, "system") do return ""
	return s
}

term_font_family :: proc() -> string {
	return string(g_term_font_family_buf[:g_term_font_family_len])
}

term_font_set_family :: proc(family: string) {
	norm := term_font_normalize_family(family)
	cur := term_font_family()
	if norm == cur do return
	g_term_font_family_len = copy(g_term_font_family_buf[:len(g_term_font_family_buf) - 1], norm)
	g_term_font_family_buf[g_term_font_family_len] = 0
	g_term_font_gen += 1
	diri_os_set_terminal_font(cstring(&g_term_font_family_buf[0]))
}
