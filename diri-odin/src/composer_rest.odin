package diri

// The composer of a chat pane that doesn't have the focus. It is the live one's own drawing
// (draw_ff_input_message and the settings row), with the pane's unsent draft in it, so the focus moving
// between panes changes how bright a pane is and nothing else. A press there only focuses the pane, so
// nothing here is hovered or clicked, and what the live composer notes for its own clicks stays as it was.

@(private = "file")
g_rest_field: [MAX_SPLIT_PANES]Text_Field

// Pane `pi`'s draft, as a field to lay out.
@(private = "file")
rest_field :: proc(app: ^App_State, pi, ai: int) -> (f: ^Text_Field, atts: []string) {
	f = &g_rest_field[pi]
	text: string
	cursor: int
	text, atts, cursor = thread_draft_rest(app, td_key_agent(app, ai)) // thread_drafts.odin
	if privacy_mode_active() do text = privacy_redact_text(text, context.temp_allocator)
	if field_str(f) == text do return
	f.grow = true
	field_clear(f)
	_ = field_append_text(f, text, true)
	f.cursor = clamp(cursor, 0, f.len)
	f.stick_bottom = f.cursor == f.len
	return
}

// How high the composer of every pane without the focus is: as its own draft needs, not the focused one's.
// Between the two layouts of a frame, once the widths are known.
composer_rest_heights :: proc(app: ^App_State, sp: ^Split_Tab, vis: ^Split_Visual_State) {
	for pi in 0 ..< MAX_SPLIT_PANES {
		vis.pane_rest_h[pi] = 0
		if pi >= sp.pane_count || pi == sp.focused || !vis.pane_on[pi] || vis.pane_folded[pi] do continue
		ai := sp.panes[pi]
		if ai < 0 || ai >= app.agent_count || row_kind(&app.agents[ai]) != .Chat do continue
		f, atts := rest_field(app, pi, ai)
		vis.pane_rest_h[pi] = composer_desired_height(f, vis.pane_comp_rects[pi].w, false, len(atts))
	}
}

// The composer height pane `pi` is laid out with; `comp_h` is the focused one's.
split_pane_comp_h :: proc(sp: ^Split_Tab, vis: ^Split_Visual_State, pi: int, comp_h: f32) -> f32 {
	return pi == sp.focused || vis.pane_rest_h[pi] <= 0 ? comp_h : vis.pane_rest_h[pi]
}

// The model button of the chat in row `ai`: its own level and modes, not the focused chat's.
rest_chip :: proc(app: ^App_State, ai: int, spec: Model_Spec) -> (chip: Model_Chip) {
	active, id, id_len := app.active_agent, app.active_thread_id_buf, app.active_thread_id_len
	app.active_agent = ai
	app_set_active_thread_id(app, agent_id(&app.agents[ai])) // a chat is found by its id
	chip = model_chip(spec, true)
	app.active_agent, app.active_thread_id_buf, app.active_thread_id_len = active, id, id_len
	chip.live = false // the live chip's motion is not this one's
	return
}

composer_rest_draw :: proc(dl: ^Draw_List, app: ^App_State, pi, ai: int, live: ^Store_Thread, r: Rect, solid_over_blur: bool, th: ^Theme) {
	edit_field, edit_r := g_edit.hit_field, g_edit.hit_r
	footer, meter, armed := g_composer_footer, g_ctx_meter, g_sched_ui.armed
	perm_r, perm_flying, perm_open := g_perm_ui.ctrl_r, g_perm_ui.flying, g_perm_ui.menu_open
	swap, mic_r, cancel_r, done_r, settings_r := g_cvoice.swap, g_cvoice.mic_r, g_cvoice.cancel_r, g_cvoice.done_r, g_cvoice.settings_r
	defer {
		g_edit.hit_field, g_edit.hit_r = edit_field, edit_r
		g_composer_footer, g_ctx_meter, g_sched_ui.armed = footer, meter, armed
		g_perm_ui.ctrl_r, g_perm_ui.flying, g_perm_ui.menu_open = perm_r, perm_flying, perm_open
		g_cvoice.swap, g_cvoice.mic_r, g_cvoice.cancel_r, g_cvoice.done_r, g_cvoice.settings_r = swap, mic_r, cancel_r, done_r, settings_r
	}
	// Dictation, an armed schedule and an open menu belong to the live composer.
	g_sched_ui.armed, g_perm_ui.flying, g_perm_ui.menu_open, g_cvoice.swap = false, false, false, 0

	f, atts := rest_field(app, pi, ai)
	spec := model_spec_by_id(live != nil ? live.model_id : "")
	chip := rest_chip(app, ai, spec)
	empty := f.len == 0 && len(atts) == 0
	busy := live != nil && (live.running || thread_enter_waits(live, spec, false))
	hit: Composer_Voice_Hit
	_, attach_r, mode_r, _ := draw_ff_input_message(
		dl, r, f, tr(app.locale, busy ? .Followup_Placeholder : .Reply_Placeholder), model_trigger_label(spec, live), spec.logo_id,
		busy || (empty && group_any_typing(app, live)), false, false, 1, th, app.size_tier, -1e6, -1e6, true, nil,
		atts, nil, &app.voice, &hit, solid_over_blur, chip,
	)

	right := attach_r.x - FOOTER_GAP
	if sw := prompt_stash_footer_w_for(!empty); sw > 0 && right - sw - FOOTER_GAP > mode_r.x + mode_r.w + PERM_CTRL_ICON_W + 16 {
		prompt_stash_footer_mark(dl, Rect{right - sw, mode_r.y, sw, mode_r.h}, blades_panel_theme(th).text_secondary)
		right -= sw + FOOTER_GAP
	}
	_, perm := perm_ui_label(app, live, spec.provider)
	out := composer_footer_layout({
		left        = mode_r.x + mode_r.w + FOOTER_GAP,
		right       = right,
		y           = mode_r.y,
		h           = mode_r.h,
		meter_w     = ctx_meter_w(live),
		perm_w      = perm_ui_control_w(perm),
		perm_icon_w = PERM_CTRL_ICON_W,
		chip_h      = 22,
	})
	row_th := skin_footer_theme(th, mode_r) // skin_blades.odin
	bare_th := blades_panel_theme(&row_th)
	draw_context_meter(dl, out.meter, live, &bare_th, -1e6, -1e6, true)
	perm_ui_draw_control(dl, app, out.perm, out.perm_mode == .Icon, live, spec.provider, &row_th, -1e6, -1e6, true)
}
