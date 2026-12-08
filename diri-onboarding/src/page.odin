package onboarding

import "core:fmt"
import "core:math"
import "core:strings"
import diri "../../diri-odin/src"

// Chapters: one at a time, setup on the left, the mini Diri on the right playing that chapter.
// Continue is the way forward; arrows, scroll and the progress dots move too. Every chapter
// can be passed without touching it, and Done (top right) finishes from anywhere.

Section :: enum u8 {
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

SECTION_NAME := [Section]string{
	.Import = "import", .Look = "look", .Layout = "layout", .Start = "start",
	.Computer_Use = "computer-use", .Tag = "tag", .Many = "many", .Events = "events",
	.Remote = "remote", .More = "more",
}

scene_for :: proc(s: Section) -> Scene {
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

Seg :: enum u8 {
	Mode,
	Side,
	Density,
	Lang,
	Start,
}

seg_value :: proc(s: Seg) -> int {
	c := &g.choices
	switch s {
	case .Mode:    return int(c.mode)
	case .Side:    return c.sidebar_right ? 1 : 0
	case .Density: return c.compact ? 1 : 0
	case .Lang:    return int(c.locale)
	case .Start:   return int(c.start_in)
	}
	return 0
}

ID_DONE :: 1
ID_CONTINUE :: 2
ID_BACK :: 3
ID_MUTE :: 4
ID_SRC :: 10 // + Source
ID_SWATCH :: 20 // + preset 0..5
ID_SWATCH_CUSTOM :: 26
ID_SEG :: 40 // + seg*4 + option
ID_CU_SET_UP :: 70
ID_CU_NOT_NOW :: 71
ID_REPLAY :: 80 // + Section
ID_DOT :: 100 // + Section

activate :: proc(id: int) {
	c := &g.choices
	switch {
	case id == ID_DONE:
		done()
	case id == ID_CONTINUE:
		if g.section == .More do done()
		else do go_chapter(1)
	case id == ID_BACK:
		go_chapter(-1)
	case id == ID_MUTE:
		toggle_mute()
	case id >= ID_SRC && id < ID_SRC + len(Source):
		s := Source(id - ID_SRC)
		c.import_on[s] = !c.import_on[s]
		sfx(.Toggle)
	case id >= ID_SWATCH && id < ID_SWATCH + 6:
		sfx(.Swatch, id - ID_SWATCH)
		look_pick_preset(diri.Theme_Preset(id - ID_SWATCH))
	case id == ID_SWATCH_CUSTOM:
		if !c.custom {
			sfx(.Swatch, 6)
			look_pick_custom()
		}
	case id >= ID_SEG && id < ID_SEG + len(Seg) * 4:
		s := Seg((id - ID_SEG) / 4)
		v := (id - ID_SEG) % 4
		if v != seg_value(s) do sfx(.Toggle)
		switch s {
		case .Mode:    c.mode = diri.Theme_Mode(v)
		case .Side:    c.sidebar_right = v == 1
		case .Density: c.compact = v == 1
		case .Lang:    c.locale = diri.Locale(v)
		case .Start:   c.start_in = Start_In(v)
		}
	case id == ID_CU_SET_UP:
		sfx(.Toggle)
		c.computer_use = c.computer_use == .Set_Up ? .Unset : .Set_Up
	case id == ID_CU_NOT_NOW:
		sfx(.Toggle)
		c.computer_use = c.computer_use == .Not_Now ? .Unset : .Not_Now
	case id >= ID_REPLAY && id < ID_REPLAY + len(Section):
		restart_scene()
	case id >= ID_DOT && id < ID_DOT + len(Section):
		go_to(Section(id - ID_DOT))
	}
}

// ── Geometry ─────────────────────────────────────────────────────────────────

COL_X :: f32(64)
NAV_H :: f32(36)

col_w :: proc(w: f32) -> f32 {
	return clamp(w * 0.32, 320, 380)
}

nav_y :: proc(h: f32) -> f32 {
	return h - 40 - NAV_H
}

stage_rect :: proc(w, h: f32) -> (diri.Rect, bool) {
	x0 := COL_X + col_w(w) + 64
	region := w - x0 - 40
	if region < 340 do return {}, false
	mw := min(region, 700)
	mh := math.round(mw * 0.66)
	if mh > h - 150 {
		mh = h - 150
		mw = math.round(mh / 0.66)
	}
	x := x0 + (region - mw) * 0.5
	y := max(64, (nav_y(h) - 12 - mh) * 0.5 + 20)
	return diri.Rect{math.round(x), math.round(y), mw, mh}, true
}

// ── Drawing helpers ──────────────────────────────────────────────────────────

TITLE_PT :: f32(22)
TITLE_LH :: f32(28)
BODY_PT :: f32(14)
BODY_LH :: f32(20)

Ctx :: struct {
	dl: ^diri.Draw_List,
	th: ^diri.Theme,
	x:  f32,
	w:  f32,
}

para :: proc(c: ^Ctx, text: string, y: f32, col: diri.Color, pt := BODY_PT, lh := BODY_LH) -> f32 {
	return diri.draw_text_wrapped(c.dl, text, c.x, y, c.w, pt, lh, col)
}

heading :: proc(c: ^Ctx, text: string, y: f32) -> f32 {
	diri.draw_text_wrapped(c.dl, text, c.x, y, c.w, TITLE_PT, TITLE_LH, c.th.text, .Semibold)
	_, h := diri.measure_text_wrapped(text, c.w, TITLE_PT, TITLE_LH, .Semibold)
	return h
}

pressed_scale :: proc(id: int) -> f32 {
	return (g.pressed == id && g.hover_id == id) ? 0.97 : 1
}

// Fades and moves everything drawn since `from`. The page's own colours stay as the theme
// made them; this is how a whole chapter crossfades without threading an alpha everywhere.
quads_fade :: proc(dl: ^diri.Draw_List, from: i32, alpha, dy: f32) {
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

CH_OUT :: f32(0.12)
CH_IN :: f32(0.26)

draw_page :: proc(dl: ^diri.Draw_List, th: ^diri.Theme, w, h: f32) -> bool {
	anim := false
	g.hover_id = -1
	cw := col_w(w)

	// Chapter content, vertically centred above the nav. The outgoing chapter leaves first,
	// the new one rises in behind it (direction follows the way you went).
	top := f32(72)
	bottom := nav_y(h) - 24
	ct := g.ch_t
	if !g.reduce && ct < CH_OUT && g.ch_prev != g.section {
		p := ease_out(ct / CH_OUT)
		c0 := dl.count
		hn := g.hit_n
		draw_chapter_at(dl, th, g.ch_prev, cw, top, bottom, false)
		g.hit_n = hn
		quads_fade(dl, c0, 1 - p, -f32(g.ch_dir) * 10 * p)
		anim = true
	} else {
		into := g.reduce ? f32(1) : ease_out((ct - CH_OUT) / CH_IN)
		if g.ch_prev == g.section do into = 1
		c0 := dl.count
		draw_chapter_at(dl, th, g.section, cw, top, bottom, true)
		if into < 1 {
			quads_fade(dl, c0, into, f32(g.ch_dir) * 14 * (1 - into))
			anim = true
		}
	}

	if sr, ok := stage_rect(w, h); ok {
		draw_stage(dl, th, sr)
		draw_progress(dl, th, sr, h)
	}
	draw_nav(dl, th, h)

	// Done, always in reach (on the last chapter Continue is Done).
	if g.section == .More do return anim
	dw := diri.measure_text(t(.Done), 13) + 32
	dr := diri.Rect{w - 24 - dw, 14, dw, 30}
	hit_add(ID_DONE, dr)
	diri.draw_ff_button(dl, dr, t(.Done), .Ghost, th, .Default, g.hover_id == ID_DONE, g.pressed == ID_DONE, false, pressed_scale(ID_DONE))
	return anim
}

// Measures the chapter on a scratch list, then draws it centred in [top, bottom].
draw_chapter_at :: proc(dl: ^diri.Draw_List, th: ^diri.Theme, s: Section, cw, top, bottom: f32, live: bool) {
	scratch := make([]diri.Quad, 6000, context.temp_allocator)
	mdl := diri.Draw_List{quads = raw_data(scratch), cap = i32(len(scratch))}
	hn := g.hit_n
	hov := g.hover_id
	g.measuring = true
	mc := Ctx{dl = &mdl, th = th, x = COL_X, w = cw}
	hh := draw_chapter(&mc, s, 0, false)
	g.measuring = false
	g.hit_n = hn
	g.hover_id = hov
	y := math.round(max(top, (top + bottom - hh) * 0.5))
	c := Ctx{dl = dl, th = th, x = COL_X, w = cw}
	_ = draw_chapter(&c, s, y, live)
}

draw_stage :: proc(dl: ^diri.Draw_List, th: ^diri.Theme, r: diri.Rect) {
	m := mock_make(dl, th, r, g.elapsed)
	sc := scene_for(g.section)
	if g.fade_t < FADE_OUT {
		g_alpha = 1 - g.fade_t / FADE_OUT
		draw_scene(&m, g.prev_scene, g.prev_t)
	} else {
		g_alpha = ease_out((g.fade_t - FADE_OUT) / FADE_IN)
		draw_scene(&m, sc, g.scene_t)
	}
	g_alpha = 1
}

// Quiet dots under the preview: where you are, and a way to jump.
draw_progress :: proc(dl: ^diri.Draw_List, th: ^diri.Theme, sr: diri.Rect, h: f32) {
	n := len(Section)
	gap: f32 = 10
	dot: f32 = 6
	wide: f32 = 20
	total := f32(n - 1) * (dot + gap) + wide
	x := sr.x + (sr.w - total) * 0.5
	cy := nav_y(h) + NAV_H * 0.5
	for s in Section {
		active := s == g.section
		dw := active ? wide : dot
		r := diri.Rect{x, cy - dot * 0.5, dw, dot}
		id := ID_DOT + int(s)
		hit_add(id, diri.Rect{x - 4, cy - 10, dw + 8, 20})
		col := active ? th.text_secondary : (g.hover_id == id ? th.text_muted : th.border_strong)
		diri.draw_rect(dl, r, col, dot * 0.5)
		x += dw + gap
	}
}

draw_nav :: proc(dl: ^diri.Draw_List, th: ^diri.Theme, h: f32) {
	y := nav_y(h)
	label := g.section == .More ? t(.Done) : t(.Continue)
	cw := max(diri.measure_text(label, 13.5) + 44, 112)
	cr := diri.Rect{COL_X, y, cw, NAV_H}
	hit_add(ID_CONTINUE, cr)
	diri.draw_ff_button(dl, cr, label, .Primary, th, .Default, g.hover_id == ID_CONTINUE, g.pressed == ID_CONTINUE, false, pressed_scale(ID_CONTINUE))
	if g.section != .Import {
		bw := diri.measure_text(t(.Back), 13.5) + 32
		br := diri.Rect{cr.x + cr.w + 8, y, bw, NAV_H}
		hit_add(ID_BACK, br)
		diri.draw_ff_button(dl, br, t(.Back), .Ghost, th, .Default, g.hover_id == ID_BACK, g.pressed == ID_BACK, false, pressed_scale(ID_BACK))
	}
}

// One chapter at y. Returns its height. `live` is false for the outgoing copy and the measuring
// pass: the inline theme editor only exists once, in the live chapter.
draw_chapter :: proc(c: ^Ctx, s: Section, y0: f32, live: bool) -> f32 {
	th := c.th
	dl := c.dl
	y := y0
	switch s {
	case .Import:
		y += heading(c, t(.Import_Title), y) + 8
		if !g.plan_ready {
			y += para(c, t(.Import_Checking), y, th.text_secondary)
			break
		}
		if !plan_any(&g.plan) {
			y += para(c, t(.Import_None), y, th.text_secondary)
			break
		}
		y += para(c, t(.Import_Body), y, th.text_secondary) + 18
		for src in Source {
			if !plan_found(&g.plan, src) do continue
			y += import_row(c, src, y)
		}

	case .Look:
		y += heading(c, t(.Look_Title), y) + 16
		y += swatch_row(c, y) + 14
		// Below the swatches: a preset's appearance, or your theme's editor. Never both.
		// One hands over to the other: the row leaves in the first 40%, the editor arrives after.
		lt := look_reveal()
		row_a := 1 - clamp(lt / 0.4, 0, 1)
		ed_a := ease_out((lt - 0.3) / 0.7)
		if row_a > 0 {
			c0 := c.dl.count
			_ = seg_row(c, .Mode, t(.Row_Mode), {t(.Mode_Auto), t(.Mode_Light), t(.Mode_Dark)}, y - 6)
			quads_fade(c.dl, c0, row_a, -6 * (1 - row_a))
			if lt > 0.2 do drop_hits(ID_SEG + int(Seg.Mode) * 4, 3)
		}
		y += look_editor(c, y, live, ed_a)

	case .Layout:
		y += heading(c, t(.Layout_Title), y) + 14
		y += seg_row(c, .Side, t(.Row_Sidebar), {t(.Side_Left), t(.Side_Right)}, y)
		y += seg_row(c, .Density, t(.Row_Density), {t(.Density_Comfortable), t(.Density_Compact)}, y)
		y += seg_row(c, .Lang, t(.Row_Language), {"English", "Español", "中文"}, y)

	case .Start:
		y += heading(c, t(.Start_Title), y) + 8
		y += para(c, t(.Start_Body), y, th.text_secondary) + 20
		y += seg_control(c, .Start, {t(.Start_Chat), t(.Start_Terminal)}, diri.Rect{c.x, y, 220, 34})

	case .Computer_Use:
		y += heading(c, t(.Cu_Title), y) + 8
		y += para(c, t(.Cu_Body), y, th.text_secondary) + 20
		set_up := g.choices.computer_use == .Set_Up
		not_now := g.choices.computer_use == .Not_Now
		bw := diri.measure_text(t(.Cu_Set_Up), 13.5) + (set_up ? 54 : 36)
		br := diri.Rect{c.x, y, bw, 34}
		hit_add(ID_CU_SET_UP, br)
		if set_up {
			sr := diri.rect_scale_center(br, pressed_scale(ID_CU_SET_UP))
			diri.draw_rect(dl, sr, th.active_fill, sr.h * 0.5, th.border, 1)
			diri.draw_check_icon(dl, sr.x + 18, sr.y + sr.h * 0.5, th.text)
			diri.draw_text_centered_y(dl, t(.Cu_Set_Up), sr.x + 30, sr, 13, th.text)
		} else {
			diri.draw_ff_button(dl, br, t(.Cu_Set_Up), .Outline, th, .Default, g.hover_id == ID_CU_SET_UP, g.pressed == ID_CU_SET_UP, false, pressed_scale(ID_CU_SET_UP))
		}
		nw := diri.measure_text(t(.Cu_Not_Now), 13.5) + 32
		nr := diri.Rect{br.x + br.w + 8, y, nw, 34}
		hit_add(ID_CU_NOT_NOW, nr)
		if not_now {
			diri.draw_rect(dl, nr, th.hover_fill, nr.h * 0.5)
			diri.draw_text_center(dl, t(.Cu_Not_Now), nr, 13, th.text)
		} else {
			diri.draw_ff_button(dl, nr, t(.Cu_Not_Now), .Ghost, th, .Default, g.hover_id == ID_CU_NOT_NOW, g.pressed == ID_CU_NOT_NOW, false, pressed_scale(ID_CU_NOT_NOW))
		}
		y += 34
		if set_up {
			y += 12
			y += para(c, t(.Cu_Will_Set_Up), y, th.text_muted, 12.5, 18)
		}

	case .Tag, .Many, .Events, .Remote:
		ts := [4]S{.Tag_Title, .Many_Title, .Events_Title, .Remote_Title}
		bs := [4]S{.Tag_Body, .Many_Body, .Events_Body, .Remote_Body}
		k := int(s) - int(Section.Tag)
		y += heading(c, t(ts[k]), y) + 8
		y += para(c, t(bs[k]), y, th.text_secondary) + 14
		y += replay_button(c, s, y)

	case .More:
		y += heading(c, t(.More_Title), y) + 16
		keys := [8]struct{ k: string, s: S }{
			{"⌘K", .K_Palette}, {"⌘T", .K_New}, {"⌘J", .K_Terminal}, {"⌘D", .K_Split},
			{"⌘P", .K_Folder}, {"⌘Y", .K_History}, {"⌘B", .K_Sidebar}, {"⌘/", .K_Shortcuts},
		}
		for it in keys {
			kr := diri.Rect{c.x, y + 4, 36, 22}
			diri.draw_rect(dl, kr, diri.Color{0, 0, 0, 0}, 6, th.border_strong, 1)
			diri.draw_text_center(dl, it.k, kr, 12, th.text_secondary)
			diri.draw_text_centered_y(dl, t(it.s), c.x + 50, diri.Rect{c.x, y, c.w, 30}, BODY_PT - 0.5, th.text)
			y += 32
		}
		y += 14
		y += para(c, t(.Replay_Later), y, th.text_muted, 12.5, 18)
	}
	return y - y0
}

replay_button :: proc(c: ^Ctx, s: Section, y: f32) -> f32 {
	th := c.th
	label := t(.Replay)
	bw := diri.measure_text(label, 13) + 40
	r := diri.Rect{c.x - 10, y, bw, 30}
	id := ID_REPLAY + int(s)
	hit_add(id, r)
	sr := diri.rect_scale_center(r, pressed_scale(id))
	hov := g.hover_id == id
	if hov do diri.draw_rect(c.dl, sr, th.hover_fill, sr.h * 0.5)
	col := hov ? th.text : th.text_secondary
	diri.draw_ui_icon(c.dl, .Refresh_Cw_01, sr.x + 18, sr.y + sr.h * 0.5, 12, col)
	diri.draw_text_centered_y(c.dl, label, sr.x + 30, sr, 13, col)
	return 30
}

// Name and one count. The count is this Mac's own; the preview never shows the names behind it.
import_row :: proc(c: ^Ctx, src: Source, y: f32) -> f32 {
	th := c.th
	dl := c.dl
	p := &g.plan
	title, count: string
	switch src {
	case .Diri1:
		title = t(.Src_Diri1)
		live := 0
		for s in p.diri1.sessions do if !s.archived do live += 1
		count = fmt.tprintf(t(.Count_Sessions), live)
	case .History:
		title = t(.Src_History)
		count = fmt.tprintf(t(.Count_Convs), p.history_convs)
	case .Herdr:
		title = t(.Src_Herdr)
		count = fmt.tprintf(t(.Count_Panes), len(p.herdr))
	}
	count = singular_ones(count)
	on := g.choices.import_on[src]
	h: f32 = 40
	id := ID_SRC + int(src)
	rr := diri.Rect{c.x - 10, y, c.w + 20, h - 4}
	hit_add(id, rr)
	if g.hover_id == id do diri.draw_rect(dl, rr, th.hover_fill, 10)
	diri.draw_ff_checkbox(dl, diri.Rect{c.x, y + (h - 4 - 16) * 0.5, 16, 16}, on, th)
	cwid := diri.measure_text(count, 13)
	row := diri.Rect{c.x, y, c.w, h - 4}
	diri.draw_text_centered_y(dl, count, c.x + c.w - cwid, row, 13, th.text_muted)
	tx := c.x + 28
	diri.draw_text_ellipsized(dl, title, tx, row, c.w - 28 - cwid - 12, 14, on ? th.text : th.text_secondary, .Medium)
	return h
}

// The six presets, then "Your theme": your own theme's swatch, or "+" before it exists.
swatch_row :: proc(c: ^Ctx, y: f32) -> f32 {
	th := c.th
	dl := c.dl
	row_h: f32 = 30
	dark := th.dark
	sw: f32 = 24
	gap: f32 = 10
	x := c.x + 1
	cc := &g.choices
	preset_names := [6]diri.Str_Id{.Preset_Neutral, .Preset_Rose_Pine, .Preset_Catppuccin, .Preset_Tokyo_Night, .Preset_Nord, .Preset_Gruvbox}
	label := cc.custom ? t(.Your_Theme) : diri.tr(cc.locale, preset_names[int(cc.preset)])
	for i in 0 ..< 7 {
		// A little more room before "Your theme", so the two kinds read as two groups.
		r := diri.Rect{x + f32(i) * (sw + gap) + (i == 6 ? 8 : 0), y + (row_h - sw) * 0.5, sw, sw}
		hr := diri.rect_inset(r, -4)
		if i < 6 {
			id := ID_SWATCH + i
			hit_add(id, hr)
			bt := diri.theme_build(diri.Theme_Preset(i), dark, true)
			sel := !cc.custom && int(cc.preset) == i
			diri.theme_swatch_paint(dl, r, diri.opaque_color(bt.surfaces[1]), bt.primary_bg, sel, g.hover_id == id, th)
			if g.hover_id == id do label = diri.tr(cc.locale, preset_names[i])
			continue
		}
		id := ID_SWATCH_CUSTOM
		hit_add(id, hr)
		hov := g.hover_id == id
		if cc.custom_count > 0 {
			seed := cc.custom_theme.seed
			if cc.custom && diri.theme_editor_is_open() do seed = diri.g_te.seed
			dt := diri.theme_derive(seed, resolved_dark(seed.mode))
			diri.theme_swatch_paint(dl, r, diri.opaque_color(dt.surfaces[0]), dt.primary_bg, cc.custom, hov, th)
		} else {
			diri.draw_rect(dl, r, hov ? th.hover_fill : diri.Color{0, 0, 0, 0}, r.w * 0.5, hov ? th.border_strong : th.border, 1)
			diri.draw_plus_icon(dl, r.x + r.w * 0.5, r.y + r.h * 0.5, hov ? th.text : th.text_muted, 4.5)
		}
		if hov do label = t(.Your_Theme)
	}
	lx := x + 7 * (sw + gap) + 8 + 6
	diri.draw_text_centered_y(dl, label, lx, diri.Rect{lx, y, c.x + c.w - lx, row_h}, 13, th.text_muted)
	return row_h
}

// Eased 0..1 of the editor's reveal.
look_reveal :: proc() -> f32 {
	return g.reduce ? (g.choices.custom ? 1 : 0) : g.look_t
}

// Removes hit targets (for controls faded out under the editor).
drop_hits :: proc(first, n: int) {
	for i in 0 ..< g.hit_n {
		if g.hits[i].id >= first && g.hits[i].id < first + n do g.hits[i].id = -1
	}
}

seg_row :: proc(c: ^Ctx, s: Seg, label: string, opts: []string, y: f32) -> f32 {
	row_h: f32 = 48
	n := f32(len(opts))
	widest: f32 = 0
	for o in opts do widest = max(widest, diri.measure_text(o, 12.5))
	sw := min(c.w * 0.68, max(n * 64, n * (widest + 24)) + 6)
	r := diri.Rect{c.x + c.w - sw, y + 7, sw, 34}
	diri.draw_text_centered_y(c.dl, label, c.x, diri.Rect{c.x, y, r.x - c.x - 8, row_h}, BODY_PT, c.th.text_secondary)
	_ = seg_control(c, s, opts, r)
	return row_h
}

seg_control :: proc(c: ^Ctx, s: Seg, opts: []string, r: diri.Rect) -> f32 {
	slot := (r.w - 6) / f32(len(opts))
	for i in 0 ..< len(opts) {
		hit_add(ID_SEG + int(s) * 4 + i, diri.Rect{r.x + 3 + f32(i) * slot, r.y, slot, r.h})
	}
	diri.draw_ff_tabs(c.dl, r, opts, seg_value(s), g.seg[s].value, nil, c.th, .Default)
	return r.h
}

// ── The theme editor, inline ─────────────────────────────────────────────────
// Odin's own harmony editor, open whenever the Look chapter is. It draws as a floating panel
// at a fixed spot; here it is drawn there, then moved into the column, with its name field,
// panel background and Cancel/Done trimmed away. Touching it makes the theme your own.

TE_TOP_AT :: f32(56) // te_geom's panel y when the window is tall
TE_CANVAS_Y :: TE_TOP_AT + diri.TE_PAD + 34 + 12
LOOK_EDITOR_H :: diri.TE_CANVAS_H + 12 + 32 + 10 + diri.TE_SL_H * 3 + diri.TE_SL_GAP * 2 + 4

// The width/height handed to Odin's editor so its panel's content lines up with the column.
editor_space :: proc() -> (w, h: f32) {
	return COL_X - diri.TE_PAD + diri.TE_W + 20, 4000
}

look_editor :: proc(c: ^Ctx, y: f32, live: bool, reveal: f32) -> f32 {
	g.editor_vis = {}
	if !live || g.measuring || !diri.theme_editor_is_open() || reveal <= 0.001 do return LOOK_EDITOR_H
	dl := c.dl
	ew, eh := editor_space()
	dy := y - TE_CANVAS_Y
	c0 := dl.count
	ime: [4]f32
	old := dl.clip
	_ = diri.theme_editor_draw(dl, g.dapp, c.th, ew, eh, g.dt, &ime)
	dl.clip = old
	panel := diri.Rect{COL_X - diri.TE_PAD, TE_TOP_AT, diri.TE_W, 0}
	// Revealed top-down: the clip grows with the reveal, the content fades and rises 8 pt into place.
	vis := diri.Rect{COL_X - 12, y - 10, diri.TE_W - diri.TE_PAD * 2 + 24, (LOOK_EDITOR_H + 14) * reveal}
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
			r := rect_intersect(diri.Rect{q.clip_x, q.clip_y, q.clip_w, q.clip_h}, vis)
			q.clip_x, q.clip_y, q.clip_w, q.clip_h = r.x, r.y, max(r.w, 0.01), max(r.h, 0.01)
		} else {
			q.clip_x, q.clip_y, q.clip_w, q.clip_h = vis.x, vis.y, vis.w, vis.h
		}
	}
	g.editor_dy = dy
	g.editor_vis = vis
	return LOOK_EDITOR_H
}

@(private = "file")
rect_intersect :: proc(a, b: diri.Rect) -> diri.Rect {
	x0 := max(a.x, b.x)
	y0 := max(a.y, b.y)
	x1 := min(a.x + a.w, b.x + b.w)
	y1 := min(a.y + a.h, b.y + b.h)
	return diri.Rect{x0, y0, x1 - x0, y1 - y0}
}

// "1 hosts" → "1 host". The count templates are plural; English and Spanish need the singular
// after a 1. Chinese has no plural forms.
singular_ones :: proc(text: string) -> string {
	EN :: [7][2]string{{"sessions", "session"}, {"projects", "project"}, {"hosts", "host"}, {"notes", "note"}, {"conversations", "conversation"}, {"panes", "pane"}, {"workspaces", "workspace"}}
	ES :: [7][2]string{{"sesiones", "sesión"}, {"proyectos", "proyecto"}, {"hosts", "host"}, {"notas", "nota"}, {"conversaciones", "conversación"}, {"paneles", "panel"}, {"espacios", "espacio"}}
	out := text
	switch g.choices.locale {
	case .EN:
		for pr in EN do out = replace_one_count(out, pr[0], pr[1])
	case .ES:
		for pr in ES do out = replace_one_count(out, pr[0], pr[1])
	case .ZH:
	}
	return out
}

@(private = "file")
replace_one_count :: proc(text, plural, single: string) -> string {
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
