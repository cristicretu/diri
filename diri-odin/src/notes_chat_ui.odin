package diri

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"

// Asking an agent about a to-do, in the note itself (notes_chat.odin).
//
// There is no form. "Ask agent" at the end of the line opens a message box under the to-do; what goes
// along is lit where it stands and the rest of the note is dimmed. A click on a dimmed line, or a drag
// over several, sends it too; a click on a lit one leaves it out. The model, project and permissions
// are words under the box, and their other names rise from the word, as in the composer.
//
// After Return the box's place holds one line: what the agent is doing, then how its answer starts, or
// what it asks. That line opens the chat beside the note. Ticking the to-do folds it away.

NOTE_DIM        :: f32(0.30) // a line that stays out
NOTE_DIM_HOVER  :: f32(0.62)
NOTE_LAMP_S     :: f32(0.12)
NOTE_FOLD_S     :: f32(0.16)
NOTE_ASK_GAP    :: f32(8) // over the box
NOTE_ASK_BELOW  :: f32(10)
NOTE_ASK_PAD    :: f32(11)
NOTE_ASK_LINES  :: 6
NOTE_ASK_SEND_W :: f32(34)

// Is this the note being asked from?
note_ask_on :: proc(ed: ^Note_Editor_State) -> bool {
	return g_note_chat.open && ed != nil && ed.loaded && ed.doc.id == g_note_chat.note
}

note_ask_cancel :: proc(ed: ^Note_Editor_State) {
	if !note_ask_on(ed) {
		note_chat_close()
		return
	}
	i := note_find_block(&ed.doc, g_note_chat.block)
	h := i >= 0 ? note_under_h(ed, i, note_typeset(ed.last_compact)) : 0
	note_chat_close()
	if i < 0 do return
	note_fold_from(ed, i, h)
	note_focus_block(ed, i)
}

// Once a frame, before input: what stands over the note goes with it.
note_chat_frame :: proc(app: ^App_State, sheet: Rect) {
	g_note_pick.sheet = sheet
	f := &g_note_chat
	if !f.open do return
	ed: ^Note_Editor_State
	for e in app.notes do if note_ask_on(e) do ed = e
	if ed == nil {
		note_chat_close()
		return
	}
	if note_chat_target(&ed.doc, f.block, {}) < 0 { // deleted, ticked or taken by someone else's edit
		note_chat_notice(.Changed)
		note_ask_cancel(ed)
	} else if app_note_for_agent(app, app.active_agent) != ed do note_pick_drop()
}

// ── Lit and dimmed ──────────────────────────────────────────────────────────

// -1 dimmed, 0 as always, 1 lit. Returns true while it is on its way.
note_lamp_step :: proc(lamp: ^f32, asking, lit, hovered: bool, dt: f32) -> bool {
	to: f32 = 0
	if asking do to = lit ? 1 : hovered ? -(1 - NOTE_DIM_HOVER) / (1 - NOTE_DIM) : -1
	if lamp^ == to do return false
	step := g_marks_still ? 2 : dt / NOTE_LAMP_S
	lamp^ = lamp^ < to ? min(to, lamp^ + step) : max(to, lamp^ - step)
	return lamp^ != to
}

note_lamp_alpha :: proc(lamp: f32) -> f32 {
	return 1 + min(lamp, 0) * (1 - NOTE_DIM)
}

note_ask_paint :: proc(ed: ^Note_Editor_State, i: int, on: bool, details := false) {
	f := &g_note_chat
	b := &ed.doc.blocks[i]
	if b.id == f.block do return
	f.lit[text_hash(b.id)] = on
	if details && b.kind == .Todo_Item do for j in note_chat_own(&ed.doc, i) do f.lit[text_hash(ed.doc.blocks[j].id)] = on
}

// ── What stands under a to-do ───────────────────────────────────────────────

// Walked with the blocks, from the first: whose box or line stands under block `i`, -1 = none. Never
// two at once, since a nested to-do starts below what its parent has there.
Note_Under :: struct {todo, at: int}
NOTE_UNDER_NONE :: Note_Under{-1, -1}

note_under_step :: proc(ed: ^Note_Editor_State, u: ^Note_Under, i: int) -> int {
	b := &ed.doc.blocks[i]
	if b.kind == .Todo_Item && ((b.chat.n > 0 && !b.checked) || g_note_fold.key == note_fold_key(ed, b) || (note_ask_on(ed) && b.id == g_note_chat.block)) {
		u^ = {i, note_chat_after(&ed.doc, i)}
	}
	return u.at == i ? u.todo : -1
}

note_under_rest_h :: proc(ed: ^Note_Editor_State, i: int, ts: Note_Typeset) -> f32 {
	b := &ed.doc.blocks[i]
	if note_ask_on(ed) && b.id == g_note_chat.block {
		return NOTE_ASK_GAP + note_ask_text_h(ed, i, ts) + NOTE_ASK_PAD * 2 + COMPOSER_META_TOTAL + NOTE_ASK_BELOW
	}
	return b.chat.n > 0 && !b.checked ? ts.space_item + ts.body_lh : 0
}

note_under_h :: proc(ed: ^Note_Editor_State, i: int, ts: Note_Typeset) -> f32 {
	if g_note_fold.key != 0 && g_note_fold.key == note_fold_key(ed, &ed.doc.blocks[i]) do return max(0, g_note_fold.h.value)
	return note_under_rest_h(ed, i, ts)
}

// The one that is opening or closing: from box to line, or to nothing.
Note_Fold :: struct {
	key: u64, // 0 = none
	h:   Spring,
}
g_note_fold: Note_Fold

note_fold_key :: proc(ed: ^Note_Editor_State, b: ^Note_Block) -> u64 {
	return (text_hash(ed.doc.id) * 31) ~ text_hash(b.id) | 1
}

// Before what is under to-do `i` changes: `h` is how tall it is now.
note_fold_from :: proc(ed: ^Note_Editor_State, i: int, h: f32) {
	g_note_fold = {}
	if g_marks_still || i < 0 || i >= len(ed.doc.blocks) do return
	g_note_fold = {note_fold_key(ed, &ed.doc.blocks[i]), {value = h}}
}

@(private = "file")
note_text_x :: proc(ed: ^Note_Editor_State, i: int, ts: Note_Typeset) -> f32 {
	return ed.content_x + f32(clamp(ed.doc.blocks[i].indent, 0, 4)) * ts.sub_indent + ts.check_sz + ts.check_gap
}

@(private = "file")
note_ask_text_w :: proc(ed: ^Note_Editor_State, i: int, ts: Note_Typeset) -> f32 {
	return max(60, ed.content_x + ed.content_w - note_text_x(ed, i, ts) - 14 * 2 - NOTE_ASK_SEND_W)
}

@(private = "file")
note_ask_text_h :: proc(ed: ^Note_Editor_State, i: int, ts: Note_Typeset) -> f32 {
	return min(ff_area_height(field_str(&g_note_chat.prompt), note_ask_text_w(ed, i, ts)), FF_AREA_LINE * NOTE_ASK_LINES)
}

// Draws it at `y`, below the last of the to-do's lines.
note_under_draw :: proc(dl: ^Draw_List, ed: ^Note_Editor_State, i: int, y: f32, vp: Rect, ts: Note_Typeset, th: ^Theme, mx, my, dt: f32, blocked, focused: bool, out_ime: ^[4]f32) -> (h: f32, anim: bool) {
	rest := note_under_rest_h(ed, i, ts)
	b := &ed.doc.blocks[i]
	h = rest
	k := f32(1)
	if g_note_fold.key != 0 && g_note_fold.key == note_fold_key(ed, b) {
		g_note_fold.h.target = rest
		if spring_step(&g_note_fold.h, dt, NOTE_FOLD_S, 0, 0.3) {
			h, anim = max(0, g_note_fold.h.value), true
			if rest > 0 do k = clamp(h / rest, 0, 1)
		} else do g_note_fold = {}
	}
	asked := note_ask_on(ed) && b.id == g_note_chat.block
	if asked do anim |= note_ask_reveal(ed, i, y, rest, vp)
	if h <= 0 || rest <= 0 || y > vp.y + vp.h || y + h < vp.y do return
	start := dl.count
	old := clip_push(dl, Rect{ed.content_x - 8, y, ed.content_w + 16, h})
	if asked {
		anim |= note_ask_draw(dl, ed, i, y, vp, ts, th, mx, my, blocked, focused, out_ime)
	} else {
		anim |= note_said_draw(dl, ed, i, y, ts, th, mx, my, dt, blocked)
	}
	dl.clip = old
	mln_fade(dl, start, k, 0)
	return
}

// ── The message box ─────────────────────────────────────────────────────────

// Into view when it opens, grows or is written in, but never pushing its own to-do off the top.
@(private = "file")
note_ask_reveal :: proc(ed: ^Note_Editor_State, i: int, y, total: f32, vp: Rect) -> bool {
	f := &g_note_chat
	f.controls = {} // out of view there is nothing to press
	if f.shown_h != total do f.reveal = true
	f.shown_h = total
	if !f.reveal do return false
	f.reveal = g_note_fold.key != 0 // still opening: the end of the note moves with it
	over := min(y + total + 12 - vp.y - vp.h, ed.geom[i].block.y - vp.y - 8)
	if y < vp.y do over = ed.geom[i].block.y - vp.y - 8
	else if over <= 0 do return false
	if g_marks_still do ed.scroll.offset = max(0, ed.scroll.offset + over)
	else do ed.scroll.coast = over
	return true
}

@(private = "file")
note_ask_draw :: proc(dl: ^Draw_List, ed: ^Note_Editor_State, i: int, y: f32, vp: Rect, ts: Note_Typeset, th: ^Theme, mx, my: f32, blocked, focused: bool, out_ime: ^[4]f32) -> (anim: bool) {
	f := &g_note_chat
	x := note_text_x(ed, i, ts)
	shown := note_ask_text_h(ed, i, ts)
	tw := note_ask_text_w(ed, i, ts)
	box := Rect{x, y + NOTE_ASK_GAP, ed.content_x + ed.content_w - x, shown + NOTE_ASK_PAD * 2}
	mx, my := blocked ? LAYER_AWAY : mx, blocked ? LAYER_AWAY : my
	f.controls[.Message] = box
	ff_field_box(dl, box, focused && f.focus == .Message, rect_contains(box, mx, my), th, 16)

	field_h := ff_area_height(field_str(&f.prompt), tw)
	f.clip = Rect{box.x + 14, box.y + NOTE_ASK_PAD, tw, shown}
	f.prompt.scroll_y = clamp(f.prompt.scroll_y, 0, max(0, field_h - shown))
	f.text = Rect{f.clip.x, f.clip.y - f.prompt.scroll_y, tw, field_h}
	old := clip_push(dl, Rect{f.clip.x - 2, f.clip.y - 1, tw + 4, shown + 2})
	ime: [4]f32
	caret := ff_area_draw(dl, f.text, &f.prompt, note_chat_words(.Add), focused && f.focus == .Message, th, &ime)
	dl.clip = old
	if f.prompt.shown_caret != field_cursor(&f.prompt) || f.prompt.shown_len != f.prompt.len { // it moved: keep it in view
		f.prompt.shown_caret, f.prompt.shown_len = field_cursor(&f.prompt), f.prompt.len
		at := caret.y - f.text.y
		want := clamp(f.prompt.scroll_y, at + FF_AREA_LINE - shown, max(0, at - 2))
		if want != f.prompt.scroll_y {
			f.prompt.scroll_y = want
			anim = true
		}
	}
	if focused && out_ime != nil do out_ime^ = ime

	send := Rect{box.x + box.w - 8 - 26, box.y + box.h - 8 - 26, 26, 26}
	f.controls[.Send] = send
	can := len(f.cwd) > 0
	if !skin_draw_go(dl, send, .Up, can && rect_contains(send, mx, my), th) {
		sc := th.text
		if !can do sc[3] *= 0.14
		draw_rect(dl, send, sc, 13)
		draw_ui_icon(dl, .Arrow_Up, send.x + 13, send.y + 13, 13, can ? surface_color(th, 1) : th.text_muted)
	}
	if f.focus == .Send do draw_rect(dl, rect_inset(send, -2.5), {}, 15.5, th.focus_ring, 1.5)

	// The words under it. Short of room, the project's name gives way first, then the permissions say
	// theirs in one word, then the model's name is cut.
	fy := box.y + box.h + COMPOSER_META_GAP
	cx := box.x + 14 - (COMPOSER_CHIP_LOGO_X - MLN_LOGO * 0.5) // its logo under the text's left edge
	room := box.x + box.w - cx - 8 * 2 // and two gaps
	chip := note_chat_chip()
	chip_w := COMPOSER_CHIP_LABEL_X + model_chip_w(chip) + COMPOSER_CHIP_CHEV_W
	proj := note_project_name(&g_app, f.cwd)
	perm := perm_mode_label(f.perm)
	proj_w, perm_w := perm_ui_control_w(proj), perm_ui_control_w(perm)
	if len(f.cwd) > 0 do proj_w = min(proj_w, 200, max(64, room - chip_w - perm_w))
	if chip_w + proj_w + perm_w > room {
		perm = perm_short_label(f.perm)
		perm_w = perm_ui_control_w(perm)
	}
	chip_w = COMPOSER_CHIP_LABEL_X + COMPOSER_CHIP_CHEV_W + model_chip_fit_w(chip, min(chip_w, room - proj_w - perm_w) - COMPOSER_CHIP_LABEL_X - COMPOSER_CHIP_CHEV_W)
	r := Rect{cx, fy, chip_w, COMPOSER_META_H}
	f.controls[.Agent] = r
	choosing := g_mln.note && behavior_is_open(&g_app.beh, ID_MODE_MENU)
	foot := skin_footer_theme(th, r)
	draw_model_chip(dl, r, chip, choosing || f.focus == .Agent || rect_contains(r, mx, my), &foot)
	r = Rect{r.x + r.w + 8, fy, proj_w, r.h}
	f.controls[.Project] = r
	note_ask_word(dl, r, proj, .Project, len(f.cwd) == 0, &foot, mx, my)
	r = Rect{r.x + r.w + 8, fy, min(perm_w, box.x + box.w - r.x - r.w - 8), r.h}
	f.controls[.Permission] = r
	note_ask_word(dl, r, perm, .Permission, false, &foot, mx, my)

	return
}

@(private = "file")
note_ask_word :: proc(dl: ^Draw_List, r: Rect, word: string, c: Note_Chat_Control, need: bool, th: ^Theme, mx, my: f32) {
	if note_pick_flies(c) || r.w <= PERM_LABEL_X do return // on its way (note_chat_draw)
	hot := need || g_note_chat.focus == c || rect_contains(r, mx, my)
	_ = skin_draw_button(dl, Rect{r.x, r.y + 1, r.w, r.h - 2}, (r.h - 2) * 0.5, th, .Secondary, rect_contains(r, mx, my), false, -1.0)
	draw_text_ellipsized(dl, word, r.x + PERM_LABEL_X, r, r.w - PERM_LABEL_X, MLN_PT, hot || theme_skin(th).button_style != .Flat ? th.text : th.text_secondary, .Regular)
}

note_chat_chip :: proc() -> Model_Chip {
	was := g_mln.note
	g_mln.note = true
	defer g_mln.note = was
	return model_chip(model_spec_by_id(note_chat_model()), true, true)
}

note_project_name :: proc(app: ^App_State, path: string) -> string {
	gi := note_chat_group(app, path)
	if gi < 0 do return note_chat_words(.Choose)
	g := &app.client.state.groups[gi]
	return len(g.name) > 0 ? g.name : path_base(g.path)
}

// ── What the agent does and says ────────────────────────────────────────────

Note_Chat_Row :: struct {
	label:   string,
	logo:    Logo_Kind,
	working: bool, // a turn is running: the box to tick shows the working mark
	fresh:   bool, // something to read or answer
}

// The step it is on, else how its answer starts. Only a confirmed, running turn counts as working.
note_chat_row :: proc(app: ^App_State, tid: string) -> (row: Note_Chat_Row) {
	row.logo = .None
	row.label = note_chat_words(.Open)
	if g_search.pending_open_note && string(g_search.pending_open_tid[:g_search.pending_open_len]) == tid {
		row.label = note_chat_words(.Opening)
		return
	}
	if p := send_instant_find(&app.client, tid); p != nil && p.phase != .Resolved {
		row.logo = model_spec_by_id(p.model_id).logo_id
		row.fresh = p.phase == .Failed
		row.label = note_chat_words(p.not_sent ? .Not_Sent : p.phase == .Failed ? .Unconfirmed : .Pending)
		return
	}
	if !daemon_client_connected(&app.client) {
		row.label = note_chat_words(.Offline)
		return
	}
	ai := find_agent_idx_by_id(app, tid)
	live := app_store_thread_for_agent(app, ai)
	if live == nil do return
	row.logo = model_spec_by_id(live.model_id).logo_id
	step :: proc(app: ^App_State, ai: int) -> string {
		ebuf: [32]u8
		label, _ := agent_activity_display(app, ai, ebuf[:])
		out, _ := strings.remove_all(label, "`", context.temp_allocator)
		return out
	}
	switch resolve_thread_status(app, ai) {
	case .Pending_Approval, .Awaiting_Input, .Plan_Ready:
		row.fresh = true
		if pending_ask_active(&live.pending_ask) do row.label = fmt.tprintf(note_chat_words(.Asks), note_first_line(live.pending_ask.questions[0].question))
		else if store_thread_has_pending_approval(&app.client.state, live.id) || thread_has_tool_approval(live) do row.label = tr(app.locale, .Activity_Awaiting_Approval)
		else do row.label = tr(app.locale, .Activity_Needs_Input)
		return
	case .Working:
		row.label = step(app, ai)
		row.working = live.running
		return
	case .Connecting:
		row.label = note_chat_words(.Pending)
		return
	case .Failed:
		row.label, row.fresh = note_chat_words(.Failed), true
		return
	case .Completed: row.fresh = true
	case .Idle, .Left_On:
	}
	if len(live.last_error) > 0 {
		row.label = note_chat_words(.Failed)
		return
	}
	#reverse for &m in live.messages {
		if m.from_user do break
		if said := note_first_line(reply_visible_text(&m)); len(said) > 0 {
			row.label = said
			return
		}
	}
	return
}

// The first line of prose, without its marks.
note_first_line :: proc(text: string) -> string {
	buf := make([]u8, 400, context.temp_allocator)
	return subagent_summary_line(text, buf)
}

@(private = "file")
note_said_draw :: proc(dl: ^Draw_List, ed: ^Note_Editor_State, i: int, y: f32, ts: Note_Typeset, th: ^Theme, mx, my, dt: f32, blocked: bool) -> (anim: bool) {
	b, g := &ed.doc.blocks[i], &ed.geom[i]
	x := note_text_x(ed, i, ts)
	r := Rect{x, y + ts.space_item, ed.content_x + ed.content_w - x, ts.body_lh}
	row := note_chat_row(&g_app, string(b.chat.id[:b.chat.n]))
	asking := note_ask_on(ed)
	if !blocked && !asking && !ed.drag_active && !ed.slash.open do g.action, g.action_id, g.action_offset = r, text_hash(b.id), scroll_shown(&ed.scroll)
	hot := !blocked && !asking && rect_contains(r, mx, my)
	ink := hot || row.fresh ? th.text : row.working ? th.text_muted : th.text_secondary

	// Another step takes the line's place.
	if h := text_hash(row.label) | 1; h != g.said {
		g.said_t = g.said == 0 || g_marks_still ? 1 : 0
		g.said = h
	}
	if g.said_t < 1 {
		g.said_t = min(1, g.said_t + dt / 0.14)
		anim = g.said_t < 1
	}
	start := dl.count
	pad := f32(0)
	if row.logo != .None {
		draw_agent_logo(dl, row.logo, r.x + ts.check_sz * 0.5, r.y + r.h * 0.5, 12, hot ? th.text : th.text_muted)
		pad = ts.check_sz + ts.check_gap
	}
	k := 1 - (1 - g.said_t) * (1 - g.said_t)
	words := dl.count
	draw_text_ellipsized(dl, row.label, r.x + pad, r, r.w - pad, ts.body_pt, ink, .Regular)
	mln_fade(dl, words, k, (1 - k) * 5)
	if hot do note_chat_tip(r, true, 1580 + i)
	if asking do mln_fade(dl, start, note_lamp_alpha(min(g.lamp, 0)), 0)
	return
}

@(private = "file")
note_chat_tip :: proc(r: Rect, linked: bool, key: int) {
	keys := ODIN_OS == .Darwin ? "⌘↩" : "Ctrl+Enter"
	if linked do keys = fmt.tprintf("%s · %s %s", keys, ODIN_OS == .Darwin ? "⌥" : "Alt", note_chat_words(.Unlink))
	tip_hov(true, r, note_chat_words(linked ? .Open : .Start), keys, key)
}

// "Ask agent" at the end of a to-do's first line, or "Open chat" on a ticked one, while the pointer or
// the caret is there. It stands over the line, so the words never wrap differently for it.
note_chat_action :: proc(dl: ^Draw_List, ed: ^Note_Editor_State, i: int, ts: Note_Typeset, th: ^Theme, mx, my: f32, blocked, show: bool) {
	b, g := &ed.doc.blocks[i], &ed.geom[i]
	if b.kind != .Todo_Item || !show || blocked || note_ask_on(ed) || ed.drag_active || ed.blk.sel_active || ed.blk.marquee || ed.slash.open do return
	linked := b.chat.n > 0
	if linked != b.checked do return
	if !linked && len(strings.trim_space(ed.active_block_idx == i ? field_str(&ed.active_field) : b.text)) == 0 do return
	label := note_chat_words(linked ? .Open : .Start)
	w := measure_text(label, ts.caption_pt, .Medium) + 12
	r := Rect{g.block.x + g.block.w - w, g.block.y, w, ts.body_lh}
	x := note_text_x(ed, i, ts)
	if r.x < x + 40 do return
	g.action, g.action_id, g.action_offset = r, text_hash(b.id), scroll_shown(&ed.scroll)
	hot := rect_contains(r, mx, my)
	if measure_text(b.text, ts.body_pt, .Regular) > r.x - 4 - x {
		bg := composer_blur_bg_rgb(th)
		for k in 0 ..< 12 do draw_rect(dl, Rect{r.x - 24 + f32(k) * 2, r.y, 2, r.h}, {bg[0], bg[1], bg[2], (f32(k) + 1) / 13})
		draw_rect(dl, r, {bg[0], bg[1], bg[2], 1})
	}
	draw_text_centered_y(dl, label, r.x + 6, r, ts.caption_pt, hot ? th.text : th.text_muted, .Medium)
	if hot do note_chat_tip(r, linked, 1580 + i)
}

// ── Input while asking ──────────────────────────────────────────────────────

// Every press and key in the note while it asks. False: not for it (the wheel, a pointer passing by).
note_ask_event :: proc(app: ^App_State, ed: ^Note_Editor_State, ev: Event, vp: Rect) -> bool {
	f := &g_note_chat
	#partial switch ev.kind {
	case .Scroll:
		if !rect_contains(f.clip, ev.x, ev.y) || f.text.h <= f.clip.h + 1 do return false
		f.prompt.scroll_y = clamp(f.prompt.scroll_y - ev.dy, 0, f.text.h - f.clip.h)
		return true
	case .Mouse_Move:
		if scroll_area_pointer_move(&ed.scroll, vp, ev.y) do return true
		if f.drag {
			anchor := f.prompt.sel_anchor >= 0 ? f.prompt.sel_anchor : field_cursor(&f.prompt)
			pointer_select(&f.prompt, anchor, ff_area_index(&f.prompt, f.text, ev.x, ev.y))
			if f.prompt.sel_anchor < 0 do f.prompt.sel_anchor = anchor
			return true
		}
		if f.painting {
			if at := note_block_at_y(ed, ev.y); at >= 0 && at != f.paint_at { // all it passed, however fast
				for j in min(at, f.paint_at) ..= max(at, f.paint_at) do if j != f.paint_at do note_ask_paint(ed, j, f.paint_on)
				f.paint_at = at
			}
			return true
		}
		return false
	case .Mouse_Up:
		scroll_area_pointer_up(&ed.scroll)
		if f.drag && f.prompt.sel_anchor == f.prompt.cursor do f.prompt.sel_anchor = -1
		f.drag, f.painting = false, false
		return true
	case .Mouse_Down:
		if !rect_contains(vp, ev.x, ev.y) do return false
		note_ask_press(app, ed, ev, vp)
		return true
	case .Key_Down, .Text, .IME_Marked:
		note_ask_key(app, ed, ev)
		return true
	}
	return false
}

@(private = "file")
note_ask_press :: proc(app: ^App_State, ed: ^Note_Editor_State, ev: Event, vp: Rect) {
	f := &g_note_chat
	if scroll_area_pointer_down(&ed.scroll, vp, ev.x, ev.y) do return
	p := &f.prompt
	hit :: proc(c: Note_Chat_Control, ev: Event) -> bool {
		r := g_note_chat.controls[c]
		return r.w > 0 && rect_contains(r, ev.x, ev.y)
	}
	switch {
	case hit(.Send, ev):
		if int(ev.key) <= 1 do _ = note_chat_send(app, ed)
		return
	case hit(.Agent, ev), hit(.Project, ev), hit(.Permission, ev):
		f.focus = .Message
		for c in ([3]Note_Chat_Control{.Agent, .Project, .Permission}) do if hit(c, ev) do note_pick_open(app, c, ev.x, ev.y, true)
		return
	case hit(.Message, ev):
		f.focus = .Message
		if p.marked_len > 0 do return
		at := ff_area_index(p, f.text, ev.x, ev.y)
		if n := int(ev.key); n >= 2 {
			lo, hi := text_unit_range(field_str(p), at, n)
			pointer_select(p, lo, hi)
			return
		}
		anchor := at
		if (ev.mods & MOD_SHIFT) != 0 do anchor = p.sel_anchor >= 0 ? p.sel_anchor : field_cursor(p)
		pointer_select(p, anchor, at)
		if anchor == at do p.sel_anchor = at
		f.drag = true
		return
	}
	in_col := ev.x >= ed.content_x - 48 && ev.x <= ed.content_x + ed.content_w + 8
	if in_col && rect_contains(ed.title_r, ev.x, ev.y) {
		f.title_off = !f.title_off
		return
	}
	if at := note_block_at_y(ed, ev.y); in_col && at >= 0 {
		b := &ed.doc.blocks[at]
		if b.id == f.block do return
		f.painting, f.paint_on, f.paint_at = true, !note_chat_is_lit(f, b), at
		note_ask_paint(ed, at, f.paint_on, details = true)
		return
	}
	// Beside the text: done with it, unless there are words to lose.
	if len(strings.trim_space(field_str(p))) == 0 && p.marked_len == 0 do note_ask_cancel(ed)
}

@(private = "file")
note_ask_key :: proc(app: ^App_State, ed: ^Note_Editor_State, ev: Event) {
	f := &g_note_chat
	p := &f.prompt
	h := field_history_for(p, g_note_chat_seq)
	f.reveal = true
	if ev.kind != .Key_Down {
		f.focus = .Message
		if ev.kind == .Text do field_history_sync(h, app.elapsed_sec)
		_ = field_handle_event(p, ev)
		return
	}
	if p.marked_len > 0 && (ev.key == .Enter || ev.key == .Escape) do return // still composing
	#partial switch ev.key {
	case .Escape:
		note_ask_cancel(ed)
		return
	case .Tab:
		n := len(Note_Chat_Control)
		f.focus = Note_Chat_Control((int(f.focus) + ((ev.mods & MOD_SHIFT) != 0 ? n - 1 : 1)) % n)
		return
	case .Enter:
		if f.focus == .Agent || f.focus == .Project || f.focus == .Permission {
			note_pick_open(app, f.focus)
		} else if (ev.mods & (MOD_SHIFT | MOD_ALT)) != 0 {
			field_history_sync(h, app.elapsed_sec)
			_ = field_append_text(p, "\n", true)
		} else do _ = note_chat_send(app, ed)
		return
	}
	field_history_sync(h, app.elapsed_sec)
	if cmd := edit_cmd_from_key(ev.key, ev.mods); cmd != .None {
		_, _ = edit_field_apply(p, cmd, true, h, app.elapsed_sec)
		return
	}
	_ = field_handle_event(p, ev)
}

note_ask_cursor :: proc(ed: ^Note_Editor_State, vp: Rect, x, y: f32) -> Cursor_Kind {
	f := &g_note_chat
	if !rect_contains(vp, x, y) do return .Arrow
	if rect_contains(f.controls[.Send], x, y) do return .Pointer
	if rect_contains(f.clip, x, y) do return .IBeam
	for c in ([3]Note_Chat_Control{.Agent, .Project, .Permission}) do if rect_contains(f.controls[c], x, y) do return .Pointer
	if x < ed.content_x || x > ed.content_x + ed.content_w do return .Arrow
	if rect_contains(ed.title_r, x, y) do return .Pointer
	if at := note_block_at_y(ed, y); at >= 0 && ed.doc.blocks[at].id != f.block do return .Pointer
	return .Arrow
}

// ── Names rising from a word: the project, the permissions ──────────────────
// The composer's permission control does the same (approvals_ui.odin). The one in use stays where it is,
// under the pointer, and the others stand above it, or below where there is more room.

Note_Pick_Row :: struct {
	name, note: string, // owned
	perm:       Perm_Mode,
	path:       string, // the project's; owned
}

Note_Pick :: struct {
	sheet:   Rect, // the window's, this frame
	what:    Note_Chat_Control, // Message = closed
	shown:   Note_Chat_Control, // still fading out
	rows:    [dynamic]Note_Pick_Row, // the one in use first
	trigger: Rect,
	down:    bool,
	vis:     int, // rows there is room for
	first:   int, // the lowest one shown after the first
	hl:      int,
	open:    Spring,
	glow:    Spring,
	fly:     Spring, // 1 → 0: the name just taken, on its way to the word
	fly_k:   int,
	flying:  bool,
	at:      [2]f32,
	pressed: [2]f32,
	carry:   bool, // the press that opened it is still down
	find:    [24]u8, // letters typed one after another
	find_n:  int,
	find_t:  f64,
}
g_note_pick: Note_Pick

note_pick_flies :: proc(c: Note_Chat_Control) -> bool {return g_note_pick.flying && g_note_pick.shown == c}

@(private = "file")
note_pick_clear :: proc(u: ^Note_Pick) {
	for r in u.rows {
		delete(r.name)
		delete(r.note)
		delete(r.path)
	}
	clear(&u.rows)
}

// The pane the note is in: the names have all of it.
@(private = "file")
note_pick_pane :: proc(app: ^App_State) -> Rect {
	if si := split_active_index(app); si >= 0 do return app.split_vis.pane_rects[app.splits[si].focused]
	return g_note_pick.sheet
}

// What the model picker stands on while it is the note's (model_line.odin).
note_pick_place :: proc(app: ^App_State, width, height: f32) -> (trigger, room, drawn: Rect) {
	room = note_pick_pane(app)
	return g_note_chat.controls[.Agent], room, split_active_index(app) >= 0 ? room : sheet_drawn_rect(room, width, height)
}

note_pick_open :: proc(app: ^App_State, c: Note_Chat_Control, x: f32 = LAYER_AWAY, y: f32 = LAYER_AWAY, pressed := false) {
	f, u := &g_note_chat, &g_note_pick
	if c == .Agent {
		model_line_open(x, y, pressed, side = true, note = true)
		if behavior_open_overlay(&app.beh, Overlay_Layer{id = ID_MODE_MENU, kind = .Dropdown, bounds = model_line_bounds(f.controls[.Agent], note_pick_pane(app)), trigger_bounds = f.controls[.Agent], roving_count = 1}) do trigger_overlay_entrance(app)
		return
	}
	note_pick_clear(u)
	#partial switch c {
	case .Permission:
		prov := model_spec_by_id(note_chat_model()).provider
		add :: proc(u: ^Note_Pick, m: Perm_Mode) {
			append(&u.rows, Note_Pick_Row{name = strings.clone(perm_mode_label(m)), note = strings.clone(perm_mode_description(m)), perm = m})
		}
		add(u, f.perm)
		for m in PERM_MENU_MODES do if m != f.perm && perm_mode_supported(prov, m) do add(u, m)
	case .Project:
		home := os.get_env("HOME", context.temp_allocator)
		for pass in 0 ..< 2 do for &g in app.client.state.groups {
			if !path_abs(g.path) || (g.path == f.cwd) != (pass == 0) do continue
			buf: [512]u8
			append(&u.rows, Note_Pick_Row{name = strings.clone(note_project_name(app, g.path)), note = strings.clone(history_home_relative(g.path, home, buf[:])), path = strings.clone(g.path)})
		}
		if len(u.rows) == 0 {
			note_chat_notice(.No_Project)
			return
		}
	case: return
	}
	u.what, u.shown, u.trigger = c, c, f.controls[c]
	u.hl, u.first, u.fly_k, u.flying, u.find_n = 0, 0, 0, false, 0
	u.open, u.glow = {}, {}
	u.at, u.pressed, u.carry = {x, y}, {x, y}, pressed
	pane := note_pick_pane(app)
	cy := u.trigger.y + u.trigger.h * 0.5
	above := int((cy + MLN_ROW * 0.5 - pane.y - 12) / MLN_ROW)
	below := int((pane.y + pane.h - 12 - cy + MLN_ROW * 0.5) / MLN_ROW)
	n := len(u.rows)
	u.down = above < min(n, 6) && below > above
	u.vis = clamp(min(n, MLN_ROWS_MAX), 1, max(2, u.down ? below : above))
}

// The note has gone from the front, or the asking is over.
note_pick_drop :: proc() {
	u := &g_note_pick
	u.what, u.shown, u.flying, u.open = .Message, .Message, false, {}
	if !g_mln.note do return
	if top, has := behavior_top_overlay(&g_app.beh); has && top.id == ID_MODE_MENU do behavior_dismiss_top(&g_app.beh)
	g_mln.side, g_mln.note, g_mln.shown, g_mln.open, g_mln.fly = false, false, false, {}, {}
}

note_pick_is_open :: proc() -> bool {return g_note_pick.what != .Message}

// Row `k`, {} = scrolled away. The first always stands on the word.
note_pick_row :: proc(k: int) -> Rect {
	u := &g_note_pick
	at := k
	if k > 0 {
		at = k - u.first
		if at < 1 || at >= u.vis do return {}
	}
	pane := u.sheet
	if si := split_active_index(&g_app); si >= 0 do pane = note_pick_pane(&g_app)
	return Rect{u.trigger.x, u.trigger.y + (u.trigger.h - MLN_ROW) * 0.5 + (u.down ? MLN_ROW : -MLN_ROW) * f32(at), pane.x + pane.w - 16 - u.trigger.x, MLN_ROW}
}

@(private = "file")
note_pick_at :: proc(x, y: f32) -> int {
	for _, k in g_note_pick.rows do if rect_contains(note_pick_row(k), x, y) do return k
	return -1
}

@(private = "file")
note_pick_take :: proc(app: ^App_State, k: int) {
	f, u := &g_note_chat, &g_note_pick
	if k < 0 || k >= len(u.rows) do return
	row := &u.rows[k]
	if u.what == .Permission {
		f.perm_picked ||= f.perm != row.perm
		f.perm = row.perm
	} else do note_chat_project_take(app, row.path)
	u.what = .Message
	if k > 0 && !g_marks_still do u.fly_k, u.fly, u.flying = k, {value = 1}, true
}

@(private = "file")
note_pick_highlight :: proc(k: int) {
	u := &g_note_pick
	u.hl = clamp(k, 0, len(u.rows) - 1)
	if u.hl > 0 do u.first = clamp(u.first, u.hl - u.vis + 1, u.hl - 1)
	else do u.first = 0
	u.glow = spring_init(f32(u.hl)) // a key's step is there at once
}

// While the names are up they have the window.
note_chat_event :: proc(app: ^App_State, ev: Event) -> bool {
	u := &g_note_pick
	#partial switch ev.kind {
	case .Mouse_Up:
		app.mouse_down = false
		carry := u.carry && math.hypot(ev.x - u.pressed.x, ev.y - u.pressed.y) >= MLN_SEED
		u.carry = false
		if k := note_pick_at(ev.x, ev.y); carry && k > 0 do note_pick_take(app, k)
	case .Mouse_Down, .Right_Mouse_Down:
		if k := note_pick_at(ev.x, ev.y); k >= 0 && ev.kind == .Mouse_Down do note_pick_take(app, k)
		else do u.what = .Message
	case .Scroll:
		most := len(u.rows) - u.vis
		if most > 0 && abs(ev.dy) >= 1 do u.first = clamp(u.first + ((ev.dy > 0) != u.down ? 1 : -1), 0, most)
	case .Key_Down:
		#partial switch ev.key {
		case .Escape: u.what = .Message
		case .Up:     note_pick_highlight(u.hl + (u.down ? -1 : 1))
		case .Down:   note_pick_highlight(u.hl + (u.down ? 1 : -1))
		case .Enter:  note_pick_take(app, u.hl)
		}
	case .Text:
		e := ev
		if app.elapsed_sec - u.find_t > 1 do u.find_n = 0
		u.find_t = app.elapsed_sec
		n := min(int(e.text_len), len(u.find) - u.find_n)
		copy(u.find[u.find_n:], e.text[:n])
		u.find_n += n
		typed := string(u.find[:u.find_n])
		for r, k in u.rows do if len(r.name) >= len(typed) && strings.equal_fold(r.name[:len(typed)], typed) {
			note_pick_highlight(k)
			break
		}
	}
	return true
}

note_chat_cursor :: proc(x, y: f32) -> Cursor_Kind {
	return note_pick_at(x, y) >= 0 ? .Pointer : .Arrow
}

// Drawn over the window's content; also while it fades out after closing.
note_chat_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, vw, vh, mx, my, dt: f32) -> (anim: bool) {
	u := &g_note_pick
	if u.shown == .Message do return
	open := u.what != .Message
	fresh := u.open.value == 0
	u.open.target = open ? 1 : 0
	anim = spring_step(&u.open, dt, open ? MLN_OPEN_S : MLN_CLOSE_S)
	if u.flying {
		u.flying = spring_step(&u.fly, dt, MLN_FLY_S, 0, 0.004)
		anim = true
	}
	if !open && u.open.value < 0.01 && !u.flying {
		u.shown, u.open, u.fly_k = .Message, {}, 0
		note_pick_clear(u)
		return
	}
	o := clamp(u.open.value, 0, 1)
	pane := note_pick_pane(app)
	t := u.trigger
	x, right := t.x + PERM_LABEL_X, pane.x + pane.w - 16
	if open && !fresh && (mx != u.at.x || my != u.at.y) do if k := note_pick_at(mx, my); k >= 0 do u.hl = k
	u.at = {mx, my}
	composer_row_cover(dl, Rect{t.x, t.y, max(0, right + 4 - t.x), t.h}, min(1, o * 4), th)
	composer_blur_veil(dl, split_active_index(app) >= 0 ? pane : sheet_drawn_rect(pane, vw, vh), o, th)
	u.glow.target = f32(u.hl)
	if fresh || g_marks_still do u.glow.value, u.glow.vel = u.glow.target, 0
	anim |= spring_step(&u.glow, dt, MLN_GLOW_S)

	wide: f32 = 0
	for r in u.rows do wide = max(wide, min(measure_text(r.name, MLN_PT, .Regular), 220))
	note_x := x + wide + 22
	notes := right - note_x >= 120
	rise := g_marks_still || u.fly_k > 0 ? 0 : (1 - o) * (u.down ? -6 : 6)
	foot_th := skin_footer_theme(th, t)
	p_th := blades_panel_theme(th)
	for row, k in u.rows {
		th := k == 0 ? &foot_th : &p_th
		r := note_pick_row(k)
		if r.w <= 0 do continue
		lit := mln_lit(u.glow.value, k)
		start := dl.count
		if !open && k == u.fly_k && k > 0 {
			r.y = t.y + (t.h - MLN_ROW) * 0.5 + (r.y - t.y - (t.h - MLN_ROW) * 0.5) * u.fly.value
			draw_text_ellipsized(dl, row.name, x, r, max(t.w - PERM_LABEL_X, wide * u.fly.value), MLN_PT, mln_mix(th.text_secondary, th.text, u.fly.value), .Regular)
		} else {
			if k > 0 do r.y += rise
			draw_text_ellipsized(dl, row.name, x, r, notes ? wide : right - x, MLN_PT, mln_mix(th.text_secondary, th.text, lit), .Regular)
			mln_fade(dl, start, k == 0 && open ? 1 : o, 0)
		}
		if !notes do continue
		start = dl.count
		draw_text_ellipsized(dl, row.note, note_x, r, right - note_x, MLN_PT, mln_mix(th.text_muted, th.text_secondary, lit), .Regular)
		mln_fade(dl, start, o, 0)
	}
	return
}
