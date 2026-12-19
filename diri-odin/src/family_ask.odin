package diri

import "core:hash"
import "core:strings"

// ── A question from an agent this chat sent ──────────────────────────────────
//
// The same card as a question of the chat's own (ff_ask_card.odin), over the composer, with the name
// of the agent that asks in its header. The composer under it stays this chat's: its draft, its
// placeholder and what Enter does don't change, and no digit answers here. An answer is clicked, or
// typed in the card's own row. × puts the card aside, not the question: the waiting line then says who
// has one, and brings it back.
//
// A question of an agent further down is shown in every chat above it, so it is never out of sight.
// The chat's own question or approval goes first; one card is up at a time.

ID_FAM_ASK :: Widget_Id(194)
FAM_ASK_RING :: 32
FAM_DEPTH_MAX :: 5

Fam_Ask :: struct {
	agent: int, // who asks
	via:   int, // the agent it works for, -1 = this chat's own
	th:    ^Store_Thread,
	ask:   ^Pending_Ask, // or
	appr:  ^Tool_Approval,
	key:   u64,
}

Fam_Ask_UI :: struct {
	u:         Ask_UI, // the picks (only its state, none of what it does to the composer)
	field:     Text_Field,
	store:     [4096]u8,
	serial:    i64,
	key:       u64, // the request on the card
	anim_key:  u64,
	focus:     bool,
	drag:      bool,
	text_x:    f32,
	ime:       [4]f32,
	hit:       FF_Ask_Hit,
	aside:     [FAM_ASK_RING]u64,
	aside_n:   int,
	sent:      [FAM_ASK_RING]u64, // answered, until the daemon says so too
	sent_n:    int,
	none_at:   u64, // the frame and chat nothing was found for
	none_for:  u64,
}

g_fam_ask: Fam_Ask_UI

@(private = "file")
ring_has :: proc(r: ^[FAM_ASK_RING]u64, k: u64) -> bool {
	for v in r do if v == k do return true
	return false
}

@(private = "file")
ring_add :: proc(r: ^[FAM_ASK_RING]u64, n: ^int, k: u64) {
	r[n^ % FAM_ASK_RING] = k
	n^ += 1
}

@(private = "file")
fam_ask_walk :: proc(app: ^App_State, parent: string, via, depth: int, out: ^[dynamic]Fam_Ask) {
	for ai := app.agent_count - 1; ai >= 0; ai -= 1 { // the oldest first
		a := &app.agents[ai]
		if a.archived || !fam_is_child(a, parent) do continue
		if th := app_store_thread_for_agent(app, ai); th != nil {
			f := Fam_Ask{agent = ai, via = via, th = th}
			id := ""
			if len(th.tool_approvals) > 0 do f.appr, id = &th.tool_approvals[0], th.tool_approvals[0].id
			else if pending_ask_active(&th.pending_ask) && len(th.pending_ask.questions) > 0 do f.ask, id = &th.pending_ask, th.pending_ask.id
			if len(id) > 0 {
				f.key = hash.fnv64a(transmute([]u8)id, hash.fnv64a(transmute([]u8)th.id)) | 1
				if !ring_has(&g_fam_ask.sent, f.key) do append(out, f)
			}
		}
		if depth < FAM_DEPTH_MAX do fam_ask_walk(app, agent_id(a), ai, depth + 1, out)
	}
}

// Every open question below `th`.
@(private = "file")
fam_asks :: proc(app: ^App_State, th: ^Store_Thread) -> []Fam_Ask {
	if th == nil do return nil
	g := &g_fam_ask
	key := fam_key(th.id)
	if g.none_at == g_fam.frame && g.none_for == key do return nil
	out := make([dynamic]Fam_Ask, 0, 4, context.temp_allocator)
	fam_ask_walk(app, th.id, -1, 0, &out)
	if len(out) == 0 do g.none_at, g.none_for = g_fam.frame, key
	return out[:]
}

// Questions put aside in this chat, and who has the first.
fam_ask_asides :: proc(app: ^App_State, th: ^Store_Thread) -> (n: int, name: string) {
	for f in fam_asks(app, th) do if ring_has(&g_fam_ask.aside, f.key) {
		if n == 0 do name = agent_title(&app.agents[f.agent], app.locale)
		n += 1
	}
	return
}

fam_ask_bring_back :: proc(app: ^App_State) {
	for f in fam_asks(app, app_active_store_thread(app)) do for &v in g_fam_ask.aside do if v == f.key do v = 0
}

// The card to show, and how many are waiting. The one being read stays while others come and go.
@(private = "file")
fam_ask_current :: proc(app: ^App_State) -> (f: Fam_Ask, n: int, ok: bool) {
	live := app_active_store_thread(app)
	if live == nil || pending_ask_active(&live.pending_ask) || len(live.tool_approvals) > 0 do return
	if split_active_index(app) >= 0 do return
	for c in fam_asks(app, live) {
		if ring_has(&g_fam_ask.aside, c.key) do continue
		if !ok || c.key == g_fam_ask.key do f = c
		ok = true
		n += 1
	}
	return
}

@(private = "file")
fam_ask_bind :: proc(app: ^App_State, f: Fam_Ask) {
	g := &g_fam_ask
	if g.key == f.key do return
	fam_ask_blur(app)
	ask_ui_reset(&g.u)
	g.key = f.key
	g.serial += 1
	field_clear(&g.field)
	g.field.ext = g.store[:]
	if f.ask != nil do ask_ui_bind(&g.u, f.th.id, f.ask)
}

@(private = "file")
fam_ask_blur :: proc(app: ^App_State) {
	g := &g_fam_ask
	g.focus, g.drag = false, false
	if app.beh.focused_id == ID_FAM_ASK do app.beh.focused_id = ID_COMPOSER_INPUT
}

@(private = "file")
fam_ask_spec :: proc(app: ^App_State, f: Fam_Ask, n: int, opts: ^[FF_ASK_MAX_OPTS]FF_Ask_Option) -> (spec: FF_Ask_Spec) {
	g := &g_fam_ask
	loc := app.locale
	compact := app.size_tier == .Compact
	if f.ask != nil {
		spec = ask_ui_build_spec(&g.u, f.ask, loc, compact, opts)
		spec.counter = len(f.ask.questions) > 1 ? fam_of(loc, clamp(g.u.q_index, 0, len(f.ask.questions) - 1) + 1, len(f.ask.questions)) : ""
		spec.field = true
		typed := len(strings.trim_space(field_str(&g.field))) > 0
		spec.show_submit |= typed
		spec.submit_ready |= typed
		spec.submit_key = ""
	} else {
		three := (^[3]FF_Ask_Option)(opts)
		spec = approval_ui_build_spec(f.th, f.appr, compact, three)
		spec.wrap_titles = true
	}
	if n > 1 do spec.counter = fam_of(loc, 1, n)
	pat := tr(loc, f.ask != nil ? .Fam_Question_From : .Fam_Approval_From)
	i := strings.index(pat, "%s")
	spec.header = i > 0 ? pat[:i] : ""
	spec.from_name = agent_title(&app.agents[f.agent], loc)
	spec.from_tail = i >= 0 ? pat[i + 2:] : ""
	if f.via >= 0 do spec.from_tail = strings.concatenate({spec.from_tail, fam_fmt(tr(loc, .Fam_Question_In), agent_title(&app.agents[f.via], loc))}, context.temp_allocator)
	spec.can_dismiss = true
	spec.dismiss_tip = tr(loc, .Fam_Answer_Later)
	spec.dismiss_key = "-"
	spec.hide_keys = true
	spec.max_h = ask_ui_max_h(&g_ask_ui, 0)
	return
}

@(private = "file")
fam_of :: proc(loc: Locale, i, n: int) -> string {
	s := fam_fmt_n(tr(loc, .Fam_N_Of_M), i)
	return fam_fmt_n(s, n)
}

fam_ask_pad :: proc(app: ^App_State, comp_w: f32) -> f32 {
	f, n, ok := fam_ask_current(app)
	if !ok do return 0
	fam_ask_bind(app, f)
	opts: [FF_ASK_MAX_OPTS]FF_Ask_Option
	spec := fam_ask_spec(app, f, n, &opts)
	return ff_ask_card_height(&spec, max(160.0, comp_w)) + 8.0
}

fam_ask_draw :: proc(dl: ^Draw_List, app: ^App_State, comp_r: Rect, below_h: f32, th: ^Theme, mx, my: f32, blocked: bool, dt: f32) -> (anim: bool) {
	g := &g_fam_ask
	g.hit = {}
	f, n, ok := fam_ask_current(app)
	if !ok {
		if g.key != 0 {
			fam_ask_blur(app)
			g.key = 0
		}
		return false
	}
	fam_ask_bind(app, f)
	if g.u.advance_at > 0 {
		if app.elapsed_sec >= g.u.advance_at {
			g.u.advance_at = 0
			fam_ask_advance(app, f)
			return true
		}
		anim = true
	}
	opts: [FF_ASK_MAX_OPTS]FF_Ask_Option
	spec := fam_ask_spec(app, f, n, &opts)
	w := max(160.0, comp_r.w)
	h := ff_ask_card_height(&spec, w)
	r := Rect{comp_r.x, comp_r.y - below_h - 8.0 - h, w, h}
	a: bool
	g.hit, a = draw_ff_ask_card(dl, r, &spec, &g.u.anim, th, mx, my, blocked, dt, 60)
	anim |= a
	if g.hit.field_r.w > 0 {
		fr := g.hit.field_r
		on := g.focus && app.beh.focused_id == ID_FAM_ASK
		if on do draw_rect(dl, fr, th.active_fill, fr.h * 0.5)
		else if !blocked && rect_contains(fr, mx, my) do draw_rect(dl, fr, th.hover_fill, fr.h * 0.5)
		pad: f32 = spec.compact ? 10 : 12
		g.text_x = ff_line_draw(dl, Rect{fr.x + pad, fr.y, fr.w - pad * 2, fr.h}, &g.field, tr(app.locale, .Fam_Other_Answer), on, th, &g.ime, spec.compact ? 12.5 : 13.5)
	}
	return
}

fam_ask_wheel :: proc(x, y, dy: f32, phase: i32) -> bool {
	return ff_ask_wheel(&g_fam_ask.u.anim, &g_fam_ask.hit, x, y, dy, phase)
}

// Words in the row, kept with the question on the card.
@(private = "file")
fam_ask_keep :: proc(f: Fam_Ask) {
	g := &g_fam_ask
	if f.ask == nil do return
	qi := clamp(g.u.q_index, 0, len(f.ask.questions) - 1)
	words := strings.trim_space(field_str(&g.field))
	if len(words) == 0 && len(g.u.custom[qi]) == 0 do return
	picks := ""
	if f.ask.questions[qi].multi_select && len(g.u.custom[qi]) == 0 do picks = ask_ui_answer_for(&g.u, &f.ask.questions[qi], qi)
	was := g.u.custom[qi]
	g.u.custom[qi] = len(picks) > 0 && len(words) > 0 ? strings.concatenate({picks, ", ", words}) : strings.clone(words)
	delete(was)
}

@(private = "file")
fam_ask_goto :: proc(app: ^App_State, f: Fam_Ask, qi: int) {
	g := &g_fam_ask
	g.u.q_index = qi
	ff_ask_anim_reset(&g.u.anim)
	field_clear(&g.field)
	_ = field_append_text(&g.field, g.u.custom[qi])
	g.serial += 1
}

// The next question, or the answers on their way.
@(private = "file")
fam_ask_advance :: proc(app: ^App_State, f: Fam_Ask) {
	g := &g_fam_ask
	if f.ask == nil do return
	fam_ask_keep(f)
	qi := clamp(g.u.q_index, 0, len(f.ask.questions) - 1)
	if len(ask_ui_answer_for(&g.u, &f.ask.questions[qi], qi)) == 0 do return
	if qi < len(f.ask.questions) - 1 {
		fam_ask_goto(app, f, qi + 1)
		return
	}
	answers := make([]string, len(f.ask.questions), context.temp_allocator)
	for &q, i in f.ask.questions do answers[i] = ask_ui_answer_for(&g.u, &q, i)
	// Offline the card stays, to be answered again.
	if !daemon_client_connected(&app.client) || !daemon_client_ask_answer(&app.client, f.th.id, f.ask.id, answers) do return
	fam_ask_done(app, f)
}

@(private = "file")
fam_ask_done :: proc(app: ^App_State, f: Fam_Ask) {
	ring_add(&g_fam_ask.sent, &g_fam_ask.sent_n, f.key)
	fam_ask_blur(app)
}

@(private = "file")
fam_ask_pick :: proc(app: ^App_State, f: Fam_Ask, i: int) {
	g := &g_fam_ask
	if f.appr != nil {
		last := len(f.appr.rule_label) > 0 ? 2 : 1
		d: Approval_Decision = i == 0 ? .Allow : i == last ? .Deny : .Always
		if !daemon_client_connected(&app.client) || !daemon_client_approval_decide(&app.client, f.th.id, f.appr.id, d, "") do return
		cua_ask_on_decide(f.appr, d) // cua_ask.odin
		fam_ask_done(app, f)
		return
	}
	qi := clamp(g.u.q_index, 0, len(f.ask.questions) - 1)
	q := &f.ask.questions[qi]
	if i < 0 || i >= len(q.options) || i >= 32 do return
	g.u.anim.highlight = i
	if q.multi_select {
		g.u.selected[qi] ~= 1 << u32(i)
		return
	}
	delete(g.u.custom[qi])
	g.u.custom[qi] = ""
	field_clear(&g.field)
	g.u.selected[qi] = 1 << u32(i)
	g.u.advance_at = app.elapsed_sec + ASK_UI_ADVANCE_DELAY
}

// A press on the card.
fam_ask_press :: proc(app: ^App_State, ev: Event) -> bool {
	g := &g_fam_ask
	mx, my := ev.x, ev.y
	if g.hit.card_r.w <= 0 || !rect_contains(g.hit.card_r, mx, my) do return false
	f, _, ok := fam_ask_current(app)
	if !ok || f.key != g.key do return true
	h := &g.hit
	switch {
	case rect_contains(h.dismiss_r, mx, my):
		ring_add(&g.aside, &g.aside_n, f.key)
		fam_ask_blur(app)
	case h.from_r.w > 0 && rect_contains(h.from_r, mx, my):
		fam_go(app, f.agent, -1, -1, h.from_r, 12)
	case h.field_r.w > 0 && rect_contains(h.field_r, mx, my):
		fam_ask_focus(app, ev)
	case h.preview_toggle_r.w > 0 && rect_contains(h.preview_toggle_r, mx, my):
		g_perm_ui.preview_expanded = !g_perm_ui.preview_expanded
	case h.back_r.w > 0 && rect_contains(h.back_r, mx, my):
		fam_ask_keep(f)
		fam_ask_goto(app, f, max(0, g.u.q_index - 1))
	case h.submit_r.w > 0 && rect_contains(h.submit_r, mx, my):
		fam_ask_advance(app, f)
	case rect_contains(h.list_r, mx, my):
		for i in 0 ..< h.opt_n do if rect_contains(h.opt_r[i], mx, my) {
			fam_ask_pick(app, f, i)
			break
		}
	}
	return true
}

@(private = "file")
fam_ask_focus :: proc(app: ^App_State, ev: Event) {
	g := &g_fam_ask
	if !g.focus do field_history_sync(field_history_for(&g.field, g.serial), app.elapsed_sec)
	g.focus = true
	app.beh.focused_id = ID_FAM_ASK
	diri_os_focus_take()
	fld := &g.field
	if fld.marked_len > 0 do return
	at := ff_text_index(field_str(fld), ev.x - g.text_x, app.size_tier == .Compact ? 12.5 : 13.5)
	if n := int(ev.key); n >= 2 {
		lo, hi := text_unit_range(field_str(fld), at, n)
		pointer_select(fld, lo, hi)
		return
	}
	anchor := at
	if (ev.mods & MOD_SHIFT) != 0 do anchor = fld.sel_anchor >= 0 ? fld.sel_anchor : field_cursor(fld)
	pointer_select(fld, anchor, at)
	if anchor == at do fld.sel_anchor = at // a drag extends from here
	g.drag = true
}

// The card's own row, while it is being typed in: before anything else sees the event.
fam_ask_field_event :: proc(app: ^App_State, ev: Event) -> bool {
	g := &g_fam_ask
	if !g.focus do return false
	if app.beh.focused_id != ID_FAM_ASK || g.hit.field_r.w <= 0 || app.beh.overlay_count > 0 {
		g.focus, g.drag = false, false
		return false
	}
	fld := &g.field
	h := field_history_for(fld, g.serial)
	#partial switch ev.kind {
	case .Text, .IME_Marked:
		if ev.kind == .Text do field_history_sync(h, app.elapsed_sec)
		_ = field_handle_event(fld, ev)
		return true
	case .Key_Down:
		if fld.marked_len > 0 && (ev.key == .Enter || ev.key == .Tab || ev.key == .Escape) do return true // still composing
		#partial switch ev.key {
		case .Enter:
			if f, _, ok := fam_ask_current(app); ok do fam_ask_advance(app, f)
			return true
		case .Escape, .Tab:
			fam_ask_blur(app)
			return true
		}
		field_history_sync(h, app.elapsed_sec)
		if cmd := edit_cmd_from_key(ev.key, ev.mods); cmd != .None {
			_, _ = edit_field_apply(fld, cmd, false, h, app.elapsed_sec)
			return true
		}
		if (ev.mods & MOD_CMD) != 0 {
			#partial switch ev.key {
			case .Left, .Right, .Backspace, .Delete, .Home, .End:
			case: return false // a shortcut of the app
			}
		}
		_ = field_handle_event(fld, ev)
		return true
	case .Mouse_Down:
		if !rect_contains(g.hit.field_r, ev.x, ev.y) do fam_ask_blur(app)
	case .Mouse_Move:
		if !g.drag do return false
		app.mouse_x, app.mouse_y = ev.x, ev.y
		anchor := fld.sel_anchor >= 0 ? fld.sel_anchor : field_cursor(fld)
		pointer_select(fld, anchor, ff_text_index(field_str(fld), ev.x - g.text_x, app.size_tier == .Compact ? 12.5 : 13.5))
		if fld.sel_anchor < 0 do fld.sel_anchor = anchor
		return true
	case .Mouse_Up:
		if !g.drag do return false
		g.drag = false
		if fld.sel_anchor == fld.cursor do fld.sel_anchor = -1
		app.mouse_down = false
		return true
	}
	return false
}

// End of the frame: where the input method opens its window.
fam_ask_frame_end :: proc(app: ^App_State, out_ime: ^[4]f32) {
	if g_fam_ask.focus && app.beh.focused_id == ID_FAM_ASK && out_ime != nil do out_ime^ = g_fam_ask.ime
}
