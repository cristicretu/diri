package diri

import "core:hash"
import "core:math"
import "core:strings"

// ── The waiting line ─────────────────────────────────────────────────────────
//
// "Waiting for Pantry and Settings · 39m", plain text over the composer, on the composer's own text
// edge. Pressing it (or ↑ with nothing typed) blurs the chat and the names stand up above it, one line
// each with what that agent is doing; a press that goes on to a name takes it, like the permission
// menu. A name opens its chat. Typing while a name is lit writes to that agent instead. Stop is only
// there under the pointer.
//
// Nothing here asks for frames once it stands still, and nothing is worked out while a chat has no
// other agents.

FAM_LINE_H :: f32(28)
FAM_LINE_GAP :: f32(2)
FAM_INSET :: f32(17) // where the composer's text starts
FAM_PT :: f32(14)
FAM_ROW :: f32(34)
FAM_LABEL_H :: f32(28)
FAM_ROWS_MAX :: 64
FAM_STOP_ALL :: FAM_ROWS_MAX // what `hl` is on "Stop all"

// What one line stands for. The agents' order changes between frames: a session is found by its id.
Fam_Ref :: struct {
	key:    u64, // hash of the session's id, 0 = a subagent
	mi, ri: int,
	cmd:    bool, // a command: only there to read
	st:     Fam_State,
	r:      Rect, // the line
	name_r: Rect,
	stop_r: Rect, // zero: this one can't be stopped
}

Fam_Lines :: struct {
	frame:    u64,
	pad_for:  u64, // the pad worked out this frame, and for which chat
	pad:      f32,
	thread:   u64, // whose lines are open
	open:     bool,
	carry:    bool,
	fresh:    bool, // opened since the last frame
	sp:       Spring,
	glow:     Spring,
	hl:       int, // -1 none, else a row, or FAM_STOP_ALL
	at:       [2]f32,
	pressed:  [2]f32,
	line_box: Rect, // full width of the line over the composer
	line_r:   Rect,
	tail_r:   Rect, // "Settings has a question", after the sentence
	go_on_r:  Rect, // "Continue", after "You stopped ..."
	stop_r:   Rect, // "Stop", at the end of a line that names only commands
	stop_ai:  int,  // whose commands
	all_r:    Rect, // "Stop all"
	vp:       Rect,
	scroll:   Scroll_Area,
	rows:     [FAM_ROWS_MAX]Fam_Ref,
	row_n:    int,
	to_buf:   [128]u8, // the agent the composer writes to instead of this chat's own
	to_len:   int,
	to_from:  u64, // the chat that was said in
}

g_fam: Fam_Lines

fam_key :: proc(id: string) -> u64 {return hash.fnv64a(transmute([]u8)id) | 1}

fam_frame_begin :: proc() {
	g_fam.frame += 1
	g_fam.pad_for = 0
	g_fam.line_box, g_fam.line_r, g_fam.tail_r, g_fam.go_on_r, g_fam.stop_r = {}, {}, {}, {}, {}
	fam_doors_begin()
}

fam_still :: proc() -> bool {
	when ODIN_TEST do return false
	else do return diri_os_reduce_motion()
}

// The agent the composer writes to from this chat, -1: the chat's own.
fam_to :: proc(app: ^App_State) -> int {
	g := &g_fam
	if g.to_len == 0 do return -1
	th := app_active_store_thread(app)
	if th == nil || fam_key(th.id) != g.to_from do return -1
	ai := find_agent_idx_by_id(app, string(g.to_buf[:g.to_len]))
	if ai < 0 || app.agents[ai].archived do return -1
	return ai
}

fam_address :: proc(app: ^App_State, ai: int) {
	g := &g_fam
	th := app_active_store_thread(app)
	if th == nil || ai < 0 || ai >= app.agent_count || row_kind(&app.agents[ai]) != .Chat do return
	g.to_len = copy(g.to_buf[:], agent_id(&app.agents[ai]))
	g.to_from = fam_key(th.id)
	g.open = false
	app.beh.focused_id = ID_COMPOSER_INPUT
}

// "@" at the start of a message: the agents this chat sent come first, and picking one writes to it.
mention_add_family_candidates :: proc(app: ^App_State, query: string, out: []Mention_Candidate, count: int) -> int {
	n := count
	th := app_active_store_thread(app)
	if th == nil do return n
	q := strings.trim_space(query)
	for it in fam_items(app, th) {
		if n >= len(out) do break
		if it.agent < 0 || row_kind(&app.agents[it.agent]) != .Chat do continue
		if len(q) > 0 {
			if _, ok := folder_fuzzy(q, it.name); !ok do continue
		}
		p := Mention_Thread{family = true}
		p.id_len = copy(p.id_buf[:], agent_id(&app.agents[it.agent]))
		c := &out[n]
		c^ = Mention_Candidate{payload = p}
		c.handle_len = utf8_prefix_len(it.name, len(c.handle_buf))
		copy(c.handle_buf[:c.handle_len], it.name[:c.handle_len])
		note := fam_note(app, th, it)
		c.subtitle_len = utf8_prefix_len(note, len(c.subtitle_buf))
		copy(c.subtitle_buf[:c.subtitle_len], note[:c.subtitle_len])
		n += 1
	}
	return n
}

mention_in_family :: proc(family: []Mention_Candidate, c: ^Mention_Candidate) -> bool {
	t, ok := &c.payload.(Mention_Thread)
	if !ok do return false
	for &f in family do if ft, is := &f.payload.(Mention_Thread); is && string(ft.id_buf[:ft.id_len]) == string(t.id_buf[:t.id_len]) do return true
	return false
}

// The "@..." typed to find it goes; the rest of the message stays.
mention_address_family :: proc(f: ^Text_Field, st: ^Mention_Popup_State, id: string) -> bool {
	fam_address(&g_app, find_agent_idx_by_id(&g_app, id))
	cur := field_str(f)
	s0 := clamp(st.trigger_start, 0, len(cur))
	s1 := clamp(st.trigger_end, s0, len(cur))
	left := strings.concatenate({cur[:s0], strings.trim_left_space(cur[s1:])}, context.temp_allocator)
	f.len = copy(f.buf[:], left)
	f.cursor = s0
	f.cursor_active = true
	f.sel_anchor = -1
	f.marked_len = 0
	f.stick_bottom = true
	mention_popup_close(st)
	return true
}

// Room the line takes over the composer (0: nobody to wait for).
fam_line_pad :: proc(app: ^App_State, th: ^Store_Thread) -> f32 {
	if th == nil do return 0
	g := &g_fam
	key := fam_key(th.id)
	if g.pad_for == key do return g.pad
	g.pad_for, g.pad = key, 0
	if ep := msg_edit_pad(th); ep > 0 { // message_actions.odin: what the box is for comes first
		g.pad = ep
		return g.pad
	}
	if g.to_len > 0 && g.to_from == key && fam_to(app) >= 0 {
		g.pad = FAM_LINE_H + FAM_LINE_GAP
		return g.pad
	}
	if fam_page_on(app) do return 0 // the chat waits, not the subagent whose page this is
	c := fam_count(fam_items(app, th))
	asides, _ := fam_ask_asides(app, th)
	if c.sessions + c.subagents + c.commands + c.stopped + asides > 0 || claude_thread_has_self_schedule(th) do g.pad = FAM_LINE_H + FAM_LINE_GAP
	return g.pad
}

// One line of segments, cut at `w`. Returns where it ends.
@(private = "file")
fam_run :: proc(dl: ^Draw_List, segs: []Fam_Seg, x0: f32, box: Rect, w: f32, th: ^Theme, lit: f32) -> f32 {
	x := x0
	for s in segs {
		room := x0 + w - x
		if room < 8 do break
		sw := measure_text(s.text, FAM_PT, .Regular)
		col := s.bright ? mln_mix(mln_mix(th.text_secondary, th.text, 0.5), th.text, lit) : mln_mix(th.text_muted, th.text_secondary, lit)
		draw_text_ellipsized(dl, s.text, x, box, min(sw + 2, room), FAM_PT, col, .Regular)
		x += min(sw, room)
	}
	return x
}

@(private = "file")
fam_segs_w :: proc(segs: []Fam_Seg) -> (w: f32) {
	for s in segs do w += measure_text(s.text, FAM_PT, .Regular)
	return
}

// The sentence. `bottom` is where the composer's stack starts.
fam_line_draw :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, comp_r: Rect, bottom: f32, th: ^Theme, mx, my: f32, blocked: bool) {
	g := &g_fam
	if live == nil || fam_line_pad(app, live) <= 0 {
		g.open = false
		return
	}
	if msg_edit_pad(live) > 0 {
		g.open = false
		msg_edit_draw_notice(dl, comp_r, bottom, th, mx, my, blocked)
		return
	}
	p_th := blades_panel_theme(th) // skin_blades.odin: it stands on the panel itself
	th := &p_th
	box := Rect{comp_r.x + FAM_INSET, bottom - FAM_LINE_GAP - FAM_LINE_H, comp_r.w - FAM_INSET * 2, FAM_LINE_H}
	g.line_box = box
	if ai := fam_to(app); ai >= 0 {
		segs := make([dynamic]Fam_Seg, 0, 3, context.temp_allocator)
		pat := tr(app.locale, .Fam_To)
		i := strings.index(pat, "%s")
		if i > 0 do append(&segs, Fam_Seg{text = pat[:i]})
		append(&segs, Fam_Seg{text = agent_title(&app.agents[ai], app.locale), bright = true})
		if i >= 0 && i + 2 < len(pat) do append(&segs, Fam_Seg{text = pat[i + 2:]})
		end := fam_run(dl, segs[:], box.x, box, box.w - 24, th, 0)
		g.go_on_r = Rect{end + 4, box.y + 2, 24, 24}
		hov := !blocked && rect_contains(g.go_on_r, mx, my)
		draw_ui_icon(dl, .X_Close, g.go_on_r.x + 12, box.y + box.h * 0.5, 10.5, hov ? th.text : th.text_muted)
		return
	}
	items := fam_items(app, live)
	segs := fam_waiting(app, live, items)
	only_sched := false
	if len(segs) == 0 && claude_thread_has_self_schedule(live) {
		segs = claude_self_schedule_waiting_segs(live, app.locale)
		only_sched = len(segs) > 0
	}
	if app.mention_popup.open do return // the picker stands on it
	asides, who := fam_ask_asides(app, live)
	tail := ""
	if asides == 1 do tail = fam_fmt(tr(app.locale, .Fam_Has_Question), who)
	else if asides > 1 do tail = fam_fmt_n(tr(app.locale, .Fam_Questions), asides)
	tail_w := len(tail) > 0 ? min(measure_text(tail, FAM_PT, .Regular), box.w * (len(segs) > 0 ? 0.6 : 1)) : 0
	stopped, only_cmds := false, false
	if c := fam_count(items); c.sessions + c.subagents + c.commands == 0 && c.stopped > 0 do stopped = true
	else if c.commands > 0 && c.sessions + c.subagents == 0 && live.only_commands do only_cmds = true
	room := box.w
	// Commands or self-scheduled wakeups only: the agent is done, and Stop is here, not in the box.
	stop_t := tr(app.locale, .Fam_Stop)
	stop_w := measure_text(stop_t, FAM_PT, .Regular)
	if only_cmds || only_sched do room -= stop_w + 16
	if tail_w > 0 do room -= tail_w + 16
	go_on := tr(app.locale, .Fam_Continue)
	go_w := stopped ? measure_text(go_on, FAM_PT, .Regular) : 0
	if stopped do room -= go_w + 14
	for len(segs) > 1 && fam_segs_w(segs) > room && strings.has_prefix(segs[len(segs) - 1].text, " ·") do segs = segs[:len(segs) - 1] // no room: the time goes first
	w := min(fam_segs_w(segs), max(0, room))
	if !only_sched do g.line_r = Rect{box.x - 6, box.y, w + 12, box.h}
	hov := !blocked && !g.open && !only_sched && len(segs) > 0 && rect_contains(g.line_r, mx, my)
	x := box.x
	if len(segs) > 0 do x = fam_run(dl, segs, box.x, box, max(0, room), th, hov ? 1 : 0)
	if stopped {
		g.go_on_r = Rect{x + 8, box.y, go_w + 12, box.h}
		h := !blocked && rect_contains(g.go_on_r, mx, my)
		draw_text_centered_y(dl, go_on, x + 14, box, FAM_PT, h ? th.text : mln_mix(th.text_secondary, th.text, 0.5), .Regular)
		x += go_w + 14
	}
	if (only_cmds || only_sched) && !blocked && !g.open && my >= box.y && my < box.y + box.h && mx >= comp_r.x && mx < comp_r.x + comp_r.w {
		// Under the pointer only, like every Stop on these lines.
		right := box.x + box.w
		g.stop_r = Rect{right - stop_w - 10, box.y, stop_w + 14, box.h}
		g.stop_ai = find_agent_idx_by_id(app, live.id)
		h := rect_contains(g.stop_r, mx, my)
		draw_text_centered_y(dl, stop_t, right - stop_w, box, FAM_PT, h ? th.text : th.text_muted, .Regular)
	}
	if tail_w > 0 {
		if len(segs) > 0 do x += draw_text_centered_y(dl, " · ", x, box, FAM_PT, th.text_muted, .Regular)
		g.tail_r = Rect{x - 4, box.y, tail_w + 8, box.h}
		h := !blocked && rect_contains(g.tail_r, mx, my)
		col := skin_panel_tone(th, th.status_waiting)
		draw_text_ellipsized(dl, tail, x, g.tail_r, box.x + box.w - x, FAM_PT, h ? mln_mix(col, th.text, 0.35) : col, .Regular)
	}
}

// Its agent, or what it runs in this chat. -1 in both: it is gone.
@(private = "file")
fam_ref_agent :: proc(app: ^App_State, f: Fam_Ref) -> int {
	if f.key == 0 do return -1
	for ai in 0 ..< app.agent_count do if fam_key(agent_id(&app.agents[ai])) == f.key do return ai
	return -1
}

// The lines, over the blurred chat. `area` is the chat between the header and the composer's stack.
fam_lines_draw :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, sheet, area: Rect, comp_r: Rect, th: ^Theme, mx, my, dt: f32) -> (anim: bool) {
	p_th := blades_panel_theme(th) // skin_blades.odin
	th := &p_th
	g := &g_fam
	if live == nil || g.line_r.w <= 0 || g.thread != fam_key(live.id) do g.open = false
	if !g.open && g.sp.value < 0.01 {
		g.sp, g.carry, g.row_n = {}, false, 0
		return false
	}
	still := fam_still()
	fresh := g.fresh
	g.fresh = false
	g.sp.target = g.open ? 1 : 0
	if still do g.sp.value, g.sp.vel = g.sp.target, 0
	anim = spring_step(&g.sp, dt, g.open ? MLN_OPEN_S : MLN_CLOSE_S)
	o := clamp(g.sp.value, 0, 1)
	if live == nil do return
	items := fam_items(app, live)
	if len(items) > FAM_ROWS_MAX do items = items[:FAM_ROWS_MAX]
	if len(items) == 0 {
		g.open = false
		return
	}
	line := g.line_r
	if line.w <= 0 do line = Rect{comp_r.x + FAM_INSET - 6, area.y + area.h - FAM_LINE_H, 100, FAM_LINE_H}
	group_of :: proc(it: Fam_Item) -> int {return it.cmd ? 2 : it.agent >= 0 ? 0 : 1}
	in_group: [3]int
	for it in items do in_group[group_of(it)] += 1
	groups := 0
	for n in in_group do if n > 0 do groups += 1
	content := f32(len(items)) * FAM_ROW
	if groups > 1 do content += FAM_LABEL_H * f32(groups) + 8 * f32(groups - 1)
	top := area.y + 8
	vp := Rect{comp_r.x, max(top, line.y - content), comp_r.w, min(content, max(FAM_ROW, line.y - top))}
	g.vp = vp
	g.scroll.content_h = content
	if fresh do g.scroll.offset = max(0, content - vp.h)
	scroll_area_clamp(&g.scroll, vp.h)
	anim |= scroll_area_step(&g.scroll, vp.h, dt)
	off := scroll_shown(&g.scroll)

	x, right := comp_r.x + FAM_INSET, comp_r.x + comp_r.w
	wide: f32
	for it in items do wide = max(wide, measure_text(it.name, FAM_PT, .Regular))
	wide = min(wide, (right - x) * (right - x < 420 ? 0.45 : 0.5))
	note_x := x + wide + 24

	// Where each line stands, from the composer up.
	g.row_n = len(items)
	y := vp.y + content - off
	label_y: [3]f32
	for it, k in items {
		if k > 0 && group_of(it) != group_of(items[k - 1]) {
			label_y[group_of(items[k - 1])] = y - FAM_LABEL_H
			y -= FAM_LABEL_H + 8
		}
		y -= FAM_ROW
		g.rows[k] = Fam_Ref{mi = it.mi, ri = it.ri, cmd = it.cmd, st = it.st, r = Rect{comp_r.x, y, comp_r.w, FAM_ROW}}
		if it.agent >= 0 do g.rows[k].key = fam_key(agent_id(&app.agents[it.agent]))
	}
	label_y[group_of(items[len(items) - 1])] = y - FAM_LABEL_H

	inside := g.open && mx >= vp.x && mx < vp.x + vp.w && my >= vp.y && my < line.y + line.h
	if g.open && !fresh && (mx != g.at.x || my != g.at.y) && mx > LAYER_AWAY {
		g.hl = -1
		if inside && my < vp.y + vp.h do for k in 0 ..< g.row_n do if !g.rows[k].cmd && rect_contains(g.rows[k].r, mx, my) do g.hl = k
	}
	g.at = {mx, my}

	// The sentence steps aside: its names are above it now.
	composer_row_cover(dl, Rect{comp_r.x, line.y, comp_r.w, line.h}, min(1, o * 4), th)
	composer_blur_veil(dl, sheet, o, th, Rect{sheet.x, sheet.y, sheet.w, line.y + line.h - sheet.y}) // the header too: the chat runs on under it
	if g.hl >= 0 && g.hl < g.row_n {
		g.glow.target = f32(g.hl)
		if still || g.glow.value < -0.5 do g.glow.value, g.glow.vel = g.glow.target, 0
		anim |= spring_step(&g.glow, dt, MLN_GLOW_S)
	} else {
		g.glow = {value = -9, target = -9}
	}

	start := dl.count
	old_clip := clip_push(dl, Rect{vp.x, vp.y - 2, vp.w, vp.h + 4})
	old_fade := scroll_fade_push(dl, vp, off, content)
	for it, k in items {
		ref := &g.rows[k]
		r := ref.r
		if r.y + r.h < vp.y || r.y > vp.y + vp.h do continue
		lit := mln_lit(g.glow.value, k)
		rise := still ? 0 : (1 - o) * min(6 + f32(k) * 2, 18)
		r.y += rise
		base := it.st == .Working || it.st == .Asking ? f32(0.55) : 0
		col := mln_mix(th.text_secondary, th.text, max(lit, base))
		if it.st == .Done || it.st == .Stopped do col = mln_mix(th.text_muted, th.text, lit)
		stop := ""
		if it.agent >= 0 {
			if it.st == .Stopped do stop = tr(app.locale, .Fam_Continue)
			else if it.st == .Working || it.st == .Asking do stop = tr(app.locale, .Fam_Stop)
		}
		end := right
		if lit > 0.5 && len(stop) > 0 {
			sw := measure_text(stop, FAM_PT, .Regular)
			ref.stop_r = Rect{right - sw - 10, ref.r.y, sw + 14, ref.r.h}
			hs := rect_contains(ref.stop_r, mx, my)
			draw_text_centered_y(dl, stop, right - sw, r, FAM_PT, hs ? th.text : th.text_muted, .Regular)
			end = right - sw - 16
		}
		nw := min(measure_text(it.name, FAM_PT, .Regular), wide)
		ref.name_r = Rect{x, ref.r.y, nw + 2, ref.r.h}
		draw_text_ellipsized(dl, it.name, x, r, wide + 1, FAM_PT, col, .Regular)
		ncol := mln_mix(th.text_muted, th.text_secondary, lit)
		if it.st == .Asking do ncol = skin_panel_tone(th, th.status_waiting)
		else if it.st == .Failed do ncol = sub_error_color(th)
		if end - note_x > 40 do draw_text_ellipsized(dl, fam_note(app, live, it), note_x, r, end - note_x, FAM_PT, ncol, .Regular)
	}
	labels := [3]Str_Id{.Fam_Sessions, .Fam_Subagents, .Fam_Commands}
	if groups > 1 do for n, i in in_group do if n > 0 {
		draw_text_centered_y(dl, tr(app.locale, labels[i]), x, Rect{x, label_y[i], 200, FAM_LABEL_H}, 13, th.text_muted, .Regular)
	}
	dl.clip, dl.fade = old_clip, old_fade
	mln_fade(dl, start, o, 0)

	g.all_r = {}
	many := 0
	for it in items do if it.agent >= 0 && (it.st == .Working || it.st == .Asking) do many += 1
	if inside && many > 1 {
		t := tr(app.locale, .Fam_Stop_All)
		tw := measure_text(t, FAM_PT, .Regular)
		g.all_r = Rect{right - tw - 10, line.y, tw + 14, line.h}
		draw_text_centered_y(dl, t, right - tw, g.all_r, FAM_PT, rect_contains(g.all_r, mx, my) ? th.text : th.text_muted, .Regular)
	}
	if content > vp.h + 1 do anim |= draw_overlay_scrollbar(dl, vp, &g.scroll, mx, my, th, dt)
	return
}

// ── Input ────────────────────────────────────────────────────────────────────

fam_lines_open :: proc(app: ^App_State, x, y: f32, carry: bool) {
	g := &g_fam
	th := app_active_store_thread(app)
	if th == nil do return
	g.open, g.fresh, g.carry = true, true, carry
	g.hl = -1
	g.thread = fam_key(th.id)
	g.at, g.pressed = {x, y}, {x, y}
	g.glow = {value = -9, target = -9}
}

// A press on the line itself.
fam_line_press :: proc(app: ^App_State, x, y: f32) -> bool {
	g := &g_fam
	if g.stop_r.w > 0 && rect_contains(g.stop_r, x, y) {
		stop_session_at(app, g.stop_ai)
		g.stop_r = {}
		return true
	}
	if g.tail_r.w > 0 && rect_contains(g.tail_r, x, y) {
		fam_ask_bring_back(app)
		return true
	}
	if g.go_on_r.w > 0 && rect_contains(g.go_on_r, x, y) {
		if fam_to(app) >= 0 do g.to_len = 0
		else do fam_continue_all(app)
		return true
	}
	if g.line_r.w > 0 && !g.open && rect_contains(g.line_r, x, y) {
		fam_lines_open(app, x, y, true)
		return true
	}
	return false
}

@(private = "file")
fam_take :: proc(app: ^App_State, k: int) {
	g := &g_fam
	if k < 0 || k >= g.row_n || g.rows[k].cmd do return
	f := g.rows[k]
	g.open = false
	ai := fam_ref_agent(app, f)
	if f.key != 0 && ai < 0 do return
	fam_go(app, ai, f.mi, f.ri, f.name_r, FAM_PT)
}

@(private = "file")
fam_stop_press :: proc(app: ^App_State, f: Fam_Ref) {
	ai := fam_ref_agent(app, f)
	if ai < 0 do return
	if f.st == .Stopped do fam_continue(app, ai)
	else do stop_session_at(app, ai)
}

fam_continue_all :: proc(app: ^App_State) {
	for it in fam_items(app, app_active_store_thread(app)) do if it.agent >= 0 && it.st == .Stopped do fam_continue(app, it.agent)
}

// The open lines' pointer and typing (layers.odin). Keys come through fam_lines_key.
fam_lines_event :: proc(app: ^App_State, ev: Event) -> bool {
	g := &g_fam
	#partial switch ev.kind {
	case .Scroll:
		scroll_area_wheel(&g.scroll, ev.dy, g.vp.h, ev.phase)
		return true
	case .Magnify:
		return true
	case .Text, .IME_Marked:
		// Words go to the composer; with a name lit they are for that agent.
		if g.hl >= 0 && g.hl < g.row_n && ev.kind == .Text do fam_address(app, fam_ref_agent(app, g.rows[g.hl]))
		g.open = false
		return false
	case .Mouse_Up:
		carry := g.carry && math.hypot(ev.x - g.pressed.x, ev.y - g.pressed.y) >= MLN_SEED
		g.carry = false
		if carry do for k in 0 ..< g.row_n do if rect_contains(g.rows[k].r, ev.x, ev.y) && rect_contains(g.vp, ev.x, ev.y) {
			fam_take(app, k)
			break
		}
		return false
	case .Mouse_Down:
		app.mouse_x, app.mouse_y, app.mouse_down = ev.x, ev.y, true
		if g.all_r.w > 0 && rect_contains(g.all_r, ev.x, ev.y) {
			for f in g.rows[:g.row_n] do if f.key != 0 && (f.st == .Working || f.st == .Asking) do fam_stop_press(app, f)
			return true
		}
		if rect_contains(g.vp, ev.x, ev.y) do for k in 0 ..< g.row_n {
			f := g.rows[k]
			if !rect_contains(f.r, ev.x, ev.y) do continue
			if f.stop_r.w > 0 && rect_contains(f.stop_r, ev.x, ev.y) do fam_stop_press(app, f)
			else do fam_take(app, k)
			return true
		}
		g.open = false
		return true
	case .Right_Mouse_Down, .Middle_Click:
		g.open = false
		return true
	}
	return false
}

fam_lines_key :: proc(app: ^App_State, ev: Event) -> bool {
	g := &g_fam
	if !g.open do return false
	#partial switch ev.key {
	case .Escape:
		g.open = false
	case .Up, .Down:
		k := g.hl < 0 || g.hl >= g.row_n ? (ev.key == .Up ? 0 : -1) : g.hl + (ev.key == .Up ? 1 : -1)
		if k < 0 {
			g.open = false // down from the first is back to the composer
			return true
		}
		for k < g.row_n && g.rows[k].cmd do k += 1 // the commands are the last ones
		if k < g.row_n do g.hl = k
		if g.hl < 0 do return true
		g.glow = spring_init(f32(g.hl))
		if g.hl >= 0 {
			r := g.rows[g.hl].r
			if r.y < g.vp.y + 12 do g.scroll.offset -= g.vp.y + 12 - r.y
			if r.y + r.h > g.vp.y + g.vp.h do g.scroll.offset += r.y + r.h - g.vp.y - g.vp.h
			scroll_area_clamp(&g.scroll, g.vp.h)
		}
	case .Enter:
		if g.hl >= 0 do fam_take(app, g.hl)
		else do g.open = false
	case:
		return false
	}
	return true
}

// Keys in the composer: ↑ with nothing typed opens the lines, Backspace or Esc there takes back who
// it writes to.
fam_composer_key :: proc(app: ^App_State, ev: Event) -> bool {
	if ev.mods != 0 || app.beh.overlay_count > 0 do return false
	empty := app.composer_field.len == 0 && app.composer_field.marked_len == 0
	#partial switch ev.key {
	case .Up:
		if !empty || g_fam.line_r.w <= 0 || app.beh.focused_id != ID_COMPOSER_INPUT || fam_to(app) >= 0 do return false
		fam_lines_open(app, app.mouse_x, app.mouse_y, false)
		return true
	case .Escape, .Backspace:
		if !empty || fam_to(app) < 0 do return false
		g_fam.to_len = 0
		return true
	}
	return false
}

// Another chat is on screen: what the last one drew is not there to press.
fam_hits_forget :: proc() {
	g_fam.line_r, g_fam.tail_r, g_fam.go_on_r, g_fam.all_r, g_fam.stop_r = {}, {}, {}, {}, {}
	g_fam_ask.hit = {}
	g_fam_page.back_r, g_fam_page.title_r = {}, {}
	fam_doors_begin()
}
