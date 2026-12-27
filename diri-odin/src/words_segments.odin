package diri

import "base:runtime"
import "core:hash/xxhash"
import "core:strings"
import "core:testing"

// ── Long replies, piece by piece ─────────────────────────────────────────────
// A reply is drawn from its Markdown on every frame. For a long one that is still streaming, each
// frame parsed, wrapped and drew all of it twice (its height, then its text) to show the last
// screenful: 3.3 ms a frame at 89 KB. Text above the last paragraph no longer changes, so a long
// reply is cut at blank lines where a new block starts, and each piece keeps its height. An
// incremental per-document segment table keeps the frozen prefix breaks, heights, RTL flag, and
// cumulative Y offsets across streaming deltas (client.odin calls words_seg_note_append), so only
// the tail segment is re-scanned and visible segments are located by binary search in O(log N).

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
WORDS_DOC_CACHE_SLOTS :: 8

@(private = "file")
Words_Seg_Meta :: struct {
	start:   int,
	end:     int,
	y_off:   f32,
	h:       f32,
	has_img: bool,
	h_valid: bool,
}

@(private = "file")
Words_Doc_Segs :: struct {
	ptr:            rawptr,
	verified_len:   int,
	rescan_from:    int,
	rtl_scanned:    int,
	epoch:          u64,
	head_fp:        u64,
	mid_fp:         u64,
	tail_fp:        u64,
	w:              f32,
	body_pt:        f32,
	code_pt:        f32,
	wide_left:      f32,
	wide_right:     f32,
	vis_rev:        u64,
	code_font_gen:  u32,
	ui_font_gen:    u32,
	code_wrap_text: u64,
	code_wrap_rev:  u64,
	has_rtl_cand:   bool,
	doc_rtl:        bool,
	segs:           [dynamic]Words_Seg_Meta,
	valid_prefix_n: int,
	total_h:        f32,
	used:           u64,
}

@(private = "file", thread_local)
g_words_doc_segs: [WORDS_DOC_CACHE_SLOTS]Words_Doc_Segs
@(private = "file", thread_local)
g_words_doc_clock: u64

@(private = "file")
words_edge_fp :: proc(s: string) -> (head, mid, tail: u64) {
	if len(s) == 0 do return 0, 0, 0
	hn := min(32, len(s))
	head = text_hash(s[:hn])
	m0 := len(s) / 2
	m1 := min(len(s), m0 + hn)
	mid = text_hash(s[m0:m1])
	tail = text_hash(s[len(s) - hn:])
	return
}

// Called by client.odin when a streaming "delta" appends bytes to a message: preserves all frozen
// prefix segments (and their measured heights / cumulative Y offsets) in O(1) without rescanning.
words_seg_note_append :: proc(old_ptr: rawptr, old_len: int, new_ptr: rawptr, new_len: int) {
	if old_len <= 0 || new_len < old_len do return
	for &slot in g_words_doc_segs {
		if slot.used == 0 || slot.ptr != old_ptr || slot.verified_len != old_len || slot.epoch != g_msg_text_epoch do continue
		slot.ptr = new_ptr
		slot.verified_len = new_len
		if len(slot.segs) > 0 && slot.segs[len(slot.segs) - 1].end == old_len {
			last := pop(&slot.segs)
			slot.rescan_from = last.start
			if slot.valid_prefix_n > len(slot.segs) do slot.valid_prefix_n = len(slot.segs)
		}
	}
}

// O(1) cached RTL lookup for long replies already laid out in g_words_doc_segs.
words_doc_is_rtl_cached :: proc(raw_src: string) -> bool {
	if len(raw_src) < WORDS_SEGMENT_MIN * 2 || privacy_mode_active() {
		return words_doc_is_rtl(raw_src)
	}
	ptr := rawptr(raw_data(raw_src))
	hn := min(32, len(raw_src))
	head_fp := text_hash(raw_src[:hn])
	for &s in g_words_doc_segs {
		if s.used > 0 && s.ptr == ptr && s.verified_len == len(raw_src) && s.rtl_scanned == len(raw_src) && s.epoch == g_msg_text_epoch && s.head_fp == head_fp {
			return s.doc_rtl
		}
	}
	return words_doc_is_rtl(raw_src)
}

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
	if len(raw_src) == 0 do return 0
	raw_src := raw_src
	priv := privacy_mode_active()
	if priv do raw_src = privacy_redact_text(raw_src, context.temp_allocator)
	culled := dl != nil && dl.clip.w > 0 && dl.clip.h > 0
	if g_words_seg_h == nil do g_words_seg_h = make([]Words_Seg_H, WORDS_SEG_SLOTS)

	vis_rev := visual_state_rev()
	cw_rev := code_wrap_rev()
	cw_txt := g_code_wrap_text
	cfont_gen := g_code_font_gen
	ufont_gen := g_ui_font_gen
	seed_no_rtl := u64(transmute(u32)w) ~ u64(transmute(u32)sm.body_pt) << 20 ~ u64(transmute(u32)sm.code_pt) << 32 ~ (vis_rev << 7) ~ (u64(cfont_gen) << 44) ~ (u64(ufont_gen) << 52) ~ (u64(transmute(u32)wide.left) << 11) ~ (u64(transmute(u32)wide.right) << 27)
	seed_no_rtl ~= cw_txt ~ cw_rev * 0xC2B2AE3D27D4EB4F // which blocks wrap (words_code.odin)

	// Short texts are always a single segment; skip the incremental multi-segment table.
	if len(raw_src) < WORDS_SEGMENT_MIN * 2 {
		doc_rtl := words_doc_is_rtl(raw_src)
		doc_rtl_i8: i8 = doc_rtl ? 1 : 0
		seed_base := seed_no_rtl ~ (doc_rtl ? (u64(1) << 62) : 0)
		key := u64(0)
		if !streaming && !strings.contains(raw_src, "![") {
			seed := seed_base ~ (1 << 63)
			key = xxhash.XXH3_64_with_seed(transmute([]u8)raw_src, xxhash.XXH64_hash(seed)) | 1
		}
		e := &g_words_seg_h[key % WORDS_SEG_SLOTS]
		known := key != 0 && e.key == key
		if known && (dl == nil || (culled && (start_y > dl.clip.y + dl.clip.h || start_y + e.h < dl.clip.y))) {
			return e.h
		}
		if dl != nil && wi != nil && wi.seg_count < WORDS_MAX_SEGS {
			wi.segs[wi.seg_count] = Words_Seg_Mark{run = wi.run_count, pos = 0}
			wi.seg_count += 1
		}
		h := words_layout_or_draw_whole(dl, raw_src, streaming, x, start_y, w, sm, th, copied, copy_lbl, copied_lbl, mx, my, blocked, wi, sel, true, nil, wide, doc_rtl_i8, 0)
		if key != 0 do e^ = {key, h}
		return h
	}

	// Privacy mode allocates redacted text in context.temp_allocator; bypass pointer-keyed doc table.
	if priv {
		doc_rtl := words_doc_is_rtl(raw_src)
		doc_rtl_i8: i8 = doc_rtl ? 1 : 0
		seed_base := seed_no_rtl ~ (doc_rtl ? (u64(1) << 62) : 0)
		y := start_y
		for pos := 0; pos < len(raw_src); {
			end := pos + words_segment_end(raw_src[pos:])
			src := raw_src[pos:end]
			first, last := pos == 0, end == len(raw_src)
			src_pos := pos
			pos = end
			key := u64(0)
			if !(streaming && last) && !strings.contains(src, "![") {
				seed := seed_base ~ (first ? 1 << 63 : 0) ~ u64(src_pos) * 0x9E3779B97F4A7C15
				key = xxhash.XXH3_64_with_seed(transmute([]u8)src, xxhash.XXH64_hash(seed)) | 1
			}
			e := &g_words_seg_h[key % WORDS_SEG_SLOTS]
			known := key != 0 && e.key == key
			if known && (dl == nil || (culled && (y > dl.clip.y + dl.clip.h || y + e.h < dl.clip.y))) {
				y += e.h
				continue
			}
			seg_dl := (culled && y > dl.clip.y + dl.clip.h) ? nil : dl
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

	// Long texts (>= 4 KB): lookup or populate the incremental segment cache.
	ptr := rawptr(raw_data(raw_src))
	head_fp, mid_fp, tail_fp := words_edge_fp(raw_src)
	slot: ^Words_Doc_Segs
	lru := &g_words_doc_segs[0]
	for &s in g_words_doc_segs {
		if s.used < lru.used do lru = &s
		if s.used > 0 && s.ptr == ptr && s.verified_len == len(raw_src) && s.epoch == g_msg_text_epoch && s.head_fp == head_fp {
			if s.rescan_from < s.verified_len || (s.tail_fp == tail_fp && s.mid_fp == mid_fp) {
				slot = &s
				break
			}
		}
	}
	if slot == nil {
		slot = lru
		if slot.segs == nil do slot.segs = make([dynamic]Words_Seg_Meta, 0, 32, runtime.heap_allocator())
		clear(&slot.segs)
		slot.ptr = ptr
		slot.verified_len = len(raw_src)
		slot.rescan_from = 0
		slot.rtl_scanned = 0
		slot.epoch = g_msg_text_epoch
		slot.head_fp = head_fp
		slot.mid_fp = mid_fp
		slot.tail_fp = tail_fp
		slot.w = w
		slot.body_pt = sm.body_pt
		slot.code_pt = sm.code_pt
		slot.wide_left = wide.left
		slot.wide_right = wide.right
		slot.vis_rev = vis_rev
		slot.code_font_gen = cfont_gen
		slot.ui_font_gen = ufont_gen
		slot.code_wrap_text = cw_txt
		slot.code_wrap_rev = cw_rev
		slot.has_rtl_cand = false
		slot.doc_rtl = false
		slot.valid_prefix_n = 0
		slot.total_h = 0
	} else if slot.w != w || slot.body_pt != sm.body_pt || slot.code_pt != sm.code_pt || slot.wide_left != wide.left || slot.wide_right != wide.right || slot.vis_rev != vis_rev || slot.code_font_gen != cfont_gen || slot.ui_font_gen != ufont_gen || slot.code_wrap_text != cw_txt || slot.code_wrap_rev != cw_rev {
		for &sg in slot.segs do sg.h_valid = false
		slot.valid_prefix_n = 0
		slot.w = w
		slot.body_pt = sm.body_pt
		slot.code_pt = sm.code_pt
		slot.wide_left = wide.left
		slot.wide_right = wide.right
		slot.vis_rev = vis_rev
		slot.code_font_gen = cfont_gen
		slot.ui_font_gen = ufont_gen
		slot.code_wrap_text = cw_txt
		slot.code_wrap_rev = cw_rev
	}
	g_words_doc_clock += 1
	slot.used = g_words_doc_clock

	// Incrementally maintain document RTL detection: O(delta) for LTR streams instead of scanning 400 KB.
	if slot.rtl_scanned < len(raw_src) {
		prev_rtl := slot.doc_rtl
		if !slot.has_rtl_cand {
			if bidi_has_rtl_candidate(raw_src[slot.rtl_scanned:]) {
				slot.has_rtl_cand = true
				slot.doc_rtl = words_doc_is_rtl(raw_src)
			}
		} else {
			slot.doc_rtl = words_doc_is_rtl(raw_src)
		}
		slot.rtl_scanned = len(raw_src)
		if slot.doc_rtl != prev_rtl {
			for &sg in slot.segs do sg.h_valid = false
			slot.valid_prefix_n = 0
		}
	}
	doc_rtl := slot.doc_rtl
	doc_rtl_i8: i8 = doc_rtl ? 1 : 0
	seed_base := seed_no_rtl ~ (doc_rtl ? (u64(1) << 62) : 0)

	// Scan only the new tail from `slot.rescan_from` to `len(raw_src)`.
	if slot.rescan_from < len(raw_src) {
		y_acc: f32 = 0
		if n := len(slot.segs); n > 0 {
			prev := slot.segs[n - 1]
			y_acc = prev.y_off + prev.h
		}
		for pos := slot.rescan_from; pos < len(raw_src); {
			end := pos + words_segment_end(raw_src[pos:])
			src := raw_src[pos:end]
			append(&slot.segs, Words_Seg_Meta{
				start   = pos,
				end     = end,
				y_off   = y_acc,
				h       = 0,
				has_img = strings.contains(src, "!["),
				h_valid = false,
			})
			pos = end
		}
		slot.rescan_from = len(raw_src)
		slot.mid_fp = mid_fp
		slot.tail_fp = tail_fp
	}

	n_segs := len(slot.segs)
	if n_segs == 0 do return 0

	// Measure-only fast path: O(1) if all segments are valid & non-streaming, otherwise only
	// processes from `valid_prefix_n` onward.
	if dl == nil {
		if slot.valid_prefix_n == n_segs && !streaming {
			return slot.total_h
		}
		start_i := streaming ? min(slot.valid_prefix_n, n_segs - 1) : slot.valid_prefix_n
		if streaming && slot.valid_prefix_n >= n_segs do slot.valid_prefix_n = n_segs - 1
		y: f32 = start_i > 0 ? (slot.segs[start_i - 1].y_off + slot.segs[start_i - 1].h) : 0
		for i in start_i ..< n_segs {
			sg := &slot.segs[i]
			sg.y_off = y
			first, last := i == 0, i == n_segs - 1
			if sg.h_valid && !sg.has_img && !(streaming && last) {
				y += sg.h
				continue
			}
			src := raw_src[sg.start:sg.end]
			key := u64(0)
			if !(streaming && last) && !sg.has_img {
				seed := seed_base ~ (first ? 1 << 63 : 0) ~ u64(sg.start) * 0x9E3779B97F4A7C15
				key = xxhash.XXH3_64_with_seed(transmute([]u8)src, xxhash.XXH64_hash(seed)) | 1
			}
			e := &g_words_seg_h[key % WORDS_SEG_SLOTS]
			if key != 0 && e.key == key {
				sg.h = e.h
				sg.h_valid = true
				y += e.h
				continue
			}
			h := words_layout_or_draw_whole(nil, src, streaming && last, x, start_y + y, w, sm, th, copied, copy_lbl, copied_lbl, mx, my, blocked, nil, nil, first, nil, wide, doc_rtl_i8, sg.start)
			if key != 0 do e^ = {key, h}
			sg.h = h
			sg.h_valid = !(streaming && last) && !sg.has_img
			y += h
		}
		for slot.valid_prefix_n < n_segs && slot.segs[slot.valid_prefix_n].h_valid && !slot.segs[slot.valid_prefix_n].has_img {
			slot.valid_prefix_n += 1
		}
		slot.total_h = y
		return y
	}

	// Drawing path: if culled and we have a valid frozen prefix, binary-search past offscreen
	// segments above `dl.clip.y` in O(log N)!
	clip_top := dl.clip.y
	clip_bot := dl.clip.y + dl.clip.h
	vp_n := streaming ? min(slot.valid_prefix_n, n_segs - 1) : slot.valid_prefix_n
	if streaming && slot.valid_prefix_n >= n_segs do slot.valid_prefix_n = n_segs - 1
	if culled && vp_n > 0 {
		lo, hi := 0, vp_n
		for lo < hi {
			mid := (lo + hi) / 2
			if start_y + slot.segs[mid].y_off + slot.segs[mid].h < clip_top {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		for i in lo ..< vp_n {
			sg := &slot.segs[i]
			sy := start_y + sg.y_off
			if sy > clip_bot do break
			if wi != nil && wi.seg_count < WORDS_MAX_SEGS {
				wi.segs[wi.seg_count] = Words_Seg_Mark{run = wi.run_count, pos = sg.start}
				wi.seg_count += 1
			}
			_ = words_layout_or_draw_whole(dl, raw_src[sg.start:sg.end], false, x, sy, w, sm, th, copied, copy_lbl, copied_lbl, mx, my, blocked, wi, sel, i == 0, nil, wide, doc_rtl_i8, sg.start)
		}
		if vp_n == n_segs && !streaming {
			return slot.total_h
		}
	}

	// Process remaining segments (from `vp_n` if culled, or from 0).
	walk_from := culled ? vp_n : 0
	y: f32 = walk_from > 0 ? (slot.segs[walk_from - 1].y_off + slot.segs[walk_from - 1].h) : 0
	for i in walk_from ..< n_segs {
		sg := &slot.segs[i]
		sg.y_off = y
		first, last := i == 0, i == n_segs - 1
		sy := start_y + y
		if sg.h_valid && !sg.has_img && !(streaming && last) {
			if culled && (sy > clip_bot || sy + sg.h < clip_top) {
				y += sg.h
				continue
			}
			if wi != nil && wi.seg_count < WORDS_MAX_SEGS {
				wi.segs[wi.seg_count] = Words_Seg_Mark{run = wi.run_count, pos = sg.start}
				wi.seg_count += 1
			}
			_ = words_layout_or_draw_whole(dl, raw_src[sg.start:sg.end], false, x, sy, w, sm, th, copied, copy_lbl, copied_lbl, mx, my, blocked, wi, sel, first, nil, wide, doc_rtl_i8, sg.start)
			y += sg.h
			continue
		}
		src := raw_src[sg.start:sg.end]
		key := u64(0)
		if !(streaming && last) && !sg.has_img {
			seed := seed_base ~ (first ? 1 << 63 : 0) ~ u64(sg.start) * 0x9E3779B97F4A7C15
			key = xxhash.XXH3_64_with_seed(transmute([]u8)src, xxhash.XXH64_hash(seed)) | 1
		}
		e := &g_words_seg_h[key % WORDS_SEG_SLOTS]
		known := key != 0 && e.key == key
		if known && culled && (sy > clip_bot || sy + e.h < clip_top) {
			sg.h = e.h
			sg.h_valid = true
			y += e.h
			continue
		}
		use_dl := (culled && sy > clip_bot) ? nil : dl
		if use_dl != nil && wi != nil && wi.seg_count < WORDS_MAX_SEGS {
			wi.segs[wi.seg_count] = Words_Seg_Mark{run = wi.run_count, pos = sg.start}
			wi.seg_count += 1
		}
		h := words_layout_or_draw_whole(use_dl, src, streaming && last, x, sy, w, sm, th, copied, copy_lbl, copied_lbl, mx, my, blocked, wi, sel, first, nil, wide, doc_rtl_i8, sg.start)
		if key != 0 do e^ = {key, h}
		sg.h = h
		sg.h_valid = !(streaming && last) && !sg.has_img
		y += h
	}
	for slot.valid_prefix_n < n_segs && slot.segs[slot.valid_prefix_n].h_valid && !slot.segs[slot.valid_prefix_n].has_img {
		slot.valid_prefix_n += 1
	}
	slot.total_h = y
	return y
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

@(test)
test_words_segments_incremental_append_and_middle_edit :: proc(t: ^testing.T) {
	th := theme_dark()
	sm := size_metrics(.Default)
	quads := make([]Quad, 8000)
	defer delete(quads)

	// Build a streaming document incrementally, notifying the segment cache via words_seg_note_append
	// on every delta (including batches of multiple deltas between frames).
	doc := strings.clone(SEG_DOC)
	defer delete(doc)
	for step in 0 ..< 24 {
		old_ptr := rawptr(raw_data(doc))
		old_len := len(doc)
		next := strings.concatenate({doc, SEG_DOC})
		words_seg_note_append(old_ptr, old_len, rawptr(raw_data(next)), len(next))
		delete(doc)
		doc = next

		// Batch two deltas before drawing on every 3rd step to test multi-append between frames.
		if step % 3 == 2 {
			old_ptr2 := rawptr(raw_data(doc))
			old_len2 := len(doc)
			next2 := strings.concatenate({doc, SEG_DOC})
			words_seg_note_append(old_ptr2, old_len2, rawptr(raw_data(next2)), len(next2))
			delete(doc)
			doc = next2
		}

		// Measure + culled draw at the tail while streaming must match whole layout.
		whole_h := words_layout_or_draw_whole(nil, doc, true, 0, 0, 560, sm, &th, false, "", "", -1, -1, true)
		inc_h := words_layout_or_draw_metal(nil, doc, true, 0, 0, 560, sm, &th, false, "", "", -1, -1, true)
		testing.expectf(t, abs(inc_h - whole_h) < 0.05, "step %d measure mismatch: got %.2f want %.2f", step, inc_h, whole_h)

		dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = Rect{0, 0, 560, 420}}
		draw_h := words_layout_or_draw_metal(&dl, doc, true, 0, -(whole_h - 400), 560, sm, &th, false, "Copy", "Copied", -1, -1, true)
		testing.expectf(t, abs(draw_h - whole_h) < 0.05, "step %d draw mismatch: got %.2f want %.2f", step, draw_h, whole_h)
	}

	// Settling from streaming -> non-streaming must match whole layout and cache total_h cleanly.
	whole_settled := words_layout_or_draw_whole(nil, doc, false, 0, 0, 560, sm, &th, false, "", "", -1, -1, true)
	inc_settled_1 := words_layout_or_draw_metal(nil, doc, false, 0, 0, 560, sm, &th, false, "", "", -1, -1, true)
	inc_settled_2 := words_layout_or_draw_metal(nil, doc, false, 0, 0, 560, sm, &th, false, "", "", -1, -1, true)
	testing.expectf(t, abs(inc_settled_1 - whole_settled) < 0.05, "settled pass 1 mismatch: got %.2f want %.2f", inc_settled_1, whole_settled)
	testing.expectf(t, abs(inc_settled_2 - whole_settled) < 0.05, "settled pass 2 mismatch: got %.2f want %.2f", inc_settled_2, whole_settled)

	// Width change invalidates cached segment heights and matches whole layout at the new width.
	whole_narrow := words_layout_or_draw_whole(nil, doc, false, 0, 0, 320, sm, &th, false, "", "", -1, -1, true)
	inc_narrow := words_layout_or_draw_metal(nil, doc, false, 0, 0, 320, sm, &th, false, "", "", -1, -1, true)
	testing.expectf(t, abs(inc_narrow - whole_narrow) < 0.05, "width change mismatch: got %.2f want %.2f", inc_narrow, whole_narrow)

	// Middle edit (inserting extra paragraphs in the middle) must NOT reuse stale prefix heights.
	mid := len(doc) / 2
	edited := strings.concatenate({doc[:mid], "\n\n## Inserted section\n\nLine A\n\nLine B\n\nLine C\n\n", doc[mid:]})
	defer delete(edited)
	whole_edited := words_layout_or_draw_whole(nil, edited, false, 0, 0, 560, sm, &th, false, "", "", -1, -1, true)
	inc_edited := words_layout_or_draw_metal(nil, edited, false, 0, 0, 560, sm, &th, false, "", "", -1, -1, true)
	testing.expectf(t, abs(inc_edited - whole_edited) < 0.05, "middle edit mismatch: got %.2f want %.2f", inc_edited, whole_edited)
	testing.expect(t, inc_edited > whole_settled + 20.0, "middle insertion visibly increased height")

	// Same-length middle replacement in the exact same buffer (without changing head/tail) must invalidate via mid_fp / epoch.
	same_len := make([]u8, len(doc))
	defer delete(same_len)
	copy(same_len, doc)
	s_buf := string(same_len)
	h_before := words_layout_or_draw_metal(nil, s_buf, false, 0, 0, 560, sm, &th, false, "", "", -1, -1, true)
	// Turn a middle chunk into newlines to visibly increase height while preserving exact len, head, and tail.
	m_start := len(same_len) / 2
	for k in 0 ..< 24 {
		same_len[m_start + k] = (k % 2 == 0) ? '\n' : 'a'
	}
	h_whole_after := words_layout_or_draw_whole(nil, s_buf, false, 0, 0, 560, sm, &th, false, "", "", -1, -1, true)
	h_inc_after := words_layout_or_draw_metal(nil, s_buf, false, 0, 0, 560, sm, &th, false, "", "", -1, -1, true)
	testing.expectf(t, abs(h_inc_after - h_whole_after) < 0.05, "in-place middle edit mismatch: got %.2f want %.2f (before %.2f)", h_inc_after, h_whole_after, h_before)
}
