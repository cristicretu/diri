package diri

import "core:strings"

// ── The composer @ picker: agents and project files, one list with a section per kind ──

MENTION_PICKER_ROWS :: 8
MENTION_AGENTS_WITH_FILES :: 4 // agents kept when files also match, so both sections show

mention_candidate_file_handle :: proc(c: ^Mention_Candidate) -> string {
	return strings.concatenate({"@", string(c.path_buf[:c.path_len])}, context.temp_allocator)
}

// Appends ranked project files matching `query` after `count` in `out`.
// Files need a typed query; a bare "@" lists agents/threads/projects only.
mention_add_file_candidates :: proc(query, root: string, out: []Mention_Candidate, count: int) -> int {
	q := strings.trim_space(query)
	if len(q) == 0 || len(root) == 0 || count >= len(out) do return count
	files := mention_project_files(root)
	if len(files) == 0 do return count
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
	if nb == 0 do return count
	n := count
	for k in 0 ..< nb {
		if n >= len(out) do break
		p := files[best[k].idx]
		c := &out[n]
		c^ = Mention_Candidate{kind = .File, is_file = true, score = best[k].score}
		c.path_len = min(len(p), len(c.path_buf))
		copy(c.path_buf[:c.path_len], p[:c.path_len])
		n += 1
	}
	return n
}

@(private = "file")
mention_kind_section_label :: proc(loc: Locale, kind: Mention_Candidate_Kind) -> string {
	switch kind {
	case .Agent:   return tr(loc, .Mention_Agents)
	case .Thread:  return tr(loc, .Mention_Threads)
	case .Project: return tr(loc, .Mention_Projects)
	case .File:    return tr(loc, .Mention_Files)
	case .PR:      return tr(loc, .Mention_PRs)
	case .Command: return ""
	}
	return ""
}

@(private = "file")
mention_candidate_eff_kind :: proc(c: ^Mention_Candidate) -> Mention_Candidate_Kind {
	if c.is_command do return .Command
	if c.is_file do return .File
	return c.kind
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

	first_kind := mention_candidate_eff_kind(&st.candidates[0])
	multi_kind := false
	for i in 1 ..< st.candidate_count {
		if mention_candidate_eff_kind(&st.candidates[i]) != first_kind {
			multi_kind = true
			break
		}
	}
	first := clamp(st.selected - (MENTION_PICKER_ROWS - 1), 0, max(0, st.candidate_count - MENTION_PICKER_ROWS))
	last := min(st.candidate_count, first + MENTION_PICKER_ROWS)

	row_h: f32 = 32.0
	hdr_h: f32 = 24.0
	pad: f32 = 6.0
	content_h: f32 = 0
	for i in first ..< last {
		k := mention_candidate_eff_kind(&st.candidates[i])
		if multi_kind && (i == first || k != mention_candidate_eff_kind(&st.candidates[i - 1])) do content_h += hdr_h
		content_h += row_h
	}
	pop_w := clamp(anchor_r.w * 0.65, 280.0, 420.0)
	if first_kind == .Command || first_kind == .PR do pop_w = clamp(anchor_r.w * 0.8, 320.0, 560.0)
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

	// Rows (and section headers when multiple kinds are listed).
	hov_idx := -1
	y := sr.y + pad
	hcol := th.text_muted; hcol[3] *= alpha
	for i in first ..< last {
		c := &st.candidates[i]
		k := mention_candidate_eff_kind(c)
		if multi_kind && (i == first || k != mention_candidate_eff_kind(&st.candidates[i - 1])) {
			lbl := mention_kind_section_label(g_app.locale, k)
			if len(lbl) > 0 {
				draw_text_centered_y(dl, lbl, sr.x + 14.0, Rect{sr.x, y + 2.0, sr.w, hdr_h}, 11.0, hcol, .Medium)
				y += hdr_h
			}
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
	icol := th.text_secondary; icol[3] *= alpha
	for i in first ..< last {
		c := &st.candidates[i]
		ir := st.item_rects[i]
		mid_y := ir.y + ir.h * 0.5
		switch mention_candidate_eff_kind(c) {
		case .File:
			p := string(c.path_buf[:c.path_len])
			base, dir := p, ""
			if sl := strings.last_index_byte(p, '/'); sl >= 0 {
				base, dir = p[sl + 1:], p[:sl]
			}
			draw_ui_icon(dl, .File_06, ir.x + 16.0, mid_y, 12.5, icol)
			bw := min(measure_text(base, 12.5, .Regular), ir.w - 40.0)
			draw_text_ellipsized(dl, base, ir.x + 30.0, ir, bw + 1.0, 12.5, tcol, .Regular)
			dx := ir.x + 30.0 + bw + 8.0
			if len(dir) > 0 && ir.x + ir.w - 8.0 - dx > 24.0 {
				draw_text_ellipsized(dl, dir, dx, ir, ir.x + ir.w - 8.0 - dx, 11.5, scol, .Regular)
			}
		case .Thread:
			draw_ui_icon(dl, .Message_Chat_Circle, ir.x + 16.0, mid_y, 12.5, icol)
			title := mention_candidate_handle(c)
			sub := mention_candidate_subtitle(c)
			sub_w := len(sub) > 0 ? min(measure_text(sub, 11.5, .Regular), ir.w * 0.34) : 0
			tmax := max(40.0, ir.w - 38.0 - (sub_w > 0 ? sub_w + 10.0 : 0.0))
			draw_text_ellipsized(dl, title, ir.x + 30.0, ir, tmax, 12.5, tcol, .Regular)
			if sub_w > 0 {
				draw_text_ellipsized(dl, sub, ir.x + ir.w - 8.0 - sub_w, ir, sub_w + 1.0, 11.5, scol, .Regular)
			}
		case .Project:
			draw_ui_icon(dl, .Folder, ir.x + 16.0, mid_y, 12.5, icol)
			name := mention_candidate_handle(c)
			nw := min(measure_text(name, 12.5, .Medium), ir.w * 0.45)
			draw_text_ellipsized(dl, name, ir.x + 30.0, ir, nw + 1.0, 12.5, tcol, .Medium)
			sub := mention_candidate_subtitle(c)
			sx := ir.x + 30.0 + nw + 8.0
			smax := max(0, (ir.x + ir.w - 8.0) - sx)
			if len(sub) > 0 && smax > 24.0 do draw_text_ellipsized(dl, sub, sx, ir, smax, 11.5, scol, .Regular)
		case .PR:
			draw_ui_icon(dl, .Git_Branch_02, ir.x + 16.0, mid_y, 12.5, icol)
			num_s := mention_candidate_handle(c)
			nw := draw_text_centered_y(dl, num_s, ir.x + 30.0, ir, 12.5, tcol, .Medium)
			// Only surface state when non-open (draft / merged / closed); open is the default.
			st_s := string(c.pr_state_buf[:c.pr_state_len])
			meta := string(c.pr_branch_buf[:c.pr_branch_len])
			if st_s == "DRAFT" {
				meta = "draft"
			} else if st_s == "MERGED" {
				meta = "merged"
			} else if st_s == "CLOSED" {
				meta = "closed"
			}
			meta_w := len(meta) > 0 ? min(measure_text(meta, 11.5, .Regular), ir.w * 0.28) : 0
			tx := ir.x + 30.0 + nw + 8.0
			tmax := max(20.0, (ir.x + ir.w - 8.0 - (meta_w > 0 ? meta_w + 10.0 : 0.0)) - tx)
			title := mention_candidate_subtitle(c)
			if len(title) > 0 do draw_text_ellipsized(dl, title, tx, ir, tmax, 12.5, tcol, .Regular)
			if meta_w > 0 do draw_text_ellipsized(dl, meta, ir.x + ir.w - 8.0 - meta_w, ir, meta_w + 1.0, 11.5, scol, .Regular)
		case .Command:
			name := mention_candidate_handle(c)
			nw := min(measure_text(name, 12.5, .Medium), ir.w * 0.6)
			draw_text_ellipsized(dl, name, ir.x + 10.0, ir, nw + 1.0, 12.5, tcol, .Medium)
			sub := mention_candidate_subtitle(c)
			sx := ir.x + 10.0 + nw + 10.0
			smax := max(0, (ir.x + ir.w - 10.0) - sx)
			if smax > 20.0 && len(sub) > 0 do draw_text_ellipsized(dl, sub, sx, ir, smax, 11.5, scol, .Regular)
		case .Agent:
			lcol := agent_logo_tint(c.model.logo_id, th); lcol[3] *= alpha
			draw_agent_logo(dl, c.model.logo_id, ir.x + 16.0, mid_y, 13.5, lcol)
			handle := mention_candidate_handle(c)
			hw := draw_text_centered_y(dl, handle, ir.x + 30.0, ir, 12.5, tcol, .Medium)
			sub := mention_candidate_subtitle(c)
			sx := ir.x + 30.0 + hw + 8.0
			smax := max(0, (ir.x + ir.w - 8.0) - sx)
			if smax > 20.0 do draw_text_ellipsized(dl, sub, sx, ir, smax, 11.5, scol, .Regular)
		}
	}
	return clicked_idx, anim
}
