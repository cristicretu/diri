package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:unicode/utf8"

@(private = "file")
RTL_PERSIAN_USER :: "چطور می‌توانم سرور محلی را با React 19 راه‌اندازی کنم؟"

@(private = "file")
RTL_PERSIAN_REPLY :: "سلام! برای راه‌اندازی سریع پروژه با **React 19** مراحل زیر را دنبال کنید:\n\n## مراحل نصب\n\n1. ابتدا مخزن را کلون کرده و دستور `npm install` را در ترمینال اجرا کنید.\n2. فایل `src/main.tsx` را بررسی کنید و مطمئن شوید نسخه **Node.js 20** (یا بالاتر) نصب شده است.\n3. در پایان با `npm run dev` سرور محلی را اجرا کنید.\n\n> نکته: در محیط تولید حتماً متغیر `NODE_ENV=production` را تنظیم کنید تا خروجی بهینه ساخته شود.\n\n```bash\nnpm install && npm run dev\n```\n\n| دستور | کاربرد |\n|---|---|\n| `npm run dev` | اجرای سرور توسعه محلی |\n| `npm test` | اجرای تست‌های واحد |\n"

@(private = "file")
RTL_MIXED_USER :: "How do you say 'fast and lightweight' in Arabic, with a short Arabic example?"

@(private = "file")
RTL_MIXED_REPLY :: "In Arabic, you can say **سريع وخفيف** (pronounced *sari' wa khafif*).\n\n## مثال بالعربية\n\nمرحباً! يعمل تطبيق **Diri** بسرعة عالية ويستهلك ذاكرة قليلة (أقل من 50 ميجابايت).\n\n- يدعم المحادثات المتعددة مع `Claude` و `Codex`\n- يتعرّف تلقائياً على النصوص العربية والفارسية\n\nBack to English: each block picks its own direction, so English notes stay left-aligned while Arabic and Persian paragraphs align right.\n"

@(private = "file")
RTL_EXTRA_USER :: "چک‌لیست انتشار نسخه جدید و یک مثال عبری هم بنویس."

@(private = "file")
RTL_EXTRA_REPLY :: "## چک‌لیست انتشار «نسخه ۲.۵»\n\n- [x] اجرای تست‌های واحد با `odin test`\n- [x] بررسی تراز راست‌به‌چپ در فارسی، عربی و عبری\n- [ ] انتشار نسخه نهایی\n\n> یادداشت: عبارت عبری برای سلام دنیا این است:\n> > שלום עולם! הכל עובד מצוין.\n\n<details open>\n<summary>جزئیات فنی بیشتر</summary>\n\nهر بلوک مارک‌داون جهت متن خود را به‌طور خودکار تشخیص می‌دهد و بلوک‌های کد همیشه چپ‌به‌راست باقی می‌مانند.\n</details>\n"

// ── Unit Tests ───────────────────────────────────────────────────────────────

@(test)
test_words_rtl_detection :: proc(t: ^testing.T) {
	// Strong RTL scripts
	testing.expect(t, words_text_is_rtl("سلام دنیا"), "Persian is RTL")
	testing.expect(t, words_text_is_rtl("مرحباً بالعالم"), "Arabic is RTL")
	testing.expect(t, words_text_is_rtl("שלום עולם"), "Hebrew is RTL")
	testing.expect(t, words_text_is_rtl("ܫܠܡܐ ܥܠܡܐ"), "Syriac is RTL")
	testing.expect(t, words_text_is_rtl("ދިވެހި"), "Thaana is RTL")

	// Strong LTR scripts (including CJK and accented Latin)
	testing.expect(t, !words_text_is_rtl("Hello world"), "English is LTR")
	testing.expect(t, !words_text_is_rtl("Bonjour café résumé"), "French is LTR")
	testing.expect(t, !words_text_is_rtl("日本語のテキスト"), "Japanese is LTR")
	testing.expect(t, !words_text_is_rtl("한국어 테스트"), "Korean is LTR")
	testing.expect(t, !words_text_is_rtl("123456"), "Digits default to LTR")
	testing.expect(t, words_text_is_rtl("123456", true), "Digits inherit RTL fallback")

	// Mixed RTL + LTR heuristics
	testing.expect(t, words_text_is_rtl("React یک کتابخانه جاوااسکریپت است."), "RTL sentence starting with English brand")
	testing.expect(t, words_text_is_rtl("Diri خیلی سریع است!"), "RTL sentence starting with product name")
	testing.expect(t, !words_text_is_rtl("In Persian, hello is سلام."), "English sentence quoting one Persian word stays LTR")
	testing.expect(t, words_text_is_rtl("سلام به TypeScript و React"), "Persian sentence mentioning English tools stays RTL")

	// Inline code spans skipped when detecting block direction
	doc_code_lead := words_parse("`npm install` را اجرا کنید.", false, context.temp_allocator)
	s0 := doc_code_lead.spans[doc_code_lead.blocks[0].span_start:doc_code_lead.blocks[0].span_start + doc_code_lead.blocks[0].span_count]
	testing.expect(t, words_spans_is_rtl(s0, false), "Persian sentence starting with inline code is RTL")

	// Neutral/code-only block inherits document direction
	doc_code_only := words_parse("`npm test`", false, context.temp_allocator)
	s1 := doc_code_only.spans[doc_code_only.blocks[0].span_start:doc_code_only.blocks[0].span_start + doc_code_only.blocks[0].span_count]
	testing.expect(t, !words_spans_is_rtl(s1, false), "Code-only block stays LTR in LTR doc")
	testing.expect(t, words_spans_is_rtl(s1, true), "Code-only block inherits RTL in RTL doc")

	// Document-level detection ignores fenced English code blocks
	persian_with_big_code := "سلام!\n\n```odin\npackage main\nimport \"core:fmt\"\nmain :: proc() {\n    for i in 0..<100 do fmt.println(\"hello world from odin code block\")\n}\n```\n"
	testing.expect(t, words_doc_is_rtl(persian_with_big_code), "Fenced English code does not flip a Persian doc to LTR")
	testing.expect(t, !words_doc_is_rtl("Hello!\n\n```bash\necho test\n```\n"), "Pure English doc is LTR")
}

// The pre-check must never miss a letter the detector calls RTL, and must not fire on the
// punctuation, emoji and CJK that fill ordinary replies.
@(test)
test_words_rtl_candidate_is_exact :: proc(t: ^testing.T) {
	for r := rune(0x80); r <= 0x1FFFF; r += 1 {
		if r >= 0xD800 && r <= 0xDFFF do continue
		if bidi_rune_kind(r) != .RTL do continue
		buf, n := utf8.encode_rune(r)
		for pad in 0 ..< 9 {
			s := strings.concatenate({strings.repeat("a", pad, context.temp_allocator), string(buf[:n]), "bcdefghij"}, context.temp_allocator)
			testing.expectf(t, bidi_has_rtl_candidate(s), "missed U+%04X after %d bytes", r, pad)
		}
		free_all(context.temp_allocator)
	}
	for s in ([]string{"", "plain", "a — b … “quoted” ‘it’s’ • → ✓ ─│", "🚀 ok ❤️ 👩‍💻", "日本語 中文 한국어", "Привет Ελλάδα", "हिन्दी ไทย"}) {
		testing.expectf(t, !bidi_has_rtl_candidate(s), "fired on %q", s)
	}
}

@(test)
test_words_rtl_bidi_ordering_and_mirroring :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	th := theme_dark()
	quads := make([]Quad, 4096, context.temp_allocator)
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = Rect{0, 0, 600, 400}}

	// 1. Mixed RTL + "React 19" + parenthetical "(یا بالاتر)" + ZWNJ "می‌توانم"
	wi: Words_Interact
	words_interact_reset(&wi, 0, Rect{0, 0, 600, 400})
	doc := words_parse("می‌توانم نسخه **React 19** (یا بالاتر) را نصب کنم!", false, context.temp_allocator)
	spans := doc.spans[doc.blocks[0].span_start:doc.blocks[0].span_start + doc.blocks[0].span_count]
	_ = words_layout_or_draw_spans(&dl, spans, 20, 10, 560, 14.0, 21.0, .Regular, th.text, &th, &wi, nil, nil, false, 0, true, true)

	find_run :: proc(wi: ^Words_Interact, needle: string) -> (Words_Text_Run, bool) {
		for i in 0 ..< wi.run_count {
			if wi.runs[i].text == needle do return wi.runs[i], true
		}
		return {}, false
	}

	r_first, ok1 := find_run(&wi, "می‌توانم")
	r_react, ok2 := find_run(&wi, "React")
	r_19, ok3 := find_run(&wi, "19")
	r_open, ok4 := find_run(&wi, "(")
	r_ya, ok5 := find_run(&wi, "یا")
	r_close, ok6 := find_run(&wi, ")")
	r_bang, ok7 := find_run(&wi, "!")

	testing.expect(t, ok1, "ZWNJ word 'می‌توانم' stayed intact as one run")
	testing.expect(t, ok2 && ok3, "'React' and '19' recorded")
	testing.expect(t, ok4 && ok5 && ok6 && ok7, "Parens, Persian word, and trailing '!' recorded")

	// First Persian word is right-aligned near x + max_w = 580
	testing.expectf(t, abs((r_first.r.x + r_first.r.w) - 580.0) < 3.0, "first RTL word flush right (end=%.1f)", r_first.r.x + r_first.r.w)
	// "React 19" flows left-to-right internally (W7: 19 stays to the right of React)
	testing.expectf(t, r_react.r.x < r_19.r.x, "'React' (%.1f) must be left of '19' (%.1f)", r_react.r.x, r_19.r.x)
	// First Persian word is to the RIGHT of "React 19", which is to the RIGHT of "(یا بالاتر)", which is to the RIGHT of "!"
	testing.expect(t, r_first.r.x > r_19.r.x, "Persian lead sits right of 'React 19'")
	testing.expect(t, r_react.r.x > r_open.r.x, "'React 19' sits right of '('")
	testing.expect(t, r_open.r.x > r_ya.r.x, "logical '(' sits right of 'یا'")
	testing.expect(t, r_ya.r.x > r_close.r.x, "'یا' sits right of logical ')'")
	testing.expect(t, r_close.r.x > r_bang.r.x, "trailing '!' sits on the far left")
	// Logical text for parens is unmirrored in Words_Interact (for Cmd+C)
	testing.expect_value(t, r_open.text, "(")
	testing.expect_value(t, r_close.text, ")")
	// Mirror helper swaps parens and Persian guillemets
	testing.expect_value(t, bidi_mirror_string("("), ")")
	testing.expect_value(t, bidi_mirror_string("«"), "»")
	testing.expect_value(t, bidi_mirror_string("»"), "«")

	// 2. Embedded multi-word RTL phrase inside an LTR paragraph
	words_interact_reset(&wi, 0, Rect{0, 0, 600, 400})
	dl.count = 0
	edoc := words_parse("In Arabic, **سريع وخفيف** works.", false, context.temp_allocator)
	espans := edoc.spans[edoc.blocks[0].span_start:edoc.blocks[0].span_start + edoc.blocks[0].span_count]
	_ = words_layout_or_draw_spans(&dl, espans, 20, 10, 560, 14.0, 21.0, .Regular, th.text, &th, &wi)
	r_in, oki := find_run(&wi, "In")
	r_sari, oks := find_run(&wi, "سريع")
	r_khafif, okk := find_run(&wi, "وخفيف")
	r_works, okw := find_run(&wi, "works")
	testing.expect(t, oki && oks && okk && okw, "embedded RTL runs recorded")
	testing.expectf(t, abs(r_in.r.x - 20.0) < 1.0, "LTR paragraph stays left-aligned (x=%.1f)", r_in.r.x)
	testing.expect(t, r_in.r.x < r_khafif.r.x, "Arabic phrase after 'In'")
	testing.expectf(t, r_sari.r.x > r_khafif.r.x, "embedded Arabic flows RTL: 'سريع' (%.1f) right of 'وخفيف' (%.1f)", r_sari.r.x, r_khafif.r.x)
	testing.expect(t, r_sari.r.x < r_works.r.x, "'works' sits right of the Arabic phrase")
}

@(test)
test_words_rtl_blocks_measure_and_draw_match :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	th := theme_dark()
	sm := size_metrics(.Default)
	quads := make([]Quad, 16384, context.temp_allocator)

	for sample in ([]string{RTL_PERSIAN_REPLY, RTL_MIXED_REPLY, RTL_EXTRA_REPLY}) {
		h_meas := words_layout_or_draw_metal(nil, sample, false, 0, 0, 560, sm, &th, false, "Copy", "Copied", -1, -1, true)
		dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = Rect{0, 0, 640, 2000}}
		wi: Words_Interact
		words_interact_reset(&wi, 0, dl.clip)
		h_draw := words_layout_or_draw_metal(&dl, sample, false, 40, 20, 560, sm, &th, false, "Copy", "Copied", -1, -1, true, &wi)
		testing.expectf(t, abs(h_meas - h_draw) < 0.05, "measure height (%.2f) must match draw height (%.2f)", h_meas, h_draw)
	}

	// Verify RTL table column 0 ("دستور") is placed to the RIGHT of column 1 ("کاربرد")
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = Rect{0, 0, 640, 2000}}
	wi: Words_Interact
	words_interact_reset(&wi, 0, dl.clip)
	_ = words_layout_or_draw_metal(&dl, RTL_PERSIAN_REPLY, false, 40, 20, 560, sm, &th, false, "Copy", "Copied", -1, -1, true, &wi)

	col0_x, col1_x: f32 = -1, -1
	code_x: f32 = -1
	for i in 0 ..< wi.run_count {
		r := wi.runs[i]
		if r.text == "دستور" && col0_x < 0 do col0_x = r.r.x
		if r.text == "کاربرد" && col1_x < 0 do col1_x = r.r.x
		if r.text == "npm install && npm run dev" do code_x = r.r.x
	}
	testing.expect(t, col0_x > 0 && col1_x > 0, "table header runs found")
	testing.expectf(t, col0_x > col1_x, "RTL table col 0 (%.1f) must be right of col 1 (%.1f)", col0_x, col1_x)
	testing.expectf(t, abs(code_x - 54.0) < 1.0, "fenced code block stays left-aligned (x=%.1f, want 54.0)", code_x)
}

@(test)
test_words_rtl_selection_copy_and_find :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	th := theme_dark()
	quads := make([]Quad, 4096, context.temp_allocator)
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = Rect{0, 0, 600, 400}}
	wi: Words_Interact
	words_interact_reset(&wi, 0, dl.clip)

	// Narrow width so the Persian sentence wraps onto 2 lines
	doc := words_parse("سلام دنیا این یک متن فارسی برای تست انتخاب است", false, context.temp_allocator)
	spans := doc.spans[doc.blocks[0].span_start:doc.blocks[0].span_start + doc.blocks[0].span_count]
	_ = words_layout_or_draw_spans(&dl, spans, 20, 10, 160, 14.0, 21.0, .Regular, th.text, &th, &wi, nil, nil, false, 0, true, true)
	testing.expect(t, wi.run_count >= 6, "runs recorded")

	// Triple-click first line -> copies in logical order (starts with "سلام دنیا")
	sel: Words_Selection
	ok_line := words_select_line_at(&wi, &sel, 140, 18)
	testing.expect(t, ok_line, "triple-click selected line 1")
	line_txt := words_extract_selected_text(&wi, &sel, context.temp_allocator)
	testing.expectf(t, strings.has_prefix(line_txt, "سلام دنیا"), "copied line must be in logical order, got %q", line_txt)

	// Double-click the first word ("سلام") -> selects exact word
	r_salam := wi.runs[0]
	ok_word := words_select_word_at(&wi, &sel, r_salam.r.x + r_salam.r.w * 0.5, r_salam.r.y + r_salam.r.h * 0.5)
	testing.expect(t, ok_word, "double-click selected 'سلام'")
	testing.expect_value(t, words_extract_selected_text(&wi, &sel, context.temp_allocator), "سلام")

	// Multi-line drag from middle of line 1 down to middle of line 2
	// Should start on line 1 (inclusive of words to the LEFT of anchor) and end on line 2 (words to the RIGHT of focus)
	sel = Words_Selection{active = true, ax = r_salam.r.x + r_salam.r.w + 2.0, ay = 14, fx = 10, fy = 36}
	multi := words_extract_selected_text(&wi, &sel, context.temp_allocator)
	testing.expect(t, strings.has_prefix(multi, "سلام"), "multi-line RTL selection starts at right edge of line 1")
	testing.expectf(t, len(multi) > len(line_txt) && !strings.contains(multi, "\n"), "it goes on in line 2, as one sentence: %q", multi)

	// find_piece_rect on an RTL run highlights the right half for a logical prefix
	p_prefix := Find_Piece{run = 0, b0 = 0, b1 = 4, ord = 0} // "سل" (2 UTF-8 chars = 4 bytes)
	p_suffix := Find_Piece{run = 0, b0 = 4, b1 = len(r_salam.text), ord = 1} // "ام"
	rect_pre := find_piece_rect(&r_salam, p_prefix)
	rect_suf := find_piece_rect(&r_salam, p_suffix)
	testing.expectf(t, rect_pre.x > rect_suf.x, "RTL find prefix rect (%.1f) must be right of suffix rect (%.1f)", rect_pre.x, rect_suf.x)
}

@(test)
test_words_rtl_segments_match_whole :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	th := theme_dark()
	sm := size_metrics(.Default)
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	for _ in 0 ..< 10 do strings.write_string(&sb, RTL_PERSIAN_REPLY)
	doc := strings.to_string(sb)
	testing.expect(t, len(doc) > WORDS_SEGMENT_MIN * 2, "long enough to trigger segmented layout")

	whole := words_layout_or_draw_whole(nil, doc, false, 0, 0, 560, sm, &th, false, "", "", -1, -1, true)
	seg1 := words_layout_or_draw_metal(nil, doc, false, 0, 0, 560, sm, &th, false, "", "", -1, -1, true)
	seg2 := words_layout_or_draw_metal(nil, doc, false, 0, 0, 560, sm, &th, false, "", "", -1, -1, true)
	testing.expectf(t, abs(seg1 - whole) < 0.05, "segmented height (%.2f) matches whole (%.2f)", seg1, whole)
	testing.expectf(t, abs(seg2 - whole) < 0.05, "cached segmented height (%.2f) matches whole (%.2f)", seg2, whole)
}

@(test)
test_words_rtl_stream_soft_mask :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)

	saved_tested := g_stream_mask_tested
	saved_off := g_stream_mask_off
	saved_rf := g_stream_mask_reduce_fixed
	saved_r := g_stream_mask_reduce
	defer {
		g_stream_mask_tested = saved_tested
		g_stream_mask_off = saved_off
		g_stream_mask_reduce_fixed = saved_rf
		g_stream_mask_reduce = saved_r
		stream_mask_reset()
	}

	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	diri_os_headless_frame_tick()
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, 620, 200}}
	th := theme_build(.Neutral, true, false)
	sm := size_metrics(.Default)

	txt := "سلام! این یک پاسخ فارسی است که به‌صورت زنده از راست به چپ در حال استریم شدن است."
	g_stream_mask_tested = true
	g_stream_mask_off = false
	g_stream_mask_reduce_fixed = true
	g_stream_mask_reduce = false
	stream_mask_reset()
	q0 := dl.count
	_ = words_layout_or_draw_metal(&dl, txt, true, 24, 24, 560, sm, &th, false, "", "", -1e6, -1e6, true)
	active := stream_mask_apply(&dl, q0, "t-rtl-sm", 0, len(txt), true, 90.0, -1e9, words_doc_is_rtl(txt))
	testing.expect(t, active, "RTL streaming soft mask active")

	// Per line, because how many lines the text wraps to depends on the font: a later line that is
	// still wholly hidden starts at the right edge too (Linux wraps this text to three lines).
	Rtl_Line :: struct {
		cy:          f32,
		settled_max: f32,
		hidden_max:  f32,
	}
	lines := make([dynamic]Rtl_Line, context.temp_allocator)
	rtl_masked_n := 0
	for i in q0 ..< dl.count {
		q := dl.quads[i]
		if q.kind == 25 {
			testing.expect(t, q.border_g < 0, "RTL soft mask uses negative border_g")
			rtl_masked_n += 1
		} else if q.kind == 1 {
			cy := q.y + q.h * 0.5
			li := -1
			for l, j in lines do if abs(l.cy - cy) < sm.body_pt * 0.7 do li = j
			if li < 0 {
				append(&lines, Rtl_Line{cy = cy, settled_max = -1e9, hidden_max = -1e9})
				li = len(lines) - 1
			}
			if q.a <= 0.001 do lines[li].hidden_max = max(lines[li].hidden_max, q.x + q.w)
			else do lines[li].settled_max = max(lines[li].settled_max, q.x + q.w)
		}
	}
	testing.expect(t, rtl_masked_n > 0, "RTL frontier glyphs promoted to kind 25")
	lowest_settled: f32 = -1e9
	highest_hidden: f32 = 1e9
	for l in lines {
		if l.settled_max > -1e9 do lowest_settled = max(lowest_settled, l.cy)
		if l.hidden_max > -1e9 && l.settled_max <= -1e9 do highest_hidden = min(highest_hidden, l.cy)
		if l.settled_max > -1e9 && l.hidden_max > -1e9 {
			testing.expectf(t, l.settled_max > l.hidden_max, "RTL settled glyphs (right=%.1f) sit right of hidden frontier (left=%.1f) on the line at y=%.1f", l.settled_max, l.hidden_max, l.cy)
		}
	}
	testing.expect(t, lowest_settled > -1e9, "some text is revealed")
	testing.expectf(t, highest_hidden > lowest_settled, "a wholly hidden line (y=%.1f) sits above revealed text (y=%.1f)", highest_hidden, lowest_settled)
}

// ── Visual Screenshot Harness (DIRI_RTL_PNG=<dir>) ───────────────────────────

@(private = "file")
rtl_render_chat_shot :: proc(
	t: ^testing.T,
	dir, name: string,
	dark: bool,
	user_txt, reply_txt: string,
	W, H: f32,
	sel: ^Words_Selection = nil,
) {
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	diri_os_headless_frame_tick()
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, W, H}}
	th := theme_build(.Neutral, dark, false)
	draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
	sm := size_metrics(.Default)

	col_x, col_w := f32(52), W - 80
	rx, rw := col_x, col_w
	cy: f32 = 20

	wi: Words_Interact
	words_interact_reset(&wi, 0, Rect{0, 0, W, H})

	// User bubble
	um := Store_Message{from_user = true, model_id = "claude-sonnet-4-6", text = user_txt}
	_, bh, lh, used_w := chat_user_block_h(&um, col_w, sm.body_pt)
	bw, dx := user_bubble_fit(used_w, 14, USER_BUBBLE_R, user_bubble_max_w(col_w))
	br := Rect{col_x + col_w - bw, cy, bw, bh}
	draw_surface(&dl, br, 2, USER_BUBBLE_R, &th, 0)
	_, _ = user_text_layout(&dl, um.text, br.x + dx, br.y + 9, max(60, user_bubble_max_w(col_w) - 28), sm.body_pt, lh, th.text, &th, &wi, sel)
	cy += bh + USER_TURN_GAP

	// AI reply
	mspec := model_spec_by_id("claude-sonnet-4-6")
	cy = draw_reply_head(&dl, .First, cy, col_x, col_w, mspec.label, .EN, &th)
	draw_reply_logo(&dl, mspec, 0, rx, cy, false, 0, &th, true)
	cy += REPLY_TEXT_PAD
	_ = words_layout_or_draw_metal(&dl, reply_txt, false, rx, cy, rw, sm, &th, false, "Copy", "Copied", -1, -1, true, &wi, sel)

	bg := th.surfaces[0]
	bg[3] = 1
	path := fmt.tprintf("%s/%s.png", dir, name)
	testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
}

@(private = "file")
rtl_render_stream_shot :: proc(t: ^testing.T, dir, name: string, dark: bool) {
	saved_tested := g_stream_mask_tested
	saved_off := g_stream_mask_off
	saved_rf := g_stream_mask_reduce_fixed
	saved_r := g_stream_mask_reduce
	defer {
		g_stream_mask_tested = saved_tested
		g_stream_mask_off = saved_off
		g_stream_mask_reduce_fixed = saved_rf
		g_stream_mask_reduce = saved_r
		stream_mask_reset()
	}

	W, H :: f32(620), f32(150)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	diri_os_headless_frame_tick()
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, W, H}}
	th := theme_build(.Neutral, dark, false)
	draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
	sm := size_metrics(.Default)

	mspec := model_spec_by_id("claude-sonnet-4-6")
	rx, rw := f32(48), W - 76
	cy: f32 = 24
	draw_reply_logo(&dl, mspec, 0, rx, cy, false, 0, &th, true)
	cy += REPLY_TEXT_PAD

	txt := "سلام! این پاسخ به‌صورت زنده از راست به چپ در حال تولید است و می‌توانید همزمان با دستور `npm run dev` خروجی را مشاهده کنید."
	g_stream_mask_tested = true
	g_stream_mask_off = false
	g_stream_mask_reduce_fixed = true
	g_stream_mask_reduce = false
	stream_mask_reset()
	q0 := dl.count
	_ = words_layout_or_draw_metal(&dl, txt, true, rx, cy, rw, sm, &th, false, "", "", -1e6, -1e6, true)
	_ = stream_mask_apply(&dl, q0, "rtl-sm-shot", 0, len(txt), true, 48.0, -1e9, true)

	bg := th.surfaces[0]
	bg[3] = 1
	path := fmt.tprintf("%s/%s.png", dir, name)
	testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
}

// DIRI_RTL_PNG=<dir> renders dark/light Retina Metal screenshots of Persian, Arabic, Hebrew & streaming RTL replies.
@(test)
test_words_rtl_png :: proc(t: ^testing.T) {
	dir := os.get_env("DIRI_RTL_PNG", context.temp_allocator)
	if len(dir) == 0 do return
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)

	os.make_directory(dir)
	prefix := os.get_env("DIRI_RTL_PREFIX", context.temp_allocator)
	pfx := len(prefix) > 0 ? prefix : "after"

	rtl_render_chat_shot(t, dir, fmt.tprintf("%s-persian-dark", pfx), true, RTL_PERSIAN_USER, RTL_PERSIAN_REPLY, 680, 560)
	rtl_render_chat_shot(t, dir, fmt.tprintf("%s-persian-light", pfx), false, RTL_PERSIAN_USER, RTL_PERSIAN_REPLY, 680, 560)
	rtl_render_chat_shot(t, dir, fmt.tprintf("%s-mixed-dark", pfx), true, RTL_MIXED_USER, RTL_MIXED_REPLY, 680, 390)
	rtl_render_chat_shot(t, dir, fmt.tprintf("%s-mixed-light", pfx), false, RTL_MIXED_USER, RTL_MIXED_REPLY, 680, 390)
	rtl_render_chat_shot(t, dir, fmt.tprintf("%s-extra-dark", pfx), true, RTL_EXTRA_USER, RTL_EXTRA_REPLY, 680, 420)
	rtl_render_chat_shot(t, dir, fmt.tprintf("%s-extra-light", pfx), false, RTL_EXTRA_USER, RTL_EXTRA_REPLY, 680, 420)
	rtl_render_stream_shot(t, dir, fmt.tprintf("%s-stream-dark", pfx), true)
	rtl_render_stream_shot(t, dir, fmt.tprintf("%s-stream-light", pfx), false)
}
