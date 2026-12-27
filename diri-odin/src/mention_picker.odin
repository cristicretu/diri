package diri

import "core:strings"

// ── The composer @ picker: agents and project files, one list with a section per kind ──

MENTION_PICKER_ROWS :: 8
MENTION_POPUP_MAX_H :: f32(316.0) // Fixed cap so scrolling/arrowing never resizes the glass view
MENTION_AGENTS_WITH_FILES :: 4 // agents kept when files also match, so both sections show

mention_path :: proc(p: ^$T/Mention_Path) -> string {
	return string(p.path_buf[:p.path_len])
}

mention_path_make :: proc(path: string) -> (p: Mention_Path) {
	p.path_len = copy(p.path_buf[:], path)
	return
}

// Exact bit-for-bit equivalent of `folder_fuzzy(q_low, s, nil, scatter)` when `q_low` is
// pre-lowercased, with optional bigram-mask skip for the contiguous substring pass.
@(private = "file")
mention_fuzzy_prelow :: #force_inline proc(q_low, s: string, scatter: bool, try_substr := true) -> (score: int, ok: bool) {
	qn := len(q_low)
	sn := len(s)
	if qn == 0 do return 0, true
	if qn > sn do return 0, false
	if try_substr {
		q0 := q_low[0]
		qlast := q_low[qn - 1]
		best := -1
		best_b := false
		limit := sn - qn
		for i := 0; i <= limit; i += 1 {
			c0 := s[i]
			if c0 >= 'A' && c0 <= 'Z' do c0 += 32
			if c0 != q0 do continue
			if qn > 1 {
				cl := s[i + qn - 1]
				if cl >= 'A' && cl <= 'Z' do cl += 32
				if cl != qlast do continue
			}
			m := true
			for j := 1; j < qn - 1; j += 1 {
				cj := s[i + j]
				if cj >= 'A' && cj <= 'Z' do cj += 32
				if cj != q_low[j] { m = false; break }
			}
			if !m do continue
			b := folder_is_boundary(s, i)
			if best < 0 || (b && !best_b) {
				best, best_b = i, b
				if b do break
			}
		}
		if best >= 0 {
			score = 100 + qn * 4
			if best == 0 do score += 60
			else if best_b do score += 35
			if qn == sn do score += 80
			score -= min(sn - qn, 40)
			return score, true
		}
	}
	if !scatter do return 0, false
	qi := 0
	prev := -2
	for si in 0 ..< sn {
		if qi >= qn do break
		c := s[si]
		if c >= 'A' && c <= 'Z' do c += 32
		if c != q_low[qi] do continue
		bonus := 4
		if folder_is_boundary(s, si) do bonus += 10
		if prev == si - 1 do bonus += 8
		score += bonus
		prev = si
		qi += 1
	}
	if qi < qn do return 0, false
	score -= min((sn - qn) / 2, 30)
	return max(score, 1), true
}

// Ranks project files matching `query` with exact bit-for-bit parity against `folder_fuzzy`,
// accelerated by precomputed 64-bit ASCII + bigram bloom masks, pre-lowercased query matching,
// and exact top-K score-bound pruning.
mention_rank_file_candidates :: proc(q: string, idx: Mention_File_Index, out: []Mention_Candidate, count: int) -> int {
	files := idx.paths
	if len(q) == 0 || len(files) == 0 || count >= len(out) do return count
	nfiles := len(files)
	has_mask := len(idx.masks) == nfiles
	has_bmask := len(idx.base_masks) == nfiles
	has_pbg := len(idx.path_bg) == nfiles
	has_bbg := len(idx.base_bg) == nfiles
	has_offs := len(idx.base_offs) == nfiles
	q_mask := mention_ascii_mask(q)
	q_bg := mention_bigram_mask(q)
	q_len := len(q)
	has_slash := strings.index_byte(q, '/') >= 0

	q_buf: [64]u8
	q_low: string
	if q_len <= len(q_buf) {
		for i in 0 ..< q_len {
			c := q[i]
			q_buf[i] = (c >= 'A' && c <= 'Z') ? c + 32 : c
		}
		q_low = string(q_buf[:q_len])
	} else {
		q_low = strings.to_lower(q, context.temp_allocator)
	}

	// Proven upper bounds:
	// - scattered basename match * 2 <= 44 * |q|
	// - path-only match (when len(p) > len(q)) <= max(160 + 4*|q|, has_slash ? 22*|q| : 0)
	max_base_scatter_sc := 44 * q_len
	max_s2 := max(160 + q_len * 4, has_slash ? 22 * q_len : 0)

	Hit :: struct { idx, score: int }
	best: [MAX_MENTION_CANDIDATES]Hit
	nb := 0
	for p, i in files {
		if has_mask && (idx.masks[i] & q_mask) != q_mask do continue
		if len(p) > 239 || len(p) < q_len do continue
		floor := nb == len(best) ? best[nb - 1].score : -1

		base_ok_mask := !has_bmask || (idx.base_masks[i] & q_mask) == q_mask
		base_sub_ok := !has_bbg || q_bg == 0 || (idx.base_bg[i] & q_bg) == q_bg
		path_sub_ok := !has_pbg || q_bg == 0 || (idx.path_bg[i] & q_bg) == q_bg

		// Exact 1-cycle rejection when neither basename nor path can beat `floor`!
		can_base := base_ok_mask && (base_sub_ok || floor < max_base_scatter_sc)
		can_path := floor < max_s2 && (path_sub_ok || has_slash)
		if !can_base && !can_path do continue

		sc := -1
		if can_base {
			base: string
			if has_offs {
				base = p[int(idx.base_offs[i]):]
			} else {
				sl := strings.last_index_byte(p, '/')
				base = sl >= 0 ? p[sl + 1:] : p
			}
			if s1, ok := mention_fuzzy_prelow(q_low, base, floor < max_base_scatter_sc, base_sub_ok); ok do sc = s1 * 2
		}
		if can_path && sc < max_s2 {
			if s2, ok := mention_fuzzy_prelow(q_low, p, has_slash, path_sub_ok); ok do sc = max(sc, s2)
		}
		if sc < 0 || sc <= floor do continue
		// keep the top hits, best first (stable on tie: earlier index stays ahead)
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
		c^ = Mention_Candidate{payload = Mention_File(mention_path_make(p)), score = best[k].score}
		n += 1
	}
	return n
}

// Appends ranked project files matching `query` after `count` in `out`.
// Files need a typed query; a bare "@" lists agents/threads/projects only.
mention_add_file_candidates :: proc(query, root: string, out: []Mention_Candidate, count: int) -> int {
	q := strings.trim_space(query)
	if len(q) == 0 || len(root) == 0 || count >= len(out) do return count
	return mention_rank_file_candidates(q, mention_project_files_indexed(root), out, count)
}

@(private = "file")
mention_kind_section_label :: proc(loc: Locale, kind: Mention_Candidate_Kind) -> string {
	switch kind {
	case .Family:  return tr(loc, .Fam_Sessions)
	case .Agent:   return tr(loc, .Mention_Agents)
	case .Thread:  return tr(loc, .Mention_Threads)
	case .Project: return tr(loc, .Mention_Projects)
	case .File:    return tr(loc, .Mention_Files)
	case .PR:      return tr(loc, .Mention_PRs)
	case .Command: return ""
	case .Skill:   return tr(loc, .Mention_Skills)
	}
	return ""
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
	for i in 0 ..< MENTION_POPUP_MAX do st.item_rects[i] = {}
	if !st.open || st.candidate_count <= 0 {
		st.open_sp = spring_init(0.0)
		st.popup_rect = {}
		return -1, false
	}
	// Keyboard-triggered autocomplete (@, /, #) opens instantaneously on Frame 1 at full opacity
	// and final geometry (zero 200ms first-open fade/scale or multi-frame NSGlassEffectView resize).
	st.open_sp = spring_init(1.0)
	alpha := f32(1.0)

	first_kind := mention_candidate_kind(&st.candidates[0])
	multi_kind := false
	for i in 1 ..< st.candidate_count {
		if mention_candidate_kind(&st.candidates[i]) != first_kind {
			multi_kind = true
			break
		}
	}

	row_h: f32 = 32.0
	hdr_h: f32 = 24.0
	pad: f32 = 6.0
	// Lay out the ENTIRE candidate list once so popup height stays fixed while scrolling or
	// arrowing across sections.
	item_y: [MENTION_POPUP_MAX]f32
	item_top: [MENTION_POPUP_MAX]f32
	has_hdr: [MENTION_POPUP_MAX]bool
	total_h: f32 = 0
	for i in 0 ..< st.candidate_count {
		k := mention_candidate_kind(&st.candidates[i])
		top_y := total_h
		if multi_kind && (i == 0 || k != mention_candidate_kind(&st.candidates[i - 1])) {
			lbl := mention_kind_section_label(g_app.locale, k)
			if len(lbl) > 0 {
				has_hdr[i] = true
				total_h += hdr_h
			}
		}
		item_top[i] = top_y
		item_y[i] = total_h
		total_h += row_h
	}

	pop_w := clamp(anchor_r.w * 0.65, 280.0, 420.0)
	if first_kind == .Command || first_kind == .PR || first_kind == .Skill do pop_w = clamp(anchor_r.w * 0.8, 320.0, 560.0)
	pop_h := min(total_h + pad * 2.0, MENTION_POPUP_MAX_H)
	pop_r := Rect{anchor_r.x + 8.0, max(8.0, anchor_r.y - pop_h - 8.0), pop_w, pop_h}
	sr := pop_r
	st.popup_rect = sr

	vp_h := max(row_h, sr.h - pad * 2.0)
	st.scroll_max = max(0.0, total_h - vp_h)
	st.selected = clamp(st.selected, 0, st.candidate_count - 1)
	if st.ensure_visible {
		sel_top := item_top[st.selected]
		sel_bot := item_y[st.selected] + row_h
		if sel_top < st.scroll_y {
			st.scroll_y = sel_top
		} else if sel_bot > st.scroll_y + vp_h {
			st.scroll_y = sel_bot - vp_h
		}
		st.ensure_visible = false
	}
	st.scroll_y = clamp(st.scroll_y, 0.0, st.scroll_max)

	mn_glass := glass_enabled() && !glass_workspace_covered()
	mn_tok: Glass_Token
	if mn_glass {
		mn_tok = glass_surface_begin(dl, GLASS_ID_MENTION, sr, 12.0, alpha = alpha, interactive = true)
	} else if !skin_draw_popover_box(dl, sr, th, 4, 12.0, alpha, 2) {
		sh_a := (th.dark ? f32(0.46) : f32(0.12)) * alpha
		draw_shadow(dl, sr, 12.0, 22.0, 8.0, Color{0, 0, 0, sh_a})
		bg := surface_color(th, 4); bg[3] *= alpha
		bdr := th.border_strong; bdr[3] *= alpha
		draw_rect(dl, sr, bg, 12.0, bdr, 1.0)
	} else if theme_skin(th).chrome_material == .Aero_Glass {
		// Authentic Windows 7 Explorer autocomplete dropdown: crisp pure-white interior list box inside #979797 frame
		draw_rect(dl, rect_inset(sr, 2.0), Color{1.0, 1.0, 1.0, alpha}, 1.0)
	}
	defer if mn_glass do glass_surface_end(dl, mn_tok)

	vp_r := Rect{sr.x, sr.y + pad, sr.w, vp_h}
	old_clip := clip_push(dl, vp_r)
	defer dl.clip = old_clip

	old_fade := dl.fade
	if st.scroll_max > 1.0 {
		top_k := u8(clamp(st.scroll_y / 14.0, 0.0, 1.0) * 255.0)
		bot_k := u8(clamp((st.scroll_max - st.scroll_y) / 14.0, 0.0, 1.0) * 255.0)
		dl.fade = Scroll_Fade{vp_r.y, vp_r.y + vp_r.h, 16.0, f32(u16(top_k) * 256 + u16(bot_k))}
	}
	defer dl.fade = old_fade

	// Compute visible row rects & detect pointer hover inside the scroll viewport.
	hov_idx := -1
	in_vp := rect_contains(vp_r, mx, my)
	row_w := sr.w - pad * 2.0 - (st.scroll_max > 1.0 ? 5.0 : 0.0)
	for i in 0 ..< st.candidate_count {
		ry := vp_r.y + item_y[i] - st.scroll_y
		if ry + row_h <= vp_r.y || ry >= vp_r.y + vp_r.h do continue
		ir := Rect{sr.x + pad, ry, row_w, row_h}
		hit_ir := rect_intersect(ir, vp_r)
		st.item_rects[i] = hit_ir
		if in_vp && rect_contains(hit_ir, mx, my) {
			hov_idx = i
			if mouse_released do clicked_idx = i
		}
	}

	ptr_moved := (mx != st.last_mx || my != st.last_my) && mx > -1e5
	st.last_mx = mx
	st.last_my = my
	if ptr_moved {
		st.key_nav = false
		if hov_idx >= 0 {
			st.selected = hov_idx
		}
	}

	// `st.selected` is always the single source of truth so arrow keys never fight a stationary cursor.
	sel_ry := vp_r.y + item_y[st.selected] - st.scroll_y
	sel_vis := sel_ry + row_h > vp_r.y && sel_ry < vp_r.y + vp_r.h
	if sel_vis {
		sel_r := Rect{sr.x + pad, sel_ry, row_w, row_h}
		if st.key_nav || !st.hover.active {
			// Instant zero-lag snap on Up/Down arrow keys (zero trailing spring frames).
			st.hover.x = spring_init(sel_r.x)
			st.hover.y = spring_init(sel_r.y)
			st.hover.w = spring_init(sel_r.w)
			st.hover.h = spring_init(sel_r.h)
			st.hover.opacity = spring_init(1.0)
			st.hover.active = true
		} else {
			fluid_hover_target(&st.hover, sel_r, true)
			anim |= spring_step(&st.hover.x, dt, 0.035)
			anim |= spring_step(&st.hover.y, dt, 0.035)
			anim |= spring_step(&st.hover.w, dt, 0.035)
			anim |= spring_step(&st.hover.h, dt, 0.035)
			anim |= spring_step(&st.hover.opacity, dt, 0.05)
		}
		if skin_has_classic_selection(th) {
			_ = skin_draw_selection_row(dl, sel_r, 8.0, th)
		} else {
			hc := th.active_fill; hc[3] *= alpha
			draw_fluid_hover(dl, &st.hover, hc, 8.0)
		}
	} else {
		st.hover.active = false
	}

	hcol := skin_section_heading_color(th, th.text_muted); hcol[3] *= alpha
	tcol := th.text; tcol[3] *= alpha
	scol := th.text_muted; scol[3] *= alpha
	icol := th.text_secondary; icol[3] *= alpha
	for i in 0 ..< st.candidate_count {
		c := &st.candidates[i]
		k := mention_candidate_kind(c)
		if has_hdr[i] {
			hy := vp_r.y + item_top[i] - st.scroll_y
			if hy + hdr_h > vp_r.y && hy < vp_r.y + vp_r.h {
				if i > 0 {
					_ = skin_draw_groove(dl, sr.x + 8.0, hy - 1.0, max(0, sr.w - 16.0), th)
				}
				lbl := mention_kind_section_label(g_app.locale, k)
				draw_text_centered_y(dl, lbl, sr.x + 14.0, Rect{sr.x, hy + 2.0, sr.w, hdr_h}, 11.0, hcol, .Medium)
			}
		}
		ry := vp_r.y + item_y[i] - st.scroll_y
		if ry + row_h <= vp_r.y || ry >= vp_r.y + vp_r.h do continue
		ir := Rect{sr.x + pad, ry, row_w, row_h}
		mid_y := ir.y + ir.h * 0.5
		tcol, scol, icol := tcol, scol, icol
		if i == st.selected && skin_has_classic_selection(th) { // on the skin's own selection colour
			tcol, icol = skin_selection_fg(th, true, th.text), skin_selection_fg(th, true, th.text)
			scol = skin_selection_sub_fg(th, true, th.text_muted)
			tcol[3] *= alpha; icol[3] *= alpha; scol[3] *= alpha
		}
		switch &it in c.payload {
		case Mention_File:
			p := mention_path(&it)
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
		case Mention_Thread:
			draw_ui_icon(dl, .Message_Chat_Circle, ir.x + 16.0, mid_y, 12.5, icol)
			title := mention_candidate_handle(c)
			sub := mention_candidate_subtitle(c)
			sub_w := len(sub) > 0 ? min(measure_text(sub, 11.5, .Regular), ir.w * 0.34) : 0
			tmax := max(40.0, ir.w - 38.0 - (sub_w > 0 ? sub_w + 10.0 : 0.0))
			draw_text_ellipsized(dl, title, ir.x + 30.0, ir, tmax, 12.5, tcol, .Regular)
			if sub_w > 0 {
				draw_text_ellipsized(dl, sub, ir.x + ir.w - 8.0 - sub_w, ir, sub_w + 1.0, 11.5, scol, .Regular)
			}
		case Mention_Project:
			draw_ui_icon(dl, .Folder, ir.x + 16.0, mid_y, 12.5, icol)
			name := mention_candidate_handle(c)
			nw := min(measure_text(name, 12.5, .Medium), ir.w * 0.45)
			draw_text_ellipsized(dl, name, ir.x + 30.0, ir, nw + 1.0, 12.5, tcol, .Medium)
			sub := mention_candidate_subtitle(c)
			sx := ir.x + 30.0 + nw + 8.0
			smax := max(0, (ir.x + ir.w - 8.0) - sx)
			if len(sub) > 0 && smax > 24.0 do draw_text_ellipsized(dl, sub, sx, ir, smax, 11.5, scol, .Regular)
		case Mention_PR:
			draw_ui_icon(dl, .Git_Branch_02, ir.x + 16.0, mid_y, 12.5, icol)
			num_s := mention_candidate_handle(c)
			nw := draw_text_centered_y(dl, num_s, ir.x + 30.0, ir, 12.5, tcol, .Medium)
			// Only surface state when non-open (draft / merged / closed); open is the default.
			meta := string(it.branch_buf[:it.branch_len])
			switch it.state {
			case .Draft:  meta = "draft"
			case .Merged: meta = "merged"
			case .Closed: meta = "closed"
			case .Open, .Unknown:
			}
			meta_w := len(meta) > 0 ? min(measure_text(meta, 11.5, .Regular), ir.w * 0.28) : 0
			tx := ir.x + 30.0 + nw + 8.0
			tmax := max(20.0, (ir.x + ir.w - 8.0 - (meta_w > 0 ? meta_w + 10.0 : 0.0)) - tx)
			title := mention_candidate_subtitle(c)
			if len(title) > 0 do draw_text_ellipsized(dl, title, tx, ir, tmax, 12.5, tcol, .Regular)
			if meta_w > 0 do draw_text_ellipsized(dl, meta, ir.x + ir.w - 8.0 - meta_w, ir, meta_w + 1.0, 11.5, scol, .Regular)
		case Mention_Command:
			name := mention_candidate_handle(c)
			max_nw := ir.w * 0.6
			nw := min(measure_text(name, 12.5, .Medium), max_nw)
			if colon := strings.last_index_byte(name, ':'); colon > 1 && colon + 1 < len(name) {
				ns := name[:colon + 1] // e.g. "/pstack:"
				leaf := name[colon + 1:] // e.g. "poteto-mode"
				nsw := measure_text(ns, 12.5, .Medium)
				if nsw + 24.0 < max_nw {
					draw_text_centered_y(dl, ns, ir.x + 10.0, ir, 12.5, scol, .Medium)
					leaf_max := max_nw - nsw
					leaf_w := min(measure_text(leaf, 12.5, .Medium), leaf_max)
					draw_text_ellipsized(dl, leaf, ir.x + 10.0 + nsw, ir, leaf_w + 1.0, 12.5, tcol, .Medium)
					nw = nsw + leaf_w
				} else {
					draw_text_ellipsized(dl, name, ir.x + 10.0, ir, nw + 1.0, 12.5, tcol, .Medium)
				}
			} else {
				draw_text_ellipsized(dl, name, ir.x + 10.0, ir, nw + 1.0, 12.5, tcol, .Medium)
			}
			sub := mention_candidate_subtitle(c)
			sx := ir.x + 10.0 + nw + 10.0
			smax := max(0, (ir.x + ir.w - 10.0) - sx)
			if smax > 20.0 && len(sub) > 0 do draw_text_ellipsized(dl, sub, sx, ir, smax, 11.5, scol, .Regular)
		case Mention_Skill:
			draw_ui_icon(dl, .Book_Open, ir.x + 16.0, mid_y, 12.5, icol)
			name := mention_candidate_handle(c)
			nw := min(measure_text(name, 12.5, .Medium), ir.w * 0.48)
			draw_text_ellipsized(dl, name, ir.x + 30.0, ir, nw + 1.0, 12.5, tcol, .Medium)
			sub := mention_candidate_subtitle(c)
			sx := ir.x + 30.0 + nw + 10.0
			smax := max(0, (ir.x + ir.w - 10.0) - sx)
			if smax > 20.0 && len(sub) > 0 do draw_text_ellipsized(dl, sub, sx, ir, smax, 11.5, scol, .Regular)
		case Mention_Agent:
			lcol := agent_logo_tint(it.model.logo_id, th); lcol[3] *= alpha
			draw_agent_logo(dl, it.model.logo_id, ir.x + 16.0, mid_y, 13.5, lcol)
			handle := mention_candidate_handle(c)
			hw := draw_text_centered_y(dl, handle, ir.x + 30.0, ir, 12.5, tcol, .Medium)
			sub := mention_candidate_subtitle(c)
			sx := ir.x + 30.0 + hw + 8.0
			smax := max(0, (ir.x + ir.w - 8.0) - sx)
			if smax > 20.0 do draw_text_ellipsized(dl, sub, sx, ir, smax, 11.5, scol, .Regular)
		}
	}

	// Whisper-thin scrollbar thumb when candidates overflow the fixed popup height.
	if st.scroll_max > 1.0 && total_h > 1.0 {
		dl.fade = {}
		frac := clamp(vp_r.h / total_h, 0.16, 1.0)
		th_h := max(22.0, vp_r.h * frac)
		ty := vp_r.y + (st.scroll_y / st.scroll_max) * (vp_r.h - th_h)
		sb_col := th.dark ? Color{1, 1, 1, 0.22 * alpha} : Color{0, 0, 0, 0.18 * alpha}
		draw_rect(dl, Rect{sr.x + sr.w - 5.0, ty, 2.5, th_h}, sb_col, 1.25)
	}
	return clicked_idx, anim
}
