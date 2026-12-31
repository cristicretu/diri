package diri

import "core:slice"
import "core:strings"

// The composer of a chat pane that doesn't have the focus. It is the live one's own drawing
// (draw_ff_input_message and the settings row), with the pane's unsent draft in it, so the focus moving
// between panes changes how bright a pane is and nothing else. A press there only focuses the pane, so
// nothing here is hovered or clicked, and what the live composer notes for its own clicks stays as it was.

@(private = "file")
REST_SLOTS :: MAX_SPLIT_PANES + 1 // and the pane in the hand (split_hold.odin)

@(private = "file")
g_rest_field: [REST_SLOTS]Text_Field

// What a message box keeps beside its text. The live one's are g_cinline, g_cq, g_paste_chips, g_secret_chips
// and g_ctx_chips; a resting pane's change places with them while it is laid out or drawn, so both are drawn
// by the same code. Its words and paths are the draft's own (thread_drafts.odin), read anew each time.
@(private = "file")
Rest_Parts :: struct {
	inline:     Composer_Inline,
	quotes:     Composer_Quotes,
	quote_hash: [CQ_CAP]u64, // the words a quote's height was measured with
	pastes:     Composer_Paste_Chips,
	mentions:   Composer_Context_State,
	secrets:    [SECRET_CHIP_CAP]Composer_Secret_Chip,
	secret_n:   int,
	secret_r:   [2][SECRET_CHIP_CAP]Rect,
	secure_r:   Rect,
	secret_open: int,
}

@(private = "file")
g_rest_parts: [REST_SLOTS]Rest_Parts
@(private = "file")
g_rest_on: ^Text_Field // the resting field whose parts are in their place now

// What is kept beside the text (attachments, quotes, pasted text, secrets, mentions) is this field's.
composer_has_parts :: proc(f: ^Text_Field) -> bool {
	return f != nil && f == (g_rest_on != nil ? g_rest_on : &g_app.composer_field)
}

@(private = "file")
rest_swap :: proc(p: ^Rest_Parts) {
	swap_big(&g_cinline, &p.inline)
	swap_big(&g_cq, &p.quotes)
	swap_big(&g_paste_chips, &p.pastes)
	swap_big(&g_ctx_chips, &p.mentions)
	for i in 0 ..< max(g_secret_chips.n, p.secret_n) do swap_big(&g_secret_chips.chips[i], &p.secrets[i])
	swap_big(&g_secret_chips.pill_r, &p.secret_r[0])
	swap_big(&g_secret_chips.x_r, &p.secret_r[1])
	swap_big(&g_secret_chips.secure_all_r, &p.secure_r)
	g_secret_chips.n, p.secret_n = p.secret_n, g_secret_chips.n
	g_secret_chips.open1, p.secret_open = p.secret_open, g_secret_chips.open1
}

// The draft under `key`, as a field to lay out, with its parts in place until rest_end. Not nested.
rest_begin :: proc(app: ^App_State, slot: int, key: Td_Key) -> (f: ^Text_Field, atts: []string) {
	f = &g_rest_field[slot]
	p := &g_rest_parts[slot]
	rest_swap(p)
	g_rest_on = f
	text: string
	cursor: int
	d := thread_draft_at(app, key) // thread_drafts.odin
	if d != nil do atts = d.body.atts[:]
	text, cursor = rest_fill(p, d)
	if privacy_mode_active() do text = privacy_redact_text(text, context.temp_allocator)
	if field_str(f) == text do return
	f.grow = true
	field_clear(f)
	_ = field_append_text(f, text, true)
	f.cursor = clamp(cursor, 0, f.len)
	f.stick_bottom = f.cursor == f.len
	return
}

rest_end :: proc(slot: int) {
	g_rest_on = nil
	rest_swap(&g_rest_parts[slot])
}

// Nothing written, attached or pasted. Between rest_begin and rest_end.
rest_empty :: proc(f: ^Text_Field, atts: []string) -> bool {
	return f.len == 0 && len(atts) == 0 && g_paste_chips.n == 0 && g_secret_chips.n == 0
}

// The parts of `d`, which borrow from it, and its text with a character wherever one of them is: what
// stash_text_apply and stash_parts_apply (prompt_stash.odin) make of it when the pane gets the focus.
@(private = "file")
rest_fill :: proc(p: ^Rest_Parts, d: ^Thread_Draft) -> (text: string, cursor: int) {
	composer_inline_borrow_begin()
	g_cq.n, g_cq.open, g_cq.hit_n = 0, 0, 0
	g_paste_chips.open1, g_secret_chips.n, g_secret_chips.open1, g_ctx_chips.n = 0, 0, 0, 0
	if d == nil {
		g_paste_chips.n = 0
		return
	}
	e := &d.body

	Mark :: struct {at, end, key: int}
	marks := make([dynamic]Mark, 0, 8, context.temp_allocator)
	mask: u32
	for q in e.quotes do if q.n > 0 && q.n <= INLINE_QUOTE_MAX do mask |= 1 << u32(q.n)
	placed: u128
	quotes: Maybe(u32) = mask
	if len(e.quotes) == 0 do quotes = nil // they are in the text
	ref, ok := inline_ref_next(e.text, 0, e.atts[:], quotes = quotes)
	for ok {
		if placed & (1 << u128(ref.idx)) == 0 { // one place each
			placed |= 1 << u128(ref.idx)
			append(&marks, Mark{ref.at, ref.end, composer_inline_borrow(e.atts[ref.idx], false)})
		}
		ref, ok = inline_ref_next(e.text, ref.end, e.atts[:], quotes = quotes)
	}
	for &q in e.quotes {
		if g_cq.n == CQ_CAP do break
		at, end := 0, 0 // one without a place comes first
		if q.n > 0 {
			mark := inline_ref_text(.Quote, q.n)
			if i := strings.index(e.text, mark); i >= 0 do at, end = i, i + len(mark)
		}
		key := composer_inline_borrow("", true)
		append(&marks, Mark{at, end, key})
		c := &g_cq.q[g_cq.n]
		c.key, c.text, c.who, c.prefix, c.selection = key, q.text, q.who, q.prefix, q.selection
		if h := text_hash(q.text) ~ text_hash(q.prefix) * 31; p.quote_hash[g_cq.n] != h do p.quote_hash[g_cq.n], c.full_w = h, 0
		g_cq.n += 1
	}

	text, cursor = e.text, d.cursor
	if len(marks) > 0 {
		slice.stable_sort_by(marks[:], proc(a, b: Mark) -> bool {return a.at < b.at})
		sb := strings.builder_make_len_cap(0, len(e.text) + 4 * len(marks), context.temp_allocator)
		at := 0
		for m in marks {
			strings.write_string(&sb, e.text[at:m.at])
			b := inline_tok_bytes(m.key)
			strings.write_bytes(&sb, b[:])
			at = m.end
			if m.at < d.cursor || m.at == m.end do cursor += 4 - (m.end - m.at)
		}
		strings.write_string(&sb, e.text[at:])
		text = strings.to_string(sb)
		composer_inline_renumber(text)
	}

	n := min(len(e.pastes), PASTE_CHIP_CAP)
	for t, i in e.pastes[:n] {
		c := &g_paste_chips.chips[i]
		if i < g_paste_chips.n && raw_data(c.text) == raw_data(t) && len(c.text) == len(t) do continue // its lines are counted
		c^ = {text = t, byte_len = len(t), line_count = paste_count_lines(t)}
		c.label_len = copy(c.label_buf[:], paste_format_label(c.byte_len, c.line_count))
	}
	g_paste_chips.n = n

	g_secret_chips.n = min(len(e.secrets), SECRET_CHIP_CAP)
	for i in 0 ..< g_secret_chips.n do g_secret_chips.chips[i] = e.secrets[i]

	gen := u64(1)
	for &c in e.contexts[:min(len(e.contexts), CTX_CHIP_CAP)] {
		g_ctx_chips.chips[g_ctx_chips.n] = Context_Chip{kind = c.kind, token = c.token, label = c.label}
		g_ctx_chips.n += 1
		gen = gen * 31 + text_hash(c.token) + u64(c.kind)
	}
	g_ctx_chips.gen = gen | 1 << 63 // never the live box's, which counts up from 0 (mention_tokens_cached)
	return
}

// How high the composer of every pane without the focus is: as its own draft needs, not the focused one's.
// Between the two layouts of a frame, once the widths are known.
composer_rest_heights :: proc(app: ^App_State, sp: ^Split_Tab, vis: ^Split_Visual_State) {
	for pi in 0 ..< MAX_SPLIT_PANES {
		vis.pane_rest_h[pi], vis.pane_rest_pad[pi] = 0, 0
		if pi >= sp.pane_count || pi == sp.focused || !vis.pane_on[pi] || vis.pane_folded[pi] do continue
		ai := sp.panes[pi]
		if ai < 0 || ai >= app.agent_count || row_kind(&app.agents[ai]) != .Chat do continue
		f, atts := rest_begin(app, pi, td_key_agent(app, ai))
		vis.pane_rest_h[pi] = composer_desired_height(f, vis.pane_comp_rects[pi].w, false, len(atts), atts)
		rest_end(pi)
		live := app_store_thread_for_agent(app, ai)
		pr, comp := vis.pane_rects[pi], vis.pane_comp_rects[pi]
		room := pr.y + pr.h - vis.pane_rest_h[pi] - 16 - 10 - vis.pane_vp_rects[pi].y // split_pane_place
		pad, _ := split_rest_cards(nil, app, pi, ai, live, comp, room, nil, 0) // split_rest.odin
		vis.pane_rest_pad[pi] = pad + gemini_banner(live, comp, 0, app.locale).pad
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
	f, atts := rest_begin(app, pi, td_key_agent(app, ai))
	defer rest_end(pi)
	spec := model_spec_by_id(live != nil ? live.model_id : "")
	busy := live != nil && (live.running || thread_enter_waits(live, spec, false))
	hint := tr(app.locale, busy ? .Followup_Placeholder : .Reply_Placeholder)
	waits := false
	if live != nil { // what ask_ui_placeholder says once the pane has the focus
		_, q := ask_rest(live)
		ap := approval_ui_next(live)
		if ap != nil do hint = APPR_PLACEHOLDER
		else if q != nil && q.provider != "acp" do hint = tr(app.locale, .Ask_Own_Answer)
		waits = ap != nil || q != nil
	}
	suggests := !waits && !busy && prompt_suggestion_stands(live, spec.provider) && rest_empty(f, atts) && g_cq.n == 0
	input_r := rest_box_draw(dl, app, f, atts, live, spec, rest_chip(app, ai, spec), suggests ? "" : hint, busy, r, solid_over_blur, th)
	if suggests do prompt_suggestion_draw_over(dl, input_r, live.suggestion, th)
}

// The box and the row under it. Between rest_begin and rest_end. `live`: nil for a new session (split_panes.odin).
rest_box_draw :: proc(dl: ^Draw_List, app: ^App_State, f: ^Text_Field, atts: []string, live: ^Store_Thread, spec: Model_Spec, chip: Model_Chip, hint: string, busy: bool, r: Rect, solid_over_blur: bool, th: ^Theme) -> (input_r: Rect) {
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

	empty := rest_empty(f, atts)
	hit: Composer_Voice_Hit
	attach_r, mode_r: Rect
	input_r, attach_r, mode_r, _ = draw_ff_input_message(
		dl, r, f, hint, model_trigger_label(spec, live), spec.logo_id,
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
	return
}
