package diri

import "core:strings"

// ── The composer @ picker: agents and project files, one list with a section per kind ──

MENTION_PICKER_ROWS :: 8
MENTION_AGENTS_WITH_FILES :: 4 // agents kept when files also match, so both sections show

mention_candidate_file_handle :: proc(c: ^Mention_Candidate) -> string {
	return strings.concatenate({"@", string(c.path_buf[:c.path_len])}, context.temp_allocator)
}

// Appends ranked project files matching `query` after the `n_agents` agent candidates in
// `out`. Files need a typed query; a bare "@" lists agents only.
mention_add_file_candidates :: proc(query, root: string, out: []Mention_Candidate, n_agents: int) -> int {
	q := strings.trim_space(query)
	if len(q) == 0 || len(root) == 0 do return n_agents
	files := mention_project_files(root)
	if len(files) == 0 do return n_agents
	Hit :: struct { idx, score: int }
	best: [MAX_MENTION_CANDIDATES]Hit
	nb := 0
	for p, i in files {
		if len(p) > 239 do continue
		base := p
		if sl := strings.last_index_byte(p, '/'); sl >= 0 do base = p[sl + 1:]
		sc := -1
		if s1, ok := folder_fuzzy(q, base); ok do sc = s1 * 2
		if s2, ok := folder_fuzzy(q, p, nil, strings.index_byte(q, '/') >= 0); ok do sc = max(sc, s2)
		if sc < 0 do continue
		// keep the top hits, best first
		pos := nb
		for pos > 0 && best[pos - 1].score < sc do pos -= 1
		if pos >= len(best) do continue
		if nb < len(best) do nb += 1
		for k := nb - 1; k > pos; k -= 1 do best[k] = best[k - 1]
		best[pos] = Hit{i, sc}
	}
	if nb == 0 do return n_agents
	n := min(n_agents, MENTION_AGENTS_WITH_FILES)
	for k in 0 ..< nb {
		if n >= len(out) do break
		p := files[best[k].idx]
		c := &out[n]
		c^ = Mention_Candidate{is_file = true, score = best[k].score}
		c.path_len = min(len(p), len(c.path_buf))
		copy(c.path_buf[:c.path_len], p[:c.path_len])
		n += 1
	}
	return n
}

// Draws the picker above `anchor_r`. Returns a clicked candidate index (-1) and whether its
// open spring is still moving.
draw_mention_autocomplete_popup :: proc(
	dl: ^Draw_List,
	st: ^Mention_Popup_State,
	anchor_r: Rect,
	th: ^Theme,
	mx, my, dt: f32,
	mouse_released: bool = false,
) -> (clicked_idx: int, anim: bool) {
	clicked_idx = -1
	st.open_sp.target = (st.open && st.candidate_count > 0) ? 1.0 : 0.0
	anim = spring_step(&st.open_sp, dt, 0.14)
	alpha := clamp(st.open_sp.value, 0.0, 1.0)
	for i in 0 ..< MENTION_POPUP_MAX do st.item_rects[i] = {}
	if alpha < 0.02 || st.candidate_count <= 0 {
		st.popup_rect = {}
		return -1, anim
	}

	n_agents := 0
	for i in 0 ..< st.candidate_count do if !st.candidates[i].is_file do n_agents += 1
	both := n_agents > 0 && n_agents < st.candidate_count
	first := clamp(st.selected - (MENTION_PICKER_ROWS - 1), 0, max(0, st.candidate_count - MENTION_PICKER_ROWS))
	last := min(st.candidate_count, first + MENTION_PICKER_ROWS)

	row_h: f32 = 32.0
	hdr_h: f32 = 24.0
	pad: f32 = 6.0
	content_h: f32 = 0
	for i in first ..< last {
		if both && (i == first || st.candidates[i].is_file != st.candidates[i - 1].is_file) do content_h += hdr_h
		content_h += row_h
	}
	pop_w := clamp(anchor_r.w * 0.6, 260.0, 380.0)
	if st.candidates[0].is_command do pop_w = clamp(anchor_r.w * 0.8, 300.0, 560.0) // room for the descriptions
	pop_h := content_h + pad * 2.0
	pop_r := Rect{anchor_r.x + 8.0, anchor_r.y - pop_h - 8.0, pop_w, pop_h}
	sr := rect_scale_center(pop_r, 0.96 + 0.04 * alpha)
	st.popup_rect = sr

	sh_a := (th.dark ? f32(0.46) : f32(0.12)) * alpha
	draw_shadow(dl, sr, 12.0, 22.0, 8.0, Color{0, 0, 0, sh_a})
	bg := surface_color(th, 4); bg[3] *= alpha
	bdr := th.border_strong; bdr[3] *= alpha
	draw_rect(dl, sr, bg, 12.0, bdr, 1.0)
	old := clip_push(dl, sr)
	defer dl.clip = old

	// Rows (and section headers when both kinds are listed).
	hov_idx := -1
	y := sr.y + pad
	hcol := th.text_muted; hcol[3] *= alpha
	for i in first ..< last {
		c := &st.candidates[i]
		if both && (i == first || c.is_file != st.candidates[i - 1].is_file) {
			lbl := tr(g_app.locale, c.is_file ? .Mention_Files : .Mention_Agents)
			draw_text_centered_y(dl, lbl, sr.x + 14.0, Rect{sr.x, y + 2.0, sr.w, hdr_h}, 11.0, hcol, .Medium)
			y += hdr_h
		}
		ir := Rect{sr.x + pad, y, sr.w - pad * 2.0, row_h}
		st.item_rects[i] = ir
		if rect_contains(ir, mx, my) {
			hov_idx = i
			if mouse_released do clicked_idx = i
		}
		y += row_h
	}
	hi := hov_idx >= 0 ? hov_idx : st.selected
	if hi >= first && hi < last {
		fluid_hover_target(&st.hover, st.item_rects[hi], true)
	} else {
		fluid_hover_target(&st.hover, {}, false)
	}
	anim |= fluid_hover_step(&st.hover, dt)
	hc := th.active_fill; hc[3] *= alpha
	draw_fluid_hover(dl, &st.hover, hc, 8.0)

	tcol := th.text; tcol[3] *= alpha
	scol := th.text_muted; scol[3] *= alpha
	for i in first ..< last {
		c := &st.candidates[i]
		ir := st.item_rects[i]
		mid_y := ir.y + ir.h * 0.5
		if c.is_file {
			p := string(c.path_buf[:c.path_len])
			base, dir := p, ""
			if sl := strings.last_index_byte(p, '/'); sl >= 0 {
				base, dir = p[sl + 1:], p[:sl]
			}
			icol := th.text_secondary; icol[3] *= alpha
			draw_ui_icon(dl, .File_06, ir.x + 16.0, mid_y, 12.5, icol)
			bw := min(measure_text(base, 12.5, .Regular), ir.w - 40.0)
			draw_text_ellipsized(dl, base, ir.x + 30.0, ir, bw + 1.0, 12.5, tcol, .Regular)
			dx := ir.x + 30.0 + bw + 8.0
			if len(dir) > 0 && ir.x + ir.w - 8.0 - dx > 24.0 {
				draw_text_ellipsized(dl, dir, dx, ir, ir.x + ir.w - 8.0 - dx, 11.5, scol, .Regular)
			}
			continue
		}
		if c.is_command { // slash_menu.odin: "/name" and its one-line description
			name := mention_candidate_handle(c)
			nw := min(measure_text(name, 12.5, .Medium), ir.w * 0.6)
			draw_text_ellipsized(dl, name, ir.x + 10.0, ir, nw + 1.0, 12.5, tcol, .Medium)
			sub := mention_candidate_subtitle(c)
			sx := ir.x + 10.0 + nw + 10.0
			smax := max(0, (ir.x + ir.w - 10.0) - sx)
			if smax > 20.0 && len(sub) > 0 do draw_text_ellipsized(dl, sub, sx, ir, smax, 11.5, scol, .Regular)
			continue
		}
		lcol := agent_logo_tint(c.model.logo_id, th); lcol[3] *= alpha
		draw_agent_logo(dl, c.model.logo_id, ir.x + 16.0, mid_y, 13.5, lcol)
		handle := mention_candidate_handle(c)
		hw := draw_text_centered_y(dl, handle, ir.x + 30.0, ir, 12.5, tcol, .Medium)
		sub := mention_candidate_subtitle(c)
		sx := ir.x + 30.0 + hw + 8.0
		smax := max(0, (ir.x + ir.w - 8.0) - sx)
		if smax > 20.0 do draw_text_ellipsized(dl, sub, sx, ir, smax, 11.5, scol, .Regular)
	}
	return clicked_idx, anim
}
