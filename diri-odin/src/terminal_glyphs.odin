package diri

import "base:intrinsics"

import "core:math"

// ── Terminal Unicode Width, Theme Contrast, and Pixel-Snapped Geometric Glyphs ──
//
// Renders ALL Unicode Block Elements (U+2580..U+259F) and Box Drawing
// (U+2500..U+257F) directly as integer-snapped Metal quads so Claude's mascot,
// TUI borders, tables, progress bars, and dividers are 100% seamless with zero
// subpixel gaps on both 1x and 2x Retina displays.

// ── Unicode Display Width (matches Rust unicode-width / alacritty_terminal) ──

term_is_zero_width :: proc(r: rune) -> bool {
	if r == 0 || (r >= 0x0001 && r <= 0x001F) || (r >= 0x007F && r <= 0x009F) do return true
	if r == 0x00AD do return false // soft hyphen occupies 1 column in terminals
	// Combining Diacritical Marks & common zero-width format/variation selectors
	switch r {
	case 0x0300 ..= 0x036F: return true // Combining Diacritical Marks
	case 0x0483 ..= 0x0489: return true // Cyrillic combining
	case 0x0591 ..= 0x05BD, 0x05BF, 0x05C1 ..= 0x05C2, 0x05C4 ..= 0x05C5, 0x05C7: return true
	case 0x0610 ..= 0x061A, 0x064B ..= 0x065F, 0x0670, 0x06D6 ..= 0x06DC, 0x06DF ..= 0x06E4, 0x06E7 ..= 0x06E8, 0x06EA ..= 0x06ED: return true
	case 0x0711, 0x0730 ..= 0x074A: return true
	case 0x1AB0 ..= 0x1AFF: return true // Combining Diacritical Marks Extended
	case 0x1DC0 ..= 0x1DFF: return true // Combining Diacritical Marks Supplement
	case 0x200B ..= 0x200F: return true // ZWSP, ZWNJ, ZWJ, LRM, RLM
	case 0x202A ..= 0x202E: return true // Bidi embedding/override
	case 0x2060 ..= 0x206F: return true // Word joiner, invisible ops
	case 0x20D0 ..= 0x20FF: return true // Combining Diacritical Marks for Symbols
	case 0xFE00 ..= 0xFE0F: return true // Variation Selectors VS1..VS16 (e.g. U+FE0E/U+FE0F!)
	case 0xFE20 ..= 0xFE2F: return true // Combining Half Marks
	case 0xFEFF: return true            // BOM / ZWNBSP
	case 0xE0100 ..= 0xE01EF: return true // Variation Selectors Supplement
	}
	return false
}

term_is_wide_rune :: proc(r: rune) -> bool {
	if r < 0x1100 do return false
	switch r {
	// Hangul Jamo
	case 0x1100 ..= 0x115F: return true
	// Watch / Hourglass & emoji-presentation technical symbols
	case 0x231A ..= 0x231B: return true // ⌚⌛
	case 0x2329 ..= 0x232A: return true // 〈〉
	case 0x23E9 ..= 0x23EC: return true // ⏩⏪⏫⏬
	case 0x23F0, 0x23F3: return true    // ⏰⏳
	// Specific Emoji_Presentation=Yes codepoints in U+2500..U+2BFF
	// (Note: ✳ U+2733, ❯ U+276F, ✓ U+2713, ⚠ U+26A0, ● U+25CF, ⠋ U+280B stay width 1!)
	case 0x25FD ..= 0x25FE: return true // ◽◾
	case 0x2614 ..= 0x2615: return true // ☔☕
	case 0x2648 ..= 0x2653: return true // Zodiac
	case 0x267F, 0x2693, 0x26A1: return true
	case 0x26AA ..= 0x26AB, 0x26BD ..= 0x26BE, 0x26C4 ..= 0x26C5, 0x26CE, 0x26D4, 0x26EA: return true
	case 0x26F2 ..= 0x26F3, 0x26F5, 0x26FA, 0x26FD: return true
	case 0x2705, 0x270A ..= 0x270B, 0x2728, 0x274C, 0x274E, 0x2753 ..= 0x2755, 0x2757: return true
	case 0x2795 ..= 0x2797, 0x27B0, 0x27BF: return true
	case 0x2B1B ..= 0x2B1C, 0x2B50, 0x2B55: return true
	// CJK Radicals, Kangxi, Symbols, Hiragana, Katakana, Bopomofo, Hangul Compat, CJK Unified
	case 0x2E80 ..= 0x303E: return true
	case 0x3041 ..= 0x33FF: return true
	case 0x3400 ..= 0x4DBF: return true // CJK Extension A
	case 0x4E00 ..= 0xA4CF: return true // CJK Unified Ideographs & Yi
	case 0xA960 ..= 0xA97F: return true // Hangul Jamo Extended-A
	case 0xAC00 ..= 0xD7A3: return true // Hangul Syllables
	case 0xF900 ..= 0xFAFF: return true // CJK Compatibility Ideographs
	case 0xFE10 ..= 0xFE19: return true // Vertical forms
	case 0xFE30 ..= 0xFE6F: return true // CJK Compatibility Forms
	case 0xFF01 ..= 0xFF60: return true // Fullwidth ASCII variants
	case 0xFFE0 ..= 0xFFE6: return true // Fullwidth symbols
	// Supplementary Ideographic & Emoji planes
	case 0x1F004, 0x1F0CF: return true
	case 0x1F18E, 0x1F191 ..= 0x1F19A: return true
	case 0x1F200 ..= 0x1F2FF: return true
	case 0x1F300 ..= 0x1F64F: return true
	case 0x1F680 ..= 0x1F6FF: return true
	case 0x1F900 ..= 0x1FAFF: return true
	case 0x20000 ..= 0x2FFFD: return true
	case 0x30000 ..= 0x3FFFD: return true
	}
	return false
}

term_rune_width :: proc(r: rune) -> int {
	if r >= 0x20 && r < 0x7F do return 1
	if r >= 0 && r < TERM_WIDTH_TABLE_END {
		if !intrinsics.atomic_load_explicit(&g_rune_width_ready, .Acquire) do term_rune_width_build()
		return int((g_rune_width_bmp[r >> 2] >> (u32(r & 3) * 2)) & 3)
	}
	return term_rune_width_slow(r)
}

TERM_WIDTH_TABLE_END :: 0x20000

// term_rune_width for a caller that called term_rune_width_prepare: no flag check per rune.
term_rune_width_prepared :: #force_inline proc(r: rune) -> int {
	if r >= 0 && r < TERM_WIDTH_TABLE_END do return int((g_rune_width_bmp[r >> 2] >> (u32(r & 3) * 2)) & 3)
	return term_rune_width_slow(r)
}

term_rune_width_prepare :: proc() {
	if !intrinsics.atomic_load_explicit(&g_rune_width_ready, .Acquire) do term_rune_width_build()
}

term_rune_width_slow :: proc(r: rune) -> int {
	if term_is_zero_width(r) do return 0
	if term_is_wide_rune(r) do return 2
	return 1
}

// Widths of U+0000..U+1FFFF (the BMP and the emoji plane), 2 bits each (32 KB), built on the first non-ASCII rune
// from the range tables above: those walk lists per call and were the top cost of the unicode
// parse bench. Two threads building at once write the same bytes; readers wait for the flag.
@(private = "file")
g_rune_width_bmp: [TERM_WIDTH_TABLE_END / 4]u8
@(private = "file")
g_rune_width_ready: bool

@(private = "file")
term_rune_width_build :: proc() {
	for cp in 0 ..< TERM_WIDTH_TABLE_END {
		w := u8(term_rune_width_slow(rune(cp)))
		g_rune_width_bmp[cp >> 2] |= w << (u32(cp & 3) * 2)
	}
	intrinsics.atomic_store_explicit(&g_rune_width_ready, true, .Release)
}

// ── Diri 1.0 ANSI Palette & WCAG 4.5:1 Light-Mode Contrast Readability ───────

term_color_luminance :: proc(c: Color) -> f32 {
	lin :: proc(ch: f32) -> f32 {
		if ch <= 0.04045 do return ch / 12.92
		return math.pow((ch + 0.055) / 1.055, 2.4)
	}
	return 0.2126 * lin(c[0]) + 0.7152 * lin(c[1]) + 0.0722 * lin(c[2])
}

term_contrast_ratio :: proc(a, b: Color) -> f32 {
	la := term_color_luminance(a)
	lb := term_color_luminance(b)
	hi := max(la, lb)
	lo := min(la, lb)
	return (hi + 0.05) / (lo + 0.05)
}

term_mix_color :: proc(a, b: Color, t: f32) -> Color {
	return Color{
		a[0] + (b[0] - a[0]) * t,
		a[1] + (b[1] - a[1]) * t,
		a[2] + (b[2] - a[2]) * t,
		a[3] + (b[3] - a[3]) * t,
	}
}

// Ported verbatim from Diri 1.0 `diri-term/src/theme.rs`:
// Pulls explicit dark-oriented truecolor foregrounds toward theme foreground
// only as far as needed to remain >= 4.5:1 readable on a light default background.
term_readable_light_fg :: proc(fg, bg, fallback: Color) -> Color {
	MIN_CONTRAST :: f32(4.5)
	if term_contrast_ratio(fg, bg) >= MIN_CONTRAST do return fg
	fb := fallback
	if term_contrast_ratio(fb, bg) < MIN_CONTRAST {
		black := Color{0, 0, 0, 1}
		white := Color{1, 1, 1, 1}
		fb = (term_contrast_ratio(black, bg) >= term_contrast_ratio(white, bg)) ? black : white
	}
	lo: f32 = 0.0
	hi: f32 = 1.0
	for _ in 0 ..< 12 {
		mid := (lo + hi) * 0.5
		if term_contrast_ratio(term_mix_color(fg, fb, mid), bg) >= MIN_CONTRAST {
			hi = mid
		} else {
			lo = mid
		}
	}
	return term_mix_color(fg, fb, hi)
}

// ── Geometric Block Elements (U+2580..U+259F) & Box Drawing (U+2500..U+257F) ─

term_is_geometric_glyph :: proc(r: rune) -> bool {
	return (r >= 0x2500 && r <= 0x259F)
}

// Cell integer bounds helper: guarantees cell col's x1 == cell (col+1)'s x0 bit-for-bit!
Term_Cell_Bounds :: struct {
	x0, y0, x1, y1: f32,
}

term_cell_bounds :: proc(ox, oy, cell_w, cell_h: f32, col, row: int, span: int = 1) -> Term_Cell_Bounds {
	x0 := math.round(ox + f32(col) * cell_w)
	x1 := math.round(ox + f32(col + span) * cell_w)
	y0 := math.round(oy + f32(row) * cell_h)
	y1 := math.round(oy + f32(row + 1) * cell_h)
	return Term_Cell_Bounds{x0, y0, x1, y1}
}

term_draw_snapped_rect :: proc(dl: ^Draw_List, x0, y0, x1, y1: f32, col: Color) {
	rx0 := math.round(x0)
	ry0 := math.round(y0)
	rx1 := math.round(x1)
	ry1 := math.round(y1)
	if rx1 <= rx0 || ry1 <= ry0 do return
	draw_rect(dl, Rect{rx0, ry0, rx1 - rx0, ry1 - ry0}, col)
}

// Renders ALL 32 Unicode Block Elements (U+2580..U+259F) with exact cell bounds.
term_draw_block_element :: proc(dl: ^Draw_List, ch: rune, b: Term_Cell_Bounds, fg: Color) -> bool {
	if ch < 0x2580 || ch > 0x259F do return false
	w := b.x1 - b.x0
	h := b.y1 - b.y0
	if w <= 0 || h <= 0 do return true

	xm := math.round((b.x0 + b.x1) * 0.5)
	ym := math.round((b.y0 + b.y1) * 0.5)

	switch ch {
	case 0x2580: // ▀ UPPER HALF BLOCK
		term_draw_snapped_rect(dl, b.x0, b.y0, b.x1, ym, fg)
	case 0x2581 ..= 0x2588: // ▁▂▃▄▅▆▇█ LOWER 1/8 .. 8/8 BLOCK
		eighths := f32(ch - 0x2580)
		if eighths >= 8.0 {
			term_draw_snapped_rect(dl, b.x0, b.y0, b.x1, b.y1, fg)
		} else {
			top := math.round(b.y1 - h * (eighths / 8.0))
			if top >= b.y1 do top = b.y1 - 1.0
			term_draw_snapped_rect(dl, b.x0, top, b.x1, b.y1, fg)
		}
	case 0x2589 ..= 0x258F: // ▉▊▋▌▍▎▏ LEFT 7/8 .. 1/8 BLOCK
		eighths := f32(0x2590 - ch)
		right := math.round(b.x0 + w * (eighths / 8.0))
		if right <= b.x0 do right = b.x0 + 1.0
		term_draw_snapped_rect(dl, b.x0, b.y0, right, b.y1, fg)
	case 0x2590: // ▐ RIGHT HALF BLOCK
		term_draw_snapped_rect(dl, xm, b.y0, b.x1, b.y1, fg)
	case 0x2591: // ░ LIGHT SHADE (25% density, zero seams)
		c := fg; c[3] *= 0.25
		term_draw_snapped_rect(dl, b.x0, b.y0, b.x1, b.y1, c)
	case 0x2592: // ▒ MEDIUM SHADE (50% density, zero seams)
		c := fg; c[3] *= 0.50
		term_draw_snapped_rect(dl, b.x0, b.y0, b.x1, b.y1, c)
	case 0x2593: // ▓ DARK SHADE (75% density, zero seams)
		c := fg; c[3] *= 0.75
		term_draw_snapped_rect(dl, b.x0, b.y0, b.x1, b.y1, c)
	case 0x2594: // ▔ UPPER ONE EIGHTH BLOCK
		bot := max(b.y0 + 1.0, math.round(b.y0 + h / 8.0))
		term_draw_snapped_rect(dl, b.x0, b.y0, b.x1, bot, fg)
	case 0x2595: // ▕ RIGHT ONE EIGHTH BLOCK
		left := min(b.x1 - 1.0, math.round(b.x1 - w / 8.0))
		term_draw_snapped_rect(dl, left, b.y0, b.x1, b.y1, fg)

	// Quadrant blocks (bitmask: 1=UL, 2=UR, 4=LL, 8=LR)
	case 0x2596 ..= 0x259F:
		mask: u8 = 0
		switch ch {
		case 0x2596: mask = 4             // ▖ LL
		case 0x2597: mask = 8             // ▗ LR
		case 0x2598: mask = 1             // ▘ UL
		case 0x2599: mask = 1 | 4 | 8     // ▙ UL+LL+LR
		case 0x259A: mask = 1 | 8         // ▚ UL+LR
		case 0x259B: mask = 1 | 2 | 4     // ▛ UL+UR+LL (Claude mascot!)
		case 0x259C: mask = 1 | 2 | 8     // ▜ UL+UR+LR (Claude mascot!)
		case 0x259D: mask = 2             // ▝ UR
		case 0x259E: mask = 2 | 4         // ▞ UR+LL
		case 0x259F: mask = 2 | 4 | 8     // ▟ UR+LL+LR
		}
		// Coalesce full upper/lower/left/right halves to avoid any internal quad seam!
		if (mask & 3) == 3 {
			term_draw_snapped_rect(dl, b.x0, b.y0, b.x1, ym, fg)
			mask &= ~u8(3)
		}
		if (mask & 12) == 12 {
			term_draw_snapped_rect(dl, b.x0, ym, b.x1, b.y1, fg)
			mask &= ~u8(12)
		}
		if (mask & 5) == 5 {
			term_draw_snapped_rect(dl, b.x0, b.y0, xm, b.y1, fg)
			mask &= ~u8(5)
		}
		if (mask & 10) == 10 {
			term_draw_snapped_rect(dl, xm, b.y0, b.x1, b.y1, fg)
			mask &= ~u8(10)
		}
		if (mask & 1) != 0 do term_draw_snapped_rect(dl, b.x0, b.y0, xm, ym, fg)
		if (mask & 2) != 0 do term_draw_snapped_rect(dl, xm, b.y0, b.x1, ym, fg)
		if (mask & 4) != 0 do term_draw_snapped_rect(dl, b.x0, ym, xm, b.y1, fg)
		if (mask & 8) != 0 do term_draw_snapped_rect(dl, xm, ym, b.x1, b.y1, fg)
	}
	return true
}

// Arm weights for Box Drawing characters (U+2500..U+257F)
Box_Arm :: enum u8 {
	None   = 0,
	Light  = 1,
	Heavy  = 2,
	Double = 3,
}

Box_Spec :: struct {
	l, r, u, d: Box_Arm,
}

@(rodata)
BOX_TABLE_00_4B := [0x4C]Box_Spec{
	// 2500..2503: ─ ━ │ ┃
	0x00 = {.Light, .Light, .None, .None},
	0x01 = {.Heavy, .Heavy, .None, .None},
	0x02 = {.None, .None, .Light, .Light},
	0x03 = {.None, .None, .Heavy, .Heavy},
	// 2504..250B: dashed (handled separately before table)
	// 250C..250F: ┌ ┍ ┎ ┏
	0x0C = {.None, .Light, .None, .Light},
	0x0D = {.None, .Heavy, .None, .Light},
	0x0E = {.None, .Light, .None, .Heavy},
	0x0F = {.None, .Heavy, .None, .Heavy},
	// 2510..2513: ┐ ┑ ┒ ┓
	0x10 = {.Light, .None, .None, .Light},
	0x11 = {.Heavy, .None, .None, .Light},
	0x12 = {.Light, .None, .None, .Heavy},
	0x13 = {.Heavy, .None, .None, .Heavy},
	// 2514..2517: └ ┕ ┖ ┗
	0x14 = {.None, .Light, .Light, .None},
	0x15 = {.None, .Heavy, .Light, .None},
	0x16 = {.None, .Light, .Heavy, .None},
	0x17 = {.None, .Heavy, .Heavy, .None},
	// 2518..251B: ┘ ┙ ┚ ┛
	0x18 = {.Light, .None, .Light, .None},
	0x19 = {.Heavy, .None, .Light, .None},
	0x1A = {.Light, .None, .Heavy, .None},
	0x1B = {.Heavy, .None, .Heavy, .None},
	// 251C..2523: ├ ┝ ┞ ┟ ┠ ┡ ┢ ┣
	0x1C = {.None, .Light, .Light, .Light},
	0x1D = {.None, .Heavy, .Light, .Light},
	0x1E = {.None, .Light, .Heavy, .Light},
	0x1F = {.None, .Light, .Light, .Heavy},
	0x20 = {.None, .Light, .Heavy, .Heavy},
	0x21 = {.None, .Heavy, .Heavy, .Light},
	0x22 = {.None, .Heavy, .Light, .Heavy},
	0x23 = {.None, .Heavy, .Heavy, .Heavy},
	// 2524..252B: ┤ ┥ ┦ ┧ ┨ ┩ ┪ ┫
	0x24 = {.Light, .None, .Light, .Light},
	0x25 = {.Heavy, .None, .Light, .Light},
	0x26 = {.Light, .None, .Heavy, .Light},
	0x27 = {.Light, .None, .Light, .Heavy},
	0x28 = {.Light, .None, .Heavy, .Heavy},
	0x29 = {.Heavy, .None, .Heavy, .Light},
	0x2A = {.Heavy, .None, .Light, .Heavy},
	0x2B = {.Heavy, .None, .Heavy, .Heavy},
	// 252C..2533: ┬ ┭ ┮ ┯ ┰ ┱ ┲ ┳
	0x2C = {.Light, .Light, .None, .Light},
	0x2D = {.Heavy, .Light, .None, .Light},
	0x2E = {.Light, .Heavy, .None, .Light},
	0x2F = {.Heavy, .Heavy, .None, .Light},
	0x30 = {.Light, .Light, .None, .Heavy},
	0x31 = {.Heavy, .Light, .None, .Heavy},
	0x32 = {.Light, .Heavy, .None, .Heavy},
	0x33 = {.Heavy, .Heavy, .None, .Heavy},
	// 2534..253B: ┴ ┵ ┶ ┷ ┸ ┹ ┺ ┻
	0x34 = {.Light, .Light, .Light, .None},
	0x35 = {.Heavy, .Light, .Light, .None},
	0x36 = {.Light, .Heavy, .Light, .None},
	0x37 = {.Heavy, .Heavy, .Light, .None},
	0x38 = {.Light, .Light, .Heavy, .None},
	0x39 = {.Heavy, .Light, .Heavy, .None},
	0x3A = {.Light, .Heavy, .Heavy, .None},
	0x3B = {.Heavy, .Heavy, .Heavy, .None},
	// 253C..254B: ┼ ┽ ┾ ┿ ╀ ╁ ╂ ╃ ╄ ╅ ╆ ╇ ╈ ╉ ╊ ╋
	0x3C = {.Light, .Light, .Light, .Light},
	0x3D = {.Heavy, .Light, .Light, .Light},
	0x3E = {.Light, .Heavy, .Light, .Light},
	0x3F = {.Heavy, .Heavy, .Light, .Light},
	0x40 = {.Light, .Light, .Heavy, .Light},
	0x41 = {.Light, .Light, .Light, .Heavy},
	0x42 = {.Light, .Light, .Heavy, .Heavy},
	0x43 = {.Heavy, .Light, .Heavy, .Light},
	0x44 = {.Light, .Heavy, .Heavy, .Light},
	0x45 = {.Heavy, .Light, .Light, .Heavy},
	0x46 = {.Light, .Heavy, .Light, .Heavy},
	0x47 = {.Heavy, .Heavy, .Heavy, .Light},
	0x48 = {.Heavy, .Heavy, .Light, .Heavy},
	0x49 = {.Heavy, .Light, .Heavy, .Heavy},
	0x4A = {.Light, .Heavy, .Heavy, .Heavy},
	0x4B = {.Heavy, .Heavy, .Heavy, .Heavy},
}

@(rodata)
BOX_TABLE_50_6C := [0x1D]Box_Spec{
	// 2550..256C: ═ ║ ╒ ╓ ╔ ╕ ╖ ╗ ╘ ╙ ╚ ╛ ╜ ╝ ╞ ╟ ╠ ╡ ╢ ╣ ╤ ╥ ╦ ╧ ╨ ╩ ╪ ╫ ╬
	0x00 = {.Double, .Double, .None, .None},   // ═
	0x01 = {.None, .None, .Double, .Double},   // ║
	0x02 = {.None, .Double, .None, .Light},    // ╒
	0x03 = {.None, .Light, .None, .Double},    // ╓
	0x04 = {.None, .Double, .None, .Double},   // ╔
	0x05 = {.Double, .None, .None, .Light},    // ╕
	0x06 = {.Light, .None, .None, .Double},    // ╖
	0x07 = {.Double, .None, .None, .Double},   // ╗
	0x08 = {.None, .Double, .Light, .None},    // ╘
	0x09 = {.None, .Light, .Double, .None},    // ╙
	0x0A = {.None, .Double, .Double, .None},   // ╚
	0x0B = {.Double, .None, .Light, .None},    // ╛
	0x0C = {.Light, .None, .Double, .None},    // ╜
	0x0D = {.Double, .None, .Double, .None},   // ╝
	0x0E = {.None, .Double, .Light, .Light},   // ╞
	0x0F = {.None, .Light, .Double, .Double},  // ╟
	0x10 = {.None, .Double, .Double, .Double}, // ╠
	0x11 = {.Double, .None, .Light, .Light},   // ╡
	0x12 = {.Light, .None, .Double, .Double},  // ╢
	0x13 = {.Double, .None, .Double, .Double}, // ╣
	0x14 = {.Double, .Double, .None, .Light},  // ╤
	0x15 = {.Light, .Light, .None, .Double},   // ╥
	0x16 = {.Double, .Double, .None, .Double}, // ╦
	0x17 = {.Double, .Double, .Light, .None},  // ╧
	0x18 = {.Light, .Light, .Double, .None},   // ╨
	0x19 = {.Double, .Double, .Double, .None}, // ╩
	0x1A = {.Double, .Double, .Light, .Light}, // ╪
	0x1B = {.Light, .Light, .Double, .Double}, // ╫
	0x1C = {.Double, .Double, .Double, .Double}, // ╬
}

@(rodata)
BOX_TABLE_74_7F := [0x0C]Box_Spec{
	// 2574..257F: ╴ ╵ ╶ ╷ ╸ ╹ ╺ ╻ ╼ ╽ ╾ ╿
	0x00 = {.Light, .None, .None, .None},
	0x01 = {.None, .None, .Light, .None},
	0x02 = {.None, .Light, .None, .None},
	0x03 = {.None, .None, .None, .Light},
	0x04 = {.Heavy, .None, .None, .None},
	0x05 = {.None, .None, .Heavy, .None},
	0x06 = {.None, .Heavy, .None, .None},
	0x07 = {.None, .None, .None, .Heavy},
	0x08 = {.Light, .Heavy, .None, .None},
	0x09 = {.None, .None, .Light, .Heavy},
	0x0A = {.Heavy, .Light, .None, .None},
	0x0B = {.None, .None, .Heavy, .Light},
}

// Draws ALL 128 Unicode Box Drawing characters (U+2500..U+257F) with exact integer cell alignment.
term_draw_box_drawing :: proc(dl: ^Draw_List, ch: rune, b: Term_Cell_Bounds, fg: Color) -> bool {
	if ch < 0x2500 || ch > 0x257F do return false
	w := b.x1 - b.x0
	h := b.y1 - b.y0
	if w <= 0 || h <= 0 do return true

	tl := max(1.0, math.round(w / 7.5)) // Light stroke thickness (typically 1.0pt = 2 Retina px)
	th := tl * 2.0                      // Heavy stroke thickness (typically 2.0pt)
	gap := max(1.0, tl)                 // Gap between double lines

	// Canonical center band for single light strokes (shared across every cell!)
	cx0 := math.floor((b.x0 + b.x1 - tl) * 0.5)
	cx1 := cx0 + tl
	cy0 := math.floor((b.y0 + b.y1 - tl) * 0.5)
	cy1 := cy0 + tl

	// Heavy stroke band centered on light band
	h_off := math.floor((th - tl) * 0.5)
	hx0 := cx0 - h_off
	hx1 := hx0 + th
	hy0 := cy0 - h_off
	hy1 := hy0 + th

	// Double stroke bands (two parallel tl-thick lines separated by gap)
	dx_l0 := cx0 - tl
	dx_l1 := dx_l0 + tl
	dx_r0 := cx1
	dx_r1 := dx_r0 + tl
	if dx_r0 - dx_l1 < gap {
		dx_l0 = cx0 - math.ceil((tl + gap) * 0.5)
		dx_l1 = dx_l0 + tl
		dx_r0 = dx_l1 + gap
		dx_r1 = dx_r0 + tl
	}
	dy_t0 := cy0 - math.ceil((tl + gap) * 0.5)
	dy_t1 := dy_t0 + tl
	dy_b0 := dy_t1 + gap
	dy_b1 := dy_b0 + tl

	// 1. Dashed lines: U+2504..U+250B, U+254C..U+254F
	switch ch {
	case 0x2504, 0x2505, 0x2508, 0x2509, 0x254C, 0x254D:
		is_heavy := (ch == 0x2505 || ch == 0x2509 || ch == 0x254D)
		dashes := 3
		if ch == 0x2508 || ch == 0x2509 do dashes = 4
		else if ch == 0x254C || ch == 0x254D do dashes = 2
		sy0 := is_heavy ? hy0 : cy0
		sy1 := is_heavy ? hy1 : cy1
		step := w / f32(dashes)
		dw := max(1.0, math.floor(step * 0.62))
		for di in 0 ..< dashes {
			sx := math.round(b.x0 + f32(di) * step)
			term_draw_snapped_rect(dl, sx, sy0, min(b.x1, sx + dw), sy1, fg)
		}
		return true

	case 0x2506, 0x2507, 0x250A, 0x250B, 0x254E, 0x254F:
		is_heavy := (ch == 0x2507 || ch == 0x250B || ch == 0x254F)
		dashes := 3
		if ch == 0x250A || ch == 0x250B do dashes = 4
		else if ch == 0x254E || ch == 0x254F do dashes = 2
		sx0 := is_heavy ? hx0 : cx0
		sx1 := is_heavy ? hx1 : cx1
		step := h / f32(dashes)
		dh := max(1.0, math.floor(step * 0.62))
		for di in 0 ..< dashes {
			sy := math.round(b.y0 + f32(di) * step)
			term_draw_snapped_rect(dl, sx0, sy, sx1, min(b.y1, sy + dh), fg)
		}
		return true

	// 2. Rounded corners (╭ ╮ ╰ ╯): analytical SDF rounded border clipped cleanly to cell!
	case 0x256D ..= 0x2570:
		old_clip := clip_push(dl, Rect{b.x0, b.y0, w, h})
		defer dl.clip = old_clip
		rad := min(w * 0.5, h * 0.5)
		rad = max(2.0, math.round(rad))
		box_w := w + rad * 2.0
		box_h := h + rad * 2.0
		switch ch {
		case 0x256D: // ╭ down & right
			draw_rect(dl, Rect{cx0, cy0, box_w, box_h}, Color{0, 0, 0, 0}, rad, fg, tl)
		case 0x256E: // ╮ down & left
			draw_rect(dl, Rect{cx1 - box_w, cy0, box_w, box_h}, Color{0, 0, 0, 0}, rad, fg, tl)
		case 0x256F: // ╯ up & left
			draw_rect(dl, Rect{cx1 - box_w, cy1 - box_h, box_w, box_h}, Color{0, 0, 0, 0}, rad, fg, tl)
		case 0x2570: // ╰ up & right
			draw_rect(dl, Rect{cx0, cy1 - box_h, box_w, box_h}, Color{0, 0, 0, 0}, rad, fg, tl)
		}
		return true

	// 3. Diagonals (╱ ╲ ╳)
	case 0x2571 ..= 0x2573:
		steps := max(4, int(math.ceil(max(w, h))))
		draw_diag_up := (ch == 0x2571 || ch == 0x2573)
		draw_diag_dn := (ch == 0x2572 || ch == 0x2573)
		for si in 0 ..< steps {
			t0 := f32(si) / f32(steps)
			t1 := f32(si + 1) / f32(steps)
			px0 := b.x0 + w * t0
			px1 := max(px0 + tl, b.x0 + w * t1)
			if draw_diag_up {
				py := b.y1 - h * ((t0 + t1) * 0.5) - tl * 0.5
				draw_rect(dl, Rect{px0, py, px1 - px0, tl}, fg)
			}
			if draw_diag_dn {
				py := b.y0 + h * ((t0 + t1) * 0.5) - tl * 0.5
				draw_rect(dl, Rect{px0, py, px1 - px0, tl}, fg)
			}
		}
		return true
	}

	// 4. Table-driven 4-arm box drawing
	spec: Box_Spec
	if ch <= 0x254B {
		spec = BOX_TABLE_00_4B[ch - 0x2500]
	} else if ch >= 0x2550 && ch <= 0x256C {
		spec = BOX_TABLE_50_6C[ch - 0x2550]
	} else if ch >= 0x2574 && ch <= 0x257F {
		spec = BOX_TABLE_74_7F[ch - 0x2574]
	}

	// Fast path for pure single/heavy lines (no double arms): coalesce straight runs!
	has_double := (spec.l == .Double || spec.r == .Double || spec.u == .Double || spec.d == .Double)
	if !has_double {
		// Determine center junction box bounds (widest horizontal/vertical stroke present)
		jx0 := (spec.u == .Heavy || spec.d == .Heavy) ? hx0 : cx0
		jx1 := (spec.u == .Heavy || spec.d == .Heavy) ? hx1 : cx1
		jy0 := (spec.l == .Heavy || spec.r == .Heavy) ? hy0 : cy0
		jy1 := (spec.l == .Heavy || spec.r == .Heavy) ? hy1 : cy1

		// Horizontal straight pass (when left and right have identical non-none weight)
		if spec.l != .None && spec.l == spec.r {
			sy0 := (spec.l == .Heavy) ? hy0 : cy0
			sy1 := (spec.l == .Heavy) ? hy1 : cy1
			term_draw_snapped_rect(dl, b.x0, sy0, b.x1, sy1, fg)
		} else {
			if spec.l != .None {
				sy0 := (spec.l == .Heavy) ? hy0 : cy0
				sy1 := (spec.l == .Heavy) ? hy1 : cy1
				term_draw_snapped_rect(dl, b.x0, sy0, jx1, sy1, fg)
			}
			if spec.r != .None {
				sy0 := (spec.r == .Heavy) ? hy0 : cy0
				sy1 := (spec.r == .Heavy) ? hy1 : cy1
				term_draw_snapped_rect(dl, jx0, sy0, b.x1, sy1, fg)
			}
		}

		// Vertical straight pass (when up and down have identical non-none weight)
		if spec.u != .None && spec.u == spec.d {
			sx0 := (spec.u == .Heavy) ? hx0 : cx0
			sx1 := (spec.u == .Heavy) ? hx1 : cx1
			term_draw_snapped_rect(dl, sx0, b.y0, sx1, b.y1, fg)
		} else {
			if spec.u != .None {
				sx0 := (spec.u == .Heavy) ? hx0 : cx0
				sx1 := (spec.u == .Heavy) ? hx1 : cx1
				term_draw_snapped_rect(dl, sx0, b.y0, sx1, jy1, fg)
			}
			if spec.d != .None {
				sx0 := (spec.d == .Heavy) ? hx0 : cx0
				sx1 := (spec.d == .Heavy) ? hx1 : cx1
				term_draw_snapped_rect(dl, sx0, jy0, sx1, b.y1, fg)
			}
		}
		return true
	}

	// Double-line & mixed double/single junctions: exact inner/outer corner joins!
	v_is_dbl := (spec.u == .Double || spec.d == .Double)
	h_is_dbl := (spec.l == .Double || spec.r == .Double)

	// Horizontal arms
	if spec.l == .Double {
		top_end := (spec.u == .Double) ? dx_l1 : (v_is_dbl ? dx_r1 : cx1)
		bot_end := (spec.d == .Double) ? dx_l1 : (v_is_dbl ? dx_r1 : cx1)
		if spec.r == .Double && spec.u != .Double && spec.d != .Double {
			// Pure ═ or ╪
			term_draw_snapped_rect(dl, b.x0, dy_t0, b.x1, dy_t1, fg)
			term_draw_snapped_rect(dl, b.x0, dy_b0, b.x1, dy_b1, fg)
		} else {
			term_draw_snapped_rect(dl, b.x0, dy_t0, top_end, dy_t1, fg)
			term_draw_snapped_rect(dl, b.x0, dy_b0, bot_end, dy_b1, fg)
		}
	} else if spec.l == .Light {
		end_x := v_is_dbl ? dx_l1 : cx1
		term_draw_snapped_rect(dl, b.x0, cy0, end_x, cy1, fg)
	}

	if spec.r == .Double {
		if !(spec.l == .Double && spec.u != .Double && spec.d != .Double) {
			top_start := (spec.u == .Double) ? dx_r0 : (v_is_dbl ? dx_l0 : cx0)
			bot_start := (spec.d == .Double) ? dx_r0 : (v_is_dbl ? dx_l0 : cx0)
			term_draw_snapped_rect(dl, top_start, dy_t0, b.x1, dy_t1, fg)
			term_draw_snapped_rect(dl, bot_start, dy_b0, b.x1, dy_b1, fg)
		}
	} else if spec.r == .Light {
		start_x := v_is_dbl ? dx_r0 : cx0
		term_draw_snapped_rect(dl, start_x, cy0, b.x1, cy1, fg)
	}

	// Vertical arms
	if spec.u == .Double {
		l_end := (spec.l == .Double) ? dy_t1 : (h_is_dbl ? dy_b1 : cy1)
		r_end := (spec.r == .Double) ? dy_t1 : (h_is_dbl ? dy_b1 : cy1)
		if spec.d == .Double && spec.l != .Double && spec.r != .Double {
			// Pure ║ or ╫
			term_draw_snapped_rect(dl, dx_l0, b.y0, dx_l1, b.y1, fg)
			term_draw_snapped_rect(dl, dx_r0, b.y0, dx_r1, b.y1, fg)
		} else {
			term_draw_snapped_rect(dl, dx_l0, b.y0, dx_l1, l_end, fg)
			term_draw_snapped_rect(dl, dx_r0, b.y0, dx_r1, r_end, fg)
		}
	} else if spec.u == .Light {
		end_y := h_is_dbl ? dy_t1 : cy1
		term_draw_snapped_rect(dl, cx0, b.y0, cx1, end_y, fg)
	}

	if spec.d == .Double {
		if !(spec.u == .Double && spec.l != .Double && spec.r != .Double) {
			l_start := (spec.l == .Double) ? dy_b0 : (h_is_dbl ? dy_t0 : cy0)
			r_start := (spec.r == .Double) ? dy_b0 : (h_is_dbl ? dy_t0 : cy0)
			term_draw_snapped_rect(dl, dx_l0, l_start, dx_l1, b.y1, fg)
			term_draw_snapped_rect(dl, dx_r0, r_start, dx_r1, b.y1, fg)
		}
	} else if spec.d == .Light {
		start_y := h_is_dbl ? dy_b0 : cy0
		term_draw_snapped_rect(dl, cx0, start_y, cx1, b.y1, fg)
	}

	return true
}

term_draw_geometric_glyph :: proc(dl: ^Draw_List, ch: rune, b: Term_Cell_Bounds, fg: Color) -> bool {
	if ch >= 0x2580 && ch <= 0x259F {
		return term_draw_block_element(dl, ch, b, fg)
	}
	if ch >= 0x2500 && ch <= 0x257F {
		return term_draw_box_drawing(dl, ch, b, fg)
	}
	return false
}

// ── Underline Styles (Single, Double, Curly, Dotted, Dashed) & Strikethrough ─

Term_Underline_Style :: enum u8 {
	None   = 0,
	Single = 1,
	Double = 2,
	Curly  = 3,
	Dotted = 4,
	Dashed = 5,
}

term_draw_underline :: proc(dl: ^Draw_List, x0, x1, y1: f32, style: Term_Underline_Style, col: Color) {
	if style == .None || x1 <= x0 do return
	uy := math.round(y1 - 2.0)
	switch style {
	case .None:
	case .Single:
		term_draw_snapped_rect(dl, x0, uy, x1, uy + 1.0, col)
	case .Double:
		term_draw_snapped_rect(dl, x0, uy - 1.0, x1, uy, col)
		term_draw_snapped_rect(dl, x0, uy + 1.0, x1, uy + 2.0, col)
	case .Curly:
		// Crisp zigzag wave (2pt period)
		x := math.round(x0)
		ex := math.round(x1)
		step := 0
		for x < ex {
			dy: f32 = ((step % 4) == 0) ? -1.0 : (((step % 4) == 2) ? 1.0 : 0.0)
			seg_w := min(1.5, ex - x)
			draw_rect(dl, Rect{x, uy + dy, seg_w, 1.0}, col)
			x += 1.5
			step += 1
		}
	case .Dotted:
		x := math.round(x0)
		ex := math.round(x1)
		for x < ex {
			term_draw_snapped_rect(dl, x, uy, min(ex, x + 1.0), uy + 1.0, col)
			x += 2.0
		}
	case .Dashed:
		x := math.round(x0)
		ex := math.round(x1)
		for x < ex {
			term_draw_snapped_rect(dl, x, uy, min(ex, x + 3.0), uy + 1.0, col)
			x += 5.0
		}
	}
}
