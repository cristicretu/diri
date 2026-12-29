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

// Code / Diff monospace font family (Font_Style.Mono), independent of the terminal font.
g_code_font_family_buf: [256]u8
g_code_font_family_len: int
g_code_font_gen:        u32 = 1

// Skin UI font family generation (bumped whenever an OS skin changes the UI font family).
g_ui_font_gen:          u32 = 1

ui_font_gen_bump :: proc() {
	g_ui_font_gen += 1
}

// Changes when the font behind a style does. Part of every key for text measured in that style.
font_style_gen :: proc(style: Font_Style) -> u32 {
	switch style {
	case .Mono:     return g_code_font_gen
	case .Terminal: return g_term_font_gen
	case .Math_Roman, .Math_Italic: return 0
	case .Regular, .Medium, .Semibold, .Italic, .Bold_Italic, .Bold, .Tabular, .Title:
		return g_ui_font_gen
	}
	return 0
}

// Changes when any of them does: for what is kept of a layout that mixes styles, or is taller than one line.
text_fonts_gen :: proc() -> u32 {
	return g_ui_font_gen + g_code_font_gen + g_term_font_gen // each only ever goes up
}

code_font_family :: proc() -> string {
	return string(g_code_font_family_buf[:g_code_font_family_len])
}

code_font_set_family :: proc(family: string) {
	norm := term_font_normalize_family(family)
	cur := code_font_family()
	if norm == cur do return
	g_code_font_family_len = copy(g_code_font_family_buf[:len(g_code_font_family_buf) - 1], norm)
	g_code_font_family_buf[g_code_font_family_len] = 0
	g_code_font_gen += 1
	diri_os_set_code_font(cstring(&g_code_font_family_buf[0]))
}

// Chat transcript text size, independent of whole-app zoom and Density.
Chat_Text_Size :: enum u8 {
	Default     = 0,
	Small       = 1,
	Large       = 2,
	Extra_Large = 3,
}

g_chat_text_size: Chat_Text_Size = .Default

CHAT_TEXT_SIZE_ORDER := [4]Chat_Text_Size{.Small, .Default, .Large, .Extra_Large}

chat_text_size_set :: proc(sz: Chat_Text_Size) {
	g_chat_text_size = sz
}

chat_text_size_delta :: proc(sz: Chat_Text_Size) -> f32 {
	switch sz {
	case .Small:       return -1.5
	case .Default:     return 0.0
	case .Large:       return 1.5
	case .Extra_Large: return 3.0
	}
	return 0.0
}

chat_text_size_id :: proc(sz: Chat_Text_Size) -> string {
	switch sz {
	case .Small:       return "small"
	case .Default:     return "default"
	case .Large:       return "large"
	case .Extra_Large: return "xlarge"
	}
	return "default"
}

chat_text_size_from_id :: proc(raw: string) -> Chat_Text_Size {
	s := strings.trim_space(raw)
	if strings.equal_fold(s, "small") do return .Small
	if strings.equal_fold(s, "large") do return .Large
	if strings.equal_fold(s, "xlarge") || strings.equal_fold(s, "extra_large") do return .Extra_Large
	return .Default
}

chat_text_size_label :: proc(sz: Chat_Text_Size, loc: Locale) -> string {
	switch loc {
	case .ES:
		switch sz {
		case .Small:       return "Pequeño"
		case .Default:     return "Predeterminado"
		case .Large:       return "Grande"
		case .Extra_Large: return "Muy grande"
		}
	case .ZH:
		switch sz {
		case .Small:       return "小"
		case .Default:     return "默认"
		case .Large:       return "大"
		case .Extra_Large: return "特大"
		}
	case .EN:
		switch sz {
		case .Small:       return "Small"
		case .Default:     return "Default"
		case .Large:       return "Large"
		case .Extra_Large: return "Extra large"
		}
	case .JA:
		switch sz {
		case .Small:       return "小"
		case .Default:     return "デフォルト"
		case .Large:       return "大"
		case .Extra_Large: return "特大"
		}
	case .KO:
		switch sz {
		case .Small:       return "작게"
		case .Default:     return "기본값"
		case .Large:       return "크게"
		case .Extra_Large: return "아주 크게"
		}
	}
	return "Default"
}

chat_text_size_row_title :: proc(loc: Locale) -> string {
	switch loc {
	case .ES: return "Tamaño de texto del chat"
	case .ZH: return "聊天字号"
	case .EN: return "Chat text size"
	case .JA: return "チャットの文字サイズ"
	case .KO: return "채팅 글자 크기"
	}
	return "Chat text size"
}
