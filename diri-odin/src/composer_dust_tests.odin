package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"

// A deleted draft coming apart (composer_dust.odin): what sets it off, how the pieces move, then real
// keys through the app's own frames.

@(test)
test_composer_dust_worth :: proc(t: ^testing.T) {
	Case :: struct {
		txt:    string,
		lo, hi: int,
		want:   bool,
	}
	for c in ([]Case{
		{"", 0, 0, false},
		{"hello", 2, 2, false},
		{"hello there", 4, 5, false}, // one letter
		{"hello there", 0, 5, false}, // one short word of more
		{"hello there you", 0, 11, true}, // two words
		{"internationally known", 0, 15, true}, // one long word
		{"hello", 0, 5, true}, // the whole draft
		{"   \n ", 0, 5, false}, // nothing to see
		{"héé wörld", 0, 5, false}, // characters, not bytes
		{"hello", 0, 9, false}, // out of range
	}) {
		testing.expectf(t, composer_dust_worth(c.txt, c.lo, c.hi) == c.want, "%q[%d:%d]", c.txt, c.lo, c.hi)
	}
}

@(test)
test_composer_dust_pieces :: proc(t: ^testing.T) {
	c := new(Composer_Dust)
	defer free(c)
	c.on, c.seed, c.keep = true, 77, 1
	c.x0, c.span, c.sweep = 100, 400, 0.18
	c.lifted = c.sweep + CD_LINE_S
	c.end = c.lifted + CD_LIFE_MIN + CD_LIFE_VAR
	testing.expect(t, CD_SWEEP_MAX + 9 * CD_LINE_S + CD_LIFE_MIN + CD_LIFE_VAR < 0.48, "short, even for the tallest draft")

	left := [2]int{} // pieces that have lifted a quarter of the way in, at each end
	up, count := f32(0), 0
	for end in 0 ..< 2 do for k in 0 ..< 200 {
		x := end == 0 ? f32(110) : f32(490)
		prev_a, prev_dx := f32(1), f32(0)
		flew := false
		for step in 0 ..= 60 {
			c.t = c.end * f32(step) / 60
			p := cd_piece(c, 3, k, x, 50, 0)
			if step == 0 do testing.expect(t, !p.flying && !p.gone, "at rest when the key goes down")
			if step == 14 && p.flying do left[end] += 1
			if step == 60 do testing.expect(t, p.gone, "gone at the end")
			if !p.flying do continue
			testing.expect(t, p.alpha <= prev_a + 0.001, "it only fades")
			prev_a = p.alpha
			if p.gone do break
			flew = true
			testing.expect(t, abs(p.dx) < 26 && abs(p.dy) < 26, "it stays near where it was")
			testing.expect(t, abs(p.dx - prev_dx) < 3, "and never jumps")
			prev_dx = p.dx
			if p.alpha < 0.5 {
				up += p.dy
				count += 1
			}
		}
		testing.expect(t, flew)
	}
	testing.expect_value(t, left[0], 200)
	testing.expect_value(t, left[1], 0) // the front hasn't come this far
	testing.expect(t, count > 0 && up / f32(count) < -1, "they rise")

	c.at_once, c.sweep = true, CD_SWEEP_MID // out of the middle: no front, both ends together
	c.t = CD_SWEEP_MID + 0.001
	for x in ([?]f32{110, 490}) do for k in 0 ..< 200 do testing.expect(t, cd_piece(c, 3, k, x, 50, 1).flying)
}

@(private = "file")
Dt :: struct {
	pieces, letters: int, // in the box: pieces of letters, and whole ones
	hint:            f32, // strongest ink of a letter while the box is empty
	top, bottom:     f32, // of the pieces
	left:            f32,
}

// Letters as small as a piece: the dots of "Message..." and of a draft's periods are 2 by 2 points
// in Windows' font. They are told apart by where in the glyph atlas they are, noted from the box at rest.
@(private = "file")
g_dt_dots: [dynamic][4]f32

@(private = "file")
dt_in_box :: proc(q: Quad) -> bool {
	r := g_edit.hit_r
	return q.kind == 1 && q.x >= r.x - 2 && q.x <= r.x + r.w && q.y >= r.y - 14 && q.y <= r.y + r.h + 4
}

@(private = "file")
dt_note_dots :: proc() {
	for q in g_sc.quads[:g_sc.qc] do if dt_in_box(q) && q.w <= 2.01 && q.h <= 2.01 {
		uv := [4]f32{q.u0, q.v0, q.u1, q.v1}
		if !slice.contains(g_dt_dots[:], uv) do append(&g_dt_dots, uv)
	}
}

@(private = "file")
dt_look :: proc() -> (d: Dt) {
	d.top, d.bottom, d.left = max(f32), min(f32), max(f32)
	for q in g_sc.quads[:g_sc.qc] {
		if !dt_in_box(q) do continue
		if q.w <= 2.01 && q.h <= 2.01 {
			if slice.contains(g_dt_dots[:], [4]f32{q.u0, q.v0, q.u1, q.v1}) do continue // a whole letter
			d.pieces += 1
			d.top, d.bottom, d.left = min(d.top, q.y), max(d.bottom, q.y + q.h), min(d.left, q.x)
		} else {
			d.letters += 1
			d.hint = max(d.hint, q.a)
		}
	}
	return
}

@(private = "file")
dt_text :: proc(s: string) -> Event {
	ev := Event{kind = .Text, text_len = i32(len(s))}
	copy(ev.text[:], s)
	return ev
}

@(private = "file")
DT_ALL :: Event{kind = .Key_Down, key = .A, mods = MOD_CMD}
@(private = "file")
DT_BACK :: Event{kind = .Key_Down, key = .Backspace}

@(private = "file")
dt_draft :: proc(t: ^testing.T, s: string) {
	f := &g_app.composer_field
	field_clear(f)
	sc_settle(2)
	dt_note_dots()
	_ = field_append_text(f, s[:len(s) - 1], true)
	sc_frame(dt_text(s[len(s) - 1:]))
	sc_settle(30)
	dt_note_dots()
	testing.expect_value(t, field_str(f), s)
	testing.expect(t, !g_cdust.on)
}

@(private = "file")
dt_run_out :: proc(t: ^testing.T, what: string) -> (frames: int) {
	for g_cdust.on && frames < 120 {
		sc_frame()
		frames += 1
	}
	testing.expectf(t, frames < 60 && !composer_dust_frame_end(), "%s: over, and no frame asked for (%d)", what, frames)
	testing.expectf(t, dt_look().pieces == 0, "%s: nothing left", what)
	return
}

@(test)
test_composer_dust_on_real_keys :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	sync.mutex_lock(&g_clip_test_mu)
	defer sync.mutex_unlock(&g_clip_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/composer-dust-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	os.set_env("HOME", home)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	diri_os_wake_owner_only(true)
	diri_os_clipboard_use_private(true)
	fixed, reduce := g_composer_smooth_reduce_fixed, g_composer_smooth_reduce
	g_composer_smooth_reduce_fixed, g_composer_smooth_reduce = true, false
	g_composer_dust_tested = true
	defer {delete(g_dt_dots); g_dt_dots = nil}
	composer_dust_end()
	edit_history_reset_all()
	haptic_test_begin()
	defer {
		haptic_test_end()
		composer_dust_end()
		g_composer_dust_tested = false
		g_composer_h_motion = false
		g_composer_smooth_reduce_fixed, g_composer_smooth_reduce = fixed, reduce
		g_frame_test_dt = 0
		field_clear(&g_app.composer_field)
		edit_history_reset_all()
		diri_os_clipboard_use_private(false)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.agent_count, g_app.active_agent = 0, -1
	}
	state := fmt.tprintf(`{{"version":1,"prefs":{{"onboarding_completed":true,"sidebar_width":260.0}},"groups":[{{"name":"p","path":"%s/p"}}],"threads":[{{"id":"s-a","group_idx":0,"title":"Code","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"text":"Hello"}},{{"text":"Hi."}}]}}]}}`, home, home, diri_now_unix())
	if !sc_load(t, home, state, "s-a") do return
	g_frame_test_dt = 1.0 / 120
	sc_settle(10)
	f := &g_app.composer_field
	LINE :: "Find out why the login page loads without styles"
	LONG :: "The export button does nothing on the billing page, and it worked last week, so start with the commits since Monday that touched the table or the download route.\n\nThen add a test that clicks the button and reads the file it gets back, with a long customer name in it."

	// ⌘A and ⌫: empty in the same frame, the letters still there, the hint out of their way.
	dt_draft(t, LINE)
	sc_frame(DT_ALL)
	sc_frame(DT_BACK)
	testing.expect_value(t, f.len, 0)
	testing.expect(t, g_cdust.on)
	testing.expect_value(t, g_cdust.n, len(LINE) - strings.count(LINE, " "))
	testing.expect_value(t, len(g_haptic_taps), 0) // a key is no tap
	sc_settle(8)
	d := dt_look()
	testing.expect(t, d.pieces > 100 && d.letters > 10, "part dust, part letters")
	y := g_edit.hit_r.y
	testing.expectf(t, d.top > y - 14 && d.bottom < y + COMPOSER_LINE_H + 12, "in the box: %v..%v", d.top, d.bottom)
	testing.expect(t, sc_quads_in_frame(), "the frame's list never fills")
	frames := dt_run_out(t, "one line")
	testing.expectf(t, frames > 10, "%d frames of 1/60 s after the first nine", frames)
	sc_settle(20)

	// The next key types there at once, and nothing of the old words stands under the new ones.
	dt_draft(t, LINE)
	sc_frame(DT_ALL)
	sc_frame(DT_BACK)
	sc_frame(dt_text("New words"))
	testing.expect_value(t, field_str(f), "New words")
	testing.expect_value(t, field_cursor(f), 9)
	testing.expect(t, g_cdust.on, "the rest goes on coming apart")
	new_w := composer_line_x_at(f, field_str(f), 0, 9, COMPOSER_FONT_PT)
	under := 0
	for q in g_sc.quads[:g_sc.qc] do if q.kind == 1 && q.w > 2.01 && q.x >= g_edit.hit_r.x - 1 && q.x + q.w * 0.5 < g_edit.hit_r.x + new_w && abs(q.y + q.h * 0.5 - g_edit.hit_r.y - COMPOSER_LINE_H * 0.5) < 9 do under += 1
	testing.expect_value(t, under, 8) // "Newwords"
	// Deleted again while the first is in the air: it starts over, with the new words.
	sc_frame(DT_ALL)
	sc_frame(DT_BACK)
	testing.expect(t, g_cdust.on && g_cdust.n == 8 && g_cdust.t < 0.01)
	_ = dt_run_out(t, "again")

	// ⌘Z brings the draft back whole, and the dust is over.
	dt_draft(t, LONG)
	sc_frame(DT_ALL)
	sc_frame(DT_BACK)
	sc_settle(4)
	testing.expect(t, g_cdust.on && f.len == 0)
	sc_frame(Event{kind = .Key_Down, key = .Z, mods = MOD_CMD})
	testing.expect_value(t, field_str(f), LONG)
	testing.expect(t, !g_cdust.on)
	testing.expect_value(t, dt_look().pieces, 0)

	// A wrapped draft: from every line of it, and the box keeps its height until they have lifted.
	g_composer_h_motion = true
	sc_settle(2)
	tall := g_composer_h.target_h
	sc_frame(DT_ALL)
	sc_frame(DT_BACK)
	lines := 0
	for g, i in g_cdust.glyphs[:g_cdust.n] do if i == 0 || g.y - g_cdust.glyphs[i - 1].y > COMPOSER_LINE_H * 0.5 do lines += 1
	testing.expectf(t, lines >= 4, "%d lines", lines)
	last := g_cdust.glyphs[g_cdust.n - 1]
	testing.expect(t, last.line >= 4, "the empty line between counts")
	for g_cdust.on && g_cdust.t < g_cdust.lifted {
		testing.expect_value(t, g_composer_h.target_h, tall)
		sc_frame()
	}
	testing.expect(t, g_composer_h.target_h < tall - 60, "then it closes")
	_ = dt_run_out(t, "wrapped")
	sc_settle(60)
	g_composer_h_motion = false

	// Words out of the middle: only theirs, all at once, and the rest is the draft at once.
	dt_draft(t, LINE)
	f.sel_anchor, f.cursor = 9, 28 // "why the login page "
	g_edit.owner = .Field
	sc_frame(Event{kind = .Key_Down, key = .X, mods = MOD_CMD})
	testing.expect_value(t, field_str(f), "Find out loads without styles")
	testing.expect(t, g_cdust.on && g_cdust.at_once)
	testing.expect_value(t, g_cdust.n, 15)
	testing.expect(t, dt_run_out(t, "middle") < 32)

	// ⌘⌫ takes the line; the last frame's own letters again.
	dt_draft(t, LINE)
	sc_frame(Event{kind = .Key_Down, key = .Backspace, mods = MOD_CMD})
	testing.expect(t, f.len == 0 && g_cdust.on)
	_ = dt_run_out(t, "⌘⌫")

	// What stays as it was: ⌫, ⌥⌫, ⌫ in an empty box, typing over a selection.
	dt_draft(t, LINE)
	sc_frame(DT_BACK)
	testing.expect(t, f.len == len(LINE) - 1 && !g_cdust.on, "⌫")
	sc_frame(Event{kind = .Key_Down, key = .Backspace, mods = MOD_ALT})
	testing.expect(t, f.len < len(LINE) - 4 && !g_cdust.on, "⌥⌫")
	sc_frame(DT_ALL)
	sc_frame(dt_text("x"))
	testing.expect(t, field_str(f) == "x" && !g_cdust.on, "typed over")
	sc_frame(DT_BACK)
	testing.expect(t, f.len == 0 && !g_cdust.on, "the last letter, one ⌫")
	sc_frame(DT_ALL)
	sc_frame(DT_BACK)
	testing.expect(t, !g_cdust.on, "nothing to delete")

	// Another draft takes the box: the dust goes with the old one.
	dt_draft(t, LINE)
	sc_frame(DT_ALL)
	sc_frame(DT_BACK)
	testing.expect(t, g_cdust.on)
	start_new_chat_home(&g_app, 0)
	sc_frame()
	testing.expect(t, !g_cdust.on)
	gone := dt_look().pieces // the home's own hint is new here: as many as it shows at rest, none of the dust
	sc_settle(20)
	testing.expect_value(t, gone, dt_look().pieces)

	// The home's box is the same.
	dt_draft(t, LINE)
	testing.expect(t, g_app.active_agent < 0 || row_kind(&g_app.agents[g_app.active_agent]) == .Chat)
	sc_frame(DT_ALL)
	sc_frame(DT_BACK)
	sc_settle(6)
	testing.expect(t, g_cdust.on && dt_look().pieces > 100)
	_ = dt_run_out(t, "home")

	// Cut with the pointer, from a menu: a tap.
	dt_draft(t, LINE)
	field_select_all(f)
	taps := len(g_haptic_taps)
	g_haptic_pointer = true
	_, _ = edit_field_apply(f, .Cut, true, field_history_for(f), g_app.elapsed_sec)
	g_haptic_pointer = false
	testing.expect(t, g_cdust.on && len(g_haptic_taps) == taps + 1)
	composer_dust_end()

	// Reduce Motion: just gone, the hint at full strength in the same frame.
	g_composer_smooth_reduce = true
	dt_draft(t, LINE)
	sc_frame(DT_ALL)
	sc_frame(DT_BACK)
	d = dt_look()
	testing.expect(t, f.len == 0 && !g_cdust.on && d.pieces == 0 && d.letters > 0 && d.hint > 0.3)
}

// There is room for everything drawn after the message box.
@(private = "file")
sc_quads_in_frame :: proc() -> bool {
	return g_sc.qc < g_sc.qcap - CD_QUADS_LEFT / 2
}
