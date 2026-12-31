package diri

import "base:intrinsics"
import "core:math"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// ═════════════════════════════════════════════════════════════════════════════
// WORDS_RTL — Automatic RTL Detection & Per-Line UAX #9 BiDi Layout
//
// Detects right-to-left scripts (Persian, Arabic, Hebrew, Syriac, Thaana, NKo)
// per markdown block and lays out wrapped lines in visual BiDi order (UAX #9
// W7/N1/N2/I1/I2/L2/L4) while keeping logical order in Words_Interact for
// Cmd+C copying and Cmd+F find-in-chat. Pure-LTR ASCII/Latin text skips this
// path completely via a byte check (bidi_has_rtl_candidate).
// ═════════════════════════════════════════════════════════════════════════════

Bidi_Kind :: enum u8 {
	Neutral,
	RTL,
	LTR,
	Num,
	Attach,
}

// Fast O(n) pre-check, run on every reply every frame: whether `s` holds a codepoint that
// bidi_rune_kind can call .RTL. Skips ASCII eight bytes at a time and names the lead bytes
// exactly, so a dash, a curly quote, a bullet, an emoji or CJK text doesn't send a long
// left-to-right reply through the full scan and the BiDi layout. May say true for Armenian,
// which shares 0xD6 with Hebrew; the callers then look closer.
bidi_has_rtl_candidate :: proc(s: string) -> bool {
	n := len(s)
	p := raw_data(s)
	i := 0
	for i < n {
		if i + 8 <= n && intrinsics.unaligned_load((^u64)(&p[i])) & 0x8080_8080_8080_8080 == 0 {
			i += 8
			continue
		}
		b := p[i]
		i += 1
		if b < 0xD6 do continue
		b1 := i < n ? p[i] : 0
		b2 := i + 1 < n ? p[i + 1] : 0
		switch b {
		case 0xD6 ..= 0xDF: return true // U+0580..U+07FF: Hebrew, Arabic, Syriac, Thaana, NKo
		case 0xE0: if b1 >= 0xA0 && b1 <= 0xA3 do return true // U+0800..U+08FF
		case 0xE2: if b1 == 0x80 && b2 == 0x8F do return true // U+200F, right-to-left mark
		case 0xEF: if b1 >= 0xAC && b1 <= 0xBB && b1 != 0xB8 do return true // U+FB00..U+FEFF, but not emoji selectors
		case 0xF0: if (b1 == 0x90 || b1 == 0x9E) && b2 >= 0xA0 do return true // U+10800..U+10FFF, U+1E800..U+1EFFF
		}
	}
	return false
}

words_spans_has_rtl_candidate :: proc(spans: []Words_Span) -> bool {
	for sp in spans {
		if bidi_has_rtl_candidate(sp.text) do return true
	}
	return false
}

bidi_rune_kind :: proc(r: rune) -> Bidi_Kind {
	if r < 0x80 {
		if (r >= 'A' && r <= 'Z') || (r >= 'a' && r <= 'z') do return .LTR
		if r >= '0' && r <= '9' do return .Num
		return .Neutral
	}

	// Joiners and common combining marks stay attached to their host run (critical for
	// Persian ZWNJ half-space U+200C in "می‌شود" and Arabic/Hebrew diacritics).
	if r == 0x200C || r == 0x200D || (r >= 0x0300 && r <= 0x036F) || (r >= 0xFE00 && r <= 0xFE0F) {
		return .Attach
	}
	if r == 0x200F do return .RTL // RLM
	if r == 0x200E do return .LTR // LRM

	// Hebrew (U+0590..U+05FF)
	if r >= 0x0590 && r <= 0x05FF {
		if (r >= 0x0591 && r <= 0x05BD) || r == 0x05BF || r == 0x05C1 || r == 0x05C2 || r == 0x05C4 || r == 0x05C5 || r == 0x05C7 {
			return .Attach
		}
		return .RTL
	}

	// Arabic & Persian (U+0600..U+06FF)
	if r >= 0x0600 && r <= 0x06FF {
		// Arabic-Indic (٠-٩) and Extended Arabic-Indic / Persian (۰-۹) digits
		if (r >= 0x0660 && r <= 0x0669) || (r >= 0x06F0 && r <= 0x06F9) {
			return .Num
		}
		// Tashkeel / combining marks
		if (r >= 0x0610 && r <= 0x061A) || (r >= 0x064B && r <= 0x065F) || r == 0x0670 ||
		   (r >= 0x06D6 && r <= 0x06DC) || (r >= 0x06DF && r <= 0x06E4) || r == 0x06E7 ||
		   r == 0x06E8 || (r >= 0x06EA && r <= 0x06ED) {
			return .Attach
		}
		// Arabic punctuation stays neutral so it reorders cleanly to the visual end of a word
		if r == 0x060C || r == 0x061B || r == 0x061F || (r >= 0x066A && r <= 0x066D) || r == 0x06D4 {
			return .Neutral
		}
		return .RTL
	}

	// Syriac, Arabic Supplement, Thaana, NKo, Samaritan, Mandaic, Arabic Extended-A/B (U+0700..U+08FF)
	if r >= 0x0700 && r <= 0x08FF {
		if (r >= 0x0730 && r <= 0x074A) || (r >= 0x07A6 && r <= 0x07B0) || (r >= 0x07EB && r <= 0x07F3) ||
		   (r >= 0x0816 && r <= 0x082D) || (r >= 0x0859 && r <= 0x085B) || (r >= 0x0898 && r <= 0x089F) ||
		   (r >= 0x08CA && r <= 0x08E1) || (r >= 0x08E3 && r <= 0x08FF) {
			return .Attach
		}
		return .RTL
	}

	// Hebrew & Arabic Presentation Forms (U+FB1D..U+FDFF, U+FE70..U+FEFC)
	if r >= 0xFB1D && r <= 0xFB4F {
		return r == 0xFB1E ? .Attach : .RTL
	}
	if (r >= 0xFB50 && r <= 0xFDFF) || (r >= 0xFE70 && r <= 0xFEFC) {
		return .RTL
	}

	// SMP RTL scripts (Cypriot/Imperial Aramaic/Phoenician/etc. + Adlam/Mende/Arabic Math)
	if (r >= 0x10800 && r <= 0x10FFF) || (r >= 0x1E800 && r <= 0x1EFFF) {
		return .RTL
	}

	if unicode.is_letter(r) do return .LTR
	if (r >= 0x1AB0 && r <= 0x1AFF) || (r >= 0x1DC0 && r <= 0x1DFF) || (r >= 0x20D0 && r <= 0x20FF) || (r >= 0xFE20 && r <= 0xFE2F) {
		return .Attach
	}
	return .Neutral
}

@(private = "file")
bidi_decide_direction :: proc(rtl_n, ltr_n: int, first: Bidi_Kind, fallback: bool) -> bool {
	if rtl_n == 0 && ltr_n == 0 do return fallback
	if rtl_n == 0 do return false
	if first == .RTL do return true
	// Handles Persian/Arabic sentences starting with an English brand or technical term
	// (e.g. "React یک کتابخانه است") while keeping English sentences quoting a single RTL
	// word ("In Persian, hello is سلام") left-to-right.
	return rtl_n > ltr_n
}

// Auto-detect whether a plain string is right-to-left.
words_text_is_rtl :: proc(s: string, fallback: bool = false) -> bool {
	if !bidi_has_rtl_candidate(s) {
		if !fallback do return false
	}
	rtl_n, ltr_n := 0, 0
	first: Bidi_Kind = .Neutral
	for r in s {
		k := bidi_rune_kind(r)
		if k == .RTL {
			if first == .Neutral do first = .RTL
			rtl_n += 1
		} else if k == .LTR {
			if first == .Neutral do first = .LTR
			ltr_n += 1
		}
	}
	return bidi_decide_direction(rtl_n, ltr_n, first, fallback)
}

// Auto-detect whether a block's inline spans are right-to-left.
// Inline code, keycaps, math, and footnotes are skipped so a Persian sentence starting with
// `npm install` is still detected from its prose rather than its English command name.
words_spans_is_rtl :: proc(spans: []Words_Span, fallback: bool = false) -> bool {
	if !fallback && !words_spans_has_rtl_candidate(spans) do return false
	rtl_n, ltr_n := 0, 0
	first: Bidi_Kind = .Neutral
	for sp in spans {
		if (.Code in sp.flags) || (.Kbd in sp.flags) || (.Math in sp.flags) || (.Footnote in sp.flags) {
			continue
		}
		for r in sp.text {
			k := bidi_rune_kind(r)
			if k == .RTL {
				if first == .Neutral do first = .RTL
				rtl_n += 1
			} else if k == .LTR {
				if first == .Neutral do first = .LTR
				ltr_n += 1
			}
		}
	}
	return bidi_decide_direction(rtl_n, ltr_n, first, fallback)
}

// Auto-detect the overall prose direction of a markdown document, ignoring fenced code blocks,
// inline code spans, math blocks, and link URLs. Used as the fallback for neutral-only blocks
// (such as a list item containing only `npm test`) and for RTL streaming Soft Mask direction.
words_doc_is_rtl :: proc(raw_src: string) -> bool {
	if !bidi_has_rtl_candidate(raw_src) do return false
	rtl_n, ltr_n := 0, 0
	first: Bidi_Kind = .Neutral

	in_fence := false
	fence_ch: u8 = 0
	fence_len := 0
	in_math := false

	i := 0
	for i < len(raw_src) {
		ls := i
		nl := strings.index_byte(raw_src[i:], '\n')
		le := nl < 0 ? len(raw_src) : i + nl
		i = nl < 0 ? len(raw_src) : le + 1

		line := strings.trim_space(raw_src[ls:le])
		if len(line) == 0 do continue

		if in_fence {
			if line[0] == fence_ch {
				c := 0
				for c < len(line) && line[c] == fence_ch do c += 1
				if c >= fence_len && len(strings.trim_space(line[c:])) == 0 {
					in_fence = false
				}
			}
			continue
		}
		if in_math {
			if strings.has_suffix(line, "$$") || strings.has_suffix(line, "\\]") {
				in_math = false
			}
			continue
		}

		if line[0] == '`' || line[0] == '~' {
			c := 0
			for c < len(line) && line[c] == line[0] do c += 1
			if c >= 3 && (line[0] == '~' || strings.index_byte(line[c:], '`') < 0) {
				in_fence = true
				fence_ch = line[0]
				fence_len = c
				continue
			}
		}
		if strings.has_prefix(line, "$$") || strings.has_prefix(line, "\\[") {
			close_tok := line[0] == '$' ? "$$" : "\\]"
			rest := strings.trim_space(line[2:])
			if !(len(rest) > 0 && strings.has_suffix(rest, close_tok)) {
				in_math = true
			}
			continue
		}

		// Scan prose on this line, skipping `inline code`, ](urls), and <tags>
		j := 0
		for j < len(line) {
			b := line[j]
			if b == '`' {
				j += 1
				for j < len(line) && line[j] != '`' do j += 1
				if j < len(line) do j += 1
				continue
			}
			if b == ']' && j + 1 < len(line) && line[j + 1] == '(' {
				j += 2
				for j < len(line) && line[j] != ')' do j += 1
				if j < len(line) do j += 1
				continue
			}
			if b == '<' {
				if gt := strings.index_byte(line[j + 1:], '>'); gt >= 0 && gt < 32 {
					j += gt + 2
					continue
				}
			}
			r, sz := utf8.decode_rune_in_string(line[j:])
			if sz <= 0 do sz = 1
			j += sz
			k := bidi_rune_kind(r)
			if k == .RTL {
				if first == .Neutral do first = .RTL
				rtl_n += 1
			} else if k == .LTR {
				if first == .Neutral do first = .LTR
				ltr_n += 1
			}
		}
	}

	return bidi_decide_direction(rtl_n, ltr_n, first, false)
}

// ── BiDi Tokenization, Mirroring & UAX #9 Level Resolution ───────────────────

bidi_is_mirror_bracket :: proc(r: rune) -> bool {
	switch r {
	case '(', ')', '[', ']', '{', '}', '<', '>', 0x00AB, 0x00BB, 0x2039, 0x203A:
		return true
	}
	return false
}

bidi_mirror_string :: proc(s: string) -> string {
	switch s {
	case "(": return ")"
	case ")": return "("
	case "[": return "]"
	case "]": return "["
	case "{": return "}"
	case "}": return "{"
	case "<": return ">"
	case ">": return "<"
	case "«": return "»"
	case "»": return "«"
	case "‹": return "›"
	case "›": return "‹"
	}
	return s
}

@(private = "file")
bidi_is_leading_peel :: proc(r: rune) -> bool {
	switch r {
	case '(', '[', '{', '<', '"', '\'', 0x00AB, 0x00BB, 0x2039, 0x203A, 0x201C, 0x2018, 0x060C, 0x061B, 0x061F:
		return true
	}
	return false
}

@(private = "file")
bidi_is_trailing_peel :: proc(r: rune) -> bool {
	switch r {
	case ')', ']', '}', '>', '"', '\'', '.', ',', ';', ':', '!', '?',
	     0x00AB, 0x00BB, 0x2039, 0x203A, 0x201D, 0x2019, 0x060C, 0x061B, 0x061F, 0x06D4:
		return true
	}
	return false
}

@(private = "file")
bidi_is_num_sep :: proc(r: rune) -> bool {
	return r == '.' || r == ',' || r == '/' || r == ':' || r == '-' || r == 0x066B || r == 0x066C
}

Bidi_Item_Kind :: enum u8 {
	Prose,
	Space,
	Code,
	Kbd,
	Math,
	Footnote,
	Command, // command_pill.odin
}

Bidi_Atom :: struct {
	kind:      Bidi_Item_Kind,
	text:      string, // logical text (unmirrored)
	draw_text: string, // visual text (mirrored if bracket at odd level)
	url:       string,
	style:     Font_Style,
	size_pt:   f32,
	col:       Color,
	w:         f32, // item width
	advance:   f32, // advance along line (w + gap for pills/badges)
	pad_x:     f32, // inline code pill horizontal padding
	body_pt:   f32, // .Command: size of the text around it
	is_link:   bool,
	is_strike: bool,
	cont:      bool, // .Code: carries on from the row above
	flags:     Words_Inline_Flags, // of its span, and where that links to
	link:      string,
	bidi:      Bidi_Kind,
	level:     u8,
	vis_x:     f32,
	math_root: ^Math_Node,
}

@(private = "file")
bidi_emit_neutral_run :: proc(
	s: string,
	tmpl: Bidi_Atom,
	out: ^[dynamic]Bidi_Atom,
) {
	i := 0
	for i < len(s) {
		r, sz := utf8.decode_rune_in_string(s[i:])
		if sz <= 0 do sz = 1
		if bidi_is_mirror_bracket(r) {
			a := tmpl
			a.text = s[i:i + sz]
			a.draw_text = a.text
			a.bidi = .Neutral
			a.w = measure_text(a.text, a.size_pt, a.style)
			a.advance = a.w
			append(out, a)
			i += sz
			continue
		}
		start := i
		i += sz
		for i < len(s) {
			nr, nsz := utf8.decode_rune_in_string(s[i:])
			if nsz <= 0 do nsz = 1
			if bidi_is_mirror_bracket(nr) do break
			i += nsz
		}
		a := tmpl
		a.text = s[start:i]
		a.draw_text = a.text
		a.bidi = .Neutral
		a.w = measure_text(a.text, a.size_pt, a.style)
		a.advance = a.w
		append(out, a)
	}
}

// Splits one whitespace-delimited prose word into BiDi-consistent atoms while preserving
// intact Arabic/Persian words (including ZWNJ/diacritics), LTR identifiers, URLs, and file refs.
bidi_split_word :: proc(
	tok: string,
	tmpl: Bidi_Atom,
	check_file_ref: bool,
	typeset: bool,
	th: ^Theme,
	out: ^[dynamic]Bidi_Atom,
) -> (total_w: f32) {
	if len(tok) == 0 do return 0
	if g_words_cmds && !tmpl.is_link && tmpl.kind == .Prose { // a web address in a sent message (web_links.odin)
		if la, lb, ok := web_link_in_word(tok); ok {
			total_w = bidi_split_word(tok[:la], tmpl, check_file_ref, typeset, th, out)
			a := tmpl
			a.text = tok[la:lb]
			a.draw_text = a.text
			a.url = a.text
			a.is_link = true
			a.bidi = .LTR
			a.col = theme_tok(th, .Link)
			a.w = measure_text(a.text, a.size_pt, a.style)
			a.advance = a.w
			append(out, a)
			return total_w + a.w + bidi_split_word(tok[lb:], tmpl, check_file_ref, typeset, th, out)
		}
	}
	start_len := len(out)

	if !bidi_has_rtl_candidate(tok) {
		// No RTL characters: peel outer enclosing/sentence punctuation, keep URLs/paths/numbers whole.
		l := 0
		for l < len(tok) {
			r, sz := utf8.decode_rune_in_string(tok[l:])
			if sz <= 0 do sz = 1
			if !bidi_is_leading_peel(r) do break
			l += sz
		}
		r_end := len(tok)
		for r_end > l {
			r, sz := utf8.decode_last_rune_in_string(tok[l:r_end])
			if sz <= 0 do sz = 1
			if !bidi_is_trailing_peel(r) do break
			r_end -= sz
		}
		if l > 0 do bidi_emit_neutral_run(tok[:l], tmpl, out)
		if r_end > l {
			core := tok[l:r_end]
			has_ltr, has_num := false, false
			for cr in core {
				k := bidi_rune_kind(cr)
				if k == .LTR do has_ltr = true
				else if k == .Num do has_num = true
			}
			if !has_ltr && !has_num {
				bidi_emit_neutral_run(core, tmpl, out)
			} else {
				a := tmpl
				a.text = core
				a.draw_text = core
				a.bidi = has_ltr ? .LTR : .Num
				if check_file_ref && !a.is_link && len(core) > 3 {
					if u := file_ref_url(core, false); len(u) > 0 {
						a.is_link = true
						a.url = u
						a.col = typeset ? th.text : theme_tok(th, .Link)
					}
				}
				a.w = measure_text(core, a.size_pt, a.style)
				a.advance = a.w
				append(out, a)
			}
		}
		if r_end < len(tok) do bidi_emit_neutral_run(tok[r_end:], tmpl, out)
	} else {
		// Contains RTL bytes: segment into maximal RTL / LTR / Num / Neutral runs.
		i := 0
		for i < len(tok) {
			r, sz := utf8.decode_rune_in_string(tok[i:])
			if sz <= 0 do sz = 1
			k := bidi_rune_kind(r)

			if k == .RTL || k == .Attach {
				start := i
				i += sz
				for i < len(tok) {
					nr, nsz := utf8.decode_rune_in_string(tok[i:])
					if nsz <= 0 do nsz = 1
					nk := bidi_rune_kind(nr)
					if nk != .RTL && nk != .Attach do break
					i += nsz
				}
				seg := tok[start:i]
				a := tmpl
				a.text = seg
				a.draw_text = seg
				a.bidi = .RTL
				a.w = measure_text(seg, a.size_pt, a.style)
				a.advance = a.w
				append(out, a)
			} else if k == .LTR {
				start := i
				i += sz
				for i < len(tok) {
					nr, nsz := utf8.decode_rune_in_string(tok[i:])
					if nsz <= 0 do nsz = 1
					nk := bidi_rune_kind(nr)
					if nk == .LTR || nk == .Attach || nk == .Num || nr == '_' || nr == '-' {
						i += nsz
						continue
					}
					if (nr == '.' || nr == '/' || nr == ':') && i + nsz < len(tok) {
						pr, _ := utf8.decode_rune_in_string(tok[i + nsz:])
						pk := bidi_rune_kind(pr)
						if pk == .LTR || pk == .Num {
							i += nsz
							continue
						}
					}
					break
				}
				seg := tok[start:i]
				a := tmpl
				a.text = seg
				a.draw_text = seg
				a.bidi = .LTR
				if check_file_ref && !a.is_link && len(seg) > 3 {
					if u := file_ref_url(seg, false); len(u) > 0 {
						a.is_link = true
						a.url = u
						a.col = typeset ? th.text : theme_tok(th, .Link)
					}
				}
				a.w = measure_text(seg, a.size_pt, a.style)
				a.advance = a.w
				append(out, a)
			} else if k == .Num {
				start := i
				i += sz
				for i < len(tok) {
					nr, nsz := utf8.decode_rune_in_string(tok[i:])
					if nsz <= 0 do nsz = 1
					nk := bidi_rune_kind(nr)
					if nk == .Num {
						i += nsz
						continue
					}
					if bidi_is_num_sep(nr) && i + nsz < len(tok) {
						pr, _ := utf8.decode_rune_in_string(tok[i + nsz:])
						if bidi_rune_kind(pr) == .Num {
							i += nsz
							continue
						}
					}
					break
				}
				seg := tok[start:i]
				a := tmpl
				a.text = seg
				a.draw_text = seg
				a.bidi = .Num
				a.w = measure_text(seg, a.size_pt, a.style)
				a.advance = a.w
				append(out, a)
			} else {
				start := i
				i += sz
				for i < len(tok) {
					nr, nsz := utf8.decode_rune_in_string(tok[i:])
					if nsz <= 0 do nsz = 1
					if bidi_rune_kind(nr) != .Neutral do break
					i += nsz
				}
				bidi_emit_neutral_run(tok[start:i], tmpl, out)
			}
		}
	}

	for j in start_len ..< len(out) {
		total_w += out[j].advance
	}
	return total_w
}

// Resolves UAX #9 embedding levels (W7, N1, N2, I1, I2, L4) and returns the visual
// left-to-right index permutation (UAX #9 L2) in `vis_order`.
bidi_resolve_and_order_line :: proc(atoms: []Bidi_Atom, base_rtl: bool, vis_order: ^[dynamic]int) {
	clear(vis_order)
	n := len(atoms)
	if n == 0 do return

	base_dir: Bidi_Kind = base_rtl ? .RTL : .LTR
	resolved := make([]Bidi_Kind, n, context.temp_allocator)

	// W7: European/ASCII numbers following a strong LTR character take LTR direction,
	// so "React 19" and "Node.js 20" stay left-to-right inside an RTL sentence.
	last_strong := base_dir
	for i in 0 ..< n {
		k := atoms[i].bidi
		if k == .RTL || k == .LTR {
			last_strong = k
			resolved[i] = k
		} else if k == .Num {
			resolved[i] = (last_strong == .LTR) ? .LTR : .Num
		} else {
			resolved[i] = .Neutral
		}
	}

	// N1 & N2: resolve contiguous neutral runs from surrounding effective directions
	// (with Num acting as RTL per UAX #9 N1).
	eff_dir :: #force_inline proc(k: Bidi_Kind) -> Bidi_Kind {
		return k == .LTR ? .LTR : .RTL
	}
	i := 0
	for i < n {
		if resolved[i] != .Neutral {
			i += 1
			continue
		}
		j := i + 1
		for j < n && resolved[j] == .Neutral do j += 1
		prev_d := i > 0 ? eff_dir(resolved[i - 1]) : base_dir
		next_d := j < n ? eff_dir(resolved[j]) : base_dir
		fill_d := prev_d == next_d ? prev_d : base_dir
		for m in i ..< j do resolved[m] = fill_d
		i = j
	}

	// I1 & I2: assign embedding levels (0 = LTR, 1 = RTL, 2 = embedded LTR/Num inside RTL)
	// and apply L4 mirroring to paired brackets at odd levels.
	max_lvl: u8 = 0
	for idx in 0 ..< n {
		lvl: u8
		if base_rtl {
			lvl = (resolved[idx] == .RTL) ? 1 : 2
		} else {
			switch resolved[idx] {
			case .RTL: lvl = 1
			case .Num: lvl = (idx > 0 && resolved[idx - 1] == .RTL) ? 2 : 0
			case .LTR, .Neutral, .Attach: lvl = 0
			}
		}
		atoms[idx].level = lvl
		if lvl > max_lvl do max_lvl = lvl
		if (lvl & 1) == 1 && atoms[idx].kind == .Prose && atoms[idx].bidi == .Neutral {
			atoms[idx].draw_text = bidi_mirror_string(atoms[idx].text)
		} else if atoms[idx].kind != .Code { // a code row leaves out the spaces it wrapped at
			atoms[idx].draw_text = atoms[idx].text
		}
	}

	// L2: reverse maximal contiguous runs at each level from max_lvl down to 1.
	for idx in 0 ..< n do append(vis_order, idx)
	for lvl := int(max_lvl); lvl >= 1; lvl -= 1 {
		k := 0
		for k < n {
			if int(atoms[vis_order[k]].level) < lvl {
				k += 1
				continue
			}
			end := k + 1
			for end < n && int(atoms[vis_order[end]].level) >= lvl do end += 1
			lo, hi := k, end - 1
			for lo < hi {
				vis_order[lo], vis_order[hi] = vis_order[hi], vis_order[lo]
				lo += 1
				hi -= 1
			}
			k = end
		}
	}
}

// BiDi-aware rich-text span layout & renderer. Called from words_layout_or_draw_spans
// whenever a block is RTL, right-aligned, or contains any RTL characters.
words_layout_or_draw_spans_bidi :: proc(
	dl: ^Draw_List,
	spans: []Words_Span,
	x, start_y, max_w: f32,
	size_pt, line_h: f32,
	base_style: Font_Style,
	base_col: Color,
	th: ^Theme,
	wi: ^Words_Interact,
	sel: ^Words_Selection,
	out_used_w: ^f32,
	typeset: bool,
	caption_pt: f32,
	base_rtl: bool,
	align_right: bool,
	align_w: f32,
) -> f32 {
	if len(spans) == 0 || max_w <= 10 do return 0

	used_w: f32 = 0
	defer if out_used_w != nil do out_used_w^ = min(used_w, max_w)

	sel_col := theme_tok(th, .Selection)
	_, _, _, _, sel_ok := words_selection_bounds(sel)
	can_sel := dl != nil && sel_ok
	has_vclip := dl != nil && dl.clip.w > 0 && dl.clip.h > 0
	clip_y0: f32 = has_vclip ? dl.clip.y - 4.0 : 0.0
	clip_y1: f32 = has_vclip ? dl.clip.y + dl.clip.h + 4.0 : 0.0
	eff_align_w := align_w > 0 ? min(align_w, max_w) : max_w

	line_atoms := make([dynamic]Bidi_Atom, 0, 64, context.temp_allocator)
	word_atoms := make([dynamic]Bidi_Atom, 0, 8, context.temp_allocator)
	vis_order := make([dynamic]int, 0, 64, context.temp_allocator)

	cy := start_y
	line_w: f32 = 0
	line_count := 1
	after_break := false
	row_start := Words_Run_Start.Open // of the first run in the row being gathered
	own_block := words_block_open(wi, start_y)
	defer words_spans_done(wi, own_block)

	flush_line :: proc(
		dl: ^Draw_List,
		atoms: ^[dynamic]Bidi_Atom,
		vis_order: ^[dynamic]int,
		x, cy, max_w, eff_align_w, line_h: f32,
		th: ^Theme,
		wi: ^Words_Interact,
		sel: ^Words_Selection,
		sel_col: Color,
		can_sel, has_vclip: bool,
		clip_y0, clip_y1: f32,
		typeset, base_rtl, align_right: bool,
		used_w: ^f32,
		row_start: Words_Run_Start,
	) {
		n := len(atoms)
		if n == 0 do return

		// Exclude trailing logical whitespace from visual alignment & used_w, while still
		// recording it into `wi` so copy & Cmd+F preserve spaces across wrapped lines.
		vis_n := n
		for vis_n > 0 && atoms[vis_n - 1].kind == .Space do vis_n -= 1

		vis_w: f32 = 0
		for i in 0 ..< vis_n do vis_w += atoms[i].advance
		used_w^ = max(used_w^, vis_w)

		if dl == nil || (has_vclip && (cy + line_h < clip_y0 || cy > clip_y1)) {
			clear(atoms)
			return
		}

		bidi_resolve_and_order_line(atoms[:vis_n], base_rtl, vis_order)

		start_x := align_right ? max(x, x + eff_align_w - vis_w) : x
		cur_x := start_x
		for idx in vis_order^ {
			atoms[idx].vis_x = cur_x
			cur_x += atoms[idx].advance
		}
		// Trailing space sits at the visual end of the line (left end in RTL, right end in LTR).
		trail_x := base_rtl ? start_x : cur_x
		for i in vis_n ..< n {
			atoms[i].vis_x = trail_x
			atoms[i].level = base_rtl ? 1 : 0
		}

		// Reserve one merged selection highlight quad behind the line's glyphs.
		sel_slot: i32 = -1
		if can_sel && dl.count < dl.cap && dl.clip.w >= 0 && dl.clip.h >= 0 {
			sel_slot = dl.count
			dl.quads[sel_slot] = {}
			dl.count += 1
		}
		line_has_sel := false
		line_sel_x0: f32 = 0
		line_sel_x1: f32 = 0
		scroll_off := wi != nil ? wi.scroll_off : 0

		// Draw and record in LOGICAL order so Words_Interact (Cmd+C & Cmd+F) sees logical text.
		for i in 0 ..< n {
			a := &atoms[i]
			run_rtl := (a.level & 1) == 1
			if wi != nil do wi.cur_start, wi.cur_flags, wi.cur_url = i == 0 ? row_start : .Same, a.flags, words_arena_intern(wi, a.link)
			avail := max(0, x + max_w - a.vis_x)

			switch a.kind {
			case .Kbd:
				kh := max(typeset ? 16.0 : 18.0, line_h - 2.0)
				ky := cy + (line_h - kh) * 0.5 - 0.5
				kr := Rect{a.vis_x, ky, a.w, kh}
				if can_sel {
					if _, _, hx0, hx1, hit := words_run_selection_slice(Rect{a.vis_x, cy, a.w, line_h}, cy + scroll_off, a.text, a.size_pt, a.style, sel, false, base_rtl); hit {
						if !line_has_sel {
							line_sel_x0, line_sel_x1, line_has_sel = hx0, hx1, true
						} else {
							line_sel_x0 = min(line_sel_x0, hx0)
							line_sel_x1 = max(line_sel_x1, hx1)
						}
					}
				}
				if typeset {
					draw_rect(dl, Rect{kr.x, kr.y + 1.0, kr.w, kr.h}, th.border, 4.0)
					draw_rect(dl, kr, surface_color(th, 1), 4.0, th.border, 1.0)
				} else {
					draw_rect(dl, Rect{kr.x, kr.y + 1.0, kr.w, kr.h}, th.border_strong, 5.5)
					draw_rect(dl, kr, surface_color(th, th.dark ? 3 : 2), 5.5, th.border_strong, 1.0)
				}
				draw_text_center(dl, a.text, kr, a.size_pt, th.text, a.style)
				words_record_run(wi, kr, a.text, a.size_pt, a.style, false, base_rtl)

			case .Math:
				mr := Rect{a.vis_x, cy, a.w, line_h}
				if can_sel {
					if _, _, hx0, hx1, hit := words_run_selection_slice(mr, cy + scroll_off, a.text, a.size_pt, .Italic, sel, false, base_rtl); hit {
						if !line_has_sel {
							line_sel_x0, line_sel_x1, line_has_sel = hx0, hx1, true
						} else {
							line_sel_x0 = min(line_sel_x0, hx0)
							line_sel_x1 = max(line_sel_x1, hx1)
						}
					}
				}
				base_y := cy + line_h * 0.5 + a.size_pt * 0.34
				math_draw_node(dl, a.math_root, a.vis_x + 2.0, base_y, a.size_pt, th.text)
				words_record_run(wi, mr, a.text, a.size_pt, .Italic, false, base_rtl)

			case .Footnote:
				fr := Rect{a.vis_x + 1.0, cy + 1.0, a.w, 13.0}
				draw_rect(dl, fr, th.hover_fill, 6.5, th.border, 1.0)
				draw_text_center(dl, a.text, fr, a.size_pt, theme_tok(th, .Link), .Medium)

			case .Code:
				pill_h := typeset ? min(line_h - 2.0, a.size_pt + max(2.0, math.round(a.size_pt * 0.2))) : max(17.0, line_h - 3.0)
				pill_y := cy + math.round((line_h - pill_h) * 0.5)
				pill_r := Rect{a.vis_x, pill_y, a.w, pill_h}
				if typeset {
					draw_rect(dl, pill_r, Color{th.text[0], th.text[1], th.text[2], 0.07}, 4.0)
				} else {
					draw_rect(dl, pill_r, th.hover_fill, 4.5, th.border, 1.0)
				}
				inner_w := max(0, a.w - a.pad_x * 2.0)
				if can_sel {
					if b0, b1, hx0, hx1, hit := words_run_selection_slice(Rect{a.vis_x + a.pad_x, cy, inner_w, line_h}, cy + scroll_off, a.text, a.size_pt, .Mono, sel, run_rtl, base_rtl); hit {
						sx_l := (b0 == 0 && !run_rtl) || (b1 == len(a.text) && run_rtl) ? a.vis_x : hx0
						sx_r := (b1 == len(a.text) && !run_rtl) || (b0 == 0 && run_rtl) ? (a.vis_x + a.w) : hx1
						if !line_has_sel {
							line_sel_x0, line_sel_x1, line_has_sel = sx_l, sx_r, true
						} else {
							line_sel_x0 = min(line_sel_x0, sx_l)
							line_sel_x1 = max(line_sel_x1, sx_r)
						}
					}
				}
				draw_text_ellipsized(dl, a.draw_text, a.vis_x + a.pad_x, pill_r, inner_w, a.size_pt, a.is_link ? a.col : th.text, .Mono)
				if a.is_link {
					if typeset do draw_rect(dl, Rect{a.vis_x + a.pad_x, pill_r.y + pill_r.h - 2.0, max(0, min(measure_text(a.draw_text, a.size_pt, .Mono), inner_w)), 1.0}, Color{a.col.r, a.col.g, a.col.b, 0.35})
					words_record_link(wi, pill_r, a.url)
				}
				words_record_run(wi, Rect{a.vis_x + a.pad_x, cy, inner_w, line_h}, a.text, a.size_pt, .Mono, run_rtl, base_rtl, cont = a.cont)

			case .Command:
				in_r := Rect{a.vis_x + a.pad_x, cy, max(0, a.w - a.pad_x * 2.0), line_h}
				cmd_pill_draw(dl, Rect{a.vis_x, cy, a.w, line_h}, a.text, a.body_pt, a.col[3], th)
				if can_sel {
					if b0, b1, sx0, sx1, hit := words_run_selection_slice(in_r, cy + scroll_off, a.text, a.size_pt, a.style, sel, run_rtl, base_rtl); hit {
						hx0 := b0 == 0 ? a.vis_x : sx0 // a badge's ends go with its letters
						hx1 := b1 == len(a.text) ? a.vis_x + a.w : sx1
						if !line_has_sel {
							line_sel_x0, line_sel_x1, line_has_sel = hx0, hx1, true
						} else {
							line_sel_x0 = min(line_sel_x0, hx0)
							line_sel_x1 = max(line_sel_x1, hx1)
						}
					}
				}
				words_record_run(wi, in_r, a.text, a.size_pt, a.style, run_rtl, base_rtl)

			case .Space:
				tr_r := Rect{a.vis_x, cy, min(a.w, avail), line_h}
				if can_sel {
					if _, _, hx0, hx1, hit := words_run_selection_slice(tr_r, cy + scroll_off, a.text, a.size_pt, a.style, sel, run_rtl, base_rtl); hit {
						if !line_has_sel {
							line_sel_x0, line_sel_x1, line_has_sel = hx0, hx1, true
						} else {
							line_sel_x0 = min(line_sel_x0, hx0)
							line_sel_x1 = max(line_sel_x1, hx1)
						}
					}
				}
				if a.is_link {
					u_alpha: f32 = typeset ? 0.35 : 0.48
					u_y := typeset ? (cy + line_h - 2.0) : (cy + line_h - 3.0)
					draw_rect(dl, Rect{a.vis_x, u_y, min(a.w, avail), 1.0}, Color{a.col.r, a.col.g, a.col.b, u_alpha})
					words_record_link(wi, tr_r, a.url)
				}
				if a.is_strike {
					s_y := typeset ? (cy + line_h * 0.56) : (cy + line_h * 0.52)
					draw_rect(dl, Rect{a.vis_x, s_y, min(a.w, avail), 1.0}, typeset ? a.col : th.text_muted)
				}
				words_record_run(wi, tr_r, a.text, a.size_pt, a.style, run_rtl, base_rtl)

			case .Prose:
				tr_r := Rect{a.vis_x, cy, min(a.w + 2.0, avail + 2.0), line_h}
				if can_sel {
					if _, _, hx0, hx1, hit := words_run_selection_slice(Rect{a.vis_x, cy, min(a.w, avail), line_h}, cy + scroll_off, a.text, a.size_pt, a.style, sel, run_rtl, base_rtl); hit {
						if !line_has_sel {
							line_sel_x0, line_sel_x1, line_has_sel = hx0, hx1, true
						} else {
							line_sel_x0 = min(line_sel_x0, hx0)
							line_sel_x1 = max(line_sel_x1, hx1)
						}
					}
				}
				draw_text_ellipsized(dl, a.draw_text, a.vis_x, tr_r, avail + 2.0, a.size_pt, a.col, a.style)
				if a.is_link {
					u_alpha: f32 = typeset ? 0.35 : 0.48
					u_y := typeset ? (cy + line_h - 2.0) : (cy + line_h - 3.0)
					draw_rect(dl, Rect{a.vis_x, u_y, min(a.w, avail), 1.0}, Color{a.col.r, a.col.g, a.col.b, u_alpha})
					words_record_link(wi, tr_r, a.url)
				}
				if a.is_strike {
					s_y := typeset ? (cy + line_h * 0.56) : (cy + line_h * 0.52)
					draw_rect(dl, Rect{a.vis_x, s_y, min(a.w, avail), 1.0}, typeset ? a.col : th.text_muted)
				}
				words_record_run(wi, Rect{a.vis_x, cy, min(a.w, avail), line_h}, a.text, a.size_pt, a.style, run_rtl, base_rtl)
			}
		}

		if sel_slot >= 0 && line_has_sel {
			rw := max(2.0, line_sel_x1 - line_sel_x0)
			q := Quad{
				x = line_sel_x0, y = cy, w = rw, h = line_h,
				r = sel_col[0], g = sel_col[1], b = sel_col[2], a = sel_col[3],
				corner_radius = 2.0,
				kind = 0,
			}
			if dl.clip.w > 0 && dl.clip.h > 0 {
				if !(q.x + q.w < dl.clip.x || q.x > dl.clip.x + dl.clip.w ||
				     q.y + q.h < dl.clip.y || q.y > dl.clip.y + dl.clip.h) {
					q.clip_x = dl.clip.x
					q.clip_y = dl.clip.y
					q.clip_w = dl.clip.w
					q.clip_h = dl.clip.h
					dl.quads[sel_slot] = q
				}
			} else {
				dl.quads[sel_slot] = q
			}
		}

		clear(atoms)
	}

	for sp in spans {
		is_code := .Code in sp.flags
		is_kbd := .Kbd in sp.flags
		is_math := .Math in sp.flags
		is_fn := .Footnote in sp.flags
		is_link := .Link in sp.flags
		is_strike := .Strike in sp.flags
		fstyle := words_span_font(sp.flags, base_style)
		ts_cap := caption_pt > 0 ? caption_pt : max(11.0, size_pt - 1.0)
		in_heading := typeset && size_pt > ts_cap + 2.0
		fpt := is_code ? (typeset ? (in_heading ? math.round(size_pt * 0.875) : ts_cap) : max(11.0, size_pt - 1.0)) : size_pt
		link_url := sp.url
		if !is_link && is_code && (wi != nil || g_words_rest) {
			if u := file_ref_url(sp.text, true); len(u) > 0 {
				is_link = true
				link_url = u
			}
		}
		col := base_col
		if is_link do col = typeset ? th.text : theme_tok(th, .Link)
		else if is_strike do col = typeset ? base_col : th.text_muted

		if is_kbd {
			kpt := typeset ? (in_heading ? math.round(size_pt * 0.875) : ts_cap) : max(11.0, size_pt - 1.5)
			kstyle: Font_Style = typeset ? .Regular : .Medium
			tw := measure_text(sp.text, kpt, kstyle)
			pw := min(max_w, max(typeset ? 18.0 : 20.0, tw + (typeset ? 10.0 : 12.0)))
			if line_w > 0 && line_w + pw > max_w {
				flush_line(dl, &line_atoms, &vis_order, x, cy, max_w, eff_align_w, line_h, th, wi, sel, sel_col, can_sel, has_vclip, clip_y0, clip_y1, typeset, base_rtl, align_right, &used_w, row_start)
				line_w = 0
				row_start = .Wrap
				cy += line_h
				line_count += 1
			}
			append(&line_atoms, Bidi_Atom{
				flags     = sp.flags,
				link      = .Link in sp.flags ? sp.url : "",
				kind      = .Kbd,
				text      = sp.text,
				draw_text = sp.text,
				style     = kstyle,
				size_pt   = kpt,
				col       = th.text,
				w         = pw,
				advance   = pw + 2.0,
				bidi      = .LTR,
			})
			line_w += pw + 2.0
			after_break = false
			continue
		}

		if is_math {
			mpt := size_pt + 0.5
			mw, _, _, mroot := words_math_measure(sp.text, mpt)
			pw := min(max_w, mw + 4.0)
			if line_w > 0 && line_w + pw > max_w {
				flush_line(dl, &line_atoms, &vis_order, x, cy, max_w, eff_align_w, line_h, th, wi, sel, sel_col, can_sel, has_vclip, clip_y0, clip_y1, typeset, base_rtl, align_right, &used_w, row_start)
				line_w = 0
				row_start = .Wrap
				cy += line_h
				line_count += 1
			}
			append(&line_atoms, Bidi_Atom{
				flags     = sp.flags,
				link      = .Link in sp.flags ? sp.url : "",
				kind      = .Math,
				text      = sp.text,
				draw_text = sp.text,
				style     = .Italic,
				size_pt   = mpt,
				col       = th.text,
				w         = pw,
				advance   = pw + 1.0,
				bidi      = .LTR,
				math_root = mroot,
			})
			line_w += pw + 1.0
			after_break = false
			continue
		}

		if is_fn {
			fn_pt := max(9.5, size_pt - 3.5)
			tw := measure_text(sp.text, fn_pt, .Medium)
			pw := max(14.0, tw + 8.0)
			if line_w > 0 && line_w + pw > max_w {
				flush_line(dl, &line_atoms, &vis_order, x, cy, max_w, eff_align_w, line_h, th, wi, sel, sel_col, can_sel, has_vclip, clip_y0, clip_y1, typeset, base_rtl, align_right, &used_w, row_start)
				line_w = 0
				row_start = .Wrap
				cy += line_h
				line_count += 1
			}
			append(&line_atoms, Bidi_Atom{
				flags     = sp.flags,
				link      = .Link in sp.flags ? sp.url : "",
				kind      = .Footnote,
				text      = sp.text,
				draw_text = sp.text,
				style     = .Medium,
				size_pt   = fn_pt,
				col       = theme_tok(th, .Link),
				w         = pw,
				advance   = pw + 2.0,
				bidi      = .LTR,
			})
			line_w += pw + 2.0
			after_break = false
			continue
		}

		if is_code {
			tw := measure_text(sp.text, fpt, .Mono)
			pad_x: f32 = typeset ? max(3.0, math.round(fpt * 0.3)) : 3.5
			pw := min(max_w, tw + pad_x * 2.0)
			if line_w > 0 && line_w + pw > max_w {
				flush_line(dl, &line_atoms, &vis_order, x, cy, max_w, eff_align_w, line_h, th, wi, sel, sel_col, can_sel, has_vclip, clip_y0, clip_y1, typeset, base_rtl, align_right, &used_w, row_start)
				line_w = 0
				row_start = .Wrap
				cy += line_h
				line_count += 1
			}
			code_dir: Bidi_Kind = words_text_is_rtl(sp.text, false) ? .RTL : .LTR
			rest := sp.text
			for cont := false; len(rest) > 0; cont = true {
				if cont {
					flush_line(dl, &line_atoms, &vis_order, x, cy, max_w, eff_align_w, line_h, th, wi, sel, sel_col, can_sel, has_vclip, clip_y0, clip_y1, typeset, base_rtl, align_right, &used_w, row_start)
					line_w = 0
					row_start = .Wrap
					cy += line_h
					line_count += 1
				}
				end, vis := words_code_piece(rest, max_w - pad_x * 2.0, fpt) // words_md.odin
				if vis < len(sp.text) do pw = min(max_w, measure_text(rest[:vis], fpt, .Mono) + pad_x * 2.0)
				append(&line_atoms, Bidi_Atom{
					flags     = sp.flags,
					link      = .Link in sp.flags ? sp.url : "",
					kind      = .Code,
					text      = rest[:end],
					draw_text = rest[:vis],
					url       = link_url,
					style     = .Mono,
					size_pt   = fpt,
					col       = col,
					w         = pw,
					advance   = pw,
					pad_x     = pad_x,
					is_link   = is_link,
					cont      = cont,
					bidi      = code_dir,
				})
				line_w += pw
				rest = rest[end:]
			}
			after_break = false
			continue
		}

		// Prose tokens
		rem := sp.text
		for len(rem) > 0 {
			if rem[0] == '\n' || rem[0] == '\r' {
				rem = rem[(rem[0] == '\r' && len(rem) > 1 && rem[1] == '\n') ? 2 : 1:]
				flush_line(dl, &line_atoms, &vis_order, x, cy, max_w, eff_align_w, line_h, th, wi, sel, sel_col, can_sel, has_vclip, clip_y0, clip_y1, typeset, base_rtl, align_right, &used_w, row_start)
				line_w = 0
				row_start = .Same
				cy += line_h
				line_count += 1
				after_break = true
				continue
			}

			end := 0
			is_ws := rem[0] == ' ' || rem[0] == '\t'
			if is_ws {
				for end < len(rem) && (rem[end] == ' ' || rem[end] == '\t') do end += 1
			} else {
				for end < len(rem) && rem[end] != ' ' && rem[end] != '\t' && rem[end] != '\n' && rem[end] != '\r' do end += 1
			}
			tok := rem[:end]
			rem = rem[end:]

			if is_ws && line_w == 0 && !after_break do continue
			if !is_ws do after_break = false

			if is_ws {
				sw := measure_text(tok, fpt, fstyle)
				append(&line_atoms, Bidi_Atom{
					flags     = sp.flags,
					link      = .Link in sp.flags ? sp.url : "",
					kind      = .Space,
					text      = tok,
					draw_text = tok,
					url       = link_url,
					style     = fstyle,
					size_pt   = fpt,
					col       = col,
					w         = sw,
					advance   = sw,
					is_link   = is_link,
					is_strike = is_strike,
					bidi      = .Neutral,
				})
				line_w += sw
				continue
			}

			clear(&word_atoms)
			tmpl := Bidi_Atom{
				flags     = sp.flags,
				link      = .Link in sp.flags ? sp.url : "",
				kind      = .Prose,
				url       = link_url,
				style     = fstyle,
				size_pt   = fpt,
				col       = col,
				is_link   = is_link,
				is_strike = is_strike,
			}
			ww: f32
			if words_is_cmd(tok, sp.flags) {
				ww = min(max_w, cmd_pill_w(tok, fpt))
				append(&word_atoms, Bidi_Atom{flags = sp.flags, kind = .Command, text = tok, draw_text = tok, style = CMD_PILL_STYLE, size_pt = mention_pill_font_pt(fpt), col = col, w = ww, advance = ww, pad_x = CMD_PILL_PAD_X, body_pt = fpt, bidi = .LTR})
			} else {
				ww = bidi_split_word(tok, tmpl, wi != nil && !is_link, typeset, th, &word_atoms)
			}
			if line_w > 0 && line_w + ww > max_w {
				flush_line(dl, &line_atoms, &vis_order, x, cy, max_w, eff_align_w, line_h, th, wi, sel, sel_col, can_sel, has_vclip, clip_y0, clip_y1, typeset, base_rtl, align_right, &used_w, row_start)
				line_w = 0
				row_start = .Wrap
				cy += line_h
				line_count += 1
			}
			append(&line_atoms, ..word_atoms[:])
			line_w += ww
		}
	}

	flush_line(dl, &line_atoms, &vis_order, x, cy, max_w, eff_align_w, line_h, th, wi, sel, sel_col, can_sel, has_vclip, clip_y0, clip_y1, typeset, base_rtl, align_right, &used_w, row_start)
	return f32(line_count) * line_h
}
