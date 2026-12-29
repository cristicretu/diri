#+build darwin
package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// The chat under every skin, through the real app_frame (headless Metal): what is sized by its words
// still holds them after the skin, and with it the font, changed under it; and a message that waits
// can be read on whatever the skin puts behind it.

@(private = "file") CSK_W :: f32(1000)

@(private = "file")
csk_state :: proc() -> string {
	return strings.concatenate({`{"ev":"state","state":{"version":1,"prefs":{"onboarding_completed":true,"alerts_on":false,"sounds_on":false,"screensaver_off":true,"sidebar_width":244},"groups":[{"name":"web","path":"/tmp/csk/web"}],"threads":[`,
		`{"id":"t-skin","group_idx":0,"title":"Tidy the list","cwd":"/tmp/csk/web","model_id":"claude-opus-5-5","last_provider":"claude","running":true,"updated_at":1796700000,"messages":[`,
		`{"from_user":true,"text":"[Image 1][Image 2] does the new header line up with the old list here","att_refs":2,"attachments":["/tmp/csk/a.png","/tmp/csk/b.png"]},`,
		`{"text":"The header is set in one file and the list in another, so they drift."},`,
		`{"from_user":true,"text":"Which of the two is the right one?"},`,
		`{"text":"The **header**. The list has its own value in `, "`list.css`", ` and nothing else on the page reads it, so taking that line out is enough to make the two match on every screen that shows them."},`,
		`{"from_user":true,"text":"Then take that line out, open the page at three widths, and tell me which of the rows still wrap onto a second line and which ones fit where they did not before."},`,
		`{"text":""}],"queued":[`,
		`{"id":"q-1","prompt":"and check the footer","model_id":"claude-opus-5-5","steer":true},`,
		`{"id":"q-2","prompt":"read the table on the last page as well, its rows were set by hand and may use the old value too","model_id":"claude-opus-5-5"},`,
		`{"id":"q-3","prompt":"then stop there","model_id":"claude-opus-5-5"}]}]}}`}, context.temp_allocator)
}

@(private = "file")
Csk :: struct {home, saved: string, skin: Skin_Id}

@(private = "file")
csk_begin :: proc(t: ^testing.T, name: string) -> (s: Csk, ok: bool) {
	s.saved = test_home_save()
	s.home = fmt.aprintf("%s/../build/test-homes/%s-%d", #directory, name, os.get_pid())
	s.skin = g_app.skin
	wl_remove_tree(s.home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", s.home))
	os.set_env("HOME", s.home)
	g_marks_still, g_marks_still_fixed = true, true
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	skin_ensure_blades_fonts()
	app_init()
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	_ = daemon_client_apply_line(&g_app.client, csk_state())
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-skin"))
	return s, true
}

@(private = "file")
csk_end :: proc(s: Csk) {
	diri_os_headless_init(2.0, 1.0)
	csk_skin(s.skin)
	g_marks_still, g_marks_still_fixed = false, false
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	g_app.client.has_state = false
	g_app.agent_count, g_app.group_count, g_app.active_agent = 0, 0, -1
	chat_height_cache_destroy(&g_app.chat_h_cache)
	g_app.chat_h_cache = {}
	test_home_restore(s.saved)
	wl_remove_tree(s.home)
	delete(s.home)
}

// As picking it in Settings does: the font goes with it (skin_sync_platform leaves the platform's to tests).
@(private = "file")
csk_skin :: proc(id: Skin_Id) {
	g_app.skin = id
	themes_bump()
	_ = theme_current(&g_app)
	diri_os_set_ui_font(strings.clone_to_cstring(skin_spec(id).ui_font, context.temp_allocator))
}

// Every line of the person's messages ends inside its bubble, with the room on its right it has on its left.
@(private = "file")
csk_bubbles_hold :: proc(t: ^testing.T, what: string) {
	live := app_active_store_thread(&g_app)
	seen := 0
	for &row in g_msg_act.rows[:g_msg_act.row_count] {
		if !row.from_user do continue
		b := row.r
		b.h -= 16
		left, right := max(f32), min(f32)
		bottom := min(f32)
		for &r in g_app.words_wi.runs[:g_app.words_wi.run_count] {
			if r.r.y < b.y || r.r.y > b.y + b.h || r.r.x < b.x || r.r.x > b.x + b.w do continue
			left, right = min(left, r.r.x), max(right, r.r.x + measure_text(strings.trim_right_space(r.text), r.size_pt, r.style))
			bottom = max(bottom, r.r.y + r.r.h)
		}
		if right < left do continue
		seen += 1
		testing.expectf(t, right <= b.x + b.w - 13, "%s: message %d ends %.1f from its bubble's edge", what, row.mi, b.x + b.w - right)
		testing.expectf(t, bottom <= b.y + b.h - 4, "%s: message %d's last line ends %.1f above the bubble's", what, row.mi, b.y + b.h - bottom)
		lines := live.messages[row.mi].text
		if len(lines) < 80 do testing.expectf(t, right > b.x + b.w - 15, "%s: message %d leaves %.1f empty", what, row.mi, b.x + b.w - right)
	}
	testing.expectf(t, seen >= 2, "%s: %d messages checked", what, seen)
}

// The same for the ones that wait, by the letters drawn in them.
@(private = "file")
csk_waiting_hold :: proc(t: ^testing.T, what: string, n: i32) {
	cap: i32
	quads := diri_os_headless_quad_buf(&cap)[:n]
	hit := &g_app.composer_followup_hit
	testing.expectf(t, hit.row_count == 3, "%s: %d wait", what, hit.row_count)
	for &row in hit.rows[:hit.row_count] {
		b := row.r
		left, right, bottom := max(f32), min(f32), min(f32)
		for &q in quads {
			if q.kind != 1 || q.y + q.h * 0.5 < b.y || q.y + q.h * 0.5 > b.y + b.h || q.x < b.x || q.x > b.x + b.w do continue
			left, right, bottom = min(left, q.x), max(right, q.x + q.w), max(bottom, q.y + q.h)
		}
		testing.expectf(t, right > left && right <= b.x + b.w - QCHAT_PAD_X + 3, "%s: waiting %d ends %.1f from its edge", what, row.queue_idx, b.x + b.w - right)
		testing.expectf(t, bottom <= b.y + b.h - 4, "%s: waiting %d's last line ends %.1f above its edge", what, row.queue_idx, b.y + b.h - bottom)
		testing.expectf(t, left >= b.x + QCHAT_PAD_X - 3, "%s: waiting %d starts %.1f in", what, row.queue_idx, left - b.x)
	}
}

@(test)
test_messages_fit_their_bubbles_in_every_skin :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	s, ok := csk_begin(t, "chat-skin")
	defer csk_end(s)
	if !ok do return
	g_test_as_main = true // with the caches the app has
	defer g_test_as_main = false
	png, has := os.lookup_env("DIRI_CHAT_SKIN_PNG", context.allocator)
	defer delete(png)
	for zoom in ([]f32{1.0, 1.3}) {
		if !testing.expect(t, diri_os_headless_init(2.0, zoom), "Metal headless") do return
		for id in SKIN_BUILTIN_ORDER {
			csk_skin(id)
			_ = hot_frame(CSK_W)
			placed := g_app.chat_scroll.content_h // in the first frame already
			for _ in 0 ..< 40 do _ = hot_frame(CSK_W)
			f := hot_frame(CSK_W)
			what := fmt.tprintf("%v at %v", id, zoom)
			csk_bubbles_hold(t, what)
			csk_waiting_hold(t, what, f.quads)
			th := theme_current(&g_app)
			c := &g_app.chat_h_cache
			fresh := measure_chat_content_height(&g_app, &g_app.agents[g_app.active_agent], app_active_store_thread(&g_app), c.laid_w, c.laid_sm, &th, false, g_app.reply_inset)
			testing.expectf(t, abs(placed - fresh) < 0.6, "%s: the chat was placed %.1f high, measured from nothing it is %.1f", what, placed, fresh)
			if has {
				bg := theme_current(&g_app).surfaces[0]
				_ = diri_os_headless_render_png(fmt.ctprintf("%s-%v-%v.png", png, id, zoom), f.quads, CSK_W, HOT_H, &bg[0])
			}
		}
	}
}

// A dark skin with colours of its own, as a plugin brings one.
@(private = "file") CSK_PLUGIN :: `{"dark":true,"ui_font":"Verdana","materials":{"bubble":"balloon"},"colors":{"canvas_bg":"#20242C","panel_bg":"#262B35","text":"#E8ECF4","text_secondary":"#A9B2C3","text_muted":"#6C7588","user_bubble_bg":"#3A4254","user_bubble_border":"#465067"}}`

// The worst contrast `ink` has on the pixels of `r` (points, from a picture at 2x).
@(private = "file")
csk_contrast :: proc(px: []u8, pw: i32, ink: Color, r: Rect) -> f32 {
	worst := max(f32)
	for y in i32(r.y * 2) ..< i32((r.y + r.h) * 2) do for x in i32(r.x * 2) ..< i32((r.x + r.w) * 2) {
		o := int(y * pw + x) * 4
		if o < 0 || o + 3 >= len(px) do continue
		ground := Color{f32(px[o + 2]) / 255, f32(px[o + 1]) / 255, f32(px[o]) / 255, 1}
		worst = min(worst, contrast_ratio(color_over(ink, ground), ground))
	}
	return worst
}

// A message that waits, its dashes and the word beside it, against the pixels that are behind them.
@(test)
test_waiting_messages_can_be_read_in_every_skin :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	s, ok := csk_begin(t, "chat-skin-ink")
	defer csk_end(s)
	if !ok do return
	slot, reg, err := skin_plugin_register_mem("csk-dark", "Dark", transmute([]u8)string(CSK_PLUGIN))
	testing.expect(t, reg, err)
	was_slot, was_len, was_buf := g_app.skin_plugin_slot, g_app.skin_plugin_len, g_app.skin_plugin_buf
	g_app.skin_plugin_len = copy(g_app.skin_plugin_buf[:], "csk-dark")
	defer {
		g_app.skin_plugin_slot, g_app.skin_plugin_len, g_app.skin_plugin_buf = was_slot, was_len, was_buf
		skin_plugins_clear()
	}
	px := make([]u8, int(CSK_W * HOT_H) * 16)
	defer delete(px)
	png, has := os.lookup_env("DIRI_CHAT_SKIN_PNG", context.allocator)
	defer delete(png)
	for id in ([]Skin_Id{.Mac_OS_X_Aqua, .Classic_95, .Windows_7_Aero, .Linen_06, .Blades_05, .Cobalt_01, .Plugin}) {
		g_app.skin_plugin_slot = id == .Plugin ? slot : 0
		csk_skin(id)
		for _ in 0 ..< 40 do _ = hot_frame(CSK_W)
		f := hot_frame(CSK_W)
		cap: i32
		quads := diri_os_headless_quad_buf(&cap)[:f.quads]
		th := theme_current(&g_app)
		testing.expect_value(t, th.skin, id)
		bg := th.surfaces[0]
		path := has ? fmt.ctprintf("%s-ink-%v.png", png, id) : nil
		pw, _, drawn := bq_render(quads, CSK_W, HOT_H, (^[4]f32)(&bg), px, true, path)
		if !testing.expect(t, drawn && pw == i32(CSK_W * 2), "a picture at 2x") do return
		hit := &g_app.composer_followup_hit
		words, dashes, label := max(f32), max(f32), max(f32)
		n: [3]int
		for &q in quads {
			ink := Color{q.r, q.g, q.b, q.a}
			c := [2]f32{q.x + q.w * 0.5, q.y + q.h * 0.5}
			if q.kind == 1 && q.r + q.g + q.b == 0 && q.a <= INK_SHADOW do continue // the shade under a light letter
			if q.kind == 1 && rect_contains(hit.steer_r, c.x, c.y) {
				label = min(label, csk_contrast(px, pw, ink, Rect{hit.steer_r.x - 24, q.y, 16, q.h}))
				n[0] += 1
			}
			for &row in hit.rows[:hit.row_count] {
				b := row.r
				if row.queue_idx == 0 do continue // steered: drawn as a sent one
				if q.kind == 1 && rect_contains(b, c.x, c.y) {
					words = min(words, csk_contrast(px, pw, ink, Rect{b.x + 4, q.y, 6, q.h}))
					n[1] += 1
				}
				if q.kind == 0 && q.w == 1 && q.h < 8 && abs(c.x - b.x - 0.5) < 0.1 && c.y > b.y && c.y < b.y + b.h {
					dashes = min(dashes, csk_contrast(px, pw, ink, Rect{b.x - 4, q.y, 2, q.h}), csk_contrast(px, pw, ink, Rect{b.x + 4, q.y, 2, q.h}))
					n[2] += 1
				}
			}
		}
		testing.expectf(t, n[0] > 0 && n[1] > 10 && n[2] > 1, "%v: found the word, the messages and the dashes: %v", id, n)
		testing.expectf(t, words >= 4.5, "%v: a waiting message's words have %.2f to 1", id, words)
		testing.expectf(t, dashes >= 3, "%v: its dashes have %.2f to 1", id, dashes)
		testing.expectf(t, label >= 3, "%v: the word beside it has %.2f to 1", id, label)
		if has do fmt.printfln("%v: words %.2f, dashes %.2f, label %.2f", id, words, dashes, label)
	}
}

// What is kept of text that was laid out, asked for again under another font.
@(test)
test_kept_layouts_are_made_again_for_another_font :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	skin_ensure_blades_fonts()
	was := g_app.skin
	defer csk_skin(was)
	defer g_test_as_main = false

	line := "Read the next invoice, compare it with the ledger, and say which lines do not add up before you change anything in the store. "
	long := strings.repeat(strings.concatenate({line, line, "\n\n"}, context.temp_allocator), 24, context.temp_allocator)
	chips := inline_refs_to_runes("[Image 1][Image 2] does the new header line up with the old list here", {"/a.png", "/b.png"})
	live := Store_Thread{id = "t-err", last_error = strings.repeat(line, 2, context.temp_allocator), model_id = "claude-opus-5-5"}
	th: Theme
	sm := size_metrics_chat(.Default)
	table: Note_Table_Geom
	defer delete(table.row_h)
	fresh_table: Note_Table_Geom
	defer delete(fresh_table.row_h)
	kept, fresh: [dynamic]Composer_Wrapped_Line
	defer {delete(kept); delete(fresh)}
	moved := 0 // how many came out different: the fonts do differ
	last: [6]f32
	for id in ([]Skin_Id{.Default, .Mac_OS_X_Aqua, .Blades_05, .Classic_95, .Cobalt_01, .Default}) {
		csk_skin(id)
		now: [6]f32
		for text, i in ([]string{chips, line}) {
			g_test_as_main = true
			w, h := user_text_measure(text, 520, 14, 20)
			g_test_as_main = false
			fw, fh := user_text_measure(text, 520, 14, 20)
			testing.expectf(t, w == fw && h == fh, "%v: a message is %.1f x %.1f, not %.1f x %.1f", id, fw, fh, w, h)
			now[i] = w
		}

		clear(&kept)
		clear(&fresh)
		g_test_as_main = true
		composer_wrap_lines(long, 520, 14, &kept)
		g_test_as_main = false
		composer_wrap_lines(long, 520, 14, &fresh)
		same := len(kept) == len(fresh)
		if same do for l, i in fresh do same &&= kept[i] == l
		testing.expectf(t, same, "%v: the message box breaks its lines where they fit", id)
		now[2] = f32(len(fresh)) + f32(fresh[1].end) / 1000

		h := words_layout_or_draw_metal(nil, long, false, 0, 0, 340, sm, &th, false, "", "", -1, -1, true)
		fh := words_layout_or_draw_metal(nil, strings.clone(long, context.temp_allocator), false, 0, 0, 340, sm, &th, false, "", "", -1, -1, true)
		testing.expectf(t, h == fh, "%v: a long reply is %.1f high, not %.1f", id, fh, h)
		now[3] = h

		e, fe := chat_error_layout(&g_app, &live, 520, 14), chat_error_layout(&g_app, &live, 520.01, 14)
		if !testing.expect(t, len(e.lines) > 0 && len(fe.lines) > 0) do return
		testing.expectf(t, e.lines[0] == fe.lines[0], "%v: an error's first line is %v, not %v", id, fe.lines[0], e.lines[0])
		now[4] = e.lines[0].width

		rows := "Rule | Value\nRounding happens once at the end of the invoice | to the cent, in the currency of the account it is billed to"
		note_table_relayout(&table, rows, {}, 420, 14, 20, &th)
		fresh_table.key = 0
		note_table_relayout(&fresh_table, rows, {}, 420, 14, 20, &th)
		testing.expectf(t, table.col_w == fresh_table.col_w && table.grid_h == fresh_table.grid_h, "%v: a note's table has its columns", id)
		now[5] = table.col_w[0]
		for v, i in now do if v != last[i] && last[i] != 0 do moved |= 1 << u32(i)
		last = now
	}
	testing.expectf(t, moved == 0b111111, "every one of them has another size in another font (%b)", moved)
}
