#+build darwin
package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Typing into the composer through the real app_frame (headless Metal), one character a frame:
// at every keystroke the box is as tall as the lines the draft is drawn on, so a word that wraps
// grows the box in the same frame instead of scrolling the first line out of it.
// DIRI_WRAP_PNG=<dir> writes the frames around each wrap.

CW_W :: f32(1180)
CW_H :: f32(760)

@(private = "file")
g_cw: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	png:   string,
	shots: int,
}

@(private = "file")
cw_frame :: proc(events: []Event = nil) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), CW_W, CW_H, 1.0 / 60, g_cw.quads, g_cw.qcap, &g_cw.qc, &g_cw.bg, &dark, &ime)
}

@(private = "file")
cw_settle :: proc(n := 12) {
	for _ in 0 ..< n do cw_frame()
}

@(private = "file")
cw_text :: proc(s: string) {
	ev := Event{kind = .Text, text_len = i32(len(s))}
	copy(ev.text[:], s)
	evs := [1]Event{ev}
	cw_frame(evs[:])
}

@(private = "file")
cw_shot :: proc(name: string) {
	if len(g_cw.png) == 0 do return
	bg := g_cw.bg
	bg[3] = 1
	cp := strings.clone_to_cstring(fmt.tprintf("%s/%02d-%s.png", g_cw.png, g_cw.shots, name), context.temp_allocator)
	g_cw.shots += 1
	_ = diri_os_headless_render_png(cp, g_cw.qc, CW_W, CW_H, &bg[0])
}

// The draft's glyphs this frame (those clipped to the text rect the composer drew into): how many
// lines they sit on, how many of those lines the box shows, and whether any glyph is cut off.
@(private = "file")
Cw_Drawn :: struct {
	lines:   int, // lines the draft is laid out on
	box:     int, // lines the box has room for
	hidden:  int, // glyphs outside the box
	glyphs:  int,
}

@(private = "file")
cw_drawn :: proc() -> (d: Cw_Drawn) {
	r := g_edit.hit_r
	if g_edit.hit_field != &g_app.composer_field || r.w <= 0 do return
	min_cy, max_cy := f32(1e9), f32(-1e9)
	for q in g_cw.quads[:g_cw.qc] {
		// Each line of the draft is drawn clipped to its own row of the text rect.
		if q.kind != 1 || abs(q.clip_x - r.x) > 0.5 || abs(q.clip_x + q.clip_w - (r.x + r.w)) > 0.5 do continue
		d.glyphs += 1
		cy := q.y + q.h * 0.5
		min_cy = min(min_cy, cy)
		max_cy = max(max_cy, cy)
		if cy < max(r.y, q.clip_y) || cy > min(r.y + r.h, q.clip_y + q.clip_h) do d.hidden += 1
	}
	if d.glyphs == 0 do return
	d.lines = int((max_cy - min_cy) / COMPOSER_LINE_H + 0.5) + 1
	d.box = int(r.h / COMPOSER_LINE_H + 0.5)
	return
}

// Types `s` a character at a time (or in one go when `paste`), checking every frame. Returns the
// most lines seen.
@(private = "file")
cw_type_and_check :: proc(t: ^testing.T, where_: string, s: string, paste := false) -> int {
	field_clear(&g_app.composer_field)
	cw_settle(4)
	most := 0
	prev := 1
	step := paste ? 60 : 1 // a Text event holds 64 bytes
	for i := 0; i < len(s); i += step {
		chunk := s[i:min(len(s), i + step)]
		if chunk == "\n" {
			ev := [1]Event{{kind = .Key_Down, key = .Enter, mods = MOD_SHIFT}}
			cw_frame(ev[:])
		} else {
			cw_text(chunk)
		}
		d := cw_drawn()
		testing.expectf(t, d.glyphs > 0, "%s: draft drawn after %q", where_, s[:i + len(chunk)])
		if f32(d.lines) * COMPOSER_LINE_H <= COMPOSER_MAX_TEXT_H {
			// A draft ending in a newline has an empty last line: no glyphs on it, but the box holds it.
			want := d.lines + (strings.has_suffix(s[:i + len(chunk)], "\n") ? 1 : 0)
			testing.expectf(t, d.box == want, "%s: box has room for %d lines, draft needs %d, after %q", where_, d.box, want, s[:i + len(chunk)])
			testing.expectf(t, d.hidden == 0, "%s: %d glyphs outside the box after %q", where_, d.hidden, s[:i + len(chunk)])
			testing.expectf(t, g_app.composer_field.scroll_y == 0, "%s: draft scrolled by %.1f after %q", where_, g_app.composer_field.scroll_y, s[:i + len(chunk)])
		}
		if d.lines != prev || d.hidden > 0 || g_app.composer_field.scroll_y != 0 {
			cw_shot(fmt.tprintf("%s-%dlines", where_, d.lines))
		}
		prev = d.lines
		most = max(most, d.lines)
	}
	return most
}

// A draft taller than the box: the wheel scrolls it a step at a time from the top to exactly the
// bottom drawing allows, with no jump at the end, and once there the draft follows new lines.
@(private = "file")
cw_wheel_check :: proc(t: ^testing.T, where_: string) {
	field_clear(&g_app.composer_field)
	_ = field_append_text(&g_app.composer_field, "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12", true)
	// The caret on line 6 stays in view at any scroll, so drawing leaves the wheel's scroll alone.
	field_move_cursor(&g_app.composer_field, strings.index(field_str(&g_app.composer_field), "6"), false)
	cw_settle(4)
	tr := g_composer_footer.text_r
	want := 12 * COMPOSER_LINE_H - tr.h
	if !testing.expectf(t, tr.h > 0 && want > 0, "%s: the draft is taller than the box (%v)", where_, tr) do return
	wheel :: proc(r: Rect, dy: f32) {
		ev := [1]Event{{kind = .Scroll, x = r.x + r.w * 0.5, y = r.y + r.h * 0.5, dy = dy}}
		cw_frame(ev[:])
	}
	wheel(tr, 1e4)
	testing.expectf(t, g_app.composer_field.scroll_y == 0, "%s: wheel up reaches the top (%.1f)", where_, g_app.composer_field.scroll_y)
	prev := f32(0)
	for n := 0; n < 200 && g_app.composer_field.scroll_y < want; n += 1 {
		wheel(g_composer_footer.text_r, -5)
		sy := g_app.composer_field.scroll_y
		if !testing.expectf(t, sy - prev <= 5.01, "%s: the draft jumped from %.1f to %.1f (bottom %.1f)", where_, prev, sy, want) do break
		prev = sy
	}
	testing.expectf(t, abs(g_app.composer_field.scroll_y - want) < 0.01, "%s: wheel down stops at %.1f, the bottom is %.1f", where_, g_app.composer_field.scroll_y, want)
	testing.expectf(t, g_app.composer_field.stick_bottom, "%s: at the bottom the draft follows new lines", where_)
	field_clear(&g_app.composer_field)
	cw_settle(4)
}

@(private = "file")
cw_state_json :: proc(home: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-wrap"}},"groups":[{{"name":"wrap","path":"%s"}}],"threads":[`, home)
	for id, k in ([2]string{"t-wrap", "t-other"}) {
		if k > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":"%s","group_idx":0,"title":"Wrap %d","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, id, k, home, diri_now_unix() - i64(k))
		strings.write_string(&b, `{"from_user":true,"model_id":"claude-opus-5-5","text":"Hello","steps":[]},{"from_user":false,"model_id":"claude-opus-5-5","text":"Hi.","steps":[]}]}`)
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

@(private = "file")
WRAP_PROSE :: "Rename the queue tray rows so they match the sidebar, then check that the composer still lines up with the chat column at every window width and in both themes, and that nothing jumps"

@(private = "file")
WRAP_LONG_WORD :: "see https://example.com/a/very/long/path/that/has/no/spaces/in/it/at/all/and/keeps/going/past/the/edge/of/the/box ok"

@(test)
test_composer_grows_as_it_wraps :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/composer-wrap-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer { wl_remove_tree(home); delete(home) }
	defer {
		field_clear(&g_app.composer_field)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_composer_footer = {}
	}
	png, has_png := os.lookup_env("DIRI_WRAP_PNG", context.allocator)
	g_cw.png = has_png ? png : ""
	g_cw.shots = 0
	defer if has_png do delete(png)

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	path := fmt.tprintf("%s/state.json", dir)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)cw_state_json(home)) == nil, "fixture written") do return
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state), "fixture loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_composer_footer = {}
	if !testing.expect(t, diri_os_headless_init(1.0, 1.0), "Metal headless") do return
	g_cw.quads = diri_os_headless_quad_buf(&g_cw.qcap)

	run :: proc(t: ^testing.T, where_: string) {
		g_app.beh.focused_id = ID_COMPOSER_INPUT
		cw_settle(20)
		buf: [64]u8 // app_frame frees the temp allocator
		testing.expectf(t, cw_type_and_check(t, where_, WRAP_PROSE) >= 3, "%s: the prose wraps more than once", where_)
		testing.expectf(t, cw_type_and_check(t, fmt.bprintf(buf[:], "%s-word", where_), WRAP_LONG_WORD) >= 2, "%s: the long word breaks", where_)
		testing.expect_value(t, cw_type_and_check(t, fmt.bprintf(buf[:], "%s-newlines", where_), "one\ntwo\nthree"), 3)
		testing.expectf(t, cw_type_and_check(t, fmt.bprintf(buf[:], "%s-paste", where_), WRAP_PROSE, true) >= 3, "%s: pasted", where_)
		cw_wheel_check(t, where_)
		field_clear(&g_app.composer_field)
		cw_settle(4)
	}

	// The chat's composer.
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-wrap" do select_agent(&g_app, ai)
	cw_settle(30)
	if !testing.expect(t, g_app.active_agent >= 0 && row_kind(&g_app.agents[g_app.active_agent]) == .Chat, "the fixture chat is open") do return
	run(t, "chat")

	// The home's composer.
	start_new_chat_home(&g_app)
	cw_settle(20)
	run(t, "home")

	// A split: the chat beside a new-session draft, then the chat's composer in its narrower pane.
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-wrap" do select_agent(&g_app, ai)
	cw_settle(20)
	if !testing.expect(t, split_open_draft(&g_app, .Row), "split opens") do return
	cw_settle(20)
	run(t, "split-draft")
	si := split_active_index(&g_app)
	if testing.expect(t, si >= 0, "in a split") {
		g_app.splits[si].focused = 0
		cw_settle(20)
		run(t, "split-chat")
	}
}
