package diri

import "core:fmt"
import "core:strings"

// ── Model picker layout ─────────────────────────────────────────────────────
// Three columns, as T3 Code's picker: a rail of provider logos, the models of the
// highlighted provider, and that model's reasoning levels. One provider's list at a time
// keeps the menu short. The roving index stays a catalog index, so keyboard navigation
// walks every model and the rail follows it.
//
// An agent that offers models of its own (OpenCode, Cursor; acp_models.odin) shows them in the
// third column instead of reasoning levels. That list can be long: it scrolls, and typing searches
// it. Clicking the agent itself leaves the choice to the agent.

PICKER_RAIL_W   :: 44.0
PICKER_MODELS_W :: 228.0
PICKER_EFFORT_W :: 132.0
PICKER_PAD      :: 6.0
PICKER_ROW      :: 28.0 // row pitch; rows are PICKER_ROW - 2 tall
PICKER_RAIL_ROW :: 34.0
PICKER_HEADER_H :: 24.0
PICKER_AGENTS_W :: 152.0 // agents' names are short; their models get the rest
PICKER_SUB_ROWS :: 10    // shown at once, at most
PICKER_TOGGLE_GAP :: 9.0 // hairline above Claude's Code Mode row, under its reasoning levels

// The models of the highlighted agent.
Picker_Sub :: struct {
	agent:  string, // its model ID; points into the catalog
	query:  [48]u8,
	qn:     int,
	at:     int,    // highlighted row among the matches, -1 = the keys are in the agents column
	scroll: f32,
}
g_picker_sub := Picker_Sub{at = -1}

// Provider shown when no model is highlighted (a rail pick of a provider with no models).
@(private = "file") g_picker_provider: Agent_Provider

model_picker_open_reset :: proc(app: ^App_State) {
	if models_reload_acp() do app.assistant_mode = model_index_by_id(model_selected_id()) // acp_catalog.odin
	g_picker_provider = model_current(app).provider
	g_picker_sub = {at = -1}
}

@(private = "file")
picker_has_efforts :: proc(cat: []Model_Spec) -> bool {
	for m in cat do if m.efforts != {} do return true
	return false
}

@(private = "file")
picker_sub_rows :: proc(cat: []Model_Spec) -> int {
	n := 0
	for m in cat do if m.provider == .Acp do n = max(n, len(acp_models_for(m.id)))
	return min(n, PICKER_SUB_ROWS)
}

// Width of the models column, and of the one beside it (0 = none).
@(private = "file")
picker_cols :: proc(popup: Rect, cat: []Model_Spec, prov: Agent_Provider, roving: int, efforts: bool) -> (models, side: f32) {
	all := popup.w - PICKER_RAIL_W
	if prov == .Acp {
		if len(picker_sub_models(cat, roving)) > 0 do return PICKER_AGENTS_W, all - PICKER_AGENTS_W
		return all, 0
	}
	if !efforts || all <= PICKER_MODELS_W do return all, 0
	return PICKER_MODELS_W, all - PICKER_MODELS_W
}

// efforts=false leaves the reasoning levels out (a schedule has none of its own).
model_picker_size :: proc(cat: []Model_Spec, efforts := true) -> (w, h: f32) {
	subs := picker_sub_rows(cat)
	w = PICKER_RAIL_W + PICKER_MODELS_W + (subs > 0 || (efforts && picker_has_efforts(cat)) ? PICKER_EFFORT_W : 0)
	most_rows := 1
	per: [Agent_Provider]int
	for m in cat do per[m.provider] += 1
	for p in Agent_Provider do most_rows = max(most_rows, per[p])
	most_eff := 0
	toggle := false // Claude's Code Mode row (code_mode.odin)
	if efforts do for m in cat {
		opts: [16]Effort_Level
		n := effort_options(m, &opts)
		if m.provider == .Claude {
			n = max(n, 1) + 1 // "Not adjustable" still takes a row
			toggle = true
		}
		most_eff = max(most_eff, n)
	}
	rails := 0
	for p in Agent_Provider do if picker_rail_shown(cat, p) do rails += 1
	body := max(f32(most_rows) * PICKER_ROW, most_eff > 0 ? PICKER_HEADER_H + f32(most_eff) * PICKER_ROW + (toggle ? PICKER_TOGGLE_GAP : 0) : 0, f32(rails) * PICKER_RAIL_ROW, subs > 0 ? PICKER_HEADER_H + f32(subs) * PICKER_ROW : 0)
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
picker_row_rect :: proc(popup: Rect, k: int, w: f32) -> Rect {
	return Rect{popup.x + PICKER_RAIL_W + PICKER_PAD, popup.y + PICKER_PAD + f32(k) * PICKER_ROW, w - PICKER_PAD * 2, PICKER_ROW - 2}
}

@(private = "file")
picker_effort_rect :: proc(popup: Rect, k: int) -> Rect {
	x := popup.x + PICKER_RAIL_W + PICKER_MODELS_W
	return Rect{x + PICKER_PAD, popup.y + PICKER_PAD + PICKER_HEADER_H + f32(k) * PICKER_ROW, popup.w - PICKER_RAIL_W - PICKER_MODELS_W - PICKER_PAD * 2, PICKER_ROW - 2}
}

// Catalog index of the model row under (x, y), or -1.
model_picker_model_hit :: proc(popup: Rect, cat: []Model_Spec, roving: int, x, y: f32, efforts := true) -> int {
	prov := model_picker_provider(cat, roving)
	cw, _ := picker_cols(popup, cat, prov, roving, efforts)
	for k in 0 ..< len(cat) {
		mi := picker_row_model(cat, prov, k)
		if mi < 0 do break
		if rect_contains(picker_row_rect(popup, k, cw), x, y) do return mi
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
	if roving < 0 || roving >= len(cat) || cat[roving].provider == .Acp || popup.w <= PICKER_RAIL_W + PICKER_MODELS_W do return -1, .Default, false
	opts: [16]Effort_Level
	n := effort_options(cat[roving], &opts)
	for k in 0 ..< n {
		if rect_contains(picker_effort_rect(popup, k), x, y) do return roving, opts[k], true
	}
	return -1, .Default, false
}

// Claude's Code Mode row, under its reasoning levels; zero when the highlighted model isn't Claude's.
model_picker_code_mode_rect :: proc(popup: Rect, cat: []Model_Spec, roving: int) -> Rect {
	if roving < 0 || roving >= len(cat) || cat[roving].provider != .Claude || popup.w <= PICKER_RAIL_W + PICKER_MODELS_W do return {}
	opts: [16]Effort_Level
	r := picker_effort_rect(popup, max(effort_options(cat[roving], &opts), 1))
	r.y += PICKER_TOGGLE_GAP
	return r
}

model_picker_code_mode_hit :: proc(popup: Rect, cat: []Model_Spec, roving: int, x, y: f32) -> bool {
	r := model_picker_code_mode_rect(popup, cat, roving)
	return r.w > 0 && rect_contains(r, x, y)
}

// ── An agent's own models ────────────────────────────────────────────────────

@(private = "file")
picker_sub_models :: proc(cat: []Model_Spec, roving: int) -> []Acp_Model {
	if roving < 0 || roving >= len(cat) || cat[roving].provider != .Acp do return nil
	return acp_models_for(cat[roving].id)
}

// Those that match what was typed, in the agent's order. Highlighting another agent starts over.
@(private = "file")
picker_sub_list :: proc(cat: []Model_Spec, roving: int) -> []Acp_Model {
	s := &g_picker_sub
	all := picker_sub_models(cat, roving)
	if len(all) == 0 do return nil
	if s.agent != cat[roving].id {
		s^ = {agent = cat[roving].id, at = -1}
		if base, cur := acp_model_split(model_selected_id()); base == s.agent { // start at the one in use
			for m, k in all do if m.id == cur do s.scroll = f32(max(0, k - 2)) * PICKER_ROW
		}
	}
	if s.qn == 0 do return all
	out := make([dynamic]Acp_Model, 0, len(all), context.temp_allocator)
	for m in all {
		words := string(s.query[:s.qn])
		ok := true
		for w in strings.split_iterator(&words, " ") do if !contains_ci(m.name, w) && !contains_ci(m.id, w) do ok = false
		if ok do append(&out, m)
	}
	return out[:]
}

@(private = "file")
picker_sub_vp :: proc(popup: Rect) -> Rect {
	x := popup.x + PICKER_RAIL_W + PICKER_AGENTS_W
	return Rect{x + 1, popup.y + PICKER_PAD + PICKER_HEADER_H, popup.x + popup.w - x - 1, popup.h - PICKER_PAD * 2 - PICKER_HEADER_H}
}

@(private = "file")
picker_sub_row :: proc(vp: Rect, k: int) -> Rect {
	return Rect{vp.x + PICKER_PAD, vp.y + f32(k) * PICKER_ROW - g_picker_sub.scroll, vp.w - PICKER_PAD * 2, PICKER_ROW - 2}
}

@(private = "file")
picker_sub_clamp :: proc(popup: Rect, n: int, reveal := false) {
	s := &g_picker_sub
	vp := picker_sub_vp(popup)
	if reveal && s.at >= 0 {
		y := f32(s.at) * PICKER_ROW
		s.scroll = clamp(s.scroll, y + PICKER_ROW - vp.h, y)
	}
	s.scroll = clamp(s.scroll, 0, max(0, f32(n) * PICKER_ROW - vp.h))
}

@(private = "file")
picker_sub_id :: proc(cat: []Model_Spec, roving: int, m: Acp_Model) -> string {
	return fmt.tprintf("%s/%s", cat[roving].id, m.id)
}

// The model under (x, y): the ID to run with, or "".
model_picker_sub_hit :: proc(popup: Rect, cat: []Model_Spec, roving: int, x, y: f32) -> string {
	list := picker_sub_list(cat, roving)
	vp := picker_sub_vp(popup)
	if !rect_contains(vp, x, y) do return ""
	for m, k in list do if rect_contains(picker_sub_row(vp, k), x, y) do return picker_sub_id(cat, roving, m)
	return ""
}

// The pointer is over the agent's models: they follow it.
model_picker_sub_hover :: proc(popup: Rect, cat: []Model_Spec, roving: int, x, y: f32) -> bool {
	list := picker_sub_list(cat, roving)
	vp := picker_sub_vp(popup)
	if len(picker_sub_models(cat, roving)) == 0 || !rect_contains(vp, x, y) do return false
	for _, k in list do if rect_contains(picker_sub_row(vp, k), x, y) do g_picker_sub.at = k
	return true
}

model_picker_wheel :: proc(popup: Rect, cat: []Model_Spec, roving: int, dy: f32) {
	g_picker_sub.scroll -= dy
	picker_sub_clamp(popup, len(picker_sub_list(cat, roving)))
}

// Keys and text while the picker is open. used=false: not for the models column. `pick` is a model
// to run with.
model_picker_event :: proc(popup: Rect, cat: []Model_Spec, roving: int, ev_in: Event) -> (pick: string, used: bool) {
	ev := ev_in
	s := &g_picker_sub
	list := picker_sub_list(cat, roving)
	if len(picker_sub_models(cat, roving)) == 0 do return "", false
	if ev.kind == .Text {
		text := string(ev.text[:ev.text_len])
		if s.qn == 0 && text == " " do return "", false
		if s.qn + len(text) > len(s.query) do return "", true
		s.qn += copy(s.query[s.qn:], text)
		s.at = len(picker_sub_list(cat, roving)) > 0 ? 0 : -1
		s.scroll = 0
		return "", true
	}
	if ev.kind != .Key_Down || ev.mods & (MOD_CMD | MOD_ALT | MOD_CTRL) != 0 do return "", false
	#partial switch ev.key {
	case .Right:
		if s.at < 0 && len(list) > 0 {
			s.at = 0
			_, cur := acp_model_split(model_selected_id())
			for m, k in list do if m.id == cur do s.at = k
		}
	case .Left:
		if s.at < 0 do return "", false
		s.at = -1
	case .Down, .Up:
		if s.at < 0 do return "", false
		s.at = clamp(s.at + (ev.key == .Down ? 1 : -1), 0, max(0, len(list) - 1))
	case .Backspace:
		if s.qn == 0 do return "", false
		s.qn -= 1
		for s.qn > 0 && s.query[s.qn] & 0xC0 == 0x80 do s.qn -= 1
		s.at = s.qn > 0 && len(picker_sub_list(cat, roving)) > 0 ? 0 : -1
		s.scroll = 0
	case .Escape:
		if s.qn == 0 do return "", false
		s.qn, s.at, s.scroll = 0, -1, 0
	case .Space:
		return "", s.qn > 0 // arrives as text
	case .Enter:
		if s.at < 0 do return "", s.qn > 0
		if s.at < len(list) do return picker_sub_id(cat, roving, list[s.at]), true
	case:
		return "", false
	}
	picker_sub_clamp(popup, len(picker_sub_list(cat, roving)), true)
	return "", true
}

@(private = "file")
draw_picker_sub :: proc(dl: ^Draw_List, popup: Rect, cat: []Model_Spec, roving: int, sel_id: string, th: ^Theme, pt: f32) {
	s := &g_picker_sub
	list := picker_sub_list(cat, roving)
	vp := picker_sub_vp(popup)
	draw_rect(dl, Rect{vp.x - 1, popup.y + 8, 1, popup.h - 16}, th.border)
	hdr := Rect{vp.x + PICKER_PAD + 10, popup.y + PICKER_PAD, vp.w - PICKER_PAD * 2 - 20, PICKER_HEADER_H}
	if s.qn > 0 {
		draw_text_ellipsized(dl, string(s.query[:s.qn]), hdr.x, hdr, hdr.w, pt, th.text, .Regular)
	} else {
		draw_text_ellipsized(dl, f32(len(list)) * PICKER_ROW > vp.h ? tr(g_app.locale, .Search_Models) : tr(g_app.locale, .Us_Models), hdr.x, hdr, hdr.w, pt - 1.0, th.text_muted, .Regular)
	}
	if len(list) == 0 {
		r := picker_sub_row(vp, 0)
		draw_text_ellipsized(dl, tr(g_app.locale, .No_Matches), r.x + 10, r, r.w - 20, pt, th.text_muted, .Regular)
		return
	}
	picker_sub_clamp(popup, len(list))
	old := clip_push(dl, vp)
	defer dl.clip = old
	fade := scroll_fade_push(dl, vp, s.scroll, f32(len(list)) * PICKER_ROW)
	defer dl.fade = fade
	base, cur := acp_model_split(sel_id)
	if base != cat[roving].id do cur = ""
	for m, k in list {
		r := picker_sub_row(vp, k)
		if r.y + r.h < vp.y || r.y > vp.y + vp.h do continue
		if k == s.at do draw_rect(dl, r, th.hover_fill, 8.0)
		name, from := acp_model_name(m)
		right := r.x + r.w - 10
		if m.id == cur {
			draw_check_icon(dl, r.x + r.w - 13.0, r.y + r.h * 0.5, th.text_secondary)
			right -= 16
		}
		// Who serves it, when that isn't the agent itself.
		if len(from) > 0 && !strings.equal_fold(from, cat[roving].label) {
			fw := min(measure_text(from, pt - 2.0, .Regular), r.w * 0.4)
			draw_text_ellipsized(dl, from, right - fw, r, fw, pt - 2.0, th.text_muted, .Regular)
			right -= fw + 8
		}
		draw_text_ellipsized(dl, name, r.x + 10, r, max(0, right - r.x - 10), pt, k == s.at || m.id == cur ? th.text : th.text_secondary, .Regular)
	}
}

draw_model_picker :: proc(dl: ^Draw_List, popup: Rect, cat: []Model_Spec, roving: int, sel_id: string, mx, my: f32, th: ^Theme, pt: f32, efforts := true) {
	prov := model_picker_provider(cat, roving)
	selected := model_row_by_id(sel_id)
	cw, side := picker_cols(popup, cat, prov, roving, efforts)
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
		r := picker_row_rect(popup, 0, cw)
		note := model_provider_note(prov, model_provider_status(prov))
		draw_text_ellipsized(dl, len(note) > 0 ? note : "No models", r.x + 10, r, r.w - 20, pt - 0.5, th.text_muted, .Regular)
	}
	logos := false // a list where no agent has one isn't indented for them
	for m in cat do if m.provider == .Acp && m.logo_id >= 0 do logos = true
	for k in 0 ..< len(cat) {
		mi := picker_row_model(cat, prov, k)
		if mi < 0 do break
		ir := picker_row_rect(popup, k, cw)
		if mi == roving do draw_rect(dl, ir, th.hover_fill, 8.0)
		active := mi == selected || mi == roving
		lx := ir.x + 10
		if prov == .Acp && logos {
			// Each agent is its own product: its logo when Diri has one, else the name alone.
			if cat[mi].logo_id >= 0 do draw_agent_logo(dl, cat[mi].logo_id, lx + 7.0, ir.y + ir.h * 0.5, 13.0, active ? agent_logo_tint(cat[mi].logo_id, th) : th.text_secondary)
			lx += 22
		}
		draw_text_ellipsized(dl, cat[mi].label, lx, ir, max(0, ir.w - (mi == selected ? 34 : 16) - (lx - ir.x - 10)), pt, active ? th.text : th.text_secondary, .Regular)
		if mi == selected do draw_check_icon(dl, ir.x + ir.w - 13.0, ir.y + ir.h * 0.5, th.text_secondary)
	}

	// Reasoning levels of the highlighted model
	if side <= 0 do return
	if prov == .Acp {
		draw_picker_sub(dl, popup, cat, roving, sel_id, th, pt)
		return
	}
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
	} else {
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
	draw_picker_code_mode(dl, popup, cat, roving, mx, my, th, pt)
}

// A setting of the chat, not of the model: it stays with the chat whichever Claude model runs it.
@(private = "file")
draw_picker_code_mode :: proc(dl: ^Draw_List, popup: Rect, cat: []Model_Spec, roving: int, mx, my: f32, th: ^Theme, pt: f32) {
	r := model_picker_code_mode_rect(popup, cat, roving)
	if r.w <= 0 do return
	draw_rect(dl, Rect{r.x + 10, r.y - PICKER_TOGGLE_GAP * 0.5 - 0.5, r.w - 20, 1}, th.border)
	on, locked := code_mode_current(&g_app)
	hov := rect_contains(r, mx, my)
	if hov && !locked do draw_rect(dl, r, th.hover_fill, 8.0)
	col := locked ? th.text_muted : (hov || on) ? th.text : th.text_secondary
	draw_text_ellipsized(dl, "Code Mode", r.x + 10, r, max(0, r.w - 30), pt, col, .Regular)
	if on do draw_check_icon(dl, r.x + r.w - 13.0, r.y + r.h * 0.5, locked ? th.text_muted : th.text_secondary)
	tip(r, locked ? "Set when the chat starts" : "Claude runs its tools from code, several at a time")
}
