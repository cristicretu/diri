package diri

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"

// ── Words measured ahead ─────────────────────────────────────────────────────
// Opening a chat for the first time measures every word in it with CoreText to know how tall it is:
// 15 ms for a typical chat, 120 ms for a long one, all inside the frame that should show it. The
// widths are kept (platform_macos.m, g_width_cache), so here a low-priority thread measures the
// words of chats that aren't open yet, newest text first seen first, and the result is saved to
// ~/.diri-odin/text-widths (hashes and widths, no text) for the next launch. For the newest text of
// a chat, what opening it shows, the words' glyphs are kept too (in memory only).

WIDTH_WARM_GAP_SEC :: 1.0
WIDTH_WARM_CHAT_MAX :: 2 << 20 // bytes of one chat, newest messages first
WIDTH_WARM_GLYPHS_MAX :: 48 << 10 // of those, how much also keeps its glyphs

@(private = "file")
Width_Warm_Msg :: struct {
	text: string,
	user: bool,
}

// What a chat was last measured as. Another text size measures other words, and another pixel scale
// draws other glyphs, so either goes through it again.
@(private = "file")
Width_Warm_Seen :: struct {
	sig:         u64, // how much of it there was
	body_pt:     f32,
	scale:       f32,
	ui_font_gen: u32,
}

@(private = "file")
Width_Warm :: struct {
	seen:      map[u64]Width_Warm_Seen, // by thread id hash
	in_flight: bool,
	next_sec:  f64,
	msgs:      [dynamic]Width_Warm_Msg, // the worker's while in_flight
	body_pt:   f32,
	path:      cstring,
}

@(private = "file")
g_ww: Width_Warm
@(thread_local)
g_ww_glyphs: bool // also keep the glyphs of what width_warm_text measures

width_warm_load :: proc() {
	g_ww.path = strings.clone_to_cstring(strings.concatenate({diri_data_dir(context.temp_allocator), "/text-widths"}, context.temp_allocator))
	_ = diri_os_widths_load(g_ww.path)
	diri_os_set_will_quit_fn(proc "c" (_: rawptr) {
		context = runtime.default_context()
		diff_picture_shutdown()
		thread_drafts_flush(&g_app) // thread_drafts.odin
		analytics_flush() // analytics.odin
		_ = diri_os_widths_save(g_ww.path, 200)
	})
}

// Once per frame: hands the next chat with unmeasured text to the worker. A chat that finishes in
// the background draws a frame (its sidebar row changes), which gets it measured before it's opened.
width_warm_tick :: proc(app: ^App_State) {
	if g_ww.path == nil || g_ww.in_flight || app.elapsed_sec < g_ww.next_sec || !app.client.has_state do return
	g_ww.next_sec = app.elapsed_sec + WIDTH_WARM_GAP_SEC
	body_pt := size_metrics_chat(app.size_tier).body_pt
	t := width_warm_next(&g_ww.seen, app.client.state.threads[:], app_active_thread_id(app), body_pt, diri_os_pixel_scale())
	if t == nil do return
	size := 0
	#reverse for &m in t.messages {
		if size += len(m.text); size > WIDTH_WARM_CHAT_MAX do break
		if len(m.text) > 0 do append(&g_ww.msgs, Width_Warm_Msg{strings.clone(m.text), m.from_user})
	}
	g_ww.body_pt = body_pt
	g_ww.in_flight = true
	diri_os_dispatch_async_low(width_warm_work, width_warm_done, nil)
}

// The next chat to measure, noted as done; nil when none needs it.
@(private = "file")
width_warm_next :: proc(seen: ^map[u64]Width_Warm_Seen, threads: []Store_Thread, active: string, body_pt, scale: f32) -> ^Store_Thread {
	width_warm_forget_closed(seen, threads)
	for &t in threads {
		if t.running || len(t.messages) == 0 || t.load_from > 0 || t.id == active do continue
		key := ca_mark_key_for(t.id)
		last := &t.messages[len(t.messages) - 1]
		now := Width_Warm_Seen{u64(len(t.messages)) << 32 | u64(len(last.text)) | 1, body_pt, scale, g_ui_font_gen}
		if seen[key] == now do continue
		seen[key] = now
		return &t
	}
	return nil
}

// Closed chats leave the list once there are more of them than open ones.
@(private = "file")
width_warm_forget_closed :: proc(seen: ^map[u64]Width_Warm_Seen, threads: []Store_Thread) {
	if len(seen) <= 2 * len(threads) + 16 do return
	keep := make(map[u64]Width_Warm_Seen, len(threads), context.temp_allocator)
	for &t in threads {
		key := ca_mark_key_for(t.id)
		if s, ok := seen[key]; ok do keep[key] = s
	}
	clear(seen)
	for k, s in keep do seen[k] = s
}

@(private = "file")
width_warm_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	size := 0
	for &m in g_ww.msgs {
		size += len(m.text)
		g_ww_glyphs = size <= WIDTH_WARM_GLYPHS_MAX
		_ = width_warm_text(m.text, m.user, g_ww.body_pt)
		delete(m.text)
		free_all(context.temp_allocator)
	}
	clear(&g_ww.msgs)
	_ = diri_os_widths_save(g_ww.path, 2000)
}

@(private = "file")
width_warm_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_ww.in_flight = false
	g_ww.next_sec = 0
	diri_os_glyphs_ahead()
	width_warm_tick(&g_app) // straight on to the next one, without drawing
}

// Measures the words of one message at the sizes and styles the chat draws them in
// (words_layout_or_draw_whole, user_text_layout). Returns how many were new.
width_warm_text :: proc(text: string, user: bool, body_pt: f32) -> (added: int) {
	if user do return width_warm_words(text_lf(text), body_pt, .Regular)
	doc := words_parse(text, false, context.temp_allocator)
	for b in doc.blocks {
		pt, base := body_pt, Font_Style.Regular
		#partial switch b.kind {
		case .Heading:
			base = .Semibold
			switch b.level {
			case 1: pt = 18.5
			case 2: pt = 16.0
			case 3: pt = 14.5
			case:   pt = 13.5
			}
		case .Footnote_Def: pt = body_pt - 1.0
		case .Table:
			for ci in b.cell_start ..< min(b.cell_start + max(1, b.table_rows) * max(1, b.table_cols), len(doc.table_cell_spans)) {
				r := doc.table_cell_spans[ci]
				st := ci < b.cell_start + max(1, b.table_cols) ? Font_Style.Semibold : Font_Style.Regular
				for sp in doc.spans[r.start:r.start + r.count] {
					added += width_warm_word(sp.text, body_pt - 0.5, words_span_font(sp.flags, st)) // column widths
					added += width_warm_words(sp.text, body_pt - 0.5, words_span_font(sp.flags, st))
				}
			}
			continue
		}
		for sp in doc.spans[b.span_start:b.span_start + b.span_count] {
			added += width_warm_words(sp.text, pt, words_span_font(sp.flags, base))
		}
	}
	return
}

@(private = "file")
width_warm_word :: proc(w: string, pt: f32, style: Font_Style) -> int {
	if len(w) == 0 || style == .Mono do return 0 // code is fixed width
	return diri_os_width_warm(raw_data(w), i32(len(w)), pt, i32(style), g_ww_glyphs) ? 1 : 0
}

@(private = "file")
width_warm_words :: proc(s: string, pt: f32, style: Font_Style) -> (added: int) {
	start := 0
	for i in 0 ..= len(s) {
		if i < len(s) && s[i] != ' ' && s[i] != '\t' && s[i] != '\n' && s[i] != '\r' do continue
		added += width_warm_word(s[start:i], pt, style)
		start = i + 1
	}
	return
}

@(test)
test_width_warm_matches_measuring :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return // shaping is quick there: nothing is kept (plat_common.c)
	msg := "## Warmup zqx heading\n\nPlain zqxone, **zqxbold**, *zqxital* and `zqxcode`.\n\n| Zqxa | B |\n|---|---|\n| zqxcell two | 2 |\n"
	testing.expect(t, width_warm_text(msg, false, 13.5) > 8, "new words")
	testing.expect_value(t, width_warm_text(msg, false, 13.5), 0)
	// The background width is the one drawing uses: a word measured by drawing it agrees.
	for st in ([]Font_Style{.Regular, .Semibold, .Italic}) {
		w := "zqxsame"
		testing.expect(t, diri_os_width_warm(raw_data(w), i32(len(w)), 13.5, i32(st), true), "measured")
		warm := measure_text(w, 13.5, st)
		drawn: f32
		g: [64]Shaped_Glyph
		_ = diri_os_shape_text(raw_data(w), i32(len(w)), 13.5, i32(st), 0, raw_data(g[:]), len(g), &drawn)
		testing.expect_value(t, drawn, warm)
	}
}

@(test)
test_widths_survive_a_restart :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return // shaping is quick there: nothing is kept (plat_common.c)
	path := strings.clone_to_cstring(strings.concatenate({diri_data_dir(context.temp_allocator), "/text-widths-test"}, context.temp_allocator), context.temp_allocator)
	w := "zqxkept"
	_ = diri_os_width_warm(raw_data(w), i32(len(w)), 13.5, 0, false)
	testing.expect(t, diri_os_widths_save(path, 1), "saved")
	testing.expect(t, diri_os_widths_load(path) > 0, "read back")
	testing.expect(t, !diri_os_widths_save(path, 1000), "nothing much new: not written again")
}

// A chat is measured again at another text size and for another screen, and closed chats are forgotten.
@(test)
test_width_warm_again_at_another_size :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	seen := make(map[u64]Width_Warm_Seen)
	defer delete(seen)
	msg := [1]Store_Message{{text = "words"}}
	threads: [40]Store_Thread
	for &th, i in threads {
		th.id = fmt.tprintf("ww-%d", i)
		th.messages = slice.into_dynamic(msg[:])
		resize(&th.messages, 1)
	}
	compact, normal := size_metrics(.Compact).body_pt, size_metrics(.Default).body_pt
	all :: proc(seen: ^map[u64]Width_Warm_Seen, threads: []Store_Thread, pt, scale: f32) -> (n: int) {
		for width_warm_next(seen, threads, "ww-0", pt, scale) != nil do n += 1
		return
	}
	testing.expect_value(t, all(&seen, threads[:2], compact, 2), 1) // not the open one
	testing.expect_value(t, all(&seen, threads[:2], compact, 2), 0)
	testing.expect_value(t, all(&seen, threads[:2], normal, 2), 1)
	testing.expect_value(t, all(&seen, threads[:2], normal, 1), 1)
	testing.expect_value(t, all(&seen, threads[:2], normal, 1), 0)
	_ = all(&seen, threads[:], normal, 1)
	testing.expect_value(t, len(seen), 39)
	testing.expect_value(t, all(&seen, threads[:3], normal, 1), 0)
	testing.expectf(t, len(seen) <= 3, "closed chats are forgotten (%d kept)", len(seen))
}

// Another pixel scale empties the list of glyphs to draw ahead; going through the words again fills it.
@(test)
test_glyphs_ahead_follow_the_pixel_scale :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin {
		sync.mutex_lock(&g_dterm_test_mu) // one atlas and one scale for every drawing test
		defer sync.mutex_unlock(&g_dterm_test_mu)
		if !diri_os_headless_init(2.0, 1.0) do return
		defer diri_os_headless_init(2.0, 1.0)
		_ = diri_os_headless_init(1.0, 1.0)
		w := "zqxahead"
		testing.expect(t, diri_os_width_warm(raw_data(w), i32(len(w)), 13.5, 0, true), "new word")
		n := diri_os_glyphs_ahead_count()
		testing.expect(t, n > 0, "its glyphs are listed")
		testing.expect(t, !diri_os_width_warm(raw_data(w), i32(len(w)), 13.5, 0, true), "known word")
		testing.expect_value(t, diri_os_glyphs_ahead_count(), n)
		_ = diri_os_headless_init(2.0, 1.0)
		testing.expect_value(t, diri_os_glyphs_ahead_count(), 0)
		testing.expect(t, !diri_os_width_warm(raw_data(w), i32(len(w)), 13.5, 0, true), "its width is still good")
		testing.expect(t, diri_os_glyphs_ahead_count() > 0, "listed again for this screen")
	}
}
