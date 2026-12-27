package diri

import "core:strings"

// ── Into an agent's chat and back ────────────────────────────────────────────
//
// Opening an agent by its name goes closer: the chat you were in grows past you about the name, the
// agent's own chat comes up from behind it, and the name goes to the header, where it is the title.
// Going back up runs the other way and lands where you were reading. The composer does not move. The
// chat that leaves is a copy of what its last frame drew, so nothing is laid out twice.
//
// A subagent has no chat of its own. It opens the same way, as a page over this one (fam_page_*).

FAM_ZOOM_S :: f32(0.26)
FAM_ZOOM_IN :: f32(0.92) // how far off the chat that comes starts
FAM_ZOOM_OUT :: f32(1.10) // and how far past you the one that leaves gets

Fam_Zoom :: struct {
	want:    bool, // asked for: the next frame keeps a copy of the chat, the one after shows the other
	ready:   bool,
	on:      bool,
	dir:     int, // 1 into it, -1 back up
	to:      [128]u8, // the session to show
	to_len:  int,
	page:    bool, // it is this chat's subagent page that comes or goes
	p:       Spring,
	at:      [2]f32, // what it grows about
	name_r:  Rect, // the name that was taken, 0 = none
	name_pt: f32,
	name:    [128]u8,
	name_len: int,
	ghost:   [dynamic]Quad,
	pinch:   f32,
}

g_fam_zoom: Fam_Zoom

Fam_Page :: struct {
	open:   bool,
	thread: u64,
	mi, ri: int,
	scroll: Scroll_Area,
	back_r, title_r: Rect,
	vp:     Rect,
}

g_fam_page: Fam_Page

// The start of a frame, before anything is laid out.
fam_frame_start :: proc(app: ^App_State) {
	fam_memo_reset()
	z := &g_fam_zoom
	if !z.ready do return
	z.ready = false
	if !z.page {
		ai := find_agent_idx_by_id(app, string(z.to[:z.to_len]))
		if ai < 0 {
			z.on = false
			clear(&z.ghost)
			return
		}
		fam_select(app, ai)
	} else {
		g_fam_page.open = z.dir > 0
	}
	z.on = true
	z.p = {target = 1}
}

fam_memo_reset :: proc() {
	g_fam.pad_for = 0
	g_fam.frame += 1
}

@(private = "file")
fam_select :: proc(app: ^App_State, ai: int) {
	g_fam_page.open = false
	g_fam.open = false
	select_agent(app, ai)
}

@(private = "file")
fam_zoom_begin :: proc(app: ^App_State, dir: int, r: Rect, pt: f32, name: string) -> bool {
	z := &g_fam_zoom
	z.want, z.ready, z.on = false, false, false
	if fam_still() || canvas_is_open() || split_active_index(app) >= 0 || app.active_agent < 0 do return false
	z.want = true
	z.dir = dir
	z.name_r, z.name_pt = r, pt
	z.name_len = copy(z.name[:], name)
	z.at = {r.x + r.w * 0.5, r.y + r.h * 0.5}
	return true
}

// Shows session `ai`. `r` is where its name was pressed; `dir` -1 goes back up.
fam_zoom_to :: proc(app: ^App_State, ai, dir: int, r: Rect = {}, pt: f32 = 0) {
	if ai < 0 || ai >= app.agent_count || ai == app.active_agent do return
	if row_kind(&app.agents[ai]) != .Chat || !fam_zoom_begin(app, dir, r, pt, agent_title(&app.agents[ai], app.locale)) {
		fam_select(app, ai)
		return
	}
	z := &g_fam_zoom
	z.page = false
	z.to_len = copy(z.to[:], agent_id(&app.agents[ai]))
}

// The session this one works for, -1 = none.
fam_up_of :: proc(app: ^App_State, ai: int) -> int {
	if ai < 0 || ai >= app.agent_count do return -1
	a := &app.agents[ai]
	if a.parent_id_len == 0 do return -1
	return find_agent_idx_by_id(app, string(a.parent_id_buf[:a.parent_id_len]))
}

// Back up one step: out of a subagent's page, or from an agent's chat to the one that sent it.
// False: this is the top.
fam_zoom_out :: proc(app: ^App_State) -> bool {
	if split_active_index(app) >= 0 || canvas_is_open() do return false
	if fam_page_on(app) {
		fam_page_close(app)
		return true
	}
	p := fam_up_of(app, app.active_agent)
	if p < 0 do return false
	fam_zoom_to(app, p, -1)
	return true
}

// Pinching out in an agent's chat (canvas.odin): one pinch is one step.
fam_zoom_pinch :: proc(app: ^App_State, ev: Event) -> bool {
	z := &g_fam_zoom
	phase := i32(ev.key)
	if phase & CANVAS_MAG_SMART != 0 do return fam_zoom_out(app)
	if phase & CANVAS_MAG_BEGAN != 0 do z.pinch = 0
	if z.pinch < -50 { // this pinch had its step; its tail must not go on to the canvas
		if phase & CANVAS_MAG_ENDED != 0 do z.pinch = 0
		return true
	}
	if split_active_index(app) >= 0 || (!fam_page_on(app) && fam_up_of(app, app.active_agent) < 0) do return false
	z.pinch += ev.dx
	if z.pinch < -0.08 && fam_zoom_out(app) do z.pinch = -100
	if phase & CANVAS_MAG_ENDED != 0 do z.pinch = 0
	return true
}

@(private = "file")
fam_scale_quad :: proc(q: ^Quad, at: [2]f32, s, a: f32, vp: Rect) {
	q.x, q.y = at.x + (q.x - at.x) * s, at.y + (q.y - at.y) * s
	q.w *= s
	q.h *= s
	q.corner_radius *= s
	q.shadow_blur *= s
	q.a *= a
	if q.kind < 21.5 || q.kind > 22.5 do q.border_a *= a // on a line piece it is a coordinate
	c := vp
	if q.clip_w > 0 && q.clip_h > 0 do c = rect_intersect(Rect{at.x + (q.clip_x - at.x) * s, at.y + (q.clip_y - at.y) * s, q.clip_w * s, q.clip_h * s}, vp)
	if c.w <= 0 || c.h <= 0 {
		q.a, q.border_a = 0, q.kind < 21.5 || q.kind > 22.5 ? 0 : q.border_a
		return
	}
	q.clip_x, q.clip_y, q.clip_w, q.clip_h = c.x, c.y, c.w, c.h
}

// Right after the chat is drawn (quads q0..): keeps the copy, or moves both chats.
fam_zoom_draw :: proc(dl: ^Draw_List, q0: i32, vp: Rect, dt: f32) -> (anim: bool) {
	z := &g_fam_zoom
	if z.want {
		z.want = false
		z.ready = true
		clear(&z.ghost)
		append(&z.ghost, ..dl.quads[q0:dl.count])
		if z.name_r.w <= 0 do z.at = {vp.x + vp.w * 0.5, vp.y + vp.h * 0.5}
		return true
	}
	if z.ready do return true
	if !z.on do return false
	anim = spring_step(&z.p, dt, FAM_ZOOM_S)
	p := clamp(z.p.value, 0, 1)
	if !anim {
		z.on = false
		clear(&z.ghost)
		return false
	}
	// Into: the one that comes starts small and far, the one that leaves grows past. Back: the other way.
	s_in, s_out := FAM_ZOOM_IN + (1 - FAM_ZOOM_IN) * p, 1 + (FAM_ZOOM_OUT - 1) * p
	if z.dir < 0 do s_in, s_out = FAM_ZOOM_OUT - (FAM_ZOOM_OUT - 1) * p, 1 - (1 - FAM_ZOOM_IN) * p
	a_in := clamp(p * 1.4 - 0.4, 0, 1)
	a_out := clamp(1 - p * 1.8, 0, 1)
	for i in q0 ..< dl.count do fam_scale_quad(&dl.quads[i], z.at, s_in, a_in, vp)
	if a_out > 0.01 do for g in z.ghost {
		q := g
		fam_scale_quad(&q, z.at, s_out, a_out, vp)
		if q.a > 0.003 || q.border_a > 0.003 do draw_push(dl, q)
	}
	return true
}

// After the header (quads q0..): the name on its way to being the title.
fam_zoom_title :: proc(dl: ^Draw_List, q0: i32, to: Rect, th: ^Theme) {
	z := &g_fam_zoom
	if !z.on || z.dir < 0 || z.name_r.w <= 0 || to.w <= 0 do return
	p := clamp(z.p.value, 0, 1)
	a := clamp(p * 5 - 4, 0, 1) // the title itself takes over at the very end
	for i in q0 ..< dl.count {
		dl.quads[i].a *= a
		dl.quads[i].border_a *= a
	}
	f := z.name_r
	e := 1 - (1 - p) * (1 - p)
	pt := z.name_pt + (13 - z.name_pt) * e
	r := Rect{f.x + (to.x - f.x) * e, f.y + (to.y - f.y) * e, max(f.w, to.w) + 20, f.h + (to.h - f.h) * e}
	col := skin_title_fg(th, skin_titlebar_fg(th, th.text))
	col[3] *= 1 - a
	draw_text_ellipsized(dl, string(z.name[:z.name_len]), r.x, r, r.w, pt, col, .Medium)
}

// ── A subagent's page ────────────────────────────────────────────────────────

fam_page_on :: proc(app: ^App_State) -> bool {
	g := &g_fam_page
	if !g.open do return false
	th := app_active_store_thread(app)
	if th == nil || fam_key(th.id) != g.thread || split_active_index(app) >= 0 do return false
	return fam_sub_row(th, Fam_Item{agent = -1, mi = g.mi, ri = g.ri}) != nil
}

fam_page_open :: proc(app: ^App_State, mi, ri: int, r: Rect, pt: f32) {
	th := app_active_store_thread(app)
	row := fam_sub_row(th, Fam_Item{agent = -1, mi = mi, ri = ri})
	if row == nil do return
	g := &g_fam_page
	g.thread, g.mi, g.ri, g.scroll = fam_key(th.id), mi, ri, {}
	if fam_zoom_begin(app, 1, r, pt, subagent_title(row)) do g_fam_zoom.page = true
	else do g.open = true
}

fam_page_close :: proc(app: ^App_State) {
	if fam_zoom_begin(app, -1, {}, 0, "") do g_fam_zoom.page = true
	else do g_fam_page.open = false
}

// Takes back what was drawn from quad `q0` on, with all that points at it by number: the marks Core
// Animation runs (it would hide whatever is drawn in their place) and the blurred strips.
fam_undraw :: proc(dl: ^Draw_List, q0: i32) {
	if dl.count <= q0 do return
	gone := make([]i32, int(dl.count - q0), context.temp_allocator)
	for &g in gone do g = -1
	ca_marks_moved(dl, q0, gone, {}, {}, 1) // ca_marks.odin
	dl.count = q0
	composer_blur_undraw(q0) // composer_blur.odin
}

@(private = "file")
Fam_Step :: struct {
	label: string,
	meta:  Step_Meta,
}

// Steps in a row, as the chat shows its own: under a skin on the pile's cards (turn_open_draw), otherwise
// lines on the page.
@(private = "file")
fam_steps_draw :: proc(dl: ^Draw_List, steps: []Fam_Step, x, y, w: f32, vp: Rect, th: ^Theme) -> f32 {
	cards := theme_skin(th).chrome_material != .Flat
	b_th := blades_box_theme(th)
	row: f32 = cards ? TP_FOOT_H : 24
	tp_r := skin_surface_radius(th, 2, TP_R)
	quiet := mix_rgb(surface_color(th, 2), surface_color(th, 1), 0.22, 1)
	// From the last to the first: each card lies on the one after it.
	#reverse for s, i in steps {
		r := Rect{x, y + f32(i) * row, w, row}
		if r.y > vp.y + vp.h || r.y + r.h < vp.y do continue
		if cards {
			up := min(2 * tp_r, r.y - y)
			draw_rect(dl, Rect{x - TP_OUT, r.y - up, w + 2 * TP_OUT, row + up}, quiet, tp_r, b_th.border, 1)
		}
		icon, bad := wl_step_icon(s.meta, s.label)
		draw_ui_icon(dl, icon, x + 6, r.y + row * 0.5, 11, bad ? sub_error_color(&b_th) : b_th.text_muted)
		draw_text_ellipsized(dl, s.label, x + 20, Rect{x + 20, r.y, w - 20, row}, w - 20, 13, b_th.text_secondary)
	}
	return f32(len(steps)) * row
}

// Over the chat's own quads, which are let go: what the subagent did and what it said.
fam_page_draw :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, q0: i32, vp: Rect, col_x, col_w: f32, th: ^Theme, mx, my: f32, blocked: bool, dt: f32) -> (anim: bool) {
	g := &g_fam_page
	if !fam_page_on(app) do return false
	p_th := blades_panel_theme(th) // skin_blades.odin
	th := &p_th
	fam_undraw(dl, q0)
	drawn_hits_forget(app) // nor can it be pressed
	r := fam_sub_row(live, Fam_Item{agent = -1, mi = g.mi, ri = g.ri})
	st := subagent_display_status(r, thread_subagents_live(live, g.mi))
	g.vp = vp
	sm := size_metrics(app.size_tier)
	x, w := col_x + app.reply_inset, col_w - app.reply_inset
	old := clip_push(dl, vp)
	old_fade := scroll_fade_push(dl, vp, scroll_shown(&g.scroll), g.scroll.content_h)
	y := vp.y + 18 - scroll_shown(&g.scroll)
	top := y
	// Its steps, with what it wrote between them.
	steps := make([dynamic]Fam_Step, 0, 16, context.temp_allocator) // one after another, nothing said between
	ni := 0
	for k in 0 ..= len(r.children) {
		for ; ni < len(r.notes) && r.notes[ni].at <= k; ni += 1 {
			n := r.notes[ni]
			if n.thinking {
				buf := make([]u8, 160, context.temp_allocator)
				append(&steps, Fam_Step{subagent_summary_line(n.text, buf), Step_Meta{kind = .Thinking}})
				continue
			}
			stepped := len(steps) > 0
			y += fam_steps_draw(dl, steps[:], x, y, w, vp, th)
			clear(&steps)
			if y > top do y += stepped ? 10 : 14
			y += words_layout_or_draw_metal(dl, n.text, false, x, y, w, sm, th, false, tr(app.locale, .Copy_Code), tr(app.locale, .Copied_Code), mx, my, blocked, nil, nil)
			y += 10
		}
		if k == len(r.children) do break
		append(&steps, Fam_Step{r.children[k], Step_Meta{kind = step_kind_guess(r.children[k])}})
	}
	y += fam_steps_draw(dl, steps[:], x, y, w, vp, th)
	if len(strings.trim_space(r.report)) > 0 {
		if y > top do y += 14
		y += words_layout_or_draw_metal(dl, r.report, false, x, y, w, sm, th, false, tr(app.locale, .Copy_Code), tr(app.locale, .Copied_Code), mx, my, blocked, nil, nil)
	} else if st != .Running {
		draw_text_centered_y(dl, tr(app.locale, st == .Failed ? Str_Id.Sub_Failed : .Sub_No_Result), x, Rect{x, y, w, 24}, 13.5, st == .Failed ? sub_error_color(th) : th.text_muted)
		y += 24
	} else if len(r.children) == 0 && len(r.notes) == 0 {
		draw_text_centered_y(dl, tr(app.locale, .Activity_Thinking), x, Rect{x, y, w, 24}, 13.5, th.text_muted)
		y += 24
	}
	dl.clip, dl.fade = old, old_fade
	was := g.scroll.content_h
	g.scroll.content_h = y - top + 18 + 24
	// A working one is read at its newest step, unless the person scrolled up.
	if st == .Running && (was == 0 || g.scroll.offset >= was - vp.h - 2) do g.scroll.offset = max(0, g.scroll.content_h - vp.h)
	scroll_area_clamp(&g.scroll, vp.h)
	anim = scroll_area_step(&g.scroll, vp.h, dt)
	if g.scroll.content_h > vp.h + 1 do anim |= draw_overlay_scrollbar(dl, vp, &g.scroll, mx, my, th, dt)
	if was == 0 && g.scroll.offset > 0 do anim = true
	return
}

// "Redesign Fennel / Compare colours across the app" in place of the chat's own header.
fam_page_header :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, q0: i32, x, right, y, h: f32, th: ^Theme, mx, my: f32, blocked: bool) -> (title_r: Rect) {
	g := &g_fam_page
	r := fam_sub_row(live, Fam_Item{agent = -1, mi = g.mi, ri = g.ri})
	if r == nil do return
	fam_undraw(dl, q0)
	room := max(60, right - x)
	parent := agent_title(&app.agents[app.active_agent], app.locale)
	pw := min(measure_text(parent, 13, .Regular), room * 0.45)
	box := Rect{x, y, pw + 2, h}
	g.back_r = Rect{x - 6, y + (h - 28) * 0.5, pw + 12, 28}
	hov := !blocked && rect_contains(g.back_r, mx, my)
	if hov do draw_rect(dl, g.back_r, th.hover_fill, 7)
	ink := skin_titlebar_fg(th, th.text) // as breadcrumb.odin's
	dark_bar := skin_toolbar_has_dark_bg(th)
	draw_text_ellipsized(dl, parent, x, box, pw + 2, 13, hov || dark_bar ? ink : th.text_secondary, .Regular)
	tx := x + pw + 10
	draw_text_centered_y(dl, "/", tx, Rect{tx, y, 10, h}, 13, dark_bar ? ink : th.text_muted, .Regular)
	tx += 14
	title := subagent_title(r)
	style := bc_style(.Current)
	tw := min(measure_text(title, 13, style), max(0, right - tx))
	title_r = Rect{tx, y + (h - 28) * 0.5, tw + 2, 28}
	g.title_r = title_r
	bc_draw_title(dl, title, tx, title_r, tw + 2, 13, style, th) // breadcrumb.odin
	return
}

fam_page_press :: proc(app: ^App_State, x, y: f32) -> bool {
	g := &g_fam_page
	if !fam_page_on(app) do return false
	if rect_contains(g.title_r, x, y) do return true // not the chat's own title, which is not drawn
	if scroll_area_pointer_down(&g.scroll, g.vp, x, y) do return true
	if !rect_contains(g.back_r, x, y) do return false
	fam_page_close(app)
	return true
}

fam_page_wheel :: proc(app: ^App_State, x, y, dy: f32, phase: i32) -> bool {
	g := &g_fam_page
	if !fam_page_on(app) || !rect_contains(g.vp, x, y) do return false
	scroll_area_wheel(&g.scroll, dy, g.vp.h, phase)
	return true
}

// Esc leaves the page, before it would stop the turn.
fam_page_escape :: proc(app: ^App_State) -> bool {
	if !fam_page_on(app) do return false
	fam_page_close(app)
	return true
}

// ── What is sent to an agent from the chat above it ─────────────────────────

daemon_client_fam_send :: proc(c: ^Daemon_Client, parent, child, prompt: string, atts: []string) -> bool {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"family_send","parent_session_id":`)
	json_write_str(&sb, parent)
	strings.write_string(&sb, `,"child_session_id":`)
	json_write_str(&sb, child)
	strings.write_string(&sb, `,"prompt":`)
	json_write_str(&sb, prompt)
	if len(atts) > 0 {
		strings.write_string(&sb, `,"attachments":[`)
		for a, i in atts {
			if i > 0 do strings.write_byte(&sb, ',')
			json_write_str(&sb, a)
		}
		strings.write_byte(&sb, ']')
	}
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

// A stopped agent goes on with what it was given, for the agent that gave it.
fam_continue :: proc(app: ^App_State, ai: int) {
	id := agent_id(&app.agents[ai])
	if !daemon_client_connected(&app.client) do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"family_continue","child_session_id":`)
	json_write_str(&sb, id)
	strings.write_byte(&sb, '}')
	if !daemon_client_write_line(&app.client, strings.to_string(sb)) do return
	app.agents[ai].turn = .Working
}

// Sends the composer's text to the agent it is addressed to. False: it is for this chat's own.
fam_submit :: proc(app: ^App_State, prompt: string) -> bool {
	ai := fam_to(app)
	live := app_active_store_thread(app)
	if ai < 0 || live == nil || !daemon_client_connected(&app.client) do return false
	if !daemon_client_fam_send(&app.client, live.id, agent_id(&app.agents[ai]), prompt, app.composer_attachments[:]) do return false
	chat_follow_on_send(app, live.id, len(live.messages))
	g_fam.to_len = 0
	composer_clear_attachments(app)
	field_clear(&app.composer_field)
	mention_popup_close(&app.mention_popup)
	app.beh.focused_id = ID_COMPOSER_INPUT
	return true
}

fam_placeholder :: proc(app: ^App_State) -> (string, bool) {
	if ai := fam_to(app); ai >= 0 do return fam_fmt(tr(app.locale, .Fam_Message_To), agent_title(&app.agents[ai], app.locale)), true
	if fam_page_on(app) do return fam_fmt(tr(app.locale, .Fam_Message_To), agent_title(&app.agents[app.active_agent], app.locale)), true
	return "", false
}
