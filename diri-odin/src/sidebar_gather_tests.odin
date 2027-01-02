package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Active chats on top (sidebar_gather.odin) through the real app_frame (headless Metal), on nine projects.
// DIRI_SIDEBAR_PNG=<dir> also writes the frames.

@(private = "file") GT_NAMES :: [9]string{"atlas-web", "mobile", "billing", "design-tokens", "docs", "infra", "data-pipeline", "sdk-python", "observability-and-alerting-platform"}
@(private = "file") GT_COUNT :: [9]int{8, 5, 4, 3, 4, 3, 3, 2, 3}

@(private = "file")
gt_load :: proc(t: ^testing.T, home: string, extra := 0) -> bool {
	names, counts := GT_NAMES, GT_COUNT
	titles := [11]string{"Fix the login race on refresh", "Cache the font atlas", "Pricing page copy", "Rate limit the public API", "Undo for bulk delete", "Tooltips on touch", "Terms update", "Broken footer links", "Rewrite the getting started guide for people who have never used it", "Admin audit log", "Trim the bundle"}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"version":1,"prefs":{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":260.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5"},"groups":[`)
	for n, i in names do fmt.sbprintf(&b, `%s{{"name":"%s","path":"%s/%s"}}`, i > 0 ? "," : "", n, home, n)
	strings.write_string(&b, `],"threads":[`)
	now := diri_now_unix()
	k := 0
	for c, g in counts do for j in 0 ..< c + extra {
		parent := g == 4 && j == 2 ? fmt.tprintf(`"parent_id":"t-4-1",`) : ""
		fmt.sbprintf(&b, `%s{{"id":"t-%d-%d",%s"group_idx":%d,"title":"%s","cwd":"%s","model_id":"%s","running":false,"updated_at":%d,"messages":[]}}`,
			k > 0 ? "," : "", g, j, parent, g, titles[(g * 3 + j) % 11], home, j % 3 == 1 ? "gpt-5.5-codex" : "claude-opus-5-5", now - i64(k) * 600)
		k += 1
	}
	strings.write_string(&b, "]}")
	if !sc_load(t, home, strings.to_string(b), "t-0-0") do return false
	g_app.sbg = {}
	g_app.sidebar_scroll = {}
	gt_away()
	sc_settle(20)
	return true
}

@(private = "file")
gt_i :: proc(id: string) -> int {return find_agent_idx_by_id(&g_app, id)}

@(private = "file")
gt_set :: proc(id: string, to: Sbg_Slot_Kind) {
	a := &g_app.agents[gt_i(id)]
	a.turn, a.needs_attention, a.unread, a.status_failed_at, a.status_completed_at, a.last_viewed_at = .Idle, false, .No, 0, 0, 0
	now := diri_now_unix()
	#partial switch to {
	case .Working: a.turn = .Working
	case .Input: a.needs_attention = true
	case .Failed: a.status_failed_at = now
	case .Done: a.unread, a.status_completed_at = .Reply, now
	}
}

// Two that need the person, one finished, three at work: in five projects, one of them pinned.
@(private = "file")
gt_usual :: proc() {
	gt_set("t-1-3", .Done)
	gt_set("t-5-0", .Input)
	gt_set("t-8-1", .Failed)
	gt_set("t-0-1", .Working)
	gt_set("t-4-1", .Working)
	gt_set("t-6-2", .Working)
	sc_settle(30)
}

@(private = "file")
gt_away :: proc() {sc_frame(Event{kind = .Mouse_Move, x = 700, y = 400})}

@(private = "file")
gt_grip :: proc() -> (x, y: f32) {
	sg := sc_geom()
	return sg.list_vp_r.x + sg.list_vp_r.w * 0.5, sg.sbg.up.grip_y
}

@(private = "file")
gt_down :: proc(x, y: f32) {
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
}

@(private = "file")
gt_up :: proc(x, y: f32) {
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle(80)
}

@(private = "file")
gt_pull :: proc(x, y, dy: f32, n := 12, film := "") {
	for k in 1 ..= n {
		sc_frame(Event{kind = .Mouse_Move, x = x, y = y + dy * f32(k) / f32(n)})
		if len(film) > 0 do sc_shot(fmt.tprintf("%s-%02d", film, k))
	}
}

@(private = "file")
gt_click :: proc() {
	x, y := gt_grip()
	gt_down(x, y)
	gt_up(x, y)
	sc_settle(30) // past the time in which a second press there means the grip
}

// Every row and project with its place, to the pixel.
@(private = "file")
gt_list :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	sg := sc_geom()
	for ri in 0 ..< sg.row_count {
		r := sg.rows[ri]
		id := r.kind == .Agent ? agent_id(&g_app.agents[r.agent_idx]) : ""
		fmt.sbprintf(&b, "%v %s %.1f\n", r.kind, id, r.r.y)
	}
	for g in 0 ..< sg.group_count do fmt.sbprintf(&b, "%d %.1f\n", g, sg.group_hdr_r[g].y)
	return strings.to_string(b)
}

// Frames clear the temporary memory, so what is compared later is kept.
@(private = "file")
gt_keep :: proc(s: string) -> string {return strings.clone(s, runtime.default_allocator())}

// The first line that is not as it was, for a failure to say.
@(private = "file")
gt_diff :: proc(was: string) -> string {
	a, b := was, gt_list()
	for {
		x, more := strings.split_lines_iterator(&a)
		y, _ := strings.split_lines_iterator(&b)
		if x != y do return fmt.tprintf("was '%s', is '%s'", x, y)
		if !more do return "same"
	}
}

// The ids listed above the projects, in order.
@(private = "file")
gt_top :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	sg := sc_geom()
	for ri in 0 ..< sg.row_count do if sg.sbg.meta[ri].up && sg.rows[ri].kind == .Agent {
		if strings.builder_len(b) > 0 do strings.write_byte(&b, ' ')
		strings.write_string(&b, agent_id(&g_app.agents[sg.rows[ri].agent_idx])[2:])
	}
	return strings.to_string(b)
}

@(private = "file")
gt_y :: proc(id: string) -> f32 {
	sg := sc_geom()
	r, _ := sidebar_find_agent_rect(&sg, gt_i(id))
	return r.y
}

@(private = "file")
gt_wheel :: proc(dy: f32, n: int) {for _ in 0 ..< n do sc_frame(Event{kind = .Scroll, x = 130, y = 420, dy = dy})}

// Nothing in view stands on top of something else, and no session is listed twice.
@(private = "file")
gt_sound :: proc(t: ^testing.T, what: string) {
	sg := sc_geom()
	seen: [MAX_AGENTS]bool
	for ri in 0 ..< sg.row_count {
		a := sg.rows[ri]
		if a.kind == .Agent {
			testing.expectf(t, !seen[a.agent_idx], "%s: %s twice", what, agent_id(&g_app.agents[a.agent_idx]))
			seen[a.agent_idx] = true
		}
		if m := sg.sbg.meta[ri]; m.up && m.depth > 0 do for rj in 0 ..< ri do if r := sg.rows[rj]; r.kind == .Agent && sg.sbg.meta[rj].up && sg.sbg.meta[rj].depth == 0 && agent_id(&g_app.agents[r.agent_idx]) == "t-4-1" {
			testing.expectf(t, m.fade >= sg.sbg.meta[rj].fade, "%s: a helper alone", what)
		}
		if sg.sbg.meta[ri].fade > 0.75 || a.r.y + a.r.h < sg.list_vp_r.y || a.r.y > sg.list_vp_r.y + sg.list_vp_r.h - 12 do continue // the end of the list is faded
		for rj in ri + 1 ..< sg.row_count {
			b := sg.rows[rj]
			if sg.sbg.meta[rj].fade > 0.75 do continue
			testing.expectf(t, abs(a.r.y - b.r.y) > 14, "%s: rows %d and %d both at %.0f", what, ri, rj, a.r.y)
		}
	}
}

@(test)
test_sidebar_active_on_top :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/sidebar-gather-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.sbg = {}
		g_app.sidebar_scroll = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	up := &g_app.sbg.up

	// 1. The grip is there only while something is active, and the list does not move for it.
	if !gt_load(t, home) do return
	still := gt_keep(gt_list())
	sg := sc_geom()
	testing.expect(t, !sg.sbg.up.grip, "nothing active: no grip")
	sc_key(.Period, MOD_CMD)
	sc_settle(10)
	testing.expectf(t, !up.on && gt_list() == still, "the shortcut has nothing to do: on %v, %s", up.on, gt_diff(still))
	gt_usual()
	sg = sc_geom()
	testing.expectf(t, sg.sbg.up.grip && gt_list() == still, "the grip takes no room: on %v, %s", up.on, gt_diff(still))
	testing.expect(t, sg.sbg.up.grip_y > sg.rows[1].r.y + sg.rows[1].r.h && sg.sbg.up.grip_y < sg.group_hdr_r[0].y, "between New and the first project")
	gt_away()
	sc_shot("gather-0-home")

	// 2. A click brings them up, another takes them back. A question comes before what is finished.
	x, y := gt_grip()
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_settle(60)
	testing.expect_value(t, g_cursor_now, Cursor_Kind.NS_Resize)
	sc_shot("gather-1-hover")
	time.sleep(600 * time.Millisecond) // a tip waits for a pointer that stays
	sc_settle(10)
	testing.expect_value(t, string(g_tip.text[:g_tip.text_n]), tr(g_app.locale, .Sbu_Tip_Up))
	sc_shot("gather-1-tip")
	gt_down(x, y)
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	for k in 0 ..< 40 {
		if k % 4 == 0 do sc_shot(fmt.tprintf("gather-2-click-%02d", k))
		sc_frame()
		gt_sound(t, "opening")
	}
	sc_settle(60)
	testing.expect(t, up.on && !up.go)
	top := gt_keep(gt_top())
	testing.expectf(t, strings.contains(top, "1-3 ") && strings.index(top, "5-0") < strings.index(top, "1-3") && strings.index(top, "8-1") < strings.index(top, "1-3") && strings.index(top, "1-3") < strings.index(top, "0-1") && strings.contains(top, "4-1 4-2"), "%s", top)
	gt_away()
	sc_settle(20)
	sc_shot("gather-3-up")
	gt_sound(t, "up")
	gathered := gt_keep(gt_list())
	sg = sc_geom()
	testing.expect(t, sg.sbg.up.grip_y > gt_y("t-6-2") && sg.sbg.up.grip_y < sg.group_hdr_r[0].y, "the grip is the edge")
	gt_click()
	testing.expectf(t, !up.on && gt_list() == still, "and back, to the pixel: on %v, %s", up.on, gt_diff(still))

	// A double click ends where it began, and opens no chat.
	x, y = gt_grip()
	was := g_app.active_agent
	gt_down(x, y)
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle(5)
	gt_down(x, y)
	gt_up(x, y)
	testing.expectf(t, !up.on && gt_list() == still && g_app.active_agent == was, "double click: on %v, %s", up.on, gt_diff(still))
	sc_settle(30)

	// 3. The keyboard gets there at once.
	sc_key(.Period, MOD_CMD)
	testing.expectf(t, up.on && !up.go && gt_list() == gathered, "shortcut: on %v, %s", up.on, gt_diff(gathered))
	for _ in 0 ..< 15 do sc_frame(Event{kind = .Key_Down, key = .Period, mods = MOD_CMD, phase = KEY_PHASE_HELD | KEY_PHASE_REPEAT})
	testing.expect(t, up.on && gt_list() == gathered, "held: still the one press")
	sc_key(.Period, MOD_CMD)
	sc_key(.Period, MOD_CMD)
	testing.expect(t, up.on && gt_list() == gathered, "two quick presses are two")
	sc_key(.Num_1, MOD_CMD)
	testing.expect(t, g_app.active_agent < 0 && g_app.new_chat_group == space_chat_draft(0), "1 is the fixed space agent")
	sc_key(.Num_2, MOD_CMD)
	testing.expect(t, g_app.active_agent >= 0 && strings.has_prefix(top, agent_id(&g_app.agents[g_app.active_agent])[2:]), "2 is the first gathered session")
	select_agent(&g_app, gt_i("t-0-0"))
	sc_key(.Period, MOD_CMD)
	sc_settle(10)

	// 4. In hand: it stays under the pointer; a little is not enough, most of it is, a flick is.
	if !gt_load(t, home) do return
	gt_usual()
	still = gt_keep(gt_list())
	x, y = gt_grip()
	gt_down(x, y)
	gt_pull(x, y, 130)
	sc_settle(40) // what telling it from a click took is made up by now
	_, gy := gt_grip()
	testing.expectf(t, abs(gy - (y + 130)) < 1, "under the pointer: %.1f, %.1f", gy, y + 130)
	gt_sound(t, "in hand")
	sc_shot("gather-4-hand")
	gt_wheel(-40, 6)
	_, gy = gt_grip()
	testing.expect(t, abs(gy - (y + 130)) < 1 && g_app.sidebar_scroll.offset == 0, "no scrolling meanwhile")
	sc_settle(10)
	gt_up(x, y + 130)
	testing.expectf(t, !up.on && gt_list() == still, "a little: back: on %v, %s", up.on, gt_diff(still))
	gt_down(x, y)
	gt_pull(x, y, 260, 12, "gather-4-pull")
	sc_settle(10)
	gt_up(x, y + 260)
	testing.expect(t, up.on, "most of the way: stays")
	x, y = gt_grip()
	gt_down(x, y)
	gt_pull(x, y, -60, 3)
	gt_up(x, y - 60)
	testing.expectf(t, !up.on && gt_list() == still, "flicked shut: on %v, %s", up.on, gt_diff(still))

	x, y = gt_grip()
	gt_down(x, y)
	last_y, last_gone: [MAX_AGENTS]f32
	blinks: [MAX_AGENTS]int
	for k in 1 ..= 80 {
		gt_pull(x, y + f32(k - 1) * 4, 4, 1)
		gt_sound(t, "slow pull")
		now := sc_geom()
		for ri in 0 ..< now.row_count do if now.rows[ri].kind == .Agent {
			i, ry, gone := now.rows[ri].agent_idx, now.rows[ri].r.y, now.sbg.meta[ri].fade
			if last_y[i] != 0 && gone < 0.5 && last_gone[i] < 0.5 do testing.expectf(t, abs(ry - last_y[i]) <= 9, "row %d leapt %.1f for 4", i, ry - last_y[i])
			if (gone < 0.5) != (last_gone[i] < 0.5) && last_y[i] != 0 do blinks[i] += 1
			last_y[i], last_gone[i] = ry, gone
		}
	}
	for b, i in blinks do testing.expectf(t, b <= 2, "row %d went and came %d times", i, b)
	gt_up(x, y + 320)
	testing.expect(t, up.on, "pulled all the way")
	gt_click()

	// Esc puts it back; the pointer has let go of it then. The shortcut wins over the hand.
	x, y = gt_grip()
	gt_down(x, y)
	gt_pull(x, y, 260)
	sc_key(.Escape)
	sc_settle(60)
	testing.expectf(t, !up.on && !up.go && gt_list() == still, "Esc: on %v, %s", up.on, gt_diff(still))
	gt_pull(x, y + 260, 40, 3)
	gt_up(x, y + 300)
	testing.expectf(t, !up.on && gt_list() == still, "on %v, %s", up.on, gt_diff(still))
	gt_down(x, y)
	gt_pull(x, y, 80)
	sc_key(.Period, MOD_CMD)
	gt_pull(x, y + 80, 20, 3)
	gt_up(x, y + 100)
	testing.expect(t, up.on && !up.go, "shortcut while in hand")

	// 5. What happens while it is up. The open session stays where it is until another is opened.
	select_agent(&g_app, gt_i("t-5-0"))
	gt_set("t-5-0", .None)
	gt_away()
	sc_settle(30)
	testing.expect(t, strings.contains(gt_top(), "5-0"), "answered, still open: stays")
	select_agent(&g_app, gt_i("t-0-0"))
	sc_settle(30)
	testing.expect(t, !strings.contains(gt_top(), "5-0"), "left: goes home")
	// Nothing moves under the pointer, and it is done when the pointer leaves.
	sg = sc_geom()
	testing.expectf(t, rect_contains(sg.list_vp_r, 130, sg.group_hdr_r[0].y + 60), "%.0f in %v", sg.group_hdr_r[0].y + 60, sg.list_vp_r)
	sc_frame(Event{kind = .Mouse_Move, x = 130, y = sg.group_hdr_r[0].y + 60})
	sc_settle(5)
	before := gt_keep(gt_list())
	gt_set("t-2-1", .Input)
	sc_settle(10)
	testing.expectf(t, gt_list() == before, "under the pointer: on %v, %s", up.on, gt_diff(before))
	gt_away()
	sc_settle(40)
	testing.expect(t, strings.contains(gt_top(), "2-1") && strings.index(gt_top(), "2-1") < strings.index(gt_top(), "1-3"), "a question stands before what is finished")
	// A moment of work moves nothing.
	before = gt_keep(gt_list())
	gt_set("t-7-0", .Working)
	sc_settle(10)
	testing.expectf(t, gt_list() == before, "too short to count: on %v, %s", up.on, gt_diff(before))
	up.busy[gt_i("t-7-0")] -= SBU_SETTLE_S
	sbg_mark_dirty(&g_app, true)
	sc_settle(30)
	testing.expect(t, strings.has_suffix(gt_top(), "7-0"), "work that lasts joins the end")
	// All done: the projects are where they always were. The next one comes up by itself.
	for i in 0 ..< g_app.agent_count do gt_set(agent_id(&g_app.agents[i]), .None)
	sc_settle(60)
	testing.expectf(t, up.on && gt_list() == still, "nothing active: on %v, %s", up.on, gt_diff(still))
	testing.expect(t, !sc_geom().sbg.up.grip)
	gt_set("t-3-0", .Input)
	sc_settle(40)
	testing.expect_value(t, gt_top(), "3-0")

	// 6. Pinned, split, filtered; a drag there changes no project's order.
	if !gt_load(t, home) do return
	g_app.agents[gt_i("t-0-1")].pinned = true
	g_app.agents[gt_i("t-3-1")].pinned = true
	gt_usual()
	still = gt_keep(gt_list())
	gt_away()
	sc_shot("gather-5-pinned-home")
	gt_click()
	testing.expect(t, strings.contains(gt_top(), "0-1") && !strings.contains(gt_top(), "3-1"), "an active pinned one goes up too")
	gt_away()
	sc_settle(20)
	sc_shot("gather-6-pinned-up")
	ids := [2]string{"t-5-0", "t-8-1"}
	yy := gt_y(ids[0])
	sc_drag(ids[0], gt_y("t-1-3") - yy)
	for i in 0 ..< g_app.agent_count {
		v, _ := ui_view_get(&g_app.ui_view, agent_id(&g_app.agents[i]))
		testing.expect_value(t, v.ord, i64(0))
	}
	gt_away()
	sc_settle(20)
	select_agent(&g_app, gt_i("t-0-0"))
	sbg_set_scope(&g_app, 5)
	sc_settle(10)
	testing.expect_value(t, gt_top(), "5-0")
	sbg_set_scope(&g_app, -1)
	sc_settle(10)
	sc_key(.Period, MOD_CMD)
	sc_settle(10)
	testing.expectf(t, gt_list() == still, "pins are back in their place: on %v, %s", up.on, gt_diff(still))

	// 7. A long list: the grip waits at the end of the view the edge is past.
	if !gt_load(t, home, 5) do return
	for i in 0 ..< g_app.agent_count do if i % 3 != 0 do gt_set(agent_id(&g_app.agents[i]), i % 5 == 0 ? .Input : i % 2 == 0 ? .Working : .Done)
	select_agent(&g_app, gt_i("t-0-0"))
	sc_settle(30)
	still = gt_keep(gt_list())
	gt_click()
	sg = sc_geom()
	bot := sg.list_vp_r.y + sg.list_vp_r.h
	testing.expect(t, up.on && abs(sg.sbg.up.grip_y - (bot - SBU_EDGE)) < 0.5 && sg.sbg.up.pin_bot == 1, "at the bottom")
	gt_away()
	gt_wheel(-40, 10)
	sc_settle(30)
	sc_shot("gather-7-long")
	off := g_app.sidebar_scroll.offset
	testing.expect(t, off > 100)
	x, y = gt_grip()
	gt_down(x, y)
	gt_pull(x, y, -200)
	sc_settle(40) // what telling it from a click took is made up by now
	_, gy = gt_grip()
	testing.expectf(t, abs(gy - (y - 200)) < 1.5, "%.1f %.1f", gy, y - 200)
	sc_shot("gather-8-long-hand")
	gt_sound(t, "long, in hand")
	gt_pull(x, y - 200, 190)
	sc_settle(10)
	gt_up(x, y - 10)
	testing.expect(t, up.on && g_app.sidebar_scroll.offset == off, "changed my mind: scrolled as before")
	gt_down(x, y)
	gt_pull(x, y, -420)
	sc_settle(10)
	gt_up(x, y - 420)
	testing.expectf(t, !up.on && g_app.sidebar_scroll.offset == 0 && gt_list() == still, "shut, at the top: on %v, %s", up.on, gt_diff(still))
	sc_key(.Period, MOD_CMD)
	gt_away()
	gt_wheel(-400, 40)
	sc_settle(30)
	sg = sc_geom()
	testing.expect(t, sg.sbg.up.pin_top == 1 && abs(sg.sbg.up.grip_y - (sg.list_vp_r.y + SBU_EDGE)) < 0.5, "past the edge: at the top")
	sc_shot("gather-9-past")
	gt_click()
	testing.expectf(t, !up.on && gt_list() == still, "on %v, %s", up.on, gt_diff(still))

	// 8. Saved with the layout, and there at once at the next start.
	sc_key(.Period, MOD_CMD)
	sc_settle(5)
	gathered = gt_keep(gt_list())
	sig := layout_signature(&g_app)
	g_app.sbg = {}
	testing.expect(t, layout_signature(&g_app) != sig)
	sbu_restore(&g_app, true)
	sc_frame()
	testing.expect(t, up.on && !up.go && len(gt_top()) > 0)

	// 9. A split goes up whole, and a chat comes out of a folded project.
	if !gt_load(t, home) do return
	layout_restore_from_bytes(&g_app, transmute([]u8)string(`{"version":1,"splits":[{"focused":0,"panes":[{"k":"chat","id":"t-2-0"},{"k":"chat","id":"t-2-1"}],"tree":{"d":"row","r":0.5,"a":{"p":0},"b":{"p":1}}}]}`))
	select_agent(&g_app, gt_i("t-0-0"))
	gt_usual()
	gt_set("t-2-1", .Input)
	sg = sc_geom()
	h := sg.group_hdr_r[1]
	sc_frame(Event{kind = .Mouse_Move, x = h.x + 60, y = h.y + 14})
	sc_frame(Event{kind = .Mouse_Down, x = h.x + 60, y = h.y + 14, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = h.x + 60, y = h.y + 14})
	gt_away()
	sc_settle(60)
	still = gt_keep(gt_list())
	testing.expect(t, !strings.contains(still, "t-1-0"), "folded")
	sc_shot("gather-b-split-home")
	x, y = gt_grip()
	gt_down(x, y)
	gt_pull(x, y, 260, 12, "gather-b-split")
	for _ in 0 ..< 4 {
		sc_frame()
		gt_sound(t, "split, in hand")
	}
	gt_up(x, y + 260)
	gt_away()
	sc_settle(20)
	testing.expectf(t, strings.contains(gt_top(), "2-0 2-1") && strings.contains(gt_top(), "1-3"), "%s", gt_top())
	sc_shot("gather-c-split-up")
	gt_click()
	testing.expectf(t, gt_list() == still, "split and folded, back: %s", gt_diff(still))

	// 10. The sidebar that comes out on hover: it stays while the grip is held outside of it.
	if !gt_load(t, home) do return
	gt_usual()
	g_app.sidebar_open, g_app.sidebar_open_sp = false, spring_init(0)
	g_app.sidebar_peeking, g_app.peek_sp = true, spring_init(1)
	peek :: proc() -> Sidebar_Geom {
		lay := compute_shell_layout(1100, 760, g_app.sidebar_side, g_app.sidebar_width, 0, 0)
		r := compute_peek_card_rect(1100, 760, g_app.sidebar_side, lay.sidebar_full_w, g_app.peek_sp.value)
		return compute_sidebar_geom_in_box(&g_app, r.x, r.y + 12, r.w, r.y, r.h, r)
	}
	sc_frame(Event{kind = .Mouse_Move, x = 130, y = 300})
	sc_settle(30)
	sg = peek()
	x, y = sg.list_vp_r.x + sg.list_vp_r.w * 0.5, sg.sbg.up.grip_y
	gt_down(x, y)
	gt_pull(x, y, 200)
	sc_frame(Event{kind = .Mouse_Move, x = 640, y = y + 260})
	sc_settle(60)
	testing.expect(t, g_app.peek_sp.value > 0.95 && up.held, "stays out")
	sc_shot("gather-d-peek")
	gt_up(640, y + 260)
	testing.expect(t, up.on, "and it holds")
	g_app.sidebar_open, g_app.sidebar_open_sp = true, spring_init(1)
	g_app.sidebar_peeking, g_app.peek_sp = false, spring_init(0)

	// The light theme.
	if !gt_load(t, home) do return
	g_app.dark_mode = false
	gt_usual()
	gt_click()
	gt_away()
	sc_settle(20)
	sc_shot("gather-a-light")
}
