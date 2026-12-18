package diri

import "core:hash/xxhash"
import "core:strings"
import "core:testing"

// ── Long replies, piece by piece ─────────────────────────────────────────────
// A reply is drawn from its Markdown on every frame. For a long one that is still streaming, each
// frame parsed, wrapped and drew all of it twice (its height, then its text) to show the last
// screenful: 3.3 ms a frame at 89 KB. Text above the last paragraph no longer changes, so a long
// reply is cut at blank lines where a new block starts, and each piece keeps its height. A piece
// outside the visible area costs a hash instead of a layout. Short replies are one piece: opening a
// chat measures all of them and then draws the last few, not all of them again.

WORDS_SEGMENT_MIN :: 2048 // shorter text is laid out whole, and no piece is shorter

@(private = "file")
Words_Seg_H :: struct {
	key: u64,
	h:   f32,
}
@(private = "file")
WORDS_SEG_SLOTS :: 16384 // 256 KB
@(private = "file", thread_local)
g_words_seg_h: []Words_Seg_H // thread_local: tests lay out text on several threads

@(private = "file")
WORDS_PLAN_SLOTS    :: 4
@(private = "file")
WORDS_PLAN_MAX_SEGS :: 512

// Caches segment cut offsets and per-segment content hashes for large static replies so
// 120 Hz scrolling/reopening does not re-scan every line or re-hash 100+ KB on every frame.
@(private = "file")
Words_Seg_Plan :: struct {
	doc_hash: u64,
	doc_len:  int,
	count:    int,
	ends:     [WORDS_PLAN_MAX_SEGS]u32,
	hashes:   [WORDS_PLAN_MAX_SEGS]u64,
	has_img:  [WORDS_PLAN_MAX_SEGS]bool,
}

@(private = "file", thread_local)
g_words_plans: [WORDS_PLAN_SLOTS]Words_Seg_Plan
@(private = "file", thread_local)
g_words_plan_next: int

// Where the first piece of `src` ends: the start of a line that opens a new block after a blank
// line, outside code fences and $$ blocks. len(src) when there is none.
words_segment_end :: proc(src: string, min_len := WORDS_SEGMENT_MIN) -> int {
	fence_ch: u8
	fence_len := 0
	math_close := ""
	blank := false
	i := 0
	for i < len(src) {
		ls := i
		nl := strings.index_byte(src[i:], '\n')
		le := nl < 0 ? len(src) : i + nl
		i = nl < 0 ? len(src) : le + 1
		line := strings.trim_space(src[ls:le])
		if len(math_close) > 0 {
			if strings.has_suffix(line, math_close) do math_close = ""
			blank = false
			continue
		}
		if fence_len > 0 {
			if n := words_fence_run(line); n >= fence_len && line[0] == fence_ch && n == len(line) do fence_len = 0
			blank = false
			continue
		}
		if len(line) == 0 {blank = true; continue}
		if blank && ls >= min_len && words_opens_block(src[ls]) do return ls
		blank = false
		if n := words_fence_run(line); n >= 3 && (line[0] == '~' || strings.index_byte(line[n:], '`') < 0) {
			fence_ch, fence_len = line[0], n
		} else if strings.has_prefix(line, "$$") || strings.has_prefix(line, "\\[") {
			close := line[0] == '$' ? "$$" : "\\]"
			rest := strings.trim_space(line[2:])
			if !(len(rest) > 0 && strings.has_suffix(rest, close)) do math_close = close
		}
	}
	return len(src)
}

@(private = "file")
words_fence_run :: proc(line: string) -> int {
	if len(line) == 0 || (line[0] != '`' && line[0] != '~') do return 0
	n := 0
	for n < len(line) && line[n] == line[0] do n += 1
	return n
}

// Lines whose spacing doesn't depend on the block before them: text, headings, code and tables.
// Lists and quotes close up against a list or quote above, so they never start a piece.
@(private = "file")
words_opens_block :: proc(c: u8) -> bool {
	switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', '#', '`', '|', 0x80 ..= 0xFF: return true
	}
	return false
}

words_layout_or_draw_metal :: proc(
	dl: ^Draw_List, // nil = measure only
	raw_src: string,
	streaming: bool,
	x, start_y, w: f32,
	sm: Size_Metrics,
	th: ^Theme,
	copied: bool,
	copy_lbl, copied_lbl: string,
	mx, my: f32,
	blocked: bool,
	wi: ^Words_Interact = nil,
	sel: ^Words_Selection = nil,
	wide: Words_Wide = {}, // words_table_scroll.odin: room a wide table may take past `w`
) -> f32 {
	raw_src := raw_src
	if privacy_mode_active() do raw_src = privacy_redact_text(raw_src, context.temp_allocator)
	_, _, _, _, selecting := words_selection_bounds(sel)
	culled := dl != nil && !selecting && dl.clip.w > 0 && dl.clip.h > 0
	if g_words_seg_h == nil do g_words_seg_h = make([]Words_Seg_H, WORDS_SEG_SLOTS)

	doc_rtl := words_doc_is_rtl(raw_src)
	doc_rtl_i8: i8 = doc_rtl ? 1 : 0
	base_seed := u64(transmute(u32)w) ~ u64(transmute(u32)sm.body_pt) << 20 ~ u64(transmute(u32)sm.code_pt) << 32 ~ (visual_state_rev() << 7) ~ (u64(g_code_font_gen) << 44) ~ (doc_rtl ? (u64(1) << 62) : 0)
	base_seed ~= g_code_wrap_text ~ code_wrap_rev() * 0xC2B2AE3D27D4EB4F // which blocks wrap (words_code.odin)

	// Fast path for large non-streaming replies: reuse cached segment cuts + content hashes.
	if !streaming && len(raw_src) >= WORDS_SEGMENT_MIN * 2 {
		doc_hash := xxhash.XXH3_64(transmute([]u8)raw_src) | 1
		plan: ^Words_Seg_Plan
		for i in 0 ..< WORDS_PLAN_SLOTS {
			if g_words_plans[i].doc_hash == doc_hash && g_words_plans[i].doc_len == len(raw_src) {
				plan = &g_words_plans[i]
				break
			}
		}
		if plan == nil {
			slot := g_words_plan_next % WORDS_PLAN_SLOTS
			cand := &g_words_plans[slot]
			cand.doc_hash = 0
			cand.doc_len = 0
			cand.count = 0
			fit := true
			for pos := 0; pos < len(raw_src); {
				if cand.count >= WORDS_PLAN_MAX_SEGS {
					fit = false
					break
				}
				end := pos + words_segment_end(raw_src[pos:])
				seg := raw_src[pos:end]
				ci := cand.count
				cand.ends[ci] = u32(end)
				cand.has_img[ci] = strings.contains(seg, "![")
				cand.hashes[ci] = cand.has_img[ci] ? 0 : xxhash.XXH3_64(transmute([]u8)seg)
				cand.count += 1
				pos = end
			}
			if fit && cand.count > 0 {
				cand.doc_hash = doc_hash
				cand.doc_len = len(raw_src)
				g_words_plan_next += 1
				plan = cand
			}
		}
		if plan != nil {
			y := start_y
			pos := 0
			for si in 0 ..< plan.count {
				end := int(plan.ends[si])
				first := si == 0
				key := u64(0)
				if !plan.has_img[si] {
					seed := base_seed ~ (first ? 1 << 63 : 0) ~ u64(pos) * 0x9E3779B97F4A7C15
					key = xxhash.XXH64_hash(plan.hashes[si] ~ xxhash.XXH64_hash(seed)) | 1
				}
				e := &g_words_seg_h[key % WORDS_SEG_SLOTS]
				known := key != 0 && e.key == key
				if known && (dl == nil || (culled && (y > dl.clip.y + dl.clip.h || y + e.h < dl.clip.y))) {
					y += e.h
					pos = end
					continue
				}
				seg_dl := dl
				if culled && y > dl.clip.y + dl.clip.h {
					seg_dl = nil
				}
				if seg_dl != nil && wi != nil && wi.seg_count < WORDS_MAX_SEGS {
					wi.segs[wi.seg_count] = Words_Seg_Mark{run = wi.run_count, pos = pos}
					wi.seg_count += 1
				}
				h := words_layout_or_draw_whole(seg_dl, raw_src[pos:end], false, x, y, w, sm, th, copied, copy_lbl, copied_lbl, mx, my, blocked, wi, sel, first, nil, wide, doc_rtl_i8, pos)
				if key != 0 do e^ = {key, h}
				y += h
				pos = end
			}
			return y - start_y
		}
	}

	y := start_y
	for pos := 0; pos < len(raw_src); {
		end := len(raw_src) < WORDS_SEGMENT_MIN * 2 ? len(raw_src) : pos + words_segment_end(raw_src[pos:])
		src := raw_src[pos:end]
		first, last := pos == 0, end == len(raw_src)
		src_pos := pos
		pos = end
		key := u64(0) // 0 = don't keep: an image's height changes when it loads, the live tail always does
		if !(streaming && last) && !strings.contains(src, "![") {
			seed := base_seed ~ (first ? 1 << 63 : 0) ~ u64(src_pos) * 0x9E3779B97F4A7C15
			key = xxhash.XXH3_64_with_seed(transmute([]u8)src, xxhash.XXH64_hash(seed)) | 1
		}
		e := &g_words_seg_h[key % WORDS_SEG_SLOTS]
		known := key != 0 && e.key == key
		if known && (dl == nil || (culled && (y > dl.clip.y + dl.clip.h || y + e.h < dl.clip.y))) {
			y += e.h
			continue
		}
		seg_dl := dl
		if culled && y > dl.clip.y + dl.clip.h {
			seg_dl = nil // already past the bottom of the viewport: measure-only and cache height
		}
		if seg_dl != nil && wi != nil && wi.seg_count < WORDS_MAX_SEGS {
			wi.segs[wi.seg_count] = Words_Seg_Mark{run = wi.run_count, pos = src_pos}
			wi.seg_count += 1
		}
		h := words_layout_or_draw_whole(seg_dl, src, streaming && last, x, y, w, sm, th, copied, copy_lbl, copied_lbl, mx, my, blocked, wi, sel, first, nil, wide, doc_rtl_i8, src_pos)
		if key != 0 do e^ = {key, h}
		y += h
	}
	return y - start_y
}

@(private = "file")
SEG_DOC :: "# Title\n\nIntro with **bold** and `code`.\n\n- one\n\n- two\n\n  more of two\n\n> quote\n\n> again\n\n## Part\n\nText.\n\n```odin\na := 1\n\nb := 2\n\n## not a heading\n```\n\n$$\nx = 1\n\ny = 2\n$$\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\n1. first\n\n2. second\n\nLast words, \"quoted\".\n\n"

@(test)
test_words_segments_match_whole_layout :: proc(t: ^testing.T) {
	th := theme_dark()
	sm := size_metrics(.Default)
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	for _ in 0 ..< 12 do strings.write_string(&sb, SEG_DOC)
	doc := strings.to_string(sb)
	quads := make([]Quad, 20000)
	defer delete(quads)
	pieces := 0
	for pos := 0; pos < len(doc); pieces += 1 do pos += words_segment_end(doc[pos:])
	testing.expect(t, pieces > 1, "cut into pieces")
	for cut := len(doc); cut > WORDS_SEGMENT_MIN * 2; cut -= 37 {
		src := doc[:cut]
		whole := words_layout_or_draw_whole(nil, src, true, 0, 0, 600, sm, &th, false, "", "", -1, -1, true)
		for _ in 0 ..< 2 { // first with nothing kept, then from the kept heights
			testing.expectf(t, abs(words_layout_or_draw_metal(nil, src, true, 0, 0, 600, sm, &th, false, "", "", -1, -1, true) - whole) < 0.05, "height at %d bytes", cut)
		}
	}
	// Scrolled to the middle: the same visible pixels, and less drawn.
	draw :: proc(quads: []Quad, doc: string, sm: Size_Metrics, th: ^Theme, whole: bool) -> Draw_List {
		dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = Rect{0, 0, 600, 400}}
		p := whole ? words_layout_or_draw_whole_plain : words_layout_or_draw_metal
		_ = p(&dl, doc, false, 0, -900, 600, sm, th, false, "Copy", "Copied", -1, -1, true, nil, nil)
		return dl
	}
	a := draw(quads[:10000], doc, sm, &th, true)
	b := draw(quads[10000:], doc, sm, &th, false)
	// Boxes, bullets and rules only: glyph quads depend on the atlas and scale other tests change.
	seen :: proc(dl: Draw_List) -> (n: int, sum: f64) {
		for q in dl.quads[:dl.count] {
			if q.kind == 1 || q.w <= 0 || q.y + q.h < dl.clip.y || q.y > dl.clip.y + dl.clip.h do continue
			n += 1
			sum += f64(q.x) * 3 + f64(q.y) * 7 + f64(q.w) + f64(q.h)
		}
		return
	}
	an, as := seen(a)
	bn, bs := seen(b)
	testing.expect_value(t, bn, an)
	testing.expect(t, abs(as - bs) < 1.0, "same quads")
}

@(private = "file")
words_layout_or_draw_whole_plain :: proc(dl: ^Draw_List, raw_src: string, streaming: bool, x, start_y, w: f32, sm: Size_Metrics, th: ^Theme, copied: bool, copy_lbl, copied_lbl: string, mx, my: f32, blocked: bool, wi: ^Words_Interact, sel: ^Words_Selection, wide: Words_Wide = {}) -> f32 {
	return words_layout_or_draw_whole(dl, raw_src, streaming, x, start_y, w, sm, th, copied, copy_lbl, copied_lbl, mx, my, blocked, wi, sel, true, nil, wide)
}
