package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"

@(test)
test_help_helpers_and_segmented_hit :: proc(t: ^testing.T) {
	// Typing prefix progresses with held time.
	testing.expect_value(t, help_typed_prefix("hello", 0), "")
	testing.expect_value(t, help_typed_prefix("hello", HELP_TYPE_EACH * 3 + 0.001), "hel")
	testing.expect_value(t, help_typed_prefix("hello", 10.0), "hello")

	// Segmented tab hit testing maps cleanly across slots.
	r := Rect{100, 50, 406, 34} // inner 400px -> 100px per slot for 4 slots
	i0, ok0 := help_segmented_hit(r, 4, 120, 65)
	testing.expect(t, ok0 && i0 == 0)
	i2, ok2 := help_segmented_hit(r, 4, 340, 65)
	testing.expect(t, ok2 && i2 == 2)
	_, ok_out := help_segmented_hit(r, 4, 50, 65)
	testing.expect(t, !ok_out)
}

@(test)
test_help_settings_interactions_and_screenshots :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/help-settings-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}

	png, has_png := os.lookup_env("DIRI_HELP_PNG", context.allocator)
	defer if has_png do delete(png)

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	saved_help := g_help
	saved_clk := g_help_clock
	saved_red := g_help_force_reduce
	defer {
		diri_os_wake_owner_only(false)
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		g_app.settings_tab = .General
		g_app.settings_scroll.offset = 0
		g_help = saved_help
		g_help_clock = saved_clk
		g_help_force_reduce = saved_red
	}

	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	F :: struct {
		quads: [^]Quad,
		cap:   i32,
		qc:    i32,
		bg:    [4]f32,
		w, h:  f32,
	}
	frame :: proc(f: ^F, events: ..Event) -> bool {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		return app_frame(raw_data(events), i32(len(events)), f.w, f.h, 1.0 / 60, f.quads, f.cap, &f.qc, &f.bg, &dark, &ime)
	}
	click_at :: proc(f: ^F, x, y: f32) {
		_ = frame(f, Event{kind = .Mouse_Move, x = x, y = y})
		_ = frame(f, Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		_ = frame(f, Event{kind = .Mouse_Up, x = x, y = y})
		_ = frame(f)
	}
	click_rect :: proc(f: ^F, r: Rect) {
		click_at(f, r.x + r.w * 0.5, r.y + r.h * 0.5)
	}
	click_slot :: proc(f: ^F, r: Rect, n, idx: int) {
		inner_w := r.w - 6.0
		sx := r.x + 3.0 + (f32(idx) + 0.5) * (inner_w / f32(n))
		click_at(f, sx, r.y + r.h * 0.5)
	}
	save_png :: proc(f: ^F, dir, name: string) {
		if len(dir) == 0 do return
		bg := f.bg
		bg[3] = 1
		_ = diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", dir, name), f.qc, f.w, f.h, &bg[0])
	}

	f := F{w = 1100, h = 760}
	f.quads = diri_os_headless_quad_buf(&f.cap)
	app_init()
	g_app.onboarding.active = false
	g_app.dark_mode = true
	g_help = {}
	g_help_clock = 2.4
	g_help_force_reduce = false

	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
	g_app.settings_tab = .Help
	g_app.settings_scroll.offset = 0
	for _ in 0 ..< 16 do _ = frame(&f)

	testing.expect(t, g_app.settings_scroll.content_h > 3200.0, "Help renders full spacious catalog")
	testing.expect(t, g_help.comp_model_r.w > 0, "Composer controls laid out")

	if has_png {
		save_png(&f, png, "01-dark-chats-approvals")
		stops := [?]struct {
			topic: Help_Topic_Id,
			name:  string,
		}{
			{.Approvals, "02-dark-approvals"},
			{.Agents, "03-dark-agents"},
			{.Splits, "04-dark-splits"},
			{.Canvas, "05-dark-canvas"},
			{.Launch_Ring, "06-dark-launch-ring"},
			{.Terminals, "07-dark-terminals"},
			{.Changes, "08-dark-changes"},
			{.Notes, "09-dark-notes"},
			{.Browser, "10-dark-browser"},
			{.Computer_Use, "11-dark-cua"},
			{.Automations, "12-dark-automations"},
			{.Mcp, "13-dark-mcp"},
			{.Remote, "14-dark-remote"},
			{.Privacy, "15-dark-privacy"},
		}
		for st in stops {
			g_app.settings_scroll.offset = help_jump_offset(&g_help, &g_app.settings_scroll, st.topic)
			for _ in 0 ..< 6 do _ = frame(&f)
			save_png(&f, png, st.name)
		}
		// Light mode checks
		g_app.dark_mode = false
		g_app.settings_scroll.offset = 0
		for _ in 0 ..< 4 do _ = frame(&f)
		save_png(&f, png, "16-light-top")

		g_app.settings_scroll.offset = help_jump_offset(&g_help, &g_app.settings_scroll, .Launch_Ring)
		for _ in 0 ..< 4 do _ = frame(&f)
		save_png(&f, png, "17-light-launch-ring")

		g_app.settings_scroll.offset = help_jump_offset(&g_help, &g_app.settings_scroll, .Computer_Use)
		for _ in 0 ..< 4 do _ = frame(&f)
		save_png(&f, png, "18-light-cua")
	}

	// Verify interactive controls through real pointer clicks!
	g_app.dark_mode = true

	// 0. Jump link scrolls to MCP cleanly below the top fade mask, then Compact mode switch toggles!
	g_app.settings_scroll.offset = 0
	for _ in 0 ..< 4 do _ = frame(&f)
	click_rect(&f, g_help.jump_r[.Mcp])
	for _ in 0 ..< 4 do _ = frame(&f)
	testing.expect(t, g_app.settings_scroll.offset > 2000.0, "Jump link scrolled to MCP")
	{
		fade := scroll_fade_make(g_help.vp, g_app.settings_scroll.offset, g_app.settings_scroll.content_h)
		title_glyph_y := g_help.pane.y + 68.0 - g_app.settings_scroll.offset + g_help.topic_y[.Mcp] + 4.0
		testing.expect_value(t, scroll_fade_alpha_at(title_glyph_y, fade), f32(1.0))
	}
	click_rect(&f, g_help.mcp_switch_r)
	testing.expect(t, g_help.mcp_compact, "MCP Compact mode toggled on")

	// 1. Composer controls at top
	g_app.settings_scroll.offset = 0
	for _ in 0 ..< 4 do _ = frame(&f)
	click_rect(&f, g_help.comp_target_r)
	testing.expect_value(t, g_help.comp_target, 2)
	click_rect(&f, g_help.comp_model_r)
	testing.expect_value(t, g_help.comp_agent, 1)
	click_rect(&f, g_help.comp_effort_r[3])
	testing.expect_value(t, g_help.comp_effort, 3)
	click_rect(&f, g_help.comp_perm_r)
	testing.expect_value(t, g_help.comp_perm, 1)
	click_rect(&f, g_help.comp_followup_r)
	testing.expect(t, !g_help.comp_queue)
	click_rect(&f, g_help.comp_mic_r)
	testing.expect(t, g_help.comp_dictating)

	// 2. Real Approval card (draw_ff_ask_card)
	g_app.settings_scroll.offset = help_jump_offset(&g_help, &g_app.settings_scroll, .Approvals)
	for _ in 0 ..< 4 do _ = frame(&f)
	testing.expect_value(t, g_help.ask_hit.opt_n, 3)
	click_rect(&f, g_help.ask_hit.opt_r[0])
	testing.expect_value(t, g_help.ask_choice, 1)
	click_rect(&f, g_help.ask_reset_r)
	testing.expect_value(t, g_help.ask_choice, 0)

	// 3. Agents & tree fold
	g_app.settings_scroll.offset = help_jump_offset(&g_help, &g_app.settings_scroll, .Agents)
	for _ in 0 ..< 4 do _ = frame(&f)
	click_rect(&f, g_help.agent_chip_r[2])
	testing.expect_value(t, g_help.agent_pick, 2)
	click_rect(&f, g_help.agent_fold_r)
	testing.expect(t, !g_help.agent_tree_open)

	// 4. Splits & sidebar row segmented tabs
	g_app.settings_scroll.offset = help_jump_offset(&g_help, &g_app.settings_scroll, .Splits)
	for _ in 0 ..< 4 do _ = frame(&f)
	click_slot(&f, g_help.split_tabs_r, 4, 2)
	testing.expect_value(t, g_help.split_mode, 2)
	click_slot(&f, g_help.row_tabs_r, 5, 2)
	testing.expect_value(t, g_help.row_state, 2)

	// 5. Canvas zoom toggle
	g_app.settings_scroll.offset = help_jump_offset(&g_help, &g_app.settings_scroll, .Canvas)
	for _ in 0 ..< 4 do _ = frame(&f)
	click_rect(&f, g_help.canvas_toggle_r)
	testing.expect(t, !g_help.canvas_out)

	// 8. Changes segmented tabs, Stage hunk, Add to prompt
	g_app.settings_scroll.offset = help_jump_offset(&g_help, &g_app.settings_scroll, .Changes)
	for _ in 0 ..< 4 do _ = frame(&f)
	click_slot(&f, g_help.diff_tabs_r, 3, 1)
	testing.expect_value(t, g_help.diff_scope, 1)
	click_rect(&f, g_help.diff_stage_r)
	testing.expect(t, g_help.diff_staged)
	click_rect(&f, g_help.diff_add_r)
	testing.expect(t, g_help.diff_in_prompt)

	// 9. Notes checkboxes & slash menu
	g_app.settings_scroll.offset = help_jump_offset(&g_help, &g_app.settings_scroll, .Notes)
	for _ in 0 ..< 4 do _ = frame(&f)
	click_rect(&f, g_help.note_check_r[1])
	testing.expect(t, g_help.note_checks[1])
	click_rect(&f, g_help.note_slash_r)
	testing.expect(t, !g_help.note_slash_open)

	// 10. Browser markup & Add to chat
	g_app.settings_scroll.offset = help_jump_offset(&g_help, &g_app.settings_scroll, .Browser)
	for _ in 0 ..< 4 do _ = frame(&f)
	click_rect(&f, g_help.markup_btn_r[2])
	testing.expect_value(t, g_help.markup_tool, 2)
	click_rect(&f, g_help.markup_add_r)
	testing.expect(t, g_help.markup_sent)

	// 12. Automations GitHub tab + Approve and send
	g_app.settings_scroll.offset = help_jump_offset(&g_help, &g_app.settings_scroll, .Automations)
	for _ in 0 ..< 4 do _ = frame(&f)
	click_slot(&f, g_help.event_tabs_r, 4, 1)
	testing.expect_value(t, g_help.event_src, 1)
	click_rect(&f, g_help.event_reply_r[0])
	testing.expect_value(t, g_help.event_reply, 1)

	// 14. Remote & Sandbox tabs + offline toggle
	g_app.settings_scroll.offset = help_jump_offset(&g_help, &g_app.settings_scroll, .Remote)
	for _ in 0 ..< 4 do _ = frame(&f)
	click_slot(&f, g_help.env_tabs_r, 4, 1)
	testing.expect_value(t, g_help.env_pick, 1)
	if has_png {
		save_png(&f, png, "14b-dark-remote-host")
	}
	click_slot(&f, g_help.env_tabs_r, 4, 3)
	testing.expect_value(t, g_help.env_pick, 3)
	click_rect(&f, g_help.sandbox_net_r)
	testing.expect(t, !g_help.sandbox_offline)

	// 15. Privacy mode ON
	g_app.settings_scroll.offset = help_jump_offset(&g_help, &g_app.settings_scroll, .Privacy)
	for _ in 0 ..< 4 do _ = frame(&f)
	click_rect(&f, g_help.privacy_switch_r)
	testing.expect(t, g_help.privacy_on)
	if has_png {
		save_png(&f, png, "15b-dark-privacy-on")
	}

	// Go further Open Keyboard
	g_app.settings_scroll.offset = max(0, g_app.settings_scroll.content_h - g_help.vp.h)
	for _ in 0 ..< 4 do _ = frame(&f)
	click_rect(&f, g_help.after_keys_r)
	testing.expect_value(t, g_app.settings_tab, Settings_Tab.Keyboard)

	// Reduce motion check
	g_app.settings_tab = .Help
	g_app.settings_scroll.offset = 0
	g_help.comp_dictating = false
	g_help_force_reduce = true
	for _ in 0 ..< 4 do _ = frame(&f)
	testing.expect(t, g_help.reduce)
}
