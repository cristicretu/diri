package diri

import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:testing"

// A long pasted prompt shaped like the owner's: a paragraph, then markdown headings and lists.
// Invented text, about 2,500 characters.
@(private = "file")
bt_fixture :: proc() -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "We want a small tool that sorts the orchard's morning deliveries into crates before the pickers arrive, keeps a running count per row, and tells the packing shed what to expect, all at as little cost as possible. ")
	strings.write_string(&sb, "It should run on the shed laptop and on one phone, and it has to keep working when the barn wifi drops for an hour.")
	sections := [?]string{"Context and goals", "Layout and storage choices", "Counting and reports", "Open questions"}
	for s, si in sections {
		strings.write_string(&sb, "\n\n### ")
		strings.write_string(&sb, s)
		for k in 0 ..< 5 {
			strings.write_string(&sb, "\n- ")
			switch (si + k) % 3 {
			case 0: strings.write_string(&sb, "Keep every crate count in one place so the shed and the rows never disagree about totals")
			case 1: strings.write_string(&sb, "Lantern rows get a short label, the long name stays in the ledger")
			case 2: strings.write_string(&sb, "Sync once an hour; an offline phone queues its counts and sends them later")
			}
		}
	}
	return strings.to_string(sb)
}

@(test)
test_bubble_height_equals_drawn_text :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // one quad buffer and one glyph atlas for every drawing test
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	if !diri_os_headless_init(2.0, 1.0) do return
	text := bt_fixture()
	testing.expect(t, len(text) > 2000 && len(text) < 3000, "fixture is about 2,500 characters")
	th := theme_build(.Neutral, true, false)
	quads := make([]Quad, 60000)
	defer delete(quads)
	pt: f32 = 14.0
	m := Store_Message{from_user = true, text = text, user_open = true} // whole: user_fold_tests.odin covers it short
	first_h: f32 = -1
	widths := [?]f32{420, 640, 900, 1400, 420} // the last one is a resize back to the first width
	for col_w, wi in widths {
		_, bub_h, lh, used_w := chat_user_block_h(&m, col_w, pt)
		if wi == 0 do first_h = bub_h
		if wi == len(widths) - 1 do testing.expect_value(t, bub_h, first_h)
		max_bw := user_bubble_max_w(col_w)
		text_w := max(60.0, max_bw - 28.0)
		// Draw exactly as the chat does, with no clip, and see where the glyphs land.
		dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
		_, drawn_h := user_text_layout(&dl, text, 14, 9, text_w, pt, lh, th.text, &th)
		testing.expectf(t, drawn_h + 18.0 + USER_FOLD_ROW_H == bub_h, "width %v: bubble %v, text %v", col_w, bub_h, drawn_h)
		lines := int(drawn_h / lh)
		testing.expectf(t, lines >= 25, "width %v: %d lines (newlines kept)", col_w, lines)
		if wi == 0 do testing.expectf(t, lines > 32, "narrow width wraps past the old 32-line buffer: %d", lines)
		bw, _ := user_bubble_fit(used_w, 14.0, USER_BUBBLE_R, max_bw)
		lo, hi, right: f32 = 1e9, -1e9, -1e9
		for q in quads[:dl.count] {
			if q.w <= 0 || q.h <= 0 do continue
			lo = min(lo, q.y)
			hi = max(hi, q.y + q.h)
			right = max(right, q.x + q.w)
		}
		testing.expect(t, dl.count > 100, "glyphs were drawn")
		testing.expectf(t, lo >= 0 && hi <= bub_h, "width %v: glyphs span %v..%v, bubble 0..%v", col_w, lo, hi, bub_h)
		testing.expectf(t, hi > bub_h - USER_FOLD_ROW_H - 9 - lh, "width %v: last line %v sits in the last row of %v", col_w, hi, bub_h)
		testing.expectf(t, right <= bw, "width %v: glyphs reach %v, bubble %v wide", col_w, right, bw)
	}
}

// A short sent message ("ok") used to sit in a 56pt bubble with its text pinned 14pt from the
// left, so the right side was much wider. Now the bubble hugs the text in the chat and in a
// split, and the drawn glyphs have the same room on both sides.
@(test)
test_short_bubble_padding_is_even :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	if !diri_os_headless_init(2.0, 1.0) do return
	th := theme_build(.Neutral, true, false)
	quads := make([]Quad, 4096)
	defer delete(quads)
	pt: f32 = 14.0
	col_w: f32 = 700
	for text in ([?]string{"k", "ok", "yes", "Thanks", "run `make`", "@Codex ok", "Can you also check the signup page?"}) {
		m := Store_Message{from_user = true, text = text}
		_, _, lh, used_w := chat_user_block_h(&m, col_w, pt)
		bw, dx := user_bubble_fit(used_w, 14.0, USER_BUBBLE_R, user_bubble_max_w(col_w))
		sbw, _, wrap_w, sdx := split_user_bubble_size(text, col_w, pt)
		for side in 0 ..< 2 {
			w, x := side == 0 ? bw : sbw, side == 0 ? dx : sdx
			pad := side == 0 ? f32(14.0) : SPLIT_BUBBLE_PAD_X
			r := side == 0 ? USER_BUBBLE_R : SPLIT_BUBBLE_R
			testing.expectf(t, w >= 2 * r, "%q: %v wide, narrower than its rounded ends", text, w)
			testing.expectf(t, abs(x - (w - x - used_w)) < 0.01, "%q (%s): text starts %v in, ends %v from the right", text, side == 0 ? "chat" : "split", x, w - x - used_w)
			if used_w + 2 * pad >= 2 * r do testing.expectf(t, w == used_w + 2 * pad, "%q: bubble %v hugs text %v", text, w, used_w)
			dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
			_, _ = user_text_layout(&dl, text, x, 0, side == 0 ? max(60.0, user_bubble_max_w(col_w) - 28.0) : wrap_w, pt, side == 0 ? lh : SPLIT_BUBBLE_LH, th.text, &th)
			lo, hi: f32 = 1e9, -1e9
			for q in quads[:dl.count] {
				if q.w <= 0 || q.h <= 0 do continue
				lo = min(lo, q.x)
				hi = max(hi, q.x + q.w)
			}
			testing.expectf(t, dl.count > 0 && abs(lo - (w - hi)) <= 3.0, "%q (%s): %v left of the glyphs, %v right", text, side == 0 ? "chat" : "split", lo, w - hi)
		}
	}
}

// The same in a split pane, which has its own bubble metrics. It used to measure with the
// 32-line buffer and draw with no cap, so a long prompt spilled past its bubble onto the reply.
@(test)
test_split_bubble_height_equals_drawn_text :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	if !diri_os_headless_init(2.0, 1.0) do return
	th := theme_build(.Neutral, true, false)
	quads := make([]Quad, 60000)
	defer delete(quads)
	pt: f32 = 14.0
	plain := strings.repeat("the swipe should stop once the title is fully visible and give a little trackpad feedback there ", 24, context.temp_allocator)
	for text in ([2]string{bt_fixture(), plain}) {
		first_h: f32 = -1
		widths := [?]f32{300, 520, 900, 300} // the last one is a resize back to the first width
		for col_w, wi in widths {
			bw, bh, wrap_w, _ := split_user_bubble_size(text, col_w, pt, true) // whole
			if wi == 0 do first_h = bh
			if wi == len(widths) - 1 do testing.expect_value(t, bh, first_h)
			dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
			x, y := SPLIT_BUBBLE_PAD_X, SPLIT_BUBBLE_PAD_Y
			_, drawn_h := user_text_layout(&dl, text, x, y, wrap_w, pt, SPLIT_BUBBLE_LH, th.text, &th)
			testing.expectf(t, drawn_h + 2 * y + USER_FOLD_ROW_H == bh, "width %v: bubble %v, text %v", col_w, bh, drawn_h)
			if wi == 0 do testing.expectf(t, drawn_h / SPLIT_BUBBLE_LH > 32, "narrow pane wraps past the old 32-line buffer: %v", drawn_h / SPLIT_BUBBLE_LH)
			lo, hi, right: f32 = 1e9, -1e9, -1e9
			for q in quads[:dl.count] {
				if q.w <= 0 || q.h <= 0 do continue
				lo = min(lo, q.y)
				hi = max(hi, q.y + q.h)
				right = max(right, q.x + q.w)
			}
			testing.expect(t, dl.count > 100, "glyphs were drawn")
			testing.expectf(t, lo >= 0 && hi <= bh, "width %v: glyphs span %v..%v, bubble 0..%v", col_w, lo, hi, bh)
			testing.expectf(t, right <= bw, "width %v: glyphs reach %v, bubble %v wide", col_w, right, bw)
		}
	}
}

@(test)
test_bubble_text_line_breaks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	lh: f32 = 20.0
	// LF, CRLF and a lone CR each end a line; a blank line counts.
	_, h := user_text_measure("one\ntwo\r\nthree\rfour\n\nsix", 600, 14, lh)
	testing.expect_value(t, h, 6 * lh)
	// The same with an @mention pill (mention_flow_layout path).
	_, hm := user_text_measure("@Neon look at this\r\n- first\r\n- second", 600, 14, lh)
	testing.expect_value(t, hm, 3 * lh)
	// A list item's leading indent after a hard break is kept, not swallowed as a wrap space.
	w0, _ := user_text_measure("a\nb", 600, 14, lh)
	w1, _ := user_text_measure("a\n    b", 600, 14, lh)
	testing.expect(t, w1 > w0, "indent after a line break takes space")
	testing.expect_value(t, text_lf("a\r\nb\rc d e"), "a\nb\nc\nd\ne")
	s := "no carriage returns\nhere"
	testing.expect(t, raw_data(text_lf(s)) == raw_data(s), "nothing to change: no copy")
}

@(test)
test_newlines_survive_paste_send_store :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	text := bt_fixture()
	// Copied from a web page or Notes: CRLF, a lone CR and a paragraph separator.
	crlf, _ := strings.replace_all(text, "\n", "\r\n", context.temp_allocator)
	pasted := strings.concatenate({crlf, "\rtail end"}, context.temp_allocator)
	want := strings.concatenate({text, "\ntail\nend"}, context.temp_allocator)

	// Paste into the composer (allow_newlines is true there).
	f: Text_Field
	testing.expect(t, field_append_text(&f, pasted, true), "paste inserted")
	testing.expect_value(t, field_str(&f), want)
	testing.expect(t, strings.contains(field_str(&f), "possible. It should") && strings.contains(field_str(&f), "\n\n### Context and goals\n- Keep"), "headings and items on their own lines")

	// Send: the client's wire line, through the daemon into the thread.
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer {
		for &j in d.jobs do daemon_job_destroy(&j)
		delete(d.jobs)
		delete(d.reap_pids); delete(d.reap_hard)
		store_state_destroy(&d.state)
	}
	append(&d.state.threads, Store_Thread{id = strings.clone("t-nl"), title = strings.clone("Newlines"), model_id = strings.clone(DEFAULT_MODEL_ID), running = true})
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-nl"), msg_idx = 0, stdout_fd = -1, stderr_fd = -1})
	for p in ([]string{field_str(&f), crlf}) { // the app's text, and a CRLF sender (MCP, remote)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"send","thread_id":"t-nl","group_idx":0,"model_id":"claude-haiku-4-5","prompt":`)
		json_write_str(&sb, p)
		strings.write_string(&sb, `,"cwd":"","mode":"queue"}`)
		daemon_handle_client_line(&d, -1, strings.to_string(sb))
	}
	testing.expect_value(t, len(d.state.threads[0].queued), 2)
	testing.expect_value(t, d.state.threads[0].queued[0].prompt, want)
	testing.expect_value(t, d.state.threads[0].queued[1].prompt, text)

	// Stored thread: the state file round-trips the message text.
	append(&d.state.threads[0].messages, Store_Message{from_user = true, text = strings.clone(want)})
	ssb: strings.Builder
	strings.builder_init(&ssb)
	defer strings.builder_destroy(&ssb)
	store_state_write_json(&ssb, &d.state, true)
	st2: Store_State
	store_state_init(&st2)
	defer store_state_destroy(&st2)
	testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(ssb), &st2), "state parses")
	testing.expect_value(t, st2.threads[0].messages[0].text, want)

	// The agent: Claude's stdin message carries the newlines.
	wire := ask_claude_user_message(want)
	v, err := json.parse(transmute([]u8)wire, allocator = context.temp_allocator)
	testing.expect_value(t, err, json.Error.None)
	got := v.(json.Object)["message"].(json.Object)["content"].(json.Array)[0].(json.Object)["text"].(json.String)
	testing.expect_value(t, string(got), want)

	// Transcript: one row per line, so the bubble is at least as many rows as the text has lines.
	_, h := user_text_measure(st2.threads[0].messages[0].text, 4000, 14, 20)
	rows, lines := int(h / 20), strings.count(want, "\n") + 1 // markdown headings and block gaps add height
	testing.expectf(t, rows >= lines, "%d rows for %d lines", rows, lines)
}

@(test)
test_bubble_markdown_detection :: proc(t: ^testing.T) {
	yes := [?]string{"## Plan\nship it", "- one\n- two", "1. first", "use `odin test`", "**bold** move", "see [docs](https://x)", "| a | b |\n|---|---|", "> quoted"}
	no := [?]string{"hello there", "5 * 3 = 15", "line one\nline two", "#hashtag", "-1 degrees"}
	for s in yes do testing.expectf(t, user_text_is_markdown(s), "markdown: %q", s)
	for s in no do testing.expectf(t, !user_text_is_markdown(s), "plain: %q", s)
}

@(test)
test_bubble_markdown_keeps_breaks_and_hugs :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Single newlines stay line breaks: two lines are taller than one.
	_, one := user_text_measure("**a** b", 600, 14, 20)
	_, two := user_text_measure("**a**\nb", 600, 14, 20)
	testing.expectf(t, two > one + 10, "one line %v, two lines %v", one, two)
	// A short bold prompt hugs its text instead of taking the full width.
	w, _ := user_text_measure("**hi**", 600, 14, 20)
	testing.expectf(t, w > 0 && w < 100, "used width %v", w)
	// A code block takes the full width.
	cw, _ := user_text_measure("```\nx\n```", 600, 14, 20)
	testing.expect_value(t, cw, 600)
	// Chat replies still join a paragraph's lines.
	doc := words_parse("a\nb")
	testing.expect_value(t, len(doc.blocks), 1)
	testing.expect_value(t, doc.spans[0].text, "a b")
}
