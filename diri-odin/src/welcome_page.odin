package diri

import "core:fmt"
import "core:math"
import "core:strings"

// Chapters: one at a time, setup on the left, the mini Diri on the right playing that chapter.
// Continue is the way forward; arrows, scroll and the progress dots move too. Every chapter
// can be passed without touching it, and Done (top right) finishes from anywhere.

Wl_Section :: enum u8 {
	Import,
	Look,
	Layout,
	Start,
	Computer_Use,
	Tag,
	Many,
	Events,
	Remote,
	More,
}

WL_SECTION_NAME := [Wl_Section]string{
	.Import = "import", .Look = "look", .Layout = "layout", .Start = "start",
	.Computer_Use = "computer-use", .Tag = "tag", .Many = "many", .Events = "events",
	.Remote = "remote", .More = "more",
}

// Chapters about something this system has (platform.odin).
wl_section_here :: proc(s: Wl_Section) -> bool {
	#partial switch s {
	case .Computer_Use: return HAS_COMPUTER_USE
	}
	return true
}

wl_scene_for :: proc(s: Wl_Section) -> Wl_Scene {
	switch s {
	case .Import:       return .Import
	case .Look, .Layout: return .Home
	case .Start:        return .Start
	case .Computer_Use: return .Computer_Use
	case .Tag:          return .Tag
	case .Many:         return .Many
	case .Events:       return .Events
	case .Remote:       return .Remote
	case .More:         return .Home
	}
	return .Home
}

Wl_Seg :: enum u8 {
	Mode,
	Side,
	Density,
	Lang,
	Start,
}

wl_seg_value :: proc(s: Wl_Seg) -> int {
	c := &wl.choices
	switch s {
	case .Mode:    return int(c.mode)
	case .Side:    return c.sidebar_right ? 1 : 0
	case .Density: return c.compact ? 1 : 0
	case .Lang:    return int(c.locale)
	case .Start:   return int(c.start_in)
	}
	return 0
}

WL_ID_DONE :: 1
WL_ID_CONTINUE :: 2
WL_ID_BACK :: 3
WL_ID_MUTE :: 4
WL_ID_SRC :: 10 // + Source
WL_ID_SWATCH :: 20 // + preset 0..5
WL_ID_SWATCH_CUSTOM :: 26
WL_ID_SEG :: 40 // + seg*4 + option
WL_ID_CU_SET_UP :: 70
WL_ID_CU_NOT_NOW :: 71
WL_ID_BACKUP_CHOOSE :: 74
WL_ID_BACKUP_CONFIRM :: 75
WL_ID_BACKUP_CANCEL :: 76
WL_ID_REPLAY :: 80 // + Section
WL_ID_DOT :: 100 // + Section

wl_activate :: proc(id: int) {
	c := &wl.choices
	switch {
	case id == WL_ID_DONE:
		wl_done()
	case id == WL_ID_CONTINUE:
		if wl.section == .More do wl_done()
		else do wl_go_chapter(1)
	case id == WL_ID_BACK:
		wl_go_chapter(-1)
	case id == WL_ID_MUTE:
		wl_toggle_mute()
	case id >= WL_ID_SRC && id < WL_ID_SRC + len(Wl_Source):
		s := Wl_Source(id - WL_ID_SRC)
		c.import_on[s] = !c.import_on[s]
		wl_sfx(.Toggle)
	case id >= WL_ID_SWATCH && id < WL_ID_SWATCH + 6:
		wl_sfx(.Swatch, id - WL_ID_SWATCH)
		wl_look_pick_preset(Theme_Preset(id - WL_ID_SWATCH))
	case id == WL_ID_SWATCH_CUSTOM:
		if !c.custom {
			wl_sfx(.Swatch, 6)
			wl_look_pick_custom()
		}
	case id >= WL_ID_SEG && id < WL_ID_SEG + len(Wl_Seg) * 4:
		s := Wl_Seg((id - WL_ID_SEG) / 4)
		v := (id - WL_ID_SEG) % 4
		if v != wl_seg_value(s) do wl_sfx(.Toggle)
		switch s {
		case .Mode:    c.mode = Theme_Mode(v)
		case .Side:    c.sidebar_right = v == 1
		case .Density: c.compact = v == 1
		case .Lang:    c.locale = Locale(v)
		case .Start:   c.start_in = Wl_Start_In(v)
		}
	case id == WL_ID_CU_SET_UP:
		wl_sfx(.Toggle)
		c.computer_use = c.computer_use == .Set_Up ? .Unset : .Set_Up
	case id == WL_ID_CU_NOT_NOW:
		wl_sfx(.Toggle)
		c.computer_use = c.computer_use == .Not_Now ? .Unset : .Not_Now
	case id == WL_ID_BACKUP_CHOOSE:
		wl_sfx(.Toggle)
		wl_backup_choose()
	case id == WL_ID_BACKUP_CONFIRM:
		wl_sfx(.Toggle)
		wl_backup_confirm()
	case id == WL_ID_BACKUP_CANCEL:
		wl_sfx(.Toggle)
		wl_backup_reset()
	case id >= WL_ID_REPLAY && id < WL_ID_REPLAY + len(Wl_Section):
		wl_restart_scene()
	case id >= WL_ID_DOT && id < WL_ID_DOT + len(Wl_Section):
		wl_go_to(Wl_Section(id - WL_ID_DOT))
	}
}

// ── Geometry ─────────────────────────────────────────────────────────────────

WL_COL_X :: f32(64)
WL_NAV_H :: f32(36)

wl_col_w :: proc(w: f32) -> f32 {
	return clamp(w * 0.32, 320, 380)
}

wl_nav_y :: proc(h: f32) -> f32 {
	return h - 40 - WL_NAV_H
}

wl_stage_rect :: proc(w, h: f32) -> (Rect, bool) {
	x0 := WL_COL_X + wl_col_w(w) + 64
	region := w - x0 - 40
	if region < 340 do return {}, false
	mw := min(region, 700)
	mh := math.round(mw * 0.66)
	if mh > h - 150 {
		mh = h - 150
		mw = math.round(mh / 0.66)
	}
	x := x0 + (region - mw) * 0.5
	y := max(64, (wl_nav_y(h) - 12 - mh) * 0.5 + 20)
	return Rect{math.round(x), math.round(y), mw, mh}, true
}

// ── Drawing helpers ──────────────────────────────────────────────────────────

WL_TITLE_PT :: f32(22)
WL_TITLE_LH :: f32(28)
WL_BODY_PT :: f32(14)
WL_BODY_LH :: f32(20)

Wl_Ctx :: struct {
	dl: ^Draw_List,
	th: ^Theme,
	x:  f32,
	w:  f32,
}

wl_para :: proc(c: ^Wl_Ctx, text: string, y: f32, col: Color, pt := WL_BODY_PT, lh := WL_BODY_LH) -> f32 {
	return draw_text_wrapped(c.dl, text, c.x, y, c.w, pt, lh, col)
}

wl_heading :: proc(c: ^Wl_Ctx, text: string, y: f32) -> f32 {
	draw_text_wrapped(c.dl, text, c.x, y, c.w, WL_TITLE_PT, WL_TITLE_LH, c.th.text, .Semibold)
	_, h := measure_text_wrapped(text, c.w, WL_TITLE_PT, WL_TITLE_LH, .Semibold)
	return h
}

wl_pressed_scale :: proc(id: int) -> f32 {
	return (wl.pressed == id && wl.hover_id == id) ? 0.97 : 1
}

// Fades and moves everything drawn since `from`. The page's own colours stay as the theme
// made them; this is how a whole chapter crossfades without threading an alpha everywhere.
wl_quads_fade :: proc(dl: ^Draw_List, from: i32, alpha, dy: f32) {
	for i in from ..< dl.count {
		q := &dl.quads[i]
		q.y += dy
		if q.clip_w != 0 do q.clip_y += dy
		q.fade_y0 += dy
		q.fade_y1 += dy
		q.a *= alpha
		q.border_a *= alpha
	}
}

// ── The page ─────────────────────────────────────────────────────────────────

WL_CH_OUT :: f32(0.12)
WL_CH_IN :: f32(0.26)

wl_draw_page :: proc(dl: ^Draw_List, th: ^Theme, w, h: f32) -> bool {
	anim := false
	wl.hover_id = -1
	cw := wl_col_w(w)

	// Chapter content, vertically centred above the nav. The outgoing chapter leaves first,
	// the new one rises in behind it (direction follows the way you went).
	top := f32(72)
	bottom := wl_nav_y(h) - 24
	ct := wl.ch_t
	if !wl.reduce && ct < WL_CH_OUT && wl.ch_prev != wl.section {
		p := wl_ease_out(ct / WL_CH_OUT)
		c0 := dl.count
		hn := wl.hit_n
		wl_draw_chapter_at(dl, th, wl.ch_prev, cw, top, bottom, false)
		wl.hit_n = hn
		wl_quads_fade(dl, c0, 1 - p, -f32(wl.ch_dir) * 10 * p)
		anim = true
	} else {
		into := wl.reduce ? f32(1) : wl_ease_out((ct - WL_CH_OUT) / WL_CH_IN)
		if wl.ch_prev == wl.section do into = 1
		c0 := dl.count
		wl_draw_chapter_at(dl, th, wl.section, cw, top, bottom, true)
		if into < 1 {
			wl_quads_fade(dl, c0, into, f32(wl.ch_dir) * 14 * (1 - into))
			anim = true
		}
	}

	if sr, ok := wl_stage_rect(w, h); ok {
		wl_draw_stage(dl, th, sr)
		wl_draw_progress(dl, th, sr, h)
	}
	wl_draw_nav(dl, th, h)

	// Done, always in reach (on the last chapter Continue is Done).
	if wl.section == .More do return anim
	dw := measure_text(wl_t(.Done), 13) + 32
	// Left of the Windows and Linux window buttons: under them a click closes or maximizes the window.
	dr := Rect{w - 24 - chrome_right_lane() - dw, 14, dw, 30}
	wl_hit_add(WL_ID_DONE, dr)
	draw_ff_button(dl, dr, wl_t(.Done), .Ghost, th, .Default, wl.hover_id == WL_ID_DONE, wl.pressed == WL_ID_DONE, false, wl_pressed_scale(WL_ID_DONE))
	return anim
}

// Measures the chapter on a scratch list, then draws it centred in [top, bottom].
wl_draw_chapter_at :: proc(dl: ^Draw_List, th: ^Theme, s: Wl_Section, cw, top, bottom: f32, live: bool) {
	scratch := make([]Quad, 6000, context.temp_allocator)
	mdl := Draw_List{quads = raw_data(scratch), cap = i32(len(scratch))}
	hn := wl.hit_n
	hov := wl.hover_id
	wl.measuring = true
	mc := Wl_Ctx{dl = &mdl, th = th, x = WL_COL_X, w = cw}
	hh := wl_draw_chapter(&mc, s, 0, false)
	wl.measuring = false
	wl.hit_n = hn
	wl.hover_id = hov
	y := math.round(max(top, (top + bottom - hh) * 0.5))
	c := Wl_Ctx{dl = dl, th = th, x = WL_COL_X, w = cw}
	_ = wl_draw_chapter(&c, s, y, live)
}

wl_draw_stage :: proc(dl: ^Draw_List, th: ^Theme, r: Rect) {
	m := wl_mock_make(dl, th, r, wl.elapsed)
	sc := wl_scene_for(wl.section)
	if wl.fade_t < WL_FADE_OUT {
		wl_g_alpha = 1 - wl.fade_t / WL_FADE_OUT
		wl_draw_scene(&m, wl.prev_scene, wl.prev_t)
	} else {
		wl_g_alpha = wl_ease_out((wl.fade_t - WL_FADE_OUT) / WL_FADE_IN)
		wl_draw_scene(&m, sc, wl.scene_t)
	}
	wl_g_alpha = 1
}

// Quiet dots under the preview: where you are, and a way to jump.
wl_draw_progress :: proc(dl: ^Draw_List, th: ^Theme, sr: Rect, h: f32) {
	n := 0
	for s in Wl_Section do if wl_section_here(s) do n += 1
	gap: f32 = 10
	dot: f32 = 6
	wide: f32 = 20
	total := f32(n - 1) * (dot + gap) + wide
	x := sr.x + (sr.w - total) * 0.5
	cy := wl_nav_y(h) + WL_NAV_H * 0.5
	for s in Wl_Section {
		if !wl_section_here(s) do continue
		active := s == wl.section
		dw := active ? wide : dot
		r := Rect{x, cy - dot * 0.5, dw, dot}
		id := WL_ID_DOT + int(s)
		wl_hit_add(id, Rect{x - 4, cy - 10, dw + 8, 20})
		col := active ? th.text_secondary : (wl.hover_id == id ? th.text_muted : th.border_strong)
		draw_rect(dl, r, col, dot * 0.5)
		x += dw + gap
	}
}

wl_draw_nav :: proc(dl: ^Draw_List, th: ^Theme, h: f32) {
	y := wl_nav_y(h)
	label := wl.section == .More ? wl_t(.Done) : wl_t(.Continue)
	cw := max(measure_text(label, 13.5) + 44, 112)
	cr := Rect{WL_COL_X, y, cw, WL_NAV_H}
	wl_hit_add(WL_ID_CONTINUE, cr)
	draw_ff_button(dl, cr, label, .Primary, th, .Default, wl.hover_id == WL_ID_CONTINUE, wl.pressed == WL_ID_CONTINUE, false, wl_pressed_scale(WL_ID_CONTINUE))
	if wl.section != .Import {
		bw := measure_text(wl_t(.Back), 13.5) + 32
		br := Rect{cr.x + cr.w + 8, y, bw, WL_NAV_H}
		wl_hit_add(WL_ID_BACK, br)
		draw_ff_button(dl, br, wl_t(.Back), .Ghost, th, .Default, wl.hover_id == WL_ID_BACK, wl.pressed == WL_ID_BACK, false, wl_pressed_scale(WL_ID_BACK))
	}
}

// One chapter at y. Returns its height. `live` is false for the outgoing copy and the measuring
// pass: the inline theme editor only exists once, in the live chapter.
wl_draw_chapter :: proc(c: ^Wl_Ctx, s: Wl_Section, y0: f32, live: bool) -> f32 {
	th := c.th
	dl := c.dl
	y := y0
	switch s {
	case .Import:
		y += wl_heading(c, wl_t(.Import_Title), y) + 8
		if !wl.plan_ready {
			y += wl_para(c, wl_t(.Import_Checking), y, th.text_secondary)
			break
		}
		has_local := wl_plan_any(&wl.plan)
		if !has_local {
			if g_wl_bk.phase == .Idle {
				y += wl_para(c, wl_t(.Import_None), y, th.text_secondary)
			}
		} else {
			y += wl_para(c, wl_t(.Import_Body), y, th.text_secondary) + 18
			for src in Wl_Source {
				if !wl_plan_found(&wl.plan, src) do continue
				y += wl_import_row(c, src, y)
			}
		}
		y += wl_backup_draw(c, y, has_local)

	case .Look:
		y += wl_heading(c, wl_t(.Look_Title), y) + 16
		y += wl_swatch_row(c, y) + 14
		// Below the swatches: a preset's appearance, or your theme's editor. Never both.
		// One hands over to the other: the row leaves in the first 40%, the editor arrives after.
		lt := wl_look_reveal()
		row_a := 1 - clamp(lt / 0.4, 0, 1)
		ed_a := wl_ease_out((lt - 0.3) / 0.7)
		if row_a > 0 {
			c0 := c.dl.count
			_ = wl_seg_row(c, .Mode, wl_t(.Row_Mode), {wl_t(.Mode_Auto), wl_t(.Mode_Light), wl_t(.Mode_Dark)}, y - 6)
			wl_quads_fade(c.dl, c0, row_a, -6 * (1 - row_a))
			if lt > 0.2 do wl_drop_hits(WL_ID_SEG + int(Wl_Seg.Mode) * 4, 3)
		}
		y += wl_look_editor(c, y, live, ed_a)

	case .Layout:
		y += wl_heading(c, wl_t(.Layout_Title), y) + 14
		y += wl_seg_row(c, .Side, wl_t(.Row_Sidebar), {wl_t(.Side_Left), wl_t(.Side_Right)}, y)
		y += wl_seg_row(c, .Density, wl_t(.Row_Density), {wl_t(.Density_Comfortable), wl_t(.Density_Compact)}, y)
		y += wl_seg_row(c, .Lang, wl_t(.Row_Language), {"English", "Español", "中文"}, y)

	case .Start:
		y += wl_heading(c, wl_t(.Start_Title), y) + 8
		y += wl_para(c, wl_t(.Start_Body), y, th.text_secondary) + 20
		y += wl_seg_control(c, .Start, {wl_t(.Start_Chat), wl_t(.Start_Terminal)}, Rect{c.x, y, 220, 34})

	case .Computer_Use:
		y += wl_heading(c, wl_t(.Cu_Title), y) + 8
		y += wl_para(c, wl_t(.Cu_Body), y, th.text_secondary) + 20
		set_up := wl.choices.computer_use == .Set_Up
		not_now := wl.choices.computer_use == .Not_Now
		bw := measure_text(wl_t(.Cu_Set_Up), 13.5) + (set_up ? 54 : 36)
		br := Rect{c.x, y, bw, 34}
		wl_hit_add(WL_ID_CU_SET_UP, br)
		if set_up {
			sr := rect_scale_center(br, wl_pressed_scale(WL_ID_CU_SET_UP))
			draw_rect(dl, sr, th.active_fill, sr.h * 0.5, th.border, 1)
			draw_check_icon(dl, sr.x + 18, sr.y + sr.h * 0.5, th.text)
			draw_text_centered_y(dl, wl_t(.Cu_Set_Up), sr.x + 30, sr, 13, th.text)
		} else {
			draw_ff_button(dl, br, wl_t(.Cu_Set_Up), .Outline, th, .Default, wl.hover_id == WL_ID_CU_SET_UP, wl.pressed == WL_ID_CU_SET_UP, false, wl_pressed_scale(WL_ID_CU_SET_UP))
		}
		nw := measure_text(wl_t(.Cu_Not_Now), 13.5) + 32
		nr := Rect{br.x + br.w + 8, y, nw, 34}
		wl_hit_add(WL_ID_CU_NOT_NOW, nr)
		if not_now {
			draw_rect(dl, nr, th.hover_fill, nr.h * 0.5)
			draw_text_center(dl, wl_t(.Cu_Not_Now), nr, 13, th.text)
		} else {
			draw_ff_button(dl, nr, wl_t(.Cu_Not_Now), .Ghost, th, .Default, wl.hover_id == WL_ID_CU_NOT_NOW, wl.pressed == WL_ID_CU_NOT_NOW, false, wl_pressed_scale(WL_ID_CU_NOT_NOW))
		}
		y += 34
		if set_up {
			y += 12
			y += wl_para(c, wl_t(.Cu_Will_Set_Up), y, th.text_muted, 12.5, 18)
		}

	case .Tag, .Many, .Events, .Remote:
		ts := [4]WL_S{.Tag_Title, .Many_Title, .Events_Title, .Remote_Title}
		bs := [4]WL_S{.Tag_Body, .Many_Body, .Events_Body, .Remote_Body}
		k := int(s) - int(Wl_Section.Tag)
		y += wl_heading(c, wl_t(ts[k]), y) + 8
		y += wl_para(c, wl_t(bs[k]), y, th.text_secondary) + 14
		y += wl_replay_button(c, s, y)

	case .More:
		y += wl_heading(c, wl_t(.More_Title), y) + 16
		keys := [8]struct{ k: string, s: WL_S }{
			{"⌘K", .K_Palette}, {"⌘T", .K_New}, {"⌘J", .K_Terminal}, {"⌘D", .K_Split},
			{"⌘P", .K_Folder}, {"⌘Y", .K_History}, {"⌘B", .K_Sidebar}, {"⌘/", .K_Shortcuts},
		}
		for it in keys {
			kr := Rect{c.x, y + 4, chrome_mac() ? 36 : 56, 22} // "Ctrl+K" is the longer one
			draw_rect(dl, kr, Color{0, 0, 0, 0}, 6, th.border_strong, 1)
			draw_text_center(dl, key_label(it.k), kr, 12, th.text_secondary)
			draw_text_centered_y(dl, wl_t(it.s), c.x + kr.w + 14, Rect{c.x, y, c.w, 30}, WL_BODY_PT - 0.5, th.text)
			y += 32
		}
		y += 14
		y += wl_para(c, wl_t(.Replay_Later), y, th.text_muted, 12.5, 18)
	}
	return y - y0
}

wl_replay_button :: proc(c: ^Wl_Ctx, s: Wl_Section, y: f32) -> f32 {
	th := c.th
	label := wl_t(.Replay)
	bw := measure_text(label, 13) + 40
	r := Rect{c.x - 10, y, bw, 30}
	id := WL_ID_REPLAY + int(s)
	wl_hit_add(id, r)
	sr := rect_scale_center(r, wl_pressed_scale(id))
	hov := wl.hover_id == id
	if hov do draw_rect(c.dl, sr, th.hover_fill, sr.h * 0.5)
	col := hov ? th.text : th.text_secondary
	draw_ui_icon(c.dl, .Refresh_Cw_01, sr.x + 18, sr.y + sr.h * 0.5, 12, col)
	draw_text_centered_y(c.dl, label, sr.x + 30, sr, 13, col)
	return 30
}

// Name and one count. The count is this Mac's own; the preview never shows the names behind it.
wl_import_row :: proc(c: ^Wl_Ctx, src: Wl_Source, y: f32) -> f32 {
	th := c.th
	dl := c.dl
	p := &wl.plan
	title, count: string
	switch src {
	case .Diri1:
		title = wl_t(.Src_Diri1)
		live := 0
		for s in p.diri1.sessions do if !s.archived do live += 1
		count = fmt.tprintf(wl_t(.Count_Sessions), live)
	case .History:
		title = wl_t(.Src_History)
		count = fmt.tprintf(wl_t(.Count_Convs), p.history_convs)
	case .Herdr:
		title = wl_t(.Src_Herdr)
		count = fmt.tprintf(wl_t(.Count_Panes), len(p.herdr))
	case .Rex:
		title = wl_t(.Src_Rex)
		if p.rex_sessions > 0 {
			if wl_counts_swapped(.Rex_Detail) {
				count = fmt.tprintf(wl_t(.Rex_Detail), p.rex_sessions, len(p.rex))
			} else {
				count = fmt.tprintf(wl_t(.Rex_Detail), len(p.rex), p.rex_sessions)
			}
		} else {
			count = fmt.tprintf(wl_t(.Count_Panes), len(p.rex))
		}
	}
	count = wl_singular_ones(count)
	on := wl.choices.import_on[src]
	h: f32 = 40
	id := WL_ID_SRC + int(src)
	rr := Rect{c.x - 10, y, c.w + 20, h - 4}
	wl_hit_add(id, rr)
	if wl.hover_id == id do draw_rect(dl, rr, th.hover_fill, 10)
	draw_ff_checkbox(dl, Rect{c.x, y + (h - 4 - 16) * 0.5, 16, 16}, on, th)
	cwid := measure_text(count, 13)
	row := Rect{c.x, y, c.w, h - 4}
	draw_text_centered_y(dl, count, c.x + c.w - cwid, row, 13, th.text_muted)
	tx := c.x + 28
	draw_text_ellipsized(dl, title, tx, row, c.w - 28 - cwid - 12, 14, on ? th.text : th.text_secondary, .Medium)
	return h
}

// The six presets, then "Your theme": your own theme's swatch, or "+" before it exists.
wl_swatch_row :: proc(c: ^Wl_Ctx, y: f32) -> f32 {
	th := c.th
	dl := c.dl
	row_h: f32 = 30
	dark := th.dark
	sw: f32 = 24
	gap: f32 = 10
	x := c.x + 1
	cc := &wl.choices
	preset_names := [6]Str_Id{.Preset_Neutral, .Preset_Rose_Pine, .Preset_Catppuccin, .Preset_Tokyo_Night, .Preset_Nord, .Preset_Gruvbox}
	label := cc.custom ? wl_t(.Your_Theme) : tr(cc.locale, preset_names[int(cc.preset)])
	for i in 0 ..< 7 {
		// A little more room before "Your theme", so the two kinds read as two groups.
		r := Rect{x + f32(i) * (sw + gap) + (i == 6 ? 8 : 0), y + (row_h - sw) * 0.5, sw, sw}
		hr := rect_inset(r, -4)
		if i < 6 {
			id := WL_ID_SWATCH + i
			wl_hit_add(id, hr)
			bt := theme_build(Theme_Preset(i), dark, true)
			sel := !cc.custom && int(cc.preset) == i
			theme_swatch_paint(dl, r, opaque_color(bt.surfaces[1]), bt.primary_bg, sel, wl.hover_id == id, th)
			if wl.hover_id == id do label = tr(cc.locale, preset_names[i])
			continue
		}
		id := WL_ID_SWATCH_CUSTOM
		wl_hit_add(id, hr)
		hov := wl.hover_id == id
		if wl_has_custom() {
			seed := wl_custom_seed()
			dt := theme_derive(seed, wl_resolved_dark(seed.mode))
			theme_swatch_paint(dl, r, opaque_color(dt.surfaces[0]), dt.primary_bg, cc.custom, hov, th)
		} else {
			draw_rect(dl, r, hov ? th.hover_fill : Color{0, 0, 0, 0}, r.w * 0.5, hov ? th.border_strong : th.border, 1)
			draw_plus_icon(dl, r.x + r.w * 0.5, r.y + r.h * 0.5, hov ? th.text : th.text_muted, 4.5)
		}
		if hov do label = wl_t(.Your_Theme)
	}
	lx := x + 7 * (sw + gap) + 8 + 6
	draw_text_centered_y(dl, label, lx, Rect{lx, y, c.x + c.w - lx, row_h}, 13, th.text_muted)
	return row_h
}

// Eased 0..1 of the editor's reveal.
wl_look_reveal :: proc() -> f32 {
	return wl.reduce ? (wl.choices.custom ? 1 : 0) : wl.look_t
}

// Removes hit targets (for controls faded out under the editor).
wl_drop_hits :: proc(first, n: int) {
	for i in 0 ..< wl.hit_n {
		if wl.hits[i].id >= first && wl.hits[i].id < first + n do wl.hits[i].id = -1
	}
}

wl_seg_row :: proc(c: ^Wl_Ctx, s: Wl_Seg, label: string, opts: []string, y: f32) -> f32 {
	row_h: f32 = 48
	n := f32(len(opts))
	widest: f32 = 0
	for o in opts do widest = max(widest, measure_text(o, 12.5))
	sw := min(c.w * 0.68, max(n * 64, n * (widest + 24)) + 6)
	r := Rect{c.x + c.w - sw, y + 7, sw, 34}
	draw_text_centered_y(c.dl, label, c.x, Rect{c.x, y, r.x - c.x - 8, row_h}, WL_BODY_PT, c.th.text_secondary)
	_ = wl_seg_control(c, s, opts, r)
	return row_h
}

wl_seg_control :: proc(c: ^Wl_Ctx, s: Wl_Seg, opts: []string, r: Rect) -> f32 {
	slot := (r.w - 6) / f32(len(opts))
	for i in 0 ..< len(opts) {
		wl_hit_add(WL_ID_SEG + int(s) * 4 + i, Rect{r.x + 3 + f32(i) * slot, r.y, slot, r.h})
	}
	draw_ff_tabs(c.dl, r, opts, wl_seg_value(s), wl.seg[s].value, nil, c.th, .Default)
	return r.h
}

// ── The theme editor, inline ─────────────────────────────────────────────────
// Odin's own harmony editor, open whenever the Look chapter is. It draws as a floating panel
// at a fixed spot; here it is drawn there, then moved into the column, with its name field,
// panel background and Cancel/Done trimmed away. Touching it makes the theme your own.

WL_TE_TOP_AT :: f32(56) // te_geom's panel y when the window is tall
WL_TE_CANVAS_Y :: WL_TE_TOP_AT + TE_PAD + 34 + 12
WL_LOOK_EDITOR_H :: TE_CANVAS_H + 12 + 32 + 10 + TE_SL_H * 3 + TE_SL_GAP * 2 + 4

// The width/height handed to Odin's editor so its panel's content lines up with the column.
wl_editor_space :: proc() -> (w, h: f32) {
	return WL_COL_X - TE_PAD + TE_W + 20, 4000
}

wl_look_editor :: proc(c: ^Wl_Ctx, y: f32, live: bool, reveal: f32) -> f32 {
	wl.editor_vis = {}
	if !live || wl.measuring || !theme_editor_is_open() || reveal <= 0.001 do return WL_LOOK_EDITOR_H
	dl := c.dl
	ew, eh := wl_editor_space()
	dy := y - WL_TE_CANVAS_Y
	c0 := dl.count
	ime: [4]f32
	old := dl.clip
	_ = theme_editor_draw(dl, &g_app, c.th, ew, eh, wl.dt, &ime)
	dl.clip = old
	panel := Rect{WL_COL_X - TE_PAD, WL_TE_TOP_AT, TE_W, 0}
	// Revealed top-down: the clip grows with the reveal, the content fades and rises 8 pt into place.
	vis := Rect{WL_COL_X - 12, y - 10, TE_W - TE_PAD * 2 + 24, (WL_LOOK_EDITOR_H + 14) * reveal}
	dy += 8 * (1 - reveal)
	for i in c0 ..< dl.count {
		q := &dl.quads[i]
		// The panel's own surface, shadow and underlay span the whole panel width.
		if q.w >= panel.w * 0.94 && q.x <= panel.x + 12 {
			q.a = 0
			q.border_a = 0
			continue
		}
		q.a *= reveal
		q.border_a *= reveal
		q.y += dy
		q.fade_y0 += dy
		q.fade_y1 += dy
		if q.clip_w != 0 {
			q.clip_y += dy
			r := wl_rect_intersect(Rect{q.clip_x, q.clip_y, q.clip_w, q.clip_h}, vis)
			q.clip_x, q.clip_y, q.clip_w, q.clip_h = r.x, r.y, max(r.w, 0.01), max(r.h, 0.01)
		} else {
			q.clip_x, q.clip_y, q.clip_w, q.clip_h = vis.x, vis.y, vis.w, vis.h
		}
	}
	wl.editor_dy = dy
	wl.editor_vis = vis
	return WL_LOOK_EDITOR_H
}

@(private = "file")
wl_rect_intersect :: proc(a, b: Rect) -> Rect {
	x0 := max(a.x, b.x)
	y0 := max(a.y, b.y)
	x1 := min(a.x + a.w, b.x + b.w)
	y1 := min(a.y + a.h, b.y + b.h)
	return Rect{x0, y0, x1 - x0, y1 - y0}
}

// "1 hosts" → "1 host". The count templates are plural; English and Spanish need the singular
// after a 1. Chinese has no plural forms.
wl_singular_ones :: proc(text: string) -> string {
	EN :: [8][2]string{{"sessions", "session"}, {"projects", "project"}, {"hosts", "host"}, {"notes", "note"}, {"conversations", "conversation"}, {"panes", "pane"}, {"workspaces", "workspace"}, {"worktrees", "worktree"}}
	ES :: [8][2]string{{"sesiones", "sesión"}, {"proyectos", "proyecto"}, {"hosts", "host"}, {"notas", "nota"}, {"conversaciones", "conversación"}, {"paneles", "panel"}, {"espacios", "espacio"}, {"árboles", "árbol"}}
	out := text
	switch wl.choices.locale {
	case .EN:
		for pr in EN do out = wl_replace_one_count(out, pr[0], pr[1])
	case .ES:
		for pr in ES do out = wl_replace_one_count(out, pr[0], pr[1])
	case .ZH:
	}
	return out
}

@(private = "file")
wl_replace_one_count :: proc(text, plural, single: string) -> string {
	out := text
	needle := fmt.tprintf("1 %s", plural)
	from := 0
	for {
		i := strings.index(out[from:], needle)
		if i < 0 do break
		i += from
		end := i + len(needle)
		lead_ok := i == 0 || out[i - 1] == ' '
		tail_ok := end == len(out) || out[end] == ',' || out[end] == ' '
		if lead_ok && tail_ok {
			out = fmt.tprintf("%s1 %s%s", out[:i], single, out[end:])
			from = i + 2 + len(single)
		} else {
			from = end
		}
	}
	return out
}
