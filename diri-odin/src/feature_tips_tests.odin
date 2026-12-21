package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
ft_test_reset :: proc() -> (saved_tips: Feature_Tips, saved_clk: f64, saved_unix: i64, saved_red: bool) {
	sync.mutex_lock(&g_dterm_test_mu) // every frame drawn by another test reads the tip too
	saved_tips = g_ftips
	saved_clk = g_ftips_clock
	saved_unix = g_ftips_unix
	saved_red = g_ftips_force_reduce
	g_ftips = Feature_Tips{last_active_agent = -1}
	g_ftips_clock = 0
	g_ftips_unix = 1_800_000_000
	g_ftips_force_reduce = false
	return
}

@(private = "file")
ft_test_restore :: proc(saved_tips: Feature_Tips, saved_clk: f64, saved_unix: i64, saved_red: bool) {
	if len(g_ftips.path) > 0 && raw_data(g_ftips.path) != raw_data(saved_tips.path) {
		delete(g_ftips.path)
	}
	g_ftips = saved_tips
	g_ftips_clock = saved_clk
	g_ftips_unix = saved_unix
	g_ftips_force_reduce = saved_red
	sync.mutex_unlock(&g_dterm_test_mu)
}

// One frame, then the place the sidebar's draw gives it.
@(private = "file")
ft_test_frame :: proc(app: ^App_State, mx, my: f32, place := true, quiet := true) -> bool {
	anim := feature_tips_frame(app, 236, mx, my, place, quiet, 1.0 / 60.0)
	if g_ftips.vis.value > 0.004 do ft_place(&g_ftips, Rect{12, 754 - g_ftips.h, 236, g_ftips.h})
	return anim
}

@(test)
test_feature_tips_never_autofades_and_rests_at_zero_hz :: proc(t: ^testing.T) {
	st, sc, su, sr := ft_test_reset()
	defer ft_test_restore(st, sc, su, sr)

	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.agent_count = 4
	app.active_agent = 0

	feature_tips_show(&g_ftips, .Pinch_Canvas, g_ftips_unix, false)

	// Run through entry spring + 2 animation loops (~8 seconds).
	for _ in 0 ..< 600 {
		g_ftips_clock += 1.0 / 60.0
		_ = ft_test_frame(app, 100, 400)
	}
	testing.expect(t, g_ftips.has_active, "tip stays active after animation finishes")
	testing.expect(t, g_ftips.vis.value > 0.99, "tip remains fully visible")
	testing.expect(t, !g_ftips.anim_playing, "animation stops after initial loops")

	// Zero idle wakeups once at rest.
	g_ftips_clock += 1.0 / 60.0
	anim := ft_test_frame(app, 100, 400)
	testing.expect(t, !anim, "0 Hz at rest: resting tip must not request frames")

	// Even an hour later (person stepped away from computer), the tip has NOT auto-faded.
	g_ftips_clock += 3600.0
	anim_later := ft_test_frame(app, 100, 400)
	testing.expect(t, g_ftips.has_active && g_ftips.vis.value > 0.99, "tip never auto-fades while user is away")
	testing.expect(t, !anim_later, "still 0 Hz an hour later")
}

@(test)
test_feature_tips_hover_replays_once_then_rests :: proc(t: ^testing.T) {
	st, sc, su, sr := ft_test_reset()
	defer ft_test_restore(st, sc, su, sr)

	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.agent_count = 4
	app.active_agent = 0

	feature_tips_show(&g_ftips, .Pinch_Canvas, g_ftips_unix, false)
	g_ftips.vis = spring_init(1.0)
	g_ftips.anim_playing = false
	g_ftips.anim_phase = ft_rest_phase(.Pinch_Canvas)

	// Frame with pointer away -> 0 Hz
	_ = ft_test_frame(app, 100, 400)
	testing.expect(t, !g_ftips.anim_playing, "not playing while pointer is away")

	// Move pointer over the tip -> replays 1 calm cycle
	hx := g_ftips.card_r.x + 20
	hy := g_ftips.card_r.y + 20
	anim_hov := ft_test_frame(app, hx, hy)
	testing.expect(t, anim_hov && g_ftips.anim_playing, "hovering replays one cycle")

	// Finish the replay cycle (~4s) -> returns to 0 Hz even while pointer remains on card
	for _ in 0 ..< 260 {
		g_ftips_clock += 1.0 / 60.0
		_ = ft_test_frame(app, hx, hy)
	}
	anim_done := ft_test_frame(app, hx, hy)
	testing.expect(t, !anim_done && !g_ftips.anim_playing, "returns to 0 Hz after hover replay")
}

@(test)
test_feature_tips_triggers_cooldown_and_self_retire :: proc(t: ^testing.T) {
	st, sc, su, sr := ft_test_reset()
	defer ft_test_restore(st, sc, su, sr)

	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.agent_count = 4
	app.active_agent = 0

	// Establish baseline & 3 session switches
	_ = ft_test_frame(app, 100, 400)
	for i in 1 ..= 3 {
		app.active_agent = i
		g_ftips_clock += 1.0
		_ = ft_test_frame(app, 100, 400)
	}
	// Still inside 45s launch warmup -> stays quiet
	testing.expect(t, !g_ftips.has_active, "does not interrupt during startup warmup")

	// Past warmup, but user just typed -> stays quiet
	g_ftips_clock = FT_WARMUP_SEC + 10.0
	feature_tips_note_key(app)
	_ = ft_test_frame(app, 100, 400)
	testing.expect(t, !g_ftips.has_active, "does not pop in while typing")

	// After typing quiet window -> Pinch_Canvas surfaces
	g_ftips_clock += FT_TYPE_QUIET_SEC + 1.0
	_ = ft_test_frame(app, 100, 400)
	testing.expect(t, g_ftips.has_active && g_ftips.active == .Pinch_Canvas, "Pinch_Canvas triggers after switches")

	// Naturally using Canvas retires it immediately
	feature_tips_mark_used(.Pinch_Canvas)
	testing.expect(t, !g_ftips.has_active, "natural use retires active tip")
	testing.expect(t, .Pinch_Canvas in g_ftips.used, "recorded in used set")

	// Next eligible tip (Launch_Ring) waits a day
	for _ in 0 ..< 3 do feature_tips_note_new_tap()
	g_ftips.vis = spring_init(0)
	g_ftips_unix += 3600 // only 1 hour later
	_ = ft_test_frame(app, 100, 400)
	testing.expect(t, !g_ftips.has_active, "respects the cooldown")

	// A day later -> Launch_Ring appears
	g_ftips_unix += FT_COOLDOWN_SEC
	_ = ft_test_frame(app, 100, 400)
	testing.expect(t, g_ftips.has_active && g_ftips.active == .Launch_Ring, "next tip appears after cooldown")
}

@(test)
test_feature_tips_waits_for_its_place :: proc(t: ^testing.T) {
	st, sc, su, sr := ft_test_reset()
	defer ft_test_restore(st, sc, su, sr)

	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.agent_count = 4

	// Comes up only at a quiet moment; a menu opened after that doesn't move the rows.
	g_ftips_clock = 0
	_ = ft_test_frame(app, 100, 400)
	g_ftips_clock = FT_WARMUP_SEC + 1
	_ = ft_test_frame(app, 100, 400, quiet = false)
	testing.expect(t, !g_ftips.has_active, "not under a menu or a drag")
	_ = ft_test_frame(app, 100, 400)
	testing.expect(t, g_ftips.has_active)
	for _ in 0 ..< 60 do _ = ft_test_frame(app, 100, 400, quiet = false)
	testing.expect(t, g_ftips.vis.target == 1, "a menu leaves it where it is")
	testing.expect(t, abs(feature_tips_list_inset() - g_ftips.h - UN_GAP) < 0.5, "the list is shorter by its height")

	// The sidebar closes, or an update is ready: it waits, and comes back.
	for _ in 0 ..< 60 do _ = ft_test_frame(app, 100, 400, place = false)
	testing.expect(t, g_ftips.has_active && feature_tips_list_inset() == 0, "waits, and takes no room")
	testing.expect(t, !feature_tips_mouse_down(app, false, 100, 720))
	_ = ft_test_frame(app, 100, 400)
	testing.expect(t, g_ftips.vis.target == 1, "back with its place")
}

@(test)
test_feature_tips_dismiss_and_persistence_roundtrip :: proc(t: ^testing.T) {
	st, sc, su, sr := ft_test_reset()
	defer ft_test_restore(st, sc, su, sr)

	tmp_dir := fmt.tprintf("%s/diri_ftips_test_%d", os.temp_directory(context.temp_allocator), g_ftips_unix)
	_ = os.make_directory(tmp_dir)
	defer _ = os.remove_all(tmp_dir)
	path := fmt.tprintf("%s/tips.json", tmp_dir)

	ft_load(&g_ftips, path)
	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.agent_count = 4
	app.active_agent = 0

	feature_tips_show(&g_ftips, .Computer_Use, g_ftips_unix, true)
	g_ftips.vis = spring_init(1.0)
	_ = ft_test_frame(app, 100, 400)

	// Click close ×
	cx := g_ftips.close_r.x + g_ftips.close_r.w * 0.5
	cy := g_ftips.close_r.y + g_ftips.close_r.h * 0.5
	testing.expect(t, feature_tips_mouse_down(app, true, cx, cy), "close button accepts press")
	testing.expect(t, feature_tips_mouse_up(app, 1280, 800, cx, cy), "close button handles release")
	testing.expect(t, !g_ftips.has_active, "close dismisses tip")
	testing.expect(t, .Computer_Use in g_ftips.dismissed, "recorded as dismissed")

	feature_tips_mark_used(.Pinch_Canvas)
	feature_tips_set_enabled(false)

	// Reload into a fresh struct
	reloaded: Feature_Tips
	ft_load(&reloaded, path)
	defer delete(reloaded.path)
	testing.expect(t, .Computer_Use in reloaded.dismissed, "dismissed persisted")
	testing.expect(t, .Pinch_Canvas in reloaded.used, "used persisted")
	testing.expect(t, reloaded.disabled, "disabled setting persisted")
	testing.expect(t, reloaded.last_shown_at == g_ftips_unix, "cooldown timestamp persisted")
}

@(test)
test_feature_tips_reduce_motion_holds_resting_frame :: proc(t: ^testing.T) {
	st, sc, su, sr := ft_test_reset()
	defer ft_test_restore(st, sc, su, sr)

	g_ftips_force_reduce = true
	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.agent_count = 4
	app.active_agent = 0

	feature_tips_show(&g_ftips, .Pinch_Canvas, g_ftips_unix, false)
	anim := ft_test_frame(app, 100, 400)
	testing.expect(t, !anim, "Reduce Motion requests zero animation frames")
	testing.expect(t, g_ftips.anim_phase == ft_rest_phase(.Pinch_Canvas), "snaps to resting keyframe")
	testing.expect(t, g_ftips.vis.value == 1.0, "appears without slide travel")
}

// Every tip in every language, from the narrowest sidebar to a wide one.
@(test)
test_feature_tips_words_fit :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for loc in Locale do for id in Feature_Tip_Id do for w in ([]f32{168, 212, 236, 320}) {
		h := ft_height(loc, id, w)
		testing.expectf(t, h >= 48 && h <= 110, "%v %v at %v: %v", loc, id, w, h)
	}
}

@(test)
test_feature_tips_click_runs_action :: proc(t: ^testing.T) {
	st, sc, su, sr := ft_test_reset()
	defer ft_test_restore(st, sc, su, sr)

	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.agent_count = 4
	app.active_agent = 0
	app.sidebar_open = true
	app.sidebar_width = 244

	click_card :: proc(t: ^testing.T, app: ^App_State, id: Feature_Tip_Id) {
		g_ftips = Feature_Tips{last_active_agent = -1}
		feature_tips_show(&g_ftips, id, g_ftips_unix, false)
		g_ftips.vis = spring_init(1.0)
		_ = ft_test_frame(app, 100, 400)
		cx := g_ftips.card_r.x + 80
		cy := g_ftips.card_r.y + 30
		testing.expect(t, feature_tips_hover_pointer(cx, cy), "card is clickable")
		testing.expect(t, feature_tips_mouse_down(app, true, cx, cy), "card accepts press")
		testing.expect(t, feature_tips_mouse_up(app, 1280, 800, cx, cy), "card handles release")
		testing.expect(t, !g_ftips.has_active && id in g_ftips.used, "clicking retires tip as used")
	}

	// 1. Pinch_Canvas -> opens Canvas and zooms out
	saved_canvas := g_canvas
	defer g_canvas = saved_canvas
	g_canvas = {}
	click_card(t, app, .Pinch_Canvas)
	sheet := Rect{244, 0, 1036, 800}
	fr := Canvas_Frame{vp = sheet, area = sheet, hdr_h = 44, hdr_cy = 22}
	canvas_apply_pending(app, fr)
	testing.expect(t, canvas_is_open(), "Pinch_Canvas click opens Canvas")
	canvas_close()

	// 2. Sidebar_Swipe -> previews a live swipe on the active row, then springs cleanly home
	click_card(t, app, .Sidebar_Swipe)
	testing.expect(t, app.sb_swipe.shown_idx == 0 && app.sb_swipe.off.target < -10, "Sidebar_Swipe click previews swipe on active row")
	for _ in 0 ..< 120 do _ = sb_swipe_tick(app, 1.0 / 60.0)
	testing.expect(t, app.sb_swipe.shown_idx == -1, "previewed row springs home cleanly")

	// 3. Scheduled -> opens Scheduled page
	saved_sched := g_sched_ui
	defer g_sched_ui = saved_sched
	g_sched_ui = {}
	click_card(t, app, .Scheduled)
	testing.expect(t, g_sched_ui.page == .List, "Scheduled click opens Scheduled page")

	// 4. Launch_Ring -> opens sticky launch ring
	saved_ring := g_ring
	defer g_ring = saved_ring
	g_ring = Ring_Press{hovered = -1, chosen = -1}
	click_card(t, app, .Launch_Ring)
	testing.expect(t, g_ring.phase == .Open && g_ring.sticky, "Launch_Ring click opens sticky radial ring")
}

// The tips the welcome pages used to give, each when it just became useful: the first answer
// brings @, a long task brings "agents can start agents", a sleep in the middle of one brings
// remote. Doing the thing retires its tip.
@(test)
test_feature_tips_say_what_just_became_useful :: proc(t: ^testing.T) {
	st, sc, su, sr := ft_test_reset()
	defer ft_test_restore(st, sc, su, sr)
	defer free_all(context.temp_allocator)

	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.agent_count = 1
	app.active_agent = 0
	app.agents[0].id_len = copy(app.agents[0].id_buf[:], "t-first")

	_ = ft_test_frame(app, 100, 400)
	g_ftips_clock = FT_WARMUP_SEC + 10
	_ = ft_test_frame(app, 100, 400)
	testing.expect(t, !g_ftips.has_active, "nothing before anything has happened")

	// The first answer comes in.
	app.agents[0].turn = .Working
	_ = ft_test_frame(app, 100, 400)
	testing.expect(t, !g_ftips.has_active, "never while it works")
	app.agents[0].turn = .Idle
	_ = ft_test_frame(app, 100, 400)
	testing.expect(t, g_ftips.has_active && g_ftips.active == .Tag_Agent, "the first answer brings @")

	// Asking another agent retires it.
	app.agents[1].id_len = copy(app.agents[1].id_buf[:], "t-kid")
	app.agents[1].parent_id_len = copy(app.agents[1].parent_id_buf[:], "t-first")
	app.agent_count = 2
	_ = ft_test_frame(app, 100, 400)
	testing.expect(t, .Tag_Agent in g_ftips.used && !g_ftips.has_active, "a child retires @")
	testing.expect(t, .Many_Agents not_in g_ftips.used, "one child is not an agent starting agents")

	// A long task, a day later.
	g_ftips.vis = spring_init(0)
	g_ftips_unix += FT_COOLDOWN_SEC
	app.agents[0].turn = .Working
	_ = ft_test_frame(app, 100, 400)
	g_ftips_clock += FT_LONG_TURN_SEC + 1
	app.agents[0].turn = .Idle
	_ = ft_test_frame(app, 100, 400)
	testing.expect(t, g_ftips.has_active && g_ftips.active == .Many_Agents, "a long task brings agents starting agents")

	// Two children of one parent: an agent started them.
	app.agents[2].id_len = copy(app.agents[2].id_buf[:], "t-kid-2")
	app.agents[2].parent_id_len = copy(app.agents[2].parent_id_buf[:], "t-first")
	app.agent_count = 3
	_ = ft_test_frame(app, 100, 400)
	testing.expect(t, .Many_Agents in g_ftips.used, "two children retire it")

	// The Mac slept mid-task: remote comes first the next day.
	g_ftips.vis = spring_init(0)
	g_ftips_unix += FT_COOLDOWN_SEC
	g_ftips.slept_mid_turn = true
	_ = ft_test_frame(app, 100, 400)
	testing.expect(t, g_ftips.has_active && g_ftips.active == .Remote, "a sleep mid-task brings remote")

	// The new tips persist by name.
	g_ftips.used += {.Events}
	path := fmt.tprintf("%s/ft-new-%d.json", TEST_TMP, os.get_pid())
	defer os.remove(path)
	g_ftips.path = path
	ft_save(&g_ftips)
	g_ftips.path = ""
	back: Feature_Tips
	ft_load(&back, path)
	defer delete(back.path)
	testing.expect(t, back.used >= {.Tag_Agent, .Many_Agents, .Events}, "used tips read back")
}

// Clicking @ puts an @ in the message box, where the names come up.
@(test)
test_feature_tips_tag_click_starts_a_mention :: proc(t: ^testing.T) {
	st, sc, su, sr := ft_test_reset()
	defer ft_test_restore(st, sc, su, sr)
	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.agent_count = 1
	app.active_agent = 0
	feature_tips_show(&g_ftips, .Tag_Agent, g_ftips_unix, false)
	g_ftips.vis = spring_init(1.0)
	_ = ft_test_frame(app, 100, 400)
	cx, cy := g_ftips.card_r.x + 80, g_ftips.card_r.y + 30
	testing.expect(t, feature_tips_mouse_down(app, true, cx, cy))
	testing.expect(t, feature_tips_mouse_up(app, 1280, 800, cx, cy))
	testing.expect(t, strings.has_suffix(field_str(&app.composer_field), "@"), "an @ in the box")
}
