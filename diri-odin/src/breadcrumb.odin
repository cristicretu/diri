package diri

import "core:fmt"
import "core:testing"
import "core:time"

// Pane titlebar breadcrumb, after Fluid Functionalism's Breadcrumb
// (fluidfunctionalism.com/docs/breadcrumb, registry breadcrumb.tsx + craft.md):
//
// - Trail: [project /] ancestor sessions / current. Ancestors come from the session's parent link,
//   walked up to BC_MAX_DEPTH (cycle-safe). The project leads the trail only where nothing else on
//   screen names it: the single-pane header with the sidebar hidden (toolbar.odin).
// - One fluid hover scope per trail: a single highlight springs between crumbs (spring.fast:
//   0.08 s position, 0.08 s fade in, 0.06 s out). Crumbs sit flush, the separator is each crumb's
//   trailing slash (muted, half strength), so the highlight never goes dark between crumbs. The
//   current crumb joins the hover too but is not clickable.
// - Links are muted at rest and turn foreground while the highlight sits on them (80 ms colour).
//   The current crumb is foreground and medium weight: it is the pane's title.
// - One row. Links stop at 12rem (10rem compact) and truncate; only the current crumb shrinks into
//   whatever room is left. A cut crumb shows its full name in a tooltip.
// - Collapse (useBreadcrumbCollapse): while the trail is wider than its box, steps hide from the
//   second on; the first step, the last link and the current crumb always stay. The hidden steps
//   sit behind an ellipsis crumb that opens a menu of them. With click-only menus a tooltip counts
//   the hidden steps, closed while the menu is open.
//
// Nothing here allocates: crumbs, chain and hit rects live in fixed arrays on g_bc.

BC_MAX_DEPTH :: 8                    // ancestors walked (matches the sidebar's cycle guard)
BC_MAX_STEPS :: BC_MAX_DEPTH + 2     // project + ancestors + current
BC_MAX_VIS   :: BC_MAX_STEPS + 1     // + ellipsis
BC_MAIN_SLOT :: MAX_SPLIT_PANES      // the single-pane header; split panes use slot = pane index
ID_BC_MENU   :: Widget_Id(171)

Bc_Kind :: enum u8 {
	Project,
	Ancestor,
	Ellipsis,
	Current,
}

Bc_Metrics :: struct {
	h, pad, gap, sep, pad_sep, link_max, more_sz, text_pt: f32,
}

// Fluid size ladder: default 28px crumbs / 8px row padding / 6px gap / 8px slash, compact
// 24 / 6 / 5 / 8. Text is titlebar size (13 pt, 12 compact), a step under the conversation's body,
// so the toolbar sits behind the content instead of competing with it.
bc_metrics :: proc(tier: Size_Tier) -> Bc_Metrics {
	if tier == .Compact {
		return Bc_Metrics{h = 24, pad = 6, gap = 5, sep = 8, pad_sep = 0, link_max = 160, more_sz = 14, text_pt = active_skin_spec().centered_titles ? 14 : 12}
	}
	return Bc_Metrics{h = 28, pad = 8, gap = 6, sep = 8, pad_sep = 0, link_max = 192, more_sz = 16, text_pt = active_skin_spec().centered_titles ? 15.5 : 13}
}

// The weight each crumb's label is measured and drawn in.
bc_style :: #force_inline proc(kind: Bc_Kind) -> Font_Style {
	if kind != .Current do return .Regular
	sp := active_skin_spec()
	if sp.centered_titles do return .Bold
	return (sp.chrome_material == .Classic_Bevel && sp.caption_bar_h <= 0.5) ? .Bold : .Medium
}

// Width of a crumb with nothing cut. Links carry the trailing slash; the current crumb keeps full
// padding.
bc_natural_w :: proc(kind: Bc_Kind, text_w: f32, m: Bc_Metrics) -> f32 {
	switch kind {
	case .Current:
		return m.pad + text_w + m.pad
	case .Ellipsis:
		return m.pad + m.more_sz + m.gap + m.sep + m.pad_sep
	case .Project, .Ancestor:
		return min(m.link_max, m.pad + text_w + m.gap + m.sep + m.pad_sep)
	}
	return 0
}

// useBreadcrumbCollapse's pass: how many steps to hide, from the second on. `widths` are the
// steps' natural widths (current included). The first step, the last link and the current step
// always stay; past that the current crumb truncates.
bc_collapse :: proc(widths: []f32, ellipsis_w, avail: f32) -> int {
	count := len(widths)
	total: f32 = 0
	for w in widths do total += w
	if total <= avail + 0.5 do return 0
	max_hidden := max(0, count - 3)
	next := 0
	shown := total + ellipsis_w
	for next < max_hidden && shown > avail + 0.5 {
		shown -= widths[1 + next]
		next += 1
	}
	return next
}

// Ancestors of `idx`, root first, written to `out`. Stops at a missing parent, at BC_MAX_DEPTH,
// and at a cycle (corrupt data), so it always terminates.
bc_chain :: proc(agents: []Agent_Thread, idx: int, out: ^[BC_MAX_DEPTH]i16) -> int {
	if idx < 0 || idx >= len(agents) do return 0
	rev: [BC_MAX_DEPTH]i16
	n := 0
	cur := idx
	walk: for n < BC_MAX_DEPTH {
		a := &agents[cur]
		if a.parent_id_len == 0 do break
		pid := string(a.parent_id_buf[:a.parent_id_len])
		found := -1
		for j in 0 ..< len(agents) {
			if j != cur && agents[j].id_len == a.parent_id_len && agent_id(&agents[j]) == pid {
				found = j
				break
			}
		}
		if found < 0 || found == idx do break
		for k in 0 ..< n do if int(rev[k]) == found do break walk
		rev[n] = i16(found)
		n += 1
		cur = found
	}
	for k in 0 ..< n do out[k] = rev[n - 1 - k]
	return n
}

Bc_Crumb :: struct {
	kind:  Bc_Kind,
	agent: i16,     // Ancestor / Current: agent index
	label: string,  // frame-lifetime view into agent/group storage
	r:     Rect,    // laid-out box
	text_w: f32,    // room for the label inside the box
	cut:   bool,
}

Bc_Layout :: struct {
	crumbs: [BC_MAX_VIS]Bc_Crumb,
	n:      int,
	hidden_from, hidden_n: int, // steps [hidden_from, hidden_from + hidden_n) sit behind the ellipsis
}

// Lays out `steps` (labels + kinds already set) from x within max_w. Pure; tests drive it.
bc_layout :: proc(steps: []Bc_Crumb, text_ws: []f32, x, y, h, max_w: f32, m: Bc_Metrics, out: ^Bc_Layout) {
	out.n = 0
	out.hidden_from, out.hidden_n = 0, 0
	count := len(steps)
	if count == 0 do return
	widths: [BC_MAX_STEPS]f32
	for i in 0 ..< count do widths[i] = bc_natural_w(steps[i].kind, text_ws[i], m)
	ell_w := bc_natural_w(.Ellipsis, 0, m)
	hidden := bc_collapse(widths[:count], ell_w, max_w)
	cy := y + (h - m.h) * 0.5
	cx := x
	right := x + max_w
	emit :: proc(out: ^Bc_Layout, c: Bc_Crumb) {
		out.crumbs[out.n] = c
		out.n += 1
	}
	for i in 0 ..< count {
		if hidden > 0 && i >= 1 && i < 1 + hidden {
			if i == 1 {
				out.hidden_from, out.hidden_n = 1, hidden
				emit(out, Bc_Crumb{kind = .Ellipsis, agent = -1, r = Rect{cx, cy, ell_w, m.h}})
				cx += ell_w
			}
			continue
		}
		c := steps[i]
		w := widths[i]
		if c.kind == .Current do w = max(0, min(w, right - cx))
		c.r = Rect{cx, cy, w, m.h}
		if c.kind == .Current {
			c.text_w = max(0, w - 2 * m.pad)
		} else {
			c.text_w = max(0, w - m.pad - m.gap - m.sep - m.pad_sep)
		}
		c.cut = text_ws[i] > c.text_w + 0.5
		if !c.cut do c.text_w = max(c.text_w, text_ws[i]) + 0.5 // it fits: rounding must not cost it its last letters
		emit(out, c)
		cx += w
	}
}

Bc_Slot :: struct {
	agent:     int, // the session this trail was drawn for (hit tests verify it)
	lay:       Bc_Layout,
	ids:       [BC_MAX_VIS]u64, // id hash per crumb, so a click never lands on a re-indexed session
	group:     int,
	hidden:    [BC_MAX_DEPTH]i16,
	hover:     Fluid_Hover,
	lit:       [BC_MAX_VIS]Spring, // link colour: muted -> foreground (80 ms)
	tip_buf:   [64]u8,
	draw_ns:   i64,                // last draw cost (perf probe)
}

Bc_Menu :: struct {
	slot:   int,
	anchor: Rect,
	rect:   Rect,
	count:  int,
	agents: [BC_MAX_DEPTH]i16,
	ids:    [BC_MAX_DEPTH]u64,
}

Bc_State :: struct {
	slots: [MAX_SPLIT_PANES + 1]Bc_Slot,
	menu:  Bc_Menu,
}

g_bc: Bc_State

@(private = "file")
bc_hash :: proc(s: string) -> u64 {
	h: u64 = 0xcbf29ce484222325
	for i in 0 ..< len(s) do h = (h ~ u64(s[i])) * 0x100000001b3
	return h | 1
}

@(private = "file")
bc_agent_ok :: proc(app: ^App_State, idx: int, h: u64) -> bool {
	return idx >= 0 && idx < app.agent_count && bc_hash(agent_id(&app.agents[idx])) == h
}

@(private = "file")
bc_mix :: proc(a, b: Color, t: f32) -> Color {
	return Color{a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t, a[3] + (b[3] - a[3]) * t}
}

@(private = "file")
bc_alpha :: proc(c: Color, k: f32) -> Color {
	return Color{c[0], c[1], c[2], c[3] * k}
}

bc_menu_open_for :: proc(app: ^App_State, slot: int) -> bool {
	return g_bc.menu.slot == slot && behavior_is_open(&app.beh, ID_BC_MENU)
}

// The name a pane's header ends on, in the skin's ink for it. Also a subagent's (family_zoom.odin).
bc_draw_title :: proc(dl: ^Draw_List, label: string, x: f32, r: Rect, w, pt: f32, style: Font_Style, th: ^Theme) {
	sp := theme_skin(th)
	col := skin_title_fg(th, skin_titlebar_fg(th, th.text))
	if sp.titlebar_halo || sp.centered_titles || sp.chrome_material == .Blades do skin_draw_etched_text(dl, label, x, r, w, pt, col, style, th)
	else do draw_text_ellipsized(dl, label, x, r, w, pt, col, style)
}

// Draws one crumb's content (label + trailing slash). `link_t` is the hover colour progress.
// Also canvas.odin's miniatures, so a tile's header is the session's.
bc_draw_crumb :: proc(dl: ^Draw_List, c: ^Bc_Crumb, m: Bc_Metrics, th: ^Theme, link_t: f32, dimmed: bool) {
	if c.r.w <= 0.5 do return
	cy := c.r.y + c.r.h * 0.5
	tb_text := skin_titlebar_fg(th, th.text)
	tb_muted := skin_toolbar_has_dark_bg(th) ? Color{tb_text[0], tb_text[1], tb_text[2], 0.78} : th.text_muted
	switch c.kind {
	case .Current:
		style := bc_style(.Current)
		label := c.label
		if c.cut && c.agent >= 0 && int(c.agent) < g_app.agent_count do label = split_short_name(&g_app, int(c.agent), label, c.text_w, m.text_pt, style) // split_motion.odin
		if dimmed do draw_text_ellipsized(dl, label, c.r.x + m.pad, c.r, c.text_w, m.text_pt, tb_muted, style)
		else do bc_draw_title(dl, label, c.r.x + m.pad, c.r, c.text_w, m.text_pt, style, th)
		return
	case .Project, .Ancestor:
		col := bc_mix(tb_muted, tb_text, link_t)
		draw_text_ellipsized(dl, c.label, c.r.x + m.pad, c.r, c.text_w, m.text_pt, col, .Regular)
	case .Ellipsis:
		col := bc_mix(tb_muted, tb_text, link_t)
		draw_ui_icon(dl, .Dots_Horizontal, c.r.x + m.pad + m.more_sz * 0.5, cy, m.more_sz, col)
	}
	sw := measure_text("/", m.text_pt, .Regular)
	sx := c.r.x + c.r.w - m.pad_sep - m.sep * 0.5 - sw * 0.5
	draw_text_ellipsized(dl, "/", sx, c.r, sw + 2, m.text_pt, bc_alpha(tb_muted, 0.65), .Regular)
}

// Builds the trail for session `agent_idx`. Shared by the live header and the tests/probe.
bc_build_steps :: proc(app: ^App_State, agent_idx: int, steps: ^[BC_MAX_STEPS]Bc_Crumb, text_ws: ^[BC_MAX_STEPS]f32, m: Bc_Metrics, with_project := true) -> int {
	if privacy_mode_active() {
		steps[0] = Bc_Crumb{kind = .Current, agent = i16(agent_idx), label = "Diri"}
		text_ws[0] = measure_text("Diri", m.text_pt, bc_style(.Current)) + 4.0
		return 1
	}
	a := &app.agents[agent_idx]
	n := 0
	plbl := (a.group >= 0 && a.group < app.group_count) ? group_label(&app.groups[a.group], app.locale) : tr(app.locale, .No_Project)
	space := space_chat_index(space_row_id(a))
	if with_project && space < 0 {
		steps[n] = Bc_Crumb{kind = .Project, agent = -1, label = plbl}
		n += 1
	}
	chain: [BC_MAX_DEPTH]i16
	cn := bc_chain(app.agents[:app.agent_count], agent_idx, &chain)
	for k in 0 ..< cn {
		steps[n] = Bc_Crumb{kind = .Ancestor, agent = chain[k], label = agent_title(&app.agents[chain[k]], app.locale)}
		n += 1
	}
	steps[n] = Bc_Crumb{kind = .Current, agent = i16(agent_idx), label = space >= 0 ? space_chat_label(app.locale, space) : agent_title(a, app.locale)}
	n += 1
	for i in 0 ..< n do text_ws[i] = measure_text(steps[i].label, m.text_pt, bc_style(steps[i].kind))
	return n
}

// How wide the trail is with nothing cut.
bc_trail_natural_w :: proc(app: ^App_State, agent_idx: int, with_project: bool) -> (w: f32) {
	if agent_idx < 0 || agent_idx >= app.agent_count do return 0
	m := bc_metrics(app.size_tier)
	steps: [BC_MAX_STEPS]Bc_Crumb
	text_ws: [BC_MAX_STEPS]f32
	n := bc_build_steps(app, agent_idx, &steps, &text_ws, m, with_project)
	for i in 0 ..< n do w += bc_natural_w(steps[i].kind, text_ws[i], m)
	return
}

// The live pane titlebar trail. Returns true while anything is still animating.
bc_draw :: proc(
	dl: ^Draw_List,
	app: ^App_State,
	slot: int,
	agent_idx: int,
	x, y, h, max_w: f32,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
	dimmed: bool,
	dt: f32,
	with_project := true,
) -> (anim: bool) {
	t0 := time.tick_now()
	s := &g_bc.slots[slot]
	if agent_idx < 0 || agent_idx >= app.agent_count {
		s.agent = -1
		s.lay.n = 0
		return false
	}
	m := bc_metrics(app.size_tier)
	steps: [BC_MAX_STEPS]Bc_Crumb
	text_ws: [BC_MAX_STEPS]f32
	n := bc_build_steps(app, agent_idx, &steps, &text_ws, m, with_project)
	if s.agent != agent_idx {
		s.hover = {}
		s.lit = {}
	}
	s.agent = agent_idx
	s.group = app.agents[agent_idx].group
	bc_layout(steps[:n], text_ws[:n], x, y, h, max_w, m, &s.lay)
	for k in 0 ..< s.lay.hidden_n do s.hidden[k] = steps[s.lay.hidden_from + k].agent
	lay := &s.lay
	for i in 0 ..< lay.n {
		c := &lay.crumbs[i]
		s.ids[i] = c.agent >= 0 ? bc_hash(agent_id(&app.agents[c.agent])) : 0
	}

	box := Rect{x, y, max_w, h}
	old := clip_push(dl, box)
	defer dl.clip = old

	menu_open := bc_menu_open_for(app, slot)
	hov_i := -1
	if !blocked && rect_contains(box, mx, my) {
		for i in 0 ..< lay.n {
			if lay.crumbs[i].r.w > 0.5 && rect_contains(lay.crumbs[i].r, mx, my) {
				hov_i = i
				break
			}
		}
	}
	if hov_i >= 0 {
		fluid_hover_target(&s.hover, lay.crumbs[hov_i].r, true)
	} else {
		fluid_hover_target(&s.hover, {}, false)
	}
	// spring.fast: 0.08 s position, 0.08 s fade in / 0.06 s fade out.
	anim |= spring_step(&s.hover.x, dt, 0.08, eps = SPRING_EPS_PX)
	anim |= spring_step(&s.hover.y, dt, 0.08, eps = SPRING_EPS_PX)
	anim |= spring_step(&s.hover.w, dt, 0.08, eps = SPRING_EPS_PX)
	anim |= spring_step(&s.hover.h, dt, 0.08, eps = SPRING_EPS_PX)
	anim |= spring_step(&s.hover.opacity, dt, s.hover.active ? 0.08 : 0.06)
	draw_fluid_hover(dl, &s.hover, th.hover_fill)

	for i in 0 ..< lay.n {
		c := &lay.crumbs[i]
		on := hov_i == i || (c.kind == .Ellipsis && menu_open)
		s.lit[i].target = on ? 1 : 0
		anim |= spring_step(&s.lit[i], dt, 0.08)
		bc_draw_crumb(dl, c, m, th, s.lit[i].value, dimmed)
		if blocked do continue
		if c.kind == .Ellipsis {
			if !menu_open {
				lbl := s.lay.hidden_n == 1 ? tr(app.locale, .Bc_Hidden_One) : fmt.bprintf(s.tip_buf[:], tr(app.locale, .Bc_Hidden_Many), s.lay.hidden_n)
				tip(c.r, lbl, "", slot * 16 + i)
			}
		} else if c.cut {
			tip(c.r, c.label, "", slot * 16 + i)
		}
	}
	s.draw_ns = i64(time.duration_nanoseconds(time.tick_since(t0)))
	return anim
}

// Right edge of the trail drawn in `slot` this frame (its last crumb), or `fallback` when empty.
bc_trail_right :: proc(slot: int, fallback: f32) -> f32 {
	s := &g_bc.slots[slot]
	if s.lay.n == 0 do return fallback
	c := s.lay.crumbs[s.lay.n - 1]
	return c.r.x + c.r.w
}

// Header slot a click or hover at (x, y) refers to, given the current pane layout.
@(private = "file")
bc_slot_at :: proc(app: ^App_State, active_si: int, is_home: bool, x, y: f32) -> (slot: int, crumb: int) {
	try_slot :: proc(app: ^App_State, slot, want_agent: int, x, y: f32) -> int {
		s := &g_bc.slots[slot]
		if want_agent < 0 || s.agent != want_agent do return -1
		for i in 0 ..< s.lay.n {
			c := &s.lay.crumbs[i]
			if c.r.w > 0.5 && rect_contains(c.r, x, y) do return i
		}
		return -1
	}
	if active_si >= 0 {
		sp := &app.splits[active_si]
		for pi in 0 ..< min(sp.pane_count, MAX_SPLIT_PANES) {
			if ci := try_slot(app, pi, sp.panes[pi], x, y); ci >= 0 do return pi, ci
		}
		return -1, -1
	}
	if is_home do return -1, -1
	if ci := try_slot(app, BC_MAIN_SLOT, app.active_agent, x, y); ci >= 0 do return BC_MAIN_SLOT, ci
	return -1, -1
}

// True over a crumb that acts on click (pointer cursor).
bc_pointer_at :: proc(app: ^App_State, active_si: int, is_home: bool, x, y: f32) -> bool {
	slot, ci := bc_slot_at(app, active_si, is_home, x, y)
	return slot >= 0 && g_bc.slots[slot].lay.crumbs[ci].kind != .Current
}

// Project crumb: a new session in that project (what the project crumb always did). Ancestor:
// open that session. Ellipsis: toggle the hidden-steps menu. Current: falls through (window drag).
bc_handle_click :: proc(app: ^App_State, active_si: int, is_home: bool, x, y: f32) -> bool {
	slot, ci := bc_slot_at(app, active_si, is_home, x, y)
	if slot < 0 do return false
	s := &g_bc.slots[slot]
	c := &s.lay.crumbs[ci]
	switch c.kind {
	case .Current:
		return false
	case .Project:
		start_new_chat_home(app, s.group)
	case .Ancestor:
		idx := int(c.agent)
		if !bc_agent_ok(app, idx, s.ids[ci]) do return true
		if active_si < 0 do fam_zoom_to(app, idx, -1) // family_zoom.odin
		else do select_agent(app, idx)
	case .Ellipsis:
		bc_open_menu(app, slot, c.r)
	}
	return true
}

BC_MENU_ROW :: f32(30)

bc_menu_item_rect :: proc(i: int) -> Rect {
	r := g_bc.menu.rect
	return Rect{r.x + 5, r.y + 5 + f32(i) * BC_MENU_ROW, r.w - 10, BC_MENU_ROW - 2}
}

bc_open_menu :: proc(app: ^App_State, slot: int, anchor: Rect) {
	s := &g_bc.slots[slot]
	mn := &g_bc.menu
	mn^ = Bc_Menu{slot = slot, anchor = anchor}
	m := bc_metrics(app.size_tier)
	w := max(128.0, anchor.w)
	for k in 0 ..< s.lay.hidden_n {
		ai := int(s.hidden[k])
		if ai < 0 || ai >= app.agent_count do continue
		mn.agents[mn.count] = i16(ai)
		mn.ids[mn.count] = bc_hash(agent_id(&app.agents[ai]))
		w = max(w, min(320.0, measure_text(agent_title(&app.agents[ai], app.locale), m.text_pt - 1, .Regular) + 32))
		mn.count += 1
	}
	if mn.count == 0 do return
	h := f32(mn.count) * BC_MENU_ROW + 10
	mn.rect = Rect{max(8, anchor.x), anchor.y + anchor.h + 4, w, h}
	if behavior_open_overlay(&app.beh, Overlay_Layer{
		id = ID_BC_MENU, kind = .Dropdown,
		bounds = mn.rect, trigger_bounds = anchor,
		roving_count = i32(mn.count), roving_index = 0,
	}) {
		trigger_overlay_entrance(app)
	}
}

bc_menu_confirm :: proc(app: ^App_State, i: int) {
	mn := &g_bc.menu
	if i < 0 || i >= mn.count do return
	idx := int(mn.agents[i])
	if bc_agent_ok(app, idx, mn.ids[i]) do select_agent(app, idx)
}

bc_menu_hover :: proc(app: ^App_State, x, y: f32) {
	for i in 0 ..< g_bc.menu.count {
		if rect_contains(bc_menu_item_rect(i), x, y) {
			behavior_set_roving_index(&app.beh, ID_BC_MENU, i32(i))
			return
		}
	}
}

bc_menu_click :: proc(app: ^App_State, x, y: f32) {
	if rect_contains(g_bc.menu.anchor, x, y) {
		behavior_dismiss_top(&app.beh)
		return
	}
	for i in 0 ..< g_bc.menu.count {
		if rect_contains(bc_menu_item_rect(i), x, y) {
			behavior_dismiss_top(&app.beh)
			bc_menu_confirm(app, i)
			return
		}
	}
}

bc_menu_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, roving: i32, sc: f32) {
	mn := &g_bc.menu
	if mn.count == 0 do return
	m := bc_metrics(app.size_tier)
	pr := rect_scale_center(mn.rect, sc)
	bc_glass := glass_enabled()
	bc_tok: Glass_Token
	if bc_glass {
		bc_tok = glass_surface_begin(dl, GLASS_ID_CONTEXT_MENU, pr, 12.0)
	} else {
		draw_surface(dl, pr, 4, 12.0, th, 2)
	}
	defer if bc_glass do glass_surface_end(dl, bc_tok)
	old := clip_push(dl, pr)
	defer dl.clip = old
	for i in 0 ..< mn.count {
		ir := bc_menu_item_rect(i)
		rov := roving == i32(i)
		if rov {
			if !skin_draw_menu_row(dl, ir, th, true, 8.0) do draw_rect(dl, ir, th.hover_fill, 8.0)
		}
		ai := int(mn.agents[i])
		if ai < 0 || ai >= app.agent_count do continue
		draw_text_ellipsized(dl, agent_title(&app.agents[ai], app.locale), ir.x + 10, ir, max(0, ir.w - 20), m.text_pt - 1, skin_selection_fg(th, rov, rov ? th.text : th.text_secondary), .Regular)
	}
}

// Static trail for panes without a session yet (split draft: project › New session).
bc_static_natural_w :: proc(project_lbl, current_lbl: string, tier: Size_Tier) -> f32 {
	m := bc_metrics(tier)
	project_w := len(project_lbl) > 0 ? bc_natural_w(.Project, measure_text(project_lbl, m.text_pt, .Regular), m) : 0
	return project_w + bc_natural_w(.Current, measure_text(current_lbl, m.text_pt, bc_style(.Current)), m)
}

bc_draw_static :: proc(dl: ^Draw_List, x, y, h, max_w: f32, project_lbl, current_lbl: string, th: ^Theme, tier: Size_Tier, dimmed: bool, name: ^Rect = nil, mx: f32 = -1e6, my: f32 = -1e6) -> Rect {
	m := bc_metrics(tier)
	steps := [2]Bc_Crumb{{kind = .Project, agent = -1, label = project_lbl}, {kind = .Current, agent = -1, label = current_lbl}}
	tws := [2]f32{measure_text(project_lbl, m.text_pt, .Regular), measure_text(current_lbl, m.text_pt, bc_style(.Current))}
	lay: Bc_Layout
	from := len(project_lbl) > 0 ? 0 : 1
	bc_layout(steps[from:], tws[from:], x, y, h, max_w, m, &lay)
	old := clip_push(dl, Rect{x, y, max_w, h})
	defer dl.clip = old
	if name != nil && lay.n > 0 { // it can be taken hold of: it lights as the other names do
		last := lay.crumbs[lay.n - 1].r
		name^ = {x - TOOLBAR_MARK_W - 4, last.y, last.x + last.w - x + TOOLBAR_MARK_W + 4, last.h} // with its icon and project
		if rect_contains(name^, mx, my) {
			if !skin_draw_hover_row(dl, last, 7, th) do draw_rect(dl, last, th.hover_fill, 7)
		}
	}
	for i in 0 ..< lay.n do bc_draw_crumb(dl, &lay.crumbs[i], m, th, 0, dimmed)
	return lay.n > 0 ? lay.crumbs[0].r : {}
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(private = "file")
bc_test_agent :: proc(a: ^Agent_Thread, id, parent: string) {
	copy(a.id_buf[:], id)
	a.id_len = len(id)
	copy(a.parent_id_buf[:], parent)
	a.parent_id_len = len(parent)
}

@(test)
test_bc_chain :: proc(t: ^testing.T) {
	agents := make([]Agent_Thread, 6)
	defer delete(agents)
	bc_test_agent(&agents[0], "root", "")
	bc_test_agent(&agents[1], "child", "root")
	bc_test_agent(&agents[2], "grand", "child")
	bc_test_agent(&agents[3], "orphan", "gone")
	bc_test_agent(&agents[4], "cyc-a", "cyc-b")
	bc_test_agent(&agents[5], "cyc-b", "cyc-a")
	out: [BC_MAX_DEPTH]i16
	testing.expect_value(t, bc_chain(agents, 0, &out), 0)
	testing.expect_value(t, bc_chain(agents, 1, &out), 1)
	testing.expect_value(t, out[0], i16(0))
	n := bc_chain(agents, 2, &out)
	testing.expect_value(t, n, 2)
	testing.expect_value(t, out[0], i16(0)) // root first
	testing.expect_value(t, out[1], i16(1))
	testing.expect_value(t, bc_chain(agents, 3, &out), 0) // missing parent
	n = bc_chain(agents, 4, &out)                          // cycle stops at the start
	testing.expect_value(t, n, 1)
	testing.expect_value(t, out[0], i16(5))
}

@(test)
test_bc_chain_depth_cap :: proc(t: ^testing.T) {
	agents := make([]Agent_Thread, 12)
	defer delete(agents)
	ids := [12]string{"a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9", "a10", "a11"}
	for i in 0 ..< 12 do bc_test_agent(&agents[i], ids[i], i > 0 ? ids[i - 1] : "")
	out: [BC_MAX_DEPTH]i16
	n := bc_chain(agents, 11, &out)
	testing.expect_value(t, n, BC_MAX_DEPTH)
	testing.expect_value(t, out[BC_MAX_DEPTH - 1], i16(10)) // nearest ancestors kept
}

@(test)
test_bc_collapse :: proc(t: ^testing.T) {
	// Fits: nothing hides.
	testing.expect_value(t, bc_collapse([]f32{80, 90, 100}, 50, 400), 0)
	// project, root, parent, current at 100 each = 400 in 300: root hides (400 + 50 - 100 = 350 > 300
	// but max_hidden = 1, so the current crumb truncates past that).
	testing.expect_value(t, bc_collapse([]f32{100, 100, 100, 100}, 50, 300), 1)
	// Deep chain: hides from the second step on until it fits.
	w := []f32{100, 100, 100, 100, 100, 100} // total 600
	testing.expect_value(t, bc_collapse(w, 50, 460), 2) // 650 -> 550 -> 450
	testing.expect_value(t, bc_collapse(w, 50, 100), 3) // capped: first, last link, current stay
	// Top-level trail never collapses (count - 3 < 1).
	testing.expect_value(t, bc_collapse([]f32{100, 300}, 50, 120), 0)
}

@(test)
test_bc_layout_truncation_and_ellipsis :: proc(t: ^testing.T) {
	m := bc_metrics(.Default)
	steps := [4]Bc_Crumb{{kind = .Project}, {kind = .Ancestor, agent = 7}, {kind = .Ancestor, agent = 8}, {kind = .Current, agent = 9}}
	tws := [4]f32{60, 400, 80, 300}
	lay: Bc_Layout
	// Wide: no collapse; the long ancestor stops at the 12rem cap and is cut.
	bc_layout(steps[:], tws[:], 0, 0, 40, 2000, m, &lay)
	testing.expect_value(t, lay.n, 4)
	testing.expect_value(t, lay.crumbs[1].r.w, m.link_max)
	testing.expect(t, lay.crumbs[1].cut)
	testing.expect(t, !lay.crumbs[0].cut)
	testing.expect(t, !lay.crumbs[3].cut)
	// Crumbs sit flush.
	testing.expect_value(t, lay.crumbs[1].r.x, lay.crumbs[0].r.x + lay.crumbs[0].r.w)
	// Narrow: the root ancestor hides behind the ellipsis, parent and current stay.
	bc_layout(steps[:], tws[:], 0, 0, 40, 420, m, &lay)
	testing.expect_value(t, lay.n, 4)
	testing.expect_value(t, lay.crumbs[1].kind, Bc_Kind.Ellipsis)
	testing.expect_value(t, lay.hidden_from, 1)
	testing.expect_value(t, lay.hidden_n, 1)
	testing.expect_value(t, lay.crumbs[2].agent, i16(8))
	testing.expect_value(t, lay.crumbs[3].kind, Bc_Kind.Current)
	// The current crumb takes what's left and truncates.
	cur := lay.crumbs[3]
	testing.expect(t, cur.r.x + cur.r.w <= 420.5)
	testing.expect(t, cur.cut)
	// Crumbs are 28pt high, centred in the header.
	testing.expect_value(t, lay.crumbs[0].r.h, f32(28))
	testing.expect_value(t, lay.crumbs[0].r.y, f32(6))
}
