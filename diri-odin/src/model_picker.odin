package diri

// ── Model picker layout ─────────────────────────────────────────────────────
// Three columns, as T3 Code's picker: a rail of provider logos, the models of the
// highlighted provider, and that model's reasoning levels. One provider's list at a time
// keeps the menu short. The roving index stays a catalog index, so keyboard navigation
// walks every model and the rail follows it.

PICKER_RAIL_W   :: 44.0
PICKER_MODELS_W :: 228.0
PICKER_EFFORT_W :: 132.0
PICKER_PAD      :: 6.0
PICKER_ROW      :: 28.0 // row pitch; rows are PICKER_ROW - 2 tall
PICKER_RAIL_ROW :: 34.0
PICKER_HEADER_H :: 24.0

// Provider shown when no model is highlighted (a rail pick of a provider with no models).
@(private = "file") g_picker_provider: Agent_Provider

model_picker_open_reset :: proc(app: ^App_State) {
	if models_reload_acp() do app.assistant_mode = model_index_by_id(model_selected_id()) // acp_catalog.odin
	g_picker_provider = model_current(app).provider
}

@(private = "file")
picker_has_efforts :: proc(cat: []Model_Spec) -> bool {
	for m in cat do if m.efforts != {} do return true
	return false
}

model_picker_size :: proc(cat: []Model_Spec) -> (w, h: f32) {
	w = PICKER_RAIL_W + PICKER_MODELS_W + (picker_has_efforts(cat) ? PICKER_EFFORT_W : 0)
	most_rows := 1
	per: [Agent_Provider]int
	for m in cat do per[m.provider] += 1
	for p in Agent_Provider do most_rows = max(most_rows, per[p])
	most_eff := 0
	for m in cat {
		opts: [16]Effort_Level
		most_eff = max(most_eff, effort_options(m, &opts))
	}
	rails := 0
	for p in Agent_Provider do if picker_rail_shown(cat, p) do rails += 1
	body := max(f32(most_rows) * PICKER_ROW, most_eff > 0 ? PICKER_HEADER_H + f32(most_eff) * PICKER_ROW : 0, f32(rails) * PICKER_RAIL_ROW)
	return w, body + PICKER_PAD * 2
}

model_picker_provider :: proc(cat: []Model_Spec, roving: int) -> Agent_Provider {
	if roving >= 0 && roving < len(cat) do return cat[roving].provider
	return g_picker_provider
}

// Other agents (ACP, acp_catalog.odin) get a rail entry only when one is installed; the native
// providers always show, with a note when their CLI is missing.
@(private = "file")
picker_rail_shown :: proc(cat: []Model_Spec, p: Agent_Provider) -> bool {
	if p != .Acp do return true
	for m in cat do if m.provider == .Acp do return true
	return false
}

model_picker_rail_rect :: proc(popup: Rect, p: Agent_Provider) -> Rect {
	return Rect{popup.x + PICKER_PAD, popup.y + PICKER_PAD + f32(int(p)) * PICKER_RAIL_ROW, PICKER_RAIL_W - PICKER_PAD * 2, PICKER_RAIL_ROW - 2}
}

// Catalog index of the k-th row for `prov`, or -1.
@(private = "file")
picker_row_model :: proc(cat: []Model_Spec, prov: Agent_Provider, k: int) -> int {
	n := 0
	for m, i in cat {
		if m.provider != prov do continue
		if n == k do return i
		n += 1
	}
	return -1
}

@(private = "file")
picker_row_rect :: proc(popup: Rect, k: int) -> Rect {
	return Rect{popup.x + PICKER_RAIL_W + PICKER_PAD, popup.y + PICKER_PAD + f32(k) * PICKER_ROW, PICKER_MODELS_W - PICKER_PAD * 2, PICKER_ROW - 2}
}

@(private = "file")
picker_effort_rect :: proc(popup: Rect, k: int) -> Rect {
	x := popup.x + PICKER_RAIL_W + PICKER_MODELS_W
	return Rect{x + PICKER_PAD, popup.y + PICKER_PAD + PICKER_HEADER_H + f32(k) * PICKER_ROW, popup.w - PICKER_RAIL_W - PICKER_MODELS_W - PICKER_PAD * 2, PICKER_ROW - 2}
}

// Catalog index of the model row under (x, y), or -1.
model_picker_model_hit :: proc(popup: Rect, cat: []Model_Spec, roving: int, x, y: f32) -> int {
	prov := model_picker_provider(cat, roving)
	for k in 0 ..< len(cat) {
		mi := picker_row_model(cat, prov, k)
		if mi < 0 do break
		if rect_contains(picker_row_rect(popup, k), x, y) do return mi
	}
	return -1
}

// A rail click: highlight the selected model when it belongs to `p`, else its first model.
model_picker_rail_hit :: proc(popup: Rect, cat: []Model_Spec, selected: int, x, y: f32) -> (roving: int, hit: bool) {
	for p in Agent_Provider {
		if !picker_rail_shown(cat, p) || !rect_contains(model_picker_rail_rect(popup, p), x, y) do continue
		g_picker_provider = p
		if selected >= 0 && selected < len(cat) && cat[selected].provider == p do return selected, true
		return picker_row_model(cat, p, 0), true
	}
	return -1, false
}

model_picker_effort_hit :: proc(popup: Rect, cat: []Model_Spec, roving: int, x, y: f32) -> (model: int, e: Effort_Level, hit: bool) {
	if roving < 0 || roving >= len(cat) || popup.w <= PICKER_RAIL_W + PICKER_MODELS_W do return -1, .Default, false
	opts: [16]Effort_Level
	n := effort_options(cat[roving], &opts)
	for k in 0 ..< n {
		if rect_contains(picker_effort_rect(popup, k), x, y) do return roving, opts[k], true
	}
	return -1, .Default, false
}

draw_model_picker :: proc(dl: ^Draw_List, popup: Rect, cat: []Model_Spec, roving, selected: int, mx, my: f32, th: ^Theme, pt: f32) {
	prov := model_picker_provider(cat, roving)
	b_has := [Agent_Provider]bool{}
	for m in cat do b_has[m.provider] = true

	// Rail
	for p in Agent_Provider {
		if !picker_rail_shown(cat, p) do continue
		rr := model_picker_rail_rect(popup, p)
		hov := rect_contains(rr, mx, my)
		if p == prov do draw_rect(dl, rr, th.hover_fill, 9.0)
		else if hov do draw_rect(dl, rr, th.hover_fill, 9.0)
		logo := model_logo_for_provider(p)
		tint := b_has[p] ? agent_logo_tint(logo, th) : th.text_muted
		if !b_has[p] do tint[3] *= 0.6
		if p == .Acp {
			draw_ui_icon(dl, .Dots_Horizontal, rr.x + rr.w * 0.5, rr.y + rr.h * 0.5, 15.0, p == prov ? th.text : th.text_secondary)
		} else {
			draw_agent_logo(dl, logo, rr.x + rr.w * 0.5, rr.y + rr.h * 0.5, 14.0, tint)
		}
	}
	draw_rect(dl, Rect{popup.x + PICKER_RAIL_W, popup.y + 8, 1, popup.h - 16}, th.border)

	// Models of the highlighted provider
	if !b_has[prov] {
		r := picker_row_rect(popup, 0)
		note := model_provider_note(prov, model_provider_status(prov))
		draw_text_ellipsized(dl, len(note) > 0 ? note : "No models", r.x + 10, r, r.w - 20, pt - 0.5, th.text_muted, .Regular)
	}
	for k in 0 ..< len(cat) {
		mi := picker_row_model(cat, prov, k)
		if mi < 0 do break
		ir := picker_row_rect(popup, k)
		if mi == roving do draw_rect(dl, ir, th.hover_fill, 8.0)
		active := mi == selected || mi == roving
		lx := ir.x + 10
		if prov == .Acp {
			// Each agent is its own product: its logo when Diri has one, else the name alone.
			if cat[mi].logo_id >= 0 do draw_agent_logo(dl, cat[mi].logo_id, lx + 7.0, ir.y + ir.h * 0.5, 13.0, active ? agent_logo_tint(cat[mi].logo_id, th) : th.text_secondary)
			lx += 22
		}
		draw_text_ellipsized(dl, cat[mi].label, lx, ir, max(0, ir.w - 34 - (lx - ir.x - 10)), pt, active ? th.text : th.text_secondary, .Regular)
		if mi == selected do draw_check_icon(dl, ir.x + ir.w - 13.0, ir.y + ir.h * 0.5, th.text_secondary)
	}

	// Reasoning levels of the highlighted model
	if popup.w <= PICKER_RAIL_W + PICKER_MODELS_W do return
	cx := popup.x + PICKER_RAIL_W + PICKER_MODELS_W
	draw_rect(dl, Rect{cx, popup.y + 8, 1, popup.h - 16}, th.border)
	hdr := Rect{cx + PICKER_PAD + 10, popup.y + PICKER_PAD, PICKER_EFFORT_W - PICKER_PAD * 2 - 10, PICKER_HEADER_H}
	draw_text_ellipsized(dl, "Reasoning", hdr.x, hdr, hdr.w, pt - 2.0, th.text_muted, .Regular)
	if roving < 0 || roving >= len(cat) do return
	spec := cat[roving]
	opts: [16]Effort_Level
	n := effort_options(spec, &opts)
	if n == 0 {
		r := picker_effort_rect(popup, 0)
		draw_text_ellipsized(dl, "Not adjustable", r.x + 10, r, r.w - 12, pt - 1.0, th.text_muted, .Regular)
		return
	}
	cur := effort_clamp(spec, effort_selected(spec.provider))
	if cur == .Default do cur = spec.default_effort
	for k in 0 ..< n {
		ir := picker_effort_rect(popup, k)
		hov := rect_contains(ir, mx, my)
		if hov do draw_rect(dl, ir, th.hover_fill, 8.0)
		draw_text_ellipsized(dl, effort_label(opts[k]), ir.x + 10, ir, max(0, ir.w - 30), pt, (hov || opts[k] == cur) ? th.text : th.text_secondary, .Regular)
		if opts[k] == cur do draw_check_icon(dl, ir.x + ir.w - 13.0, ir.y + ir.h * 0.5, th.text_secondary)
	}
}
