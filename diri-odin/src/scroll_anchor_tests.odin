package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// What is being read stays where it is, through the real app_frame (headless Metal): resizes, a split,
// a diff whose hidden lines are opened, a toggle in a note. Scrolling is done with events and places are
// read from what was drawn, so the same scenes can be run against an older build.
//
// DIRI_SCROLL_PNG=<dir> also writes each step as a PNG.

@(private = "file")
g_sat: struct {
	w, h: f32,
	qc:   i32,
	bg:   [4]f32,
	png:  string,
}

@(private = "file")
sat_frame :: proc(events: []Event = nil) {
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), g_sat.w, g_sat.h, 1.0 / 60, quads, qcap, &g_sat.qc, &g_sat.bg, &dark, &ime)
}

@(private = "file")
sat_shot :: proc(name: string, n: int) {
	if len(g_sat.png) == 0 do return
	bg := g_sat.bg
	bg[3] = 1
	path := fmt.tprintf("%s/%s-%03d.png", g_sat.png, name, n)
	_ = diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), g_sat.qc, g_sat.w, g_sat.h, &bg[0])
}

@(private = "file")
sat_wheel :: proc(x, y, dy: f32) {
	ev := [1]Event{{kind = .Scroll, x = x, y = y, dy = dy}}
	sat_frame(ev[:])
	sat_frame()
}

// Screen y of the word `s`, as last drawn.
@(private = "file")
sat_text_y :: proc(s: string) -> (y: f32, ok: bool) {
	wi := &g_app.words_wi
	for r in wi.runs[:wi.run_count] do if r.text == s do return r.r.y, true
	return
}

// Scrolls up from the end until the text is at `to`.
@(private = "file")
sat_read_at :: proc(x, y: f32, s: string, to: f32) -> bool {
	sat_wheel(x, y, -100000)
	for _ in 0 ..< 400 {
		if at, ok := sat_text_y(s); ok && at > 60 {
			sat_wheel(x, y, to - at)
			at, ok = sat_text_y(s)
			return ok && abs(at - to) < 0.6
		}
		sat_wheel(x, y, 60)
	}
	return false
}

@(private = "file")
Sat_Home :: struct {
	saved: string,
	home:  string,
}

@(private = "file")
sat_begin :: proc(name: string, w, h: f32) -> (s: Sat_Home) {
	s.saved = test_home_save()
	s.home = fmt.aprintf("%s/../build/test-homes/scroll-%s-%d", #directory, name, os.get_pid())
	wl_remove_tree(s.home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", s.home))
	diri_os_wake_owner_only(true)
	os.set_env("HOME", s.home)
	png, has := os.lookup_env("DIRI_SCROLL_PNG", context.allocator)
	if has do _ = os.make_directory_all(png)
	g_sat = {w = w, h = h, png = has ? png : ""}
	return
}

@(private = "file")
sat_end :: proc(s: ^Sat_Home) {
	diri_os_wake_owner_only(false)
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	g_app.client.has_state = false
	g_app.splits = {}
	for &c in g_split_h_cache {
		chat_height_cache_destroy(&c)
		c = {}
	}
	wl_remove_tree(s.home)
	delete(s.home)
	delete(g_sat.png)
	g_sat = {}
	test_home_restore(s.saved)
}

// A chat with a reply much taller than the window in the middle of it, and a short one to switch to.
@(private = "file")
sat_chat :: proc(home: string) -> bool {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5"}},"groups":[{{"name":"parser","path":"%s/parser"}}],"threads":[`, home)
	for id, ti in ([2]string{"a-long", "a-short"}) {
		if ti > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":"%s","group_idx":0,"title":"%s","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":1,"messages":[`, id, ti == 0 ? "How the parser recovers" : "Rename a flag", home)
		for mi in 0 ..< (ti == 0 ? 24 : 2) {
			if mi > 0 do strings.write_byte(&b, ',')
			if mi % 2 == 0 {
				fmt.sbprintf(&b, `{{"from_user":true,"model_id":"claude-opus-5-5","text":"Question %d: what happens when a line ends early?","steps":[]}}`, mi)
				continue
			}
			fmt.sbprintf(&b, `{{"from_user":false,"model_id":"claude-opus-5-5","steps":[],"text":"`)
			for p in 1 ..= (mi == 13 ? 16 : 2 + mi % 4) {
				if p > 1 do strings.write_string(&b, `\n\n`)
				fmt.sbprintf(&b, "Step %d.%d keeps a small table of open blocks and closes them when the indentation drops.", mi, p)
				for _ in 0 ..< p % 4 do strings.write_string(&b, " Each line is measured once, and the wrapped height is kept for that width, so scrolling back does not lay it out again.")
				if mi == 13 do for _ in 0 ..< p do strings.write_string(&b, " Every time.") // lines that end all over: some wrap at one width only
			}
			strings.write_string(&b, `"}`)
		}
		strings.write_string(&b, "]}")
	}
	// And one whose reply is drafts in code blocks, each a line too long for the window.
	fmt.sbprintf(&b, `,{{"id":"a-code","group_idx":0,"title":"Draft the emails","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":1,"messages":[{{"from_user":true,"model_id":"claude-opus-5-5","text":"Draft them all.","steps":[]}},{{"from_user":false,"model_id":"claude-opus-5-5","steps":[],"text":"`, home)
	for p in 1 ..= SAT_DRAFTS {
		if p > 1 do strings.write_string(&b, `\n\n`)
		fmt.sbprintf(&b, "Draft%d is for another team.\\n\\n```text\\nHello,\\n%s\\n```", p, strings.repeat("the review moves to Thursday and the numbers come along ", 8, context.temp_allocator))
	}
	strings.write_string(&b, `"}]}`)
	strings.write_string(&b, "]}")
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if os.write_entire_file(path, transmute([]u8)strings.to_string(b)) != nil do return false
	app_init()
	store_state_destroy(&g_app.client.state)
	if !store_state_load(path, &g_app.client.state) do return false
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "a-long"))
	for _ in 0 ..< 60 do sat_frame() // the whole chat is laid out
	return true
}

SAT_STEPS :: 20

// Narrows the window in 20 steps and widens it again. Returns how far the text went from where it was,
// at most and in the end.
@(private = "file")
sat_resize :: proc(name, s: string, step: f32) -> (most, last: f32) {
	y0, _ := sat_text_y(s)
	places := strings.builder_make() // temp memory goes with every frame
	defer strings.builder_destroy(&places)
	defer if len(g_sat.png) > 0 do sat_write(fmt.tprintf("%s/%s.txt", g_sat.png, name), strings.to_string(places))
	fmt.sbprintfln(&places, "0 %.1f %.1f", g_sat.w, y0)
	for i in 0 ..< SAT_STEPS * 2 {
		sat_shot(name, i)
		g_sat.w += i < SAT_STEPS ? -step : step
		sat_frame()
		y, ok := sat_text_y(s)
		last = ok ? y - y0 : 1e6
		fmt.sbprintfln(&places, "%d %.1f %.1f", i + 1, g_sat.w, ok ? y : -9999)
		most = max(most, abs(last))
	}
	sat_shot(name, SAT_STEPS * 2)
	return
}

@(test)
test_chat_holds_the_line_being_read_while_the_window_resizes :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	s := sat_begin("chat", 960, 800)
	defer sat_end(&s)
	if !testing.expect(t, sat_chat(s.home), "fixture") do return
	top := g_app.words_wi.clip_vp.y

	// A question in view, and the start of the long reply under it.
	if !testing.expect(t, sat_read_at(600, 300, "12:", top + 60), "reading a question") do return
	most, last := sat_resize("chat-question", "12:", 12)
	testing.expectf(t, most < 0.6, "a question in view moved %.1f pt over 20 steps narrower and 20 wider (%.1f at the end)", most, last)

	// In the middle of a reply that fills the window: its top says nothing about what is being read.
	if !testing.expect(t, sat_read_at(600, 300, "13.9", top + 2), "reading the middle of a reply") do return
	most, last = sat_resize("chat-reply", "13.9", 12)
	testing.expectf(t, most < 1.5, "the paragraph at the top of the view moved %.1f pt over 20 steps narrower and 20 wider (%.1f at the end)", most, last)

	// From a width where the reply isn't indented or only a little, to one where it is more (the column can
	// stay as wide as it was) or fully (chat_column.odin): the place is looked up as it was wrapped before.
	for to in ([2]f32{-12, -100}) do for w := f32(950); w <= 1010; w += 4 {
		g_sat.w = w
		for _ in 0 ..< 3 do sat_frame()
		if !testing.expect(t, sat_read_at(600, 300, "13.9", top + 2), "reading the middle of a reply") do return
		y0, _ := sat_text_y("13.9")
		g_sat.w = w + to
		sat_frame()
		y, ok := sat_text_y("13.9")
		testing.expectf(t, ok && abs(y - y0) < 1.5, "from %.0f pt to %.0f: the paragraph at the top went from %.1f to %.1f (shown %v)", w, w + to, y0, y, ok)
	}
	g_sat.w = 960
	for _ in 0 ..< 3 do sat_frame()
	if !testing.expect(t, sat_read_at(600, 300, "13.9", top + 2), "reading the middle of a reply") do return

	// Resized while another chat was open.
	y0, _ := sat_text_y("13.9")
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "a-short"))
	sat_frame()
	g_sat.w = 720
	for _ in 0 ..< 3 do sat_frame()
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "a-long"))
	sat_frame()
	y, ok := sat_text_y("13.9") // the sliver of the paragraph above the line grows with it: far less than a line (21)
	testing.expectf(t, ok && abs(y - y0) < 2.5, "back in the chat after a resize elsewhere: %.1f, was %.1f (shown %v)", y, y0, ok)
}

@(test)
test_split_chat_holds_the_line_being_read_while_the_window_resizes :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	s := sat_begin("split", 1500, 800)
	defer sat_end(&s)
	if !testing.expect(t, sat_chat(s.home), "fixture") do return
	layout_restore_from_bytes(&g_app, transmute([]u8)string(`{"version":1,"sidebar_open":true,"splits":[{"focused":0,"panes":[{"k":"chat","id":"a-long"},{"k":"chat","id":"a-short"}],"tree":{"d":"row","r":0.6,"a":{"p":0},"b":{"p":1}}}]}`))
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "a-long"))
	for _ in 0 ..< 30 do sat_frame()
	if !testing.expect(t, g_app.splits[0].active, "split restored") do return
	top := g_app.split_vis.pane_vp_rects[0].y

	if !testing.expect(t, sat_read_at(600, 300, "12:", top + 60), "reading a question") do return
	most, last := sat_resize("split-question", "12:", 20)
	testing.expectf(t, most < 0.6, "a question in view moved %.1f pt (%.1f at the end)", most, last)
	if !testing.expect(t, sat_read_at(600, 300, "13.9", top + 2), "reading the middle of a reply") do return
	most, last = sat_resize("split-reply", "13.9", 20)
	testing.expectf(t, most < 1.5, "the paragraph at the top of the view moved %.1f pt (%.1f at the end)", most, last)

	// The divider, and a reply above that changes.
	y0, _ := sat_text_y("13.9")
	for i in 0 ..< 10 {
		g_app.splits[0].nodes[0].ratio -= 0.02
		sat_frame()
	}
	th := &g_app.client.state.threads[store_find_thread(&g_app.client.state, "a-long")]
	grown := strings.concatenate({th.messages[3].text, "\n\nOne more paragraph.\n\nAnd another."})
	delete(th.messages[3].text)
	th.messages[3].text = grown
	for _ in 0 ..< 3 do sat_frame()
	y, ok := sat_text_y("13.9")
	testing.expectf(t, ok && abs(y - y0) < 1.5, "after the divider and a longer reply above: %.1f, was %.1f (shown %v)", y, y0, ok)
}

// ── Wrap on a code block ─────────────────────────────────────────────────────

SAT_DRAFTS :: 12

// Scrolls by `dy` and clicks Wrap on the last block clear of the composer, in the same batch of events
// as a fling does. Returns how far the block went from where the scroll put it, and how much the chat grew.
@(private = "file")
sat_wrap_click :: proc(t: ^testing.T, sa: ^Scroll_Area, dy: f32) -> (moved, grew: f32) {
	wi := &g_app.words_wi
	c: Rect
	for cp in wi.copies[:wi.copy_count] do if cp.r.y < wi.clip_vp.y + wi.clip_vp.h - 120 do c = cp.r
	if !testing.expect(t, c.w > 0, "a block on screen") do return
	over := [1]Event{{kind = .Mouse_Move, x = c.x - 200, y = c.y + 12}}
	sat_frame(over[:])
	sat_frame()
	if !testing.expect_value(t, wi.wrap_count, 1) do return
	w, key, h := wi.wraps[0].r, wi.wraps[0].key, sa.content_h
	x, y := w.x + w.w * 0.5, w.y + w.h * 0.5
	on := code_wrap_on(key)
	ev := [3]Event{{kind = .Scroll, x = x, y = y, dy = dy}, {kind = .Mouse_Down, x = x, y = y + dy, key = Key_Code(1)}, {kind = .Mouse_Up, x = x, y = y + dy}}
	sat_frame(dy != 0 ? ev[:] : ev[1:])
	testing.expect(t, code_wrap_on(key) != on, "the click reached Wrap")
	for _ in 0 ..< 3 do sat_frame()
	moved = 1e6
	for cp in wi.copies[:wi.copy_count] do if abs(cp.r.y - (c.y + dy)) < abs(moved) do moved = cp.r.y - (c.y + dy)
	return moved, sa.content_h - h
}

// Wraps or unwraps every draft. They start wrapped; a test that unwraps them wraps them again when
// it is done: Wrap lasts for the app run.
@(private = "file")
sat_wrap_all :: proc(on: bool) {
	th := &g_app.client.state.threads[store_find_thread(&g_app.client.state, "a-code")]
	m := &th.messages[1]
	g_code_wrap_text = code_wrap_text_key(th.id, m)
	defer g_code_wrap_text = 0
	for at := 0; at < len(m.text); {
		i := strings.index(m.text[at:], "```text")
		if i < 0 do break
		key := code_wrap_key(at + i)
		if code_wrap_on(key) != on do code_wrap_toggle(key)
		at += i + 7
	}
}

@(test)
test_chat_wrap_keeps_the_block_under_the_pointer :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	s := sat_begin("wrap", 960, 800)
	defer sat_end(&s)
	if !testing.expect(t, sat_chat(s.home), "fixture") do return
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "a-code"))
	sat_wrap_all(false)
	defer sat_wrap_all(true)
	for _ in 0 ..< 30 do sat_frame()

	// Following the end: the block stays, and the chat grows below it.
	moved, grew := sat_wrap_click(t, &g_app.chat_scroll, 0)
	testing.expectf(t, abs(moved) < 0.6 && grew > 60, "at the end: moved %.1f, grew %.1f", moved, grew)
	testing.expect(t, !chat_following(&g_app.chat_follow), "reading, its end is out of view")
	// Scrolled in the same batch of events as the click.
	sat_wheel(600, 300, 400)
	moved, grew = sat_wrap_click(t, &g_app.chat_scroll, 40)
	testing.expectf(t, abs(moved) < 0.6 && grew > 60, "after a scroll: moved %.1f, grew %.1f", moved, grew)

	// Wrapped blocks above the line being read, in the same reply, at every width.
	sat_wrap_all(true)
	for _ in 0 ..< 3 do sat_frame()
	if !testing.expect(t, sat_read_at(600, 300, "Draft7", g_app.words_wi.clip_vp.y + 2), "reading the middle of a reply") do return
	most, last := sat_resize("chat-wrapped", "Draft7", 12)
	testing.expectf(t, most < 1.5, "the line at the top of the view moved %.1f pt over 20 steps narrower and 20 wider (%.1f at the end)", most, last)
}

@(test)
test_split_chat_wrap_keeps_the_block_under_the_pointer :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	s := sat_begin("split-wrap", 1500, 800)
	defer sat_end(&s)
	if !testing.expect(t, sat_chat(s.home), "fixture") do return
	layout_restore_from_bytes(&g_app, transmute([]u8)string(`{"version":1,"sidebar_open":true,"splits":[{"focused":0,"panes":[{"k":"chat","id":"a-code"},{"k":"chat","id":"a-short"}],"tree":{"d":"row","r":0.6,"a":{"p":0},"b":{"p":1}}}]}`))
	ai := find_agent_idx_by_id(&g_app, "a-code")
	select_agent(&g_app, ai)
	sat_wrap_all(false)
	defer sat_wrap_all(true)
	for _ in 0 ..< 30 do sat_frame()
	if !testing.expect(t, g_app.splits[0].active, "split restored") do return
	sa := &g_app.split_vis.pane_scrolls[0]
	testing.expect(t, g_app.agents[ai].saved_follow, "the pane follows its end")
	moved, grew := sat_wrap_click(t, sa, 0)
	testing.expectf(t, abs(moved) < 0.6 && grew > 60, "at the end: moved %.1f, grew %.1f", moved, grew)
	testing.expect(t, !g_app.agents[ai].saved_follow, "reading, its end is out of view")
	// Unwrapped, the end is in view again and the pane follows it.
	_, grew = sat_wrap_click(t, sa, 0)
	testing.expect(t, grew < -60, "unwrapped")
	testing.expect(t, g_app.agents[ai].saved_follow, "follows again")
}

// ── Past the end ─────────────────────────────────────────────────────────────

@(test)
test_chat_stretches_past_its_end_and_goes_back_to_idle :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	s := sat_begin("stretch", 960, 620)
	defer sat_end(&s)
	if !testing.expect(t, sat_chat(s.home), "fixture") do return
	y0, ok := sat_text_y("23.5")
	if !testing.expect(t, ok, "the last reply shows") do return
	n := 0
	pull :: proc(n: ^int, dy: f32, ph: i32) -> f32 {
		sat_shot("stretch", n^)
		n^ += 1
		ev := [1]Event{{kind = .Scroll, x = 600, y = 300, dy = dy, phase = ph, key = Key_Code(1)}}
		if ph == 0 do sat_frame()
		else do sat_frame(ev[:])
		y, _ := sat_text_y("23.5")
		return y
	}
	prev := y0
	for k in 0 ..< 12 { // fingers up the trackpad, past the end
		y := pull(&n, -18, k == 0 ? 1 : 2)
		testing.expectf(t, y < prev && prev - y < 18, "pull %d: %.1f after %.1f", k, y, prev)
		prev = y
	}
	testing.expectf(t, y0 - prev > 60, "the chat went %.0f pt past its end", y0 - prev)
	_ = pull(&n, 0, 3)
	for _ in 0 ..< 60 {
		y := pull(&n, 0, 0)
		testing.expect(t, y >= prev - 0.01 && y <= y0 + 0.01, "straight back")
		prev = y
	}
	testing.expectf(t, abs(prev - y0) < 0.01, "back where it was: %.2f, was %.2f", prev, y0)
	testing.expect(t, !scroll_area_step(&g_app.chat_scroll, 500, 1.0 / 60) && g_app.chat_scroll.over == 0 && chat_following(&g_app.chat_follow), "nothing left to draw, still following")
}

// ── Changes ──────────────────────────────────────────────────────────────────

@(private = "file")
sat_write :: proc(path, text: string) {
	_ = os.write_entire_file(path, transmute([]u8)text)
}

// Screen y of line `no` of the changed file.
@(private = "file")
sat_line_y :: proc(no: i32, file := i32(0)) -> (y: f32, ok: bool) {
	for row, ri in g_dv.rows do if row.file == file {
		_, n := dv_row_nos(&g_dv, row)
		if n == no do return g_dv.body_r.y + g_dv.row_y[ri] - g_dv.scroll.offset, true
	}
	return
}

@(private = "file")
sat_click :: proc(x, y: f32) {
	down := [1]Event{{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)}}
	up := [1]Event{{kind = .Mouse_Up, x = x, y = y, key = Key_Code(1)}}
	sat_frame(down[:])
	sat_frame(up[:])
}

@(test)
test_diff_holds_the_hunk_while_hidden_lines_open :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	s := sat_begin("diff", 1400, 760)
	defer sat_end(&s)
	defer {
		diff_git_status_free(&g_dga.status)
		g_dga.cwd_len = 0
		g_dv.filter, g_dv.nav, g_dv.layout = .All, {}, .Unified
		g_dv.cwd_len, g_dv.tid_len, g_dv.res = 0, 0, nil
	}
	if !testing.expect(t, sat_chat(s.home), "fixture") do return

	repo := fmt.tprintf("%s/parser", s.home)
	_ = os.make_directory_all(repo)
	code :: proc(edit: bool) -> string {
		b := strings.builder_make(context.temp_allocator)
		for i in 1 ..= 260 {
			changed := edit && (i == 20 || i == 120 || (i >= 200 && i < 230))
			fmt.sbprintf(&b, "\tblock_%d := parse_block(src, %d%s)\n", i, i * 4, changed ? ", recover = true" : "")
		}
		return strings.to_string(b)
	}
	sat_write(fmt.tprintf("%s/blocks.odin", repo), code(false))
	sat_write(fmt.tprintf("%s/table.odin", repo), code(false))
	_, _ = cp_git(repo, {"init", "-q", "-b", "main"})
	_, _ = cp_git(repo, {"config", "user.name", "Ada"})
	_, _ = cp_git(repo, {"config", "user.email", "ada@example.com"})
	_, _ = cp_git(repo, {"add", "-A"})
	_, _ = cp_git(repo, {"commit", "-q", "-m", "initial"})
	sat_write(fmt.tprintf("%s/blocks.odin", repo), code(true))
	sat_write(fmt.tprintf("%s/table.odin", repo), code(true))
	diff_view_open(&g_app, repo, false)
	{
		h := runtime.heap_allocator()
		r := new(Diff_Result, h)
		p, label, err := diff_load(repo, "", .Uncommitted, h, .All)
		r.cwd, r.scope, r.filter, r.patch = strings.clone(repo, h), .Uncommitted, .All, p
		r.label, r.err = strings.clone(label, h), strings.clone(err, h)
		diff_cache_install(r)
	}
	for _ in 0 ..< 10 do sat_frame()
	v := &g_dv
	if !testing.expect(t, len(v.rows) > 0 && v.res != nil, "changes shown") do return
	x := v.body_r.x + v.body_r.w * 0.5

	// The bar over the second hunk, its ↑.
	gap :: proc(k: int) -> int {
		n := 0
		for row, ri in g_dv.rows do if row.kind == .Gap {
			if n == k do return ri
			n += 1
		}
		return -1
	}
	gap_y :: proc(ri: int) -> f32 {return g_dv.body_r.y + g_dv.row_y[ri] - g_dv.scroll.offset + g_dv.rows[ri].h * 0.5}
	sat_wheel(x, v.body_r.y + 200, -120)
	y0, ok := sat_line_y(120)
	g1 := gap(1)
	if !testing.expect(t, ok && g1 >= 0, "second hunk in view") do return
	g_app.mouse_x, g_app.mouse_y = v.body_r.x + 18, gap_y(g1)
	sat_frame()
	sat_shot("diff-up", 0)
	sat_click(v.body_r.x + 18, gap_y(g1))
	sat_shot("diff-up", 1)
	y1, _ := sat_line_y(120)
	_, shown := sat_line_y(100)
	testing.expect(t, shown, "twenty more lines are shown")
	testing.expectf(t, abs(y1 - y0) < 0.6, "↑ moved the hunk by %.1f pt", y1 - y0)

	// ↓ keeps the hunk above it, the one the lines belong to.
	y0, _ = sat_line_y(20)
	sat_click(v.body_r.x + 38, gap_y(gap(1)))
	y1, _ = sat_line_y(20)
	testing.expectf(t, abs(y1 - y0) < 0.6, "↓ moved the hunk above by %.1f pt", y1 - y0)

	// Split and back, and a narrower window, with the long hunk at the top.
	y0, _ = sat_line_y(210)
	sat_wheel(x, v.body_r.y + 200, v.body_r.y + 4 - y0)
	y0, _ = sat_line_y(210)
	for layout in ([2]Diff_Layout{.Split, .Unified}) {
		v.layout = layout
		v.dirty = true
		sat_frame()
		sat_frame()
		y1, _ = sat_line_y(210)
		testing.expectf(t, abs(y1 - y0) < 0.6, "%v moved the line at the top by %.1f pt", layout, y1 - y0)
	}
	for _ in 0 ..< SAT_STEPS {
		g_sat.w -= 14
		sat_frame()
	}
	y1, _ = sat_line_y(210)
	testing.expectf(t, abs(y1 - y0) < 0.6, "20 steps narrower moved the line at the top by %.1f pt", y1 - y0)

	// The file above is closed while the next one is read.
	y0, _ = sat_line_y(20, 1)
	sat_wheel(x, v.body_r.y + 200, v.body_r.y + 100 - y0)
	y0, _ = sat_line_y(20, 1)
	path := strings.clone(diff_file_display_path(&v.res.patch.files[0]))
	v.collapsed[dv_key(v, path)] = true
	v.dirty = true
	sat_frame()
	y1, _ = sat_line_y(20, 1)
	testing.expectf(t, abs(y1 - y0) < 0.6, "closing the file above moved the next one by %.1f pt", y1 - y0)
	delete_key(&v.collapsed, dv_key(v, path))
	delete(path)
	v.dirty = true
}

// ── Sidebar ──────────────────────────────────────────────────────────────────

@(private = "file")
sat_sidebar :: proc() -> Sidebar_Geom {
	lay := compute_shell_layout(g_sat.w, g_sat.h, g_app.sidebar_side, g_app.sidebar_width, g_app.sidebar_open_sp.value, g_app.sidebar_side_sp.value)
	return compute_sidebar_geom_in_box(&g_app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, g_sat.h, lay.sidebar_clip_r)
}

// Screen y of a session's row.
@(private = "file")
sat_row_y :: proc(id: string) -> (y: f32, ok: bool) {
	sg := sat_sidebar()
	for row in sg.rows[:sg.row_count] do if row.kind == .Agent && row.agent_idx >= 0 && agent_id(&g_app.agents[row.agent_idx]) == id do return row.r.y, true
	return
}

@(test)
test_sidebar_holds_its_place_while_rows_above_come_and_go :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	s := sat_begin("sidebar", 1200, 620)
	defer sat_end(&s)
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5"}},"groups":[`)
	for g in 0 ..< 10 do fmt.sbprintf(&b, `%s{{"name":"project %d","path":"%s/p%d"}}`, g > 0 ? "," : "", g, s.home, g)
	strings.write_string(&b, `],"threads":[`)
	now := diri_now_unix()
	for i in 0 ..< 40 do fmt.sbprintf(&b, `%s{{"id":"b-%d","group_idx":%d,"title":"Session %d","cwd":"%s/p%d","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"model_id":"claude-opus-5-5","text":"hi","steps":[]}}]}}`, i > 0 ? "," : "", i, i / 4, i, s.home, i / 4, now - i64(i) * 60)
	strings.write_string(&b, "]}")
	path := fmt.tprintf("%s/.diri-odin/state.json", s.home)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)strings.to_string(b)) == nil) do return
	app_init()
	store_state_destroy(&g_app.client.state)
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "b-20"))
	for _ in 0 ..< 60 do sat_frame()

	grp :: proc(id: string) -> int {return g_app.agents[find_agent_idx_by_id(&g_app, id)].group}
	ID :: "b-22"
	at, _ := sat_row_y(ID)
	sat_wheel(120, 300, 250 - at)
	sat_frame()
	y0, ok := sat_row_y(ID)
	if !testing.expectf(t, ok && y0 > 60 && y0 < 560 && g_app.sidebar_scroll.offset > 100, "a row in view (%.1f, offset %.1f)", y0, g_app.sidebar_scroll.offset) do return

	// A project above the view is closed and opened, as a shortcut or another window does.
	for k in 0 ..< 4 {
		toggle_project_collapsed(&g_app, grp("b-0"))
		for _ in 0 ..< 3 do sat_frame()
		y, _ := sat_row_y(ID)
		testing.expectf(t, abs(y - y0) < 0.6, "closing a project above (%d) moved the list %.1f pt", k, y - y0)
	}
	// A shorter window, and back.
	for i in 0 ..< SAT_STEPS * 2 {
		g_sat.h += i < SAT_STEPS ? -6 : 6
		sat_frame()
	}
	y, _ := sat_row_y(ID)
	testing.expectf(t, abs(y - y0) < 0.6, "20 steps shorter and 20 taller moved the list %.1f pt", y - y0)

	at24, _ := sat_row_y("b-24")
	// A session in view gets a message and goes to the top of its project: the list does not follow it.
	th := &g_app.client.state.threads[store_find_thread(&g_app.client.state, "b-23")]
	th.updated_at = now + 100
	g_app.client.dirty_version += 1
	g_app.client.roster_version += 1
	sync_app_from_daemon(&g_app)
	for _ in 0 ..< 60 do sat_frame()
	y0, _ = sat_row_y("b-24")
	off := g_app.sidebar_scroll.offset
	for _ in 0 ..< 3 do sat_frame()
	y, _ = sat_row_y("b-24")
	testing.expect(t, abs(y - y0) < 0.01 && g_app.sidebar_scroll.offset == off, "at rest after a session moved up")
	testing.expectf(t, abs(y - at24) < 0.6, "a session going to the top of its project moved the rows under it %.1f pt", y - at24)

	// The project in view, closed by a click on its header: the header stays.
	gi := grp("b-24")
	h0 := sat_sidebar().group_hdr_r[gi]
	if !testing.expectf(t, h0.y > 60 && h0.y < 500, "its header in view (%.1f)", h0.y) do return
	sat_click(h0.x + 40, h0.y + h0.h * 0.5)
	for _ in 0 ..< 3 do sat_frame()
	testing.expect(t, g_app.groups[gi].collapsed, "closed by a click")
	testing.expectf(t, abs(sat_sidebar().group_hdr_r[gi].y - h0.y) < 0.6, "the header moved %.1f pt", sat_sidebar().group_hdr_r[gi].y - h0.y)
}

// ── Notes ────────────────────────────────────────────────────────────────────

@(test)
test_note_holds_the_block_being_read_while_a_toggle_closes :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // one quad buffer and one glyph atlas for every drawing test
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if !diri_os_headless_init(2.0, 1.0) do return
	ed := Note_Editor_State{active_block_idx = -1, hovered_block_idx = -1, drag_src_idx = -1, drag_drop_idx = -1, copied_code_idx = -1}
	note_doc_init(&ed.doc, "sat-note", "Parser notes", "")
	defer {
		note_editor_free_ui(&ed)
		note_doc_destroy(&ed.doc)
	}
	LONG :: "The reader keeps a small table of open blocks and closes them when the indentation drops, so a line that ends early never loses the rows that came before it, and the wrapped height is kept for each width."
	for i in 0 ..< 40 {
		if i == 4 do _ = note_insert_block(&ed.doc, i, .Toggle, "Why the last row went missing", detail = LONG + "\n" + LONG + "\n" + LONG)
		else do _ = note_insert_block(&ed.doc, i, .Paragraph, LONG)
	}
	ed.doc.blocks[4].collapsed = false
	ed.loaded = true
	quads := make([]Quad, 40000)
	defer delete(quads)
	Scene :: struct {
		ed:    ^Note_Editor_State,
		dl:    Draw_List,
		th:    Theme,
		vp:    Rect,
	}
	s := Scene{ed = &ed, dl = {quads = raw_data(quads), cap = i32(len(quads))}, th = theme_build(.Neutral, true, false), vp = {0, 40, 900, 600}}
	draw :: proc(s: ^Scene) {
		s.dl.count, s.dl.clip = 0, {}
		_, _ = draw_note_editor(&s.dl, s.ed, s.vp, &s.th, size_metrics(.Default), -1, -1, false, false, 1.0 / 120, nil)
		free_all(context.temp_allocator)
	}
	wheel :: proc(s: ^Scene, dy: f32) {
		_, _ = note_editor_handle_event(s.ed, Event{kind = .Scroll, x = 400, y = 300, dy = dy}, s.vp, 0)
		draw(s)
		draw(s)
	}
	for _ in 0 ..< 3 do draw(&s)

	// Reading further down; the toggle above closes and opens again (a click there, or an agent's edit).
	wheel(&s, -(ed.geom[8].block.y - 90))
	y0 := ed.geom[8].block.y
	testing.expectf(t, y0 > 40 && y0 < 200, "block 8 near the top of the view (%.1f)", y0)
	for k in 0 ..< 6 {
		ed.doc.blocks[4].collapsed = k % 2 == 0
		draw(&s)
		testing.expectf(t, abs(ed.geom[8].block.y - y0) < 0.6, "toggle %d: the block being read moved %.1f pt", k, ed.geom[8].block.y - y0)
	}
	for _ in 0 ..< SAT_STEPS {
		s.vp.w -= 15
		draw(&s)
	}
	for _ in 0 ..< SAT_STEPS {
		s.vp.w += 15
		draw(&s)
	}
	testing.expectf(t, abs(ed.geom[8].block.y - y0) < 0.6, "20 steps narrower and 20 wider moved it %.1f pt", ed.geom[8].block.y - y0)

	// The toggle itself in view: it closes under the pointer.
	wheel(&s, 90 + 40 - ed.geom[4].block.y)
	y0 = ed.geom[4].block.y
	c := ed.geom[4].check
	_, _ = note_editor_handle_event(&ed, Event{kind = .Mouse_Down, x = c.x + c.w * 0.5, y = c.y + c.h * 0.5}, s.vp, 1)
	draw(&s)
	testing.expect(t, ed.doc.blocks[4].collapsed, "closed by a click")
	testing.expectf(t, abs(ed.geom[4].block.y - y0) < 0.6, "the toggle moved %.1f pt when closed", ed.geom[4].block.y - y0)
}
