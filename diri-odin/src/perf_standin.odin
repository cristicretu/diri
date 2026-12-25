package diri

import "core:math/rand"
import "core:strings"
import "core:unicode/utf8"

// ── Stand-in text for performance snapshots ──────────────────────────────────
// A snapshot (perf_recorder.odin) replays a late frame, and that needs the shape of a chat, not its
// words. Every letter and digit is replaced, in place, by another of its own script and byte length.
// The stand-ins are drawn at random and never depend on what they replace: what is left of the
// original is its shape. That is how long each word is, its capitals, punctuation, symbols, line
// breaks and Markdown, plus the few fixed words below that decide how a block is drawn.

Standin_Kind :: enum u8 {
	Text, // Markdown or a plain line
	Path, // as Text, but an image's or PDF's file ending stays: it decides how the attachment is drawn
}

@(private = "file")
Standin_Block :: enum u8 {
	None,
	Code,
	Diff,
	Math,
	Visual,
}

@(private = "file")
Standin :: struct {
	rng:   u64,
	buf:   []u8,
	block: Standin_Block,
	fence: u8, // the open fence's ` or ~, and how many
	ticks: int,
	math:  bool, // between $$ and $$, or \[ and \]
}

// Real chats repeat their words, and each new one has to be measured (width_warm.odin). Drawing from
// this many stand-ins per length, the first ones far more often, gives a chat as many different words
// as it had: 0.98 times in the middle one of the real chats this was fitted to.
@(private = "file")
standin_words :: proc(letters: int) -> int {
	return letters <= 3 ? 20 : letters <= 6 ? 80 : 200
}

@(private = "file")
standin_next :: proc(s: ^Standin) -> u64 { // splitmix64
	s.rng += 0x9E3779B97F4A7C15
	return standin_mix(s.rng)
}

@(private = "file")
standin_mix :: proc(v: u64) -> u64 {
	z := v
	z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
	z = (z ~ (z >> 27)) * 0x94D049BB133111EB
	return z ~ (z >> 31)
}

// 0 ..< n, low numbers more often.
@(private = "file")
standin_skew :: proc(s: ^Standin, n: int) -> int {
	u := f64(standin_next(s) >> 11) / f64(1 << 53)
	return min(int(u * u * u * f64(n)), n - 1)
}

@(private = "file")
standin_pick :: proc(s: ^Standin, lo, hi: rune) -> rune {
	return lo + rune(standin_next(s) % u64(hi - lo + 1))
}

// As often as in English, so that lines come out about as wide.
@(private = "file", rodata)
STANDIN_LETTERS := "eeeeeeeeeeeetttttttttaaaaaaaaoooooooiiiiiiinnnnnnnsssssshhhhhhrrrrrrddddllllcccuuummmwwffggyyppbbvkjxqz"

@(private = "file", rodata)
STANDIN_ACCENTS := [6]rune{0xE9, 0xE8, 0xE0, 0xE1, 0xFC, 0xF1} // é è à á ü ñ
@(private = "file", rodata)
STANDIN_INDIC := [4]rune{0x15, 0x28, 0x2E, 0x30} // ka na ma ra, at the same place in each block

standin_text :: proc(buf: []u8, kind: Standin_Kind = .Text) {
	s := Standin{rng = rand.uint64(), buf = buf}
	end := len(buf)
	if kind == .Path {
		if dot := strings.last_index_byte(string(buf), '.'); dot >= 0 {
			switch strings.to_lower(string(buf[dot + 1:]), context.temp_allocator) {
			case "png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "tiff", "svg", "pdf": end = dot
			}
		}
	}
	for at := 0; at < end; {
		nl := strings.index_byte(string(buf[at:end]), '\n')
		stop := nl < 0 ? end : at + nl
		standin_line(&s, at, stop)
		at = stop + 1
	}
}

@(private = "file")
standin_line :: proc(s: ^Standin, from, to: int) {
	line := string(s.buf[from:to])
	trimmed := strings.trim_space(line)
	if len(trimmed) >= 3 && (trimmed[0] == '`' || trimmed[0] == '~') {
		ch := trimmed[0]
		n := 0
		for n < len(trimmed) && trimmed[n] == ch do n += 1
		info := strings.trim_space(trimmed[n:])
		if s.block == .None {
			if n >= 3 && (ch == '~' || strings.index_byte(info, '`') < 0) {
				lang := info
				if sp := strings.index_byte(lang, ' '); sp >= 0 do lang = lang[:sp]
				keep: bool
				s.block, keep = standin_fence(lang)
				s.fence = ch
				s.ticks = n
				rest := from + strings.index(line, trimmed) + n
				if keep do rest += strings.index(string(s.buf[rest:to]), lang) + len(lang)
				standin_span(s, rest, to, false)
				return
			}
		} else if ch == s.fence && n >= s.ticks && len(info) == 0 {
			s.block = .None
			return
		}
	}
	math := s.block == .Math || s.math
	if s.block == .None {
		opens := strings.has_prefix(trimmed, "$$") || strings.has_prefix(trimmed, "\\[")
		if s.math {
			if strings.has_suffix(trimmed, "$$") || strings.has_suffix(trimmed, "\\]") do s.math = false
		} else if opens {
			math = true
			s.math = len(trimmed) < 4 || !(strings.has_suffix(trimmed, "$$") || strings.has_suffix(trimmed, "\\]"))
		} else {
			math = strings.index_byte(line, '$') >= 0 || strings.contains(line, "\\(")
		}
	}
	standin_span(s, from, to, math)
}

// What the fence holds, and whether its name is one Diri knows and may stay.
@(private = "file")
standin_fence :: proc(lang: string) -> (block: Standin_Block, keep: bool) {
	switch lang {
	case "latex", "math", "tex":     return .Math, true
	case "visual", "diri-visual":    return .Visual, true
	case "mermaid", "text", "txt":   return .Code, true
	case "diff", "patch", "udiff":   return .Diff, true
	}
	// Letters only: "ts:src/a.ts" and "ts,title=x" say more than the language.
	for i in 0 ..< len(lang) {
		c := lang[i] | 0x20
		if c < 'a' || c > 'z' do return .Code, false
	}
	return .Code, syn_lang_from_fence(lang) != .None
}

@(private = "file")
standin_is_letter :: proc(c: u8) -> bool {
	return (c | 0x20) >= 'a' && (c | 0x20) <= 'z'
}

@(private = "file")
standin_is_digit :: proc(c: u8) -> bool {
	return c >= '0' && c <= '9'
}

@(private = "file")
standin_span :: proc(s: ^Standin, from, to: int, math: bool) {
	b := s.buf
	flag := 0 // regional indicators so far: they pair up into flags
	host := false
	for i := from; i < to; {
		c := b[i]
		if standin_is_letter(c) {
			e := i + 1
			for e < to && standin_is_letter(b[e]) do e += 1
			if keep := standin_keep(s, from, i, e, to, math); keep > 0 {
				host = strings.has_prefix(string(b[e:to]), "://")
				i = host ? e + 3 : i + keep
				continue
			}
			standin_word(s, b[i:e])
			i = e
			continue
		}
		if c < utf8.RUNE_SELF {
			if standin_is_digit(c) {
				b[i] = '0' + u8(standin_next(s) % 10)
			} else if host && c == '.' {
				b[i] = '-' // no stand-in address may lead anywhere
			} else if c != '-' && c != '_' && c != '@' && c != ':' {
				host = false
			}
			i += 1
			continue
		}
		host = false
		r, n := utf8.decode_rune(b[i:to])
		if r == utf8.RUNE_ERROR && n <= 1 {
			b[i] = '?'
			i += 1
			continue
		}
		next, _ := utf8.decode_rune(b[i + n:to])
		prev, _ := utf8.decode_last_rune(b[from:i])
		out := standin_rune(s, r, prev, next, &flag)
		enc, m := utf8.encode_rune(out)
		if m == n do copy(b[i:i + n], enc[:n])
		else do for k in 0 ..< n do b[i + k] = '?'
		i += n
	}
}

// How many bytes from `a` stay as they are: a few fixed words the drawing depends on, and only where
// they have that meaning.
@(private = "file")
standin_keep :: proc(s: ^Standin, line, a, e, to: int, math: bool) -> int {
	b := s.buf
	w := string(b[a:e])
	rest := string(b[e:to])
	prev := a > line ? b[a - 1] : 0
	n := e - a
	if strings.has_prefix(rest, "://") && (w == "http" || w == "https" || w == "file") do return n
	if s.block == .None {
		if n == 1 && w[0] | 0x20 == 'x' && prev == '[' && len(rest) > 0 && rest[0] == ']' do return n // a ticked box
		if prev == '[' && (w == "Image" || w == "File") && len(rest) > 0 && rest[0] == ' ' { // inline_images.odin
			k := 1
			for k < len(rest) && standin_is_digit(rest[k]) do k += 1
			if k > 1 && k < 8 && k < len(rest) && rest[k] == ']' do return n + k
		}
	}
	if s.block == .Diff && a == line && strings.has_prefix(rest, " --git ") && w == "diff" do return n + len(" --git")
	if math && prev == '\\' {
		if _, _, _, ok := math_lookup_cmd(w); ok do return n
		switch w {
		case "frac", "dfrac", "tfrac", "sqrt", "left", "right", "big", "Big", "bigg", "text", "mathrm", "operatorname", "mathbf", "mathbb", "displaystyle", "textstyle":
			return n
		}
	}
	if (s.block != .None && s.block != .Visual) || n > 8 do return 0
	tag := prev == '<' || (prev == '/' && a - 2 >= line && b[a - 2] == '<')
	if !tag && (s.block != .Visual || len(rest) == 0 || rest[0] != '=') do return 0
	low := strings.to_lower(w, context.temp_allocator)
	if tag {
		switch low {
		case "details", "summary", "kbd", "br": return n
		}
	}
	if s.block != .Visual do return 0
	if tag {
		switch low { // visual_parse.odin
		case "card", "metrics", "stat", "bars", "bar", "line", "series", "spark", "progress", "kv", "item", "steps", "step", "flow", "node", "edge", "compare", "diff", "callout":
			return n
		}
	} else if prev == ' ' || prev == '\t' || a == line {
		switch low {
		case "title", "label", "tone", "value", "unit", "max", "values", "subtitle", "x", "to", "text", "sub", "state", "right", "left", "labels", "key", "id", "from", "detail", "delta", "before", "after":
			return n
		}
	}
	return 0
}

@(private = "file")
standin_word :: proc(s: ^Standin, w: []u8) {
	seed := standin_next(s) // a run too long to be a word is not repeated
	if len(w) <= 24 do seed = u64(len(w)) << 32 | u64(standin_skew(s, standin_words(len(w))))
	for &c, i in w {
		if i & 7 == 0 do seed = standin_mix(seed + 0x9E3779B97F4A7C15)
		l := STANDIN_LETTERS[int((seed >> (uint(i & 7) * 8)) & 0xff) * len(STANDIN_LETTERS) >> 8]
		c = c & 0x20 == 0 ? l - 32 : l // capitals stay capitals
	}
}

// A stand-in for one character outside ASCII, in the same script and as many bytes long.
@(private = "file")
standin_rune :: proc(s: ^Standin, r, prev, next: rune, flag: ^int) -> rune {
	ZWJ :: 0x200D
	switch r {
	case 0x80 ..= 0xBF, 0xD7, 0xF7: return r // « » · ° ©
	case 0xC0 ..= 0xDE:             return 0xC9 // É
	case 0xDF ..= 0xFF:             return STANDIN_ACCENTS[standin_next(s) % 6]
	case 0x100 ..= 0x24F:           return r & 1 == 0 ? 0x160 : 0x161 // Š š
	case 0x300 ..= 0x36F:           return 0x301
	case 0x370 ..= 0x3AB:           return standin_pick(s, 0x391, 0x3A1)
	case 0x3AC ..= 0x3FF:           return standin_pick(s, 0x3B1, 0x3C9)
	case 0x400 ..= 0x42F:           return standin_pick(s, 0x410, 0x42F)
	case 0x430 ..= 0x45F:           return standin_pick(s, 0x430, 0x44F)
	case 0x460 ..= 0x52F:           return standin_pick(s, 0x430, 0x44F)
	case 0x530 ..= 0x58F:           return standin_pick(s, 0x561, 0x586)
	case 0x591 ..= 0x5C7:           return 0x5B4
	case 0x5D0 ..= 0x5EA:           return standin_pick(s, 0x5D0, 0x5EA)
	case 0x60C, 0x61B, 0x61F, 0x66A ..= 0x66D, 0x6D4: return r
	case 0x64B ..= 0x65F, 0x670:    return 0x64E
	case 0x660 ..= 0x669:           return standin_pick(s, 0x660, 0x669)
	case 0x6F0 ..= 0x6F9:           return standin_pick(s, 0x6F0, 0x6F9)
	case 0x600 ..= 0x6FF:           return standin_pick(s, 0x628, 0x63A)
	case 0x964, 0x965:              return r
	case 0x900 ..= 0xD7F: // the scripts of India: 128 to a block, each laid out alike
		base := r &~ 0x7F
		switch r & 0x7F {
		case 0x00 ..= 0x03, 0x3C, 0x41 ..= 0x4C: return base + 0x3E
		case 0x3E ..= 0x40:   return base + 0x3E
		case 0x4D:            return r // joins two letters
		case 0x66 ..= 0x6F:   return base + 0x66 + rune(standin_next(s) % 10)
		}
		return base + STANDIN_INDIC[standin_next(s) % 4]
	case 0xE31, 0xE34 ..= 0xE3A, 0xE47 ..= 0xE4E: return 0xE34
	case 0xE30, 0xE32, 0xE33, 0xE40 ..= 0xE46:    return 0xE32
	case 0xE50 ..= 0xE59:           return standin_pick(s, 0xE50, 0xE59)
	case 0xE00 ..= 0xE7F:           return standin_pick(s, 0xE01, 0xE2E)
	case 0xE80 ..= 0xEFF:           return 0xE81
	case 0xF00 ..= 0xFFF:           return 0xF40
	case 0x1000 ..= 0x109F:         return 0x1000
	case 0x10A0 ..= 0x10FF:         return standin_pick(s, 0x10D0, 0x10F0)
	case 0x1200 ..= 0x139F:         return 0x1200
	case 0x1780 ..= 0x17FF:         return 0x1780
	case 0x1E00 ..= 0x1EFF:         return r & 1 == 0 ? 0x1EA0 : 0x1EA1 // Vietnamese
	case 0x2070 ..= 0x209F:         return 0x2082 // ₂
	case 0x2103, 0x2116, 0x2122:    return r // ℃ № ™
	case 0x2100 ..= 0x214F:         return 0x2113 // ℓ: these spell words too
	case 0x2150 ..= 0x218F:         return 0x2153 // ⅓
	case 0x2460 ..= 0x24FF:         return 0x2460 // ①
	case 0x2800 ..= 0x28FF:         return standin_pick(s, 0x2801, 0x28FF) // braille
	case 0x2000 ..= 0x2BFF:         return r // punctuation, arrows, boxes, ✓
	case 0x3000 ..= 0x3040:         return r // 、。「」
	case 0x3041 ..= 0x309F:         return standin_pick(s, 0x304B, 0x3093)
	case 0x30FB ..= 0x30FE:         return r
	case 0x30A0 ..= 0x30FA, 0x31F0 ..= 0x31FF: return standin_pick(s, 0x30AB, 0x30F3)
	case 0x3200 ..= 0x33FF:         return 0x3231
	case 0x3400 ..= 0x9FFF, 0xF900 ..= 0xFAFF: return 0x4E00 + rune(standin_skew(s, 300)) * 7
	case 0xAC00 ..= 0xD7A3:         return 0xAC00 + rune(standin_skew(s, 300)) * 14
	case 0xFE00 ..= 0xFE4F:         return r // emoji style, upright punctuation
	case 0xFF10 ..= 0xFF19:         return standin_pick(s, 0xFF10, 0xFF19)
	case 0xFF21 ..= 0xFF3A:         return standin_pick(s, 0xFF21, 0xFF3A)
	case 0xFF41 ..= 0xFF5A:         return standin_pick(s, 0xFF41, 0xFF5A)
	case 0xFF66 ..= 0xFF9D:         return standin_pick(s, 0xFF71, 0xFF9D)
	case 0xFF00 ..= 0xFFEF:         return r
	case 0x1F1E6 ..= 0x1F1FF:
		flag^ += 1
		return flag^ & 1 == 1 ? 0x1F1FA : 0x1F1F8
	case 0x1F3FB ..= 0x1F3FF:       return 0x1F3FD
	case 0x1D400 ..= 0x1D7FF:       return 0x1D44E
	case 0x20000 ..= 0x3FFFF:       return 0x20000
	case 0x1F000 ..= 0x1FAFF:
		if next == ZWJ do return 0x1F469 // 👩‍💻: two joined into one
		if prev == ZWJ do return 0x1F4BB
		if next >= 0x1F3FB && next <= 0x1F3FF do return 0x1F44B
		return standin_pick(s, 0x1F600, 0x1F63F)
	}
	switch utf8.rune_size(r) {
	case 2: return 0xE9
	case 3: return 0x4E00
	}
	return 0x1F600
}
